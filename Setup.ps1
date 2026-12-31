#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'Prerequisites', 'WindowsFeatures', 'Configure', 'Probe',
                 'Download', 'Start', 'Verify', 'LockSignup', 'Stop')]
    [string]$Stage = 'Inspect',
    [string]$WebUIToken,
    [switch]$DirectOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$State = Join-Path $Root '.state'
$EnvFile = Join-Path $Root '.env'
$ComposeFile = Join-Path $Root 'compose.yaml'
. (Join-Path $Root 'webui-build.ps1')
$NativeArchitecture = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
if (-not $IsWindows -or $NativeArchitecture -notin @('Arm64', 'X64')) {
    throw 'This bootstrap supports Windows ARM64 or x64. It does not install emulation.'
}
$Architecture = if ($NativeArchitecture -eq 'Arm64') { 'arm64' } else { 'amd64' }
New-Item -ItemType Directory -Path $State -Force | Out-Null

function Invoke-Native {
    param([string]$File, [string[]]$Arguments)
    & $File @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "$File failed with exit code $LASTEXITCODE. See the output above."
    }
}

function Get-Docker {
    $command = Get-Command docker -ErrorAction SilentlyContinue
    $path = if ($command) { $command.Source } else { $null }
    foreach ($candidate in @(
        "$env:LOCALAPPDATA\Programs\DockerDesktop\resources\bin\docker.exe",
        "$env:ProgramFiles\Docker\Docker\resources\bin\docker.exe"
    )) {
        if (-not $path -and (Test-Path -LiteralPath $candidate)) { $path = $candidate }
    }
    if (-not $path) { throw 'Docker CLI is missing. Run Prerequisites, then open Docker Desktop.' }
    # A newly installed CLI must also find its signed Desktop credential helper.
    $bin = Split-Path -Parent $path
    if ($bin -notin ($env:PATH -split ';')) { $env:PATH = "$bin;$env:PATH" }
    return $path
}

function Get-Configuration {
    if (-not (Test-Path -LiteralPath $EnvFile)) { throw 'Run Configure first.' }
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $EnvFile) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $values[$Matches[1]] = $Matches[2] }
    }
    if ($values['CONTAINER_PLATFORM'] -ne "linux/$Architecture") {
        throw 'Configuration belongs to a different architecture. Preserve your keys and update CONTAINER_PLATFORM for this machine.'
    }
    return $values
}

function Invoke-Compose {
    param([string[]]$Arguments)
    $access = Join-Path $State 'access.compose.json'
    $overlays = if (Test-Path -LiteralPath $access) { @('-f', $access) } else { @() }
    Invoke-Native (Get-Docker) (@('compose', '--project-directory', $Root,
        '--env-file', $EnvFile, '-f', $ComposeFile) + $overlays + $Arguments)
}

function Assert-Docker {
    . (Join-Path $Root 'docker-setup.ps1')
    $installation = Get-DockerInstallation
    if (-not $installation) { throw 'Docker Desktop is missing; run Prerequisites.' }
    $access = Join-Path $State 'access.compose.json'
    $files = @($ComposeFile)
    if (Test-Path -LiteralPath $access) { $files += $access }
    $runtime = Test-DockerRuntime $installation $Architecture
    $null = Test-DockerConfiguration $installation.Cli $Root $files @($EnvFile) @() ([version]$runtime.compose)
}

function Get-SignedInstaller {
    param([string]$Url, [string]$Name, [string]$Publisher)
    $path = Join-Path $State $Name
    $receipt = "$path.json"
    if (-not (Test-Path -LiteralPath $path)) {
        $partial = "$path.partial"
        Invoke-WebRequest -Uri $Url -OutFile $partial
        Move-Item -LiteralPath $partial -Destination $path
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $path
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch $Publisher) {
        throw "Installer signature/publisher verification failed for $Name. File preserved for inspection."
    }
    $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
    if (Test-Path -LiteralPath $receipt) {
        $previous = Get-Content -Raw -LiteralPath $receipt | ConvertFrom-Json
        if ($previous.sha256 -ne $hash) { throw "Cached $Name changed since its first verified download." }
    } else {
        @{ url = $Url; sha256 = $hash; version = (Get-Item $path).VersionInfo.FileVersion;
           publisher = $signature.SignerCertificate.Subject } |
            ConvertTo-Json | Set-Content -LiteralPath $receipt
    }
    return $path
}

function Invoke-GpuProbe {
    Assert-Docker
    $config = Get-Configuration
    Invoke-Compose @('config', '--quiet')
    $manifest = & (Get-Docker) manifest inspect $config['VLLM_IMAGE']
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect the pinned inference image manifest.' }
    $index = ($manifest -join "`n") | ConvertFrom-Json
    if (-not ($index.manifests | Where-Object {
        $_.platform.os -eq 'linux' -and $_.platform.architecture -eq $Architecture
    })) { throw "The pinned image does not publish linux/$Architecture." }
    Invoke-Compose @('pull', '--quiet', 'tools')
    $output = & (Get-Docker) compose --project-directory $Root --env-file $EnvFile -f $ComposeFile `
        run --rm --no-deps tools /checks/gpu.py
    if ($LASTEXITCODE -ne 0) { throw 'Actual container CUDA/vLLM kernel execution failed. No model download or startup is permitted.' }
    $jsonLine = @($output | Where-Object { $_ -match '^\{"passed": true' }) | Select-Object -Last 1
    if (-not $jsonLine) { throw 'GPU probe did not produce a success receipt.' }
    $proof = $jsonLine | ConvertFrom-Json
    $expected = if ($Architecture -eq 'arm64') { 'aarch64' } else { 'x86_64' }
    if ($proof.architecture -ne $expected) { throw 'Container is running under unexpected architecture/emulation.' }
    $hostBytes = (Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize * 1KB
    $budget = [math]::Min($hostBytes * 0.25, $proof.linux_memory_bytes * 0.50)
    $currentFraction = [double]::Parse($config['GPU_MEMORY_UTILIZATION'], [Globalization.CultureInfo]::InvariantCulture)
    $fraction = [math]::Floor([math]::Min($currentFraction, $budget / $proof.gpu_memory_bytes) * 100) / 100
    if ($fraction * $proof.gpu_memory_bytes -lt 10GB) {
        throw 'The actual shared/WSL GPU budget is below 10 GiB. Review allocation/model choice before downloading or starting inference.'
    }
    if ($fraction -lt $currentFraction) {
        $value = $fraction.ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)
        (Get-Content -LiteralPath $EnvFile) -replace '^GPU_MEMORY_UTILIZATION=.*$', "GPU_MEMORY_UTILIZATION=$value" |
            Set-Content -LiteralPath $EnvFile -Encoding ascii
        Write-Host "Reduced GPU memory utilization to $value based on physical RAM and actual Linux memory; CUDA-visible memory is not assumed additive."
    }
    $proof | Add-Member -NotePropertyName gpu_memory_utilization -NotePropertyValue $fraction
    $proof | Add-Member -NotePropertyName gpu_budget_bytes -NotePropertyValue ([long]($fraction * $proof.gpu_memory_bytes))
    $proof | Add-Member -NotePropertyName image -NotePropertyValue $config['VLLM_IMAGE']
    $proof | Add-Member -NotePropertyName checked_at -NotePropertyValue (Get-Date -Format o)
    $proof | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $State 'gpu-proof.json')
    $proof | Format-List
}

switch ($Stage) {
    'Inspect' {
        $os = Get-CimInstance Win32_OperatingSystem
        $cpu = Get-CimInstance Win32_Processor
        [pscustomobject]@{
            Architecture = $NativeArchitecture
            Windows = $os.Caption
            Build = $os.BuildNumber
            InstalledPhysicalMemoryGiB = [math]::Round(
                (Get-CimInstance Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum / 1GB, 1)
            WindowsUsableMemoryGiB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 1)
            CPU = ($cpu.Name -join ', ')
            VirtualizationEnabled = ($cpu.VirtualizationFirmwareEnabled -join ', ')
            FreeDiskGiB = [math]::Round((Get-PSDrive -Name ([IO.Path]::GetPathRoot($Root).Substring(0, 1))).Free / 1GB, 1)
        } | Format-List
        & wsl.exe --status
        Write-Host "WSL status exit code: $LASTEXITCODE (nonzero means prerequisites are incomplete)."
        $nvidia = Get-Command nvidia-smi -ErrorAction SilentlyContinue
        if ($nvidia) { Invoke-Native $nvidia.Source @() }
        else { Write-Warning 'NVIDIA driver utilities missing. Install the OEM-supported Windows driver, not a Linux display driver in WSL.' }
    }
    'WindowsFeatures' {
        try {
            $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
            $principal = [Security.Principal.WindowsPrincipal]::new($identity)
            if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                throw 'WindowsFeatures must run through the Prerequisites elevation prompt or in administrator PowerShell.'
            }
            $restart = $false
            $dism = Join-Path $env:windir 'System32\dism.exe'
            $log = Join-Path $State 'windows-features.log'
            foreach ($name in @('Microsoft-Windows-Subsystem-Linux', 'VirtualMachinePlatform')) {
                $info = & $dism /Online /English /Get-FeatureInfo "/FeatureName:$name"
                $info | Add-Content -LiteralPath $log
                if ($LASTEXITCODE -ne 0) { throw "DISM feature inspection failed for $name (exit $LASTEXITCODE); see .state\windows-features.log." }
                $text = $info -join "`n"
                if ($text -match '(?m)^State : Enable Pending\s*$') { $restart = $true }
                elseif ($text -match '(?m)^State : Disabled(?: with Payload Removed)?\s*$') {
                    & $dism /Online /English /Enable-Feature "/FeatureName:$name" /All /NoRestart |
                        Tee-Object -FilePath $log -Append | Write-Host
                    if ($LASTEXITCODE -eq 3010) { $restart = $true }
                    elseif ($LASTEXITCODE -ne 0) { throw "DISM feature enablement failed for $name (exit $LASTEXITCODE); see .state\windows-features.log." }
                }
                elseif ($text -notmatch '(?m)^State : Enabled\s*$') {
                    throw "Unexpected state for $name. Inspect .state\windows-features.log; no reset will be attempted."
                }
            }
            @{ restart_required = $restart; checked_at = (Get-Date -Format o) } |
                ConvertTo-Json | Set-Content (Join-Path $State 'windows-features.json')
            if ($restart) { Write-Host 'Restart required. This script will NOT restart Windows.'; exit 3010 }
        } catch {
            $_ | Out-String | Set-Content (Join-Path $State 'windows-features-error.log')
            throw
        }
    }
    'Prerequisites' {
        $os = Get-CimInstance Win32_OperatingSystem
        if ([int]$os.BuildNumber -lt 22631) { throw 'Windows 11 build 22631 or later is required by this setup.' }
        if (-not ((Get-CimInstance Win32_Processor).VirtualizationFirmwareEnabled)) {
            throw 'Enable hardware virtualization in firmware before installing WSL 2.'
        }
        $shell = (Get-Process -Id $PID).Path
        Write-Host 'Windows will show a user-owned elevation prompt. No automatic reboot or license acceptance.'
        $features = Start-Process -FilePath $shell -Verb RunAs -PassThru -Wait -ArgumentList @(
            '-NoProfile', '-File', "`"$PSCommandPath`"", '-Stage', 'WindowsFeatures'
        )
        if ($features.ExitCode -eq 3010) {
            throw 'Windows features are enabled but require a manual restart. Save your work, restart when convenient, then rerun Prerequisites.'
        }
        if ($features.ExitCode -ne 0) {
            $errorLog = Join-Path $State 'windows-features-error.log'
            if (Test-Path -LiteralPath $errorLog) { Get-Content -LiteralPath $errorLog | Write-Host }
            throw "Windows feature installation did not complete (exit $($features.ExitCode)). Inspect .state\windows-features-error.log if present, or run WindowsFeatures in a user-opened administrator PowerShell to see the error. Do not assume features are installed."
        }
        $wslVersion = (& wsl.exe --version 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            $msiArch = if ($Architecture -eq 'arm64') { 'arm64' } else { 'x64' }
            $name = "wsl.3.0.5.0.$msiArch.msi"
            $installer = Get-SignedInstaller "https://github.com/microsoft/WSL/releases/download/3.0.5/$name" $name 'Microsoft Corporation'
            $process = Start-Process msiexec.exe -Wait -PassThru -ArgumentList @(
                '/i', "`"$installer`"", '/norestart', '/l*v', "`"$(Join-Path $State 'wsl-install.log')`""
            )
            if ($process.ExitCode -eq 3010) { throw 'WSL installation requires a manual restart; rerun Prerequisites afterward.' }
            if ($process.ExitCode -ne 0) { throw "WSL installer did not complete (exit $($process.ExitCode))." }
            Invoke-Native wsl.exe @('--version')
        } else { Write-Host $wslVersion }
        Invoke-Native wsl.exe @('--set-default-version', '2')
        & (Join-Path $Root 'Docker.ps1') -Stage Install
        Write-Host 'Prerequisite installers completed. Open Docker Desktop, review its license, choose Linux containers / WSL 2, and wait for engine readiness. No separate Ubuntu distribution is required.'
    }
    'Configure' {
        if (Test-Path -LiteralPath $EnvFile) {
            Get-Configuration | Out-Null
            Write-Host 'Existing configuration and secrets preserved.'
            break
        }
        $ramGiB = (Get-CimInstance Win32_OperatingSystem).TotalVisibleMemorySize / 1MB
        if ($ramGiB -lt 32) { throw 'This conservative 3B vision profile requires at least 32 GiB system RAM. No model has been downloaded.' }
        $nvidia = Get-Command nvidia-smi -ErrorAction SilentlyContinue
        if (-not $nvidia) { throw 'Install the OEM-supported NVIDIA Windows driver first.' }
        $memory = & $nvidia.Source --id=0 --query-gpu=memory.total --format=csv,noheader,nounits
        if ($LASTEXITCODE -ne 0 -or $memory -notmatch '^\s*\d+\s*$') { throw 'Cannot determine GPU 0 memory. Inspect NVIDIA devices before configuration.' }
        $gpuGiB = [double]$memory / 1024
        if ($gpuGiB -lt 24) { throw 'This conservative profile requires at least 24 GiB GPU-visible memory. Review a smaller model/profile explicitly.' }
        # Treat GPU memory close to physical RAM as shared; never add the two budgets.
        $utilization = if ($gpuGiB -ge $ramGiB * 0.8) { '0.35' } else { '0.60' }
        $key = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
        $webKey = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
        @(
            "CONTAINER_PLATFORM=linux/$Architecture"
            'VLLM_IMAGE=vllm/vllm-openai@sha256:9414f5df1338de778c66be720da38ab8adba45ec4454c211108571f02127a30f'
            "WEBUI_IMAGE=$(Get-WebUIImage $Root)"
            'MODEL_ID=Qwen/Qwen2.5-VL-3B-Instruct'
            'MODEL_REVISION=66285546d2b821cf421d4f5eb2576359d3770cd3'
            'GPU_DEVICE_ID=0'
            "GPU_MEMORY_UTILIZATION=$utilization"
            "INFERENCE_API_KEY=$key"
            "WEBUI_SECRET_KEY=$webKey"
            'ENABLE_SIGNUP=True'
        ) | Set-Content -LiteralPath $EnvFile -Encoding ascii
        $acl = [Security.AccessControl.FileSecurity]::new()
        $acl.SetAccessRuleProtection($true, $false)
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new('S-1-5-18'), 'FullControl', 'Allow'))
        Set-Acl -LiteralPath $EnvFile -AclObject $acl
        Write-Host 'Pinned configuration created; random secrets are protected by a user/SYSTEM-only file ACL. No image/model downloads yet.'
    }
    'Probe' { Invoke-GpuProbe }
    'Download' {
        $drive = Get-PSDrive -Name ([IO.Path]::GetPathRoot($Root).Substring(0, 1))
        if ($drive.Free -lt 55GB) { throw 'Keep at least 55 GiB free for images, extraction and the 7.5 GB checkpoint. Also check Docker disk-image capacity/location.' }
        Invoke-GpuProbe
        $config = Get-Configuration
        if ($config['MODEL_ID'] -ne 'Qwen/Qwen2.5-VL-3B-Instruct' -or
            $config['MODEL_REVISION'] -ne '66285546d2b821cf421d4f5eb2576359d3770cd3') {
            throw 'Automatic download is only approved for the pinned small vision model. Review memory, checkpoint size and kernels before changing models.'
        }
        Invoke-Compose @('run', '--rm', '--no-deps', 'tools', '/checks/download.py')
        @{ model = $config['MODEL_ID']; revision = $config['MODEL_REVISION']; completed_at = (Get-Date -Format o) } |
            ConvertTo-Json | Set-Content (Join-Path $State 'model-download.json')
    }
    'Start' {
        $config = Get-Configuration
        Assert-WebUIStartup $Root (Get-Docker) $config
        . (Join-Path $Root 'lan-network.ps1')
        Warn-LanStartup $Root
        Invoke-GpuProbe
        $config = Get-Configuration
        $receiptPath = Join-Path $State 'model-download.json'
        if (-not (Test-Path -LiteralPath $receiptPath)) { throw 'Run Download first. Startup uses offline mode and cannot fetch missing weights.' }
        $receipt = Get-Content -Raw $receiptPath | ConvertFrom-Json
        if ($receipt.model -ne $config['MODEL_ID'] -or $receipt.revision -ne $config['MODEL_REVISION']) {
            throw 'Downloaded model receipt does not match configuration.'
        }
        Invoke-Compose @('up', '-d', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '2400', 'inference', 'webui')
        Invoke-RestMethod 'http://127.0.0.1:3000/health' | Out-Null
        Write-Host 'Services are healthy at http://127.0.0.1:3000. Create the first administrator account yourself, then run LockSignup. Run Verify for end-to-end evidence.'
    }
    'Verify' {
        Assert-Docker
        $config = Get-Configuration
        $env:VERIFY_API_KEY = $config['INFERENCE_API_KEY']
        if ($WebUIToken) { $env:VERIFY_WEBUI_TOKEN = $WebUIToken }
        if ($DirectOnly) { $env:VERIFY_DIRECT_ONLY = '1' }
        try {
            $arguments = @('exec', '-T', '-e', 'VERIFY_API_KEY')
            if ($WebUIToken) { $arguments += @('-e', 'VERIFY_WEBUI_TOKEN') }
            if ($DirectOnly) { $arguments += @('-e', 'VERIFY_DIRECT_ONLY') }
            $arguments += @('inference', 'python3', '-')
            $output = Get-Content -Raw (Join-Path $Root 'checks\verify.py') |
                & (Get-Docker) compose --project-directory $Root --env-file $EnvFile -f $ComposeFile @arguments
            if ($LASTEXITCODE -ne 0) { throw 'End-to-end verification is incomplete or failed. See the exact assertion/output above.' }
            $receiptName = if ($DirectOnly) { 'direct-verification.json' } else { 'inference-verification.json' }
            $output | Set-Content (Join-Path $State $receiptName)
            $output
        } finally {
            Remove-Item Env:\VERIFY_API_KEY -ErrorAction SilentlyContinue
            Remove-Item Env:\VERIFY_WEBUI_TOKEN -ErrorAction SilentlyContinue
            Remove-Item Env:\VERIFY_DIRECT_ONLY -ErrorAction SilentlyContinue
        }
    }
    'LockSignup' {
        Assert-Docker
        Assert-WebUIStartup $Root (Get-Docker) (Get-Configuration)
        Invoke-Compose @('exec', '-T', 'webui', 'python3', '-c',
            'import sqlite3; c=sqlite3.connect("/app/backend/data/webui.db"); assert c.execute("select count(*) from user where role = ?", ("admin",)).fetchone()[0] > 0, "Create the administrator account first."')
        $lines = Get-Content -LiteralPath $EnvFile
        $lines -replace '^ENABLE_SIGNUP=.*$', 'ENABLE_SIGNUP=False' | Set-Content -LiteralPath $EnvFile -Encoding ascii
        Invoke-Compose @('up', '-d', '--no-deps', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '300', 'webui')
        Write-Host 'New account signup disabled. Existing users and administrator account preserved.'
    }
    'Stop' {
        Get-Configuration | Out-Null
        Invoke-Compose @('stop', 'webui', 'inference')
        Write-Host 'Services stopped; models, users, chats and secrets preserved.'
    }
}

#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'Configure', 'Guide', 'ShareRepository', 'ListDependencies', 'DownloadDependencies', 'Build', 'Start', 'BuildGraph', 'VerifyGraph', 'StartGraph', 'TuneBrowser', 'Verify', 'Stop')]
    [string]$Stage = 'Inspect',
    [ValidateSet('Core', 'Cad')]
    [string]$Variant,
    [string]$RepositoryPath,
    [switch]$AllowRestart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$State = Join-Path $Root '.state'
$EnvFile = Join-Path $Root '.env'
$TerminalEnv = Join-Path $State 'terminal.env'
$Architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
if (-not $IsWindows -or $Architecture -notin @('Arm64', 'X64')) {
    throw 'Use the Windows ARM64 or x64 bootstrap; no architecture emulation is installed.'
}
$Platform = if ($Architecture -eq 'Arm64') { 'linux/arm64' } else { 'linux/amd64' }

function Read-Environment {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Missing $Path. Run the matching Configure stage." }
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $values[$Matches[1]] = $Matches[2] }
    }
    return $values
}

function Write-PrivateFile {
    param([string]$Path, [string[]]$Lines)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType File -Path $Path | Out-Null }
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'Allow'))
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.SecurityIdentifier]::new('S-1-5-18'), 'FullControl', 'Allow'))
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]::new($Path), $acl)
    Set-Content -LiteralPath $Path -Value $Lines -Encoding utf8NoBOM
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
    if (-not $path) { throw 'Run Setup.ps1 Prerequisites and open Docker Desktop.' }
    $env:PATH = "$(Split-Path -Parent $path);$env:PATH"
    return $path
}

function Invoke-Compose {
    param([string[]]$Arguments, [string]$InputText)
    $docker = Get-Docker
    $baseArguments = @('compose', '--project-directory', $Root, '--env-file', $EnvFile,
        '--env-file', $TerminalEnv, '-f', (Join-Path $Root 'compose.yaml'),
        '-f', (Join-Path $Root 'compose.terminal.yaml'))
    if ((Read-Environment $TerminalEnv)['TERMINAL_REPOSITORY_PATH']) {
        $baseArguments += @('-f', (Join-Path $Root 'compose.repository.yaml'))
    }
    $access = Join-Path $State 'access.compose.json'
    if (Test-Path -LiteralPath $access) { $baseArguments += @('-f', $access) }
    $baseArguments += @('--progress', 'plain', '--profile', 'terminal')
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $InputText | & $docker @baseArguments @Arguments
    } else {
        & $docker @baseArguments @Arguments
    }
    if ($LASTEXITCODE -ne 0) { throw "Terminal Compose failed (exit $LASTEXITCODE). No data reset was performed." }
}

function Wait-Healthy {
    param([string]$Service)
    $id = Invoke-Compose @('ps', '-q', $Service)
    if (-not $id) { throw "$Service container was not created." }
    $deadline = [DateTime]::UtcNow.AddMinutes(4)
    do {
        $status = & (Get-Docker) inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' $id
        if ($LASTEXITCODE -ne 0) { throw "Cannot inspect $Service health." }
        if ($status -eq 'running healthy') { return }
        if ($status -match '^exited|^dead|unhealthy') { throw "$Service is $status. Inspect its logs locally; do not publish keys." }
        Start-Sleep -Seconds 4
    } while ([DateTime]::UtcNow -lt $deadline)
    throw "$Service did not become healthy within four minutes."
}

function Assert-NoQwenDownloadOrLoad {
    $docker = Get-Docker
    $downloads = & $docker ps -q --filter 'label=com.docker.compose.project=local-ai-server' `
        --filter 'label=com.docker.compose.service=qwen4-tools'
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect downloader state; recover Docker before building.' }
    if ($downloads) { throw 'Wait for the Qwen4 download to finish; CAD builds/startup are sequential.' }
    $inference = & $docker ps -q --filter 'label=com.docker.compose.project=local-ai-server' `
        --filter 'label=com.docker.compose.service=inference'
    if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect inference state.' }
    if ($inference) {
        $model = & $docker inspect --format '{{index .Config.Cmd 0}}' $inference
        if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect the active model without changing it.' }
        if ($model -match 'Qwen4') { throw 'Restore the small model before the CAD build/environment qualification; do not stress the Qwen4 host budget concurrently.' }
    }
    if ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB -lt 8GB) {
        throw 'Less than 8 GiB Windows memory is available; wait for host headroom.'
    }
}

function Get-CadWheels {
    param([switch]$ListOnly, [switch]$Offline)
    $runtime = Join-Path $Root 'cad-runtime'
    $wheelhouse = Join-Path $runtime 'wheels'
    New-Item -ItemType Directory -Path $wheelhouse -Force | Out-Null
    $lock = Get-Content -Raw -LiteralPath (Join-Path $runtime 'requirements.txt')
    $wheelArchitecture = if ($Architecture -eq 'Arm64') { 'aarch64' } else { 'x86_64' }
    $receipts = foreach ($package in [regex]::Matches($lock, '(?m)^([a-z0-9]+)==([0-9.]+)')) {
        $name = $package.Groups[1].Value
        $version = $package.Groups[2].Value
        if ($Offline) {
            $wheels = @(Get-ChildItem -LiteralPath $wheelhouse -File | Where-Object {
                $_.Name -match "^$([regex]::Escape($name))-$([regex]::Escape($version))-(cp312-cp312-manylinux.*$wheelArchitecture|py3-none-manylinux.*$wheelArchitecture|py3-none-any)\.whl$"
            })
            if ($wheels.Count -ne 1) { throw "Expected one cached Python 3.12/$wheelArchitecture wheel for $name $version; found $($wheels.Count). Build is offline." }
            $hash = (Get-FileHash -LiteralPath $wheels[0].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
            $packageLock = [regex]::Match($lock, "(?ms)^$([regex]::Escape($name))==$([regex]::Escape($version))\s.*?(?=^[a-z0-9]+==|\z)").Value
            if ($packageLock -notmatch [regex]::Escape("--hash=sha256:$hash")) {
                throw "Cached $name wheel differs from its package-specific pinned hash. No installation was performed."
            }
            [pscustomobject]@{ package = $name; version = $version; file = $wheels[0].Name; sha256 = $hash; source = 'approved local wheelhouse' }
            continue
        }
        $metadata = Invoke-RestMethod -Uri "https://pypi.org/pypi/$name/$version/json" -TimeoutSec 60
        $wheels = @($metadata.urls | Where-Object {
            $_.filename -match "^(.*)-(cp312-cp312-manylinux.*$wheelArchitecture|py3-none-manylinux.*$wheelArchitecture|py3-none-any)\.whl$"
        })
        if ($wheels.Count -ne 1) { throw "Expected one supported Python 3.12 wheel for $name/$wheelArchitecture; found $($wheels.Count)." }
        $wheel = $wheels[0]
        $hash = $wheel.digests.sha256
        if ($lock -notmatch [regex]::Escape("--hash=sha256:$hash")) {
            throw "PyPI wheel hash for $name does not match the pinned lock. Nothing was installed."
        }
        $url = [uri]$wheel.url
        if ($url.Scheme -ne 'https' -or $url.Host -ne 'files.pythonhosted.org') {
            throw "Unexpected package download host for $name."
        }
        $path = Join-Path $wheelhouse $wheel.filename
        $receipt = [pscustomobject]@{ package = $name; version = $version; file = $wheel.filename; sha256 = $hash; source = $url.AbsoluteUri }
        if ($ListOnly) {
            $receipt
            continue
        }
        if (-not (Test-Path -LiteralPath $path)) {
            $partial = "$path.partial"
            Invoke-WebRequest -Uri $url -OutFile $partial -TimeoutSec 300
            if ((Get-FileHash -LiteralPath $partial -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) {
                throw "Downloaded $name hash mismatch; partial file retained for inspection."
            }
            Move-Item -LiteralPath $partial -Destination $path
        }
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant() -ne $hash) {
            throw "Cached $name wheel differs from its pinned hash; no overwrite was performed."
        }
        $receipt
    }
    $receipts | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $State 'cad-wheel-download.json')
    if ($ListOnly) {
        $receipts | Format-List
        Write-Host 'Manual wheel list saved to .state\cad-wheel-download.json. Place these exact approved-download files in cad-runtime\wheels, then run Build to verify their hashes.'
    } else {
        Write-Host 'Python wheel hashes and platform filenames verified; the image installs this pinned set offline.'
    }
}

$config = Read-Environment $EnvFile
if ($config['CONTAINER_PLATFORM'] -ne $Platform) {
    throw 'Configuration architecture differs from this Windows machine. Preserve keys and review platform migration.'
}
$terminalConfig = if (Test-Path -LiteralPath $TerminalEnv) { Read-Environment $TerminalEnv } else { @{} }
if (-not $PSBoundParameters.ContainsKey('Variant')) {
    $Variant = if ($terminalConfig['TERMINAL_BUILD_TARGET'] -eq 'core') { 'Core' } else { 'Cad' }
}
$target = $Variant.ToLowerInvariant()
if ($Stage -in @('BuildGraph', 'VerifyGraph', 'StartGraph')) {
    . (Join-Path $Root 'cad-runtime\graph-maintenance.ps1')
    Invoke-GraphMaintenance -GraphStage $Stage -AllowRestart:$AllowRestart
    return
}
if ($Stage -in @('Build', 'Start', 'Verify') -and $terminalConfig['TERMINAL_BUILD_TARGET'] -ne $target) {
    throw "Run Configure -Variant $Variant before building, starting or verifying that variant. Existing service was not changed."
}

switch ($Stage) {
    'Inspect' {
        [pscustomobject]@{
            platform = $Platform
            configured = Test-Path -LiteralPath $TerminalEnv
            workspace_volume = 'local-ai-server-cad-workspace'
            access = 'Administrator only; no shared multi-user execution'
            variant = $Variant
            inference_changed = $false
        }
    }
    'Configure' {
        New-Item -ItemType Directory -Path $State -Force | Out-Null
        if (Test-Path -LiteralPath $TerminalEnv) {
            $key = (Read-Environment $TerminalEnv)['OPEN_TERMINAL_API_KEY']
            if ($key -notmatch '^[a-f0-9]{64}$') { throw 'Existing terminal key is invalid; it was not replaced.' }
        } else {
            $key = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
        }
        [object[]]$machines = @()
        if ($config['MACHINE_CONNECTIONS']) {
            $parsed = $config['MACHINE_CONNECTIONS'] | ConvertFrom-Json -AsHashtable -NoEnumerate
            if ($parsed -isnot [array]) { throw 'MACHINE_CONNECTIONS must be a JSON array; existing data was preserved.' }
            $machines = @($parsed)
        }
        $existing = @($machines | Where-Object { $_['id'] -eq 'cad-workspace' })
        if ($existing.Count -gt 1) { throw 'Duplicate CAD machine entries require manual review.' }
        if ($existing.Count -eq 1) {
            $machine = $existing[0]
            if ($machine['url'] -ne 'http://open-terminal:8000' -or $machine['key'] -ne $key -or
                @($machine['config']['access_grants']).Count -gt 0) {
                throw 'Existing CAD machine differs or has access grants. It was not overwritten.'
            }
        } else {
            $machines += @{
                id = 'cad-workspace'; name = 'Private CAD workspace'
                url = 'http://open-terminal:8000'; key = $key; auth_type = 'bearer'
                enabled = $true; config = @{ access_grants = @() }
            }
        }
        $machineJson = ConvertTo-Json -InputObject @($machines) -Depth 20 -Compress
        $machineJson = $machineJson.Replace('$', '\u0024').Replace('#', '\u0023')
        $lines = @(Get-Content -LiteralPath $EnvFile | Where-Object { $_ -notmatch '^MACHINE_CONNECTIONS=' })
        $retained = @()
        if (Test-Path -LiteralPath $TerminalEnv) {
            $retained = @(Get-Content -LiteralPath $TerminalEnv | Where-Object {
                $_ -notmatch '^(OPEN_TERMINAL_API_KEY|TERMINAL_BUILD_TARGET|TERMINAL_IMAGE)='
            })
        }
        Write-PrivateFile $TerminalEnv (@(
            "OPEN_TERMINAL_API_KEY=$key"
            "TERMINAL_BUILD_TARGET=$target"
            "TERMINAL_IMAGE=local-ai-server/cad-terminal:0.19.4-${target}1"
        ) + $retained)
        Write-PrivateFile $EnvFile ($lines + "MACHINE_CONNECTIONS=$machineJson")
        Write-Host 'Private stable key and administrator-only machine connection configured. Running services are unchanged until Start.'
    }
    'ShareRepository' {
        if (-not $RepositoryPath -or -not [IO.Path]::IsPathFullyQualified($RepositoryPath) -or
            -not (Test-Path -LiteralPath $RepositoryPath -PathType Container)) {
            throw 'Supply an existing absolute repository folder with -RepositoryPath.'
        }
        $resolved = (Get-Item -LiteralPath $RepositoryPath).FullName
        if ($resolved -eq [IO.Path]::GetPathRoot($resolved) -or $resolved -match "['`r`n`$]" -or
            (Get-Item -LiteralPath $resolved).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'A drive root, reparse point or path containing quote/newline/dollar characters cannot be shared.'
        }
        $lines = @(Get-Content -LiteralPath $TerminalEnv | Where-Object {
            $_ -notmatch '^TERMINAL_REPOSITORY_PATH='
        })
        Write-PrivateFile $TerminalEnv ($lines + "TERMINAL_REPOSITORY_PATH='$resolved'")
        Invoke-Compose @('config', '--quiet')
        Invoke-Compose @('up', '-d', '--no-deps', '--no-build', '--pull', 'never', 'open-terminal')
        Wait-Healthy 'open-terminal'
        Write-Host 'The designated repository is read/write at /workspace/solid-sidekick. Only the terminal was recreated; inference and persistent workspaces are preserved.'
    }
    'Guide' {
        Wait-Healthy 'open-terminal'
        $text = (Get-Content -Raw -LiteralPath (Join-Path $Root 'cad-runtime\AGENTS.md')).Replace("`r`n", "`n")
        $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
        $script = @"
import base64
from pathlib import Path
p = Path('/workspace/cad/AGENTS.md')
text = base64.b64decode('$encoded').decode('utf-8')
if p.exists():
    existing = p.read_text()
    if existing != text:
        if existing.startswith('# Local AI CAD execution environment\n') and text.startswith(existing):
            with p.open('a') as f:
                f.write(text[len(existing):])
        else:
            raise RuntimeError('Existing workspace AGENTS.md differs; preserve it and review before merging. Only append-only guidance upgrades are automatic.')
else:
    with p.open('x') as f:
        f.write(text)
assert p.read_text() == text
print('Persistent CAD environment guidance verified; toolkit installation and qualification are unchanged.')
"@
        Invoke-Compose -Arguments @('exec', '-T', 'open-terminal', 'python3', '-') -InputText $script
    }
    'Build' {
        Assert-NoQwenDownloadOrLoad
        Read-Environment $TerminalEnv | Out-Null
        if ($Variant -eq 'Cad') { Get-CadWheels -Offline }
        Invoke-Compose @('config', '--quiet')
        Invoke-Compose @('build', 'open-terminal')
    }
    'DownloadDependencies' {
        Assert-NoQwenDownloadOrLoad
        Get-CadWheels
    }
    'ListDependencies' { Get-CadWheels -ListOnly }
    'Start' {
        Assert-NoQwenDownloadOrLoad
        Read-Environment $TerminalEnv | Out-Null
        Invoke-Compose @('up', '-d', '--no-deps', '--no-build', '--pull', 'never', 'open-terminal', 'webui')
        Wait-Healthy 'open-terminal'
        Wait-Healthy 'webui'
        Write-Host "Private $Variant terminal and WebUI are healthy; inference was not recreated. Run Verify. Core does not install or qualify CAD dependencies."
    }
    'TuneBrowser' {
        $docker = Get-Docker
        $id = Invoke-Compose @('ps', '-q', 'open-terminal')
        if (-not $id) { throw 'Start the private terminal before tuning its live CPU scheduling.' }
        $inspection = @(& $docker inspect $id | ConvertFrom-Json)[0]
        if ($LASTEXITCODE -ne 0 -or $inspection.HostConfig.NanoCpus -ne 4000000000) {
            throw 'This tuning stage requires the tested four-CPU quota; no resource setting changed.'
        }
        $effective = & $docker exec $id cat /sys/fs/cgroup/cpuset.cpus.effective
        if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect effective container CPU availability.' }
        $expandCpuSet = {
            param([string]$CpuSet)
            foreach ($part in $CpuSet.Trim().Split(',')) {
                if ($part -match '^(\d+)-(\d+)$') { [int]$Matches[1]..[int]$Matches[2] }
                elseif ($part -match '^\d+$') { [int]$part }
                else { throw 'Unrecognized Linux CPU set. Review scheduling manually.' }
            }
        }
        $available = @(& $expandCpuSet $effective)
        if ($available.Count -lt 4) { throw 'Fewer than four CPUs are available; this measured tuning profile does not apply.' }
        $selected = ($available | Select-Object -First 4) -join ','
        $restore = if ($inspection.HostConfig.CpusetCpus) { $inspection.HostConfig.CpusetCpus } else { $effective }
        $persisted = $false
        try {
            & $docker update --cpuset-cpus $selected $id | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Live CPU affinity update failed.' }
            $actual = & $docker exec $id cat /sys/fs/cgroup/cpuset.cpus.effective
            if ($LASTEXITCODE -ne 0) { throw 'Cannot verify the live CPU affinity update.' }
            $actualCpus = @(& $expandCpuSet $actual)
            if (($actualCpus -join ',') -ne $selected) { throw 'Effective CPU affinity differs from the requested set.' }
            $retained = @(Get-Content -LiteralPath $TerminalEnv | Where-Object { $_ -notmatch '^TERMINAL_CPUSET=' })
            Write-PrivateFile $TerminalEnv ($retained + "TERMINAL_CPUSET=$selected")
            $persisted = $true
            [ordered]@{ checked_at = (Get-Date -Format o); cpus = $actual
                quota_cpus = 4; terminal_restarted = $false; inference_changed = $false } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $State 'terminal-browser-scheduling.json')
            Write-Host "Terminal scheduling bounded to CPUs $actual with the existing four-CPU quota. No service restarted."
        } finally {
            if (-not $persisted) {
                & $docker update --cpuset-cpus $restore $id | Out-Null
                if ($LASTEXITCODE -ne 0) { throw 'Could not restore the previous CPU availability.' }
            }
        }
    }
    'Verify' {
        Wait-Healthy 'open-terminal'
        $output = Invoke-Compose -Arguments @('exec', '-T', 'open-terminal', 'python3', '-') `
            -InputText (Get-Content -Raw -LiteralPath (Join-Path $Root 'checks\verify-terminal.py'))
        $output | Set-Content -LiteralPath (Join-Path $State "terminal-$target-verification.json")
        $output
        Write-Host 'Terminal environment checks passed. Run the signed-in verify-terminal-webui.js check separately; this does not qualify the agent.'
    }
    'Stop' {
        Invoke-Compose @('stop', 'open-terminal')
        Write-Host 'Terminal stopped; CAD/home volumes, machine configuration and inference are preserved.'
    }
}

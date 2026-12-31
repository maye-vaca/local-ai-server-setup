#Requires -Version 7.2
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'docker-setup.ps1')

function Test-WslAdministrator {
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-WslArchitecture {
    param([string]$Architecture=[Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString(),
        [bool]$Windows=$IsWindows)
    if (-not $Windows) { throw 'WSL prerequisites require Windows 11 ARM64 or x64.' }
    switch ($Architecture) {
        'Arm64' { 'arm64' }
        'X64' { 'x64' }
        default { throw 'WSL prerequisites require native Windows ARM64 or x64; no emulation installed.' }
    }
}

function Get-WslHost {
    $architecture = Get-WslArchitecture
    $os = Get-CimInstance Win32_OperatingSystem
    if ([int]$os.BuildNumber -lt 22631 -or [int]$os.ProductType -ne 1) {
        throw 'This server setup requires serviced Windows 11 build 22631+; Windows Server is not supported.'
    }
    $processors = @(Get-CimInstance Win32_Processor)
    $hypervisor = (Get-CimInstance Win32_ComputerSystem).HypervisorPresent -eq $true
    if (-not $processors.Count) { throw 'Firmware virtualization/SLAT metadata unavailable; inspect OEM firmware manually.' }
    foreach ($cpu in $processors) {
        foreach ($field in @('VirtualizationFirmwareEnabled','SecondLevelAddressTranslationExtensions')) {
            if ($cpu.$field -ne $true -and -not $hypervisor) {
                throw 'Firmware virtualization/SLAT is off or unknown. Enable supported virtualization in OEM firmware (or nested virtualization on the host), then recheck. No BIOS change was made.'
            }
        }
    }
    if (-not $os.LastBootUpTime) { throw 'Cannot determine boot time for safe restart/resume tracking.' }
    if ($os.TotalVisibleMemorySize * 1KB -lt 8GB) { throw 'At least 8 GiB Windows usable RAM is required for this Docker server setup.' }
    [pscustomobject]@{ architecture=$architecture; build=[string]$os.BuildNumber;
        boot_time=([datetime]$os.LastBootUpTime).ToUniversalTime().ToString('o');
        windows_memory_bytes=[long]($os.TotalVisibleMemorySize * 1KB);
        virtualization= $(if($hypervisor){'Windows reports an active hypervisor; WSL runtime still needs separate qualification'}
            else{'Firmware virtualization and SLAT reported enabled'}) }
}

function Get-WslExecutable {
    $command = Get-Command wsl.exe -ErrorAction SilentlyContinue
    if ($command) { $command.Source }
}

function Get-WslVersion {
    $exe = Get-WslExecutable
    if (-not $exe) { return $null }
    $result = Invoke-DockerCommand $exe @('--version') 15
    if ($result.TimedOut) { throw 'WSL version inspection timed out within 15s; no installation assumed or attempted.' }
    if ($result.ExitCode -ne 0) {
        Write-Warning "WSL --version unavailable (exit $($result.ExitCode)); inspection is unqualified. Explicit Apply can bootstrap the signed pinned runtime after feature checks."
        return $null
    }
    # The shared runner decodes wsl.exe UTF-16; tolerate old NUL-interleaved captures.
    $first = (($result.Output -replace "`0",'') -split '\r?\n') | Where-Object { $_.Trim() } | Select-Object -First 1
    if (-not $first -or $first -notmatch ':\s*(\d+\.\d+\.\d+(?:\.\d+)?)\s*$') {
        throw 'WSL returned an unrecognized version record; no silent upgrade or success assumption.'
    }
    [version]$Matches[1]
}

function Get-WslDefaultVersion {
    $path = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss'
    if (Test-Path -LiteralPath $path) {
        $settings = Get-ItemProperty -LiteralPath $path
        if ($settings.PSObject.Properties.Name -contains 'DefaultVersion') { [int]$settings.DefaultVersion }
    }
}

function Get-WslFeatureState {
    param([ValidateSet('Microsoft-Windows-Subsystem-Linux','VirtualMachinePlatform')][string]$Name)
    if (Test-WslAdministrator) {
        $result = Invoke-DockerCommand (Join-Path $env:windir 'System32\dism.exe') `
            @('/Online','/English','/Get-FeatureInfo',"/FeatureName:$Name") 60
        if ($result.ExitCode -ne 0) { throw "DISM inspection failed for $Name (exit $($result.ExitCode)); no feature assumption." }
        if ($result.Output -notmatch '(?m)^State\s*:\s*(Enabled|Disabled(?: with Payload Removed)?|Enable Pending|Disable Pending)\s*$') {
            throw "Unrecognized DISM state for $Name; inspect Windows servicing before applying."
        }
        if ($Matches[1].StartsWith('Disabled')) { 'Disabled' } else { $Matches[1] }
    } else {
        $feature = Get-CimInstance Win32_OptionalFeature -Filter "Name='$Name'"
        if (-not $feature) { throw "Cannot inspect $Name; rerun Inspect in administrator PowerShell." }
        switch ([int]$feature.InstallState) {
            1 { 'Enabled' }
            2 { 'Disabled' }
            3 { 'Disabled' }
            default { throw "Unknown $Name state; rerun Inspect in administrator PowerShell." }
        }
    }
}

function Get-WslMemoryAssessment {
    param([long]$WindowsBytes, [string]$Path = (Join-Path $env:USERPROFILE '.wslconfig'))
    $limit = $null
    $unknown = $false
    $notes = [Collections.Generic.List[string]]::new()
    if ($WindowsBytes -lt 32GB) { $notes.Add('Current small-model Configure requires at least 32 GiB Windows usable RAM.') }
    if (Test-Path -LiteralPath $Path) {
        $section = ''
        $entries = @()
        foreach ($line in Get-Content -LiteralPath $Path) {
            if ($line -match '^\s*\[([^\]]+)\]\s*(?:[#;].*)?$') { $section=$Matches[1] }
            elseif ($section -ieq 'wsl2' -and $line -match '^\s*memory\s*=\s*(.*?)\s*$') { $entries += $Matches[1] }
        }
        if ($entries.Count -eq 1 -and $entries[0] -match '^(\d+)\s*(GB|MB)\s*(?:[#;].*)?$') {
            $limit = [long]$Matches[1] * $(if($Matches[2] -ieq 'GB'){1GB}else{1MB})
        } elseif ($entries.Count) {
            $unknown=$true
            $notes.Add('Existing .wslconfig memory setting is ambiguous/unrecognized; review it manually. File preserved.')
        }
    }
    $estimate = if ($unknown) { $null } elseif ($null -ne $limit) { $limit } else { [long]($WindowsBytes / 2) }
    if ($null -ne $estimate -and $estimate -lt 31GB) {
        $notes.Add('Configured/estimated WSL ceiling is below Qwen4 required 31 GiB total / 28 GiB available. Review Windows headroom and .wslconfig manually before Qwen4.')
    }
    if ($null -ne $limit -and $limit -gt $WindowsBytes) {
        $notes.Add('Existing .wslconfig limit exceeds Windows usable memory; review host headroom manually. File preserved.')
    }
    $notes.Add('Memory estimate is not actual Docker/Linux availability or GPU allocation; Probe/Qwen4 checks remain required. No .wslconfig change or WSL shutdown performed.')
    [pscustomobject]@{configured_limit_bytes=$limit;estimated_ceiling_bytes=$estimate;notes=@($notes)}
}

function Get-WslSnapshot {
    param([string]$State)
    $hostInfo = Get-WslHost
    $features = @{}
    foreach ($name in @('Microsoft-Windows-Subsystem-Linux','VirtualMachinePlatform')) {
        $features[$name] = Get-WslFeatureState $name
    }
    $pending = @($features.Values | Where-Object { $_ -match 'Pending' }).Count -gt 0
    $receipt = Join-Path $State 'wsl-prerequisites.json'
    if (Test-Path -LiteralPath $receipt) {
        $prior = Get-Content -Raw -LiteralPath $receipt | ConvertFrom-Json
        if ($prior.restart_required -and
            ([datetime]$prior.boot_time).ToUniversalTime().Ticks -eq
                ([datetime]$hostInfo.boot_time).ToUniversalTime().Ticks) { $pending=$true }
    }
    $version = Get-WslVersion
    [pscustomobject]@{host_info=$hostInfo;features=$features;version=$version;
        compatible=($null -ne $version -and $version -ge [version]'2.1.5');
        default_version=(Get-WslDefaultVersion);restart_required=$pending;
        memory=(Get-WslMemoryAssessment $hostInfo.windows_memory_bytes)}
}

function Write-WslResult {
    param([string]$State, $HostInfo, [bool]$Restart, [bool]$Ready, [string]$Scope)
    $null = New-Item -ItemType Directory -Path $State -Force
    $result = [pscustomobject]@{checked_at=[datetime]::UtcNow.ToString('o');boot_time=$HostInfo.boot_time;
        restart_required=$Restart;ready=$Ready;scope=$Scope;
        resume= $(if($Restart){'Save work, restart Windows manually, then rerun WSL.ps1 -Stage Apply. No automatic reboot.'}
            else{'No distro conversion, Docker operation, GPU allocation or runtime qualification performed.'})}
    $result | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $State 'wsl-prerequisites.json')
    $result
}

function Get-WslInstaller {
    param([ValidateSet('arm64','x64')][string]$Architecture)
    $hash = if ($Architecture -eq 'arm64') {'0596d4e3f4df1d7c78eed39ac83576863a9fd663c90fac35f76ba7d2c8d79157'}
        else {'2313efc5873e3f8552f42e77f950fabd913c0289078fa89d2100f3421a525eaa'}
    [pscustomobject]@{url="https://github.com/microsoft/WSL/releases/download/3.0.5/wsl.3.0.5.0.$Architecture.msi";
        sha256=$hash;version='3.0.5.0'}
}

function Receive-WslInstaller {
    param([uri]$Url, [string]$Path)
    if ($Url.AbsoluteUri -cnotmatch '^https://github.com/microsoft/WSL/releases/download/3\.0\.5/wsl\.3\.0\.5\.0\.(arm64|x64)\.msi$') {
        throw 'WSL acquisition requires the exact official pinned HTTPS release URL.'
    }
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect=$false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout=[TimeSpan]::FromMinutes(10)
    $deadline=[Threading.CancellationTokenSource]::new([TimeSpan]::FromMinutes(10))
    try {
        for ($redirect=0; $redirect -le 5; $redirect++) {
            if ($Url.Scheme -ne 'https' -or $Url.UserInfo -or -not $Url.IsDefaultPort -or
                $Url.Host -notin @('github.com','release-assets.githubusercontent.com','objects.githubusercontent.com')) {
                throw 'WSL redirect must remain on approved official HTTPS asset hosts.'
            }
            $response=$client.GetAsync($Url,[Net.Http.HttpCompletionOption]::ResponseHeadersRead,$deadline.Token).GetAwaiter().GetResult()
            try {
                if ([int]$response.StatusCode -in @(301,302,303,307,308)) {
                    if (-not $response.Headers.Location) { throw 'WSL redirect has no location.' }
                    $Url=[uri]::new($Url,$response.Headers.Location)
                    continue
                }
                $null=$response.EnsureSuccessStatusCode()
                $file=[IO.File]::Open($Path,[IO.FileMode]::CreateNew)
                try { $response.Content.CopyToAsync($file,$deadline.Token).GetAwaiter().GetResult() }
                finally { $file.Dispose() }
                return
            } finally { $response.Dispose() }
        }
        throw 'WSL acquisition exceeded five redirects.'
    } finally { $deadline.Dispose();$client.Dispose();$handler.Dispose() }
}

function Assert-WslInstaller {
    param([string]$Path, [string]$Hash)
    $signature=Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
        $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
        throw 'WSL MSI requires Valid Microsoft Corporation Authenticode; no installation performed.'
    }
    if ((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() -cne $Hash) {
        throw 'WSL MSI differs from its public pinned SHA256; no installation performed.'
    }
}

function Install-WslRuntime {
    param([string]$State, $HostInfo)
    $pin=Get-WslInstaller $HostInfo.architecture
    $null=New-Item -ItemType Directory -Path $State -Force
    $temp=Join-Path $State ('wsl-temp-'+[guid]::NewGuid().ToString('N'))
    $installer=Join-Path $temp 'wsl.msi'
    try {
        New-DockerPrivateDirectory $temp
        Receive-WslInstaller ([uri]$pin.url) $installer
        Assert-WslInstaller $installer $pin.sha256
        $null=New-Item -ItemType Directory -Path $State -Force
        $log=Join-Path $State ('wsl-install-'+[guid]::NewGuid().ToString('N')+'.log')
        Assert-WslInstaller $installer $pin.sha256
        $result=Invoke-DockerCommand (Join-Path $env:windir 'System32\msiexec.exe') `
            @('/i',$installer,'/passive','/norestart','REBOOT=ReallySuppress','/l*v',$log) 600
        if ($result.ExitCode -notin @(0,3010)) {
            throw "WSL installation failed/timed out (exit $($result.ExitCode)); inspect its .state installer log. No runtime success assumed."
        }
        @{url=$pin.url;sha256=$pin.sha256;publisher='Microsoft Corporation';exit_code=$result.ExitCode;
            acquired_at=[datetime]::UtcNow.ToString('o')} | ConvertTo-Json |
            Set-Content -LiteralPath (Join-Path $State ('wsl-acquisition-'+[guid]::NewGuid().ToString('N')+'.json'))
        $result.ExitCode -eq 3010
    } finally {
        if (Test-Path -LiteralPath $installer) { Remove-Item -LiteralPath $installer }
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp }
    }
}

function Test-WslPrerequisites {
    param([string]$State)
    $snapshot=Get-WslSnapshot $State
    foreach ($note in $snapshot.memory.notes) { Write-Warning $note }
    if ($snapshot.restart_required) { return Write-WslResult $State $snapshot.host_info $true $false 'restart-required' }
    if (@($snapshot.features.Values | Where-Object { $_ -ne 'Enabled' }).Count -or
        -not $snapshot.compatible -or $snapshot.default_version -ne 2) {
        throw 'WSL prerequisites incomplete. Run Inspect, then explicit Apply; compatible installs/distros will be retained.'
    }
    $exe=Get-WslExecutable
    $status=Invoke-DockerCommand $exe @('--status') 15
    if ($status.ExitCode -ne 0) {
        throw "WSL status failed/timed out (exit $($status.ExitCode)); check pending reboot, firmware/SLAT and hypervisor launch settings. No distro started or Docker restarted."
    }
    Write-WslResult $State $snapshot.host_info $false $true 'configured-metadata-only'
}

function Install-WslPrerequisites {
    param([string]$State, [switch]$FeaturesOnly, [switch]$SystemOnly)
    if (-not (Test-WslAdministrator)) {
        throw 'Apply requires administrator PowerShell or explicit WSL.ps1 -Stage Apply -Elevate. No Windows feature/install change performed.'
    }
    $snapshot=Get-WslSnapshot $State
    foreach ($note in $snapshot.memory.notes) { Write-Warning $note }
    if ($snapshot.restart_required) { return Write-WslResult $State $snapshot.host_info $true $false 'restart-required' }
    $restart=$false
    foreach ($name in @('Microsoft-Windows-Subsystem-Linux','VirtualMachinePlatform')) {
        if ($snapshot.features[$name] -eq 'Enabled') { continue }
        $result=Invoke-DockerCommand (Join-Path $env:windir 'System32\dism.exe') `
            @('/Online','/English','/Enable-Feature',"/FeatureName:$name",'/All','/NoRestart') 600
        if ($result.ExitCode -notin @(0,3010)) { throw "DISM enablement failed/timed out for $name (exit $($result.ExitCode)); no ready state." }
        $featureState=Get-WslFeatureState $name
        if ($featureState -match 'Pending' -or $result.ExitCode -eq 3010) {
            $restart=$true
            $null=Write-WslResult $State $snapshot.host_info $true $false 'restart-required'
        }
        elseif ($featureState -ne 'Enabled') { throw "DISM did not enable $name; no ready state." }
    }
    if ($restart) { return Write-WslResult $State $snapshot.host_info $true $false 'restart-required' }
    if ($FeaturesOnly) { return Write-WslResult $State $snapshot.host_info $false $false 'features-only' }
    if (-not $snapshot.compatible) {
        if (Install-WslRuntime $State $snapshot.host_info) {
            return Write-WslResult $State $snapshot.host_info $true $false 'restart-required'
        }
        $version=Get-WslVersion
        if ($null -eq $version -or $version -lt [version]'2.1.5') { throw 'Installed WSL did not meet minimum2.1.5; no ready state.' }
    }
    if ($SystemOnly) { return Write-WslResult $State $snapshot.host_info $false $false 'system-only' }
    Complete-WslUserPrerequisites $State
}

function Complete-WslUserPrerequisites {
    param([string]$State)
    $snapshot=Get-WslSnapshot $State
    if ($snapshot.restart_required) { return Write-WslResult $State $snapshot.host_info $true $false 'restart-required' }
    if (-not $snapshot.compatible -or @($snapshot.features.Values | Where-Object { $_ -ne 'Enabled' }).Count) {
        throw 'System prerequisites incomplete; no user default changed.'
    }
    foreach ($note in $snapshot.memory.notes) { Write-Warning $note }
    if ($snapshot.default_version -ne 2) {
        $result=Invoke-DockerCommand (Get-WslExecutable) @('--set-default-version','2') 15
        if ($result.ExitCode -ne 0) { throw "WSL default-version change failed/timed out (exit $($result.ExitCode)); existing distros untouched." }
    }
    Test-WslPrerequisites $State
}

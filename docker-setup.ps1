#Requires -Version 7.2
Set-StrictMode -Version Latest

function Invoke-DockerCommand {
    param([string]$File, [string[]]$Arguments, [int]$TimeoutSeconds = 15)
    $start = [Diagnostics.ProcessStartInfo]::new($File)
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    if ([IO.Path]::GetFileName($File) -ieq 'wsl.exe') {
        $start.StandardOutputEncoding = [Text.Encoding]::Unicode
        $start.StandardErrorEncoding = [Text.Encoding]::Unicode
    }
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            $process.Kill($true)
            $process.WaitForExit()
            return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }
        # Do not expose stderr: Compose diagnostics can include interpolated credentials.
        $null = $errors.GetAwaiter().GetResult()
        return [pscustomobject]@{
            ExitCode = $process.ExitCode
            Output = $output.GetAwaiter().GetResult()
            TimedOut = $false
        }
    } finally { $process.Dispose() }
}

function Get-DockerInstallation {
    $command = Get-Command docker -ErrorAction SilentlyContinue
    $candidates = @(
        "$env:LOCALAPPDATA\Programs\DockerDesktop\resources\bin\docker.exe",
        "$env:ProgramFiles\Docker\Docker\resources\bin\docker.exe"
    )
    if ($command) { $candidates = @($command.Source) + $candidates }
    foreach ($path in $candidates) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $desktop = Join-Path (Split-Path (Split-Path (Split-Path $path -Parent) -Parent) -Parent) 'Docker Desktop.exe'
        if (-not (Test-Path -LiteralPath $desktop -PathType Leaf)) {
            throw 'An existing Docker CLI is not a recognized Docker Desktop installation. Resolve PATH or select a supported Desktop install; no replacement was attempted.'
        }
        return [pscustomobject]@{ Cli = $path; DesktopVersion = (Get-Item -LiteralPath $desktop).VersionInfo.ProductVersion }
    }
    return $null
}

function Assert-DockerHost {
    $arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
    if (-not $IsWindows -or $arch -notin @('Arm64', 'X64')) {
        throw 'Docker bootstrap supports Windows ARM64 or x64 only; no emulation is installed.'
    }
    $os = Get-CimInstance Win32_OperatingSystem
    if ([int]$os.BuildNumber -lt 22631 -or [int]$os.ProductType -ne 1) {
        throw 'This setup requires supported Windows 11 build 22631+ (not Windows Server). Check Microsoft servicing status and Docker requirements before installation.'
    }
    $cpu = @(Get-CimInstance Win32_Processor)
    if ($cpu.VirtualizationFirmwareEnabled -contains $false -or
        $cpu.SecondLevelAddressTranslationExtensions -contains $false) {
        throw 'Enable firmware virtualization/SLAT or nested virtualization before using WSL 2. No firmware settings were changed.'
    }
    if ($os.TotalVisibleMemorySize * 1KB -lt 8GB) { throw 'Docker Desktop requires at least 8 GiB system RAM; model requirements are separate.' }
    $server = Get-CimInstance Win32_Service -Filter "Name='LanmanServer'"
    if (-not $server -or $server.StartMode -ne 'Auto') {
        throw 'Windows Server service (LanmanServer) must have Automatic startup. Ask your administrator to enable it; no service setting was changed.'
    }
    $wsl = Invoke-DockerCommand 'wsl.exe' @('--version')
    if ($wsl.ExitCode -ne 0 -or $wsl.Output -notmatch '\b(\d+\.\d+\.\d+)(?:\.\d+)?\b' -or
        [version]$Matches[1] -lt [version]'2.1.5') {
        throw 'WSL 2.1.5+ is required. Run Setup.ps1 -Stage Prerequisites or review wsl --version / wsl --update and Windows WSL/VirtualMachinePlatform features. Restart manually if requested.'
    }
    return [pscustomobject]@{
        Architecture = if ($arch -eq 'Arm64') { 'arm64' } else { 'amd64' }
        OS = 'Windows'; Build = [string]$os.BuildNumber; WslVersion = $Matches[1]
    }
}

function Assert-DockerInstallerSignature {
    param($Signature)
    if ($Signature.Status -ne 'Valid' -or -not $Signature.SignerCertificate) {
        throw 'Docker installer rejected before execution: Authenticode must be Valid.'
    }
    $subject = $Signature.SignerCertificate.Subject
    if ($subject -notmatch '(?:^|,\s*)O=(?:"Docker Inc\.?"|Docker Inc\.?)(?:,|$)') {
        throw 'Docker installer rejected before execution: signing organization is not approved Docker Inc.'
    }
    return 'Docker Inc'
}

function Get-DockerInstallerUrl {
    param([ValidateSet('arm64','amd64')][string]$Architecture)
    return "https://desktop.docker.com/win/main/$Architecture/Docker%20Desktop%20Installer.exe"
}

function Receive-DockerInstaller {
    param([uri]$Url, [string]$Path)
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromMinutes(20)
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromMinutes(20))
    try {
        for ($redirect = 0; $redirect -le 5; $redirect++) {
            if ($Url.Scheme -ne 'https' -or $Url.Host -ne 'desktop.docker.com' -or $Url.UserInfo -or -not $Url.IsDefaultPort) {
                throw 'Installer acquisition rejected: HTTPS on the official desktop.docker.com host is required, including redirects.'
            }
            $response = $client.GetAsync($Url, [Net.Http.HttpCompletionOption]::ResponseHeadersRead, $deadline.Token).GetAwaiter().GetResult()
            try {
                if ([int]$response.StatusCode -in @(301,302,303,307,308)) {
                    if (-not $response.Headers.Location) { throw 'Docker download redirect is missing a location.' }
                    $Url = [uri]::new($Url, $response.Headers.Location)
                    continue
                }
                $null = $response.EnsureSuccessStatusCode()
                $file = [IO.File]::Open($Path, [IO.FileMode]::CreateNew)
                try { $response.Content.CopyToAsync($file, $deadline.Token).GetAwaiter().GetResult() } finally { $file.Dispose() }
                return
            } finally { $response.Dispose() }
        }
        throw 'Docker download exceeded five redirects.'
    } finally { $deadline.Dispose(); $client.Dispose(); $handler.Dispose() }
}

function New-DockerPrivateDirectory {
    param([string]$Path)
    $null = New-Item -ItemType Directory -Path $Path
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User,
        [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

function Invoke-DockerInstaller {
    param([string]$Path)
    Write-Host 'Choose per-user installation and WSL 2 in the Docker installer. License acceptance and any elevation remain your decisions.'
    return (Start-Process -FilePath $Path -Wait -PassThru).ExitCode
}

function Install-DockerDesktop {
    param([string]$State, $HostInfo)
    if (Get-DockerInstallation) {
        Write-Host 'Existing Docker Desktop retained. Use Docker.ps1 Verify for compatibility; no download, upgrade or reset.'
        return
    }
    $temp = Join-Path ([IO.Path]::GetTempPath()) ("local-ai-docker-" + [guid]::NewGuid().ToString('N'))
    $installer = Join-Path $temp 'Docker Desktop Installer.exe'
    try {
        New-DockerPrivateDirectory $temp
        $url = Get-DockerInstallerUrl $HostInfo.Architecture
        $acquired = [datetime]::UtcNow.ToString('o')
        Receive-DockerInstaller ([uri]$url) $installer
        $publisher = Assert-DockerInstallerSignature (Get-AuthenticodeSignature -LiteralPath $installer)
        $hash = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
        # Verify again immediately before execution; SHA256 is provenance, not authentication.
        $null = Assert-DockerInstallerSignature (Get-AuthenticodeSignature -LiteralPath $installer)
        if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant() -cne $hash) {
            throw 'Docker installer changed after verification; execution refused.'
        }
        $exitCode = Invoke-DockerInstaller $installer
        if ($exitCode -in @(0,3010,1641)) {
            $null = New-Item -ItemType Directory -Path $State -Force
            [ordered]@{ acquired_at = $acquired; official_url = $url; sha256 = $hash; signature_publisher = $publisher } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $State ("docker-acquisition-" + [guid]::NewGuid().ToString('N') + '.json'))
        }
        if ($exitCode -in @(3010,1641)) {
            throw "Docker installer requested restart (exit $exitCode). Restart manually and rerun; no reboot was initiated by this script."
        }
        if ($exitCode -ne 0) { throw "Docker installer failed/cancelled (exit $exitCode). No success receipt written; review the installer UI." }
        if (-not (Get-DockerInstallation)) { throw 'Installer returned zero but Docker Desktop was not found. No successful-install receipt written.' }
        Write-Host 'Installer completed, not yet runtime-qualified. Open Docker Desktop, review its license, then run Docker.ps1 Verify.'
    } finally {
        if (Test-Path -LiteralPath $installer) { Remove-Item -LiteralPath $installer }
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp }
    }
}

function Test-DockerRuntime {
    param($Installation, [string]$Architecture, [int]$ReadinessSeconds = 120, [int]$PollSeconds = 5)
    if ($env:DOCKER_HOST) { throw 'Docker compatibility: DOCKER_HOST overrides the local Desktop engine. Remove the override explicitly before verification; no remote engine was contacted.' }
    $context = Invoke-DockerCommand $Installation.Cli @('context','inspect','--format','{{.Endpoints.docker.Host}}')
    if ($context.ExitCode -ne 0 -or $context.Output.Trim() -notmatch '^npipe:/{2,}\./pipe/dockerDesktopLinuxEngine$') {
        throw 'Docker compatibility: select the local desktop-linux context explicitly. A remote/default engine is not proof of this machine setup.'
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $engine = $null
    do {
        $remaining = $ReadinessSeconds - $clock.Elapsed.TotalSeconds
        if ($remaining -lt 1) { break }
        $result = Invoke-DockerCommand $Installation.Cli @('info','--format','{{json .}}') ([int][math]::Min(5,[math]::Floor($remaining)))
        if ($result.ExitCode -eq 0) {
            try { $engine = $result.Output | ConvertFrom-Json } catch { throw 'Docker returned invalid engine metadata; inspect Desktop diagnostics (no reset).' }
            break
        }
        $remaining = $ReadinessSeconds - $clock.Elapsed.TotalSeconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([int][math]::Min($PollSeconds * 1000,$remaining * 1000)) }
    } while ($clock.Elapsed.TotalSeconds -lt $ReadinessSeconds)
    if (-not $engine) {
        throw "Docker engine not ready within ${ReadinessSeconds}s. Open Desktop and review license/WSL status; check wsl --status, firmware virtualization and pending Windows restart. No start/reset/upgrade was attempted."
    }
    if ($engine.OSType -ne 'linux') { throw 'Docker compatibility: switch Desktop to Linux containers / WSL 2; Windows containers are not supported by this stack.' }
    $expected = if ($Architecture -eq 'arm64') { @('arm64','aarch64') } else { @('amd64','x86_64') }
    if ($engine.Architecture -notin $expected) { throw "Docker compatibility: engine architecture does not match linux/$Architecture. Select the native Desktop engine; do not emulate or change model selection." }
    $client = Invoke-DockerCommand $Installation.Cli @('version','--format','{{json .Client}}')
    $compose = Invoke-DockerCommand $Installation.Cli @('compose','version','--short')
    if ($client.ExitCode -ne 0 -or $compose.ExitCode -ne 0) { throw 'Docker client or docker compose version command failed. Repair Desktop/CLI PATH explicitly; the existing installation was retained.' }
    $version = $compose.Output.Trim()
    if ($version -notmatch '^v?(\d+\.\d+\.\d+)(?:[-+][a-zA-Z0-9.-]+)?$') {
        throw 'Cannot parse docker compose version. No compatibility assumption or automatic upgrade was made.'
    }
    $parsedVersion = $Matches[1]
    if ([version]$parsedVersion -lt [version]'2.20.0') {
        throw 'docker compose 2.20.0+ is required for baseline features; older/legacy Compose is unsupported. No automatic upgrade was attempted.'
    }
    return [pscustomobject]@{
        desktop = $Installation.DesktopVersion
        client = ($client.Output | ConvertFrom-Json).Version
        server = $engine.ServerVersion; compose = $parsedVersion
        os = $engine.OSType; architecture = $Architecture
    }
}

function Test-DockerConfiguration {
    param([string]$Docker, [string]$Root, [string[]]$ComposeFiles,
        [string[]]$EnvFiles, [string[]]$Profiles, [version]$ComposeVersion)
    if (-not $ComposeFiles.Count) { throw 'Specify at least one Compose file; no model/profile is selected automatically.' }
    $minimum = [version]'2.20.0' # --wait/--wait-timeout and this stack's baseline schema.
    foreach ($path in $ComposeFiles) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Requested Compose file is missing. Supply the exact selected configuration; no fallback applied.' }
        $text = Get-Content -Raw -LiteralPath $path
        if ($text -match '!reset\b' -and $minimum -lt [version]'2.24.4') { $minimum = [version]'2.24.4' }
        if ($text -match '!override\b') { $minimum = [version]'2.24.4' }
    }
    if ($ComposeVersion -lt $minimum) {
        throw "Requested Compose features require v$minimum+; installed v$ComposeVersion. Explicitly upgrade Desktop or revise the selected config; no fallback/profile change."
    }
    $arguments = @('compose','--project-directory',$Root)
    foreach ($path in $EnvFiles) {
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Requested env file is missing. Run the relevant Configure stage; no credentials were generated or printed.' }
        if ((Get-Content -Raw -LiteralPath $path) -match '(?m)^\s*(?:export\s+)?COMPOSE_PROFILES\s*=') {
            throw 'Env-defined COMPOSE_PROFILES is not accepted. Preserve the env file and pass its intended profiles explicitly after removing that control variable; no profile was inferred.'
        }
        $arguments += @('--env-file',$path)
    }
    $defaultEnv = Join-Path $Root '.env'
    if (-not $EnvFiles.Count -and (Test-Path -LiteralPath $defaultEnv) -and
        (Get-Content -Raw -LiteralPath $defaultEnv) -match '(?m)^\s*(?:export\s+)?COMPOSE_PROFILES\s*=') {
        throw 'Default .env defines COMPOSE_PROFILES. Pass intended profiles explicitly and remove that control variable; no profile was inferred.'
    }
    foreach ($path in $ComposeFiles) { $arguments += @('-f',$path) }
    foreach ($profile in $Profiles) {
        if ($profile -notmatch '^[a-zA-Z0-9][a-zA-Z0-9_.-]*$') { throw 'Invalid Compose profile name.' }
        $arguments += @('--profile',$profile)
    }
    $previousProfiles = $env:COMPOSE_PROFILES
    try {
        # Profiles belong to this explicit request, not the operator's shell defaults.
        $env:COMPOSE_PROFILES = ''
        $profileList = Invoke-DockerCommand $Docker ($arguments + @('config','--profiles'))
        if ($profileList.ExitCode -ne 0) { throw 'Requested Compose configuration cannot resolve (env/schema/path). Check required variables and selected files locally; expanded configuration and diagnostics are suppressed to protect credentials.' }
        $available = @($profileList.Output -split '\r?\n' | Where-Object { $_ })
        foreach ($profile in $Profiles) {
            if ($profile -notin $available) { throw 'Requested profile is not declared by the selected Compose files; no substitute selected.' }
        }
        $check = Invoke-DockerCommand $Docker ($arguments + @('config','--quiet'))
        if ($check.ExitCode -ne 0) {
            throw 'Requested Compose config/profile is incompatible or incomplete. Check required env variables, overlay order and Compose feature support locally. No credentials/output or expanded config printed; no services started.'
        }
    } finally { $env:COMPOSE_PROFILES = $previousProfiles }
    return [pscustomobject]@{
        minimum_compose = $minimum.ToString(); exact_config_valid = $true; profiles = @($Profiles)
        compose_source_sha256 = @($ComposeFiles | ForEach-Object { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant() })
    }
}

function Save-DockerReceipt {
    param([string]$State, $HostInfo, $Runtime, $Checks)
    $null = New-Item -ItemType Directory -Path $State -Force
    $acquisitions = @(Get-ChildItem -LiteralPath $State -Filter 'docker-acquisition-*.json' | Sort-Object LastWriteTimeUtc -Descending)
    $acquisition = if ($acquisitions.Count) { Get-Content -Raw -LiteralPath $acquisitions[0].FullName | ConvertFrom-Json } else { $null }
    if ($acquisition) {
        $acquired = [datetimeoffset]::MinValue
        if ($acquisition.official_url -cne (Get-DockerInstallerUrl $HostInfo.Architecture) -or
            $acquisition.sha256 -cnotmatch '^[a-f0-9]{64}$' -or
            $acquisition.signature_publisher -cne 'Docker Inc' -or
            -not [datetimeoffset]::TryParse($acquisition.acquired_at,[ref]$acquired)) {
            throw 'Local Docker acquisition receipt is invalid or for a different architecture; no successful receipt written. Preserve it for inspection.'
        }
    }
    $versions = @{}
    foreach ($key in @('desktop','client','server','compose')) {
        if ([string]$Runtime.$key -notmatch '^(\d+\.\d+\.\d+(?:\.\d+)?)(?:[-+][a-zA-Z0-9.-]+)?(?:\s.*)?$') {
            throw 'Docker version metadata is missing/invalid; no successful receipt written.'
        }
        $versions[$key] = $Matches[1]
    }
    $receipt = [ordered]@{
        checked_at = [datetime]::UtcNow.ToString('o')
        acquisition = if ($acquisition) { [ordered]@{
            acquired_at = $acquisition.acquired_at; official_url = $acquisition.official_url
            sha256 = $acquisition.sha256; signature_publisher = $acquisition.signature_publisher
        }} else { $null }
        acquisition_scope = if ($acquisition) { 'last_local_acquisition_not_reauthenticated_installed_binary' } else { 'existing_install_acquisition_unknown' }
        desktop = $versions.desktop; client = $versions.client; server = $versions.server
        compose = $versions.compose; host_os = $HostInfo.OS; host_build = $HostInfo.Build
        architecture = $HostInfo.Architecture; wsl = $HostInfo.WslVersion
        checks = @{ linux_native_engine = $true; modern_compose_cli = $true; exact_configuration = $Checks.exact_config_valid; minimum_compose = $Checks.minimum_compose }
        requested_profiles = @($Checks.profiles)
        compose_source_sha256 = @($Checks.compose_source_sha256)
        scope = 'Docker_and_Compose_only_not_GPU_model_or_application_qualification'
    }
    $path = Join-Path $State ("docker-success-" + [guid]::NewGuid().ToString('N') + '.json')
    $receipt | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $path
    return $path
}

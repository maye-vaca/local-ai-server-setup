#Requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'docker-setup.ps1')
$passed = [Collections.Generic.List[string]]::new()
function Check([string]$Name, [scriptblock]$Body) { & $Body; $passed.Add($Name) }
function Equal($Actual, $Expected) { if ($Actual -cne $Expected) { throw "Assertion failed: $Actual != $Expected" } }
function Reject([scriptblock]$Body, [string]$Pattern) {
    try { & $Body | Out-Null } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw 'Expected rejection did not occur.'
}
foreach ($file in @('Setup.ps1','Docker.ps1','docker-setup.ps1','checks\Test-DockerSetup.ps1')) {
    $tokens = $null; $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file),[ref]$tokens,[ref]$errors)
    if ($errors.Count) { throw ($errors | Out-String) }
}
$scratch = Join-Path $root ("checks\scratch-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $scratch
$installation = [pscustomobject]@{ Cli = 'MOCK-NO-EXECUTION'; DesktopVersion = '4.56.0' }
$hostInfo = [pscustomobject]@{ Architecture = 'arm64'; OS = 'Windows'; Build = '28000'; WslVersion = '3.0.5' }
$signature = [pscustomobject]@{Status = 'Valid'; SignerCertificate = [pscustomobject]@{Subject = 'CN=Docker Inc, O=Docker Inc, C=US'}}
$receiveFunction = ${function:Receive-DockerInstaller}
$commandFunction = ${function:Invoke-DockerCommand}
$savedDockerHost = $env:DOCKER_HOST
$savedProfiles = $env:COMPOSE_PROFILES
try {
    Check 'native official URLs' {
        Equal (Get-DockerInstallerUrl arm64) 'https://desktop.docker.com/win/main/arm64/Docker%20Desktop%20Installer.exe'
        Equal (Get-DockerInstallerUrl amd64) 'https://desktop.docker.com/win/main/amd64/Docker%20Desktop%20Installer.exe'
    }
    Check 'valid approved publisher' { Equal (Assert-DockerInstallerSignature $signature) 'Docker Inc' }
    Check 'HTTPS official-host policy rejects before network' {
        Reject { & $receiveFunction ([uri]'http://desktop.docker.com/installer.exe') (Join-Path $scratch 'never.exe') } 'HTTPS'
        Reject { & $receiveFunction ([uri]'https://unapproved.invalid/installer.exe') (Join-Path $scratch 'never.exe') } 'official'
        Equal (Test-Path -LiteralPath (Join-Path $scratch 'never.exe')) $false
    }
    Check 'bounded process and suppressed stderr using local child only' {
        $result = & $commandFunction (Join-Path $PSHOME 'pwsh.exe') @('-NoProfile','-Command','[Console]::Error.WriteLine("SECRET-CANARY"); exit 7') 5
        Equal $result.ExitCode 7
        Equal $result.Output ''
        $timeout = & $commandFunction (Join-Path $PSHOME 'pwsh.exe') @('-NoProfile','-Command','Start-Sleep -Seconds 10') 1
        Equal $timeout.TimedOut $true
        Equal $timeout.ExitCode -1
    }
    Check 'unsigned and wrong publisher rejected' {
        Reject { Assert-DockerInstallerSignature ([pscustomobject]@{Status='NotSigned';SignerCertificate=$null}) } 'before execution'
        Reject { Assert-DockerInstallerSignature ([pscustomobject]@{Status='Valid';SignerCertificate=[pscustomobject]@{Subject='CN=Docker Inc impostor, O=Not Docker Inc'}}) } 'not approved'
    }
    $script:hostMode = 'good'
    function Get-CimInstance([string]$ClassName,[string]$Filter) {
        switch ($ClassName) {
            'Win32_OperatingSystem' {
                return [pscustomobject]@{ BuildNumber=if($script:hostMode -eq 'old'){'19045'}else{'28000'}
                    ProductType=1; TotalVisibleMemorySize=if($script:hostMode -eq 'memory'){1MB}else{64MB} }
            }
            'Win32_Processor' { return [pscustomobject]@{VirtualizationFirmwareEnabled=($script:hostMode -ne 'virtualization');SecondLevelAddressTranslationExtensions=$true} }
            'Win32_Service' { return [pscustomobject]@{StartMode=if($script:hostMode -eq 'service'){'Disabled'}else{'Auto'}} }
            default { throw 'Unapproved host query' }
        }
    }
    function Invoke-DockerCommand { return [pscustomobject]@{ExitCode=0;Output=if($script:hostMode -eq 'wsl'){'WSL version: 1.0.0'}else{'WSL version: 3.0.5.0'};TimedOut=$false} }
    Check 'Windows WSL host prerequisites mocked' { Equal (Assert-DockerHost).WslVersion '3.0.5' }
    foreach ($mode in @('old','memory','virtualization','service','wsl')) {
        $script:hostMode = $mode
        Check "actionable prerequisite $mode" { Reject { Assert-DockerHost } 'Windows 11|RAM|virtualization|LanmanServer|WSL 2.1.5' }
    }
    $script:hostMode = 'good'
    function Get-DockerInstallation { return $installation }
    function Receive-DockerInstaller { throw 'Unexpected acquisition' }
    function Invoke-DockerInstaller { throw 'Unexpected installer execution' }
    Check 'rerun retains installation and state' {
        'original' | Set-Content (Join-Path $scratch 'keep.json')
        Install-DockerDesktop $scratch $hostInfo
        Equal (Get-Content -Raw (Join-Path $scratch 'keep.json')).Trim() 'original'
    }
    function Get-DockerInstallation { return $null }
    function New-DockerPrivateDirectory([string]$Path) { $null = New-Item -ItemType Directory -Path $Path }
    function Receive-DockerInstaller([uri]$Url,[string]$Path) { 'MOCK-INSTALLER-NOT-EXECUTABLE' | Set-Content -LiteralPath $Path }
    $script:executions = 0
    function Invoke-DockerInstaller { $script:executions++; return $script:installerExit }
    $script:currentSignature = [pscustomobject]@{Status='NotSigned';SignerCertificate=$null}
    function Get-AuthenticodeSignature { return $script:currentSignature }
    Check 'invalid acquisition never executed' {
        Reject { Install-DockerDesktop $scratch $hostInfo } 'Authenticode'
        Equal $script:executions 0
        Equal @(Get-ChildItem $scratch -Filter 'docker-success-*').Count 0
    }
    $script:currentSignature = $signature
    $script:signatureCalls = 0
    function Get-AuthenticodeSignature {
        $script:signatureCalls++
        if ($script:signatureCalls -gt 1) { return [pscustomobject]@{Status='HashMismatch';SignerCertificate=$null} }
        return $signature
    }
    Check 'signature rechecked immediately before execution' {
        Reject { Install-DockerDesktop $scratch $hostInfo } 'before execution'
        Equal $script:executions 0
    }
    $script:signatureCalls = 0
    function Get-AuthenticodeSignature([string]$LiteralPath) {
        $script:signatureCalls++
        if ($script:signatureCalls -eq 2) { 'CHANGED' | Add-Content -LiteralPath $LiteralPath }
        return $signature
    }
    Check 'changed installer rejected before execution' {
        Reject { Install-DockerDesktop $scratch $hostInfo } 'changed after verification'
        Equal $script:executions 0
    }
    function Get-AuthenticodeSignature { return $script:currentSignature }
    $script:installerExit = 1602
    Check 'installer cancellation explicit' {
        Reject { Install-DockerDesktop $scratch $hostInfo } '1602'
        Equal @(Get-ChildItem $scratch -Filter 'docker-acquisition-*').Count 0
    }
    $script:installerExit = 3010
    Check 'restart retains provenance not success' {
        Reject { Install-DockerDesktop $scratch $hostInfo } 'Restart manually'
        Equal @(Get-ChildItem $scratch -Filter 'docker-acquisition-*').Count 1
        Equal @(Get-ChildItem $scratch -Filter 'docker-success-*').Count 0
    }
    $script:installerExit = 0
    $script:installedChecks = 0
    function Get-DockerInstallation {
        $script:installedChecks++
        if ($script:installedChecks -gt 1) { return $installation }
        return $null
    }
    Check 'clean-machine mocked install provenance and temp cleanup' {
        Install-DockerDesktop $scratch $hostInfo
        Equal @(Get-ChildItem $scratch -Filter 'docker-acquisition-*').Count 2
    }
    $script:mode = 'good'
    $script:commands = [Collections.Generic.List[object]]::new()
    function Invoke-DockerCommand([string]$File,[string[]]$Arguments,[int]$TimeoutSeconds=15) {
        $script:commands.Add(@($Arguments))
        if ($File -ne 'MOCK-NO-EXECUTION') { throw 'Live command forbidden by fixture' }
        $output = ''
        $exitCode = 0
        switch ($Arguments[0]) {
            'context' { $output = 'npipe:////./pipe/dockerDesktopLinuxEngine' }
            'info' {
                if ($script:mode -eq 'unavailable') { $exitCode = 1; break }
                $output = '{"OSType":"linux","Architecture":"aarch64","ServerVersion":"28.5.1"}'
                if ($script:mode -eq 'windows') { $output = '{"OSType":"windows","Architecture":"aarch64","ServerVersion":"28.5.1"}' }
                if ($script:mode -eq 'wrong-arch') { $output = '{"OSType":"linux","Architecture":"amd64","ServerVersion":"28.5.1"}' }
            }
            'version' { $output = '{"Version":"28.5.1"}' }
            'compose' {
                if ($Arguments[1] -eq 'version') {
                    $output = switch ($script:mode) {
                        'v1' { '1.29.2' }
                        'v5' { '5.8.1' }
                        'below-minimum' { '2.19.0' }
                        'malformed' { 'not-a-version' }
                        'version-command-failure' { $exitCode=1; '' }
                        default { 'v2.40.3' }
                    }
                } elseif ($Arguments[-1] -eq '--profiles') { $output = "tools`nterminal`nqwen4-tools" }
                elseif ($script:mode -eq 'config-bad') { $exitCode = 1; $output = 'SECRET-CANARY-EXPANDED-CONFIG' }
                else { Equal $Arguments[-1] '--quiet'; Equal ([string]$env:COMPOSE_PROFILES) '' }
            }
            default { throw 'Unapproved mock operation' }
        }
        return [pscustomobject]@{ExitCode=$exitCode;Output=$output;TimedOut=$false}
    }
    $env:DOCKER_HOST = $null
    Check 'Linux native metadata and supported modern Compose2' {
        $script:runtime = Test-DockerRuntime $installation arm64
        Equal $script:runtime.compose '2.40.3'
    }
    Check 'remote override rejected before contact' {
        $before = $script:commands.Count
        $env:DOCKER_HOST = 'tcp://remote.invalid'
        Reject { Test-DockerRuntime $installation arm64 } 'DOCKER_HOST'
        Equal $script:commands.Count $before
        $env:DOCKER_HOST = $null
    }
    foreach ($mode in @('windows','wrong-arch','v1','below-minimum','malformed','version-command-failure')) {
        $script:mode = $mode
        Check "incompatible runtime $mode" { Reject { Test-DockerRuntime $installation arm64 } 'compatibility|compose.*required|parse docker compose|version command failed' }
    }
    $script:mode='v5'
    Check 'current Compose5.8.1 accepted by parsed baseline minimum' {
        Equal (Test-DockerRuntime $installation arm64).compose '5.8.1'
    }
    $script:mode = 'unavailable'
    Check 'bounded unavailable daemon' {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        Reject { Test-DockerRuntime $installation arm64 1 1 } 'within 1s'
        if ($clock.Elapsed.TotalSeconds -gt 2.5) { throw 'Readiness exceeded bounded fixture deadline' }
    }
    $script:mode = 'good'
    $envFile = Join-Path $scratch 'fixture.env'
    'INFERENCE_API_KEY=SECRET-CANARY' | Set-Content -LiteralPath $envFile
    $base = Join-Path $root 'compose.yaml'
    $qwen = Join-Path $root 'compose.qwen4.yaml'
    $env:COMPOSE_PROFILES = 'unrequested-profile'
    Check 'exact base config no implicit Qwen and shell restored' {
        $script:checks = Test-DockerConfiguration $installation.Cli $root @($base) @($envFile) @() ([version]'2.40.3')
        Equal $env:COMPOSE_PROFILES 'unrequested-profile'
        $last = $script:commands[-1] -join '|'
        if ($last -match 'qwen4|--profile') { throw 'Implicit profile selection' }
    }
    Check 'exact Qwen overlay and requested profile preserved' {
        $script:checks = Test-DockerConfiguration $installation.Cli $root @($base,$qwen) @($envFile) @('qwen4-tools') ([version]'2.40.3')
        $last = $script:commands[-1] -join '|'
        if (-not $last.Contains($qwen) -or -not $last.Contains('--profile|qwen4-tools')) { throw 'Requested overlay/profile lost' }
    }
    Check 'actual reset feature minimum and missing profile fail' {
        Reject { Test-DockerConfiguration $installation.Cli $root @($base,$qwen) @($envFile) @() ([version]'2.23.0') } '2.24.4'
        Reject { Test-DockerConfiguration $installation.Cli $root @($base) @($envFile) @('missing') ([version]'2.40.3') } 'not declared'
    }
    Check 'newer Compose still requires exact configuration success' {
        $script:mode='config-bad'
        Reject { Test-DockerConfiguration $installation.Cli $root @($base,$qwen) @($envFile) @() ([version]'5.8.1') } '^Requested Compose config/profile'
        $script:mode='good'
    }
    Check 'missing explicit configuration never falls back' {
        Reject { Test-DockerConfiguration $installation.Cli $root @((Join-Path $scratch 'missing.yaml')) @($envFile) @() ([version]'2.40.3') } 'Compose file is missing'
        Reject { Test-DockerConfiguration $installation.Cli $root @($base) @((Join-Path $scratch 'missing.env')) @() ([version]'2.40.3') } 'env file is missing'
    }
    Check 'env-defined profiles cannot select an implicit model' {
        'COMPOSE_PROFILES=qwen4-tools' | Add-Content -LiteralPath $envFile
        Reject { Test-DockerConfiguration $installation.Cli $root @($base) @($envFile) @() ([version]'2.40.3') } 'Env-defined COMPOSE_PROFILES'
        'INFERENCE_API_KEY=SECRET-CANARY' | Set-Content -LiteralPath $envFile
    }
    $script:mode = 'config-bad'
    Check 'invalid config explicit and secret suppressed' {
        Reject { Test-DockerConfiguration $installation.Cli $root @($base) @($envFile) @() ([version]'2.40.3') } '^Requested Compose config/profile'
        Equal $env:COMPOSE_PROFILES 'unrequested-profile'
    }
    Check 'sanitized append-only successful receipts' {
        $first = Save-DockerReceipt $scratch $hostInfo $script:runtime $script:checks
        $hash = (Get-FileHash -LiteralPath $first).Hash
        $second = Save-DockerReceipt $scratch $hostInfo $script:runtime $script:checks
        Equal (Get-FileHash -LiteralPath $first).Hash $hash
        if ($first -eq $second) { throw 'Receipt overwritten' }
        $text = Get-Content -Raw -LiteralPath $second
        if ($text -match 'SECRET-CANARY|fixture.env|MOCK-NO-EXECUTION') { throw 'Receipt leaks private fields' }
        $receipt = $text | ConvertFrom-Json
        Equal $receipt.acquisition.signature_publisher 'Docker Inc'
        Equal $receipt.scope 'Docker_and_Compose_only_not_GPU_model_or_application_qualification'
        Equal $receipt.requested_profiles[0] 'qwen4-tools'
    }
    Check 'invalid historical provenance cannot leak into success' {
        $bad = Join-Path $scratch 'docker-acquisition-bad.json'
        [pscustomobject]@{acquired_at='bad';official_url='https://unapproved.invalid/SECRET-CANARY';sha256='bad';signature_publisher='bad'} |
            ConvertTo-Json | Set-Content -LiteralPath $bad
        (Get-Item -LiteralPath $bad).LastWriteTimeUtc = [datetime]::UtcNow.AddSeconds(2)
        Reject { Save-DockerReceipt $scratch $hostInfo $script:runtime $script:checks } '^Local Docker acquisition receipt is invalid'
        Equal @(Get-ChildItem $scratch -Filter 'docker-success-*').Count 2
    }
    Check 'real Desktop four-component version retained in receipt' {
        Remove-Item -LiteralPath (Join-Path $scratch 'docker-acquisition-bad.json')
        $script:runtime.desktop='4.103.0.249122'
        $path=Save-DockerReceipt $scratch $hostInfo $script:runtime $script:checks
        Equal (Get-Content -Raw -LiteralPath $path|ConvertFrom-Json).desktop '4.103.0.249122'
    }
    [pscustomobject]@{result='pass';cases=$passed.Count;names=@($passed);runtime='PowerShell '+$PSVersionTable.PSVersion;infrastructure='mocked; no download, installer, Docker daemon, containers or services'} | ConvertTo-Json -Depth 4
} finally {
    $env:DOCKER_HOST = $savedDockerHost
    $env:COMPOSE_PROFILES = $savedProfiles
    foreach ($file in Get-ChildItem -LiteralPath $scratch -File) { Remove-Item -LiteralPath $file.FullName }
    Remove-Item -LiteralPath $scratch
}

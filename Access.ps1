#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'ConfigureLan', 'PreviewLan', 'EnableFirewall', 'StartLan',
        'ExportClients', 'AddUser', 'VerifyMember', 'StopLan')]
    [string]$Stage = 'Inspect',
    [string]$LanAddress,
    [ValidatePattern('^[a-z][a-z0-9-]{0,23}$')]
    [string]$UserSlug,
    [string]$Email,
    [string]$DisplayName,
    [string]$ToolkitPath,
    [switch]$ExistingAccount
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Run this host administration script on the Windows server. Clients use the exported bundle.' }
$Root = $PSScriptRoot
. (Join-Path $Root 'lan-network.ps1')
. (Join-Path $Root 'webui-build.ps1')
$State = Join-Path $Root '.state'
$AccessState = Join-Path $State 'access'
$LanState = Join-Path $State 'lan'
$EnvFile = Join-Path $Root '.env'
$LanEnv = Join-Path $LanState 'lan.env'
$LanConfigPath = Join-Path $LanState 'lan.json'
$MembersPath = Join-Path $AccessState 'members.json'
$MemberCompose = Join-Path $AccessState 'members.compose.json'
$WebuiOverlay = Join-Path $State 'access.compose.json'
$FirewallName = 'LocalAIServer-Private-HTTPS'
$DockerCommand = Get-Command docker -ErrorAction SilentlyContinue
$Docker = if ($DockerCommand) { $DockerCommand.Source } else { $null }
foreach ($candidate in @(
    "$env:LOCALAPPDATA\Programs\DockerDesktop\resources\bin\docker.exe",
    "$env:ProgramFiles\Docker\Docker\resources\bin\docker.exe"
)) {
    if (-not $Docker -and (Test-Path -LiteralPath $candidate)) { $Docker = $candidate }
}
if (-not $Docker) { throw 'Docker Desktop is needed only on the server. Complete Setup.ps1 first.' }
$env:PATH = "$(Split-Path -Parent $Docker);$env:PATH"

function Invoke-Docker {
    param([string[]]$Arguments, [string]$InputText)
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $result = $InputText | & $Docker @Arguments
    } else { $result = & $Docker @Arguments }
    if ($LASTEXITCODE -ne 0) { throw "Docker command failed (exit $LASTEXITCODE). No volumes were deleted." }
    return $result
}

function Protect-Path {
    param([string]$Path, [switch]$Directory)
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType $(if ($Directory) { 'Directory' } else { 'File' }) -Path $Path -Force | Out-Null
    }
    $acl = if ($Directory) { [Security.AccessControl.DirectorySecurity]::new() } else {
        [Security.AccessControl.FileSecurity]::new()
    }
    $acl.SetAccessRuleProtection($true, $false)
    $inherit = if ($Directory) { 'ContainerInherit, ObjectInherit' } else { 'None' }
    foreach ($sid in @([Security.Principal.WindowsIdentity]::GetCurrent().User,
        [Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $sid, 'FullControl', $inherit, 'None', 'Allow'))
    }
    if ($Directory) { [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($Path), $acl) } else {
        [IO.FileSystemAclExtensions]::SetAccessControl([IO.FileInfo]::new($Path), $acl)
    }
}

function Write-Private {
    param([string]$Path, [string]$Text)
    Protect-Path $Path
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Read-Env {
    param([string]$Path)
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match '^([A-Z_]+)=(.*)$') {
            $name, $value = $Matches[1], $Matches[2]
            if ($value.Length -ge 2 -and $value.StartsWith("'") -and $value.EndsWith("'")) {
                $value = $value.Substring(1, $value.Length - 2)
            }
            $values[$name] = $value
        }
    }
    return $values
}

function Set-EnvValue {
    param([string]$Name, [string]$Value)
    if ($Value -match "[`r`n]") { throw 'Environment values must be single-line.' }
    if ($Name -eq 'MACHINE_CONNECTIONS') {
        $Value = $Value.Replace('$', '\u0024').Replace('#', '\u0023')
    }
    $lines = @(Get-Content -LiteralPath $EnvFile)
    $found = $false
    $lines = @($lines | ForEach-Object {
        if ($_ -match "^$([regex]::Escape($Name))=") { $found = $true; "$Name=$Value" } else { $_ }
    })
    if (-not $found) { $lines += "$Name=$Value" }
    Write-Private $EnvFile (($lines -join "`n") + "`n")
}

function Read-Json {
    param([string]$Path)
    return Get-Content -Raw -LiteralPath $Path | ConvertFrom-Json -AsHashtable
}

function Assert-PrivateLan {
    param([hashtable]$Configuration)
    $current = Get-LanAdapter $Configuration.address
    if ($current.subnet -ne $Configuration.subnet -or
        $current.interface_index -ne $Configuration.interface_index) {
        throw 'LAN interface/subnet changed. Rerun ConfigureLan and redistribute the updated URL bundle.'
    }
    $profiles = @(Get-NetConnectionProfile -InterfaceIndex $current.interface_index)
    if ($profiles.Count -ne 1 -or $profiles[0].CimInstanceProperties['NetworkCategory'].Value -ne 1) {
        throw 'LAN activation refused: Windows must classify this adapter as Private. Confirm it is trusted and change its profile yourself in Windows Settings; the script never reclassifies networks.'
    }
    $profiles = @(Get-NetFirewallProfile)
    if (@($profiles | Where-Object { $_.CimInstanceProperties['Enabled'].Value -ne 1 }).Count) {
        throw 'LAN activation requires Windows Firewall enabled for every profile.'
    }
}

function Invoke-LanCompose {
    param([string[]]$Arguments)
    return Invoke-Docker (@('compose', '--project-directory', $Root, '--env-file', $LanEnv,
        '-f', (Join-Path $Root 'compose.lan.yaml')) + $Arguments)
}

function Test-TlsHealth {
    param([hashtable]$Configuration, [string]$ConnectAddress, [int]$Port,
        [string]$Path = '/health', [string]$Method = 'GET', [int]$ExpectedStatus = 200,
        [switch]$ReturnResponse)
    $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem(
        [IO.File]::ReadAllText((Join-Path $LanState 'LocalAI-Root.crt')))
    $policy = [Security.Cryptography.X509Certificates.X509ChainPolicy]::new()
    $policy.TrustMode = [Security.Cryptography.X509Certificates.X509ChainTrustMode]::CustomRootTrust
    [void]$policy.CustomTrustStore.Add($certificate)
    $policy.RevocationMode = [Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    $options = [Net.Security.SslClientAuthenticationOptions]::new()
    $options.TargetHost = $Configuration.address
    $options.CertificateChainPolicy = $policy
    $tcp = [Net.Sockets.TcpClient]::new()
    $tls = $null
    try {
        [void]$tcp.ConnectAsync($ConnectAddress, $Port).WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
        $tls = [Net.Security.SslStream]::new($tcp.GetStream(), $false)
        $tls.ReadTimeout = 10000
        $tls.WriteTimeout = 10000
        [void]$tls.AuthenticateAsClientAsync($options).WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
        $request = [Text.Encoding]::ASCII.GetBytes(
            "$Method $Path HTTP/1.1`r`nHost: $($Configuration.address)`r`nContent-Length: 0`r`nConnection: close`r`n`r`n")
        $tls.Write($request)
        $reader = [IO.StreamReader]::new($tls)
        $reply = $reader.ReadToEnd()
        if ($reply -notmatch "^HTTP/1.1 $ExpectedStatus\b" -or
            ($Path -eq '/health' -and $reply -notmatch '"status"\s*:\s*true')) {
            throw "The HTTPS endpoint did not return the expected response for $Path."
        }
        Write-Host "HTTPS chain, IP identity and $Path response passed through $ConnectAddress port $Port."
        if ($ReturnResponse) { return $reply }
    } finally {
        if ($tls) { $tls.Dispose() }
        $tcp.Dispose()
        $certificate.Dispose()
    }
}

function Export-Clients {
    param([hashtable]$Configuration)
    $destination = Join-Path $LanState 'client'
    New-Item -ItemType Directory -Path $destination -Force | Out-Null
    foreach ($name in @('Connect.ps1', 'connect.sh')) {
        $text = [IO.File]::ReadAllText((Join-Path $Root "clients\$name"))
        [IO.File]::WriteAllText((Join-Path $destination $name), $text.Replace("`r`n", "`n"))
    }
    Copy-Item -LiteralPath (Join-Path $LanState 'LocalAI-Root.crt') -Destination $destination -Force
    $url = "https://$($Configuration.address)"
    @{ url = $url } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $destination 'client.json') -Encoding utf8NoBOM
    [IO.File]::WriteAllText((Join-Path $destination 'server-url.txt'), "$url`n")
    $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem(
        [IO.File]::ReadAllText((Join-Path $destination 'LocalAI-Root.crt')))
    try { $fingerprint = $cert.GetCertHashString([Security.Cryptography.HashAlgorithmName]::SHA256) } finally { $cert.Dispose() }
    $instructions = @"
Local AI client: $url/
CA SHA256 (confirm independently with the administrator): $fingerprint

Windows (PowerShell; trust applies only to your current user):
  .\Connect.ps1 -ExpectedCaSha256 $fingerprint -TrustCertificate
macOS / Linux (Linux trust installation may ask for sudo):
  sh ./connect.sh --fingerprint $fingerprint --trust-certificate
Later launches: omit the trust flag. Add -CheckOnly / --check-only to test.
If scripts are blocked by organizational policy, stop; do not bypass it.
Firefox or separately managed browser stores may require importing
LocalAI-Root.crt in that browser's Certificate Authorities settings.

Trust this CA only after confirming its fingerprint through a separate trusted
channel. Installing a root CA grants it broad certificate-signing trust; the
bundle contains only its PUBLIC certificate, never its private key or passwords.
Do not click through certificate warnings or use insecure TLS switches.
Use your individual WebUI account. Signup is disabled. Change the initial
password under Settings > Account. No forced-first-login reset is promised.
No Docker, WSL, model files, host source directories or API keys belong here.
The host must be on, awake, and running Docker Desktop. Guest Wi-Fi/client
isolation may prevent access even on the same wireless network.

Remove trust when no longer needed:
Windows: certmgr.msc > Trusted Root Certification Authorities > Certificates,
         locate this fingerprint and remove only this CA.
macOS: Keychain Access > login > Certificates, remove this CA.
Linux: remove the exact local-ai-<SHA256>.crt anchor installed above, then
       rerun the same OS trust-update command.
"@
    [IO.File]::WriteAllText((Join-Path $destination 'START-HERE.txt'), $instructions)
    $archive = Join-Path $LanState 'LocalAI-Client.zip'
    if (Test-Path -LiteralPath $archive) { Remove-Item -LiteralPath $archive }
    [IO.Compression.ZipFile]::CreateFromDirectory($destination, $archive)
    Write-Host "Client bundle: $archive"
    Write-Host "Confirm this CA SHA256 separately with each client: $fingerprint"
    Write-Host "WebUI: $url/ (LAN access is active only after StartLan succeeds)."
}

function Get-Session {
    param([string]$Prompt, [string]$LoginEmail)
    if (-not $LoginEmail) { $LoginEmail = Read-Host "$Prompt email (local WebUI account, not Microsoft)" }
    $secure = Read-Host "$Prompt password (not saved)" -AsSecureString
    $credential = [PSCredential]::new($LoginEmail, $secure)
    $session = [Microsoft.PowerShell.Commands.WebRequestSession]::new()
    $headers = @{ 'X-WebUI-Client' = 'browser'; Origin = 'http://127.0.0.1:3000' }
    $body = @{email = $LoginEmail; password = $credential.GetNetworkCredential().Password}
    try {
        $reply = Invoke-RestMethod -Uri 'http://127.0.0.1:3000/api/v1/auths/signin' -Method Post `
            -Headers $headers -WebSession $session -ContentType 'application/json' `
            -Body ($body | ConvertTo-Json -Compress) -TimeoutSec 30
        if ($reply.PSObject.Properties.Name -contains 'mfa_required' -and $reply.mfa_required) {
            throw 'MFA is enabled. Use the supported browser administration flow; this script does not bypass MFA.'
        }
        $user = Invoke-RestMethod -Uri 'http://127.0.0.1:3000/api/v1/auths/' `
            -Headers $headers -WebSession $session -TimeoutSec 15
        return @{ session = $session; headers = $headers; user = $user }
    } finally {
        $body.password = $null
        $credential = $null
        $secure.Dispose()
    }
}

function Invoke-Webui {
    param([hashtable]$Login, [string]$Path, [string]$Method = 'Get', $Body)
    $parameters = @{
        Uri = "http://127.0.0.1:3000$Path"; Method = $Method
        Headers = $Login.headers; WebSession = $Login.session; TimeoutSec = 60
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.ContentType = 'application/json'
        $parameters.Body = $Body | ConvertTo-Json -Depth 30 -Compress
    }
    return Invoke-RestMethod @parameters
}

function Close-Session {
    param([hashtable]$Login)
    if ($Login) { Invoke-Webui $Login '/api/v1/auths/signout' 'Post' | Out-Null }
}

function Write-MemberConfigurations {
    param([hashtable]$Members)
    $services = @{}
    $networks = @{}
    $volumes = @{}
    $webuiNetworks = @{ default = @{} }
    $externalNetworks = @{}
    $hostConfig = Read-Env $EnvFile
    foreach ($slug in $Members.Keys) {
        $member = $Members[$slug]
        $network = "member-$slug"
        $networks[$network] = @{name = "local-ai-member-$slug"; internal = $true}
        if ($member.ContainsKey('active') -and $member.active) {
            $externalNetworks[$network] = @{name = "local-ai-member-$slug"; external = $true}
            $webuiNetworks[$network] = @{}
        }
        foreach ($kind in @('home', 'cad')) {
            $volumes["$slug-$kind"] = @{name = "local-ai-member-$slug-$kind"}
        }
        $services["cad-$slug"] = @{
            image = $member.image; platform = $hostConfig.CONTAINER_PLATFORM
            restart = 'unless-stopped'; working_dir = '/workspace/cad'
            environment = @{
                OPEN_TERMINAL_API_KEY = $member.key
                OPEN_TERMINAL_ENABLE_AGENTS = 'false'; OPEN_TERMINAL_MULTI_USER = 'false'
                OPEN_TERMINAL_ENABLE_BROWSER = 'true'; OPEN_TERMINAL_ENABLE_DESKTOP = 'false'
                OPEN_TERMINAL_BROWSER_EXECUTABLE = '/opt/cad-tools/managed-chromium'
            }
            volumes = @("$slug-home`:/home/user", "$slug-cad`:/workspace/cad",
                @{type = 'bind'; source = (Join-Path $Root 'cad-runtime\managed-chromium.sh')
                    target = '/opt/cad-tools/managed-chromium'; read_only = $true; bind = @{create_host_path = $false}},
                @{type = 'bind'; source = (Join-Path $Root 'cad-runtime\AGENTS.member.md')
                    target = '/workspace/cad/AGENTS.md'; read_only = $true; bind = @{create_host_path = $false}},
                @{type = 'bind'; source = $member.toolkit
                    target = '/workspace/solid-sidekick/cad-design'; read_only = $true; bind = @{create_host_path = $false}})
            networks = @($network); cap_drop = @('ALL')
            security_opt = @('no-new-privileges:true')
            mem_limit = '2g'; memswap_limit = '2g'; cpus = 4; pids_limit = 512
            healthcheck = @{
                test = @('CMD', 'python3', '-c',
                    "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health',timeout=5)")
                interval = '15s'; timeout = '10s'; retries = 12; start_period = '30s'
            }
        }
    }
    Write-Private $MemberCompose (@{name = 'local-ai-members'; services = $services
        networks = $networks; volumes = $volumes} | ConvertTo-Json -Depth 30)
    Write-Private $WebuiOverlay (@{services = @{webui = @{networks = $webuiNetworks}}
        networks = $externalNetworks} | ConvertTo-Json -Depth 20)
}

switch ($Stage) {
    'Inspect' {
        Write-Host 'Server-only administration. Clients require only a modern browser and local CA trust.'
        Get-NetConnectionProfile | ForEach-Object {
            $p = $_.CimInstanceProperties
            Write-Host "Network: $($p['Name'].Value); category=$($p['NetworkCategory'].Value) (0=Public, 1=Private)."
        }
        $adapter = Get-LanAdapter $LanAddress
        Write-Host "Candidate LAN: $($adapter.address); subnet $($adapter.subnet). No network changes made."
        Invoke-Docker @('inspect', '--format', '{{.Name}} {{.State.Status}}', 'local-ai-server-webui-1')
    }
    'ConfigureLan' {
        $hostConfig = Read-Env $EnvFile
        if ($hostConfig.ENABLE_SIGNUP -ne 'False') { throw 'Run Setup.ps1 -Stage LockSignup before LAN preparation.' }
        Protect-Path $LanState -Directory
        $adapter = Get-LanAdapter $LanAddress
        if (Test-Path -LiteralPath $LanConfigPath) {
            $old = Read-Json $LanConfigPath
            if ($old.address -ne $adapter.address) {
                throw 'The saved LAN address differs. Stop the proxy and deliberately migrate its saved address/bundles; automatic endpoint replacement is refused.'
            }
        }
        Write-Private $LanConfigPath ($adapter | ConvertTo-Json)
        if (-not (Test-Path -LiteralPath $LanEnv)) {
            Write-Private $LanEnv "LAN_BIND_ADDRESS=127.0.0.1`nLAN_BIND_PORT=3443`n"
        }
        $caddyfile = @"
{
    admin off
    auto_https disable_redirects
    skip_install_trust
    default_sni $($adapter.address)
    servers {
        protocols h1 h2
    }
}
https://$($adapter.address):8443 {
    tls internal
    reverse_proxy webui:8080 {
        header_down Set-Cookie "(.*)" "`$1; Secure"
    }
}
"@
        Write-Private (Join-Path $LanState 'Caddyfile') $caddyfile
        Set-EnvValue 'WEBUI_CORS_ALLOW_ORIGIN' "http://127.0.0.1:3000;https://$($adapter.address)"
        Write-Host 'Prepared HTTPS configuration. No LAN port, firewall rule or network classification changed.'
        Write-Host 'Next: Access.ps1 -Stage PreviewLan (loopback only; preserves the existing local CA).'
    }
    'PreviewLan' {
        $configuration = Read-Json $LanConfigPath
        $binding = Read-Env $LanEnv
        if ($binding.LAN_BIND_ADDRESS -ne '127.0.0.1' -or $binding.LAN_BIND_PORT -ne '3443') {
            throw 'PreviewLan will not replace an active LAN binding. Use StartLan or stop and deliberately restore preview binding.'
        }
        Invoke-LanCompose @('config', '--quiet')
        Invoke-LanCompose @('up', '-d', '--no-deps', '--force-recreate', 'https')
        $deadline = [DateTime]::UtcNow.AddSeconds(45)
        do {
            $id = Invoke-LanCompose @('ps', '-q', 'https')
            $exists = Invoke-Docker @('exec', $id, 'sh', '-c',
                "if test -s /data/caddy/certificates/local/$($configuration.address)/$($configuration.address).crt; then echo ready; else echo pending; fi")
            if ($exists -eq 'ready') { break }
            Start-Sleep 2
        } while ([DateTime]::UtcNow -lt $deadline)
        if ($exists -ne 'ready') { throw 'The local CA was not ready in 45 seconds. Inspect the HTTPS proxy logs.' }
        Invoke-Docker @('cp', "${id}:/data/caddy/pki/authorities/local/root.crt",
            (Join-Path $LanState 'LocalAI-Root.crt'))
        Protect-Path (Join-Path $LanState 'LocalAI-Root.crt')
        Test-TlsHealth $configuration '127.0.0.1' 3443
        Export-Clients $configuration
    }
    'EnableFirewall' {
        $configuration = Read-Json $LanConfigPath
        Assert-PrivateLan $configuration
        $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run this stage in a user-opened Administrator PowerShell. No elevation or network-profile change was performed.'
        }
        $existing = Get-NetFirewallRule -Name $FirewallName -ErrorAction SilentlyContinue
        if ($existing) { Remove-NetFirewallRule -Name $FirewallName }
        New-NetFirewallRule -Name $FirewallName -DisplayName 'Local AI HTTPS - chosen private LAN only' `
            -Direction Inbound -Action Allow -Protocol TCP -LocalPort 443 `
            -LocalAddress $configuration.address -RemoteAddress $configuration.subnet `
            -InterfaceAlias $configuration.interface_alias -Profile Private | Out-Null
        Write-Host 'Created only the scoped TCP443 Private-profile allow rule. No HTTP, inference or terminal port opened.'
    }
    'StartLan' {
        Assert-WebUIStartup $Root $Docker (Read-Env $EnvFile)
        Warn-LanStartup $Root
        $configuration = Read-Json $LanConfigPath
        Assert-PrivateLan $configuration
        $rule = Get-NetFirewallRule -Name $FirewallName -ErrorAction Stop
        $portFilter = $rule | Get-NetFirewallPortFilter
        $addressFilter = $rule | Get-NetFirewallAddressFilter
        $mask = (Get-LanAdapter $configuration.address).subnet_mask
        $windowsSubnet = "$($configuration.subnet.Split('/')[0])/$mask"
        if ($rule.CimInstanceProperties['Enabled'].Value -ne 1 -or
            $rule.CimInstanceProperties['Profiles'].Value -ne 2 -or
            $rule.CimInstanceProperties['Direction'].Value -ne 1 -or
            $rule.CimInstanceProperties['Action'].Value -ne 2 -or
            $portFilter.CimInstanceProperties['Protocol'].Value -notin @('TCP', '6') -or
            (@($portFilter.CimInstanceProperties['LocalPort'].Value) -join ',') -ne '443' -or
            (@($addressFilter.CimInstanceProperties['LocalAddress'].Value) -join ',') -ne $configuration.address -or
            (@($addressFilter.CimInstanceProperties['RemoteAddress'].Value) -join ',') -notin
                @($configuration.subnet, $windowsSubnet)) {
            throw 'The saved firewall rule does not match the intended enabled Private-only TCP443 LAN scope. Rerun EnableFirewall.'
        }
        if (-not (Test-Path -LiteralPath (Join-Path $LanState 'LocalAI-Root.crt'))) {
            throw 'Run PreviewLan and retain its CA before activation.'
        }
        Write-Private $LanEnv "LAN_BIND_ADDRESS=$($configuration.address)`nLAN_BIND_PORT=443`n"
        Invoke-LanCompose @('config', '--quiet')
        Invoke-LanCompose @('up', '-d', '--no-deps', '--force-recreate', 'https')
        Test-TlsHealth $configuration $configuration.address 443
        $composeArgs = @('compose', '--project-directory', $Root, '--env-file', $EnvFile,
            '-f', (Join-Path $Root 'compose.yaml'))
        if (Test-Path -LiteralPath $WebuiOverlay) { $composeArgs += @('-f', $WebuiOverlay) }
        Write-Host 'Refreshing only WebUI to load the HTTPS origin; existing browser connections briefly reconnect. Inference and terminals are not restarted.'
        Invoke-Docker ($composeArgs + @('up', '-d', '--no-deps', '--no-build', '--pull', 'never',
            '--wait', '--wait-timeout', '180', 'webui'))
        Test-TlsHealth $configuration $configuration.address 443
        Export-Clients $configuration
    }
    'ExportClients' { Export-Clients (Read-Json $LanConfigPath) }
    'AddUser' {
        if (-not $UserSlug -or -not $Email) { throw 'Specify a stable -UserSlug and the new account -Email; existing data is never renamed.' }
        Protect-Path $AccessState -Directory
        $members = if (Test-Path -LiteralPath $MembersPath) { Read-Json $MembersPath } else { @{} }
        $login = Get-Session 'Administrator'
        try {
            if ($login.user.role -ne 'admin') { throw 'An existing WebUI administrator must authorize provisioning.' }
            $users = Invoke-Webui $login '/api/v1/users/all'
            $user = @($users.users | Where-Object { $_.email -ieq $Email })
            if ($user.Count -gt 1) { throw 'Ambiguous user account; no changes made.' }
            if ($user.Count -eq 0) {
                if ($ExistingAccount) { throw 'Requested existing account was not found.' }
                if (-not $DisplayName) { $DisplayName = Read-Host 'New user display name' }
                $password = Read-Host 'Initial password for the new user (share privately; not saved)' -AsSecureString
                $credential = [PSCredential]::new($Email, $password)
                try {
                    $user = @(Invoke-Webui $login '/api/v1/auths/add' 'Post' @{
                        name = $DisplayName; email = $Email; role = 'user'
                        password = $credential.GetNetworkCredential().Password
                    })
                } finally { $credential = $null; $password.Dispose() }
            } elseif (-not $ExistingAccount -and -not $members.ContainsKey($UserSlug)) {
                throw 'This account already exists. Review it and rerun with -ExistingAccount to grant its private workspace deliberately.'
            }
            $user = $user[0]
            if ($user.role -ne 'user') { throw 'Only ordinary active user accounts receive member workspaces; admin/pending roles are not changed.' }
            if ($members.ContainsKey($UserSlug) -and $members[$UserSlug].user_id -ne $user.id) {
                throw 'The workspace slug belongs to another account. No workspace was reassigned.'
            }
            if (@($members.Keys | Where-Object { $_ -ne $UserSlug -and $members[$_].user_id -eq $user.id }).Count) {
                throw 'This account already has another workspace slug.'
            }
            if (-not $members.ContainsKey($UserSlug)) {
                if (-not $ToolkitPath) {
                    $terminal = Read-Env (Join-Path $State 'terminal.env')
                    if (-not $terminal.ContainsKey('TERMINAL_REPOSITORY_PATH')) { throw 'Specify -ToolkitPath to the cad-design directory.' }
                    $ToolkitPath = Join-Path $terminal.TERMINAL_REPOSITORY_PATH 'cad-design'
                }
                $ToolkitPath = (Resolve-Path -LiteralPath $ToolkitPath).Path
                if ($ToolkitPath -match "[`r`n`$]" -or
                    (Get-Item -LiteralPath $ToolkitPath).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'ToolkitPath cannot be a reparse point or contain dollar/newline characters.'
                }
                if (-not (Test-Path -LiteralPath (Join-Path $ToolkitPath 'SKILL.md')) -or
                    -not (Test-Path -LiteralPath (Join-Path $ToolkitPath 'scripts\foundation\cadkit'))) {
                    throw 'ToolkitPath must be the reviewed cad-design directory, not the whole repository.'
                }
                $terminal = Read-Env (Join-Path $State 'terminal.env')
                $image = if ($terminal.ContainsKey('TERMINAL_IMAGE')) { $terminal.TERMINAL_IMAGE } else { 'local-ai-server/cad-terminal:0.19.4-cad1' }
                Invoke-Docker @('image', 'inspect', '--format', '{{.Id}}', $image) | Out-Null
                $members[$UserSlug] = @{
                    user_id = $user.id; key = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
                    toolkit = $ToolkitPath; image = $image; machine_id = "cad-$UserSlug"
                }
                Write-Private $MembersPath ($members | ConvertTo-Json -Depth 10)
            }
            Write-MemberConfigurations $members
            $service = "cad-$UserSlug"
            $composeArgs = @('compose', '--project-directory', $Root, '-f', $MemberCompose)
            Invoke-Docker ($composeArgs + @('config', '--quiet'))
            Invoke-Docker ($composeArgs + @('up', '-d', '--no-deps', '--no-build', '--pull', 'never',
                '--wait', '--wait-timeout', '180', $service))
            $webui = Invoke-Docker @('ps', '-q', '--filter', 'label=com.docker.compose.project=local-ai-server',
                '--filter', 'label=com.docker.compose.service=webui')
            if (-not $webui) { throw 'WebUI must be running to attach the private network.' }
            $attached = Invoke-Docker @('inspect', '--format', '{{json .NetworkSettings.Networks}}', $webui) |
                ConvertFrom-Json -AsHashtable
            if (-not $attached.ContainsKey("local-ai-member-$UserSlug")) {
                Invoke-Docker @('network', 'connect', "local-ai-member-$UserSlug", $webui)
            }
            $members[$UserSlug].active = $true
            Write-Private $MembersPath ($members | ConvertTo-Json -Depth 10)
            Write-MemberConfigurations $members
            $connections = @((Invoke-Webui $login '/api/v1/configs/machines').MACHINE_CONNECTIONS)
            $member = $members[$UserSlug]
            $connection = @{
                id = $member.machine_id; name = "$($user.name)'s private CAD workspace"; enabled = $true
                url = "http://${service}:8000"; key = $member.key; auth_type = 'bearer'; forward_cookies = $false
                config = @{access_grants = @(@{principal_type = 'user'; principal_id = $user.id; permission = 'read'})
                    chat_uploads = 'filesystem'}
            }
            $existing = @($connections | Where-Object { $_.id -eq $member.machine_id })
            if ($existing.Count -gt 1 -or ($existing.Count -eq 1 -and $existing[0].url -ne $connection.url)) {
                throw 'A conflicting machine ID already exists. It was not overwritten.'
            }
            $connections = @($connections | Where-Object { $_.id -ne $member.machine_id }) + @($connection)
            $json = ConvertTo-Json -InputObject @($connections) -Depth 30 -Compress
            Set-EnvValue 'MACHINE_CONNECTIONS' $json
            Invoke-Webui $login '/api/v1/configs/machines' 'Post' @{MACHINE_CONNECTIONS = $connections} | Out-Null
            $id = Invoke-Docker ($composeArgs + @('ps', '-q', $service))
            Invoke-Docker @('exec', $id, 'python', '-c',
                'import pathlib; p=pathlib.Path("/workspace/cad"); p.mkdir(exist_ok=True); t=p/".onboarding-write-check"; t.write_text("ok"); t.unlink(); print("Private workspace write passed.")')
            Write-Host 'Account and private CAD terminal provisioned. Credentials stayed on the host; signup remains disabled.'
            Write-Host "Run Access.ps1 -Stage VerifyMember -UserSlug $UserSlug -Email <member-email> with the member present."
        } finally { Close-Session $login }
    }
    'VerifyMember' {
        if (-not $UserSlug -or -not $Email) { throw 'Specify -UserSlug and -Email for an ordinary member account.' }
        $members = Read-Json $MembersPath
        if (-not $members.ContainsKey($UserSlug)) { throw 'Unknown member workspace.' }
        $login = Get-Session 'Member' $Email
        try {
            $member = $members[$UserSlug]
            if ($login.user.role -ne 'user' -or $login.user.id -ne $member.user_id) {
                throw 'The signed-in account does not match this ordinary member workspace.'
            }
            $machines = @(Invoke-Webui $login '/api/v1/machines/')
            if ($member.machine_id -notin $machines.id -or 'cad-workspace' -in $machines.id) {
                throw 'The member machine listing does not match the intended private access boundary.'
            }
            foreach ($other in @('cad-workspace') + @($members.Values | Where-Object {
                $_.machine_id -ne $member.machine_id
            } | ForEach-Object { $_.machine_id })) {
                $denied = $false
                try { Invoke-Webui $login "/api/v1/machines/$other/health" | Out-Null } catch {
                    $status = [int]$_.Exception.Response.StatusCode
                    if ($status -in @(403,404)) { $denied = $true } else { throw }
                }
                if (-not $denied) { throw "Another private machine was reachable: $other" }
            }
            $result = Invoke-Webui $login "/api/v1/machines/$($member.machine_id)/execute?wait=30" 'Post' @{
                command = 'python -B -c "import pathlib; p=pathlib.Path(''/workspace/cad/.member-check''); p.write_text(''MEMBER_READY''); print(p.read_text()); p.unlink()"'
                cwd = '/workspace/cad'
            }
            $output = ($result.output | ForEach-Object { $_.data }) -join ''
            if ($result.status -eq 'running' -or $result.exit_code -ne 0 -or $output -notmatch 'MEMBER_READY') {
                throw 'Member shell/file execution did not complete successfully.'
            }
            Write-Host 'Member sign-in, private machine access, file execution and denial of the other private machines passed.'
        } finally { Close-Session $login }
    }
    'StopLan' {
        Invoke-LanCompose @('stop', 'https')
        Write-Host 'HTTPS proxy stopped; CA, accounts, designs and containers retained. No firewall/profile change made.'
    }
}

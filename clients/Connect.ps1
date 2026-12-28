#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ExpectedCaSha256,
    [switch]$TrustCertificate,
    [switch]$CheckOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$config = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'client.json') | ConvertFrom-Json
$uri = [Uri]$config.url
if ($uri.Scheme -ne 'https' -or $uri.UserInfo -or $uri.AbsolutePath -ne '/') {
    throw 'The client bundle must specify an HTTPS server origin without credentials.'
}
$certificate = New-Object Security.Cryptography.X509Certificates.X509Certificate2(
    (Join-Path $PSScriptRoot 'LocalAI-Root.crt'))
$sha = [Security.Cryptography.SHA256]::Create()
try {
    $actual = ([BitConverter]::ToString($sha.ComputeHash($certificate.RawData))).Replace('-', '')
} finally { $sha.Dispose() }
$expected = ($ExpectedCaSha256 -replace '[:\s-]', '').ToUpperInvariant()
if ($expected -notmatch '^[0-9A-F]{64}$' -or $actual -cne $expected) {
    throw 'CA fingerprint mismatch. Stop and confirm the fingerprint directly with the server administrator.'
}
if ($certificate.NotAfter.ToUniversalTime() -le [DateTime]::UtcNow) {
    throw 'The bundled root certificate has expired. Ask the administrator for a renewed bundle.'
}
Write-Host "Verified local CA SHA256: $actual"
if ($TrustCertificate) {
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'CurrentUser')
    try {
        $store.Open([Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
        $store.Add($certificate)
    } finally { $store.Close() }
    Write-Host 'Trusted this local CA for the current Windows user, not every user of this device.'
}
# The normal platform TLS verifier is used. There is no certificate-error bypass.
$health = Invoke-RestMethod -Uri ($config.url + '/health') -TimeoutSec 15 -MaximumRedirection 0
if ($health.status -ne $true) { throw 'The server did not report a healthy WebUI endpoint.' }
$shortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Local AI.url'
if (-not $CheckOnly) {
    Set-Content -LiteralPath $shortcut -Encoding ascii -Value "[InternetShortcut]`r`nURL=$($config.url)/"
    Start-Process ($config.url + '/')
    Write-Host "Opened WebUI and created $shortcut. Sign in with your own WebUI account."
} else {
    Write-Host 'HTTPS connectivity and platform certificate trust passed. No browser or shortcut was created.'
}

#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Install','Verify')][string]$Stage = 'Verify',
    [string[]]$ComposeFiles = @('compose.yaml'),
    [string[]]$EnvFiles = @('.env'),
    [string[]]$Profiles = @()
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'docker-setup.ps1')
$hostInfo = Assert-DockerHost
$state = Join-Path $PSScriptRoot '.state'
if ($Stage -eq 'Install') {
    Install-DockerDesktop $state $hostInfo
} else {
    $installation = Get-DockerInstallation
    if (-not $installation) { throw 'Docker Desktop is missing. Run Setup.ps1 Prerequisites or Docker.ps1 Install; no automatic installer executed by Verify.' }
    $runtime = Test-DockerRuntime $installation $hostInfo.Architecture
    $files = @($ComposeFiles | ForEach-Object { if ([IO.Path]::IsPathRooted($_)) { $_ } else { Join-Path $PSScriptRoot $_ } })
    $envs = @($EnvFiles | ForEach-Object { if ([IO.Path]::IsPathRooted($_)) { $_ } else { Join-Path $PSScriptRoot $_ } })
    $checks = Test-DockerConfiguration $installation.Cli $PSScriptRoot $files $envs $Profiles ([version]$runtime.compose)
    $null = Save-DockerReceipt $state $hostInfo $runtime $checks
    Write-Host 'Docker Linux/native architecture and exact Compose configuration passed. GPU, images, models and applications are not qualified by this check.'
}

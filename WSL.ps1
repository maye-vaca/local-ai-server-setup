#Requires -Version 7.2
[CmdletBinding()]
param([ValidateSet('Inspect','Apply','Verify')][string]$Stage='Inspect',
    [switch]$Elevate,[switch]$FeaturesOnly,[switch]$SystemOnly)
Set-StrictMode -Version Latest
$ErrorActionPreference='Stop'
. (Join-Path $PSScriptRoot 'wsl-setup.ps1')
$state=Join-Path $PSScriptRoot '.state'
if (($FeaturesOnly -or $SystemOnly) -and $Stage -ne 'Apply') { throw 'FeaturesOnly/SystemOnly apply only to explicit Apply.' }
if ($FeaturesOnly -and $SystemOnly) { throw 'Choose FeaturesOnly or SystemOnly, not both.' }
if ($Elevate -and $Stage -ne 'Apply') { throw 'Elevate applies only to explicit Apply.' }
if ($Stage -eq 'Apply' -and $Elevate -and -not (Test-WslAdministrator)) {
    $shell=(Get-Process -Id $PID).Path
    $arguments=@('-NoProfile','-File',"`"$PSCommandPath`"",'-Stage','Apply')
    if ($FeaturesOnly) { $arguments+='-FeaturesOnly' }
    else { $arguments+='-SystemOnly' }
    Write-Host 'Approve the Windows elevation prompt yourself; no automatic reboot or Docker action.'
    $process=Start-Process -FilePath $shell -Verb RunAs -PassThru -ArgumentList $arguments
    try {
        if (-not $process.WaitForExit(3600000)) {
            throw 'Elevated prerequisite operation exceeded one hour. Inspect the administrator window; do not launch a competing apply or assume success.'
        }
        $process.Refresh()
        if ($process.ExitCode -notin @(0,3010)) { throw "Elevated Apply failed (exit $($process.ExitCode)); inspect its window/.state log." }
        if ($process.ExitCode -eq 3010 -or $FeaturesOnly -or $SystemOnly) { exit $process.ExitCode }
    } finally { $process.Dispose() }
    $result=Complete-WslUserPrerequisites $state
    $result
    if ($result.restart_required) { exit 3010 }
    exit 0
}
switch ($Stage) {
    'Inspect' {
        $snapshot=Get-WslSnapshot $state
        $snapshot
        foreach ($note in $snapshot.memory.notes) { Write-Warning $note }
        Write-Host 'Inspection only. Apply requires explicit administrator permission. Existing distros/.wslconfig/Docker are preserved.'
    }
    'Apply' {
        $result=Install-WslPrerequisites $state -FeaturesOnly:$FeaturesOnly -SystemOnly:$SystemOnly
        $result
        if ($result.restart_required) { exit 3010 }
    }
    'Verify' {
        $result=Test-WslPrerequisites $state
        $result
        if ($result.restart_required) { exit 3010 }
        Write-Host 'WSL feature/version/default/status metadata passed; actual Linux/Docker/GPU memory and runtime remain separate qualification.'
    }
}
exit 0

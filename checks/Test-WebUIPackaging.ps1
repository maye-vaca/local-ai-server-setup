#Requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$scratch = Join-Path $PSScriptRoot ('packaging-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $scratch
$script = Join-Path $scratch 'WebUI.ps1'
Copy-Item -LiteralPath (Join-Path $root 'WebUI.ps1') -Destination $script
$inputRoot = Join-Path $scratch 'webui-runtime'
$applicationRoot = Join-Path $inputRoot 'open_webui'
$main = Join-Path $applicationRoot 'main.py'
try {
    foreach ($fixture in @('absent', 'incomplete')) {
        if ($fixture -eq 'incomplete') {
            $null = New-Item -ItemType Directory -Path $applicationRoot
            '# Synthetic fixture; not application source.' | Set-Content -LiteralPath $main
        }
        foreach ($stage in @('Build', 'Verify', 'Apply')) {
            $output = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $script -Stage $stage 2>&1
            if ($LASTEXITCODE -eq 0 -or ($output -join "`n") -notmatch 'External reviewed Open WebUI application inputs are missing') {
                throw "$fixture external closure did not block $stage explicitly."
            }
            if (Test-Path -LiteralPath (Join-Path $scratch '.state')) {
                throw "$fixture external closure created runtime state for $stage."
            }
        }
    }
    [pscustomobject]@{ result = 'pass'; cases = 6; scope = 'absent/incomplete external inputs; no Docker operations or runtime state' } |
        ConvertTo-Json
} finally {
    if (Test-Path -LiteralPath $main) { Remove-Item -LiteralPath $main }
    if (Test-Path -LiteralPath $applicationRoot) { Remove-Item -LiteralPath $applicationRoot }
    if (Test-Path -LiteralPath $inputRoot) { Remove-Item -LiteralPath $inputRoot }
    Remove-Item -LiteralPath $script
    Remove-Item -LiteralPath $scratch
}

#Requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'cad-wheels.ps1')
$scratch = Join-Path $PSScriptRoot ('packaging-test-' + [guid]::NewGuid().ToString('N'))
$source = Join-Path $scratch 'source'
$runtime = Join-Path $scratch 'runtime'
$null = New-Item -ItemType Directory -Path $source, $runtime -Force
$cases = 0
function Reject([scriptblock]$Body, [string]$Pattern) {
    try { & $Body | Out-Null } catch { if ($_.Exception.Message -notmatch $Pattern) { throw }; return }
    throw 'Invalid wheel input was accepted.'
}
try {
    $name = 'synthetic-1.0-cp312-cp312-manylinux_2_28_aarch64.whl'
    $wheel = Join-Path $source $name
    'synthetic non-installable test wheel' | Set-Content $wheel
    $hash = (Get-FileHash $wheel).Hash.ToLowerInvariant()
    $lock = Join-Path $runtime 'requirements.txt'
    "synthetic==1.0 --hash=sha256:$hash" | Set-Content $lock
    Reject { Get-VerifiedCadWheels $lock $source X64 } 'found 0'; $cases++
    $result = @(Import-CadWheels $runtime $source Arm64)
    if ($result.Count -ne 1 -or (Get-FileHash $wheel).Hash.ToLowerInvariant() -cne $hash) { throw 'Import/source preservation failed.' }; $cases++
    $null = Import-CadWheels $runtime $source Arm64; $cases++
    $target = Join-Path $runtime "wheels\$name"
    'changed destination' | Set-Content $target
    Reject { Import-CadWheels $runtime $source Arm64 } 'existing destination'; $cases++
    $badLock = "synthetic==1.0 --hash=sha256:$('0'*64)`nother==1.0 --hash=sha256:$hash"
    $badLock | Set-Content $lock
    Reject { Get-VerifiedCadWheels $lock $source Arm64 } 'package-specific'; $cases++
    "synthetic==1.0 --hash=sha256:$hash" | Set-Content $lock
    Copy-Item -LiteralPath $wheel -Destination (Join-Path $source 'synthetic-1.0-cp312-cp312-manylinux_2_27_aarch64.whl')
    Reject { Get-VerifiedCadWheels $lock $source Arm64 } 'found 2'; $cases++
    [pscustomobject]@{result='pass';cases=$cases;scope='synthetic wheel validation/import; no installs/downloads/Docker'} | ConvertTo-Json
} finally {
    foreach ($file in Get-ChildItem -LiteralPath $scratch -Recurse -File -Force) { Remove-Item -LiteralPath $file.FullName }
    foreach ($dir in Get-ChildItem -LiteralPath $scratch -Recurse -Directory -Force | Sort-Object { $_.FullName.Length } -Descending) { Remove-Item -LiteralPath $dir.FullName }
    Remove-Item -LiteralPath $scratch
}

#Requires -Version 7.2
Set-StrictMode -Version Latest

function Get-VerifiedCadWheels {
    param([string]$LockFile, [string]$Wheelhouse,
        [ValidateSet('Arm64', 'X64')][string]$Architecture)
    if (-not (Test-Path -LiteralPath $Wheelhouse -PathType Container)) {
        throw 'Wheel source folder is missing; no packages were copied or installed.'
    }
    $lock = Get-Content -Raw -LiteralPath $LockFile
    $arch = if ($Architecture -eq 'Arm64') { 'aarch64' } else { 'x86_64' }
    $packages = [regex]::Matches($lock, '(?ms)^([a-z0-9]+)==([0-9.]+)\s.*?(?=^[a-z0-9]+==|\z)')
    if (-not $packages.Count) { throw 'CAD package lock contains no pinned packages.' }
    foreach ($package in $packages) {
        $name = $package.Groups[1].Value
        $version = $package.Groups[2].Value
        $files = @(Get-ChildItem -LiteralPath $Wheelhouse -File -Filter '*.whl' | Where-Object {
            $_.Name -match "^$([regex]::Escape($name))-$([regex]::Escape($version))-(cp312-cp312-manylinux.*$arch|py3-none-manylinux.*$arch|py3-none-any)\.whl$"
        })
        if ($files.Count -ne 1) {
            throw "Expected one Python 3.12/$arch wheel for $name $version; found $($files.Count)."
        }
        $hash = (Get-FileHash -LiteralPath $files[0].FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        if (-not $package.Value.Contains("--hash=sha256:$hash")) {
            throw "$name wheel differs from its package-specific pinned hash; no installation performed."
        }
        [pscustomobject]@{ package = $name; version = $version; file = $files[0].Name; sha256 = $hash }
    }
}

function Import-CadWheels {
    param([string]$Runtime, [string]$Source,
        [ValidateSet('Arm64', 'X64')][string]$Architecture)
    $lock = Join-Path $Runtime 'requirements.txt'
    $verified = @(Get-VerifiedCadWheels $lock $Source $Architecture)
    $destination = Join-Path $Runtime 'wheels'
    foreach ($wheel in $verified) {
        $target = Join-Path $destination $wheel.file
        if ((Test-Path -LiteralPath $target) -and
            (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLowerInvariant() -cne $wheel.sha256) {
            throw 'An existing destination wheel differs; preserve and inspect it. Nothing overwritten.'
        }
    }
    $null = New-Item -ItemType Directory -Path $destination -Force
    foreach ($wheel in $verified) {
        $target = Join-Path $destination $wheel.file
        if (-not (Test-Path -LiteralPath $target)) {
            Copy-Item -LiteralPath (Join-Path $Source $wheel.file) -Destination $target
        }
    }
    $copied = @(Get-VerifiedCadWheels $lock $destination $Architecture)
    if (($copied | ConvertTo-Json -Compress) -cne ($verified | ConvertTo-Json -Compress)) {
        throw 'Wheel source/copy changed during import; do not build.'
    }
    $copied
}

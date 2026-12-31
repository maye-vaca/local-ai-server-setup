#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'Download', 'Trial', 'Verify', 'Restore')]
    [string]$Stage = 'Inspect'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$State = Join-Path $Root '.state'
$BudgetFile = Join-Path $State 'qwen4.env'
. (Join-Path $Root 'webui-build.ps1')
$Model = 'Qwen/Qwen4-35B-A3B-FP8'
$Revision = '96ea0a8503cae69ab63ba4710bce595e50d2998e'
$docker = Get-Command docker -ErrorAction SilentlyContinue
$DockerPath = if ($docker) { $docker.Source } else { $null }
foreach ($path in @(
    "$env:LOCALAPPDATA\Programs\DockerDesktop\resources\bin\docker.exe",
    "$env:ProgramFiles\Docker\Docker\resources\bin\docker.exe"
)) {
    if (-not $DockerPath -and (Test-Path -LiteralPath $path)) { $DockerPath = $path }
}
if (-not $DockerPath) { throw 'Run the normal Setup Prerequisites stage first.' }
$env:PATH = "$(Split-Path -Parent $DockerPath);$env:PATH"
New-Item -ItemType Directory -Path $State -Force | Out-Null

function Invoke-QwenCompose {
    param([string[]]$Arguments)
    $access = Join-Path $State 'access.compose.json'
    $overlays = if (Test-Path -LiteralPath $access) { @('-f', $access) } else { @() }
    & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
        --env-file $BudgetFile -f (Join-Path $Root 'compose.yaml') `
        -f (Join-Path $Root 'compose.qwen4.yaml') @overlays @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Qwen4 Compose failed (exit $LASTEXITCODE). See output above." }
}

function Assert-NoConcurrentBuildOrDownload {
    $downloads = & $DockerPath ps -q --filter 'label=com.docker.compose.project=local-ai-server' `
        --filter 'label=com.docker.compose.service=qwen4-tools'
    if ($LASTEXITCODE -ne 0) { throw 'Cannot check for a retained downloader; do not launch a duplicate.' }
    if ($downloads) { throw 'A Qwen4 downloader is already running. Wait for or inspect that container; do not start duplicate downloads or GPU loading.' }
    $builds = @(Get-CimInstance Win32_Process | Where-Object {
        $_.Name -match '^docker.*exe$' -and $_.CommandLine -match [regex]::Escape($Root) -and
        $_.CommandLine -match 'build open-terminal'
    })
    if ($builds.Count) { throw 'The CAD image build is running; keep download/build/model loading sequential.' }
}

function Inspect-QwenBudget {
    # Probe the unchanged working image; do not modify its conservative small-model budget.
    $output = & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
        -f (Join-Path $Root 'compose.yaml') run --rm --no-deps tools /checks/qwen4-memory.py
    if ($LASTEXITCODE -ne 0) { throw 'Bounded Qwen4 memory/architecture probe failed.' }
    $line = @($output | Where-Object { $_ -match '^\{"passed": true' }) | Select-Object -Last 1
    if (-not $line) { throw 'Qwen4 probe did not return a valid memory receipt.' }
    $proof = $line | ConvertFrom-Json
    $installed = (Get-CimInstance Win32_PhysicalMemory | Measure-Object Capacity -Sum).Sum
    $os = Get-CimInstance Win32_OperatingSystem
    $nvml = & nvidia-smi --id=0 --query-gpu=memory.total --format=csv,noheader,nounits
    if ($LASTEXITCODE -ne 0 -or $nvml -notmatch '^\s*\d+\s*$') { throw 'Cannot determine dedicated GPU carveout from NVML.' }
    $dedicated = [double]$nvml * 1MB
    $visible = $os.TotalVisibleMemorySize * 1KB
    # Require evidence for a separate carveout, rather than summing overlapping reports.
    if ($installed -lt 120GB -or $dedicated -lt 54GB -or $visible -lt 56GB -or
        $installed -lt $dedicated + $visible - 4GB) {
        throw 'This FP8 trial requires verified ~128 GiB installed, >=54 GiB dedicated GPU and >=56 GiB Windows-usable memory. Review actual partitioning before a trial.'
    }
    $hostDelta = $proof.linux_before.MemAvailable - $proof.linux_allocated.MemAvailable
    if ($hostDelta -gt 512MB) {
        throw 'Bounded GPU allocation consumed substantial Linux memory; separate-carveout assumption is not supported on this machine.'
    }
    if ($proof.linux_before.MemTotal -lt 30GB) {
        throw 'Linux has less than 30 GiB total memory; the 20.5 GB FP8 host embedding table needs more host headroom. Any WSL change requires user approval.'
    }
    $targetBudget = [math]::Min(46.5GB, $dedicated * 0.85)
    $fraction = [math]::Floor(($targetBudget / $proof.cuda_reported_total) * 100) / 100
    $budget = $fraction * $proof.cuda_reported_total
    if ($budget -lt 44GB -or $budget -gt $dedicated * 0.85) {
        throw 'Cannot establish a conservative 44+ GiB device budget within the dedicated carveout.'
    }
    "QWEN4_GPU_UTILIZATION=$($fraction.ToString('0.00', [Globalization.CultureInfo]::InvariantCulture))" |
        Set-Content -LiteralPath $BudgetFile -Encoding ascii
    $proof | Add-Member -NotePropertyName installed_bytes -NotePropertyValue $installed
    $proof | Add-Member -NotePropertyName windows_usable_bytes -NotePropertyValue $visible
    $proof | Add-Member -NotePropertyName dedicated_gpu_bytes -NotePropertyValue $dedicated
    $proof | Add-Member -NotePropertyName gpu_budget_bytes -NotePropertyValue $budget
    $proof | Add-Member -NotePropertyName gpu_utilization -NotePropertyValue $fraction
    $proof | Add-Member -NotePropertyName checked_at -NotePropertyValue (Get-Date -Format o)
    $proof | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $State 'qwen4-memory.json')
    Invoke-QwenCompose @('config', '--quiet')
    $proof | Format-List
}

function Restore-Small {
    Assert-QwenWebUIImage
    $access = Join-Path $State 'access.compose.json'
    $overlays = if (Test-Path -LiteralPath $access) { @('-f', $access) } else { @() }
    & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
        -f (Join-Path $Root 'compose.yaml') @overlays up -d --no-build --pull never --wait --wait-timeout 900 inference webui
    if ($LASTEXITCODE -ne 0) { throw 'Small-model restoration did not become healthy. Inspect normal Compose logs; volumes and configuration are preserved.' }
}

function Assert-QwenWebUIImage {
    $configuration = @{}
    foreach ($line in Get-Content -LiteralPath (Join-Path $Root '.env')) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $configuration[$Matches[1]] = $Matches[2] }
    }
    Assert-WebUIStartup $Root $DockerPath $configuration
}

function Verify-Qwen {
    $keyLine = Get-Content (Join-Path $Root '.env') | Where-Object { $_ -match '^INFERENCE_API_KEY=' }
    $env:VERIFY_API_KEY = $keyLine.Substring('INFERENCE_API_KEY='.Length)
    try {
        Invoke-QwenCompose @('exec', '-T', '-e', 'VERIFY_API_KEY', 'inference', 'python3', '-c',
            'import os,json,urllib.request; r=urllib.request.Request("http://127.0.0.1:8000/v1/models",headers={"Authorization":"Bearer "+os.environ["VERIFY_API_KEY"]}); d=json.load(urllib.request.urlopen(r,timeout=10)); assert any(m["id"]=="qwen4-35b-a3b" for m in d["data"]), "Qwen4 is not the active model"; print("Qwen4 alias verified.")')
        $output = Get-Content -Raw (Join-Path $Root 'checks\verify-qwen4-tools.py') |
            & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
                --env-file $BudgetFile -f (Join-Path $Root 'compose.yaml') `
                -f (Join-Path $Root 'compose.qwen4.yaml') exec -T -e VERIFY_API_KEY inference python3 -
        if ($LASTEXITCODE -ne 0) { throw 'Qwen4 automatic tool-call parsing/result round trip failed.' }
        $output | Set-Content (Join-Path $State 'qwen4-tools-verification.json')
        $output
        $images = Get-Content -Raw (Join-Path $Root 'checks\verify-qwen4-images.py') |
            & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
                --env-file $BudgetFile -f (Join-Path $Root 'compose.yaml') `
                -f (Join-Path $Root 'compose.qwen4.yaml') exec -T -e VERIFY_API_KEY inference python3 -
        if ($LASTEXITCODE -ne 0) { throw 'Qwen4 bounded multi-image regression failed.' }
        $images | Set-Content (Join-Path $State 'qwen4-images-verification.json')
        $images
    } finally { Remove-Item Env:\VERIFY_API_KEY -ErrorAction SilentlyContinue }
    & (Join-Path $Root 'Setup.ps1') -Stage Verify -DirectOnly
    $receipt = Get-Content -Raw (Join-Path $State 'direct-verification.json') | ConvertFrom-Json
    $receipt | Add-Member -NotePropertyName checkpoint -NotePropertyValue $Model
    $receipt | Add-Member -NotePropertyName revision -NotePropertyValue $Revision
    $receipt | ConvertTo-Json | Set-Content (Join-Path $State 'qwen4-verification.json')
}

switch ($Stage) {
    'Inspect' { Inspect-QwenBudget }
    'Download' {
        Assert-NoConcurrentBuildOrDownload
        Inspect-QwenBudget
        $os = Get-CimInstance Win32_OperatingSystem
        if ($os.FreePhysicalMemory * 1KB -lt 12GB) {
            throw 'Less than 12 GiB Windows RAM is available; do not start the bounded downloader under host pressure.'
        }
        $linux = & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
            -f (Join-Path $Root 'compose.yaml') exec -T inference python3 -c `
            'import json; print(json.dumps({k:int(v.split()[0])*1024 for k,v in (line.split(":",1) for line in open("/proc/meminfo")) if k=="MemAvailable"}))'
        if ($LASTEXITCODE -ne 0 -or ($linux | ConvertFrom-Json).MemAvailable -lt 8GB) {
            throw 'Cannot confirm at least 8 GiB available Linux memory with the working fallback running. Recover it before downloading.'
        }
        if ((Get-PSDrive -Name ([IO.Path]::GetPathRoot($Root).Substring(0, 1))).Free -lt 110GB) {
            throw 'Keep at least 110 GiB free for the 60.2 GB pinned checkpoint, cache and runtime headroom.'
        }
        Invoke-QwenCompose @('run', '--rm', '--no-deps', 'qwen4-tools', '/checks/download-qwen4.py')
        @{ model = $Model; revision = $Revision; completed_at = (Get-Date -Format o) } |
            ConvertTo-Json | Set-Content (Join-Path $State 'qwen4-download.json')
    }
    'Trial' {
        Assert-QwenWebUIImage
        . (Join-Path $Root 'lan-network.ps1')
        Warn-LanStartup $Root
        Assert-NoConcurrentBuildOrDownload
        Inspect-QwenBudget
        $receiptPath = Join-Path $State 'qwen4-download.json'
        if (-not (Test-Path $receiptPath)) { throw 'Run Qwen4 Download first; startup is offline.' }
        $download = Get-Content -Raw $receiptPath | ConvertFrom-Json
        if ($download.model -ne $Model -or $download.revision -ne $Revision) { throw 'Qwen4 download receipt does not match the pinned profile.' }
        $keyLine = Get-Content (Join-Path $Root '.env') | Where-Object { $_ -match '^INFERENCE_API_KEY=' }
        $key = $keyLine.Substring('INFERENCE_API_KEY='.Length)
        try {
            # Same inference service is recreated, so both models never reside together.
            if ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB -lt 24GB) {
                throw 'Less than 24 GiB Windows RAM is available before the trial; close other workloads rather than changing the GPU carveout.'
            }
            Invoke-QwenCompose @('stop', 'inference')
            $hostMemory = & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
                -f (Join-Path $Root 'compose.yaml') exec -T webui python3 -c `
                'import json; print(json.dumps({k:int(v.split()[0])*1024 for k,v in (line.split(":",1) for line in open("/proc/meminfo")) if k in ("MemTotal","MemAvailable")}))'
            if ($LASTEXITCODE -ne 0) { throw 'Cannot inspect Linux host memory after stopping the small model.' }
            $hostBudget = $hostMemory | ConvertFrom-Json
            if ($hostBudget.MemAvailable -lt 28GB -or $hostBudget.MemTotal -lt 31GB) {
                throw 'The bounded 28 GiB Qwen4 container needs 28 GiB available Linux RAM and at least 3 GiB outside its limit. No global WSL change was made.'
            }
            Invoke-QwenCompose @('up', '-d', '--no-deps', '--no-build', '--pull', 'never', '--wait', '--wait-timeout', '2100', 'inference', 'webui')
            Verify-Qwen
            Write-Host 'Qwen4 FP8 text+image/tool trial passed and is now active; WebUI retains users/data. Reload WebUI and select qwen4-35b-a3b. Run Restore to return to the small model.'
        } catch {
            $failure = $_
            $logs = & $DockerPath compose --project-directory $Root --env-file (Join-Path $Root '.env') `
                --env-file $BudgetFile -f (Join-Path $Root 'compose.yaml') `
                -f (Join-Path $Root 'compose.qwen4.yaml') logs --no-color --tail 150 inference 2>&1
            ($logs -join "`n").Replace($key, '[REDACTED]') |
                Set-Content (Join-Path $State 'qwen4-trial.log')
            Write-Warning 'Qwen4 did not pass. Sanitized failure logs saved; restoring the small model without deleting data.'
            Restore-Small
            throw $failure
        }
    }
    'Verify' { Verify-Qwen }
    'Restore' {
        . (Join-Path $Root 'lan-network.ps1')
        Warn-LanStartup $Root
        Restore-Small
        & (Join-Path $Root 'Setup.ps1') -Stage Verify -DirectOnly
        Write-Host 'Working small model restored; Qwen4 cache, WebUI accounts and chats preserved.'
    }
}

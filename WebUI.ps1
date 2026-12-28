#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Build', 'Verify', 'Apply', 'Rollback')]
    [string]$Stage = 'Verify',
    [switch]$AllowRestart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
$EnvFile = Join-Path $Root '.env'
$State = Join-Path $Root '.state'
$Image = 'local-ai-server/webui:0.14.3-cadfix2'
$PreviousImage = 'local-ai-server/webui:0.14.3-cadfix1'
$BaseImage = 'ghcr.io/open-webui/open-webui@sha256:2fd7822caace87f6280511ac393ad943eef17abfdf6951b86b39f75c91fdf0c2'
$BuildReceipt = Join-Path $State 'webui-overlay-build.json'
if ($Stage -in @('Build', 'Verify', 'Apply')) {
    $required = @(
        'open_webui\main.py',
        'open_webui\utils\chat_lifecycle.py',
        'open_webui\utils\context_compaction.py',
        'open_webui\utils\context_budget_policy.json',
        'open_webui\utils\middleware.py',
        'open_webui\utils\subagents.py',
        'open_webui\utils\tool_approval.py',
        'tests\test_lifecycle.py',
        'tests\test_compaction_accounting.py'
    )
    foreach ($relative in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $Root "webui-runtime\$relative") -PathType Leaf)) {
            throw 'External reviewed Open WebUI application inputs are missing. See webui-runtime\README.md; local unpublished branches are not a public patched artifact. No Docker operation or runtime state creation performed.'
        }
    }
}
$command = Get-Command docker -ErrorAction SilentlyContinue
$Docker = if ($command) { $command.Source } else { $null }
foreach ($candidate in @(
    "$env:LOCALAPPDATA\Programs\DockerDesktop\resources\bin\docker.exe",
    "$env:ProgramFiles\Docker\Docker\resources\bin\docker.exe"
)) {
    if (-not $Docker -and (Test-Path -LiteralPath $candidate)) { $Docker = $candidate }
}
if (-not $Docker) { throw 'Docker CLI is missing. Run Setup.ps1 Prerequisites.' }
$env:PATH = "$(Split-Path -Parent $Docker);$env:PATH"
New-Item -ItemType Directory -Force $State | Out-Null

function Invoke-Docker {
    param([string[]]$Arguments)
    & $Docker @Arguments
    if ($LASTEXITCODE -ne 0) { throw "Docker failed (exit $LASTEXITCODE); no volumes were removed." }
}

function Get-Settings {
    if (-not (Test-Path -LiteralPath $EnvFile)) { throw 'Run Setup.ps1 Configure first.' }
    $values = @{}
    foreach ($line in Get-Content -LiteralPath $EnvFile) {
        if ($line -match '^([A-Z_]+)=(.*)$') { $values[$Matches[1]] = $Matches[2] }
    }
    if (-not $values['CONTAINER_PLATFORM']) { throw 'CONTAINER_PLATFORM is missing.' }
    return $values
}

function Get-OverlayDigest {
    $runtime = Join-Path $Root 'webui-runtime'
    $entries = Get-ChildItem -LiteralPath $runtime -Recurse -File |
        Where-Object { $_.Extension -ne '.pyc' -and $_.FullName -notmatch '[\\/]__pycache__[\\/]' } |
        Sort-Object FullName | ForEach-Object {
            $relative = [IO.Path]::GetRelativePath($runtime, $_.FullName).Replace('\', '/')
            "$relative $((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash)"
        }
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes(($entries -join "`n")))).ToLowerInvariant()
}

function Test-Overlay {
    if (-not (Test-Path -LiteralPath $BuildReceipt)) { throw 'Run WebUI.ps1 -Stage Build first.' }
    $receipt = Get-Content -Raw -LiteralPath $BuildReceipt | ConvertFrom-Json
    if ($receipt.source_digest -ne (Get-OverlayDigest)) {
        throw 'Overlay source changed since its build. Rebuild before verification or activation.'
    }
    $actual = Invoke-Docker @('image', 'inspect', '--format', '{{.Id}}', $Image)
    if ($actual -ne $receipt.image_id) { throw 'Overlay image tag changed since its verified build.' }
    Invoke-Docker @('run', '--rm', '--pull=never', '--network', 'none',
        '--cpus=1', '--memory=512m', '--memory-swap=512m', '--pids-limit=128',
        '--read-only', '--user=1000:1000', '--security-opt=no-new-privileges',
        '--cap-drop=ALL', '--tmpfs', '/tmp:rw,noexec,nosuid,size=64m,mode=1777',
        '--env', 'HOME=/tmp', '--env', 'PYTHONDONTWRITEBYTECODE=1',
        '--env', 'PYTHONPYCACHEPREFIX=/tmp/pycache',
        '--entrypoint', '/usr/bin/timeout', $Image,
        '--kill-after=5s', '180s', 'python3', '/opt/local-ai-overlay/run_tests.py')
}

function Set-WebUIImage {
    param([string]$Value)
    $lines = @(Get-Content -LiteralPath $EnvFile)
    if (@($lines | Where-Object { $_ -match '^WEBUI_IMAGE=' }).Count -ne 1) {
        throw 'Expected exactly one WEBUI_IMAGE setting; configuration was not changed.'
    }
    # Replace only the image selection; keep all existing keys and the file ACL.
    $updated = $lines -replace '^WEBUI_IMAGE=.*$', "WEBUI_IMAGE=$Value"
    [IO.File]::WriteAllLines($EnvFile, $updated, [Text.UTF8Encoding]::new($false))
}

function Test-ContextBudgetProvider {
    $policies = (Get-Content -Raw -LiteralPath (
        Join-Path $Root 'webui-runtime\open_webui\utils\context_budget_policy.json'
    ) | ConvertFrom-Json -AsHashtable).models
    $format = '{{ $served := "" }}{{ $capacity := "" }}{{ $previous := "" }}{{ $duplicate := false }}' +
        '{{ range .Config.Cmd }}{{ if eq $previous "--served-model-name" }}' +
        '{{ if ne $served "" }}{{ $duplicate = true }}{{ end }}{{ $served = . }}{{ end }}' +
        '{{ if eq $previous "--max-model-len" }}{{ if ne $capacity "" }}{{ $duplicate = true }}' +
        '{{ end }}{{ $capacity = . }}{{ end }}{{ $previous = . }}{{ end }}' +
        '{"served_model_name":{{json $served}},"max_model_len":{{json $capacity}},"ambiguous":{{json $duplicate}}}'
    $provider = Invoke-Docker @('inspect', '--format', $format,
        'local-ai-server-inference-1') | ConvertFrom-Json
    $matched = @($policies.Keys | Where-Object { $_ -ceq $provider.served_model_name })
    if ($provider.ambiguous -or $matched.Count -ne 1) {
        throw 'Cannot bind the context policy to exactly one currently served model. No activation performed.'
    }
    $capacity = 0
    if (-not [int]::TryParse([string]$provider.max_model_len, [ref]$capacity) -or
        $capacity -ne $policies[$matched[0]].context_window_tokens) {
        throw 'Running inference context differs from the packaged policy. Review it before activation; no engine change was made.'
    }
}

function Restart-WebUI {
    $arguments = @('compose', '--project-directory', $Root, '--env-file', $EnvFile,
        '-f', (Join-Path $Root 'compose.yaml'))
    $access = Join-Path $State 'access.compose.json'
    if (Test-Path -LiteralPath $access) { $arguments += @('-f', $access) }
    # No dependencies: never reload inference or recreate the terminal.
    Invoke-Docker ($arguments + @('up', '-d', '--no-deps', '--wait', '--wait-timeout', '180', 'webui'))
    $health = Invoke-RestMethod 'http://127.0.0.1:3000/health' -TimeoutSec 10
    if (-not $health.status) { throw 'WebUI health response did not confirm readiness.' }
}

switch ($Stage) {
    'Build' {
        $settings = Get-Settings
        $digest = Get-OverlayDigest
        Invoke-Docker @('build', '--network', 'none', '--platform', $settings['CONTAINER_PLATFORM'],
            '--build-arg', "WEBUI_BASE_IMAGE=$BaseImage", '--tag', $Image,
            (Join-Path $Root 'webui-runtime'))
        if ($digest -ne (Get-OverlayDigest)) { throw 'Overlay source changed during build; rerun Build.' }
        $id = Invoke-Docker @('image', 'inspect', '--format', '{{.Id}}', $Image)
        @{ checked_at = (Get-Date -Format o); image = $Image; image_id = $id;
           source_digest = $digest; base_image = $BaseImage } |
            ConvertTo-Json | Set-Content -LiteralPath $BuildReceipt
        Test-Overlay
    }
    'Verify' { Test-Overlay }
    'Apply' {
        if (-not $AllowRestart) { throw 'Wait for all users to stop active chats, then pass -AllowRestart. Only WebUI will restart.' }
        Test-ContextBudgetProvider
        Test-Overlay
        $settings = Get-Settings
        if ($settings['WEBUI_IMAGE'] -notin @($BaseImage, $PreviousImage, $Image)) {
            throw 'Unexpected WebUI image selection; preserve it and review before replacing.'
        }
        Set-WebUIImage $Image
        try {
            Restart-WebUI
        } catch {
            throw "WebUI activation failed: $($_.Exception.Message) Configuration selects the overlay. Use -Stage Rollback -AllowRestart to restore the pinned upstream image; volumes are unchanged."
        }
        $id = Invoke-Docker @('compose', '--project-directory', $Root, '--env-file', $EnvFile,
            '-f', (Join-Path $Root 'compose.yaml'), 'ps', '-q', 'webui')
        $actual = Invoke-Docker @('inspect', '--format', '{{.Image}}', $id)
        $expected = Invoke-Docker @('image', 'inspect', '--format', '{{.Id}}', $Image)
        if ($actual -ne $expected) { throw 'Running WebUI does not match the verified overlay image.' }
        @{ checked_at = (Get-Date -Format o); image = $Image; image_id = $actual; health = 'ready';
           inference_restarted = $false; terminal_restarted = $false } |
            ConvertTo-Json | Set-Content (Join-Path $State 'webui-overlay-verification.json')
        Write-Host 'WebUI overlay is active and healthy. Existing accounts/chats and volumes are retained.'
    }
    'Rollback' {
        if (-not $AllowRestart) { throw 'Wait for active chats to stop, then pass -AllowRestart.' }
        $settings = Get-Settings
        if ($settings['WEBUI_IMAGE'] -notin @($BaseImage, $PreviousImage, $Image)) {
            throw 'Unexpected WebUI image selection; configuration was not changed.'
        }
        Set-WebUIImage $BaseImage
        Restart-WebUI
        Write-Host 'Pinned upstream WebUI image restored; no data volumes were removed.'
    }
}

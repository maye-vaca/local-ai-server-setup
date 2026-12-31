#Requires -Version 7.2
Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot 'docker-setup.ps1')

function Invoke-WebUICommand {
    param([string]$File, [string[]]$Arguments, [string]$Label, [int]$TimeoutSeconds = 120)
    $result = Invoke-DockerCommand $File $Arguments $TimeoutSeconds
    if ($result.ExitCode -ne 0) {
        throw "$Label failed or timed out; raw diagnostics withheld. No automatic fallback or service reset."
    }
    $result.Output.Trim()
}

function Get-WebUIPin {
    param([string]$Root)
    $pin = Get-Content -Raw -LiteralPath (Join-Path $Root 'webui-runtime\source.json') | ConvertFrom-Json
    if ($pin.repository -cne 'https://github.com/maye-vaca/open-webui.git' -or
        $pin.revision -cnotmatch '^[a-f0-9]{40}$' -or $pin.policy_interface_version -ne 1) {
        throw 'Invalid pinned WebUI repository/revision/interface; no acquisition or build permitted.'
    }
    $pin
}

function Get-WebUIImage {
    param([string]$Root)
    "local-ai-server/webui:fork-$((Get-WebUIPin $Root).revision)"
}

function Get-WebUIPolicyHash {
    param([string]$Root)
    $path = Join-Path $Root 'webui-runtime\context-budget-policy.json'
    $policy = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json -AsHashtable
    if ($policy.version -ne 1 -or $policy.models -isnot [hashtable] -or -not $policy.models.Count) {
        throw 'Invalid server context policy; no build or image selection permitted.'
    }
    foreach ($model in $policy.models.Values) {
        foreach ($field in @('context_window_tokens', 'default_output_tokens', 'maximum_output_tokens',
            'summary_output_tokens', 'estimation_margin_tokens', 'input_compaction_threshold', 'input_compaction_cap')) {
            if ($model[$field] -isnot [long] -and $model[$field] -isnot [int]) {
                throw 'Context policy numeric fields must be positive integers.'
            }
            if ($model[$field] -le 0) { throw 'Context policy numeric fields must be positive integers.' }
        }
        if ($model.default_output_tokens -gt $model.maximum_output_tokens -or
            $model.input_compaction_threshold -gt $model.input_compaction_cap -or
            $model.input_compaction_cap + $model.maximum_output_tokens + $model.estimation_margin_tokens -gt
                $model.context_window_tokens) {
            throw 'Context policy reserves do not fit the explicit provider window.'
        }
    }
    (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Assert-WebUISource {
    param([string]$Root, [string]$Git)
    $pin = Get-WebUIPin $Root
    $source = Join-Path $Root '.state\webui-source'
    if (-not (Test-Path -LiteralPath (Join-Path $source '.git'))) {
        throw 'Pinned fork source is missing. Run WebUI.ps1 -Stage Acquire first.'
    }
    $head = Invoke-WebUICommand $Git @('-C', $source, 'rev-parse', 'HEAD') 'Source revision check'
    $dirty = Invoke-WebUICommand $Git @('-C', $source, 'status', '--porcelain', '--untracked-files=all') 'Source cleanliness check'
    if ($head -cne $pin.revision -or $dirty) {
        throw 'Acquired fork source revision or worktree differs; preserve it and review before rebuilding.'
    }
    foreach ($relative in @('Dockerfile', 'package.json', 'package-lock.json', 'LICENSE',
        'backend\requirements.lock', 'backend\open_webui\utils\context_budget.py',
        'backend\tests\test_context_budget.py', 'backend\tests\test_context_compaction.py',
        'backend\tests\test_chat_lifecycle.py')) {
        if (-not (Test-Path -LiteralPath (Join-Path $source $relative) -PathType Leaf)) {
            throw 'Pinned fork lacks the supported external context-policy interface/build/test closure. Publish and pin the reviewed app commit first.'
        }
    }
    $source
}

function Receive-WebUISource {
    param([string]$Root, [string]$Git)
    $pin = Get-WebUIPin $Root
    $source = Join-Path $Root '.state\webui-source'
    if (Test-Path -LiteralPath $source) {
        if (-not (Test-Path -LiteralPath (Join-Path $source '.git') -PathType Container)) {
            throw 'Acquisition folder already exists without expected Git metadata; preserve it before retrying.'
        }
        $head = Invoke-DockerCommand $Git @('-C', $source, 'rev-parse', '--verify', 'HEAD') 120
        if ($head.ExitCode -eq 0) { return Assert-WebUISource $Root $Git }
        $refs = Invoke-WebUICommand $Git @('-C', $source, 'for-each-ref', '--format=%(refname)') 'Incomplete acquisition reference check'
        $files = @(Get-ChildItem -LiteralPath $source -Force | Where-Object { $_.Name -ne '.git' })
        if ($refs -or $files.Count) {
            throw 'Incomplete acquisition contains source or refs; preserve it before retrying.'
        }
    } else {
        $null = New-Item -ItemType Directory -Path $source -Force
        $null = Invoke-WebUICommand $Git @('-C', $source, 'init') 'Source initialization'
    }
    $null = Invoke-WebUICommand $Git @('-C', $source, 'config', 'core.autocrlf', 'false') 'Source checkout configuration'
    $null = Invoke-WebUICommand $Git @('-C', $source, 'config', 'core.longpaths', 'true') 'Source long-path configuration'
    $null = Invoke-WebUICommand $Git @('-C', $source, 'fetch', '--depth=1', $pin.repository, $pin.revision) 'Pinned public fork acquisition' 600
    $null = Invoke-WebUICommand $Git @('-C', $source, 'checkout', '--detach', 'FETCH_HEAD') 'Pinned source checkout'
    Assert-WebUISource $Root $Git
}

function Assert-WebUIReceipt {
    param([string]$Root, [string]$Docker, [string]$Platform)
    $path = Join-Path $Root '.state\webui-build.json'
    if (-not (Test-Path -LiteralPath $path)) { throw 'Verified fork build receipt missing; run Build then Verify.' }
    $receipt = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
    $pin = Get-WebUIPin $Root
    $image = Get-WebUIImage $Root
    $id = Invoke-WebUICommand $Docker @('image', 'inspect', '--format', '{{.Id}}', $image) 'Local image identity'
    if ($receipt.revision -cne $pin.revision -or $receipt.repository -cne $pin.repository -or
        $receipt.image -cne $image -or $receipt.image_id -cne $id -or
        $receipt.platform -cne $Platform -or $receipt.policy_sha256 -cne (Get-WebUIPolicyHash $Root)) {
        throw 'Fork build/image/platform/policy binding differs; no image selection or startup permitted.'
    }
    $receipt
}

function Assert-WebUIStartup {
    param([string]$Root, [string]$Docker, [hashtable]$Configuration)
    $expected = Get-WebUIImage $Root
    if ($Configuration.WEBUI_IMAGE -cne $expected) {
        throw 'WEBUI_IMAGE is not the pinned local fork. Run WebUI.ps1 Build, Verify and Select explicitly; no upstream/local-image substitution or registry pull.'
    }

    $receipt = Assert-WebUIReceipt $Root $Docker $Configuration.CONTAINER_PLATFORM
    if ($receipt.tests_passed -ne $true) { throw 'Fork regression verification is incomplete; run Verify before startup.' }
}

function Test-WebUIImage {
    param([string]$Root, [string]$Docker, [string]$Platform)
    $receipt = Assert-WebUIReceipt $Root $Docker $Platform
    $receipt.tests_passed = $false
    $receipt | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Root '.state\webui-build.json')
    $code = @'
import runpy
import unittest
runpy.run_module("open_webui.utils.context_budget", run_name="__main__")
suite = unittest.TestSuite()
for name in ("test_context_budget.py", "test_context_compaction.py", "test_chat_lifecycle.py"):
    loaded = unittest.defaultTestLoader.discover("/app/backend/tests", pattern=name)
    if loaded.countTestCases() == 0:
        raise SystemExit("Required regression suite missing: " + name)
    suite.addTests(loaded)
result = unittest.TextTestRunner(verbosity=2).run(suite)
if not result.wasSuccessful() or result.skipped:
    raise SystemExit("Required regressions failed or skipped")
'@
    $null = Invoke-WebUICommand $Docker @('run', '--rm', '--pull=never', '--network', 'none',
        '--cpus=1', '--memory=1g', '--memory-swap=1g', '--pids-limit=128',
        '--read-only', '--user=1000:1000', '--cap-drop=ALL', '--security-opt=no-new-privileges',
        '--tmpfs', '/tmp:rw,nosuid,size=128m,mode=1777', '--env', 'HOME=/tmp',
        '--env', 'PYTHONDONTWRITEBYTECODE=1', '--env', 'OFFLINE_MODE=true',
        '--env', 'ENABLE_CONTEXT_COMPACTION=true',
        '--env', 'HF_HUB_OFFLINE=1', '--env', 'LIFECYCLE_TEST_DATABASE=1',
        '--env', 'DATABASE_URL=sqlite:////tmp/lifecycle.db', '--env', 'DATA_DIR=/tmp/data',
        '--mount', "type=bind,src=$(Join-Path $Root 'webui-runtime\context-budget-policy.json'),dst=/etc/local-ai/context-budget-policy.json,readonly",
        '--env', 'CONTEXT_BUDGET_POLICY_FILE=/etc/local-ai/context-budget-policy.json',
        '--entrypoint', 'python3', $receipt.image, '-c', $code) 'Isolated fork regressions' 180
    $receipt = Assert-WebUIReceipt $Root $Docker $Platform
    $receipt.tests_passed = $true
    $receipt | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Root '.state\webui-build.json')
}

function Set-WebUIImage {
    param([string]$Root, [string]$Value)
    $path = Join-Path $Root '.env'
    $lines = @(Get-Content -LiteralPath $path)
    if (@($lines | Where-Object { $_ -match '^WEBUI_IMAGE=' }).Count -ne 1) {
        throw 'Expected exactly one WEBUI_IMAGE; existing configuration preserved.'
    }
    [IO.File]::WriteAllLines($path, ($lines -replace '^WEBUI_IMAGE=.*$', "WEBUI_IMAGE=$Value"),
        [Text.UTF8Encoding]::new($false))
}

function Assert-WebUIPolicyProvider {
    param([string]$Root, $Provider)
    $null = Get-WebUIPolicyHash $Root
    $policy = Get-Content -Raw -LiteralPath (Join-Path $Root 'webui-runtime\context-budget-policy.json') |
        ConvertFrom-Json -AsHashtable
    $capacity = 0
    if ($Provider.ambiguous -ne $false -or
        -not [int]::TryParse([string]$Provider.max_model_len, [ref]$capacity)) {
        throw 'Active provider alias/window is absent or ambiguous; no activation performed.'
    }
    $matches = @($policy.models.Keys | Where-Object {
        $_ -ceq $Provider.served_model_name -or $Provider.served_model_name -cin $policy.models[$_].aliases
    })
    if ($matches.Count -eq 1 -and $capacity -eq $policy.models[$matches[0]].context_window_tokens) { return }
    if ($matches.Count -eq 0 -and $Provider.served_model_name -ceq 'qwen2.5-vl-3b' -and $capacity -eq 4096) { return }
    throw 'Active provider window/model differs from the reviewed policy/profile; no activation performed.'
}

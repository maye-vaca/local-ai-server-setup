#Requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'webui-build.ps1')
$scratch = Join-Path $PSScriptRoot ('packaging-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path (Join-Path $scratch 'webui-runtime') -Force
$cases = 0
function Assert($Value) { if (-not $Value) { throw 'Packaging assertion failed.' } }
function Reject([scriptblock]$Body, [string]$Pattern) {
    try { & $Body | Out-Null } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }; return
    }
    throw 'Expected packaging rejection missing.'
}
$script:pin = Get-WebUIPin $root
$script:imageId = 'sha256:' + ('a' * 64)
$script:head = $script:pin.revision
$script:dirty = ''
$script:regressionFailure = $false
$script:fetchFailure = $false
$script:sourceTemplate = ''
$script:commands = [Collections.Generic.List[object]]::new()
function Invoke-DockerCommand([string]$File, [string[]]$Arguments, [int]$TimeoutSeconds) {
    if ($File -ne 'MOCK-NO-EXECUTION') { throw 'Live command forbidden by fixture.' }
    if ($Arguments -notcontains '--verify') { throw 'Unexpected bounded mock command.' }
    [pscustomobject]@{ExitCode= $(if($script:head){0}else{1});Output=$script:head}
}
function Invoke-WebUICommand([string]$File, [string[]]$Arguments, [string]$Label, [int]$TimeoutSeconds = 120) {
    if ($File -ne 'MOCK-NO-EXECUTION') { throw 'Live command forbidden by fixture.' }
    $script:commands.Add(@($Arguments))
    if ($Arguments[0] -eq 'image') { return $script:imageId }
    if ($Arguments -contains 'rev-parse') { return $script:head }
    if ($Arguments -contains 'status') { return $script:dirty }
    if ($Arguments -contains 'for-each-ref' -or $Arguments -contains 'config') { return '' }
    if ($Arguments -contains 'fetch') {
        if ($script:fetchFailure) { throw 'Mock public fetch failed' }
        return ''
    }
    if ($Arguments -contains 'checkout') {
        foreach ($fixtureFile in Get-ChildItem -LiteralPath $script:sourceTemplate -Recurse -File) {
            $relative = $fixtureFile.FullName.Substring($script:sourceTemplate.Length + 1)
            $destination = Join-Path $Arguments[1] $relative
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $destination) -Force
            Copy-Item -LiteralPath $fixtureFile.FullName -Destination $destination
        }
        $script:head = $script:pin.revision
        return ''
    }
    if ($Arguments[0] -eq 'run') {
        if ($script:regressionFailure) { throw 'Mock regression failed' }
        return ''
    }
    throw 'Unexpected mock command.'
}
try {
    Copy-Item -LiteralPath (Join-Path $root 'webui-runtime\source.json') -Destination (Join-Path $scratch 'webui-runtime\source.json')
    Copy-Item -LiteralPath (Join-Path $root 'webui-runtime\context-budget-policy.json') -Destination (Join-Path $scratch 'webui-runtime\context-budget-policy.json')
    Assert-WebUIPolicyProvider $scratch ([pscustomobject]@{served_model_name='qwen4-35b-a3b';max_model_len='65536';ambiguous=$false}); $cases++
    Assert-WebUIPolicyProvider $scratch ([pscustomobject]@{served_model_name='qwen2.5-vl-3b';max_model_len='4096';ambiguous=$false}); $cases++
    Reject { Assert-WebUIPolicyProvider $scratch ([pscustomobject]@{served_model_name='qwen4-35b-a3b';max_model_len='32768';ambiguous=$false}) } 'differs'; $cases++
    Reject { Assert-WebUIPolicyProvider $scratch ([pscustomobject]@{served_model_name='qwen4-35b-a3b';max_model_len='65536';ambiguous=$true}) } 'ambiguous'; $cases++
    Assert ((Get-WebUIImage $scratch) -ceq "local-ai-server/webui:fork-$($script:pin.revision)"); $cases++
    Reject { Assert-WebUISource $scratch 'MOCK-NO-EXECUTION' } 'Acquire first'; $cases++
    $source = Join-Path $scratch '.state\webui-source'
    $null = New-Item -ItemType Directory -Path (Join-Path $source '.git') -Force
    Reject { Assert-WebUISource $scratch 'MOCK-NO-EXECUTION' } 'interface/build/test closure'; $cases++
    foreach ($relative in @('Dockerfile', 'package.json', 'package-lock.json', 'LICENSE',
        'backend\requirements.lock', 'backend\open_webui\utils\context_budget.py',
        'backend\tests\test_context_budget.py', 'backend\tests\test_context_compaction.py',
        'backend\tests\test_chat_lifecycle.py')) {
        $path = Join-Path $source $relative
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
        'synthetic test fixture' | Set-Content -LiteralPath $path
    }
    Assert ((Assert-WebUISource $scratch 'MOCK-NO-EXECUTION') -ceq $source); $cases++
    $script:head = 'b' * 40
    Reject { Assert-WebUISource $scratch 'MOCK-NO-EXECUTION' } 'revision or worktree'; $cases++
    $script:head = $script:pin.revision; $script:dirty = ' M Dockerfile'
    Reject { Assert-WebUISource $scratch 'MOCK-NO-EXECUTION' } 'revision or worktree'; $cases++
    $script:dirty = ''
    $script:sourceTemplate = $source
    $retry = Join-Path $scratch 'retry-fixture'
    $null = New-Item -ItemType Directory -Path (Join-Path $retry 'webui-runtime') -Force
    Copy-Item -LiteralPath (Join-Path $scratch 'webui-runtime\source.json') -Destination (Join-Path $retry 'webui-runtime\source.json')
    $null = New-Item -ItemType Directory -Path (Join-Path $retry '.state\webui-source\.git') -Force
    $script:head = ''; $script:fetchFailure = $true
    Reject { Receive-WebUISource $retry 'MOCK-NO-EXECUTION' } 'Mock public fetch failed'; $cases++
    $script:fetchFailure = $false
    Assert ((Receive-WebUISource $retry 'MOCK-NO-EXECUTION') -ceq (Join-Path $retry '.state\webui-source')); $cases++
    Assert (@($script:commands | Where-Object { $_ -contains 'core.longpaths' -and $_ -contains 'true' }).Count -gt 0); $cases++
    $operator = Join-Path $scratch 'operator-fixture'
    $null = New-Item -ItemType Directory -Path (Join-Path $operator 'webui-runtime') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $operator '.state') -Force
    foreach ($relative in @('WebUI.ps1', 'webui-build.ps1', 'docker-setup.ps1',
        'webui-runtime\source.json', 'webui-runtime\context-budget-policy.json')) {
        Copy-Item -LiteralPath (Join-Path $root $relative) -Destination (Join-Path $operator $relative)
    }
    $shim = @'
function Get-DockerInstallation { @{Cli='MOCK-NO-EXECUTION'} }
function Assert-WebUISource { param($Root,$Git) 'synthetic-source' }
function Assert-WebUIReceipt { param($Root,$Docker,$Platform)
    [pscustomobject]@{tests_passed=$true;image_id='synthetic-image-id'}
}
function Invoke-WebUICommand { param($File,$Arguments,$Label,$TimeoutSeconds)
    if($File -ne 'MOCK-NO-EXECUTION'){throw 'Live operator command forbidden'}
    @{label=$Label;arguments=$Arguments}|ConvertTo-Json -Compress|
        Add-Content -LiteralPath (Join-Path $PSScriptRoot '.state\commands.jsonl')
    switch($Label){
        'Active provider policy binding' {
            $window=Get-Content -LiteralPath (Join-Path $PSScriptRoot '.state\window')
            return "{`"served_model_name`":`"qwen4-35b-a3b`",`"max_model_len`":`"$window`",`"ambiguous`":false}"
        }
        'Exact activation configuration' { return '' }
        'WebUI-only activation' { return '' }
        'Activated container identity' { return 'synthetic-container' }
        'Activated image binding' { return 'synthetic-image-id' }
        default {throw 'Unexpected operator command'}
    }
}
'@
    Add-Content -LiteralPath (Join-Path $operator 'webui-build.ps1') -Value $shim
    @("WEBUI_IMAGE=$(Get-WebUIImage $operator)", 'CONTAINER_PLATFORM=linux/arm64',
        'WEBUI_SECRET_KEY=synthetic-preserve') | Set-Content -LiteralPath (Join-Path $operator '.env')
    @('TERMINAL_REPOSITORY_PATH=synthetic-reviewed-folder', 'OPEN_TERMINAL_API_KEY=synthetic') |
        Set-Content -LiteralPath (Join-Path $operator '.state\terminal.env')
    '{}' | Set-Content -LiteralPath (Join-Path $operator '.state\access.compose.json')
    '65536' | Set-Content -LiteralPath (Join-Path $operator '.state\window')
    Reject { & (Join-Path $operator 'WebUI.ps1') -Stage Apply } 'maintenance approval'; $cases++
    & (Join-Path $operator 'WebUI.ps1') -Stage Apply -AllowRestart | Out-Null
    $records = @(Get-Content -LiteralPath (Join-Path $operator '.state\commands.jsonl') | ConvertFrom-Json)
    $activation = @($records | Where-Object { $_.label -eq 'WebUI-only activation' })[0].arguments
    Assert ($activation -contains (Join-Path $operator 'compose.terminal.yaml') -and
        $activation -contains (Join-Path $operator 'compose.repository.yaml') -and
        $activation -contains (Join-Path $operator '.state\access.compose.json') -and
        $activation -contains '--no-deps' -and $activation -contains '--no-build' -and
        $activation -contains 'never' -and $activation[-1] -ceq 'webui'); $cases++
    '32768' | Set-Content -LiteralPath (Join-Path $operator '.state\window')
    $operatorEnv = Get-Content -Raw -LiteralPath (Join-Path $operator '.env')
    Reject { & (Join-Path $operator 'WebUI.ps1') -Stage Apply -AllowRestart } 'differs'; $cases++
    Assert ((Get-Content -Raw -LiteralPath (Join-Path $operator '.env')) -ceq $operatorEnv); $cases++
    $receiptPath = Join-Path $scratch '.state\webui-build.json'
    Reject { Assert-WebUIReceipt $scratch 'MOCK-NO-EXECUTION' 'linux/arm64' } 'receipt missing'; $cases++
    $receipt = @{ repository = $script:pin.repository; revision = $script:pin.revision;
        image = Get-WebUIImage $scratch; image_id = $script:imageId; platform = 'linux/arm64';
        policy_sha256 = Get-WebUIPolicyHash $scratch; tests_passed = $false }
    $receipt | ConvertTo-Json | Set-Content -LiteralPath $receiptPath
    $config = @{ WEBUI_IMAGE = $receipt.image; CONTAINER_PLATFORM = 'linux/arm64' }
    Reject { Assert-WebUIStartup $scratch 'MOCK-NO-EXECUTION' $config } 'verification is incomplete'; $cases++
    $script:regressionFailure = $true
    Reject { Test-WebUIImage $scratch 'MOCK-NO-EXECUTION' 'linux/arm64' } 'Mock regression failed'; $cases++
    Assert ((Get-Content -Raw $receiptPath | ConvertFrom-Json).tests_passed -eq $false); $cases++
    $script:regressionFailure = $false
    Test-WebUIImage $scratch 'MOCK-NO-EXECUTION' 'linux/arm64'
    Assert-WebUIStartup $scratch 'MOCK-NO-EXECUTION' $config; $cases++
    $script:regressionFailure = $true
    Reject { Test-WebUIImage $scratch 'MOCK-NO-EXECUTION' 'linux/arm64' } 'Mock regression failed'; $cases++
    Reject { Assert-WebUIStartup $scratch 'MOCK-NO-EXECUTION' $config } 'verification is incomplete'; $cases++
    $script:regressionFailure = $false
    Test-WebUIImage $scratch 'MOCK-NO-EXECUTION' 'linux/arm64'
    $run = @($script:commands | Where-Object { $_[0] -eq 'run' })[-1]
    Assert ($run -contains '--network' -and $run -contains 'none' -and $run -contains '--pull=never' -and
        ($run[-1] -match 'countTestCases.*|Required regression suite missing') -and
        ($run[-1] -match 'result.skipped')); $cases++
    $before = $script:commands.Count
    Reject { Assert-WebUIStartup $scratch 'MOCK-NO-EXECUTION' @{WEBUI_IMAGE='upstream';CONTAINER_PLATFORM='linux/arm64'} } 'not the pinned local fork'; $cases++
    Assert ($script:commands.Count -eq $before); $cases++
    $script:imageId = 'sha256:' + ('c' * 64)
    Reject { Assert-WebUIStartup $scratch 'MOCK-NO-EXECUTION' $config } 'binding differs'; $cases++
    $script:imageId = $receipt.image_id
    Reject { Assert-WebUIReceipt $scratch 'MOCK-NO-EXECUTION' 'linux/amd64' } 'binding differs'; $cases++
    $policyPath = Join-Path $scratch 'webui-runtime\context-budget-policy.json'
    $policy = Get-Content -Raw $policyPath | ConvertFrom-Json
    $policy.models.'qwen4-35b-a3b'.input_compaction_cap = 40961
    $policy | ConvertTo-Json -Depth 8 | Set-Content $policyPath
    Reject { Assert-WebUIReceipt $scratch 'MOCK-NO-EXECUTION' 'linux/arm64' } 'binding differs'; $cases++
    $policy.models.'qwen4-35b-a3b'.input_compaction_cap = 65000
    $policy | ConvertTo-Json -Depth 8 | Set-Content $policyPath
    Reject { Get-WebUIPolicyHash $scratch } 'do not fit'; $cases++
    $envFile = Join-Path $scratch '.env'
    @('WEBUI_IMAGE=old', 'WEBUI_SECRET_KEY=synthetic-preserve') | Set-Content $envFile
    Set-WebUIImage $scratch $receipt.image
    Assert ((Get-Content $envFile)[1] -ceq 'WEBUI_SECRET_KEY=synthetic-preserve'); $cases++
    'WEBUI_IMAGE=duplicate' | Add-Content $envFile
    Reject { Set-WebUIImage $scratch $receipt.image } 'exactly one'; $cases++
    [pscustomobject]@{result='pass';cases=$cases;scope='source/image/policy/receipt and no-pull fixtures; no Git network or Docker'} | ConvertTo-Json
} finally {
    foreach ($file in Get-ChildItem -LiteralPath $scratch -Recurse -File -Force) { Remove-Item -LiteralPath $file.FullName }
    foreach ($dir in Get-ChildItem -LiteralPath $scratch -Recurse -Directory -Force | Sort-Object { $_.FullName.Length } -Descending) { Remove-Item -LiteralPath $dir.FullName }
    Remove-Item -LiteralPath $scratch
}

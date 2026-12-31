#Requires -Version 7.2
[CmdletBinding()]
param(
    [ValidateSet('Inspect', 'Acquire', 'Build', 'Verify', 'Select', 'Apply')]
    [string]$Stage = 'Inspect',
    [switch]$AllowRestart
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Root = $PSScriptRoot
. (Join-Path $Root 'webui-build.ps1')
$pin = Get-WebUIPin $Root
$image = Get-WebUIImage $Root
$policyHash = Get-WebUIPolicyHash $Root
if ($Stage -eq 'Inspect') {
    [pscustomobject]@{ repository = $pin.repository; revision = $pin.revision;
        image = $image; policy_sha256 = $policyHash; acquired = Test-Path (Join-Path $Root '.state\webui-source') }
    return
}
$git = (Get-Command git -ErrorAction Stop).Source
if ($Stage -eq 'Acquire') { Receive-WebUISource $Root $git; return }
$source = Assert-WebUISource $Root $git
$installation = Get-DockerInstallation
if (-not $installation) { throw 'Docker Desktop missing; run the prerequisite stage and open Desktop yourself.' }
$Docker = $installation.Cli
$settings = @{}
foreach ($line in Get-Content -LiteralPath (Join-Path $Root '.env')) {
    if ($line -match '^([A-Z_]+)=(.*)$') { $settings[$Matches[1]] = $Matches[2] }
}
if ($settings.CONTAINER_PLATFORM -notin @('linux/arm64', 'linux/amd64')) { throw 'Configure the native container platform first.' }
$receiptPath = Join-Path $Root '.state\webui-build.json'
if ($Stage -eq 'Build') {
    $null = Test-DockerRuntime $installation ($settings.CONTAINER_PLATFORM.Split('/')[1])
    $null = Invoke-WebUICommand $Docker @('build', '--platform', $settings.CONTAINER_PLATFORM,
        '--build-arg', "BUILD_HASH=$($pin.revision)", '--label', "org.opencontainers.image.revision=$($pin.revision)",
        '--tag', $image, $source) 'Pinned fork build' 3600
    $null = Assert-WebUISource $Root $git
    if ((Get-WebUIPolicyHash $Root) -cne $policyHash) { throw 'Policy changed during build; do not select image.' }
    $id = Invoke-WebUICommand $Docker @('image', 'inspect', '--format', '{{.Id}}', $image) 'Built image identity'
    @{ repository = $pin.repository; revision = $pin.revision; image = $image; image_id = $id;
        platform = $settings.CONTAINER_PLATFORM; policy_sha256 = $policyHash;
        tests_passed = $false; built_at = [datetime]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content -LiteralPath $receiptPath
    Write-Host 'Pinned fork built; run Verify and Select. No services or configuration changed.'
    return
}
$receipt = Assert-WebUIReceipt $Root $Docker $settings.CONTAINER_PLATFORM
if ($Stage -eq 'Verify') {
    Test-WebUIImage $Root $Docker $settings.CONTAINER_PLATFORM
    Write-Host 'Isolated fork regressions passed; no application services or live data touched.'
    return
}
if ($receipt.tests_passed -ne $true) { throw 'Run Verify successfully before Select or Apply.' }
if ($Stage -eq 'Apply' -and -not $AllowRestart) {
    throw 'Apply restarts only WebUI. Obtain maintenance approval, then pass -AllowRestart.'
}
if ($Stage -eq 'Apply') {
    $format = '{{ $served := "" }}{{ $capacity := "" }}{{ $previous := "" }}{{ $duplicate := false }}' +
        '{{ range .Config.Cmd }}{{ if eq $previous "--served-model-name" }}' +
        '{{ if ne $served "" }}{{ $duplicate = true }}{{ end }}{{ $served = . }}{{ end }}' +
        '{{ if eq $previous "--max-model-len" }}{{ if ne $capacity "" }}{{ $duplicate = true }}' +
        '{{ end }}{{ $capacity = . }}{{ end }}{{ $previous = . }}{{ end }}' +
        '{"served_model_name":{{json $served}},"max_model_len":{{json $capacity}},"ambiguous":{{json $duplicate}}}'
    $provider = Invoke-WebUICommand $Docker @('inspect', '--format', $format,
        'local-ai-server-inference-1') 'Active provider policy binding' | ConvertFrom-Json
    Assert-WebUIPolicyProvider $Root $provider
}
if ($settings.WEBUI_IMAGE -notin @($image,
    'ghcr.io/open-webui/open-webui@sha256:2fd7822caace87f6280511ac393ad943eef17abfdf6951b86b39f75c91fdf0c2',
    'local-ai-server/webui:0.14.3-cadfix1', 'local-ai-server/webui:0.14.3-cadfix2')) {
    throw 'Unknown current WebUI image; no selection or service change performed.'
}
if ($Stage -eq 'Select') {
    Set-WebUIImage $Root $image
    Write-Host 'Pinned verified local fork selected. No service restarted; Start requires this exact receipt/image/policy.'
    return
}
$arguments = @('compose', '--project-directory', $Root, '--env-file', (Join-Path $Root '.env'),
    '-f', (Join-Path $Root 'compose.yaml'))
$terminalEnv = Join-Path $Root '.state\terminal.env'
if (Test-Path -LiteralPath $terminalEnv) {
    $arguments += @('--env-file', $terminalEnv, '-f', (Join-Path $Root 'compose.terminal.yaml'))
    if (Get-Content -LiteralPath $terminalEnv | Where-Object { $_ -match '^TERMINAL_REPOSITORY_PATH=.+$' }) {
        $arguments += @('-f', (Join-Path $Root 'compose.repository.yaml'))
    }
    $arguments += @('--profile', 'terminal')
}
$access = Join-Path $Root '.state\access.compose.json'
if (Test-Path -LiteralPath $access) { $arguments += @('-f', $access) }
$null = Invoke-WebUICommand $Docker ($arguments + @('config', '--quiet')) 'Exact activation configuration'
Set-WebUIImage $Root $image
$null = Invoke-WebUICommand $Docker ($arguments + @('up', '-d', '--no-deps', '--no-build',
    '--pull', 'never', '--wait', '--wait-timeout', '180', 'webui')) 'WebUI-only activation' 210
$id = Invoke-WebUICommand $Docker ($arguments + @('ps', '-q', 'webui')) 'Activated container identity'
$actual = Invoke-WebUICommand $Docker @('inspect', '--format', '{{.Image}}', $id) 'Activated image binding'
if ($actual -cne $receipt.image_id) { throw 'Activated WebUI differs from verified image; configuration remains selected. Inspect before further changes.' }
Write-Host 'Verified fork activated; only WebUI restarted. Native model/workflow qualification remains separate.'

$GraphBase = 'sha256:c8d80c82dc75751cff1a0ace537370bc19263aa7a2cacc775eab755b10832c42'
$GraphBaseTag = 'local-ai-server/cad-terminal:0.19.4-cad1'
$GraphImage = 'local-ai-server/cad-terminal:0.19.4-cadgraph1'
$GraphReceipt = Join-Path $State 'cad-graph-build.json'

function Assert-GraphIdleReceipt {
    param([object]$Receipt, [long]$FreeBytes, [datetime]$Now = [datetime]::UtcNow)
    if ($FreeBytes -lt 8GB) { throw 'Graph maintenance requires at least 8 GiB free host memory.' }
    $checked = if ($Receipt.checked_at -is [datetime]) {
        $Receipt.checked_at.ToUniversalTime()
    } else { [DateTimeOffset]::Parse($Receipt.checked_at).UtcDateTime }
    if ($Receipt.native_runs -ne 0 -or $Receipt.authenticated_owner_matches -ne $true -or
        $Now -lt $checked -or ($Now - $checked).TotalSeconds -gt 60) {
        throw 'Fresh authenticated all-user native-idle receipt required; no service change performed.'
    }
}

function Get-GraphSourceDigest {
    $paths = @('Dockerfile.graph', 'graph-requirements.txt', 'connectivity_smoke.py',
        'wheels\networkx-3.6.1-py3-none-any.whl')
    $text = ($paths | ForEach-Object {
        "$_ $((Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path (Join-Path $Root 'cad-runtime') $_)).Hash)"
    }) -join "`n"
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
        [Text.Encoding]::UTF8.GetBytes($text))).ToLowerInvariant()
}

function Assert-GraphBinding {
    param([object]$Receipt, [string]$Digest, [string]$ImageId)
    if ($Receipt.source_digest -cne $Digest -or $Receipt.image_id -cne $ImageId) {
        throw 'Graph source/image binding differs from the verified build.'
    }
}

function Invoke-GraphDocker {
    param([string]$Label, [string[]]$Arguments)
    $output = & (Get-Docker) @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Graph maintenance failed: $Label (exit $LASTEXITCODE). Raw Docker output withheld." }
    $output
}

function Test-GraphIdle {
    $path = Join-Path $State 'cad-graph-idle.json'
    if (-not (Test-Path -LiteralPath $path)) { throw 'Record authenticated native idle immediately before this stage.' }
    Assert-GraphIdleReceipt (Get-Content -Raw -LiteralPath $path | ConvertFrom-Json) `
        ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory * 1KB)
    $code = @'
import json,os,re,urllib.request
r=urllib.request.Request("http://127.0.0.1:8000/metrics",headers={"Authorization":"Bearer "+os.environ["VLLM_API_KEY"]})
with urllib.request.urlopen(r,timeout=8) as f: text=f.read().decode()
a=[float(m.group(1)) for line in text.splitlines() if (m:=re.fullmatch(r"vllm:num_requests_(?:running|waiting)(?:\{[^}]*\})?\s+([-+\deE.]+)",line))]
if len(a)!=2 or any(a): raise SystemExit("Provider not idle")
print(json.dumps({"running":a[0],"waiting":a[1]}))
'@
    $null = Invoke-GraphDocker 'provider idle' @('exec', 'local-ai-server-inference-1', 'python3', '-c', $code)
    $code = @'
import os
for n in os.listdir("/proc"):
 if not n.isdigit() or int(n)==os.getpid(): continue
 try: name=open("/proc/"+n+"/comm").read().strip()
 except (FileNotFoundError,PermissionError): continue
 if name not in ("tini","open-terminal"): raise SystemExit("Terminal command/browser active")
print("Terminal idle")
'@
    $null = Invoke-GraphDocker 'Terminal command/browser idle' @('exec', 'local-ai-server-open-terminal-1', 'python3', '-c', $code)
}

function Test-GraphImage {
    param([string]$Image)
    $code = @'
import hashlib,importlib.metadata,json,pathlib,platform,sys,tempfile
sys.path.insert(0,"/opt/cad-tools")
from connectivity_smoke import run_smoke
import networkx
with tempfile.TemporaryDirectory(dir="/tmp") as out: result=run_smoke(out)
packages={n:importlib.metadata.version(n) for n in ("networkx","trimesh","manifold3d","numpy","playwright")}
expected={"networkx":"3.6.1","trimesh":"5.2.5","manifold3d":"3.5.4","numpy":"2.5.5","playwright":"1.66.1"}
api=hashlib.sha256(pathlib.Path("/app/open_terminal/main.py").read_bytes()).hexdigest()
if packages!=expected or platform.python_version()!="3.12.16" or api!="b6b833722c6c3a6b67033ee57316342940cd71d07d4b6520877a32821c3dca66": raise SystemExit("Runtime package/interpreter/API drift")
print(json.dumps({"python":platform.python_version(),"executable":sys.executable,"packages":packages,"networkx_import":networkx.__file__,"terminal_main_sha256":api,"reload":result}))
'@
    $result = Invoke-GraphDocker 'isolated graph/reload verification' @(
        'run', '--rm', '--pull=never', '--network', 'none', '--cpus=1', '--memory=512m',
        '--memory-swap=512m', '--pids-limit=128', '--read-only', '--user=1000:1000',
        '--cap-drop=ALL', '--security-opt=no-new-privileges',
        '--tmpfs', '/tmp:rw,noexec,nosuid,size=64m,mode=1777', '--env', 'PYTHONDONTWRITEBYTECODE=1',
        '--entrypoint', '/usr/bin/timeout', $Image, '--kill-after=5s', '180s',
        '/opt/cad-venv/bin/python3', '-B', '-c', $code)
    $result | ConvertFrom-Json
}

function Invoke-GraphMaintenance {
    param([string]$GraphStage, [switch]$AllowRestart)
    if ($terminalConfig['TERMINAL_BUILD_TARGET'] -ne 'cad') { throw 'Graph upgrade requires the existing Cad runtime.' }
    if ($GraphStage -eq 'BuildGraph') {
        Test-GraphIdle
        $actual = Invoke-GraphDocker 'base image binding' @('inspect', '--format', '{{.Image}}', 'local-ai-server-open-terminal-1')
        if ($actual -cne $GraphBase) { throw 'Current Terminal differs from the approved immutable graph base.' }
        if ((Invoke-GraphDocker 'local base tag binding' @('image','inspect','--format','{{.Id}}',$GraphBaseTag)) -cne $GraphBase) {
            throw 'Cached base tag does not resolve to the approved immutable image; no pull is permitted.'
        }
        $wheel = Join-Path $Root 'cad-runtime\wheels\networkx-3.6.1-py3-none-any.whl'
        if ((Get-FileHash -Algorithm SHA256 -LiteralPath $wheel).Hash.ToLowerInvariant() -cne
            'd47fbf302e7d9cbbb9e2555a0d267983d2aa476bac30e90dfbe5669bd57f3762') {
            throw 'Approved graph wheel hash differs; no install performed.'
        }
        $digest = Get-GraphSourceDigest
        $null = Invoke-GraphDocker 'offline graph layer build' @(
            'build', '--pull=false', '--network=none', '--platform', $Platform,
            '--build-arg', "CAD_GRAPH_BASE=$GraphBaseTag", '-f', (Join-Path $Root 'cad-runtime\Dockerfile.graph'),
            '--tag', $GraphImage, (Join-Path $Root 'cad-runtime'))
        if ($digest -cne (Get-GraphSourceDigest)) { throw 'Graph source changed during build; do not apply.' }
        $id = Invoke-GraphDocker 'graph image identity' @('image', 'inspect', '--format', '{{.Id}}', $GraphImage)
        $result = Test-GraphImage $id
        @{ source_digest=$digest; image_id=$id; image=$GraphImage; base=$GraphBase;
           checked_at=[datetime]::UtcNow.ToString('o'); verification=$result } |
            ConvertTo-Json -Depth 12 | Set-Content -LiteralPath $GraphReceipt
        Write-Output 'Pinned graph-only layer built and independently reloaded; no service restarted.'
        return
    }
    $receipt = Get-Content -Raw -LiteralPath $GraphReceipt | ConvertFrom-Json
    Assert-GraphBinding $receipt (Get-GraphSourceDigest) `
        (Invoke-GraphDocker 'graph tag binding' @('image','inspect','--format','{{.Id}}',$GraphImage))
    if ($GraphStage -eq 'VerifyGraph') { Test-GraphImage $receipt.image_id; return }
    if (-not $AllowRestart) { throw 'StartGraph requires explicit Terminal interruption approval and -AllowRestart.' }
    Test-GraphIdle
    $liveImage = Invoke-GraphDocker 'live base binding' @('inspect','--format','{{.Image}}','local-ai-server-open-terminal-1')
    if ($liveImage -ceq $receipt.image_id) {
        Wait-Healthy 'open-terminal'
        Write-Output 'Verified graph image is already active; no service restarted.'
        return
    }
    if ($liveImage -cne $GraphBase) {
        throw 'Live Terminal base changed before activation.'
    }
    $before = Invoke-GraphDocker 'runtime mount/resource binding' @('inspect','--format',
        '{"mounts":{{json .Mounts}},"user":{{json .Config.User}},"cwd":{{json .Config.WorkingDir}},"cpus":{{json .HostConfig.NanoCpus}},"memory":{{json .HostConfig.Memory}},"pids":{{json .HostConfig.PidsLimit}},"cpuset":{{json .HostConfig.CpusetCpus}}}',
        'local-ai-server-open-terminal-1') | ConvertFrom-Json
    if ($before.user -ne 'user' -or $before.cwd -ne '/workspace/cad' -or
        $before.cpus -ne 4000000000 -or $before.memory -ne 2GB -or $before.pids -ne 512) {
        throw 'Terminal runtime/resource binding changed; no activation.'
    }
    $mounts = @{}
    foreach ($mount in $before.mounts) { $mounts[$mount.Destination] = $mount }
    if ($mounts.Count -ne 4 -or $mounts['/home/user'].Name -ne 'local-ai-server-terminal-admin-data' -or
        $mounts['/workspace/cad'].Name -ne 'local-ai-server-cad-workspace' -or
        $mounts['/workspace/solid-sidekick'].Source -ne $terminalConfig['TERMINAL_REPOSITORY_PATH'] -or
        $mounts['/opt/cad-tools/managed-chromium'].Source -ne (Join-Path $Root 'cad-runtime\managed-chromium.sh') -or
        $mounts['/opt/cad-tools/managed-chromium'].RW -ne $false) {
        throw 'Terminal canonical mount binding changed; no activation.'
    }
    $lines = @(Get-Content -LiteralPath $TerminalEnv)
    if (@($lines | Where-Object { $_ -match '^TERMINAL_IMAGE=' }).Count -ne 1) { throw 'Expected exactly one Terminal image selection.' }
    [IO.File]::WriteAllLines($TerminalEnv, ($lines -replace '^TERMINAL_IMAGE=.*$', "TERMINAL_IMAGE=$GraphImage"),
        [Text.UTF8Encoding]::new($false))
    Invoke-Compose @('up','-d','--no-deps','--no-build','--pull','never','open-terminal')
    Wait-Healthy 'open-terminal'
    $actual = Invoke-GraphDocker 'activated image identity' @('inspect','--format','{{.Image}}','local-ai-server-open-terminal-1')
    if ($actual -cne $receipt.image_id) { throw 'Actual Terminal does not match the verified graph image.' }
    $after = Invoke-GraphDocker 'activated mount/resource binding' @('inspect','--format',
        '{"mounts":{{json .Mounts}},"user":{{json .Config.User}},"cwd":{{json .Config.WorkingDir}},"cpus":{{json .HostConfig.NanoCpus}},"memory":{{json .HostConfig.Memory}},"pids":{{json .HostConfig.PidsLimit}},"cpuset":{{json .HostConfig.CpusetCpus}}}',
        'local-ai-server-open-terminal-1') | ConvertFrom-Json
    if (($before | ConvertTo-Json -Depth 8 -Compress) -cne ($after | ConvertTo-Json -Depth 8 -Compress)) {
        throw 'Terminal mount/resource binding differs after activation; stop integration for review.'
    }
    Write-Output 'Pinned graph runtime active; only Terminal restarted. Run actual deployed interpreter checks.'
}

"""Run inside the private CAD terminal; credentials never leave the container."""
import json
import importlib.metadata
import os
import platform
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

BASE = "http://127.0.0.1:8000"
KEY = os.environ["OPEN_TERMINAL_API_KEY"]
SCOPE = os.environ["CAD_RUNTIME_SCOPE"]


def request(path, body=None, method=None, authenticated=True):
    headers = {"Content-Type": "application/json"}
    if authenticated:
        headers["Authorization"] = "Bearer " + KEY
    req = urllib.request.Request(
        BASE + path,
        data=json.dumps(body).encode() if body is not None else None,
        headers=headers,
        method=method,
    )
    with urllib.request.urlopen(req, timeout=75) as response:
        return response.read()


def execute(command):
    result = json.loads(request("/execute?wait=60", {"command": command, "cwd": "/workspace/cad"}))
    deadline = time.monotonic() + 120
    while result["status"] == "running":
        if time.monotonic() > deadline:
            request("/execute/" + urllib.parse.quote(result["id"]), method="DELETE")
            raise TimeoutError("Synthetic terminal command exceeded its bounded wait")
        time.sleep(1)
        result = json.loads(request("/execute/" + urllib.parse.quote(result["id"]) + "/status"))
    assert result["exit_code"] == 0, result
    return "".join(item["data"] for item in result["output"])


def main():
    try:
        request("/execute", {"command": "printf UNEXPECTED"}, authenticated=False)
    except urllib.error.HTTPError as error:
        assert error.code == 401, error.code
    else:
        raise AssertionError("Unauthenticated terminal execution was accepted")
    assert "CAD_SHELL_READY" in execute("printf CAD_SHELL_READY")
    probe = "/workspace/cad/environment-smoke/api-roundtrip.txt"
    request("/files/write", {"path": probe, "content": "CAD_FILE_READY\n"})
    result = request("/files/read?" + urllib.parse.urlencode({"path": probe}))
    assert b"CAD_FILE_READY" in result
    root = Path("/workspace/cad/environment-smoke")
    if SCOPE == "cad":
        execute("python /opt/cad-tools/environment-smoke.py")
        evidence = json.loads((root / "receipt.json").read_text())
    elif SCOPE == "core":
        root.mkdir(parents=True, exist_ok=True)
        request("/files/write", {"path": str(root / "index.html"), "content":
            '<!doctype html><html lang="en"><meta charset="utf-8">'
            '<title>CAD environment smoke</title><h1>CAD environment smoke</h1>'
            '<p>Core shell/files/browser evidence only. CAD geometry dependencies are not installed.</p>'
            '<svg width="320" height="200" role="img" aria-label="Synthetic preview">'
            '<rect x="40" y="30" width="240" height="140" fill="#4aa3df" stroke="#173d5a"/></svg></html>'})
        installed = {d.metadata["Name"].lower(): d.version for d in importlib.metadata.distributions()}
        evidence = {
            "scope": "Core shell/files/browser only, not CAD geometry or agent qualification",
            "architecture": platform.machine(),
            "python": platform.python_version(),
            "packages": {name: installed.get(name) for name in
                ("manifold3d", "numpy", "trimesh", "playwright", "greenlet")},
            "cad_geometry_verified": False,
            "playwright_render_verified": False,
        }
    else:
        raise AssertionError(f"Unexpected runtime scope: {SCOPE}")
    html = request("/files/serve/workspace/cad/environment-smoke/index.html")
    assert b"CAD environment smoke" in html and b"<svg" in html
    (root / "webgl.html").write_text(
        '<!doctype html><title>CAD WebGL smoke</title><canvas width="4" height="4"></canvas>'
        '<p>CAD_WEBGL_PENDING</p><script>'
        'const g=document.querySelector("canvas").getContext("webgl");'
        'const status=document.querySelector("p");'
        'if(!g){status.textContent="CAD_WEBGL_UNAVAILABLE";}else{'
        'g.clearColor(.25,.5,.75,1);g.clear(g.COLOR_BUFFER_BIT);'
        'const pixels=new Uint8Array(4);'
        'g.readPixels(0,0,1,1,g.RGBA,g.UNSIGNED_BYTE,pixels);'
        'const valid=g.getError()===g.NO_ERROR&&Math.abs(pixels[0]-64)<=1'
        '&&Math.abs(pixels[1]-128)<=1&&Math.abs(pixels[2]-191)<=1&&pixels[3]===255;'
        'const extension=g.getExtension("WEBGL_debug_renderer_info");'
        'const renderer=extension?g.getParameter(extension.UNMASKED_RENDERER_WEBGL)'
        ':g.getParameter(g.RENDERER);'
        'status.textContent=(valid?"CAD_WEBGL_READY ":"CAD_WEBGL_PIXEL_FAILURE ")'
        '+JSON.stringify({pixels:Array.from(pixels),renderer});}</script>',
        encoding="utf-8",
    )

    # A temporary local-only review server lets the managed browser inspect HTTP,
    # without publishing a container port or persisting an extra server process.
    started = json.loads(request("/execute", {
        "command": "python -m http.server 8765 --bind 127.0.0.1 --directory /workspace/cad/environment-smoke",
        "cwd": "/workspace/cad",
        "background": True,
    }))
    browser_id = None
    try:
        deadline = time.monotonic() + 20
        while True:
            try:
                with urllib.request.urlopen("http://127.0.0.1:8765", timeout=2) as response:
                    assert b"CAD environment smoke" in response.read()
                break
            except urllib.error.URLError:
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.5)
        page = json.loads(request("/browser/manage", {
            "method": "create", "url": "http://127.0.0.1:8765",
        }))
        browser_id = page["session_id"]
        assert "CAD environment smoke" in json.dumps(page), page
        screenshot = request("/browser/manage", {"method": "screenshot", "session_id": browser_id})
        assert screenshot.startswith(b"\x89PNG\r\n\x1a\n")
        (root / "managed-browser.png").write_bytes(screenshot)
        if SCOPE == "core":
            (root / "preview.png").write_bytes(screenshot)
        webgl = json.loads(request("/browser/manage", {
            "method": "update", "session_id": browser_id,
            "actions": [{"action": "navigate", "url": "http://127.0.0.1:8765/webgl.html"}],
        }))
        assert "CAD_WEBGL_READY" in json.dumps(webgl), webgl
        assert "SwiftShader" in json.dumps(webgl), webgl
        webgl_screenshot = request("/browser/manage", {
            "method": "screenshot", "session_id": browser_id,
        })
        assert webgl_screenshot.startswith(b"\x89PNG\r\n\x1a\n")
        (root / "managed-webgl.png").write_bytes(webgl_screenshot)
    finally:
        if browser_id:
            request("/browser/manage", {"method": "delete", "session_id": browser_id})
        request("/execute/" + urllib.parse.quote(started["id"]), method="DELETE")
    preview = request("/files/serve/workspace/cad/environment-smoke/preview.png")
    assert preview.startswith(b"\x89PNG\r\n\x1a\n"), "Preview route did not return PNG"
    evidence.update({
        "browser_render": True,
        "chromium": execute("chromium --version").strip(),
        "cad_geometry_verified": SCOPE == "cad",
        "playwright_render_verified": SCOPE == "cad",
        "terminal_api_auth": "enforced",
        "terminal_shell": True,
        "terminal_file_roundtrip": True,
        "managed_browser_http_render": True,
        "managed_browser_webgl_pixels": True,
        "managed_browser_renderer": "ANGLE SwiftShader",
        "terminal_file_preview_route": True,
        "webui_authenticated_preview": False,
    })
    (root / "terminal-receipt.json").write_text(json.dumps(evidence, indent=2))
    print(json.dumps(evidence))


if __name__ == "__main__":
    main()

import hashlib
import importlib.metadata
import json
import math
import platform
from pathlib import Path

import manifold3d
import numpy as np
import trimesh
from playwright.sync_api import sync_playwright
from connectivity_smoke import run_smoke as connectivity_smoke


def main():
    output = Path("/workspace/cad/environment-smoke")
    output.mkdir(parents=True, exist_ok=True)
    solid = manifold3d.Manifold.cube((10, 20, 30), center=True)
    assert solid.status() == manifold3d.Error.NoError, solid.status()
    assert math.isclose(solid.volume(), 6000, abs_tol=1e-6), solid.volume()
    native_mesh = solid.to_mesh()
    mesh = trimesh.Trimesh(
        vertices=np.asarray(native_mesh.vert_properties)[:, :3],
        faces=np.asarray(native_mesh.tri_verts),
        process=False,
    )
    assert mesh.is_watertight and math.isclose(abs(mesh.volume), 6000, abs_tol=1e-6)
    mesh.export(output / "cube.stl")
    mesh.export(output / "cube.glb")
    roundtrip = trimesh.load_mesh(output / "cube.stl")
    assert roundtrip.is_watertight
    assert math.isclose(abs(roundtrip.volume), 6000, abs_tol=1e-6)
    glb_roundtrip = trimesh.load(output / "cube.glb", force="scene")
    assert len(glb_roundtrip.geometry) == 1
    glb_mesh = next(iter(glb_roundtrip.geometry.values()))
    assert glb_mesh.is_watertight
    assert math.isclose(abs(glb_mesh.volume), 6000, abs_tol=1e-6)
    connectivity = connectivity_smoke(output / "connectivity")

    vertices = np.asarray(mesh.vertices)
    projected = np.column_stack(
        (vertices[:, 0] - vertices[:, 1], (vertices[:, 0] + vertices[:, 1]) / 2 - vertices[:, 2])
    )
    polygons = []
    for face in np.asarray(mesh.faces):
        points = " ".join(f"{x:.3f},{y:.3f}" for x, y in projected[face])
        polygons.append(f'<polygon points="{points}" fill="#4aa3df" fill-opacity=".35" stroke="#173d5a"/>')
    (output / "index.html").write_text(
        '<!doctype html><html lang="en"><meta charset="utf-8">'
        '<title>CAD environment smoke</title>'
        '<style>body{font:18px system-ui;background:#f5f7fb;padding:2rem;color:#173d5a}'
        'svg{width:500px;max-width:100%;height:400px;background:white;border:1px solid #ccd}</style>'
        '<h1>CAD environment smoke</h1><p>10 x 20 x 30 mm synthetic cube; volume 6000 mm3.</p>'
        '<p>Environment evidence only, not agent qualification or fabrication approval.</p>'
        '<svg role="img" aria-label="Projected synthetic cube" viewBox="-40 -40 80 80">'
        + "".join(polygons)
        + '</svg><p><a href="cube.stl">STL</a> | <a href="cube.glb">GLB</a> | '
        '<a href="receipt.json">Evidence</a></p></html>',
        encoding="utf-8",
    )
    with sync_playwright() as p:
        browser = p.chromium.launch(
            executable_path="/usr/bin/chromium",
            headless=True,
            args=["--no-sandbox", "--disable-dev-shm-usage"],
        )
        page = browser.new_page(viewport={"width": 1000, "height": 800})
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.goto((output / "index.html").as_uri())
        assert page.title() == "CAD environment smoke"
        assert page.locator("svg polygon").count() == len(mesh.faces)
        page.screenshot(path=str(output / "preview.png"), full_page=True)
        assert not errors, errors
        chromium_version = browser.version
        browser.close()
    receipt = {
        "scope": "Synthetic execution-environment validation, not CAD-agent qualification",
        "architecture": platform.machine(),
        "python": platform.python_version(),
        "packages": {
            name: importlib.metadata.version(name)
            for name in ("manifold3d", "numpy", "trimesh", "networkx", "playwright", "greenlet")
        },
        "connectivity": connectivity,
        "chromium": chromium_version,
        "volume_mm3": solid.volume(),
        "watertight_stl_roundtrip": True,
        "watertight_glb_roundtrip": True,
        "browser_render": True,
        "files": {
            path.name: hashlib.sha256(path.read_bytes()).hexdigest()
            for path in output.iterdir()
            if path.name in ("cube.stl", "cube.glb", "index.html", "preview.png")
        },
    }
    (output / "receipt.json").write_text(json.dumps(receipt, indent=2), encoding="utf-8")
    print(json.dumps(receipt))


if __name__ == "__main__":
    main()

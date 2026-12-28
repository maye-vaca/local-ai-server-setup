"""Independent STL reload and connectivity checks; no generated model imports."""
import importlib.metadata
import json
from pathlib import Path
import subprocess
import sys


def require_graph_backend():
    try:
        import networkx
    except ImportError as error:
        raise RuntimeError("Connectivity baseline requires pinned networkx==3.6.1; no fallback or runtime install") from error
    actual = importlib.metadata.version("networkx")
    if actual != "3.6.1":
        raise RuntimeError(f"Connectivity baseline expected networkx==3.6.1, found {actual}")
    return networkx


def verify_export(path, expected_components):
    require_graph_backend()
    import numpy as np
    import trimesh

    mesh = trimesh.load_mesh(path)
    if not isinstance(mesh, trimesh.Trimesh):
        raise AssertionError("Expected one STL mesh, not a scene")
    components = mesh.split(only_watertight=False)
    assert np.isfinite(mesh.vertices).all()
    assert mesh.is_watertight and mesh.is_winding_consistent and mesh.volume > 0
    assert len(components) == expected_components, (len(components), expected_components)
    assert all(part.is_watertight and part.is_winding_consistent and part.volume > 0 for part in components)
    return {"path": str(Path(path).resolve()), "components": len(components),
            "single_solid": len(components) == 1, "normal_trimesh_reload": True,
            "graph_backend": "networkx", "graph_backend_version": importlib.metadata.version("networkx")}


def run_smoke(output):
    require_graph_backend()
    import manifold3d
    import numpy as np
    import trimesh

    output = Path(output)
    output.mkdir(parents=True, exist_ok=True)
    native = manifold3d.Manifold.cube((10, 10, 10), center=False).to_mesh()
    one = trimesh.Trimesh(vertices=np.asarray(native.vert_properties)[:, :3],
                          faces=np.asarray(native.tri_verts))
    other = one.copy()
    other.apply_translation([30, 0, 0])
    fixtures = [(one, output / "one-solid.stl", 1),
                (trimesh.util.concatenate([one, other]), output / "separated-solids.stl", 2)]
    results = []
    for mesh, path, count in fixtures:
        mesh.export(path)
        child = subprocess.run([sys.executable, "-B", str(Path(__file__).resolve()),
                                "--verify", str(path.resolve()), str(count)],
                               check=True, capture_output=True, text=True, timeout=30)
        results.append(json.loads(child.stdout))
    assert results[0]["single_solid"] is True and results[1]["single_solid"] is False
    return {"fresh_process_reload": True, "one_and_separated_solids_distinguished": True, "fixtures": results}


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--verify":
        print(json.dumps(verify_export(sys.argv[2], int(sys.argv[3]))))
    elif len(sys.argv) == 2:
        print(json.dumps(run_smoke(sys.argv[1])))
    else:
        raise SystemExit("Usage: connectivity_smoke.py OUTPUT_DIR | --verify STL EXPECTED_COMPONENTS")

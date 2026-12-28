"""Refuse to apply the local overlay to a different upstream source build."""

import hashlib
import json
from pathlib import Path


def verify(root, manifest):
    for entry in manifest:
        relative = Path(entry["path"])
        if relative.is_absolute() or ".." in relative.parts:
            raise ValueError(f"Invalid baseline path: {relative}")
        source = root / relative
        actual = hashlib.sha256(source.read_bytes()).hexdigest()
        if actual != entry["sha256"]:
            raise RuntimeError(f"WebUI baseline changed: {relative}; rebase the overlay.")


if __name__ == "__main__":
    verify(
        Path("/app/backend/open_webui"),
        json.loads(Path(__file__).with_name("baseline-hashes.json").read_text(encoding="utf-8-sig")),
    )
    print("Pinned WebUI baseline verified.")

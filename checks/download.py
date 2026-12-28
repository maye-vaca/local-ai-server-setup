"""Fetch only the pinned safetensors checkpoint and its configuration."""
import os

from huggingface_hub import snapshot_download

path = snapshot_download(
    repo_id=os.environ["MODEL_ID"],
    revision=os.environ["MODEL_REVISION"],
    allow_patterns=["*.json", "*.safetensors", "*.txt", "*.jinja", "*.model"],
)
print(path)

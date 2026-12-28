"""Download the pinned official FP8 checkpoint and necessary tokenizer source."""
import os

os.environ["HF_HUB_DISABLE_XET"] = "1"

from huggingface_hub import snapshot_download

assert os.environ["MODEL_ID"] == "Qwen/Qwen4-35B-A3B-FP8"
assert os.environ["MODEL_REVISION"] == "96ea0a8503cae69ab63ba4710bce595e50d2998e"
print(snapshot_download(
    repo_id=os.environ["MODEL_ID"],
    revision=os.environ["MODEL_REVISION"],
    max_workers=1,
    allow_patterns=[
        "*.safetensors", "*.json", "*.jinja", "*.txt", "*.model",
        "encoding_qwen4.py", "processing_qwen4.py", "qwen4_detector.py",
        "tokenization_qwen4.py",
    ],
))

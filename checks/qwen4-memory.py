"""Bounded allocation evidence; never allocate to the reported CUDA free limit."""
import gc
import json
from pathlib import Path

import torch
from vllm.model_executor.models.registry import ModelRegistry


def linux_memory():
    result = {}
    for line in Path("/proc/meminfo").read_text().splitlines():
        name, value = line.split(":", 1)
        if name in ("MemTotal", "MemAvailable"):
            result[name] = int(value.strip().split()[0]) * 1024
    return result


assert "Qwen4MoeForConditionalGeneration" in ModelRegistry.get_supported_archs()
assert torch.cuda.is_available()
free, total = torch.cuda.mem_get_info()
before = linux_memory()
assert before["MemAvailable"] > 8 * 1024**3, "Insufficient Linux headroom for bounded probe."
assert free > 8 * 1024**3, "Insufficient CUDA headroom for bounded probe."
buffer = torch.empty(2 * 1024**3, dtype=torch.uint8, device="cuda")
buffer.fill_(37)
torch.cuda.synchronize()
assert buffer[0].item() == 37 and buffer[-1].item() == 37
allocated = linux_memory()
del buffer
gc.collect()
torch.cuda.empty_cache()
print(json.dumps({
    "passed": True,
    "allocation_bytes": 2 * 1024**3,
    "linux_before": before,
    "linux_allocated": allocated,
    "cuda_reported_total": total,
    "cuda_free": free,
    "qwen4_registered": True,
}))

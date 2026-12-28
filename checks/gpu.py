"""Exercise CUDA and a vLLM custom kernel without downloading model weights."""
import json
import os
import platform

import torch
import torch.nn.functional as functional
import vllm
from vllm import _custom_ops

assert torch.cuda.is_available(), "CUDA is unavailable in the actual inference image."
device = torch.cuda.current_device()
properties = torch.cuda.get_device_properties(device)
assert properties.total_memory >= 16 * 1024**3, "At least 16 GiB GPU-visible memory is required."
torch.manual_seed(7)
x = torch.randn(128, 128, device="cuda", dtype=torch.bfloat16)
product = x @ x.T
assert torch.isfinite(product).all().item(), "CUDA BF16 matmul produced non-finite values."
q = torch.randn(1, 2, 64, 64, device="cuda", dtype=torch.bfloat16)
attention = functional.scaled_dot_product_attention(q, q, q)
assert torch.isfinite(attention).all().item(), "CUDA attention failed."
output = torch.empty_like(x)
weight = torch.ones(128, device="cuda", dtype=torch.bfloat16)
_custom_ops.rms_norm(output, x, weight, 1e-6)
expected = (x.float() * torch.rsqrt(x.float().square().mean(-1, keepdim=True) + 1e-6)).to(x.dtype)
torch.testing.assert_close(output, expected, atol=0.03, rtol=0.03)
torch.cuda.synchronize()
print(json.dumps({
    "passed": True,
    "architecture": platform.machine(),
    "gpu": properties.name,
    "compute_capability": list(torch.cuda.get_device_capability(device)),
    "gpu_memory_bytes": properties.total_memory,
    "linux_memory_bytes": os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES"),
    "torch": torch.__version__,
    "cuda": torch.version.cuda,
    "vllm": vllm.__version__,
    "checks": ["bf16_matmul", "scaled_dot_product_attention", "vllm_rms_norm"],
}))

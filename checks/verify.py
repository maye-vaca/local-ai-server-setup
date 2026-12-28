"""Verify API authentication, text, vision, and the WebUI provider route."""
import base64
import io
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone

from PIL import Image


def request(url, payload=None, token=None):
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    data = None if payload is None else json.dumps(payload).encode()
    with urllib.request.urlopen(
        urllib.request.Request(url, data=data, headers=headers), timeout=300
    ) as response:
        return json.load(response)


base = "http://127.0.0.1:8000/v1"
key = os.environ["VERIFY_API_KEY"]
for token in (None, "deliberately-invalid"):
    try:
        request(f"{base}/models", token=token)
    except urllib.error.HTTPError as error:
        assert error.code in (401, 403), f"Unexpected unauthenticated status: {error.code}"
    else:
        raise AssertionError("Inference accepts an unauthenticated/invalid-key request.")
models = request(f"{base}/models", token=key)
model_ids = [model["id"] for model in models["data"]]
assert len(model_ids) == 1 and model_ids[0] in ("qwen4-35b-a3b", "qwen2.5-vl-3b"), (
    f"Expected one canonical model name, got {model_ids}"
)
model_id = model_ids[0]
try:
    request(f"{base}/chat/completions", {
        "model": "local-vision",
        "messages": [{"role": "user", "content": "Reply READY."}],
        "max_tokens": 1,
    }, key)
except urllib.error.HTTPError as error:
    assert error.code == 404, f"Unexpected retired-alias status: {error.code}"
else:
    raise AssertionError("The retired duplicate model alias still accepts requests.")


def chat(content, token=key, url=f"{base}/chat/completions"):
    result = request(url, {
        "model": model_id,
        "messages": [{"role": "user", "content": content}],
        "max_tokens": 80,
        "temperature": 0,
        "stream": False,
    }, token)
    text = result["choices"][0]["message"]["content"]
    assert isinstance(text, str) and text.strip(), "Empty inference response."
    return text


text = chat("Reply with the word READY.")
assert "READY" in text.upper(), f"Text smoke answer did not follow the prompt: {text!r}"
buffer = io.BytesIO()
Image.new("RGB", (224, 224), "red").save(buffer, format="PNG")
image = base64.b64encode(buffer.getvalue()).decode()
vision = chat([
    {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{image}"}},
    {"type": "text", "text": "What is the dominant color? Answer with one color word."},
])
assert "red" in vision.lower(), f"Vision smoke answer was not red: {vision!r}"
request("http://webui:8080/health")
try:
    request("http://webui:8080/api/models")
except urllib.error.HTTPError as error:
    assert error.code in (401, 403), "WebUI does not enforce authentication."
else:
    raise AssertionError("WebUI model listing is accessible without login.")
webui_token = os.environ.get("VERIFY_WEBUI_TOKEN")
if os.environ.get("VERIFY_DIRECT_ONLY") == "1":
    print(json.dumps({"direct_passed": True, "webui_authenticated_route_verified": False,
                      "model": model_id,
                      "text": text, "vision": vision, "api_auth": "enforced",
                      "webui_auth": "enforced",
                      "checked_at": datetime.now(timezone.utc).isoformat()}))
    sys.exit(0)
if not webui_token:
    raise RuntimeError(
        "Direct text+vision passed; full verification needs an existing WebUI user's "
        "session. Use Verify -DirectOnly plus checks/verify-webui.js in the signed-in "
        "browser, or supply a token locally with -WebUIToken. Do not paste it into chat."
    )
provider_models = request("http://webui:8080/api/models", token=webui_token)
assert any(model["id"] == model_id for model in provider_models["data"]), (
    "WebUI does not list the configured inference model."
)
webui_text = chat("Reply with the word READY.", webui_token,
                  "http://webui:8080/api/chat/completions")
assert "READY" in webui_text.upper(), "WebUI text inference failed."
webui_vision = chat([
    {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{image}"}},
    {"type": "text", "text": "What is the dominant color? Answer with one color word."},
], webui_token, "http://webui:8080/api/chat/completions")
assert "red" in webui_vision.lower(), "WebUI vision inference failed."
print(json.dumps({"passed": True, "model": model_id, "text": text, "vision": vision,
                  "webui_text": webui_text, "webui_vision": webui_vision,
                  "checked_at": datetime.now(timezone.utc).isoformat()}))

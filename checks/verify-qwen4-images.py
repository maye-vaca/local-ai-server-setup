"""Bounded image-count regression; does not execute tools or modify saved chats."""
import base64
import hashlib
import io
import json
import os
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

from PIL import Image


def png(color, size):
    buffer = io.BytesIO()
    Image.new("RGB", size, color).save(buffer, format="PNG")
    return "data:image/png;base64," + base64.b64encode(buffer.getvalue()).decode()


def completion(images, instruction):
    payload = {
        "model": "qwen4-35b-a3b",
        "messages": [{"role": "user", "content": [
            {"type": "text", "text": instruction},
            *[{"type": "image_url", "image_url": {"url": image}} for image in images],
        ]}],
        "max_tokens": 48,
        "temperature": 0,
        "reasoning_effort": "none",
        "stream": False,
    }
    request = urllib.request.Request(
        "http://127.0.0.1:8000/v1/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json",
                 "Authorization": "Bearer " + os.environ["VERIFY_API_KEY"]},
    )
    with urllib.request.urlopen(request, timeout=300) as response:
        return json.load(response)


def rejects(images, limit):
    try:
        completion(images, "Reply briefly.")
    except urllib.error.HTTPError as error:
        body = error.read().decode()
        assert error.code == 400 and f"At most {limit} image(s)" in body, (
            error.code, body
        )
    else:
        raise AssertionError(f"Request exceeding the {limit}-image limit was accepted")


def main():
    red = png("red", (1920, 1080))
    blue = png("blue", (320, 320))
    if os.environ.get("VERIFY_IMAGE_BASELINE") == "1":
        rejects([red, blue], 1)
        print(json.dumps({"baseline_two_images_rejected": True}))
        return

    response = completion([red, blue, red, blue],
                          "What solid colors are in these four images? Reply briefly.")
    text = response["choices"][0]["message"]["content"]
    assert "red" in text.lower() and "blue" in text.lower(), text
    prompt_tokens = response["usage"]["prompt_tokens"]
    assert 2000 < prompt_tokens < 3000, (
        f"Expected four complete images with bounded resizing, got {prompt_tokens} prompt tokens"
    )
    rejects([red] * 5, 4)
    evidence = {
        "four_images_accepted": True,
        "five_images_rejected": True,
        "oversized_source_pixels": 1920 * 1080,
        "max_processed_pixels_per_image": 1048576,
        "four_image_prompt_tokens": prompt_tokens,
        "response": text,
        "saved_chat_modified": False,
        "signed_in_webui_verified": False,
        "checked_at": datetime.now(timezone.utc).isoformat(),
    }
    fixture = os.environ.get("VERIFY_IMAGE_FIXTURE")
    if fixture:
        images = json.loads(Path(fixture).read_text())
        assert len(images) == 2, "Expected the two actual saved browser screenshots"
        actual = completion(images, "Describe these two screenshot pages briefly. Do not execute tools.")
        evidence.update({
            "actual_history_screenshots_accepted": 2,
            "actual_screenshot_response": actual["choices"][0]["message"]["content"],
            "actual_fixture_sha256": hashlib.sha256(Path(fixture).read_bytes()).hexdigest(),
        })
    print(json.dumps(evidence))


if __name__ == "__main__":
    main()

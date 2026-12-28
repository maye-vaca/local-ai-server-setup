"""Test Qwen4's automatic tool parser without executing any host-side CAD tools."""
import json
import os
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from time import perf_counter


def chat_response(messages, tools=None):
    payload = {
        "model": "qwen4-35b-a3b",
        "messages": messages,
        "max_tokens": 160,
        "temperature": 0,
        "reasoning_effort": "none",
        "stream": False,
    }
    if tools:
        payload.update(tools=tools, tool_choice="auto")
    request = urllib.request.Request(
        "http://127.0.0.1:8000/v1/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Content-Type": "application/json",
                 "Authorization": "Bearer " + os.environ["VERIFY_API_KEY"]},
    )
    with urllib.request.urlopen(request, timeout=300) as response:
        return json.load(response)


def chat(messages, tools=None):
    return chat_response(messages, tools)["choices"][0]["message"]


tools = [{
    "type": "function",
    "function": {
        "name": "get_cube_volume",
        "description": "Return a cube's volume in cubic millimeters from its edge length.",
        "parameters": {
            "type": "object",
            "properties": {"edge_mm": {"type": "number"}},
            "required": ["edge_mm"],
            "additionalProperties": False,
        },
    },
}]
messages = [{"role": "user", "content":
             "Call get_cube_volume with edge_mm=10. Use the tool instead of calculating yourself."}]
message = chat(messages, tools)
calls = message.get("tool_calls") or []
assert len(calls) == 1, f"Expected one automatic tool call, got {message!r}"
call = calls[0]
assert call["function"]["name"] == "get_cube_volume", "Wrong parsed tool name."
arguments = json.loads(call["function"]["arguments"])
assert arguments == {"edge_mm": 10}, f"Wrong parsed tool arguments: {arguments!r}"
messages.extend([
    message,
    {"role": "tool", "tool_call_id": call["id"],
     "content": json.dumps({"volume_mm3": 1000})},
    {"role": "user", "content": "State the tool's volume in cubic millimeters, briefly."},
])
result = chat(messages, tools)["content"]
assert isinstance(result, str) and "1000" in result.replace(",", ""), (
    f"Tool result was not incorporated: {result!r}"
)


def queued_request(index):
    start = perf_counter()
    response = chat([{"role": "user", "content": "Reply with the word READY."}])["content"]
    assert isinstance(response, str) and "READY" in response.upper(), (
        f"Queued request {index} failed: {response!r}"
    )
    return {"request": index, "seconds": round(perf_counter() - start, 3)}


with ThreadPoolExecutor(max_workers=3) as executor:
    queued = list(executor.map(queued_request, range(1, 4)))

long_response = chat_response([{"role": "user", "content":
    "Ignore the following filler:" + " padding" * 36000 +
    "\nReply only with the word READY."}])
prompt_tokens = long_response["usage"]["prompt_tokens"]
assert 34979 < prompt_tokens < 65536, (
    f"Context regression check did not exceed the observed 34979-token tool exchange: {prompt_tokens}"
)
long_text = long_response["choices"][0]["message"]["content"]
assert isinstance(long_text, str) and "READY" in long_text.upper(), (
    f"Long-context response failed: {long_text!r}"
)
print(json.dumps({"tools_passed": True, "model": "qwen4-35b-a3b",
                  "parsed_tool": call["function"]["name"], "parsed_arguments": arguments,
                  "tool_result_response": result,
                  "three_concurrent_submissions_passed": True, "queued_requests": queued,
                  "long_context_passed": True, "long_context_prompt_tokens": prompt_tokens,
                  "long_context_response": long_text,
                  "checked_at": datetime.now(timezone.utc).isoformat()}))

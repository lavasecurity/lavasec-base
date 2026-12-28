"""Offline checks for the LiteLLM session hook."""
import asyncio
import runpy
import sys
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

with patch.dict(sys.modules, {"litellm.integrations.custom_logger": SimpleNamespace(CustomLogger=object)}):
    hook = runpy.run_path(str(Path(__file__).resolve().parents[1] / "config/lava_session.py"))["handler"]


def request(model="opencode-go/demo", **kwargs):
    data = {"model": model, "proxy_server_request": {"headers": kwargs.pop("incoming", {})}, **kwargs}
    asyncio.run(hook.async_pre_call_hook(None, None, data, "acompletion"))
    return data


for key in ("x-opencode-session", "x-litellm-session-id", "x-session-id"):
    for route in ("opencode-go/demo", "opencode-zen/demo"):
        result = request(route, incoming={key: "ses_123", "x-other": "private"})
        assert result["headers"] == {"x-opencode-session": "ses_123", "User-Agent": "lavasec-base/1.0"}
dsh = request(prompt_cache_key="session-123")
assert dsh["headers"]["x-opencode-session"] == "session-123" and "prompt_cache_key" not in dsh
assert "headers" not in request("deepseek/demo", incoming={"x-session-id": "ses_123"})
assert "headers" not in request(incoming={"x-session-id": "unsafe\nvalue"})
assert "headers" not in request(litellm_session_id="per-request-trace")
print("Managed session checks passed")

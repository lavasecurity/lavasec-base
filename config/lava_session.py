"""Forward a conversation ID only for managed OpenCode Console requests."""
import re

from litellm.integrations.custom_logger import CustomLogger


class OpenCodeSession(CustomLogger):
    async def async_pre_call_hook(self, user_api_key_dict, cache, data, call_type):
        if call_type not in ("completion", "acompletion") or not str(data.get("model")).startswith(
            ("opencode-go/", "opencode-zen/")
        ):
            return
        # Avoid global forwarding of arbitrary client headers. Never substitute
        # LiteLLM's trace/call ID for the client's conversation ID.
        incoming = (data.get("proxy_server_request") or {}).get("headers") or {}
        session = (incoming.get("x-opencode-session")
                   or incoming.get("x-litellm-session-id")
                   or incoming.get("x-session-id"))  # OpenCode's OpenAI-compatible client
        if not session and data["model"].startswith("opencode-go/"):
            # DSH's OpenAI-compatible adapter can pass its real session this way.
            session = data.pop("prompt_cache_key", None)
        if isinstance(session, str) and re.fullmatch(r"[A-Za-z0-9._:/-]{1,256}", session):
            data["headers"] = {"x-opencode-session": session, "User-Agent": "lavasec-base/1.0"}
            return data


handler = OpenCodeSession()

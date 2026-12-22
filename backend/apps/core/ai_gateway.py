from __future__ import annotations

import json
import logging
import os
import re
import threading
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from typing import Any

import httpx
from django.conf import settings

logger = logging.getLogger(__name__)

DEFAULT_AI_GATEWAY_MODEL = "google-ai-studio/gemini-2.5-flash"
DEFAULT_VERTEX_PROJECT_ID = "crucial-robot-487704-q4"
DEFAULT_VERTEX_LOCATION = "global"
DEFAULT_VERTEX_GEMINI_MODEL = "gemini-3.8-flash"
_ORIGINAL_URLOPEN = urllib.request.urlopen
_JSON_FENCE_RE = re.compile(r"^```(?:json)?\s*|\s*```$", re.IGNORECASE)
_HTTP_CLIENT_LOCK = threading.Lock()
_SHARED_HTTP_CLIENT: httpx.Client | None = None
_SHARED_HTTP_CLIENT_PID: int | None = None


def _get_shared_http_client() -> httpx.Client:
    """Return a fork-safe pooled httpx.Client for Cloudflare AI Gateway keep-alive reuse."""
    global _SHARED_HTTP_CLIENT, _SHARED_HTTP_CLIENT_PID
    pid = os.getpid()
    if (
        _SHARED_HTTP_CLIENT is not None
        and not _SHARED_HTTP_CLIENT.is_closed
        and _SHARED_HTTP_CLIENT_PID == pid
    ):
        return _SHARED_HTTP_CLIENT
    with _HTTP_CLIENT_LOCK:
        if (
            _SHARED_HTTP_CLIENT is not None
            and not _SHARED_HTTP_CLIENT.is_closed
            and _SHARED_HTTP_CLIENT_PID == pid
        ):
            return _SHARED_HTTP_CLIENT
        _SHARED_HTTP_CLIENT = httpx.Client(
            timeout=30.0,
            follow_redirects=False,
            limits=httpx.Limits(
                max_connections=32,
                max_keepalive_connections=16,
                keepalive_expiry=30.0,
            ),
        )
        _SHARED_HTTP_CLIENT_PID = pid
        return _SHARED_HTTP_CLIENT


def _read_config(env_key: str, setting_key: str | None = None, default: str = "") -> str:
    """Read config from os.environ first (supports monkeypatch.setenv), then Django settings."""
    env_val = os.environ.get(env_key)
    if env_val is not None:
        return env_val.strip()
    attr_name = setting_key or env_key
    setting_val = getattr(settings, attr_name, "")
    if isinstance(setting_val, str) and setting_val.strip():
        return setting_val.strip()
    return default


def _is_urlopen_mocked() -> bool:
    return urllib.request.urlopen is not _ORIGINAL_URLOPEN


def _strip_json_fences(text: str) -> str:
    cleaned = text.strip()
    if cleaned.startswith("```"):
        cleaned = _JSON_FENCE_RE.sub("", cleaned).strip()
    return cleaned


@dataclass(frozen=True)
class ChatCompletionResult:
    content: str
    model: str
    prompt_tokens: int = 0
    completion_tokens: int = 0
    raw_response: dict[str, Any] = field(default_factory=dict)


def cloudflare_ai_gateway_metadata(
    *, action: str, trigger: str, extra: dict[str, str] | None = None
) -> str:
    """Build Cloudflare AI Gateway attribution metadata without exposing user-private content."""
    payload = {"action": action, "trigger": trigger, "surface": "django_backend"}
    if extra:
        payload.update(extra)
    return json.dumps(payload, separators=(",", ":"))


class CloudflareAIGatewayClient:
    """Unified OpenAI-compatible client routing through Cloudflare AI Gateway /compat.

    Supports all 3 official Cloudflare AI Gateway credential modes:
    1. BYOK Stored Keys: `cf-aig-authorization: Bearer <CF_AIG_TOKEN>` + optional
       `cf-aig-byok-alias: <CF_AIG_BYOK_ALIAS>` (no vendor key needed in app code).
    2. Cloudflare Unified Billing (CF Credits): `cf-aig-authorization: Bearer <CF_AIG_TOKEN>`
       with provider/model slug (e.g. `google-ai-studio/gemini-2.5-flash`, `openai/gpt-4o-mini`).
    3. Direct request-level vendor key: optional `AI_PROVIDER_API_KEY` sent as
       `Authorization: Bearer <AI_PROVIDER_API_KEY>`.
    """

    def __init__(
        self,
        *,
        account_id: str | None = None,
        gateway_id: str | None = None,
        cf_aig_token: str | None = None,
        byok_alias: str | None = None,
        model: str | None = None,
        provider_api_key: str | None = None,
        compat_url: str | None = None,
        vertex_project_id: str | None = None,
        vertex_location: str | None = None,
        vertex_model: str | None = None,
        timeout_seconds: float = 30.0,
        allow_in_tests: bool = False,
        http_client: httpx.Client | None = None,
    ) -> None:
        self.account_id = (
            account_id.strip()
            if account_id is not None
            else (
                _read_config("CF_AI_GATEWAY_ACCOUNT_ID")
                or _read_config("CF_ACCOUNT_ID")
            )
        )
        self.gateway_id = (
            gateway_id.strip()
            if gateway_id is not None
            else (
                _read_config("CF_AI_GATEWAY_ID")
                or _read_config("CF_AIG_GATEWAY_ID")
            )
        )
        self.cf_aig_token = (
            cf_aig_token.strip()
            if cf_aig_token is not None
            else (
                _read_config("CF_AIG_TOKEN")
                or _read_config("CLOUDFLARE_AI_GATEWAY_TOKEN")
            )
        )
        self.byok_alias = (
            byok_alias.strip()
            if byok_alias is not None
            else _read_config("CF_AIG_BYOK_ALIAS")
        )
        self.model = (
            model.strip()
            if model is not None
            else (
                _read_config("AI_GATEWAY_MODEL")
                or _read_config("CLOUDFLARE_AI_GATEWAY_MODEL")
                or DEFAULT_AI_GATEWAY_MODEL
            )
        )
        self.provider_api_key = (
            provider_api_key.strip()
            if provider_api_key is not None
            else _read_config("AI_PROVIDER_API_KEY")
        )
        self.compat_url = (
            compat_url.strip()
            if compat_url is not None
            else (
                _read_config("AI_GATEWAY_COMPAT_URL")
                or _read_config("CLOUDFLARE_AI_GATEWAY_COMPAT_URL")
            )
        )
        self.vertex_project_id = (
            vertex_project_id.strip()
            if vertex_project_id is not None
            else (
                _read_config("VERTEX_PROJECT_ID", default=DEFAULT_VERTEX_PROJECT_ID)
                or DEFAULT_VERTEX_PROJECT_ID
            )
        )
        self.vertex_location = (
            vertex_location.strip()
            if vertex_location is not None
            else (
                _read_config("VERTEX_LOCATION", default=DEFAULT_VERTEX_LOCATION)
                or DEFAULT_VERTEX_LOCATION
            )
        )
        self.vertex_model = (
            vertex_model.strip()
            if vertex_model is not None
            else (
                _read_config("VERTEX_GEMINI_MODEL", default=DEFAULT_VERTEX_GEMINI_MODEL)
                or DEFAULT_VERTEX_GEMINI_MODEL
            )
        )
        self.timeout_seconds = timeout_seconds
        self.allow_in_tests = allow_in_tests
        self._http_client = http_client

    def _is_transport_mocked(self) -> bool:
        return self._http_client is not None or _is_urlopen_mocked()

    def _post_json_bytes(
        self,
        *,
        url: str,
        body: bytes,
        headers: dict[str, str],
        timeout: float,
    ) -> bytes:
        """POST JSON payload via pooled httpx.Client (preserving urllib mock compat in tests)."""
        if _is_urlopen_mocked() and self._http_client is None:
            req = urllib.request.Request(
                url,
                data=body,
                headers=headers,
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.read()
        client = self._http_client or _get_shared_http_client()
        resp = client.post(
            url,
            content=body,
            headers=headers,
            timeout=timeout,
        )
        resp.raise_for_status()
        return resp.content

    @property
    def endpoint_url(self) -> str:
        if self.account_id and self.gateway_id:
            return (
                f"https://gateway.ai.cloudflare.com/v1/"
                f"{self.account_id}/{self.gateway_id}/compat/chat/completions"
            )
        if self.compat_url:
            base = self.compat_url.rstrip("/")
            if base.endswith("/chat/completions"):
                return base
            return f"{base}/chat/completions"
        return ""

    def has_credentials(self) -> bool:
        return bool(self.cf_aig_token or self.provider_api_key)

    def is_configured(self) -> bool:
        """Return True only when endpoint & credentials exist and not blocked by unmocked pytest."""
        if not self.endpoint_url or not self.has_credentials():
            return False
        return not (
            os.environ.get("PYTEST_CURRENT_TEST")
            and not self.allow_in_tests
            and not self._is_transport_mocked()
        )

    def build_headers(self, *, extra_headers: dict[str, str] | None = None) -> dict[str, str]:
        headers: dict[str, str] = {"Content-Type": "application/json"}
        if self.cf_aig_token:
            headers["cf-aig-authorization"] = f"Bearer {self.cf_aig_token}"
        if self.byok_alias:
            headers["cf-aig-byok-alias"] = self.byok_alias
        if self.provider_api_key:
            headers["Authorization"] = f"Bearer {self.provider_api_key}"
        if extra_headers:
            headers.update(extra_headers)
        return headers

    def chat_completions(
        self,
        *,
        messages: list[dict[str, str]],
        model: str | None = None,
        response_format: dict[str, Any] | None = None,
        temperature: float | None = None,
        max_tokens: int | None = None,
        extra_headers: dict[str, str] | None = None,
        timeout: float | None = None,
    ) -> ChatCompletionResult | None:
        """Execute an OpenAI-compatible chat completions call via Cloudflare AI Gateway.

        Returns None gracefully when unconfigured, blocked in unmocked tests, or on network/HTTP error.
        """
        if not self.is_configured():
            return None

        target_model = (model or self.model).strip() or DEFAULT_AI_GATEWAY_MODEL
        payload: dict[str, Any] = {
            "model": target_model,
            "messages": messages,
        }
        if response_format is not None:
            payload["response_format"] = response_format
        if temperature is not None:
            payload["temperature"] = temperature
        if max_tokens is not None:
            payload["max_tokens"] = max_tokens

        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers = self.build_headers(extra_headers=extra_headers)
        effective_timeout = timeout if timeout is not None else self.timeout_seconds

        try:
            raw_bytes = self._post_json_bytes(
                url=self.endpoint_url,
                body=body,
                headers=headers,
                timeout=effective_timeout,
            )
        except (
            httpx.HTTPError,
            urllib.error.HTTPError,
            urllib.error.URLError,
            TimeoutError,
            OSError,
        ) as exc:
            logger.warning("Cloudflare AI Gateway request failed: %s", exc)
            return None

        try:
            data = json.loads(raw_bytes.decode("utf-8"))
            choices = data.get("choices") or []
            if not choices:
                return None
            message = choices[0].get("message") or {}
            content = message.get("content")
            if not isinstance(content, str):
                return None
            usage = data.get("usage") or {}
            return ChatCompletionResult(
                content=content,
                model=str(data.get("model") or target_model),
                prompt_tokens=int(usage.get("prompt_tokens") or 0),
                completion_tokens=int(usage.get("completion_tokens") or 0),
                raw_response=data,
            )
        except (UnicodeDecodeError, json.JSONDecodeError, KeyError, IndexError, TypeError, ValueError) as exc:
            logger.warning("Cloudflare AI Gateway response parse failed: %s", exc)
            return None

    def chat_json(
        self,
        *,
        messages: list[dict[str, str]],
        model: str | None = None,
        temperature: float | None = None,
        max_tokens: int | None = None,
        extra_headers: dict[str, str] | None = None,
        timeout: float | None = None,
    ) -> tuple[dict[str, Any], ChatCompletionResult] | None:
        """Request JSON-mode chat completion and return (parsed_json_dict, result) or None."""
        result = self.chat_completions(
            messages=messages,
            model=model,
            response_format={"type": "json_object"},
            temperature=temperature,
            max_tokens=max_tokens,
            extra_headers=extra_headers,
            timeout=timeout,
        )
        if result is None:
            return None
        try:
            parsed = json.loads(_strip_json_fences(result.content))
            if not isinstance(parsed, dict):
                return None
            return parsed, result
        except (json.JSONDecodeError, ValueError) as exc:
            logger.warning("Cloudflare AI Gateway JSON decode failed: %s", exc)
            return None

    def vertex_endpoint_url(self, *, model: str | None = None) -> str:
        """Build Cloudflare AI Gateway native Google Vertex AI generateContent URL."""
        if not self.account_id or not self.gateway_id:
            return ""
        target_model = (model or self.vertex_model).strip() or DEFAULT_VERTEX_GEMINI_MODEL
        return (
            f"https://gateway.ai.cloudflare.com/v1/"
            f"{self.account_id}/{self.gateway_id}/google-vertex-ai/v1/"
            f"projects/{self.vertex_project_id}/locations/{self.vertex_location}/"
            f"publishers/google/models/{target_model}:generateContent"
        )

    def is_vertex_configured(self) -> bool:
        """Return True when native Vertex AI via Cloudflare AI Gateway BYOK is configured."""
        if not self.vertex_endpoint_url() or not self.cf_aig_token:
            return False
        return not (
            os.environ.get("PYTEST_CURRENT_TEST")
            and not self.allow_in_tests
            and not self._is_transport_mocked()
        )

    def build_vertex_headers(
        self, *, extra_headers: dict[str, str] | None = None
    ) -> dict[str, str]:
        headers: dict[str, str] = {
            "Content-Type": "application/json",
            "cf-aig-byok-alias": self.byok_alias or "default",
        }
        if self.cf_aig_token:
            headers["cf-aig-authorization"] = f"Bearer {self.cf_aig_token}"
        if extra_headers:
            headers.update(extra_headers)
        return headers

    def vertex_generate_json(
        self,
        *,
        prompt: str,
        system_instruction: str | None = None,
        model: str | None = None,
        temperature: float | None = None,
        max_tokens: int | None = None,
        extra_headers: dict[str, str] | None = None,
        timeout: float | None = None,
    ) -> tuple[dict[str, Any], ChatCompletionResult] | None:
        """Call Vertex AI native generateContent via Cloudflare AI Gateway BYOK and parse JSON."""
        if not self.is_vertex_configured():
            return None

        target_model = (model or self.vertex_model).strip() or DEFAULT_VERTEX_GEMINI_MODEL
        url = self.vertex_endpoint_url(model=target_model)
        generation_config: dict[str, Any] = {
            "responseMimeType": "application/json",
        }
        if temperature is not None:
            generation_config["temperature"] = temperature
        if max_tokens is not None:
            generation_config["maxOutputTokens"] = max_tokens

        payload: dict[str, Any] = {
            "contents": [
                {
                    "role": "user",
                    "parts": [{"text": prompt}],
                }
            ],
            "generationConfig": generation_config,
        }
        if system_instruction:
            payload["systemInstruction"] = {
                "parts": [{"text": system_instruction}],
            }

        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        headers = self.build_vertex_headers(extra_headers=extra_headers)
        effective_timeout = timeout if timeout is not None else self.timeout_seconds

        try:
            raw_bytes = self._post_json_bytes(
                url=url,
                body=body,
                headers=headers,
                timeout=effective_timeout,
            )
        except (
            httpx.HTTPError,
            urllib.error.HTTPError,
            urllib.error.URLError,
            TimeoutError,
            OSError,
        ) as exc:
            logger.warning("Cloudflare AI Gateway Vertex AI request failed: %s", exc)
            return None

        try:
            data = json.loads(raw_bytes.decode("utf-8"))
            candidates = data.get("candidates") or []
            if not candidates:
                return None
            content_obj = candidates[0].get("content") or {}
            parts = content_obj.get("parts") or []
            text_chunks = [
                part["text"]
                for part in parts
                if isinstance(part, dict)
                and not part.get("thought")
                and isinstance(part.get("text"), str)
            ]
            content = "".join(text_chunks).strip()
            if not content:
                return None

            parsed = json.loads(_strip_json_fences(content))
            if not isinstance(parsed, dict):
                return None

            usage = data.get("usageMetadata") or {}
            result = ChatCompletionResult(
                content=content,
                model=str(data.get("modelVersion") or target_model),
                prompt_tokens=int(usage.get("promptTokenCount") or 0),
                completion_tokens=int(usage.get("candidatesTokenCount") or 0),
                raw_response=data,
            )
            return parsed, result
        except (
            UnicodeDecodeError,
            json.JSONDecodeError,
            KeyError,
            IndexError,
            TypeError,
            ValueError,
        ) as exc:
            logger.warning("Cloudflare AI Gateway Vertex AI response parse failed: %s", exc)
            return None

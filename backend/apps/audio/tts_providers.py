"""Unified official TTS voice catalog & synthesis client routed 100% through Cloudflare AI Gateway.

Architecture (Cloudflare AI Gateway Custom Providers + BYOK Stored Keys):
- **Fish Audio** (`custom-fish-audio` registered in Cloudflare AI Gateway -> `https://api.fish.audio`)
- **Xiaomi MiMo** (`custom-xiaomi-mimo` registered in Cloudflare AI Gateway -> `https://api.xiaomimimo.com`)
- **Microsoft Edge TTS** (official neural voices)

Provider API keys (`FISH_API_KEY`, `MIMO_API_KEY`) live exclusively inside Cloudflare AI Gateway
Provider Keys (Secrets Store / BYOK). Application code authenticates only to Cloudflare AI Gateway
using `cf-aig-authorization: Bearer <CF_AIG_TOKEN>`, giving unified observability, caching, rate
limiting, and zero raw vendor secrets in the application container.
"""

from __future__ import annotations

import base64
import os
import random
import re
import time
from dataclasses import dataclass
from typing import Iterator, Literal, Sequence
from urllib.parse import urlparse

import httpx

from apps.core.provider_governance import (
    FISH_SHARED_CONCURRENCY_POOL,
    PROVIDER_POLICIES,
    assert_billing_allowed,
)

TTSProvider = Literal["fish_audio", "xiaomi_mimo", "edge_tts"]


@dataclass(frozen=True)
class OfficialVoiceSpec:
    id: str
    display_name: str
    provider: TTSProvider
    provider_voice_id: str
    language_tag: str
    subtitle: str
    orb_colors: tuple[str, str, str]


OFFICIAL_TTS_VOICES: tuple[OfficialVoiceSpec, ...] = (
    # Fish Audio Official Voices
    OfficialVoiceSpec("fish_yutong", "语彤 Yutong", "fish_audio", "cf71d823861b4e0eadff1672d646da36", "zh-CN", "声音清晰自然，表达流畅", ("#C23857", "#F28F9E", "#FFDBE0")),
    OfficialVoiceSpec("fish_zixuan", "梓轩 Zixuan", "fish_audio", "54bb123f256947d08eb184541793926d", "zh-CN", "适合长文朗读与播客对谈", ("#1A4770", "#3D8FBD", "#BDE6FA")),
    OfficialVoiceSpec("fish_xiaotong", "晓彤 Xiaotong", "fish_audio", "b1d6267a706e4b1297061e8fba01ac6f", "zh-CN", "自然温和的普通话女声", ("#75388F", "#C785E0", "#F0D6FC")),
    OfficialVoiceSpec("fish_jianguo", "建国 Jianguo", "fish_audio", "7d4cc998f68c413ba5605d892d7acc87", "zh-CN", "沉稳浑厚的成熟男声", ("#423329", "#9E704D", "#E6C7A3")),
    OfficialVoiceSpec("fish_shihan", "诗涵 Shihan", "fish_audio", "23632847285a487d8e0c6ae5bc593c71", "zh-CN", "清亮柔和的叙述风格", ("#247A6B", "#6BCCAD", "#D6F7EB")),
    OfficialVoiceSpec("fish_haoran", "浩然 Haoran", "fish_audio", "d1b4c732b7f446d4a0f3cc20b7c75239", "zh-CN", "清爽利落的科技播报音色", ("#AD571F", "#F0A34D", "#FFE6B3")),
    OfficialVoiceSpec("fish_chenghan", "承翰 Chenghan", "fish_audio", "834e2f9d963246d9a115ae40ea932ad0", "zh-CN", "沉静专注的长篇朗读音色", ("#2E523D", "#70A375", "#D1EBC7")),
    OfficialVoiceSpec("fish_bohan", "柏翰 Bohan", "fish_audio", "f4e4280e229b4feba6017a2ffb66149e", "zh-TW", "温和通透的台湾腔男声", ("#1F5C85", "#5CB8D1", "#CCF5FA")),
    OfficialVoiceSpec("fish_yating", "雅婷 Ya-Ting", "fish_audio", "64a6a81acca1493a96b789aecca60a48", "zh-CN", "富有表现力的播客女声", ("#94297A", "#EB70B8", "#FCD1EB")),
    # Xiaomi MiMo Official Voices
    OfficialVoiceSpec("mimo_aria", "MiMo Aria", "xiaomi_mimo", "mimo_v26_aria", "zh-CN/en-US", "Xiaomi MiMo 细腻情感控制官方音色", ("#FC6B29", "#FCAD4D", "#FCDB8A")),
    OfficialVoiceSpec("mimo_orion", "MiMo Orion", "xiaomi_mimo", "mimo_v26_orion", "zh-CN/en-US", "Xiaomi MiMo 沉稳播客男声", ("#2E3852", "#FA752E", "#6B85AD")),
    OfficialVoiceSpec("mimo_luna", "MiMo Luna", "xiaomi_mimo", "mimo_v26_luna", "zh-CN/en-US", "Xiaomi MiMo 柔和夜间叙述女声", ("#5C70F5", "#A394FA", "#D6CCFC")),
    # Microsoft Edge TTS Official Neural Voices
    OfficialVoiceSpec("edge_en_aria", "Aria (en-US)", "edge_tts", "en-US-AriaNeural", "en-US", "Microsoft Edge 官方自然英语女声", ("#0F85EB", "#3DC7E0", "#9EEBF5")),
    OfficialVoiceSpec("edge_en_guy", "Guy (en-US)", "edge_tts", "en-US-GuyNeural", "en-US", "Microsoft Edge 官方新闻与深度文章男声", ("#1F6BB8", "#52A3DB", "#A3D6F5")),
    OfficialVoiceSpec("edge_zh_xiaoxiao", "晓晓 Xiaoxiao", "edge_tts", "zh-CN-XiaoxiaoNeural", "zh-CN", "Microsoft Edge 官方旗舰中文女声", ("#14A89E", "#4DD1BD", "#B3F5E6")),
    OfficialVoiceSpec("edge_zh_yunxi", "云希 Yunxi", "edge_tts", "zh-CN-YunxiNeural", "zh-CN", "Microsoft Edge 官方阳光男声", ("#387AF0", "#7AB3FA", "#C2E0FC")),
)


class UnifiedTTSService:
    """Routes all Fish Audio and Xiaomi MiMo TTS calls exclusively through Cloudflare AI Gateway."""

    def __init__(self) -> None:
        self.cf_account_id = os.getenv("CF_ACCOUNT_ID", "").strip()
        self.cf_aig_gateway_id = os.getenv("CF_AIG_GATEWAY_ID", "").strip()
        self.cf_aig_token = os.getenv("CF_AIG_TOKEN", "").strip()
        self.cf_aig_byok_alias = os.getenv("CF_AIG_BYOK_ALIAS", "default").strip()
        self.fish_provider_slug = os.getenv("CF_AIG_FISH_PROVIDER", "custom-fish-audio").strip()
        self.mimo_provider_slug = os.getenv("CF_AIG_MIMO_PROVIDER", "custom-xiaomi-mimo").strip()
        self.mimo_model = os.getenv("MIMO_TTS_MODEL", "mimo-v2.6-tts").strip()

    @property
    def is_gateway_configured(self) -> bool:
        return bool(self.cf_account_id and self.cf_aig_gateway_id and self.cf_aig_token)

    def _gateway_url(self, provider_slug: str, path: str) -> str:
        clean_path = path.lstrip("/")
        return (
            f"https://gateway.ai.cloudflare.com/v1/"
            f"{self.cf_account_id}/{self.cf_aig_gateway_id}/{provider_slug}/{clean_path}"
        )

    def _gateway_headers(self) -> dict[str, str]:
        headers = {
            "Content-Type": "application/json",
            "cf-aig-authorization": f"Bearer {self.cf_aig_token}",
        }
        if self.cf_aig_byok_alias:
            headers["cf-aig-byok-alias"] = self.cf_aig_byok_alias
        return headers

    def provider_status(self) -> dict[str, bool]:
        gw_ready = self.is_gateway_configured
        return {
            "cloudflare_ai_gateway": gw_ready,
            "vercel_ai_gateway": gw_ready,
            "fish_audio": gw_ready,
            "xiaomi_mimo": gw_ready,
            "edge_tts": True,
        }

    def list_voices(self) -> list[dict]:
        status = self.provider_status()
        policy_map = {
            "fish_audio": "fish_audio:s3-pro-free",
            "xiaomi_mimo": "xiaomi_mimo:mimo-v2.6-tts",
            "edge_tts": "edge_tts:neural",
        }
        result = []
        for v in OFFICIAL_TTS_VOICES:
            policy = PROVIDER_POLICIES.get(policy_map[v.provider])
            result.append(
                {
                    "id": v.id,
                    "display_name": v.display_name,
                    "provider": v.provider,
                    "provider_voice_id": v.provider_voice_id,
                    "language_tag": v.language_tag,
                    "subtitle": v.subtitle,
                    "orb_colors": list(v.orb_colors),
                    "configured": status.get(v.provider, False),
                    "routed_via": "cloudflare_ai_gateway" if v.provider != "edge_tts" else "edge_neural",
                    "billing_tier": policy.effective_tier().value if policy else "unknown",
                    "commercial_status": policy.commercial_status.value if policy else "unverified",
                    "promo_expires_at": policy.promo_expires_at.isoformat() if (policy and policy.promo_expires_at) else None,
                    "verified_at": policy.verified_at if policy else None,
                    "is_default_for_language": (
                        "zh-Hans" if v.id == "edge_zh_xiaoxiao" else ("en" if v.id == "edge_en_aria" else None)
                    ),
                }
            )
        return result

    def _post_with_bounded_backoff(
        self,
        url: str,
        *,
        headers: dict[str, str],
        json_payload: dict,
        timeout: float = 30.0,
        max_retries: int = 2,
    ) -> httpx.Response:
        last_exc: Exception | None = None
        for attempt in range(max_retries + 1):
            try:
                resp = httpx.post(url, headers=headers, json=json_payload, timeout=timeout)
                if resp.status_code in {429, 502, 503, 504} and attempt < max_retries:
                    retry_after = resp.headers.get("Retry-After")
                    delay = float(retry_after) if (retry_after and retry_after.isdigit()) else (0.5 * (2**attempt) + random.uniform(0.05, 0.25))
                    time.sleep(min(delay, 4.0))
                    continue
                resp.raise_for_status()
                return resp
            except httpx.HTTPError as exc:
                last_exc = exc
                if attempt >= max_retries:
                    raise
                time.sleep(min(0.5 * (2**attempt) + random.uniform(0.05, 0.25), 4.0))
        raise RuntimeError(f"Request failed after retries: {last_exc}")

    def stream_fish_audio(
        self,
        text: str,
        reference_id: str | None = None,
        *,
        language: str | None = None,
        allow_paid_fallback: bool = False,
    ) -> Iterator[bytes]:
        """Official Fish Audio HTTP chunked streaming (`POST /v1/tts`, `Transfer-Encoding: chunked`)."""
        policy = assert_billing_allowed(
            "fish_audio:s3-pro-free",
            allow_paid_fallback=allow_paid_fallback,
        )
        if not self.is_gateway_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured."
            )
        headers = self._gateway_headers()
        headers["model"] = policy.model_id  # Explicit `s3-pro-free` model header
        payload: dict = {
            "text": text,
            "format": "mp3",
            "sample_rate": 44100,
            "mp3_bitrate": 128,
            "latency": "balanced",
            "normalize": True,
            "condition_on_previous_chunks": True,
        }
        if reference_id and not reference_id.startswith("fish_official_"):
            payload["reference_id"] = reference_id
        if language and language.strip().lower() != "auto":
            payload["language"] = language.strip()
        with FISH_SHARED_CONCURRENCY_POOL.acquire(interactive=True, timeout=10.0):
            with httpx.stream(
                "POST",
                self._gateway_url(self.fish_provider_slug, "v1/tts"),
                headers=headers,
                json=payload,
                timeout=httpx.Timeout(max(policy.timeout_seconds, 60.0), connect=10.0),
            ) as resp:
                resp.raise_for_status()
                for chunk in resp.iter_bytes():
                    if chunk:
                        yield chunk

    def synthesize_fish_audio(
        self,
        text: str,
        reference_id: str | None = None,
        *,
        allow_paid_fallback: bool = False,
    ) -> bytes:
        policy = assert_billing_allowed(
            "fish_audio:s3-pro-free",
            allow_paid_fallback=allow_paid_fallback,
        )
        if not self.is_gateway_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured."
            )
        headers = self._gateway_headers()
        headers["model"] = policy.model_id  # Explicit `s3-pro-free` model header
        payload: dict = {
            "text": text,
            "format": "mp3",
            "sample_rate": 44100,
            "mp3_bitrate": 128,
            "latency": "balanced",
            "normalize": True,
            "condition_on_previous_chunks": True,
        }
        if reference_id and not reference_id.startswith("fish_official_"):
            payload["reference_id"] = reference_id
        with FISH_SHARED_CONCURRENCY_POOL.acquire(interactive=True, timeout=10.0):
            resp = self._post_with_bounded_backoff(
                self._gateway_url(self.fish_provider_slug, "v1/tts"),
                headers=headers,
                json_payload=payload,
                timeout=policy.timeout_seconds,
                max_retries=policy.max_retries,
            )
        return resp.content

    def stream_mimo_tts(
        self,
        text: str,
        voice_id: str,
        *,
        allow_paid_fallback: bool = False,
    ) -> Iterator[bytes]:
        """Stream Xiaomi MiMo TTS audio chunks via Cloudflare AI Gateway."""
        policy = assert_billing_allowed(
            "xiaomi_mimo:mimo-v2.6-tts",
            allow_paid_fallback=allow_paid_fallback,
        )
        if not self.is_gateway_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured."
            )
        with httpx.stream(
            "POST",
            self._gateway_url(self.mimo_provider_slug, "v1/audio/speech"),
            headers=self._gateway_headers(),
            json={
                "model": self.mimo_model,
                "voice": voice_id,
                "input": text,
                "response_format": "mp3",
            },
            timeout=httpx.Timeout(max(policy.timeout_seconds, 60.0), connect=10.0),
        ) as resp:
            resp.raise_for_status()
            for chunk in resp.iter_bytes():
                if chunk:
                    yield chunk

    def synthesize_mimo_tts(
        self,
        text: str,
        voice_id: str,
        *,
        allow_paid_fallback: bool = False,
    ) -> bytes:
        policy = assert_billing_allowed(
            "xiaomi_mimo:mimo-v2.6-tts",
            allow_paid_fallback=allow_paid_fallback,
        )
        if not self.is_gateway_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured."
            )
        resp = self._post_with_bounded_backoff(
            self._gateway_url(self.mimo_provider_slug, "v1/audio/speech"),
            headers=self._gateway_headers(),
            json_payload={
                "model": self.mimo_model,
                "voice": voice_id,
                "input": text,
                "response_format": "mp3",
            },
            timeout=policy.timeout_seconds,
            max_retries=policy.max_retries,
        )
        return resp.content

    def stream_edge_tts(self, text: str, voice_id: str) -> Iterator[bytes]:
        """Stream official Microsoft Edge neural TTS MP3 chunks as they arrive."""
        import asyncio
        import queue
        import threading

        import edge_tts

        chunk_queue: queue.Queue[bytes | Exception | None] = queue.Queue(maxsize=32)

        def _producer() -> None:
            async def _run() -> None:
                communicate = edge_tts.Communicate(text=text, voice=voice_id)
                async for chunk in communicate.stream():
                    if chunk.get("type") == "audio" and chunk.get("data"):
                        chunk_queue.put(chunk["data"])

            try:
                asyncio.run(_run())
            except Exception as exc:
                chunk_queue.put(exc)
            finally:
                chunk_queue.put(None)

        thread = threading.Thread(target=_producer, daemon=True)
        thread.start()
        while True:
            item = chunk_queue.get()
            if item is None:
                break
            if isinstance(item, Exception):
                raise item
            yield item

    def synthesize_edge_tts(self, text: str, voice_id: str) -> bytes:
        """Synthesize official Microsoft Edge neural TTS audio (MP3 bytes)."""
        return b"".join(self.stream_edge_tts(text=text, voice_id=voice_id))


MAX_STT_AUDIO_BYTES = 60 * 1024 * 1024  # 60 MiB cap (~60 min 128 kbps MP3)
STT_DOWNLOAD_TIMEOUT = httpx.Timeout(120.0, connect=15.0)
STT_UPSTREAM_TIMEOUT = httpx.Timeout(600.0, connect=15.0)
_STT_RETRYABLE_STATUS_CODES = frozenset({429, 500, 502, 503, 504})
_STT_NON_RETRYABLE_STATUS_CODES = frozenset({400, 401, 402, 403, 404, 413, 415, 422})
_FISH_KEYTERM_FORBIDDEN_RE = re.compile(r"[,\\<>\[\]\{\}]")
_SPEAKER_COLON_RE = re.compile(r"^speaker:(\d+)$", re.IGNORECASE)
_INLINE_SPEAKER_RE = re.compile(r"<\|speaker:(\d+)\|>", re.IGNORECASE)
_SENTENCE_END_RE = re.compile(r"[.!?。！？…][\"'”’)\]]*$")
_LEADING_PUNCT_RE = re.compile(r"^(?:[.,!?;:)\]}\u3002\uff0c\uff01\uff1f\uff1b\uff1a\u3001]|(?:'(?:s|t|re|ve|ll|d|m)\b)|(?:n't\b))", re.IGNORECASE)
_CJK_CHAR_RE = re.compile(r"[\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uac00-\ud7af]")

_REQUEST_LANGUAGE_HINT_MAP: dict[str, str] = {
    "english": "en",
    "chinese": "zh",
    "mandarin": "zh",
    "simplified chinese": "zh",
    "traditional chinese": "zh",
    "cantonese": "zh",
    "japanese": "ja",
    "korean": "ko",
    "french": "fr",
    "german": "de",
    "spanish": "es",
    "italian": "it",
    "portuguese": "pt",
    "russian": "ru",
    "arabic": "ar",
    "hindi": "hi",
    "dutch": "nl",
    "swedish": "sv",
    "turkish": "tr",
    "vietnamese": "vi",
    "thai": "th",
    "indonesian": "id",
    "polish": "pl",
}

_RESPONSE_LANGUAGE_NAME_MAP: dict[str, str] = {
    "english": "en",
    "chinese": "zh-Hans",
    "mandarin": "zh-Hans",
    "simplified chinese": "zh-Hans",
    "traditional chinese": "zh-Hant",
    "cantonese": "zh-Hant",
    "japanese": "ja",
    "korean": "ko",
    "french": "fr",
    "german": "de",
    "spanish": "es",
    "italian": "it",
    "portuguese": "pt",
    "russian": "ru",
    "arabic": "ar",
    "hindi": "hi",
    "dutch": "nl",
    "swedish": "sv",
    "turkish": "tr",
    "vietnamese": "vi",
    "thai": "th",
    "indonesian": "id",
    "polish": "pl",
}

_AUDIO_CONTENT_TYPE_EXT: dict[str, str] = {
    "audio/mpeg": ".mp3",
    "audio/mp3": ".mp3",
    "audio/mp4": ".m4a",
    "audio/x-m4a": ".m4a",
    "audio/aac": ".aac",
    "audio/wav": ".wav",
    "audio/x-wav": ".wav",
    "audio/ogg": ".ogg",
    "audio/opus": ".opus",
    "audio/flac": ".flac",
    "audio/webm": ".webm",
}


class FishSTTError(RuntimeError):
    """Structured Fish Audio STT error carrying HTTP status and machine-readable code."""

    def __init__(self, status_code: int, error_code: str, message: str) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.error_code = error_code
        self.message = message


@dataclass(frozen=True)
class TranscribedSegment:
    start_ms: int
    end_ms: int
    text: str
    speaker: str | None = None


class FishAudioSTTService:
    """Speech-to-Text (ASR) fallback using Fish Audio `transcribe-2-pro` routed through
    Cloudflare AI Gateway:

    - Primary route: `custom-vercel-ai-gateway/v4/ai/transcription-model` with
      `ai-model-id: fish-audio/transcribe-2-pro` (Vercel AI Gateway promo $0 unit cost via CF AIG BYOK).
    - Explicit opt-in paid fallback: direct `custom-fish-audio/v1/asr` (`fish_audio:transcribe-2-pro`)
      when `use_direct_fish_fallback=True` or `allow_paid_fallback=True` on Vercel route failure.

    Used automatically when a Podcast or YouTube episode has no existing text transcript.
    """

    MODEL_ID = "transcribe-2-pro"
    VERCEL_MODEL_ID = "fish-audio/transcribe-2-pro"
    MAX_AUDIO_BYTES = MAX_STT_AUDIO_BYTES
    HEARTBEAT_INTERVAL_SECONDS = 5.0

    def __init__(self) -> None:
        self.cf_account_id = os.getenv("CF_ACCOUNT_ID", "").strip()
        self.cf_aig_gateway_id = os.getenv("CF_AIG_GATEWAY_ID", "").strip()
        self.cf_aig_token = os.getenv("CF_AIG_TOKEN", "").strip()
        self.cf_aig_byok_alias = os.getenv("CF_AIG_BYOK_ALIAS", "default").strip()
        self.vercel_provider_slug = os.getenv("CF_AIG_VERCEL_PROVIDER", "custom-vercel-ai-gateway").strip()
        self.fish_provider_slug = os.getenv("CF_AIG_FISH_PROVIDER", "custom-fish-audio").strip()

    @property
    def is_configured(self) -> bool:
        return bool(self.cf_account_id and self.cf_aig_gateway_id and self.cf_aig_token)

    def vercel_asr_endpoint(self) -> str:
        return (
            f"https://gateway.ai.cloudflare.com/v1/"
            f"{self.cf_account_id}/{self.cf_aig_gateway_id}/{self.vercel_provider_slug}/v4/ai/transcription-model"
        )

    def vercel_asr_headers(self) -> dict[str, str]:
        headers = {
            "Content-Type": "application/json",
            "cf-aig-authorization": f"Bearer {self.cf_aig_token}",
            "ai-gateway-protocol-version": "0.0.1",
            "ai-model-id": self.VERCEL_MODEL_ID,
        }
        if self.cf_aig_byok_alias:
            headers["cf-aig-byok-alias"] = self.cf_aig_byok_alias
        return headers

    def asr_endpoint(self) -> str:
        return (
            f"https://gateway.ai.cloudflare.com/v1/"
            f"{self.cf_account_id}/{self.cf_aig_gateway_id}/{self.fish_provider_slug}/v1/asr"
        )

    def asr_headers(self) -> dict[str, str]:
        headers = {
            "cf-aig-authorization": f"Bearer {self.cf_aig_token}",
            "model": self.MODEL_ID,  # Exact lowercase required by Fish Audio v1/asr
        }
        if self.cf_aig_byok_alias:
            headers["cf-aig-byok-alias"] = self.cf_aig_byok_alias
        return headers

    @staticmethod
    def _normalize_language_hint(language: str | None) -> str | None:
        if not language:
            return None
        cleaned = language.strip().lower()
        if not cleaned or cleaned in {"auto", "und", "unknown"}:
            return None
        if cleaned in _REQUEST_LANGUAGE_HINT_MAP:
            return _REQUEST_LANGUAGE_HINT_MAP[cleaned]
        base = cleaned.replace("_", "-").split("-")[0].strip()
        if len(base) == 2 and base.isalpha():
            return base
        return None

    @staticmethod
    def _normalize_response_language(payload: dict) -> str | None:
        raw_code = payload.get("language_code")
        if isinstance(raw_code, str) and raw_code.strip():
            return raw_code.strip().lower()
        raw_lang = payload.get("language")
        if isinstance(raw_lang, str) and raw_lang.strip():
            trimmed = raw_lang.strip()
            mapped = _RESPONSE_LANGUAGE_NAME_MAP.get(trimmed.lower())
            if mapped:
                return mapped
            return trimmed
        return None

    @staticmethod
    def _sanitize_keyterms(keyterms: Sequence[str] | None) -> list[str]:
        if not keyterms:
            return []
        result: list[str] = []
        seen: set[str] = set()
        for raw in keyterms:
            if not isinstance(raw, str):
                continue
            cleaned = _FISH_KEYTERM_FORBIDDEN_RE.sub("", raw)
            cleaned = " ".join(cleaned.split()).strip()
            if not cleaned:
                continue
            if len(cleaned) > 50:
                cleaned = cleaned[:50].strip()
            if not cleaned or cleaned in seen:
                continue
            seen.add(cleaned)
            result.append(cleaned)
            if len(result) >= 128:
                break
        return result

    @staticmethod
    def _format_speaker_label(raw_speaker: object) -> str | None:
        if not isinstance(raw_speaker, str):
            return None
        trimmed = raw_speaker.strip()
        if not trimmed:
            return None
        match = _SPEAKER_COLON_RE.match(trimmed)
        if match:
            return f"Speaker {int(match.group(1)) + 1}"
        return trimmed

    @staticmethod
    def _extract_inline_speaker(text: str) -> tuple[str | None, str]:
        matches = list(_INLINE_SPEAKER_RE.finditer(text))
        if not matches:
            return None, text.strip()
        speaker = f"Speaker {int(matches[-1].group(1)) + 1}"
        cleaned = _INLINE_SPEAKER_RE.sub(" ", text)
        cleaned = " ".join(cleaned.split()).strip()
        return speaker, cleaned

    @staticmethod
    def _join_tokens(tokens: list[str]) -> str:
        if not tokens:
            return ""
        out = tokens[0]
        for token in tokens[1:]:
            if not token:
                continue
            if _LEADING_PUNCT_RE.match(token):
                out += token
            elif out and _CJK_CHAR_RE.search(out[-1]) and _CJK_CHAR_RE.search(token[0]):
                out += token
            else:
                out += f" {token}"
        return out.strip()

    @classmethod
    def _coalesce_word_segments(cls, raw_segments: list[dict]) -> list[TranscribedSegment]:
        coalesced: list[TranscribedSegment] = []
        buf_tokens: list[str] = []
        buf_start_ms = 0
        buf_end_ms = 0
        current_speaker: str | None = None

        def flush() -> None:
            nonlocal buf_tokens, buf_start_ms, buf_end_ms
            if not buf_tokens:
                return
            joined = cls._join_tokens(buf_tokens)
            if joined:
                coalesced.append(
                    TranscribedSegment(
                        start_ms=buf_start_ms,
                        end_ms=max(buf_start_ms, buf_end_ms),
                        text=joined,
                        speaker=current_speaker,
                    )
                )
            buf_tokens = []

        for seg in raw_segments:
            raw_text = str(seg.get("text", "")).strip()
            if not raw_text:
                continue
            inline_speaker, cleaned_text = cls._extract_inline_speaker(raw_text)
            explicit_speaker = cls._format_speaker_label(seg.get("speaker"))
            token_speaker = inline_speaker or explicit_speaker

            raw_start = seg.get("startSecond")
            if raw_start is None:
                raw_start = seg.get("start", 0.0)
            raw_end = seg.get("endSecond")
            if raw_end is None:
                raw_end = seg.get("end", raw_start)
            start_ms = max(0, int(round(float(raw_start) * 1000)))
            end_ms = max(start_ms, int(round(float(raw_end) * 1000)))

            if not cleaned_text:
                if token_speaker and token_speaker != current_speaker:
                    flush()
                    current_speaker = token_speaker
                continue

            if token_speaker and current_speaker is not None and token_speaker != current_speaker:
                flush()
                current_speaker = token_speaker
            elif token_speaker and current_speaker is None and buf_tokens:
                flush()
                current_speaker = token_speaker
            elif buf_tokens and (start_ms - buf_end_ms) > 1200:
                flush()

            if not buf_tokens:
                buf_start_ms = start_ms
                buf_end_ms = end_ms
                if token_speaker is not None:
                    current_speaker = token_speaker
            else:
                buf_end_ms = max(buf_end_ms, end_ms)

            buf_tokens.append(cleaned_text)
            joined_preview = cls._join_tokens(buf_tokens)
            cur_len = len(joined_preview)
            if (cur_len >= 160 and _SENTENCE_END_RE.search(joined_preview)) or cur_len >= 260:
                flush()

        flush()
        return coalesced

    @classmethod
    def _parse_segments(cls, payload: dict) -> list[TranscribedSegment]:
        # 1. Prefer Fish Audio `speaker_turns` (full punctuated diarized turns)
        raw_turns = payload.get("speaker_turns")
        if isinstance(raw_turns, list) and raw_turns:
            turns: list[TranscribedSegment] = []
            for turn in raw_turns:
                if not isinstance(turn, dict):
                    continue
                raw_text = str(turn.get("text", "")).strip()
                inline_speaker, text = cls._extract_inline_speaker(raw_text)
                if not text:
                    continue
                raw_start = turn.get("startSecond")
                if raw_start is None:
                    raw_start = turn.get("start", 0.0)
                raw_end = turn.get("endSecond")
                if raw_end is None:
                    raw_end = turn.get("end", raw_start)
                start_ms = max(0, int(round(float(raw_start) * 1000)))
                end_ms = max(start_ms, int(round(float(raw_end) * 1000)))
                speaker = cls._format_speaker_label(turn.get("speaker")) or inline_speaker
                turns.append(
                    TranscribedSegment(
                        start_ms=start_ms,
                        end_ms=end_ms,
                        text=text,
                        speaker=speaker,
                    )
                )
            if turns:
                return turns

        # 2. Fallback to `segments`, coalescing word-level output into natural punctuated turns
        raw_segments = payload.get("segments") or []
        non_empty_raw: list[dict] = [
            seg for seg in raw_segments if isinstance(seg, dict) and str(seg.get("text", "")).strip()
        ]
        if not non_empty_raw:
            return []

        avg_len = sum(len(str(seg.get("text", "")).strip()) for seg in non_empty_raw) / len(non_empty_raw)
        if len(non_empty_raw) > 8 and avg_len < 18.0:
            return cls._coalesce_word_segments(non_empty_raw)

        segments: list[TranscribedSegment] = []
        for seg in non_empty_raw:
            raw_text = str(seg.get("text", "")).strip()
            inline_speaker, text = cls._extract_inline_speaker(raw_text)
            if not text:
                continue
            raw_start = seg.get("startSecond")
            if raw_start is None:
                raw_start = seg.get("start", 0.0)
            raw_end = seg.get("endSecond")
            if raw_end is None:
                raw_end = seg.get("end", raw_start)
            start_s = float(raw_start)
            end_s = float(raw_end)
            speaker = cls._format_speaker_label(seg.get("speaker")) or inline_speaker
            segments.append(
                TranscribedSegment(
                    start_ms=max(0, int(round(start_s * 1000))),
                    end_ms=max(int(round(start_s * 1000)), int(round(end_s * 1000))),
                    text=text,
                    speaker=speaker,
                )
            )
        return segments

    def _format_result(self, payload: dict, *, provider: str, model: str) -> dict:
        segments = self._parse_segments(payload)
        duration_seconds = payload.get("durationInSeconds")
        if duration_seconds is None:
            duration_seconds = payload.get("duration")
        text = str(payload.get("text", "")).strip()
        if not text and segments:
            text = " ".join(s.text for s in segments).strip()
        return {
            "provider": provider,
            "model": model,
            "routed_via": "cloudflare_ai_gateway",
            "text": text,
            "language": self._normalize_response_language(payload),
            "duration_seconds": duration_seconds,
            "segments": [
                {
                    "start_ms": s.start_ms,
                    "end_ms": s.end_ms,
                    "text": s.text,
                    "speaker": s.speaker,
                }
                for s in segments
            ],
        }

    @staticmethod
    def _parse_fish_error_response(resp: httpx.Response) -> FishSTTError:
        status_code = getattr(resp, "status_code", 502)
        error_code: str | None = None
        message: str | None = None

        try:
            body = resp.json()
            if isinstance(body, dict):
                if isinstance(body.get("code"), str) and body["code"].strip():
                    error_code = body["code"].strip()
                if isinstance(body.get("message"), str) and body["message"].strip():
                    message = body["message"].strip()
                nested = body.get("error")
                if isinstance(nested, dict):
                    if not error_code and isinstance(nested.get("code"), str) and nested["code"].strip():
                        error_code = nested["code"].strip()
                    if not message and isinstance(nested.get("message"), str) and nested["message"].strip():
                        message = nested["message"].strip()
                elif not message and isinstance(nested, str) and nested.strip():
                    message = nested.strip()
        except Exception:
            pass

        if not message:
            raw_text = getattr(resp, "text", "")
            if isinstance(raw_text, str) and raw_text.strip():
                message = raw_text.strip()[:300]
            else:
                message = f"Fish Audio STT upstream returned HTTP {status_code}."

        lower_msg = message.lower()
        if not error_code:
            if status_code == 413 or "too large" in lower_msg:
                error_code = "request_too_large"
            elif status_code == 415:
                error_code = "invalid_audio"
            elif status_code == 400:
                if "too long" in lower_msg or "60 minute" in lower_msg or "duration" in lower_msg:
                    error_code = "audio_too_long"
                elif "too short" in lower_msg:
                    error_code = "audio_too_short"
                else:
                    error_code = "invalid_audio"
            elif status_code == 504:
                error_code = "upstream_timeout"
            else:
                error_code = "upstream_error"

        return FishSTTError(status_code=status_code, error_code=error_code, message=message)

    def _post_stt_with_retry(
        self,
        url: str,
        *,
        headers: dict[str, str],
        timeout: httpx.Timeout | float,
        max_retries: int = 2,
        json_payload: dict | None = None,
        files: dict | None = None,
        data: dict[str, str | list[str]] | None = None,
    ) -> httpx.Response:
        for attempt in range(max_retries + 1):
            try:
                if json_payload is not None:
                    resp = httpx.post(url, headers=headers, json=json_payload, timeout=timeout)
                else:
                    resp = httpx.post(url, headers=headers, files=files, data=data, timeout=timeout)
            except httpx.TimeoutException as exc:
                if attempt < max_retries:
                    delay = min(1.0 * (2**attempt) + random.uniform(0.05, 0.25), 8.0)
                    time.sleep(delay)
                    continue
                raise FishSTTError(
                    status_code=504,
                    error_code="upstream_timeout",
                    message=f"Fish Audio STT timed out: {exc}",
                ) from exc

            status_code = getattr(resp, "status_code", 200)
            if 200 <= status_code < 300:
                resp.raise_for_status()
                return resp

            if status_code in _STT_NON_RETRYABLE_STATUS_CODES:
                raise self._parse_fish_error_response(resp)

            if status_code in _STT_RETRYABLE_STATUS_CODES and attempt < max_retries:
                resp_headers = getattr(resp, "headers", None) or {}
                retry_after = resp_headers.get("Retry-After") if hasattr(resp_headers, "get") else None
                if isinstance(retry_after, str) and retry_after.strip().isdigit():
                    delay = min(float(retry_after.strip()), 8.0)
                else:
                    delay = min(1.0 * (2**attempt) + random.uniform(0.05, 0.25), 8.0)
                time.sleep(delay)
                continue

            raise self._parse_fish_error_response(resp)

        raise FishSTTError(status_code=502, error_code="upstream_error", message="Fish Audio STT failed after retries.")

    def _transcribe_via_vercel(
        self,
        audio_bytes: bytes,
        *,
        filename: str,
        content_type: str,
        language: str | None,
        verbatim: bool = False,
        keyterms: Sequence[str] | None = None,
        allow_paid_fallback: bool,
        budget_cap_usd: float | None,
    ) -> dict:
        policy = assert_billing_allowed(
            "vercel_ai_gateway:fish-audio/transcribe-2-pro",
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
        )
        normalized_lang = self._normalize_language_hint(language)
        sanitized_keyterms = self._sanitize_keyterms(keyterms)

        fish_options: dict[str, object] = {
            "ignore_timestamps": False,
            "diarize": "auto",
            "text_format": "written",
            "verbatim": bool(verbatim),
            "tag_audio_events": False,
        }
        if normalized_lang:
            fish_options["language"] = normalized_lang
        if sanitized_keyterms:
            fish_options["keyterms"] = sanitized_keyterms

        payload: dict[str, object] = {
            "audio": base64.b64encode(audio_bytes).decode("ascii"),
            "mediaType": content_type,
            "providerOptions": {
                "fishAudio": fish_options,
            },
        }

        resp = self._post_stt_with_retry(
            self.vercel_asr_endpoint(),
            headers=self.vercel_asr_headers(),
            json_payload=payload,
            timeout=STT_UPSTREAM_TIMEOUT,
            max_retries=min(policy.max_retries, 2),
        )
        return self._format_result(
            resp.json(),
            provider="vercel_ai_gateway",
            model=self.VERCEL_MODEL_ID,
        )

    def _transcribe_via_direct_fish(
        self,
        audio_bytes: bytes,
        *,
        filename: str,
        content_type: str,
        language: str | None,
        verbatim: bool,
        keyterms: Sequence[str] | None = None,
        allow_paid_fallback: bool,
        budget_cap_usd: float | None,
    ) -> dict:
        policy = assert_billing_allowed(
            "fish_audio:transcribe-2-pro",
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
        )
        normalized_lang = self._normalize_language_hint(language)
        sanitized_keyterms = self._sanitize_keyterms(keyterms)

        data: dict[str, str | list[str]] = {
            "ignore_timestamps": "false",
            "diarize": "auto",
            "text_format": "written",
            "verbatim": "true" if verbatim else "false",
            "tag_audio_events": "false",
        }
        if normalized_lang:
            data["language"] = normalized_lang
        if sanitized_keyterms:
            data["keyterms"] = sanitized_keyterms

        with FISH_SHARED_CONCURRENCY_POOL.acquire(interactive=False, timeout=15.0):
            resp = self._post_stt_with_retry(
                self.asr_endpoint(),
                headers=self.asr_headers(),
                files={"audio": (filename, audio_bytes, content_type)},
                data=data,
                timeout=STT_UPSTREAM_TIMEOUT,
                max_retries=min(policy.max_retries, 2),
            )
        return self._format_result(
            resp.json(),
            provider="fish_audio",
            model=self.MODEL_ID,
        )

    def transcribe_bytes(
        self,
        audio_bytes: bytes,
        *,
        filename: str = "episode.mp3",
        content_type: str = "audio/mpeg",
        language: str | None = None,
        verbatim: bool = False,
        keyterms: Sequence[str] | None = None,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
        use_direct_fish_fallback: bool = False,
    ) -> dict:
        if not self.is_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured for Fish Audio STT."
            )
        if len(audio_bytes) > self.MAX_AUDIO_BYTES:
            raise FishSTTError(
                status_code=413,
                error_code="request_too_large",
                message=f"Audio exceeds the {self.MAX_AUDIO_BYTES // (1024 * 1024)} MiB single-file limit.",
            )
        if not audio_bytes:
            raise FishSTTError(
                status_code=400,
                error_code="audio_too_short",
                message="Audio payload is empty.",
            )

        if use_direct_fish_fallback:
            return self._transcribe_via_direct_fish(
                audio_bytes,
                filename=filename,
                content_type=content_type,
                language=language,
                verbatim=verbatim,
                keyterms=keyterms,
                allow_paid_fallback=allow_paid_fallback,
                budget_cap_usd=budget_cap_usd,
            )

        try:
            return self._transcribe_via_vercel(
                audio_bytes,
                filename=filename,
                content_type=content_type,
                language=language,
                verbatim=verbatim,
                keyterms=keyterms,
                allow_paid_fallback=allow_paid_fallback,
                budget_cap_usd=budget_cap_usd,
            )
        except FishSTTError as exc:
            if exc.status_code in {400, 413, 415} or not allow_paid_fallback:
                raise
            return self._transcribe_via_direct_fish(
                audio_bytes,
                filename=filename,
                content_type=content_type,
                language=language,
                verbatim=verbatim,
                keyterms=keyterms,
                allow_paid_fallback=True,
                budget_cap_usd=budget_cap_usd,
            )
        except Exception:
            if not allow_paid_fallback:
                raise
            return self._transcribe_via_direct_fish(
                audio_bytes,
                filename=filename,
                content_type=content_type,
                language=language,
                verbatim=verbatim,
                keyterms=keyterms,
                allow_paid_fallback=True,
                budget_cap_usd=budget_cap_usd,
            )

    def download_audio_url(self, audio_url: str) -> tuple[bytes, str, str]:
        """Stream-download a public audio URL enforcing `MAX_AUDIO_BYTES` to avoid OOM."""
        try:
            with httpx.stream(
                "GET",
                audio_url,
                follow_redirects=True,
                timeout=STT_DOWNLOAD_TIMEOUT,
            ) as resp:
                status_code = getattr(resp, "status_code", 200)
                if status_code >= 400:
                    if status_code == 413:
                        raise FishSTTError(
                            status_code=413,
                            error_code="request_too_large",
                            message="Remote audio file exceeds the 60 MiB single-file limit.",
                        )
                    error_code = "invalid_audio" if status_code in {400, 404, 410, 415} else "upstream_error"
                    raise FishSTTError(
                        status_code=400 if error_code == "invalid_audio" else 502,
                        error_code=error_code,
                        message=f"Could not download episode audio (HTTP {status_code}).",
                    )

                content_length_raw = resp.headers.get("content-length")
                if content_length_raw:
                    try:
                        if int(content_length_raw.strip()) > self.MAX_AUDIO_BYTES:
                            raise FishSTTError(
                                status_code=413,
                                error_code="request_too_large",
                                message=f"Episode audio exceeds the {self.MAX_AUDIO_BYTES // (1024 * 1024)} MiB single-file limit.",
                            )
                    except ValueError:
                        pass

                buf = bytearray()
                for chunk in resp.iter_bytes():
                    if not chunk:
                        continue
                    buf.extend(chunk)
                    if len(buf) > self.MAX_AUDIO_BYTES:
                        raise FishSTTError(
                            status_code=413,
                            error_code="request_too_large",
                            message=f"Episode audio exceeds the {self.MAX_AUDIO_BYTES // (1024 * 1024)} MiB single-file limit.",
                        )

                if not buf:
                    raise FishSTTError(
                        status_code=400,
                        error_code="audio_too_short",
                        message="Downloaded audio stream was empty.",
                    )

                raw_ct = resp.headers.get("content-type", "audio/mpeg").split(";")[0].strip().lower()
                content_type = raw_ct or "audio/mpeg"
                parsed_path = urlparse(audio_url).path
                basename = os.path.basename(parsed_path)
                if basename and "." in basename and len(basename) <= 120:
                    filename = basename
                else:
                    ext = _AUDIO_CONTENT_TYPE_EXT.get(content_type, ".mp3")
                    filename = f"audio_source{ext}"

                return bytes(buf), content_type, filename
        except FishSTTError:
            raise
        except httpx.TimeoutException as exc:
            raise FishSTTError(
                status_code=504,
                error_code="upstream_timeout",
                message=f"Timed out downloading episode audio: {exc}",
            ) from exc
        except httpx.HTTPError as exc:
            raise FishSTTError(
                status_code=502,
                error_code="upstream_error",
                message=f"Failed to download episode audio: {exc}",
            ) from exc

    def transcribe_audio_url(
        self,
        audio_url: str,
        *,
        language: str | None = None,
        verbatim: bool = False,
        keyterms: Sequence[str] | None = None,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
        use_direct_fish_fallback: bool = False,
    ) -> dict:
        """Download lawful public audio URL and transcribe via Fish Audio `transcribe-2-pro`."""
        audio_bytes, content_type, filename = self.download_audio_url(audio_url)
        return self.transcribe_bytes(
            audio_bytes,
            filename=filename,
            content_type=content_type,
            language=language,
            verbatim=verbatim,
            keyterms=keyterms,
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
            use_direct_fish_fallback=use_direct_fish_fallback,
        )

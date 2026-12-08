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
import time
from dataclasses import dataclass
from typing import Literal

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
        payload: dict = {"text": text, "format": "mp3"}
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

    def synthesize_edge_tts(self, text: str, voice_id: str) -> bytes:
        """Synthesize official Microsoft Edge neural TTS audio (MP3 bytes)."""
        import asyncio

        import edge_tts

        async def _collect() -> bytes:
            communicate = edge_tts.Communicate(text=text, voice=voice_id)
            chunks: list[bytes] = []
            async for chunk in communicate.stream():
                if chunk.get("type") == "audio" and chunk.get("data"):
                    chunks.append(chunk["data"])
            return b"".join(chunks)

        return asyncio.run(_collect())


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
            "model": self.MODEL_ID,
        }
        if self.cf_aig_byok_alias:
            headers["cf-aig-byok-alias"] = self.cf_aig_byok_alias
        return headers

    @staticmethod
    def _parse_segments(payload: dict) -> list[TranscribedSegment]:
        raw_segments = payload.get("segments") or []
        segments: list[TranscribedSegment] = []
        for seg in raw_segments:
            text = str(seg.get("text", "")).strip()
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
            segments.append(
                TranscribedSegment(
                    start_ms=max(0, int(start_s * 1000)),
                    end_ms=max(int(start_s * 1000), int(end_s * 1000)),
                    text=text,
                    speaker=seg.get("speaker"),
                )
            )
        return segments

    def _format_result(self, payload: dict, *, provider: str, model: str) -> dict:
        segments = self._parse_segments(payload)
        duration_seconds = payload.get("durationInSeconds")
        if duration_seconds is None:
            duration_seconds = payload.get("duration")
        return {
            "provider": provider,
            "model": model,
            "routed_via": "cloudflare_ai_gateway",
            "text": str(payload.get("text", "")).strip(),
            "language": payload.get("language"),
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

    def _transcribe_via_vercel(
        self,
        audio_bytes: bytes,
        *,
        filename: str,
        content_type: str,
        language: str | None,
        allow_paid_fallback: bool,
        budget_cap_usd: float | None,
    ) -> dict:
        policy = assert_billing_allowed(
            "vercel_ai_gateway:fish-audio/transcribe-2-pro",
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
        )
        payload = {
            "audio": base64.b64encode(audio_bytes).decode("ascii"),
            "mediaType": content_type,
        }

        resp = httpx.post(
            self.vercel_asr_endpoint(),
            headers=self.vercel_asr_headers(),
            json=payload,
            timeout=policy.timeout_seconds,
        )
        resp.raise_for_status()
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
        allow_paid_fallback: bool,
        budget_cap_usd: float | None,
    ) -> dict:
        policy = assert_billing_allowed(
            "fish_audio:transcribe-2-pro",
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
        )
        data: dict[str, str] = {
            "ignore_timestamps": "false",
            "verbatim": "true" if verbatim else "false",
        }
        if language:
            data["language"] = language

        with FISH_SHARED_CONCURRENCY_POOL.acquire(interactive=False, timeout=15.0):
            resp = httpx.post(
                self.asr_endpoint(),
                headers=self.asr_headers(),
                files={"audio": (filename, audio_bytes, content_type)},
                data=data,
                timeout=policy.timeout_seconds,
            )
        resp.raise_for_status()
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
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
        use_direct_fish_fallback: bool = False,
    ) -> dict:
        if not self.is_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured for Fish Audio STT."
            )

        if use_direct_fish_fallback:
            return self._transcribe_via_direct_fish(
                audio_bytes,
                filename=filename,
                content_type=content_type,
                language=language,
                verbatim=verbatim,
                allow_paid_fallback=allow_paid_fallback,
                budget_cap_usd=budget_cap_usd,
            )

        try:
            return self._transcribe_via_vercel(
                audio_bytes,
                filename=filename,
                content_type=content_type,
                language=language,
                allow_paid_fallback=allow_paid_fallback,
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
                allow_paid_fallback=True,
                budget_cap_usd=budget_cap_usd,
            )

    def transcribe_audio_url(
        self,
        audio_url: str,
        *,
        language: str | None = None,
        verbatim: bool = False,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
        use_direct_fish_fallback: bool = False,
    ) -> dict:
        """Download lawful public audio URL and transcribe via Fish Audio `transcribe-2-pro`."""
        audio_resp = httpx.get(audio_url, follow_redirects=True, timeout=60.0)
        audio_resp.raise_for_status()
        content_type = audio_resp.headers.get("content-type", "audio/mpeg").split(";")[0].strip()
        return self.transcribe_bytes(
            audio_resp.content,
            filename="audio_source.mp3",
            content_type=content_type,
            language=language,
            verbatim=verbatim,
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
            use_direct_fish_fallback=use_direct_fish_fallback,
        )

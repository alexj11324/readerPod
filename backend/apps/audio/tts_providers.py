"""Unified official TTS voice catalog & synthesis client for ReaderPod.

Supports the 3 configured official providers:
- **Fish Audio** (`FISH_API_KEY` from Cloudflare Worker secret -> `https://api.fish.audio/v1/tts`)
- **Xiaomi MiMo** (`MIMO_API_KEY` from Cloudflare Worker secret -> MiMo TTS API / Cloudflare AI Gateway)
- **Microsoft Edge TTS** (official neural voices)

All providers use official built-in voices only.
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from typing import Literal

import httpx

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
    OfficialVoiceSpec("fish_yutong", "语彤 Yutong", "fish_audio", "fish_official_yutong", "zh-CN", "声音清晰自然，表达流畅", ("#EDB88F", "#94C2C7", "#FAE0C2")),
    OfficialVoiceSpec("fish_zixuan", "梓轩 Zixuan", "fish_audio", "fish_official_zixuan", "zh-CN", "适合长文朗读与播客对谈", ("#FAC75C", "#99CCF5", "#FCE69E")),
    OfficialVoiceSpec("fish_xiaotong", "晓彤 Xiaotong", "fish_audio", "fish_official_xiaotong", "zh-CN", "自然温和的普通话女声", ("#F7B380", "#85DBCC", "#FCD6AD")),
    OfficialVoiceSpec("fish_jianguo", "建国 Jianguo", "fish_audio", "fish_official_jianguo", "zh-CN", "沉稳浑厚的成熟男声", ("#47D18F", "#85EBBD", "#C2F5DB")),
    OfficialVoiceSpec("fish_shihan", "诗涵 Shihan", "fish_audio", "fish_official_shihan", "zh-CN", "清亮柔和的叙述风格", ("#FA9485", "#FCC7A8", "#F57085")),
    OfficialVoiceSpec("fish_haoran", "浩然 Haoran", "fish_audio", "fish_official_haoran", "zh-CN", "清爽利落的科技播报音色", ("#3DCCD1", "#8AEBDB", "#BDF5F5")),
    OfficialVoiceSpec("fish_chenghan", "承翰 Chenghan", "fish_audio", "fish_official_chenghan", "zh-CN", "沉静专注的长篇朗读音色", ("#245CDB", "#5C9EF5", "#8FC7FC")),
    OfficialVoiceSpec("fish_bohan", "柏翰 Bohan", "fish_audio", "fish_official_bohan", "zh-TW", "温和通透的台湾腔男声", ("#7A47EB", "#AD75FA", "#CCA8FC")),
    OfficialVoiceSpec("fish_yating", "雅婷 Ya-Ting", "fish_audio", "fish_official_yating", "zh-CN", "富有表现力的播客女声", ("#F5388F", "#FC8FBD", "#FCCCE0")),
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
    """Routes official TTS synthesis requests through Fish Audio, Xiaomi MiMo, or Edge TTS."""

    def __init__(self) -> None:
        self.fish_api_key = os.getenv("FISH_API_KEY", "").strip()
        self.mimo_api_key = os.getenv("MIMO_API_KEY", "").strip()
        self.mimo_model = os.getenv("MIMO_TTS_MODEL", "mimo-v2.6-tts").strip()
        self.mimo_base_url = os.getenv("MIMO_TTS_BASE_URL", "https://api.xiaomimimo.com/v1").rstrip("/")
        self.cf_account_id = os.getenv("CF_ACCOUNT_ID", "").strip()
        self.cf_aig_gateway_id = os.getenv("CF_AIG_GATEWAY_ID", "").strip()
        self.cf_aig_token = os.getenv("CF_AIG_TOKEN", "").strip()

    def provider_status(self) -> dict[str, bool]:
        return {
            "fish_audio": bool(self.fish_api_key),
            "xiaomi_mimo": bool(self.mimo_api_key),
            "edge_tts": True,
            "cloudflare_ai_gateway": bool(self.cf_account_id and self.cf_aig_gateway_id),
        }

    def list_voices(self) -> list[dict]:
        status = self.provider_status()
        return [
            {
                "id": v.id,
                "display_name": v.display_name,
                "provider": v.provider,
                "provider_voice_id": v.provider_voice_id,
                "language_tag": v.language_tag,
                "subtitle": v.subtitle,
                "orb_colors": list(v.orb_colors),
                "configured": status.get(v.provider, False),
            }
            for v in OFFICIAL_TTS_VOICES
        ]

    def synthesize_fish_audio(self, text: str, reference_id: str | None = None) -> bytes:
        if not self.fish_api_key:
            raise RuntimeError("FISH_API_KEY is not configured in Cloudflare Worker secrets.")
        payload: dict = {"text": text, "format": "mp3"}
        if reference_id and not reference_id.startswith("fish_official_"):
            payload["reference_id"] = reference_id
        resp = httpx.post(
            "https://api.fish.audio/v1/tts",
            headers={
                "Authorization": f"Bearer {self.fish_api_key}",
                "Content-Type": "application/json",
            },
            json=payload,
            timeout=30.0,
        )
        resp.raise_for_status()
        return resp.content

    def synthesize_mimo_tts(self, text: str, voice_id: str) -> bytes:
        if not self.mimo_api_key:
            raise RuntimeError("MIMO_API_KEY is not configured in Cloudflare Worker secrets.")
        resp = httpx.post(
            f"{self.mimo_base_url}/audio/speech",
            headers={
                "Authorization": f"Bearer {self.mimo_api_key}",
                "Content-Type": "application/json",
            },
            json={
                "model": self.mimo_model,
                "voice": voice_id,
                "input": text,
                "response_format": "mp3",
            },
            timeout=30.0,
        )
        resp.raise_for_status()
        return resp.content

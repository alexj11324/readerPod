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
import io
import os
import random
import re
import time
import wave
from collections.abc import Callable, Iterator, Sequence
from contextlib import AbstractContextManager, nullcontext
from dataclasses import dataclass
from typing import Literal
from urllib.parse import urljoin, urlparse

import httpx

from apps.core.provider_governance import (
    FISH_SHARED_CONCURRENCY_POOL,
    PROVIDER_POLICIES,
    SKU_REGISTRY,
    PaidFallbackNotApprovedError,
    SharedConcurrencyPool,
    assert_billing_allowed,
    microusd_to_usd_decimal,
)
from apps.extraction.security import UnsafeURLError, assert_safe_public_url


def _estimate_sku_cost_usd(sku_id: str, units: int) -> float:
    spec = SKU_REGISTRY.get(sku_id)
    if spec is None:
        return 0.0
    micro = spec.estimate_cost_microusd(max(0, units))
    if micro is None:
        return 0.0
    return float(microusd_to_usd_decimal(micro))

TTSProvider = Literal["fish_audio", "xiaomi_mimo", "edge_tts"]
_TTS_RETRYABLE_STATUS_CODES = frozenset({429, 502, 503, 504})


@dataclass(frozen=True)
class OfficialVoiceSpec:
    id: str
    display_name: str
    provider: TTSProvider
    provider_voice_id: str
    language_tag: str
    subtitle: str
    orb_colors: tuple[str, str, str]
    language_codes: tuple[str, ...] = ()


OFFICIAL_TTS_VOICES: tuple[OfficialVoiceSpec, ...] = (
    # Fish Audio Official English Voices
    OfficialVoiceSpec("fish_en_aria", "Aria", "fish_audio", "933563129e564b19a115bedd57b7406a", "en-US", "Expressive, natural voice for long-form essays", ("#7A383D", "#DB7A57", "#FACCA0"), ("en",)),
    OfficialVoiceSpec("fish_en_nova", "Nova", "fish_audio", "b545c585f631496c914815291da4e893", "en-US", "Clear, modern voice for tech & journalism", ("#1F618F", "#42B8BD", "#C7F5EB"), ("en",)),
    OfficialVoiceSpec("fish_en_paula", "Paula", "fish_audio", "c2623f0c075b4492ac367989aee1576f", "en-US", "Steady, thoughtful narrator for deep reads", ("#5C3D8F", "#A38FC7", "#D1F0DB"), ("en",)),
    OfficialVoiceSpec("fish_en_poppy", "Poppy", "fish_audio", "bebd3797a58b4b3d9934bf86776b7d2b", "en-GB", "Friendly Northern English storytelling voice", ("#942E47", "#E68052", "#FAD6AD"), ("en",)),
    OfficialVoiceSpec("fish_en_ethan", "Ethan", "fish_audio", "536d3a5e000945adb7038665781a4aca", "en-US", "Grounded, articulate narrator for news & commentary", ("#243357", "#6B5C70", "#DB9975"), ("en",)),
    OfficialVoiceSpec("fish_en_atlas", "Atlas", "fish_audio", "c5f56a6cc2ec4fa8920cb4c5889a3fb7", "en-US", "Rich, resonant narrator for history & biographies", ("#14574D", "#2E9480", "#ADE6C7"), ("en",)),
    OfficialVoiceSpec("fish_en_max", "Max", "fish_audio", "802e3bc2b27e49c2995d23ef70e6ac89", "en-US", "Relaxed podcast-style voice for essays & interviews", ("#7A5724", "#DBA847", "#FAE6A8"), ("en",)),
    OfficialVoiceSpec("fish_en_adrian", "Adrian", "fish_audio", "bf322df2096a46f18c579d0baa36f41d", "en-US", "Authoritative voice for analysis & briefings", ("#292E4D", "#C2572E", "#F0AD70"), ("en",)),
    # Xiaomi MiMo Official English Presets
    OfficialVoiceSpec("mimo_en_chloe", "Chloe", "xiaomi_mimo", "Chloe", "en-US", "Nuanced, emotive narrator with natural pacing", ("#A83824", "#F08533", "#FCD680"), ("en",)),
    OfficialVoiceSpec("mimo_en_mia", "Mia", "xiaomi_mimo", "Mia", "en-US", "Gentle storytelling voice for evening reading", ("#3D3894", "#9470DB", "#EBC2F5"), ("en",)),
    OfficialVoiceSpec("mimo_en_milo", "Milo", "xiaomi_mimo", "Milo", "en-US", "Natural conversational voice for long articles", ("#1A5C47", "#42AD7A", "#C2F0C2"), ("en",)),
    OfficialVoiceSpec("mimo_en_dean", "Dean", "xiaomi_mimo", "Dean", "en-US", "Calm, resonant voice for deep dives & podcasts", ("#4D248F", "#B84DA3", "#F5B8E0"), ("en",)),
    # Fish Audio Official Chinese Voices (Mainland & Taiwan Mandarin; zero Cantonese)
    OfficialVoiceSpec("fish_yutong", "语彤", "fish_audio", "cf71d823861b4e0eadff1672d646da36", "zh-CN", "声音清晰自然，表达流畅，适合播报与长文", ("#C23857", "#F28F9E", "#FFDBE0"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_zixuan", "梓轩", "fish_audio", "54bb123f256947d08eb184541793926d", "zh-CN", "声音清晰自然，适合长文朗读与播客对谈", ("#1A4770", "#3D8FBD", "#BDE6FA"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_xiaotong", "晓彤", "fish_audio", "b1d6267a706e4b1297061e8fba01ac6f", "zh-CN", "自然温和的普通话女声，适合深度阅读", ("#75388F", "#C785E0", "#F0D6FC"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_jianguo", "建国", "fish_audio", "7d4cc998f68c413ba5605d892d7acc87", "zh-CN", "沉稳浑厚的成熟男声，适合深度评论与传记", ("#423329", "#9E704D", "#E6C7A3"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_shihan", "诗涵", "fish_audio", "23632847285a487d8e0c6ae5bc593c71", "zh-CN", "清亮柔和的叙述风格，适合散文与故事", ("#247A6B", "#6BCCAD", "#D6F7EB"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_haoran", "浩然", "fish_audio", "d1b4c732b7f446d4a0f3cc20b7c75239", "zh-CN", "清爽利落的播报音色，适合科技与商业文章", ("#AD571F", "#F0A34D", "#FFE6B3"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_chenghan", "承翰", "fish_audio", "834e2f9d963246d9a115ae40ea932ad0", "zh-CN", "沉静专注的朗读音色，适合长篇技术与历史", ("#2E523D", "#70A375", "#D1EBC7"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("fish_bohan", "柏翰", "fish_audio", "f4e4280e229b4feba6017a2ffb66149e", "zh-TW", "温和通透的台湾腔男声，节奏舒缓耐听", ("#1F5C85", "#5CB8D1", "#CCF5FA"), ("zh", "zh-Hans", "zh-Hant")),
    OfficialVoiceSpec("fish_yating", "雅婷", "fish_audio", "64a6a81acca1493a96b789aecca60a48", "zh-CN", "富有表现力的播客女声，适合专栏与访谈", ("#94297A", "#EB70B8", "#FCD1EB"), ("zh", "zh-Hans")),
    # Xiaomi MiMo Official Chinese Presets
    OfficialVoiceSpec("mimo_zh_bingtang", "冰糖", "xiaomi_mimo", "冰糖", "zh-CN", "清脆灵动的叙述女声，节奏明快", ("#943357", "#E0708F", "#FCE0CC"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("mimo_zh_moli", "茉莉", "xiaomi_mimo", "茉莉", "zh-CN", "柔和知性的朗读音色，适合长文与书评", ("#24614D", "#57A885", "#E6F5C7"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("mimo_zh_suda", "苏打", "xiaomi_mimo", "苏打", "zh-CN", "通透轻快的播报音色，适合资讯与科技", ("#1A5285", "#3DA3DB", "#C2F0FC"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("mimo_zh_baihua", "白桦", "xiaomi_mimo", "白桦", "zh-CN", "低沉克制的成熟男声，适合深度专栏", ("#38332E", "#8A7A66", "#E6D6B8"), ("zh", "zh-Hans")),
    # Fish Audio Official French, Japanese, Korean & Spanish Voices
    OfficialVoiceSpec("fish_fr_claire", "Claire", "fish_audio", "5567200c7d8341738f0892bbacd3be3c", "fr-FR", "Voix chaleureuse et fluide pour essais", ("#5C3385", "#BD70A8", "#F5CCE0"), ("fr",)),
    OfficialVoiceSpec("fish_ja_yuki", "Yuki", "fish_audio", "5161d41404314212af1254556477c17d", "ja-JP", "穏やかで自然な長文朗読ボイス", ("#94335C", "#EB8FAD", "#FCD6E6"), ("ja",)),
    OfficialVoiceSpec("fish_ko_jihoon", "Jihoon", "fish_audio", "1dc6c2dc086b48c4b2a7f943401059b6", "ko-KR", "차분하고 명료한 장문 내레이션", ("#1F577A", "#52A8CC", "#BDEBF5"), ("ko",)),
    OfficialVoiceSpec("fish_es_mateo", "Mateo", "fish_audio", "8d2c17a9b26d4d83888ea67a1ee565b2", "es-ES", "Voz cálida y natural para lectura larga", ("#8F3D29", "#E08547", "#FCD6A3"), ("es",)),
    # Microsoft Edge TTS Official Neural Baseline Voices (zero Cantonese)
    OfficialVoiceSpec("edge_en_aria", "Ava", "edge_tts", "en-US-AvaNeural", "en-US", "Natural, expressive narrator for everyday reading", ("#1F429E", "#3DA3C7", "#C2EBFA"), ("en",)),
    OfficialVoiceSpec("edge_en_guy", "Guy", "edge_tts", "en-US-GuyNeural", "en-US", "Clear, steady news & essay narrator", ("#297070", "#D68F70", "#F5DBBD"), ("en",)),
    OfficialVoiceSpec("edge_en_jenny", "Jenny", "edge_tts", "en-US-JennyNeural", "en-US", "Warm, conversational voice for long-form articles", ("#70334D", "#D1705C", "#FAD19E"), ("en",)),
    OfficialVoiceSpec("edge_en_andrew", "Andrew", "edge_tts", "en-US-AndrewNeural", "en-US", "Confident, warm podcast-style voice", ("#1F388F", "#578AE0", "#B8DBFC"), ("en",)),
    OfficialVoiceSpec("edge_en_sonia", "Sonia", "edge_tts", "en-GB-SoniaNeural", "en-GB", "Crisp British narrator for journalism & literature", ("#8F2461", "#E66BA3", "#FAC7E0"), ("en",)),
    OfficialVoiceSpec("edge_zh_xiaoxiao", "晓晓", "edge_tts", "zh-CN-XiaoxiaoNeural", "zh-CN", "旗舰自然女声，清晰流畅", ("#146666", "#3DBDAD", "#BDF5E6"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("edge_zh_yunxi", "云希", "edge_tts", "zh-CN-YunxiNeural", "zh-CN", "阳光自然男声，适合科技与评论", ("#244D9E", "#669EEB", "#C7E6FC"), ("zh", "zh-Hans")),
    OfficialVoiceSpec("edge_zh_tw_hsiaochen", "曉臻", "edge_tts", "zh-TW-HsiaoChenNeural", "zh-TW", "自然清亮的台灣國語女聲", ("#1A5C75", "#479EBD", "#BFEAF5"), ("zh", "zh-Hans", "zh-Hant")),
    OfficialVoiceSpec("edge_ja_nanami", "Nanami", "edge_tts", "ja-JP-NanamiNeural", "ja-JP", "クリアで聴きやすい標準ナレーター", ("#703D85", "#C77ABD", "#F5D1F0"), ("ja",)),
    OfficialVoiceSpec("edge_ja_keita", "Keita", "edge_tts", "ja-JP-KeitaNeural", "ja-JP", "落ち着いたニュース・解説ナレーター", ("#24478A", "#6194D6", "#C2E0FA"), ("ja",)),
    OfficialVoiceSpec("edge_ko_sunhi", "Sun-Hi", "edge_tts", "ko-KR-SunHiNeural", "ko-KR", "자연스럽고 부드러운 여성 내레이터", ("#4D389E", "#947AE6", "#DBD1FC"), ("ko",)),
    OfficialVoiceSpec("edge_ko_injoon", "InJoon", "edge_tts", "ko-KR-InJoonNeural", "ko-KR", "깊고 안정적인 뉴스·칼럼 내레이터", ("#246157", "#57AD99", "#C2F0E0"), ("ko",)),
    OfficialVoiceSpec("edge_es_elvira", "Elvira", "edge_tts", "es-ES-ElviraNeural", "es-ES", "Voz clara y expresiva para artículos", ("#9E3342", "#EB8F5C", "#FCDBAD"), ("es",)),
    OfficialVoiceSpec("edge_es_alvaro", "Alvaro", "edge_tts", "es-ES-AlvaroNeural", "es-ES", "Narrador profesional para prensa y ensayos", ("#612938", "#BD5C52", "#F5BDA8"), ("es",)),
    OfficialVoiceSpec("edge_fr_denise", "Denise", "edge_tts", "fr-FR-DeniseNeural", "fr-FR", "Voix claire et naturelle pour lecture longue", ("#24479E", "#6B8FE0", "#CCE0FC"), ("fr",)),
    OfficialVoiceSpec("edge_fr_henri", "Henri", "edge_tts", "fr-FR-HenriNeural", "fr-FR", "Narrateur posé pour presse et littérature", ("#243870", "#5C7ABD", "#BDD1F5"), ("fr",)),
)

CANTONESE_EDGE_VOICE_IDS: frozenset[str] = frozenset(
    {
        "zh-hk-hiumaanneural",
        "zh-hk-wanlungneural",
        "zh-hk-hiugaaineural",
        "zh-hk-hiumaan:dragonhdomniv2neural",
        "zh-hk-perlacourante:dragonlatestneural",
        "zh-hk-wanlung:dragonhdomniv2neural",
    }
)

RETIRED_VOICE_IDS: frozenset[str] = frozenset(
    {
        "mimo_aria",
        "mimo_orion",
        "mimo_luna",
        "mimo_v26_aria",
        "mimo_v26_orion",
        "mimo_v26_luna",
        "mimo_default",
    }
)

DEFAULT_VOICE_ID_BY_LANGUAGE: dict[str, str] = {
    "en": "edge_en_aria",
    "zh": "edge_zh_xiaoxiao",
    "ja": "edge_ja_nanami",
    "ko": "edge_ko_sunhi",
    "es": "edge_es_elvira",
    "fr": "edge_fr_denise",
}

DEFAULT_LANGUAGE_LABEL_BY_VOICE_ID: dict[str, str] = {
    "edge_en_aria": "en",
    "edge_zh_xiaoxiao": "zh-Hans",
    "edge_ja_nanami": "ja",
    "edge_ko_sunhi": "ko",
    "edge_es_elvira": "es",
    "edge_fr_denise": "fr",
}

PREVIEW_SAMPLE_TEXT_BY_LANGUAGE: dict[str, str] = {
    "zh": "你好，这是 ReaderPod 官方音色试听。",
    "ja": "こんにちは。ReaderPodの公式音声プレビューです。",
    "ko": "안녕하세요. ReaderPod 공식 음성 미리듣기입니다.",
    "es": "Hola, esta es una vista previa de la voz oficial de ReaderPod.",
    "fr": "Bonjour, ceci est un aperçu de la voix officielle ReaderPod.",
    "en": "Hello, this is a ReaderPod official voice preview.",
}

_SAFE_EDGE_SHORTNAME_RE = re.compile(r"^[a-z]{2,3}(?:-[a-z0-9]{2,8}){1,2}-[a-z0-9:]+neural$", re.IGNORECASE)
_CANTONESE_FRIENDLY_RE = re.compile(r"\bcantonese\b", re.IGNORECASE)


class VoiceCatalogError(ValueError):
    """Structured fail-closed error for unsupported, retired, or unknown voice IDs."""

    def __init__(
        self,
        code: str,
        message: str,
        *,
        status_code: int = 400,
        fallback_voice_id: str | None = None,
    ) -> None:
        super().__init__(message)
        self.code = code
        self.message = message
        self.status_code = status_code
        self.fallback_voice_id = fallback_voice_id


def normalize_voice_language(raw: str | None) -> str | None:
    if not raw:
        return None
    cleaned = raw.strip().lower()
    if not cleaned:
        return None
    if cleaned == "cantonese":
        return "yue"
    parts = [p for p in re.split(r"[-_]", cleaned) if p]
    if not parts:
        return None
    if parts[0] == "yue":
        return "yue"
    if parts[0] == "zh" and len(parts) > 1 and parts[1] == "yue":
        return "yue"
    return parts[0]


def is_cantonese_voice(
    *,
    locale: str | None = None,
    voice_id: str | None = None,
    friendly_name: str | None = None,
) -> bool:
    if locale and normalize_voice_language(locale) == "yue":
        return True
    cleaned_id = (voice_id or "").strip().lower()
    if cleaned_id and (
        cleaned_id in CANTONESE_EDGE_VOICE_IDS
        or cleaned_id.startswith("yue-")
        or cleaned_id.startswith("zh-yue-")
        or cleaned_id.startswith("edge_yue_")
        or cleaned_id.startswith("edge_zh_yue_")
        or cleaned_id in {
            "edge_zh_hk_hiumaanneural",
            "edge_zh_hk_wanlungneural",
            "edge_zh_hk_hiugaaineural",
        }
    ):
        return True
    if friendly_name and _CANTONESE_FRIENDLY_RE.search(friendly_name):
        return True
    return False


def is_retired_voice_id(voice_id: str | None) -> bool:
    if not voice_id:
        return False
    return voice_id.strip().lower() in RETIRED_VOICE_IDS


def default_voice_id_for_language(language: str | None) -> str | None:
    base = normalize_voice_language(language) or "en"
    if base == "yue":
        return None
    return DEFAULT_VOICE_ID_BY_LANGUAGE.get(base, DEFAULT_VOICE_ID_BY_LANGUAGE["en"])


def preview_sample_text_for_language(language: str | None) -> str:
    base = normalize_voice_language(language) or "en"
    return PREVIEW_SAMPLE_TEXT_BY_LANGUAGE.get(base, PREVIEW_SAMPLE_TEXT_BY_LANGUAGE["en"])


def build_voice_preview_url(voice_id: str) -> str:
    return f"/v1/reader-audio/audio/voices/{voice_id}/preview"


def _canonical_edge_id(short_name: str) -> str:
    return "edge_" + re.sub(r"[^a-z0-9]+", "_", short_name.lower()).strip("_")


def resolve_voice_for_synthesis(
    *,
    provider: str,
    voice_id: str,
    language: str | None = None,
) -> tuple[str, str, str]:
    """Validate and resolve a requested voice against the official server catalog."""
    clean_provider = (provider or "").strip()
    clean_voice_id = (voice_id or "").strip()
    lang_base = normalize_voice_language(language)

    if clean_provider not in {"fish_audio", "xiaomi_mimo", "edge_tts"}:
        raise VoiceCatalogError(
            "UNSUPPORTED_PROVIDER",
            f"Unsupported TTS provider: {clean_provider}",
            status_code=400,
            fallback_voice_id=default_voice_id_for_language(lang_base),
        )

    if lang_base == "yue" or is_cantonese_voice(locale=language, voice_id=clean_voice_id):
        raise VoiceCatalogError(
            "UNSUPPORTED_VOICE_LANGUAGE",
            "Cantonese voices are not supported.",
            status_code=400,
            fallback_voice_id=None,
        )

    if not clean_voice_id:
        raise VoiceCatalogError(
            "UNKNOWN_VOICE",
            "voice_id is required.",
            status_code=400,
            fallback_voice_id=default_voice_id_for_language(lang_base),
        )

    if is_retired_voice_id(clean_voice_id):
        raise VoiceCatalogError(
            "RETIRED_VOICE",
            f"Voice '{clean_voice_id}' has been retired. Select an active catalog voice.",
            status_code=400,
            fallback_voice_id=default_voice_id_for_language(lang_base),
        )

    lowered = clean_voice_id.lower()
    if clean_provider in {"fish_audio", "xiaomi_mimo"}:
        for spec in OFFICIAL_TTS_VOICES:
            if spec.provider == clean_provider and (
                spec.id.lower() == lowered or spec.provider_voice_id.lower() == lowered
            ):
                spec_lang = normalize_voice_language(spec.language_codes[0] if spec.language_codes else spec.language_tag) or "en"
                return spec.id, spec.provider_voice_id, spec_lang
        raise VoiceCatalogError(
            "UNKNOWN_VOICE",
            f"Voice '{clean_voice_id}' is not in the authorized {clean_provider} catalog.",
            status_code=400,
            fallback_voice_id=default_voice_id_for_language(lang_base),
        )

    # edge_tts: match canonical entries first, then allow valid non-Cantonese Edge Neural ShortNames.
    for spec in OFFICIAL_TTS_VOICES:
        if spec.provider == "edge_tts" and (
            spec.id.lower() == lowered
            or spec.provider_voice_id.lower() == lowered
            or _canonical_edge_id(spec.provider_voice_id) == lowered
        ):
            spec_lang = normalize_voice_language(spec.language_codes[0] if spec.language_codes else spec.language_tag) or "en"
            return spec.id, spec.provider_voice_id, spec_lang

    if not _SAFE_EDGE_SHORTNAME_RE.match(clean_voice_id):
        raise VoiceCatalogError(
            "UNKNOWN_VOICE",
            f"Voice '{clean_voice_id}' is not a valid Edge Neural voice ID.",
            status_code=400,
            fallback_voice_id=default_voice_id_for_language(lang_base),
        )
    inferred_lang = normalize_voice_language(clean_voice_id.split("-")[0]) or lang_base or "en"
    return _canonical_edge_id(clean_voice_id), clean_voice_id, inferred_lang


def resolve_voice_for_preview(voice_id: str) -> OfficialVoiceSpec:
    """Resolve an official voice for static/cached preview playback (fail closed on retired/Cantonese/unknown)."""
    clean_id = (voice_id or "").strip()
    if not clean_id or len(clean_id) > 128 or "/" in clean_id or "\\" in clean_id or ".." in clean_id:
        raise VoiceCatalogError("INVALID_VOICE_ID", "Invalid voice_id.", status_code=400)
    if is_cantonese_voice(voice_id=clean_id):
        raise VoiceCatalogError(
            "VOICE_UNSUPPORTED",
            "Cantonese voices are not supported.",
            status_code=404,
            fallback_voice_id=None,
        )
    if is_retired_voice_id(clean_id):
        raise VoiceCatalogError(
            "RETIRED_VOICE",
            f"Voice '{clean_id}' has been retired.",
            status_code=404,
            fallback_voice_id=default_voice_id_for_language("en"),
        )
    lowered = clean_id.lower()
    for spec in OFFICIAL_TTS_VOICES:
        if (
            spec.id.lower() == lowered
            or spec.provider_voice_id.lower() == lowered
            or (spec.provider == "edge_tts" and _canonical_edge_id(spec.provider_voice_id) == lowered)
        ):
            return spec
    raise VoiceCatalogError(
        "VOICE_NOT_FOUND",
        f"Voice '{clean_id}' was not found in the ReaderPod catalog.",
        status_code=404,
        fallback_voice_id=default_voice_id_for_language("en"),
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

    def list_voices(self, language: str | None = None) -> list[dict]:
        lang_base = normalize_voice_language(language)
        if lang_base == "yue":
            return []
        status = self.provider_status()
        policy_map = {
            "fish_audio": "fish_audio:s3-pro-free",
            "xiaomi_mimo": "xiaomi_mimo:mimo-v2.6-tts",
            "edge_tts": "edge_tts:neural",
        }
        default_id = default_voice_id_for_language(lang_base or "en")
        result = []
        for v in OFFICIAL_TTS_VOICES:
            if is_cantonese_voice(locale=v.language_tag, voice_id=v.provider_voice_id):
                continue
            codes = v.language_codes or (normalize_voice_language(v.language_tag) or "en",)
            if lang_base and not any(normalize_voice_language(c) == lang_base for c in codes):
                continue
            policy = PROVIDER_POLICIES.get(policy_map[v.provider])
            result.append(
                {
                    "id": v.id,
                    "display_name": v.display_name,
                    "provider": v.provider,
                    "provider_voice_id": v.provider_voice_id,
                    "language_codes": list(codes),
                    "language_tag": v.language_tag,
                    "subtitle": v.subtitle,
                    "orb_colors": list(v.orb_colors),
                    "configured": status.get(v.provider, False),
                    "routed_via": "cloudflare_ai_gateway" if v.provider != "edge_tts" else "edge_neural",
                    "billing_tier": policy.effective_tier().value if policy else "unknown",
                    "commercial_status": policy.commercial_status.value if policy else "unverified",
                    "promo_expires_at": policy.promo_expires_at.isoformat() if (policy and policy.promo_expires_at) else None,
                    "verified_at": policy.verified_at if policy else None,
                    "is_default": v.id == default_id,
                    "is_default_for_language": DEFAULT_LANGUAGE_LABEL_BY_VOICE_ID.get(v.id),
                    "preview_url": build_voice_preview_url(v.id),
                }
            )
        return result

    @staticmethod
    def _retry_delay_seconds(attempt: int, retry_after_header: str | None = None, *, max_delay: float = 4.0) -> float:
        jitter = random.uniform(0.05, 0.25)
        if retry_after_header:
            try:
                parsed = float(retry_after_header.strip())
                if parsed >= 0:
                    return min(parsed + jitter, max_delay)
            except ValueError:
                pass
        return min(0.5 * (2**attempt) + jitter, max_delay)

    def _fish_request_parts(
        self,
        *,
        text: str,
        model_id: str,
        reference_id: str | None = None,
        language: str | None = None,
    ) -> tuple[str, dict[str, str], dict]:
        headers = self._gateway_headers()
        headers["model"] = model_id  # Explicit `s3-pro-free` model header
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
        return self._gateway_url(self.fish_provider_slug, "v1/tts"), headers, payload

    def _post_with_bounded_backoff(
        self,
        url: str,
        *,
        headers: dict[str, str],
        json_payload: dict,
        timeout: float = 30.0,
        max_retries: int = 2,
        slot_context: Callable[[], AbstractContextManager[None]] | None = None,
        concurrency_pool: SharedConcurrencyPool | None = None,
        interactive: bool = True,
        pool_timeout: float = 10.0,
    ) -> httpx.Response:
        last_exc: Exception | None = None
        for attempt in range(max_retries + 1):
            retry_delay: float | None = None
            try:
                if slot_context is not None:
                    ctx = slot_context()
                elif concurrency_pool is not None:
                    ctx = concurrency_pool.acquire(interactive=interactive, timeout=pool_timeout)
                else:
                    ctx = nullcontext()
                with ctx:
                    resp = httpx.post(url, headers=headers, json=json_payload, timeout=timeout)
                if resp.status_code in _TTS_RETRYABLE_STATUS_CODES and attempt < max_retries:
                    resp_headers = getattr(resp, "headers", None) or {}
                    retry_after = resp_headers.get("Retry-After") if hasattr(resp_headers, "get") else None
                    retry_delay = self._retry_delay_seconds(attempt, retry_after)
                else:
                    resp.raise_for_status()
                    return resp
            except httpx.HTTPStatusError:
                # Non-retryable 4xx (400/401/403/404/422) or final attempt — fail fast without retry
                raise
            except (httpx.TimeoutException, httpx.TransportError) as exc:
                last_exc = exc
                if attempt >= max_retries:
                    raise
                retry_delay = self._retry_delay_seconds(attempt)
            if retry_delay is not None:
                time.sleep(retry_delay)
        raise RuntimeError(f"Request failed after retries: {last_exc}")

    def _stream_with_bounded_backoff(
        self,
        url: str,
        *,
        headers: dict[str, str],
        json_payload: dict,
        timeout: httpx.Timeout,
        max_retries: int = 2,
        slot_context: Callable[[], AbstractContextManager[None]] | None = None,
    ) -> Iterator[bytes]:
        """Stream audio bytes with pre-first-byte retry on 429/5xx/transport errors.

        Acquires any shared concurrency slot per attempt (never holding slots across retry sleep)
        and never retries once audio bytes have started yielding to the caller.
        """
        for attempt in range(max_retries + 1):
            yielded_any = False
            retry_delay: float | None = None
            try:
                ctx = slot_context() if slot_context is not None else nullcontext()
                with ctx:
                    with httpx.stream(
                        "POST",
                        url,
                        headers=headers,
                        json=json_payload,
                        timeout=timeout,
                    ) as resp:
                        status_code = getattr(resp, "status_code", 200)
                        if status_code in _TTS_RETRYABLE_STATUS_CODES and attempt < max_retries:
                            resp_headers = getattr(resp, "headers", None) or {}
                            retry_after = resp_headers.get("Retry-After") if hasattr(resp_headers, "get") else None
                            retry_delay = self._retry_delay_seconds(attempt, retry_after)
                        else:
                            resp.raise_for_status()
                            for chunk in resp.iter_bytes():
                                if chunk:
                                    yielded_any = True
                                    yield chunk
                            return
            except httpx.HTTPStatusError:
                raise
            except (httpx.TimeoutException, httpx.TransportError):
                if yielded_any or attempt >= max_retries:
                    raise
                retry_delay = self._retry_delay_seconds(attempt)
            if retry_delay is not None:
                time.sleep(retry_delay)

    def stream_fish_audio(
        self,
        text: str,
        reference_id: str | None = None,
        *,
        language: str | None = None,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
    ) -> Iterator[bytes]:
        """Official Fish Audio HTTP chunked streaming (`POST /v1/tts`, `Transfer-Encoding: chunked`)."""
        policy = assert_billing_allowed(
            "fish_audio:s3-pro-free",
            allow_paid_fallback=allow_paid_fallback,
            estimated_cost_usd=_estimate_sku_cost_usd("fish_audio:s3-pro-free", len(text)),
            budget_cap_usd=budget_cap_usd,
        )
        if not self.is_gateway_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured."
            )
        url, headers, payload = self._fish_request_parts(
            text=text,
            model_id=policy.model_id,
            reference_id=reference_id,
            language=language,
        )
        yield from self._stream_with_bounded_backoff(
            url,
            headers=headers,
            json_payload=payload,
            timeout=httpx.Timeout(max(policy.timeout_seconds, 60.0), connect=10.0),
            max_retries=policy.max_retries,
            slot_context=lambda: FISH_SHARED_CONCURRENCY_POOL.acquire(interactive=True, timeout=10.0),
        )

    def synthesize_fish_audio(
        self,
        text: str,
        reference_id: str | None = None,
        *,
        language: str | None = None,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
    ) -> bytes:
        policy = assert_billing_allowed(
            "fish_audio:s3-pro-free",
            allow_paid_fallback=allow_paid_fallback,
            estimated_cost_usd=_estimate_sku_cost_usd("fish_audio:s3-pro-free", len(text)),
            budget_cap_usd=budget_cap_usd,
        )
        if not self.is_gateway_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured."
            )
        url, headers, payload = self._fish_request_parts(
            text=text,
            model_id=policy.model_id,
            reference_id=reference_id,
            language=language,
        )
        resp = self._post_with_bounded_backoff(
            url,
            headers=headers,
            json_payload=payload,
            timeout=policy.timeout_seconds,
            max_retries=policy.max_retries,
            slot_context=lambda: FISH_SHARED_CONCURRENCY_POOL.acquire(interactive=True, timeout=10.0),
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
        yield from self._stream_with_bounded_backoff(
            self._gateway_url(self.mimo_provider_slug, "v1/audio/speech"),
            headers=self._gateway_headers(),
            json_payload={
                "model": self.mimo_model,
                "voice": voice_id,
                "input": text,
                "response_format": "mp3",
            },
            timeout=httpx.Timeout(max(policy.timeout_seconds, 60.0), connect=10.0),
            max_retries=policy.max_retries,
        )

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
        """Stream official Microsoft Edge neural TTS MP3 chunks as they arrive.

        Uses a cancellation event so closing the generator early (client disconnect/pause/skip)
        terminates the producer thread promptly instead of deadlocking on a full queue.
        """
        import asyncio
        import queue
        import threading

        import edge_tts

        chunk_queue: queue.Queue[bytes | Exception | None] = queue.Queue(maxsize=32)
        cancel_event = threading.Event()

        def _put_cancellable(item: bytes | Exception | None) -> bool:
            while not cancel_event.is_set():
                try:
                    chunk_queue.put(item, timeout=0.05)
                    return True
                except queue.Full:
                    continue
            return False

        def _producer() -> None:
            async def _run() -> None:
                communicate = edge_tts.Communicate(text=text, voice=voice_id)
                stream = communicate.stream()
                try:
                    async for chunk in stream:
                        if cancel_event.is_set():
                            break
                        if chunk.get("type") == "audio" and chunk.get("data"):
                            if not _put_cancellable(chunk["data"]):
                                break
                finally:
                    aclose = getattr(stream, "aclose", None)
                    if callable(aclose):
                        await aclose()

            try:
                asyncio.run(_run())
            except Exception as exc:
                _put_cancellable(exc)
            finally:
                _put_cancellable(None)

        thread = threading.Thread(target=_producer, daemon=True)
        thread.start()
        try:
            while True:
                item = chunk_queue.get()
                if item is None:
                    break
                if isinstance(item, Exception):
                    raise item
                yield item
        finally:
            cancel_event.set()
            while True:
                try:
                    chunk_queue.get_nowait()
                except queue.Empty:
                    break

    def synthesize_edge_tts(self, text: str, voice_id: str) -> bytes:
        """Synthesize official Microsoft Edge neural TTS audio (MP3 bytes)."""
        return b"".join(self.stream_edge_tts(text=text, voice_id=voice_id))


MAX_STT_AUDIO_BYTES = 60 * 1024 * 1024  # 60 MiB default single-file cap (~60 min 128 kbps MP3)
MAX_LONG_STT_AUDIO_BYTES = 200 * 1024 * 1024  # 200 MiB download cap for chunked 1-3h podcasts
MAX_STT_CHUNK_BYTES = 12 * 1024 * 1024  # 12 MiB per upstream STT request (~16 MiB base64 JSON)
MAX_STT_CHUNK_DURATION_SECONDS = 1200.0  # 20 min per chunk (safely below Fish 60 min limit)
MAX_STT_REDIRECT_HOPS = 5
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

_LANGUAGE_NAME_TO_CODE: dict[str, str] = {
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

_RESPONSE_LANGUAGE_SCRIPT_OVERRIDES: dict[str, str] = {
    "chinese": "zh-Hans",
    "mandarin": "zh-Hans",
    "simplified chinese": "zh-Hans",
    "traditional chinese": "zh-Hant",
    "cantonese": "zh-Hant",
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

# ISO 11172-3 / 13818-3 MPEG audio frame header lookup tables (bitrate in kbps, sample rate in Hz).
_MPEG_BITRATES_KBPS: dict[tuple[int, int], tuple[int, ...]] = {
    (3, 3): (0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448, 0),  # V1 L1
    (3, 2): (0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 0),     # V1 L2
    (3, 1): (0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0),      # V1 L3
    (2, 3): (0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256, 0),     # V2/2.5 L1
    (2, 2): (0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0),          # V2/2.5 L2
    (2, 1): (0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0),          # V2/2.5 L3
}
_MPEG_SAMPLE_RATES: dict[int, tuple[int, int, int, int]] = {
    3: (44100, 48000, 32000, 0),  # MPEG 1
    2: (22050, 24000, 16000, 0),  # MPEG 2
    0: (11025, 12000, 8000, 0),   # MPEG 2.5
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


@dataclass(frozen=True)
class AudioChunk:
    """Self-contained playable audio slice with exact timeline offset for long-podcast STT."""

    index: int
    total: int
    audio_bytes: bytes
    offset_ms: int
    duration_ms: int
    filename: str
    content_type: str


def _parse_mpeg_frame_header(data: bytes, pos: int) -> tuple[int, float] | None:
    """Parse a 4-byte MPEG audio frame header at `pos`, returning `(frame_bytes, duration_sec)`."""
    if pos + 4 > len(data):
        return None
    b0, b1, b2 = data[pos], data[pos + 1], data[pos + 2]
    if b0 != 0xFF or (b1 & 0xE0) != 0xE0:
        return None
    version_bits = (b1 >> 3) & 0x03
    layer_bits = (b1 >> 1) & 0x03
    bitrate_idx = (b2 >> 4) & 0x0F
    sr_idx = (b2 >> 2) & 0x03
    padding = (b2 >> 1) & 0x01
    if version_bits == 1 or layer_bits == 0 or bitrate_idx in {0, 15} or sr_idx == 3:
        return None

    sample_rate = _MPEG_SAMPLE_RATES[version_bits][sr_idx]
    bitrate_group = 3 if version_bits == 3 else 2
    bitrate_kbps = _MPEG_BITRATES_KBPS[(bitrate_group, layer_bits)][bitrate_idx]
    if sample_rate <= 0 or bitrate_kbps <= 0:
        return None
    bitrate_bps = bitrate_kbps * 1000

    if layer_bits == 3:  # Layer I
        samples = 384
        frame_len = (12 * bitrate_bps // sample_rate + padding) * 4
    elif layer_bits == 2:  # Layer II
        samples = 1152
        frame_len = 144 * bitrate_bps // sample_rate + padding
    else:  # Layer III (MP3)
        samples = 1152 if version_bits == 3 else 576
        coeff = 144 if version_bits == 3 else 72
        frame_len = coeff * bitrate_bps // sample_rate + padding

    if frame_len < 4 or pos + frame_len > len(data):
        return None
    return frame_len, samples / float(sample_rate)


def _strip_id3_bounds(data: bytes) -> tuple[int, int]:
    """Return `(start, end)` byte offsets excluding leading ID3v2 and trailing ID3v1 tags."""
    start = 0
    end = len(data)
    if end >= 10 and data[:3] == b"ID3":
        flags = data[5]
        tag_size = (
            ((data[6] & 0x7F) << 21)
            | ((data[7] & 0x7F) << 14)
            | ((data[8] & 0x7F) << 7)
            | (data[9] & 0x7F)
        )
        footer = 10 if (flags & 0x10) else 0
        start = min(end, 10 + tag_size + footer)
    if end - start >= 128 and data[end - 128 : end - 125] == b"TAG":
        end -= 128
    return start, end


def split_mp3_frames(
    data: bytes,
    *,
    max_chunk_bytes: int = MAX_STT_CHUNK_BYTES,
    max_chunk_duration_seconds: float = MAX_STT_CHUNK_DURATION_SECONDS,
    filename: str = "episode.mp3",
    content_type: str = "audio/mpeg",
) -> list[AudioChunk] | None:
    """Split a valid MP3 bitstream on exact MPEG frame boundaries with exact millisecond offsets.

    Returns `None` if `data` is not a valid MPEG audio stream.
    """
    start, end = _strip_id3_bounds(data)
    audio_slice = data[start:end]
    if len(audio_slice) < 8:
        return None

    # Locate the first synchronized frame (verifying the next frame header when available).
    pos = 0
    limit = min(len(audio_slice) - 4, 4096)
    first_pos: int | None = None
    while pos <= limit:
        parsed = _parse_mpeg_frame_header(audio_slice, pos)
        if parsed is not None:
            frame_len, _ = parsed
            nxt = pos + frame_len
            if nxt == len(audio_slice) or _parse_mpeg_frame_header(audio_slice, nxt) is not None:
                first_pos = pos
                break
        pos += 1
    if first_pos is None:
        return None

    frames: list[tuple[int, int, float]] = []
    cursor = first_pos
    while cursor + 4 <= len(audio_slice):
        parsed = _parse_mpeg_frame_header(audio_slice, cursor)
        if parsed is None:
            break
        frame_len, dur_sec = parsed
        frame_end = cursor + frame_len
        # Skip VBR Xing/Info/VBRI metadata-only leading frame so timeline starts at real audio.
        if not frames and (
            b"Xing" in audio_slice[cursor:frame_end][:64]
            or b"Info" in audio_slice[cursor:frame_end][:64]
            or b"VBRI" in audio_slice[cursor:frame_end][:64]
        ):
            cursor = frame_end
            continue
        frames.append((cursor, frame_end, dur_sec))
        cursor = frame_end

    if not frames:
        return None

    total_duration = sum(f[2] for f in frames)
    if len(data) <= max_chunk_bytes and total_duration <= max_chunk_duration_seconds:
        return [
            AudioChunk(
                index=0,
                total=1,
                audio_bytes=data,
                offset_ms=0,
                duration_ms=max(0, int(round(total_duration * 1000))),
                filename=filename,
                content_type=content_type,
            )
        ]

    raw_chunks: list[tuple[bytes, float, float]] = []
    chunk_start = frames[0][0]
    chunk_end = frames[0][0]
    chunk_dur = 0.0
    chunk_offset_sec = 0.0
    elapsed_sec = 0.0

    for f_start, f_end, f_dur in frames:
        next_bytes = f_end - chunk_start
        next_dur = chunk_dur + f_dur
        if chunk_end > chunk_start and (
            next_bytes > max_chunk_bytes or next_dur > max_chunk_duration_seconds
        ):
            raw_chunks.append((audio_slice[chunk_start:chunk_end], chunk_offset_sec, chunk_dur))
            chunk_start = f_start
            chunk_offset_sec = elapsed_sec
            chunk_dur = 0.0
        chunk_end = f_end
        chunk_dur += f_dur
        elapsed_sec += f_dur

    if chunk_end > chunk_start:
        raw_chunks.append((audio_slice[chunk_start:chunk_end], chunk_offset_sec, chunk_dur))

    base, ext = os.path.splitext(filename)
    ext = ext or ".mp3"
    total = len(raw_chunks)
    return [
        AudioChunk(
            index=idx,
            total=total,
            audio_bytes=chunk_bytes,
            offset_ms=max(0, int(round(offset_sec * 1000))),
            duration_ms=max(0, int(round(dur_sec * 1000))),
            filename=f"{base}_part{idx + 1}{ext}" if total > 1 else filename,
            content_type=content_type,
        )
        for idx, (chunk_bytes, offset_sec, dur_sec) in enumerate(raw_chunks)
    ]


def split_wav_pcm(
    data: bytes,
    *,
    max_chunk_bytes: int = MAX_STT_CHUNK_BYTES,
    max_chunk_duration_seconds: float = MAX_STT_CHUNK_DURATION_SECONDS,
    filename: str = "episode.wav",
    content_type: str = "audio/wav",
) -> list[AudioChunk] | None:
    """Split a PCM WAV payload on exact sample-frame boundaries with exact millisecond offsets."""
    if len(data) < 44 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        return None
    try:
        with wave.open(io.BytesIO(data), "rb") as reader:
            params = reader.getparams()
            framerate = params.framerate
            frame_width = max(1, params.nchannels * params.sampwidth)
            total_frames = params.nframes
            if framerate <= 0 or total_frames <= 0:
                return None
            total_duration = total_frames / float(framerate)
            if len(data) <= max_chunk_bytes and total_duration <= max_chunk_duration_seconds:
                return [
                    AudioChunk(
                        index=0,
                        total=1,
                        audio_bytes=data,
                        offset_ms=0,
                        duration_ms=max(0, int(round(total_duration * 1000))),
                        filename=filename,
                        content_type=content_type,
                    )
                ]

            max_frames_by_bytes = max(1, (max_chunk_bytes - 44) // frame_width)
            max_frames_by_dur = max(1, int(max_chunk_duration_seconds * framerate))
            frames_per_chunk = min(max_frames_by_bytes, max_frames_by_dur)

            raw_chunks: list[tuple[bytes, int, int]] = []
            offset_frames = 0
            while offset_frames < total_frames:
                take = min(frames_per_chunk, total_frames - offset_frames)
                pcm = reader.readframes(take)
                if not pcm:
                    break
                buf = io.BytesIO()
                with wave.open(buf, "wb") as writer:
                    writer.setnchannels(params.nchannels)
                    writer.setsampwidth(params.sampwidth)
                    writer.setframerate(framerate)
                    writer.writeframes(pcm)
                offset_ms = max(0, int(round((offset_frames / float(framerate)) * 1000)))
                dur_ms = max(0, int(round((take / float(framerate)) * 1000)))
                raw_chunks.append((buf.getvalue(), offset_ms, dur_ms))
                offset_frames += take
    except (wave.Error, EOFError, ValueError):
        return None

    if not raw_chunks:
        return None
    base, ext = os.path.splitext(filename)
    ext = ext or ".wav"
    total = len(raw_chunks)
    return [
        AudioChunk(
            index=idx,
            total=total,
            audio_bytes=chunk_bytes,
            offset_ms=offset_ms,
            duration_ms=dur_ms,
            filename=f"{base}_part{idx + 1}{ext}" if total > 1 else filename,
            content_type=content_type,
        )
        for idx, (chunk_bytes, offset_ms, dur_ms) in enumerate(raw_chunks)
    ]


def plan_audio_chunks(
    data: bytes,
    *,
    filename: str = "episode.mp3",
    content_type: str = "audio/mpeg",
    max_single_file_bytes: int = MAX_STT_AUDIO_BYTES,
    max_chunk_bytes: int = MAX_STT_CHUNK_BYTES,
    max_chunk_duration_seconds: float = MAX_STT_CHUNK_DURATION_SECONDS,
) -> list[AudioChunk]:
    """Plan single or frame-accurate multi-chunk STT payloads for short and 1-3h long podcasts."""
    ct_lower = (content_type or "").split(";", 1)[0].strip().lower()
    ext_lower = os.path.splitext(filename)[1].lower()

    if ct_lower in {"audio/mpeg", "audio/mp3"} or ext_lower == ".mp3" or data[:3] == b"ID3":
        mp3_chunks = split_mp3_frames(
            data,
            max_chunk_bytes=max_chunk_bytes,
            max_chunk_duration_seconds=max_chunk_duration_seconds,
            filename=filename,
            content_type=content_type,
        )
        if mp3_chunks is not None:
            return mp3_chunks

    if ct_lower in {"audio/wav", "audio/x-wav"} or ext_lower == ".wav" or data[:4] == b"RIFF":
        wav_chunks = split_wav_pcm(
            data,
            max_chunk_bytes=max_chunk_bytes,
            max_chunk_duration_seconds=max_chunk_duration_seconds,
            filename=filename,
            content_type=content_type,
        )
        if wav_chunks is not None:
            return wav_chunks

    if len(data) > max_single_file_bytes:
        raise FishSTTError(
            status_code=413,
            error_code="request_too_large",
            message=f"Audio exceeds the {max_single_file_bytes // (1024 * 1024)} MiB single-file limit.",
        )

    return [
        AudioChunk(
            index=0,
            total=1,
            audio_bytes=data,
            offset_ms=0,
            duration_ms=0,
            filename=filename,
            content_type=content_type,
        )
    ]


def stitch_chunk_results(
    chunks: Sequence[AudioChunk],
    results: Sequence[dict],
) -> dict:
    """Stitch multi-chunk STT results into one continuous, monotonic timeline with speakers."""
    if len(chunks) == 1 and len(results) == 1:
        return results[0]

    stitched_segments: list[dict] = []
    text_parts: list[str] = []
    language: str | None = None
    provider = "vercel_ai_gateway"
    model = FishAudioSTTService.VERCEL_MODEL_ID
    routed_via = "cloudflare_ai_gateway"
    fallback_offset_ms = 0
    prev_start_ms = 0
    total_duration_seconds = 0.0

    for chunk, res in zip(chunks, results, strict=True):
        if not language and res.get("language"):
            language = res["language"]
        if res.get("provider"):
            provider = str(res["provider"])
        if res.get("model"):
            model = str(res["model"])
        if res.get("routed_via"):
            routed_via = str(res["routed_via"])

        offset_ms = chunk.offset_ms if (chunk.offset_ms > 0 or chunk.index == 0) else fallback_offset_ms
        raw_chunk_dur = res.get("duration_seconds")
        chunk_dur_ms = (
            chunk.duration_ms
            if chunk.duration_ms > 0
            else (int(round(float(raw_chunk_dur) * 1000)) if isinstance(raw_chunk_dur, (int, float)) else 0)
        )

        chunk_segments = res.get("segments") or []
        if chunk_segments:
            for seg in chunk_segments:
                seg_text = str(seg.get("text", "")).strip()
                if not seg_text:
                    continue
                shifted_start = max(prev_start_ms, offset_ms + max(0, int(seg.get("start_ms", 0))))
                raw_end = offset_ms + max(0, int(seg.get("end_ms", seg.get("start_ms", 0))))
                shifted_end = max(shifted_start, raw_end)
                stitched_segments.append(
                    {
                        "start_ms": shifted_start,
                        "end_ms": shifted_end,
                        "text": seg_text,
                        "speaker": seg.get("speaker"),
                    }
                )
                prev_start_ms = shifted_start
        else:
            chunk_text = str(res.get("text", "")).strip()
            if chunk_text:
                shifted_start = max(prev_start_ms, offset_ms)
                shifted_end = max(shifted_start, offset_ms + chunk_dur_ms)
                stitched_segments.append(
                    {
                        "start_ms": shifted_start,
                        "end_ms": shifted_end,
                        "text": chunk_text,
                        "speaker": None,
                    }
                )
                prev_start_ms = shifted_start

        chunk_full_text = str(res.get("text", "")).strip()
        if chunk_full_text:
            text_parts.append(chunk_full_text)

        fallback_offset_ms = max(fallback_offset_ms, offset_ms + chunk_dur_ms)
        total_duration_seconds = max(total_duration_seconds, (offset_ms + chunk_dur_ms) / 1000.0)

    if stitched_segments:
        total_duration_seconds = max(total_duration_seconds, stitched_segments[-1]["end_ms"] / 1000.0)

    combined_text = " ".join(text_parts).strip()
    if not combined_text and stitched_segments:
        combined_text = " ".join(seg["text"] for seg in stitched_segments).strip()

    return {
        "provider": provider,
        "model": model,
        "routed_via": routed_via,
        "text": combined_text,
        "language": language,
        "duration_seconds": round(total_duration_seconds, 3) if total_duration_seconds > 0 else None,
        "chunk_count": len(chunks),
        "segments": stitched_segments,
    }


class FishAudioSTTService:
    """Speech-to-Text (ASR) fallback using Fish Audio `transcribe-2-pro` routed through
    Cloudflare AI Gateway:

    - Primary route: `custom-vercel-ai-gateway/v4/ai/transcription-model` with
      `ai-model-id: fish-audio/transcribe-2-pro` (Vercel AI Gateway promo $0 unit cost via CF AIG BYOK).
    - Explicit opt-in paid fallback: direct `custom-fish-audio/v1/asr` (`fish_audio:transcribe-2-pro`)
      when `use_direct_fish_fallback=True` or `allow_paid_fallback=True` on Vercel route failure.

    Supports frame-accurate chunking & timeline stitching for long (1-3 hour) podcasts.
    """

    MODEL_ID = "transcribe-2-pro"
    VERCEL_MODEL_ID = "fish-audio/transcribe-2-pro"
    MAX_AUDIO_BYTES = MAX_STT_AUDIO_BYTES
    MAX_LONG_AUDIO_BYTES = MAX_LONG_STT_AUDIO_BYTES
    MAX_CHUNK_BYTES = MAX_STT_CHUNK_BYTES
    MAX_CHUNK_DURATION_SECONDS = MAX_STT_CHUNK_DURATION_SECONDS
    HEARTBEAT_INTERVAL_SECONDS = 5.0

    def __init__(self, *, resolve_dns: bool = False) -> None:
        self.cf_account_id = os.getenv("CF_ACCOUNT_ID", "").strip()
        self.cf_aig_gateway_id = os.getenv("CF_AIG_GATEWAY_ID", "").strip()
        self.cf_aig_token = os.getenv("CF_AIG_TOKEN", "").strip()
        self.cf_aig_byok_alias = os.getenv("CF_AIG_BYOK_ALIAS", "default").strip()
        self.vercel_provider_slug = os.getenv("CF_AIG_VERCEL_PROVIDER", "custom-vercel-ai-gateway").strip()
        self.fish_provider_slug = os.getenv("CF_AIG_FISH_PROVIDER", "custom-fish-audio").strip()
        self.resolve_dns = resolve_dns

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
        if cleaned in _LANGUAGE_NAME_TO_CODE:
            return _LANGUAGE_NAME_TO_CODE[cleaned]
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
            key = trimmed.lower()
            mapped = _RESPONSE_LANGUAGE_SCRIPT_OVERRIDES.get(key) or _LANGUAGE_NAME_TO_CODE.get(key)
            return mapped or trimmed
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

    @staticmethod
    def _estimate_audio_seconds(audio_bytes: bytes) -> int:
        # Conservative 128 kbps (~16 KB/sec) estimate clamped to [1, 7200] seconds
        return max(1, min(7200, (len(audio_bytes) + 15_999) // 16_000))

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
        concurrency_pool: SharedConcurrencyPool | None = None,
        interactive: bool = False,
        pool_timeout: float = 15.0,
    ) -> httpx.Response:
        for attempt in range(max_retries + 1):
            slot_ctx = (
                concurrency_pool.acquire(interactive=interactive, timeout=pool_timeout)
                if concurrency_pool is not None
                else nullcontext()
            )
            try:
                with slot_ctx:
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
        est_seconds = self._estimate_audio_seconds(audio_bytes)
        policy = assert_billing_allowed(
            "vercel_ai_gateway:fish-audio/transcribe-2-pro",
            allow_paid_fallback=allow_paid_fallback,
            estimated_cost_usd=_estimate_sku_cost_usd(
                "vercel_ai_gateway:fish-audio/transcribe-2-pro", est_seconds
            ),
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
        est_seconds = self._estimate_audio_seconds(audio_bytes)
        policy = assert_billing_allowed(
            "fish_audio:transcribe-2-pro",
            allow_paid_fallback=allow_paid_fallback,
            estimated_cost_usd=_estimate_sku_cost_usd("fish_audio:transcribe-2-pro", est_seconds),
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

        resp = self._post_stt_with_retry(
            self.asr_endpoint(),
            headers=self.asr_headers(),
            files={"audio": (filename, audio_bytes, content_type)},
            data=data,
            timeout=STT_UPSTREAM_TIMEOUT,
            max_retries=min(policy.max_retries, 2),
            concurrency_pool=FISH_SHARED_CONCURRENCY_POOL,
            interactive=False,
            pool_timeout=15.0,
        )
        return self._format_result(
            resp.json(),
            provider="fish_audio",
            model=self.MODEL_ID,
        )

    def _transcribe_single_chunk_bytes(
        self,
        audio_bytes: bytes,
        *,
        filename: str,
        content_type: str,
        language: str | None,
        verbatim: bool,
        keyterms: Sequence[str] | None,
        allow_paid_fallback: bool,
        budget_cap_usd: float | None,
        use_direct_fish_fallback: bool,
    ) -> dict:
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
        except PaidFallbackNotApprovedError:
            raise
        except Exception as exc:
            if (
                not allow_paid_fallback
                or (isinstance(exc, FishSTTError) and exc.status_code in {400, 413, 415})
            ):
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

    def plan_chunks(
        self,
        audio_bytes: bytes,
        *,
        filename: str = "episode.mp3",
        content_type: str = "audio/mpeg",
    ) -> list[AudioChunk]:
        """Validate non-empty audio and split long podcasts into frame-accurate chunks."""
        if not audio_bytes:
            raise FishSTTError(
                status_code=400,
                error_code="audio_too_short",
                message="Audio payload is empty.",
            )
        return plan_audio_chunks(
            audio_bytes,
            filename=filename,
            content_type=content_type,
            max_single_file_bytes=self.MAX_AUDIO_BYTES,
            max_chunk_bytes=self.MAX_CHUNK_BYTES,
            max_chunk_duration_seconds=self.MAX_CHUNK_DURATION_SECONDS,
        )

    def transcribe_chunk(
        self,
        chunk: AudioChunk,
        *,
        language: str | None = None,
        verbatim: bool = False,
        keyterms: Sequence[str] | None = None,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
        use_direct_fish_fallback: bool = False,
    ) -> dict:
        """Transcribe one planned audio chunk through the approved commercial route."""
        if not self.is_configured:
            raise RuntimeError(
                "Cloudflare AI Gateway (CF_ACCOUNT_ID / CF_AIG_GATEWAY_ID / CF_AIG_TOKEN) is not configured for Fish Audio STT."
            )
        return self._transcribe_single_chunk_bytes(
            chunk.audio_bytes,
            filename=chunk.filename,
            content_type=chunk.content_type,
            language=language,
            verbatim=verbatim,
            keyterms=keyterms,
            allow_paid_fallback=allow_paid_fallback,
            budget_cap_usd=budget_cap_usd,
            use_direct_fish_fallback=use_direct_fish_fallback,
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
        chunks = self.plan_chunks(audio_bytes, filename=filename, content_type=content_type)
        chunk_results = [
            self.transcribe_chunk(
                chunk,
                language=language,
                verbatim=verbatim,
                keyterms=keyterms,
                allow_paid_fallback=allow_paid_fallback,
                budget_cap_usd=budget_cap_usd,
                use_direct_fish_fallback=use_direct_fish_fallback,
            )
            for chunk in chunks
        ]
        return stitch_chunk_results(chunks, chunk_results)

    def download_audio_url(
        self,
        audio_url: str,
        *,
        max_bytes: int | None = None,
    ) -> tuple[bytes, str, str]:
        """SSRF-guarded stream download enforcing byte cap and validating every redirect hop."""
        override_cap = getattr(self, "_download_cap_override", None)
        if max_bytes is not None:
            effective_max = max_bytes
        elif override_cap is not None and self.MAX_AUDIO_BYTES == MAX_STT_AUDIO_BYTES:
            effective_max = override_cap
        else:
            effective_max = self.MAX_AUDIO_BYTES
        limit_mib = max(1, effective_max // (1024 * 1024))
        try:
            current_url = assert_safe_public_url(audio_url, resolve_dns=self.resolve_dns)
        except UnsafeURLError as exc:
            raise FishSTTError(
                status_code=400,
                error_code="unsafe_audio_url",
                message=f"Blocked unsafe audio URL: {exc}",
            ) from exc

        try:
            for hop in range(MAX_STT_REDIRECT_HOPS + 1):
                with httpx.stream(
                    "GET",
                    current_url,
                    follow_redirects=False,
                    timeout=STT_DOWNLOAD_TIMEOUT,
                ) as resp:
                    status_code = getattr(resp, "status_code", 200)
                    headers = getattr(resp, "headers", None) or {}
                    location = headers.get("location") if hasattr(headers, "get") else None
                    if status_code in {301, 302, 303, 307, 308} and location:
                        if hop >= MAX_STT_REDIRECT_HOPS:
                            raise FishSTTError(
                                status_code=400,
                                error_code="invalid_audio",
                                message="Too many redirects while downloading episode audio.",
                            )
                        try:
                            current_url = assert_safe_public_url(
                                urljoin(current_url, str(location)),
                                resolve_dns=self.resolve_dns,
                            )
                        except UnsafeURLError as exc:
                            raise FishSTTError(
                                status_code=400,
                                error_code="unsafe_audio_url",
                                message=f"Blocked unsafe audio redirect target: {exc}",
                            ) from exc
                        continue

                    if status_code >= 400:
                        if status_code == 413:
                            raise FishSTTError(
                                status_code=413,
                                error_code="request_too_large",
                                message=f"Remote audio file exceeds the {limit_mib} MiB limit.",
                            )
                        error_code = "invalid_audio" if status_code in {400, 404, 410, 415} else "upstream_error"
                        raise FishSTTError(
                            status_code=400 if error_code == "invalid_audio" else 502,
                            error_code=error_code,
                            message=f"Could not download episode audio (HTTP {status_code}).",
                        )

                    content_length_raw = headers.get("content-length") if hasattr(headers, "get") else None
                    if content_length_raw:
                        try:
                            if int(str(content_length_raw).strip()) > effective_max:
                                raise FishSTTError(
                                    status_code=413,
                                    error_code="request_too_large",
                                    message=f"Episode audio exceeds the {limit_mib} MiB single-file limit.",
                                )
                        except ValueError:
                            pass

                    buf = bytearray()
                    for chunk in resp.iter_bytes():
                        if not chunk:
                            continue
                        buf.extend(chunk)
                        if len(buf) > effective_max:
                            raise FishSTTError(
                                status_code=413,
                                error_code="request_too_large",
                                message=f"Episode audio exceeds the {limit_mib} MiB single-file limit.",
                            )

                    if not buf:
                        raise FishSTTError(
                            status_code=400,
                            error_code="audio_too_short",
                            message="Downloaded audio stream was empty.",
                        )

                    raw_ct = str(headers.get("content-type", "audio/mpeg")).split(";")[0].strip().lower()
                    content_type = raw_ct or "audio/mpeg"
                    parsed_path = urlparse(current_url).path
                    basename = os.path.basename(parsed_path)
                    if basename and "." in basename and len(basename) <= 120:
                        filename = basename
                    else:
                        ext = _AUDIO_CONTENT_TYPE_EXT.get(content_type, ".mp3")
                        filename = f"audio_source{ext}"

                    return bytes(buf), content_type, filename
            raise FishSTTError(
                status_code=400,
                error_code="invalid_audio",
                message="Too many redirects while downloading episode audio.",
            )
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
        """Download lawful public audio URL (up to 200 MiB for chunked long podcasts) and transcribe."""
        prev_override = getattr(self, "_download_cap_override", None)
        self._download_cap_override = self.MAX_LONG_AUDIO_BYTES
        try:
            audio_bytes, content_type, filename = self.download_audio_url(audio_url)
        finally:
            self._download_cap_override = prev_override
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

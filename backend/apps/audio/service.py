import base64
import hashlib
import hmac
import json
import re
import threading
import time
from collections.abc import Sequence
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from decimal import Decimal
from typing import Any, Protocol
from uuid import UUID

from django.conf import settings
from django.db import connection, transaction
from django.db.models import Q, Sum, TextField
from django.db.models.functions import Cast
from django.utils import timezone

from apps.accounts.membership import has_pro_membership
from apps.accounts.models import UserProfile
from apps.audio.models import (
    AnnotationNote,
    AudioPlaybackQueueItem,
    AudioQuotaLedger,
    AudioSegment,
    AudioTrack,
    Highlight,
)
from apps.audio.tts_providers import (
    build_voice_preview_url,
    is_cantonese_voice,
    is_retired_voice_id,
    normalize_voice_language,
)
from apps.extraction.locators import LOCATOR_ANY_RE as LOCATOR_ID_RE
from apps.extraction.locators import LOCATOR_TRANSCRIPT_RE
from apps.extraction.markdown_content import CONTENT_FORMAT_MARKDOWN_V1
from apps.extraction.models import TranscriptDocument
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.reading import apply_reading_change
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    assert_can_read_article,
    content_store,
    is_failed_fetch,
)
from apps.sync.models import SyncChangeLog
from apps.sync.service import (
    append_direct_progress,
    append_highlight_change,
    lock_change_stream,
    reading_projection,
)

NON_SPOKEN_BLOCK_TYPES = frozenset({"cover", "video", "image", "divider"})

FREE_TTS_CHAR_LIMIT = 50_000
PRO_TTS_CHAR_LIMIT = 500_000
DEFAULT_MAX_CHARS_PER_SEGMENT = 1200
SIGNED_URL_TTL_SECONDS = 900

AUDIO_FORMAT_EXTENSIONS = {
    "aac": "m4a",
    "mp3": "mp3",
    "opus": "opus",
}


class AudioValidationError(ValueError):
    """Raised when locator_id, offsets, or request parameters are invalid."""


class AudioNotFoundError(LookupError):
    """Raised when a resource does not exist or is outside the user's tenant boundary."""


class AudioQuotaExceededError(Exception):
    """Raised when a user's billing-period TTS character quota would be exceeded."""

    def __init__(self, snapshot: dict[str, Any], message: str = "TTS quota exceeded.") -> None:
        super().__init__(message)
        self.snapshot = snapshot
        self.message = message


class TTSSynthesisError(RuntimeError):
    """Raised by a TTSProvider when synthesis fails for a segment."""

    def __init__(self, error_code: str, message: str) -> None:
        super().__init__(message)
        self.error_code = error_code
        self.message = message


@dataclass(frozen=True)
class TTSVoiceInfo:
    voice_id: str
    display_name: str
    language: str
    provider_name: str
    supports_word_timestamps: bool = True
    preview_url: str | None = None


@dataclass(frozen=True)
class TTSSynthesisBlock:
    locator_id: str
    text: str


@dataclass(frozen=True)
class TTSSynthesisResult:
    audio_bytes: bytes
    audio_format: str
    duration_ms: int
    char_count: int
    timestamp_cues: list[dict[str, Any]]
    estimated_cost_usd: Decimal
    provider_name: str
    provider_version: str
    latency_ms: int


class TTSProvider(Protocol):
    """Narrow pluggable TTS provider interface (FR-007, Constitution-compliant)."""

    provider_name: str
    provider_version: str
    supports_word_timestamps: bool

    def list_voices(self, language: str | None = None) -> list[TTSVoiceInfo]: ...

    def synthesize_segment(
        self,
        *,
        blocks: list[TTSSynthesisBlock],
        language: str,
        voice_id: str,
        audio_format: str = "aac",
    ) -> TTSSynthesisResult: ...


class DeterministicMockTTSProvider:
    """Offline/local deterministic TTS provider with exact locator_id <-> ms alignment."""

    provider_name = "deterministic_tts"
    provider_version = "v1"
    supports_word_timestamps = True
    cost_per_1k_chars = Decimal("0.015000")

    _VOICES: tuple[TTSVoiceInfo, ...] = (
        TTSVoiceInfo(
            voice_id="voice_en_01",
            display_name="Aria (English)",
            language="en",
            provider_name="deterministic_tts",
            supports_word_timestamps=True,
            preview_url=build_voice_preview_url("edge_en_aria"),
        ),
        TTSVoiceInfo(
            voice_id="voice_en_02",
            display_name="Orion (English)",
            language="en",
            provider_name="deterministic_tts",
            supports_word_timestamps=True,
            preview_url=build_voice_preview_url("edge_en_guy"),
        ),
        TTSVoiceInfo(
            voice_id="voice_zh_01",
            display_name="Xiaoxiao (Simplified Chinese)",
            language="zh-Hans",
            provider_name="deterministic_tts",
            supports_word_timestamps=True,
            preview_url=build_voice_preview_url("edge_zh_xiaoxiao"),
        ),
        TTSVoiceInfo(
            voice_id="voice_zh_02",
            display_name="Yunxi (Simplified Chinese)",
            language="zh-Hans",
            provider_name="deterministic_tts",
            supports_word_timestamps=True,
            preview_url=build_voice_preview_url("edge_zh_yunxi"),
        ),
        TTSVoiceInfo(
            voice_id="voice_ja_01",
            display_name="Nanami (Japanese)",
            language="ja",
            provider_name="deterministic_tts",
            supports_word_timestamps=True,
            preview_url=build_voice_preview_url("edge_ja_nanami"),
        ),
    )

    def list_voices(self, language: str | None = None) -> list[TTSVoiceInfo]:
        if not language:
            return list(self._VOICES)
        lang_base = normalize_voice_language(language)
        if lang_base == "yue":
            return []
        return [
            v
            for v in self._VOICES
            if normalize_voice_language(v.language) == lang_base
        ]

    def synthesize_segment(
        self,
        *,
        blocks: list[TTSSynthesisBlock],
        language: str,
        voice_id: str,
        audio_format: str = "aac",
    ) -> TTSSynthesisResult:
        started = time.monotonic()
        cues: list[dict[str, Any]] = []
        cursor_ms = 0
        total_chars = 0

        for block in blocks:
            clean_text = block.text.strip()
            char_len = max(len(clean_text), 1)
            total_chars += len(clean_text)
            # ~65ms per character (approx 15 chars/sec spoken audio), minimum 400ms per block
            block_duration_ms = max(400, char_len * 65)
            cues.append(
                {
                    "locator_id": block.locator_id,
                    "start_ms": cursor_ms,
                    "end_ms": cursor_ms + block_duration_ms,
                }
            )
            cursor_ms += block_duration_ms

        digest = hashlib.sha256(
            f"{language}:{voice_id}:{audio_format}:{','.join(b.locator_id for b in blocks)}".encode()
        ).digest()
        audio_bytes = b"RPOD_AUDIO_" + digest
        cost = (Decimal(total_chars) / Decimal(1000)) * self.cost_per_1k_chars
        latency_ms = max(1, int((time.monotonic() - started) * 1000))
        return TTSSynthesisResult(
            audio_bytes=audio_bytes,
            audio_format=audio_format,
            duration_ms=cursor_ms,
            char_count=total_chars,
            timestamp_cues=cues,
            estimated_cost_usd=cost.quantize(Decimal("0.000001")),
            provider_name=self.provider_name,
            provider_version=self.provider_version,
            latency_ms=latency_ms,
        )


_active_tts_provider: TTSProvider = DeterministicMockTTSProvider()


def get_tts_provider() -> TTSProvider:
    return _active_tts_provider


def set_tts_provider(provider: TTSProvider) -> None:
    global _active_tts_provider
    _active_tts_provider = provider


def build_r2_audio_key(
    *,
    track_id: UUID | str,
    segment_index: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
    audio_format: str = "aac",
) -> str:
    """Generate strict Zone A vs. Zone C Cloudflare R2 audio object keys."""
    ext = AUDIO_FORMAT_EXTENSIONS.get(audio_format, "m4a")
    if visibility_zone == AudioTrack.VisibilityZone.PUBLIC:
        return f"public-audio/{track_id}/{segment_index}.{ext}"
    if visibility_zone == AudioTrack.VisibilityZone.PRIVATE:
        if not owner_user_id:
            raise TenantIsolationError("Zone C private audio requires owner_user_id")
        return f"private/{owner_user_id}/audio/{track_id}/{segment_index}.{ext}"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


class AudioBinaryStore:
    """Cloudflare R2 binary audio store with in-memory fallback for local/offline tests."""

    def __init__(self) -> None:
        self._memory: dict[str, bytes] = {}
        self._client_lock = threading.Lock()
        self._cached_client: Any = None
        self._cached_client_key: tuple[str, str, str] | None = None

    def _r2_enabled(self) -> bool:
        return bool(
            settings.CLOUDFLARE_R2_ENDPOINT
            and settings.CLOUDFLARE_R2_ACCESS_KEY_ID
            and settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        )

    def _client(self) -> Any:
        key = (
            str(settings.CLOUDFLARE_R2_ENDPOINT or ""),
            str(settings.CLOUDFLARE_R2_ACCESS_KEY_ID or ""),
            str(settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY or ""),
        )
        if self._cached_client is not None and self._cached_client_key == key:
            return self._cached_client
        with self._client_lock:
            if self._cached_client is not None and self._cached_client_key == key:
                return self._cached_client
            import boto3
            from botocore.config import Config

            self._cached_client = boto3.client(
                "s3",
                endpoint_url=key[0],
                aws_access_key_id=key[1],
                aws_secret_access_key=key[2],
                region_name="auto",
                config=Config(
                    connect_timeout=5,
                    read_timeout=30,
                    max_pool_connections=32,
                ),
            )
            self._cached_client_key = key
            return self._cached_client

    def put_bytes(self, key: str, data: bytes, content_type: str = "audio/mp4") -> None:
        if self._r2_enabled():
            self._client().put_object(
                Bucket=settings.CLOUDFLARE_R2_BUCKET,
                Key=key,
                Body=data,
                ContentType=content_type,
            )
            return
        self._memory[key] = data

    def get_bytes(self, key: str) -> bytes | None:
        if self._r2_enabled():
            from botocore.exceptions import ClientError

            try:
                resp = self._client().get_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
                return resp["Body"].read()
            except ClientError as exc:
                code = exc.response.get("Error", {}).get("Code", "")
                if code in {"NoSuchKey", "404"}:
                    return None
                raise
        return self._memory.get(key)

    def delete_object(self, key: str) -> None:
        if self._r2_enabled():
            self._client().delete_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
            return
        self._memory.pop(key, None)

    def generate_signed_url(
        self,
        key: str,
        *,
        user_id: UUID | str,
        ttl_seconds: int = SIGNED_URL_TTL_SECONDS,
    ) -> tuple[str, datetime]:
        expires_at = timezone.now() + timedelta(seconds=ttl_seconds)
        if self._r2_enabled():
            url = self._client().generate_presigned_url(
                "get_object",
                Params={"Bucket": settings.CLOUDFLARE_R2_BUCKET, "Key": key},
                ExpiresIn=ttl_seconds,
            )
            return url, expires_at
        exp_ts = int(expires_at.timestamp())
        sig = hmac.new(
            settings.SECRET_KEY.encode("utf-8"),
            f"{key}:{user_id}:{exp_ts}".encode(),
            hashlib.sha256,
        ).hexdigest()[:24]
        return f"https://r2.readerpod.local/{key}?uid={user_id}&exp={exp_ts}&sig={sig}", expires_at

    def list_local_prefix(self, prefix: str) -> list[str]:
        if self._r2_enabled():
            return []
        return sorted(k for k in self._memory if k.startswith(prefix))

    def delete_local_prefix(self, prefix: str) -> int:
        if self._r2_enabled():
            return 0
        keys = [k for k in self._memory if k.startswith(prefix)]
        for key in keys:
            self._memory.pop(key, None)
        return len(keys)

    def clear_memory(self) -> None:
        self._memory.clear()


audio_store = AudioBinaryStore()


def _current_billing_period(now: datetime | None = None) -> tuple[str, datetime]:
    current = now or timezone.now()
    period = current.strftime("%Y-%m")
    if current.month == 12:
        reset_at = datetime(current.year + 1, 1, 1, tzinfo=UTC)
    else:
        reset_at = datetime(current.year, current.month + 1, 1, tzinfo=UTC)
    return period, reset_at


def get_audio_quota_snapshot(user: UserProfile) -> dict[str, Any]:
    period, reset_at = _current_billing_period()
    is_pro = has_pro_membership(user)
    tier = "pro" if is_pro else "free"
    chars_limit = PRO_TTS_CHAR_LIMIT if is_pro else FREE_TTS_CHAR_LIMIT
    chars_used = (
        AudioQuotaLedger.objects.filter(
            user=user, billing_period=period, cache_hit=False
        ).aggregate(total=Sum("char_count"))["total"]
        or 0
    )
    remaining = max(0, chars_limit - int(chars_used))
    return {
        "billing_period": period,
        "tier": tier,
        "chars_used": int(chars_used),
        "chars_limit": chars_limit,
        "remaining_chars": remaining,
        "reset_at": reset_at,
    }


def check_audio_quota(user: UserProfile, required_chars: int) -> dict[str, Any]:
    snapshot = get_audio_quota_snapshot(user)
    if required_chars > 0 and snapshot["chars_used"] + required_chars > snapshot["chars_limit"]:
        raise AudioQuotaExceededError(snapshot)
    return snapshot


def validate_locator_id(locator_id: str) -> str:
    if not LOCATOR_ID_RE.match(locator_id):
        raise AudioValidationError(f"Invalid locator_id format: {locator_id}")
    return locator_id


def load_article_blocks(
    article: CanonicalArticle,
    *,
    user: UserProfile,
    audio_mode: str = "original",
    language: str | None = None,
) -> tuple[list[TTSSynthesisBlock], int | None]:
    """Load canonical spoken blocks (or translated blocks via TranslationArtifact) for an article."""
    assert_can_read_article(
        visibility_zone=article.visibility_zone,
        owner_user_id=article.owner_user_id,
        requesting_user_id=user.id,
    )

    translation_version: int | None = None
    if audio_mode == AudioTrack.AudioMode.TRANSLATED and language:
        # 1) Canonical path (fixes historical R2 key mismatch bug): query permission-scoped
        #    TranslationArtifact and read via ArticleContentRepository (Markdown-first + v1 fallback).
        from apps.translation.models import TranslationArtifact
        from apps.translation.service import resolve_effective_visibility_zone

        effective_zone = resolve_effective_visibility_zone(article)
        owner = user if effective_zone == CanonicalArticle.VisibilityZone.PRIVATE else None
        artifact = (
            TranslationArtifact.objects.filter(
                article=article,
                content_version=article.content_version,
                target_lang=language,
                visibility_zone=effective_zone,
                owner_user=owner,
            )
            .exclude(
                status__in=[
                    TranslationArtifact.Status.FAILED,
                    TranslationArtifact.Status.CANCELLED,
                ]
            )
            .order_by("-updated_at")
            .first()
        )
        if artifact is not None:
            tr_payload = article_content_repo.read_translation_content(
                artifact, requesting_user_id=user.id
            )
            if tr_payload and tr_payload.get("blocks"):
                translation_version = int(tr_payload.get("translation_version", 1))
                translated_blocks = [
                    TTSSynthesisBlock(
                        locator_id=str(blk["locator_id"]),
                        text=str(blk.get("translated_text") or "").strip(),
                    )
                    for blk in tr_payload["blocks"]
                    if blk.get("locator_id")
                    and blk.get("block_type") not in NON_SPOKEN_BLOCK_TYPES
                    and str(blk.get("translated_text") or "").strip()
                ]
                if translated_blocks:
                    return translated_blocks, translation_version

        # 2) Backward-compatible legacy R2 lookup (`translations/.../{lang}.json` with `segments`)
        legacy_translation_key = (
            f"translations/{article.id}/v{article.content_version}/{language}.json"
            if article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
            else f"private/{user.id}/translations/{article.id}/v{article.content_version}/{language}.json"
        )
        translated_payload = content_store.get_json(legacy_translation_key)
        if translated_payload:
            raw_entries = translated_payload.get("blocks") or translated_payload.get("segments") or []
            if raw_entries:
                translation_version = int(translated_payload.get("translation_version", 1))
                blocks = [
                    TTSSynthesisBlock(
                        locator_id=str(entry["locator_id"]),
                        text=str(entry.get("translated_text") or entry.get("text") or "").strip(),
                    )
                    for entry in raw_entries
                    if entry.get("locator_id")
                    and str(entry.get("translated_text") or entry.get("text") or "").strip()
                ]
                if blocks:
                    return blocks, translation_version
        translation_version = 1

    blocks: list[TTSSynthesisBlock] = []
    article_payload = article_content_repo.read_article_content(
        article, requesting_user_id=user.id
    )
    if article_payload and article_payload.get("blocks"):
        for blk in article_payload["blocks"]:
            if blk.get("block_type") in NON_SPOKEN_BLOCK_TYPES:
                continue
            loc = blk.get("locator_id")
            text = str(blk.get("plain_text") or "").strip()
            if loc and text:
                blocks.append(TTSSynthesisBlock(locator_id=str(loc), text=text))

    if not blocks:
        transcript_doc = (
            TranscriptDocument.objects.filter(article=article).order_by("-created_at").first()
        )
        if transcript_doc is not None:
            assert_can_read_article(
                visibility_zone=transcript_doc.visibility_zone,
                owner_user_id=transcript_doc.owner_user_id,
                requesting_user_id=user.id,
            )
            raw_transcript = content_store.get_json(transcript_doc.r2_transcript_key)
            if raw_transcript and raw_transcript.get("segments"):
                for seg in raw_transcript["segments"]:
                    loc = seg.get("locator_id")
                    text = str(seg.get("text") or "").strip()
                    if loc and text:
                        blocks.append(TTSSynthesisBlock(locator_id=str(loc), text=text))

    return blocks, translation_version


def _extract_sidecar_locators(sidecar: dict[str, Any]) -> set[str]:
    locators: set[str] = set()
    for blk in sidecar.get("blocks") or []:
        if not isinstance(blk, dict):
            continue
        loc = blk.get("locator_id")
        if loc:
            locators.add(str(loc))
        legacy_loc = blk.get("legacy_v1_locator_id")
        if legacy_loc:
            locators.add(str(legacy_loc))
    for alias_key, alias_target in (sidecar.get("locator_aliases") or {}).items():
        if alias_key:
            locators.add(str(alias_key))
        if alias_target:
            locators.add(str(alias_target))
    return locators


def _collect_article_block_locators(article: CanonicalArticle, user: UserProfile) -> set[str]:
    valid: set[str] = set()
    state = getattr(article, "access_state", None)
    if state == "metadata_only" or is_failed_fetch(state, getattr(article, "fallback_reason", None)):
        return valid

    prefer_md = bool(getattr(settings, "CONTENT_READ_PREFER_MARKDOWN", True))
    md_key = getattr(article, "r2_markdown_key", "") or ""
    sidecar_key = getattr(article, "r2_sidecar_key", "") or ""
    if (
        prefer_md
        and getattr(article, "content_format", None) == CONTENT_FORMAT_MARKDOWN_V1
        and md_key
        and sidecar_key
    ):
        sidecar = content_store.get_json(sidecar_key)
        if isinstance(sidecar, dict):
            valid.update(_extract_sidecar_locators(sidecar))
            if valid:
                return valid

    payload = article_content_repo.read_article_content(article, requesting_user_id=user.id)
    if payload:
        for blk in payload.get("blocks") or []:
            loc = blk.get("locator_id")
            if loc:
                valid.add(str(loc))
        for alias_key, alias_target in (payload.get("locator_aliases") or {}).items():
            if alias_key:
                valid.add(str(alias_key))
            if alias_target:
                valid.add(str(alias_target))
    return valid


def _collect_article_transcript_locators(article: CanonicalArticle, user: UserProfile) -> set[str]:
    valid: set[str] = set()
    transcript_doc = (
        TranscriptDocument.objects.filter(article=article).order_by("-created_at").first()
    )
    if transcript_doc is not None:
        try:
            assert_can_read_article(
                visibility_zone=transcript_doc.visibility_zone,
                owner_user_id=transcript_doc.owner_user_id,
                requesting_user_id=user.id,
            )
            raw_transcript = content_store.get_json(transcript_doc.r2_transcript_key)
            if raw_transcript and raw_transcript.get("segments"):
                for seg in raw_transcript["segments"]:
                    loc = seg.get("locator_id")
                    if loc:
                        valid.add(str(loc))
        except TenantIsolationError:
            pass
    return valid


def get_valid_article_locators(
    article: CanonicalArticle,
    user: UserProfile,
    *,
    requested_locators: Sequence[str] | None = None,
) -> set[str]:
    assert_can_read_article(
        visibility_zone=article.visibility_zone,
        owner_user_id=article.owner_user_id,
        requesting_user_id=user.id,
    )
    requested = tuple(requested_locators) if requested_locators is not None else ()
    wants_transcript = (not requested) or any(
        LOCATOR_TRANSCRIPT_RE.match(loc) for loc in requested
    )
    wants_block = (not requested) or any(
        not LOCATOR_TRANSCRIPT_RE.match(loc) for loc in requested
    )

    valid: set[str] = set()
    if wants_block:
        valid.update(_collect_article_block_locators(article, user))

    if wants_transcript or not valid:
        valid.update(_collect_article_transcript_locators(article, user))

    if not valid and not wants_block:
        valid.update(_collect_article_block_locators(article, user))

    return valid


_TTS_SENTENCE_SPLIT_RE = re.compile(r"(?<=[.!?。！？；\n])[\"”’)\]]*\s*")


def split_oversized_text_for_tts(
    text: str,
    max_chars: int,
    *,
    first_chunk_max_chars: int | None = None,
) -> list[str]:
    """Split an oversized paragraph along natural sentence (then word/char) boundaries without dropping text."""
    cleaned = text.strip()
    if not cleaned:
        return []
    steady_limit = max(1, int(max_chars))
    first_limit = (
        max(1, min(int(first_chunk_max_chars), steady_limit))
        if first_chunk_max_chars is not None
        else steady_limit
    )
    if len(cleaned) <= first_limit:
        return [cleaned]

    raw_sentences = [s.strip() for s in _TTS_SENTENCE_SPLIT_RE.split(cleaned) if s.strip()]
    if not raw_sentences:
        raw_sentences = [cleaned]

    parts: list[str] = []
    current = ""

    def _active_limit() -> int:
        return first_limit if not parts else steady_limit

    def _flush() -> None:
        nonlocal current
        if current:
            parts.append(current)
            current = ""

    def _split_long_sentence(sentence: str) -> None:
        remaining = sentence.strip()
        while remaining:
            lim = _active_limit()
            if len(remaining) <= lim:
                parts.append(remaining)
                return
            window = remaining[:lim]
            cut = window.rfind(" ")
            if cut < max(1, lim // 2):
                cut = lim
            piece = remaining[:cut].strip()
            if not piece:
                piece = remaining[:lim]
                cut = len(piece)
            parts.append(piece)
            remaining = remaining[cut:].strip()

    for sentence in raw_sentences:
        lim = _active_limit()
        if len(sentence) > lim:
            _flush()
            _split_long_sentence(sentence)
            continue
        sep = "" if (not current or re.search(r"[\u3400-\u9fff。！？；]$", current)) else " "
        candidate = f"{current}{sep}{sentence}" if current else sentence
        if len(candidate) <= lim:
            current = candidate
        else:
            _flush()
            current = sentence
    _flush()
    return parts


def chunk_blocks_for_tts(
    blocks: list[TTSSynthesisBlock],
    *,
    max_chars_per_segment: int = DEFAULT_MAX_CHARS_PER_SEGMENT,
    first_segment_max_chars: int | None = None,
    start_locator_id: str | None = None,  # Kept for signature compatibility; logical order stays monotonic
) -> list[list[TTSSynthesisBlock]]:
    """Group ordered blocks into deterministic, document-ordered segments.

    Oversized single blocks are split cleanly on sentence boundaries while keeping their `locator_id`.
    Logical segment order ALWAYS stays strictly monotonic (`0..N-1`); callers starting mid-article
    use `resolve_start_segment_index(...)` to synthesize from `start_locator_id` first without
    scrambling persisted `segment_index` ordering.
    """
    _ = start_locator_id
    if not blocks:
        return []

    steady_limit = max(1, int(max_chars_per_segment))
    first_limit = (
        max(1, min(int(first_segment_max_chars), steady_limit))
        if first_segment_max_chars is not None
        else steady_limit
    )

    chunks: list[list[TTSSynthesisBlock]] = []
    current: list[TTSSynthesisBlock] = []
    current_chars = 0

    def _active_limit() -> int:
        return first_limit if not chunks else steady_limit

    for block in blocks:
        limit = _active_limit()
        if len(block.text) > limit:
            if current:
                chunks.append(current)
                current = []
                current_chars = 0
            sub_texts = split_oversized_text_for_tts(
                block.text,
                steady_limit,
                first_chunk_max_chars=first_limit if not chunks else None,
            )
            for sub in sub_texts:
                chunks.append([TTSSynthesisBlock(locator_id=block.locator_id, text=sub)])
            continue

        block_len = len(block.text)
        if current and current_chars + block_len > limit:
            chunks.append(current)
            current = [block]
            current_chars = block_len
        else:
            current.append(block)
            current_chars += block_len

    if current:
        chunks.append(current)

    return chunks


def resolve_start_segment_index(
    chunks: list[list[TTSSynthesisBlock]],
    start_locator_id: str | None,
) -> int:
    """Return the first segment index containing `start_locator_id`, or 0 when absent."""
    if not start_locator_id:
        return 0
    for idx, chunk in enumerate(chunks):
        if any(b.locator_id == start_locator_id for b in chunk):
            return idx
    return 0


def _resolve_default_voice(provider: TTSProvider, language: str, voice_id: str | None) -> str:
    if normalize_voice_language(language) == "yue" or is_cantonese_voice(
        locale=language, voice_id=voice_id
    ):
        raise AudioValidationError("Cantonese voices are not supported.")

    if voice_id and voice_id.strip():
        candidate = voice_id.strip()
        if is_retired_voice_id(candidate):
            raise AudioValidationError(
                f"Voice '{candidate}' has been retired. Select an active catalog voice."
            )
        all_voices = provider.list_voices()
        if all_voices and not any(v.voice_id == candidate for v in all_voices):
            raise AudioValidationError(
                f"Voice '{candidate}' is not in the active catalog."
            )
        return candidate

    voices = provider.list_voices(language=language)
    if voices:
        return voices[0].voice_id
    all_voices = provider.list_voices()
    if all_voices:
        return all_voices[0].voice_id
    return f"voice_{language}_default"


def _is_track_or_segment_cancelled(track_id: UUID, segment_id: UUID) -> bool:
    return (
        AudioTrack.objects.filter(id=track_id, status=AudioTrack.Status.CANCELLED).exists()
        or AudioSegment.objects.filter(id=segment_id, status=AudioSegment.Status.CANCELLED).exists()
    )


def _synthesize_single_segment(
    *,
    user: UserProfile,
    track: AudioTrack,
    segment: AudioSegment,
    blocks: list[TTSSynthesisBlock],
    provider: TTSProvider,
    respect_cancellation: bool = True,
) -> AudioSegment:
    if respect_cancellation and _is_track_or_segment_cancelled(track.id, segment.id):
        segment.refresh_from_db()
        return segment

    period, _ = _current_billing_period()
    segment.status = AudioSegment.Status.SYNTHESIZING
    segment.save(update_fields=["status", "updated_at"])

    try:
        result = provider.synthesize_segment(
            blocks=blocks,
            language=track.language,
            voice_id=track.voice_id,
            audio_format=segment.audio_format,
        )
    except TTSSynthesisError as exc:
        if respect_cancellation and _is_track_or_segment_cancelled(track.id, segment.id):
            segment.refresh_from_db()
            return segment
        segment.status = AudioSegment.Status.FAILED
        segment.retry_count += 1
        segment.error_code = exc.error_code
        segment.save(update_fields=["status", "retry_count", "error_code", "updated_at"])
        return segment
    except Exception:  # noqa: BLE001
        if respect_cancellation and _is_track_or_segment_cancelled(track.id, segment.id):
            segment.refresh_from_db()
            return segment
        segment.status = AudioSegment.Status.FAILED
        segment.retry_count += 1
        segment.error_code = "provider_error"
        segment.save(update_fields=["status", "retry_count", "error_code", "updated_at"])
        return segment

    # If the user cancelled while synthesis was in flight, discard bytes (0 R2 writes, 0 quota charge).
    if respect_cancellation and _is_track_or_segment_cancelled(track.id, segment.id):
        segment.refresh_from_db()
        return segment

    r2_key = build_r2_audio_key(
        track_id=track.id,
        segment_index=segment.segment_index,
        visibility_zone=track.visibility_zone,
        owner_user_id=track.owner_user_id,
        audio_format=result.audio_format,
    )
    audio_store.put_bytes(r2_key, result.audio_bytes)

    segment.r2_audio_key = r2_key
    segment.audio_format = result.audio_format
    segment.duration_ms = result.duration_ms
    segment.char_count = result.char_count
    segment.timestamp_cues = result.timestamp_cues
    segment.status = AudioSegment.Status.READY
    segment.error_code = None
    segment.save(
        update_fields=[
            "r2_audio_key",
            "audio_format",
            "duration_ms",
            "char_count",
            "timestamp_cues",
            "status",
            "error_code",
            "updated_at",
        ]
    )

    AudioQuotaLedger.objects.create(
        user=user,
        track=track,
        segment=segment,
        provider_name=result.provider_name,
        language=track.language,
        char_count=result.char_count,
        duration_ms=result.duration_ms,
        cache_hit=False,
        latency_ms=result.latency_ms,
        estimated_cost_usd=result.estimated_cost_usd,
        billing_period=period,
    )
    return segment


def _recompute_track_status(track: AudioTrack) -> AudioTrack:
    segments = list(track.segments.all().order_by("segment_index"))
    total = len(segments)
    ready = [s for s in segments if s.status == AudioSegment.Status.READY]
    failed = [s for s in segments if s.status == AudioSegment.Status.FAILED]
    cancelled = [s for s in segments if s.status == AudioSegment.Status.CANCELLED]
    in_flight = [
        s for s in segments if s.status in {AudioSegment.Status.QUEUED, AudioSegment.Status.SYNTHESIZING}
    ]

    track.total_segments = total
    track.ready_segments = len(ready)
    track.total_duration_ms = sum(s.duration_ms for s in ready)

    if total > 0 and len(ready) == total:
        track.status = AudioTrack.Status.READY
    elif cancelled and not in_flight:
        track.status = AudioTrack.Status.CANCELLED
    elif failed and ready:
        track.status = AudioTrack.Status.PARTIAL
    elif failed and not ready and not in_flight:
        track.status = AudioTrack.Status.FAILED
    elif ready and in_flight:
        track.status = AudioTrack.Status.PARTIAL
    elif in_flight:
        track.status = AudioTrack.Status.SYNTHESIZING
    else:
        track.status = AudioTrack.Status.READY

    track.save(
        update_fields=["total_segments", "ready_segments", "total_duration_ms", "status", "updated_at"]
    )
    return track


def request_audio_track(
    *,
    user: UserProfile,
    library_item_id: UUID,
    audio_mode: str,
    language: str,
    voice_id: str | None = None,
    start_locator_id: str | None = None,
    idempotency_key: str | None = None,
    max_chars_per_segment: int = DEFAULT_MAX_CHARS_PER_SEGMENT,
    first_segment_max_chars: int | None = None,
    provider: TTSProvider | None = None,
) -> tuple[AudioTrack, bool]:
    """Request Original or Translated TTS track; serves R2 cache hit or synthesizes segments."""
    if start_locator_id is not None:
        validate_locator_id(start_locator_id)

    item = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=library_item_id, user=user)
        .first()
    )
    if item is None:
        raise AudioNotFoundError("Library item not found.")

    article = item.article
    try:
        assert_can_read_article(
            visibility_zone=article.visibility_zone,
            owner_user_id=article.owner_user_id,
            requesting_user_id=user.id,
        )
    except TenantIsolationError as exc:
        raise AudioNotFoundError("Article not accessible.") from exc

    tts = provider or get_tts_provider()
    resolved_voice = _resolve_default_voice(tts, language, voice_id)
    blocks, translation_version = load_article_blocks(
        article, user=user, audio_mode=audio_mode, language=language
    )
    if not blocks:
        raise AudioValidationError("Article has no extractable text blocks for TTS synthesis.")

    visibility_zone = article.visibility_zone
    owner_user = user if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE else None

    lookup_kwargs: dict[str, Any] = {
        "article": article,
        "content_version": article.content_version,
        "translation_version": translation_version,
        "audio_mode": audio_mode,
        "language": language,
        "voice_id": resolved_voice,
        "provider_version": tts.provider_version,
        "visibility_zone": visibility_zone,
    }
    if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE:
        lookup_kwargs["owner_user"] = owner_user

    existing = AudioTrack.objects.filter(**lookup_kwargs).first()
    if existing is not None and existing.status == AudioTrack.Status.READY:
        period, _ = _current_billing_period()
        AudioQuotaLedger.objects.create(
            user=user,
            track=existing,
            segment=None,
            provider_name=existing.provider_name,
            language=existing.language,
            char_count=0,
            duration_ms=existing.total_duration_ms,
            cache_hit=True,
            latency_ms=1,
            estimated_cost_usd=Decimal("0.000000"),
            billing_period=period,
        )
        return existing, True

    total_chars = sum(len(b.text) for b in blocks)
    check_audio_quota(user, total_chars)

    chunks = chunk_blocks_for_tts(
        blocks,
        max_chars_per_segment=max_chars_per_segment,
        first_segment_max_chars=first_segment_max_chars,
    )
    start_idx = resolve_start_segment_index(chunks, start_locator_id)

    if existing is None:
        track = AudioTrack.objects.create(
            article=article,
            content_version=article.content_version,
            translation_version=translation_version,
            audio_mode=audio_mode,
            language=language,
            voice_id=resolved_voice,
            provider_name=tts.provider_name,
            provider_version=tts.provider_version,
            visibility_zone=visibility_zone,
            owner_user=owner_user,
            status=AudioTrack.Status.SYNTHESIZING,
            total_segments=len(chunks),
            ready_segments=0,
            total_duration_ms=0,
            idempotency_key=idempotency_key,
        )
        segments: list[tuple[AudioSegment, list[TTSSynthesisBlock]]] = []
        for idx, chunk_blocks in enumerate(chunks):
            seg = AudioSegment.objects.create(
                track=track,
                segment_index=idx,
                locator_ids=[b.locator_id for b in chunk_blocks],
                audio_format=AudioSegment.AudioFormat.AAC,
                char_count=sum(len(b.text) for b in chunk_blocks),
                status=AudioSegment.Status.QUEUED,
            )
            segments.append((seg, chunk_blocks))
    else:
        track = existing
        track.status = AudioTrack.Status.SYNTHESIZING
        track.save(update_fields=["status", "updated_at"])
        existing_segs = {s.segment_index: s for s in track.segments.all()}
        segments = []
        for idx, chunk_blocks in enumerate(chunks):
            seg = existing_segs.get(idx)
            if seg is None:
                seg = AudioSegment.objects.create(
                    track=track,
                    segment_index=idx,
                    locator_ids=[b.locator_id for b in chunk_blocks],
                    audio_format=AudioSegment.AudioFormat.AAC,
                    char_count=sum(len(b.text) for b in chunk_blocks),
                    status=AudioSegment.Status.QUEUED,
                )
            elif seg.status == AudioSegment.Status.CANCELLED:
                seg.status = AudioSegment.Status.QUEUED
                seg.save(update_fields=["status", "updated_at"])
            if seg.status != AudioSegment.Status.READY:
                segments.append((seg, chunk_blocks))

    # Synthesize starting from `start_idx` first (fast TTFB for mid-article tap-to-listen)
    # while keeping DB `segment_index` strictly monotonic in canonical document order.
    prioritized_segments = [
        pair for pair in segments if pair[0].segment_index >= start_idx
    ] + [pair for pair in segments if pair[0].segment_index < start_idx]

    for seg, chunk_blocks in prioritized_segments:
        if _is_track_or_segment_cancelled(track.id, seg.id):
            break
        _synthesize_single_segment(
            user=user,
            track=track,
            segment=seg,
            blocks=chunk_blocks,
            provider=tts,
            respect_cancellation=True,
        )

    track = _recompute_track_status(track)
    return track, False


def get_authorized_audio_track(user: UserProfile, track_id: UUID) -> AudioTrack:
    track = (
        AudioTrack.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=track_id)
        .first()
    )
    if track is None:
        raise AudioNotFoundError("Audio track not found.")
    try:
        assert_can_read_article(
            visibility_zone=track.visibility_zone,
            owner_user_id=track.owner_user_id,
            requesting_user_id=user.id,
        )
    except TenantIsolationError as exc:
        raise AudioNotFoundError("Audio track not found.") from exc
    return track


def retry_audio_segment(
    *,
    user: UserProfile,
    track_id: UUID,
    segment_index: int,
    provider: TTSProvider | None = None,
) -> AudioSegment:
    track = get_authorized_audio_track(user, track_id)
    segment = track.segments.filter(segment_index=segment_index).first()
    if segment is None:
        raise AudioNotFoundError("Audio segment not found.")

    if segment.status == AudioSegment.Status.READY:
        return segment

    blocks, _ = load_article_blocks(
        track.article, user=user, audio_mode=track.audio_mode, language=track.language
    )
    chunks = chunk_blocks_for_tts(blocks)
    if (
        0 <= segment.segment_index < len(chunks)
        and [b.locator_id for b in chunks[segment.segment_index]] == list(segment.locator_ids or [])
    ):
        seg_blocks = chunks[segment.segment_index]
    else:
        block_map = {b.locator_id: b for b in blocks}
        seg_blocks = [block_map[loc] for loc in segment.locator_ids if loc in block_map]
    if not seg_blocks:
        raise AudioValidationError("Cannot resolve blocks for segment retry.")

    required_chars = sum(len(b.text) for b in seg_blocks)
    check_audio_quota(user, required_chars)

    tts = provider or get_tts_provider()
    segment = _synthesize_single_segment(
        user=user,
        track=track,
        segment=segment,
        blocks=seg_blocks,
        provider=tts,
        respect_cancellation=False,
    )
    _recompute_track_status(track)
    return segment


def cancel_audio_track(*, user: UserProfile, track_id: UUID) -> AudioTrack:
    track = get_authorized_audio_track(user, track_id)
    with transaction.atomic():
        track.segments.filter(
            status__in=[AudioSegment.Status.QUEUED, AudioSegment.Status.SYNTHESIZING]
        ).update(status=AudioSegment.Status.CANCELLED, updated_at=timezone.now())
        track.status = AudioTrack.Status.CANCELLED
        ready_segs = list(track.segments.filter(status=AudioSegment.Status.READY))
        track.ready_segments = len(ready_segs)
        track.total_duration_ms = sum(s.duration_ms for s in ready_segs)
        track.save(
            update_fields=["status", "ready_segments", "total_duration_ms", "updated_at"]
        )
    return track


def create_or_upsert_highlight(
    *,
    user: UserProfile,
    library_item_id: UUID,
    annotation_id: UUID,
    kind: str,
    content_version: int,
    start_locator_id: str,
    end_locator_id: str,
    start_offset: int,
    end_offset: int,
    quoted_text: str,
    note_body: str,
    color: str,
    view_language: str,
    view_mode: str,
    idempotency_key: str,
    prefix_context: str = "",
    suffix_context: str = "",
    track: str = Highlight.Track.ORIGINAL,
    presentation_style: str = Highlight.PresentationStyle.HIGHLIGHT,
    source_context: str = Highlight.SourceContext.READER,
    web_selector: dict[str, Any] | None = None,
    origin_device_id: str = "server:annotations",
) -> tuple[Highlight, bool]:
    is_web_unanchored = (
        source_context == Highlight.SourceContext.WEB
        and not start_locator_id
        and not end_locator_id
    )
    if not is_web_unanchored:
        validate_locator_id(start_locator_id)
        validate_locator_id(end_locator_id)
    if start_offset < 0 or end_offset < 0:
        raise AudioValidationError("Offsets must be non-negative.")
    if (
        not is_web_unanchored
        and start_locator_id == end_locator_id
        and kind != Highlight.Kind.BOOKMARK
        and end_offset < start_offset
    ):
        raise AudioValidationError("end_offset must be >= start_offset within the same block.")

    item = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=library_item_id, user=user)
        .first()
    )
    if item is None:
        raise AudioNotFoundError("Library item not found.")

    if not is_web_unanchored:
        valid_locators = get_valid_article_locators(
            item.article,
            user,
            requested_locators=(start_locator_id, end_locator_id),
        )
        if valid_locators and (
            start_locator_id not in valid_locators or end_locator_id not in valid_locators
        ):
            raise AudioValidationError("Locator ID does not belong to the target article.")

    with transaction.atomic():
        lock_change_stream(user)
        existing = Highlight.objects.filter(
            user=user, idempotency_key=idempotency_key, deleted_at__isnull=True
        ).first()
        if existing is not None:
            return existing, False

        existing_by_id = Highlight.objects.filter(id=annotation_id, user=user).first()
        if existing_by_id is not None:
            return existing_by_id, False

        highlight = Highlight.objects.create(
            id=annotation_id,
            user=user,
            library_item=item,
            article=item.article,
            content_version=content_version,
            kind=kind,
            start_locator_id=start_locator_id,
            end_locator_id=end_locator_id,
            start_offset=start_offset,
            end_offset=end_offset,
            quoted_text=quoted_text,
            prefix_context=(prefix_context or "")[:128],
            suffix_context=(suffix_context or "")[:128],
            note_body=note_body,
            color=color,
            view_language=view_language,
            view_mode=view_mode,
            track=track or Highlight.Track.ORIGINAL,
            presentation_style=presentation_style or Highlight.PresentationStyle.HIGHLIGHT,
            source_context=source_context or Highlight.SourceContext.READER,
            web_selector_json=dict(web_selector) if isinstance(web_selector, dict) else {},
            idempotency_key=idempotency_key,
        )
        if note_body.strip() or kind == Highlight.Kind.NOTE:
            AnnotationNote.objects.create(
                highlight=highlight,
                user=user,
                library_item=item,
                body=note_body,
            )
        append_highlight_change(
            highlight,
            operation=SyncChangeLog.Operation.UPSERT,
            origin_device_id=origin_device_id,
        )
    return highlight, True


def update_highlight(
    *,
    user: UserProfile,
    library_item_id: UUID,
    annotation_id: UUID,
    note_body: str | None = None,
    color: str | None = None,
    presentation_style: str | None = None,
    origin_device_id: str = "server:annotations",
) -> Highlight:
    with transaction.atomic():
        lock_change_stream(user)
        highlight = Highlight.objects.filter(
            id=annotation_id,
            library_item_id=library_item_id,
            user=user,
            deleted_at__isnull=True,
        ).first()
        if highlight is None:
            raise AudioNotFoundError("Annotation not found.")

        update_fields: list[str] = []
        if note_body is not None:
            highlight.note_body = note_body
            update_fields.append("note_body")
            note = highlight.notes.filter(deleted_at__isnull=True).order_by("-created_at").first()
            if note is not None:
                note.body = note_body
                note.save(update_fields=["body", "updated_at"])
            else:
                AnnotationNote.objects.create(
                    highlight=highlight,
                    user=user,
                    library_item_id=library_item_id,
                    body=note_body,
                )
        if color is not None:
            highlight.color = color
            update_fields.append("color")
        if presentation_style is not None:
            if presentation_style not in {
                Highlight.PresentationStyle.HIGHLIGHT,
                Highlight.PresentationStyle.UNDERLINE,
            }:
                raise AudioValidationError("Unsupported presentation_style.")
            highlight.presentation_style = presentation_style
            update_fields.append("presentation_style")

        if update_fields:
            update_fields.append("updated_at")
            highlight.save(update_fields=update_fields)
            append_highlight_change(
                highlight,
                operation=SyncChangeLog.Operation.UPSERT,
                origin_device_id=origin_device_id,
            )
        return highlight


def soft_delete_highlight(
    *,
    user: UserProfile,
    library_item_id: UUID,
    annotation_id: UUID,
    origin_device_id: str = "server:annotations",
) -> None:
    with transaction.atomic():
        lock_change_stream(user)
        highlight = Highlight.objects.filter(
            id=annotation_id,
            library_item_id=library_item_id,
            user=user,
            deleted_at__isnull=True,
        ).first()
        if highlight is None:
            raise AudioNotFoundError("Annotation not found.")
        now = timezone.now()
        highlight.deleted_at = now
        highlight.save(update_fields=["deleted_at", "updated_at"])
        highlight.notes.filter(deleted_at__isnull=True).update(deleted_at=now, updated_at=now)
        append_highlight_change(
            highlight,
            operation=SyncChangeLog.Operation.DELETE,
            origin_device_id=origin_device_id,
        )


def encode_cursor(offset: int) -> str:
    raw = json.dumps({"o": offset}).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii")


def decode_cursor(cursor: str | None) -> int:
    if not cursor:
        return 0
    try:
        raw = base64.urlsafe_b64decode(cursor.encode("ascii"))
        data = json.loads(raw.decode("utf-8"))
        offset = int(data["o"])
        if offset < 0:
            raise ValueError("negative offset")
        return offset
    except Exception as exc:
        raise AudioValidationError("Invalid pagination cursor.") from exc


def list_notebook_entries(
    *,
    user: UserProfile,
    q: str | None = None,
    kind: str | None = None,
    color: str | None = None,
    tag: str | None = None,
    cursor: str | None = None,
    limit: int = 20,
) -> tuple[list[Highlight], str | None]:
    offset = decode_cursor(cursor)
    qs = (
        Highlight.objects.select_related("article", "library_item")
        .defer("article__content_json")
        .filter(user=user, deleted_at__isnull=True)
        .order_by("-updated_at", "id")
    )
    if kind:
        qs = qs.filter(kind=kind)
    if color:
        qs = qs.filter(color=color)

    if q and q.strip():
        needle = q.strip()
        qs = qs.filter(
            Q(quoted_text__icontains=needle)
            | Q(note_body__icontains=needle)
            | Q(article__title__icontains=needle)
            | Q(article__source_domain__icontains=needle)
        )

    has_tag_filter = bool(tag and tag.strip())
    if not has_tag_filter:
        rows = list(qs[offset : offset + limit + 1])
        page = rows[:limit]
        next_cursor = encode_cursor(offset + limit) if len(rows) > limit else None
        return page, next_cursor

    assert tag is not None
    target_tag = tag.strip().lower()
    tag_json_utf8 = json.dumps(target_tag, ensure_ascii=False)
    tag_json_ascii = json.dumps(target_tag, ensure_ascii=True)
    qs = qs.annotate(_item_tags_text=Cast("library_item__tags", TextField()))
    tag_q = Q(_item_tags_text__icontains=tag_json_utf8)
    if tag_json_ascii != tag_json_utf8:
        tag_q |= Q(_item_tags_text__icontains=tag_json_ascii)
    if connection.vendor == "postgresql":
        tag_q |= Q(library_item__tags__contains=[target_tag])
    qs = qs.filter(tag_q)

    need = offset + limit + 1
    matched: list[Highlight] = []
    sql_offset = 0
    batch_size = min(max(need, limit + 1), 200)
    while len(matched) < need:
        batch = list(qs[sql_offset : sql_offset + batch_size])
        if not batch:
            break
        sql_offset += len(batch)
        for h in batch:
            if target_tag in [t.lower() for t in (h.library_item.tags or [])]:
                matched.append(h)
                if len(matched) >= need:
                    break
        if len(batch) < batch_size:
            break

    page = matched[offset : offset + limit]
    next_cursor = encode_cursor(offset + limit) if len(matched) > offset + limit else None
    return page, next_cursor


@transaction.atomic
def update_reading_progress(
    *,
    user: UserProfile,
    library_item_id: UUID,
    progress_locator_id: str,
    progress_ratio: float,
    read_revision: int | None = None,
    audio_track_id: UUID | None = None,
    audio_offset_ms: int | None = None,
) -> tuple[LibraryItem, int | None]:
    validate_locator_id(progress_locator_id)
    lock_change_stream(user)
    item = LibraryItem.objects.select_for_update().filter(id=library_item_id, user=user).first()
    if item is None:
        raise AudioNotFoundError("Library item not found.")

    before = reading_projection(item)
    fields = apply_reading_change(
        item,
        {
            "progress_locator_id": progress_locator_id,
            "progress_ratio": progress_ratio,
            "read_revision": read_revision,
        },
        positional=True,
    )
    item.save(update_fields=fields)
    append_direct_progress(item, before)

    if audio_offset_ms is not None or audio_track_id is not None:
        queue_item = AudioPlaybackQueueItem.objects.filter(user=user, library_item=item).first()
        if queue_item is not None:
            queue_item.last_locator_id = progress_locator_id
            if audio_offset_ms is not None:
                queue_item.last_offset_ms = audio_offset_ms
            queue_item.save(update_fields=["last_locator_id", "last_offset_ms", "updated_at"])

    return item, audio_offset_ms


def get_related_articles(
    *, user: UserProfile, article_id: UUID, limit: int = 5
) -> list[dict[str, Any]]:
    """Return honest 'More Like This' candidates backed strictly by real catalog/library items."""
    source = CanonicalArticle.objects.defer("content_json").filter(id=article_id).first()
    if source is None:
        return []
    try:
        assert_can_read_article(
            visibility_zone=source.visibility_zone,
            owner_user_id=source.owner_user_id,
            requesting_user_id=user.id,
        )
    except TenantIsolationError:
        return []

    source_authors = {
        (a.get("name", "") if isinstance(a, dict) else str(a)).strip().lower()
        for a in (source.authors or [])
        if a
    }
    source_authors.discard("")

    candidates = (
        CanonicalArticle.objects.defer("content_json")
        .filter(visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        .exclude(id=source.id)
        .order_by("-created_at")[:50]
    )

    selected: list[tuple[CanonicalArticle, str | None, str]] = []
    for cand in candidates:
        cand_authors = {
            (a.get("name", "") if isinstance(a, dict) else str(a)).strip().lower()
            for a in (cand.authors or [])
            if a
        }
        cand_authors.discard("")

        reason_label: str | None = None
        if source_authors and cand_authors.intersection(source_authors):
            reason_label = "Same Author"
        elif source.source_domain and cand.source_domain == source.source_domain:
            reason_label = "Same Publication"

        if reason_label:
            first_author = None
            if cand.authors:
                entry = cand.authors[0]
                first_author = entry.get("name") if isinstance(entry, dict) else str(entry)
            selected.append((cand, first_author, reason_label))
            if len(selected) >= limit:
                break

    if not selected:
        return []

    candidate_ids = [cand.id for cand, _, _ in selected]
    user_library_article_ids = set(
        LibraryItem.objects.filter(
            user=user, article_id__in=candidate_ids
        ).values_list("article_id", flat=True)
    )

    return [
        {
            "article_id": cand.id,
            "title": cand.title,
            "translated_title": None,
            "source_domain": cand.source_domain,
            "author_name": first_author,
            "reason_label": reason_label,
            "in_user_library": cand.id in user_library_article_ids,
        }
        for cand, first_author, reason_label in selected
    ]

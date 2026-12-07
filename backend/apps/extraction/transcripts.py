"""Transcript-First, STT Fallback resolver for YouTube & Podcast sources (ADR 0005).

Strict resolution order:
1. Authorized cache
2. Lawful existing transcripts (manual captions > creator RSS transcript >
   authorized provider > auto captions), preferring original-language tracks
3. Narrow STTProvider fallback ONLY on lawfully accessible audio when
   transcripts are missing or below quality bar.

Language & provenance invariants:
- `audio_language`, `transcript_language`, `source_kind`, and `is_translated_track`
  are ALWAYS tracked separately.
- Translated captions MUST NEVER be mislabeled as original-language transcripts.
- Text normalization cleans whitespace/control chars only and NEVER rewrites meaning.
"""

from __future__ import annotations

import hashlib
import html
import re
from dataclasses import dataclass, field
from typing import Any, Protocol, runtime_checkable

from apps.core.provider_governance import TranscriptAvailabilityState
from apps.extraction.locators import TranscriptSegment, build_transcript_segments
from apps.extraction.security import assert_safe_public_url

ALLOWED_SOURCE_KINDS = frozenset(
    {
        "manual_caption",
        "auto_caption",
        "rss_transcript",
        "authorized_provider",
        "stt",
    }
)

# Lower number = higher priority when selecting among lawful existing tracks.
_SOURCE_KIND_PRIORITY: dict[str, int] = {
    "manual_caption": 0,
    "rss_transcript": 1,
    "authorized_provider": 2,
    "auto_caption": 3,
    "stt": 4,
}

_ZERO_WIDTH_RE = re.compile(r"[\u200b-\u200f\ufeff]")
_WHITESPACE_RE = re.compile(r"\s+")


def normalize_language_tag(tag: str | None, default: str = "und") -> str:
    """Normalize BCP-47 tag casing while preserving subtags (e.g. 'zh-Hans', 'en-US')."""
    if not tag or not tag.strip():
        return default
    parts = [p for p in re.split(r"[-_]", tag.strip()) if p]
    if not parts:
        return default
    normalized: list[str] = [parts[0].lower()]
    for subtag in parts[1:]:
        if len(subtag) == 4:
            normalized.append(subtag.title())
        elif len(subtag) == 2:
            normalized.append(subtag.upper())
        else:
            normalized.append(subtag.lower())
    return "-".join(normalized)


def primary_language_subtag(tag: str | None) -> str:
    """Return the primary ISO 639 subtag (e.g. 'zh-Hans' -> 'zh', 'en-US' -> 'en')."""
    normalized = normalize_language_tag(tag, default="und")
    return normalized.split("-", 1)[0]


def is_translated_caption(
    audio_language: str,
    transcript_language: str,
    declared_translated: bool = False,
) -> bool:
    """Determine whether a transcript track is translated relative to source audio.

    Never allows a translated track (or a track whose primary language differs
    from the known original audio language) to be labeled as original-language.
    """
    if declared_translated:
        return True
    audio_primary = primary_language_subtag(audio_language)
    transcript_primary = primary_language_subtag(transcript_language)
    return audio_primary != "und" and transcript_primary != "und" and audio_primary != transcript_primary


def clean_transcript_text(text: str) -> str:
    """Normalize whitespace & HTML entities without altering or rewriting meaning."""
    unescaped = html.unescape(text or "")
    stripped = _ZERO_WIDTH_RE.sub("", unescaped)
    return _WHITESPACE_RE.sub(" ", stripped).strip()


@dataclass(frozen=True)
class TranscriptTrack:
    """Raw transcript candidate returned by cache, caption source, RSS, provider, or STT."""

    audio_language: str
    transcript_language: str
    source_kind: str
    segments: list[dict[str, Any]]
    is_translated_track: bool = False
    audio_version_hash: str = ""
    provider_name: str = ""

    def __post_init__(self) -> None:
        if self.source_kind not in ALLOWED_SOURCE_KINDS:
            raise ValueError(f"Unsupported transcript source_kind: {self.source_kind}")


@dataclass(frozen=True)
class ResolvedTranscript:
    """Canonical resolved transcript ready for storage & API serialization."""

    audio_language: str
    transcript_language: str
    source_kind: str
    is_translated_track: bool
    segments: list[TranscriptSegment]
    audio_version_hash: str = ""
    provider_name: str = ""
    from_cache: bool = False
    availability_state: TranscriptAvailabilityState = TranscriptAvailabilityState.EXISTS

    def to_dict(self) -> dict[str, Any]:
        """Serialize to OpenAPI TranscriptPayload schema."""
        return {
            "audio_language": self.audio_language,
            "transcript_language": self.transcript_language,
            "source_kind": self.source_kind,
            "is_translated_track": self.is_translated_track,
            "segments": [seg.to_dict() for seg in self.segments],
        }


@runtime_checkable
class TranscriptCache(Protocol):
    """Authorized transcript cache checked first before any provider or STT call."""

    def get(self, cache_key: str) -> TranscriptTrack | None: ...

    def set(self, cache_key: str, track: TranscriptTrack) -> None: ...


class InMemoryTranscriptCache:
    """Simple in-memory TranscriptCache for tests and local runs."""

    def __init__(self) -> None:
        self._store: dict[str, TranscriptTrack] = {}

    def get(self, cache_key: str) -> TranscriptTrack | None:
        return self._store.get(cache_key)

    def set(self, cache_key: str, track: TranscriptTrack) -> None:
        self._store[cache_key] = track


@runtime_checkable
class ExistingTranscriptProvider(Protocol):
    """Provider returning lawful existing subtitles, RSS transcripts, or authorized tracks."""

    provider_name: str

    def fetch_tracks(
        self,
        url: str,
        *,
        external_media_id: str | None = None,
        audio_language_hint: str | None = None,
    ) -> list[TranscriptTrack]: ...


@runtime_checkable
class STTProvider(Protocol):
    """Narrow speech-to-text fallback interface (e.g. Google Chirp 3 / CF Whisper)."""

    provider_name: str

    def transcribe(
        self,
        audio_url: str,
        *,
        audio_language_hint: str | None = None,
    ) -> TranscriptTrack: ...


@dataclass
class TranscriptQualityBar:
    """Minimum quality bar before falling back to STT."""

    min_segments: int = 1
    min_total_chars: int = 20


@dataclass
class TranscriptResolver:
    """Strict Transcript-First, STT Fallback resolver (ADR 0005)."""

    cache: TranscriptCache | None = None
    existing_providers: list[ExistingTranscriptProvider] = field(default_factory=list)
    stt_provider: STTProvider | None = None
    quality_bar: TranscriptQualityBar = field(default_factory=TranscriptQualityBar)
    resolve_dns_for_audio: bool = False

    def build_cache_key(
        self,
        *,
        canonical_url: str,
        external_media_id: str | None = None,
        audio_version_hash: str = "",
    ) -> str:
        identity = external_media_id or canonical_url
        raw = f"{identity}|{audio_version_hash}"
        return hashlib.sha256(raw.encode("utf-8")).hexdigest()

    def _sanitize_and_validate_track(
        self,
        track: TranscriptTrack,
        *,
        audio_language_hint: str | None = None,
        from_cache: bool = False,
    ) -> ResolvedTranscript | None:
        cleaned_raw: list[dict[str, Any]] = []
        total_chars = 0
        for item in track.segments:
            text = clean_transcript_text(str(item.get("text", "")))
            if not text:
                continue
            start_ms = max(0, int(item.get("start_ms", 0)))
            end_ms = max(start_ms, int(item.get("end_ms", start_ms)))
            cleaned_raw.append(
                {
                    "start_ms": start_ms,
                    "end_ms": end_ms,
                    "text": text,
                    "speaker": item.get("speaker"),
                }
            )
            total_chars += len(text)

        if len(cleaned_raw) < self.quality_bar.min_segments or total_chars < self.quality_bar.min_total_chars:
            return None

        # Preserve original audio language separately from transcript language.
        audio_lang = normalize_language_tag(
            track.audio_language if track.audio_language and track.audio_language != "und" else audio_language_hint,
            default="und",
        )
        transcript_lang = normalize_language_tag(track.transcript_language, default="und")
        translated = is_translated_caption(
            audio_language=audio_lang,
            transcript_language=transcript_lang,
            declared_translated=track.is_translated_track,
        )

        segments = build_transcript_segments(cleaned_raw)
        return ResolvedTranscript(
            audio_language=audio_lang,
            transcript_language=transcript_lang,
            source_kind=track.source_kind,
            is_translated_track=translated,
            segments=segments,
            audio_version_hash=track.audio_version_hash,
            provider_name=track.provider_name,
            from_cache=from_cache,
        )

    def _select_best_track(
        self,
        tracks: list[TranscriptTrack],
        *,
        audio_language_hint: str | None = None,
    ) -> tuple[TranscriptTrack, ResolvedTranscript] | None:
        candidates: list[tuple[tuple[int, int], TranscriptTrack, ResolvedTranscript]] = []
        for track in tracks:
            resolved = self._sanitize_and_validate_track(
                track, audio_language_hint=audio_language_hint, from_cache=False
            )
            if resolved is None:
                continue
            # Prefer original-language tracks (is_translated_track=False -> 0) over translated (1),
            # then manual_caption > rss_transcript > authorized_provider > auto_caption > stt.
            rank = (
                1 if resolved.is_translated_track else 0,
                _SOURCE_KIND_PRIORITY.get(resolved.source_kind, 99),
            )
            candidates.append((rank, track, resolved))

        if not candidates:
            return None
        candidates.sort(key=lambda item: item[0])
        _, best_raw, best_resolved = candidates[0]
        return best_raw, best_resolved

    def resolve_with_status(
        self,
        *,
        canonical_url: str,
        external_media_id: str | None = None,
        audio_language_hint: str | None = None,
        audio_url: str | None = None,
        audio_lawfully_accessible: bool = False,
        audio_version_hash: str = "",
        inline_tracks: list[TranscriptTrack] | None = None,
    ) -> tuple[ResolvedTranscript | None, TranscriptAvailabilityState]:
        """Resolve transcript strictly in order: Cache -> Existing Tracks -> STT Fallback.

        Distinguishes `NOT_PRESENT` from `PROVIDER_TEMPORARY_FAILURE` so transient caption/RSS
        provider errors never silently trigger unnecessary paid STT transcription (Issue #7).
        """
        cache_key = self.build_cache_key(
            canonical_url=canonical_url,
            external_media_id=external_media_id,
            audio_version_hash=audio_version_hash,
        )

        # 1. Authorized cache first
        if self.cache is not None:
            cached = self.cache.get(cache_key)
            if cached is not None:
                resolved_cached = self._sanitize_and_validate_track(
                    cached, audio_language_hint=audio_language_hint, from_cache=True
                )
                if resolved_cached is not None:
                    return resolved_cached, TranscriptAvailabilityState.EXISTS

        # 2. Lawful existing tracks (inline + existing providers: captions, RSS, authorized provider)
        discovered_tracks: list[TranscriptTrack] = list(inline_tracks or [])
        had_provider_failure = False
        for provider in self.existing_providers:
            try:
                tracks = provider.fetch_tracks(
                    canonical_url,
                    external_media_id=external_media_id,
                    audio_language_hint=audio_language_hint,
                )
                if tracks:
                    discovered_tracks.extend(tracks)
            except Exception:
                had_provider_failure = True

        selected = self._select_best_track(discovered_tracks, audio_language_hint=audio_language_hint)
        if selected is not None:
            best_raw, best_resolved = selected
            if self.cache is not None:
                self.cache.set(cache_key, best_raw)
            return best_resolved, TranscriptAvailabilityState.EXISTS

        # Fail-closed: if an existing transcript provider failed transiently, do NOT trigger STT blindly.
        if had_provider_failure:
            return None, TranscriptAvailabilityState.PROVIDER_TEMPORARY_FAILURE

        # 3. STT fallback ONLY on lawfully accessible audio when existing transcripts are confirmed absent
        if self.stt_provider is not None and audio_lawfully_accessible and audio_url:
            safe_audio_url = assert_safe_public_url(audio_url, resolve_dns=self.resolve_dns_for_audio)
            stt_track = self.stt_provider.transcribe(
                safe_audio_url,
                audio_language_hint=audio_language_hint,
            )
            # Enforce source_kind == "stt" for tracks produced by STT fallback
            if stt_track.source_kind != "stt":
                stt_track = TranscriptTrack(
                    audio_language=stt_track.audio_language,
                    transcript_language=stt_track.transcript_language,
                    source_kind="stt",
                    segments=stt_track.segments,
                    is_translated_track=stt_track.is_translated_track,
                    audio_version_hash=stt_track.audio_version_hash or audio_version_hash,
                    provider_name=stt_track.provider_name or self.stt_provider.provider_name,
                )
            resolved_stt = self._sanitize_and_validate_track(
                stt_track, audio_language_hint=audio_language_hint, from_cache=False
            )
            if resolved_stt is not None:
                if self.cache is not None:
                    self.cache.set(cache_key, stt_track)
                return resolved_stt, TranscriptAvailabilityState.EXISTS

        if audio_url and not audio_lawfully_accessible:
            return None, TranscriptAvailabilityState.UNAVAILABLE
        return None, TranscriptAvailabilityState.NOT_PRESENT

    def resolve(
        self,
        *,
        canonical_url: str,
        external_media_id: str | None = None,
        audio_language_hint: str | None = None,
        audio_url: str | None = None,
        audio_lawfully_accessible: bool = False,
        audio_version_hash: str = "",
        inline_tracks: list[TranscriptTrack] | None = None,
    ) -> ResolvedTranscript | None:
        """Backwards-compatible wrapper returning ResolvedTranscript | None."""
        resolved, _ = self.resolve_with_status(
            canonical_url=canonical_url,
            external_media_id=external_media_id,
            audio_language_hint=audio_language_hint,
            audio_url=audio_url,
            audio_lawfully_accessible=audio_lawfully_accessible,
            audio_version_hash=audio_version_hash,
            inline_tracks=inline_tracks,
        )
        return resolved

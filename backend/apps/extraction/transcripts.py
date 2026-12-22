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
import json
import re
import xml.etree.ElementTree as ET
from contextlib import nullcontext
from dataclasses import dataclass, field
from typing import Any, Protocol, Sequence, runtime_checkable
from urllib.parse import urljoin, urlsplit

import httpx

from apps.core.provider_governance import TranscriptAvailabilityState
from apps.extraction.locators import TranscriptSegment, build_transcript_segments
from apps.extraction.security import UnsafeURLError, assert_safe_public_url, canonicalize_url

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

# Lower number = richer structured publisher transcript format.
_TRANSCRIPT_MIME_PRIORITY: dict[str, int] = {
    "application/json": 0,
    "application/podcast+json": 0,
    "text/vtt": 1,
    "application/x-subrip": 2,
    "application/srt": 2,
    "text/srt": 2,
    "text/plain": 3,
    "text/html": 4,
}

MAX_PUBLISHER_TRANSCRIPT_BYTES = 5 * 1024 * 1024  # 5 MiB safety cap
MAX_PUBLISHER_REDIRECT_HOPS = 5

_ZERO_WIDTH_RE = re.compile(r"[\u200b-\u200f\ufeff]")
_WHITESPACE_RE = re.compile(r"\s+")
_DOCTYPE_OR_ENTITY_RE = re.compile(r"<!(?:DOCTYPE|ENTITY)\b[\s\S]*?(?:\]\s*>|>)", re.IGNORECASE)
_VTT_VOICE_TAG_RE = re.compile(r"<v(?:\.[^>\s]+)*\s+([^>]+)>", re.IGNORECASE)
_HTML_OR_CUE_TAG_RE = re.compile(r"<[^>]+>")
_SPEAKER_PREFIX_RE = re.compile(
    r"^(?P<speaker>(?:[A-Za-z][A-Za-z0-9 .'\-]{0,38}|[\u4e00-\u9fff][\u4e00-\u9fffA-Za-z0-9 .'\-]{0,18}))\s*[:：]\s+(?P<body>.+)$"
)
_BRACKET_TS_RE = re.compile(r"^\[(?:(\d{1,2}):)?(\d{1,2}):(\d{2})(?:[.,](\d{1,3}))?\]\s*(.+)$")
_TIMESTAMP_RE = re.compile(r"^(?:(\d{1,3}):)?(\d{1,2}):(\d{2})(?:[.,](\d{1,3}))?$")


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


def _parse_timestamp_to_ms(raw: str) -> int | None:
    token = (raw or "").strip().split(" ", 1)[0].strip()
    if not token:
        return None
    match = _TIMESTAMP_RE.match(token)
    if match:
        hours = int(match.group(1) or 0)
        minutes = int(match.group(2))
        seconds = int(match.group(3))
        frac = match.group(4) or "0"
        millis = int(frac.ljust(3, "0")[:3])
        return max(0, ((hours * 3600 + minutes * 60 + seconds) * 1000) + millis)
    try:
        val = float(token)
        if val >= 0:
            return int(round(val * 1000))
    except ValueError:
        pass
    return None


def _extract_speaker_and_clean_cue(raw_lines: Sequence[str]) -> tuple[str | None, str]:
    joined_raw = " ".join(line.strip() for line in raw_lines if line.strip())
    if not joined_raw:
        return None, ""
    speaker: str | None = None
    voice_match = _VTT_VOICE_TAG_RE.search(joined_raw)
    if voice_match:
        speaker = clean_transcript_text(voice_match.group(1)) or None
        joined_raw = _VTT_VOICE_TAG_RE.sub("", joined_raw)
    no_tags = _HTML_OR_CUE_TAG_RE.sub(" ", joined_raw)
    cleaned = clean_transcript_text(no_tags)
    if not cleaned:
        return speaker, ""
    if speaker is None:
        prefix_match = _SPEAKER_PREFIX_RE.match(cleaned)
        if prefix_match:
            candidate = prefix_match.group("speaker").strip()
            body = prefix_match.group("body").strip()
            if body and not candidate.lower().startswith(("http", "https")):
                speaker = candidate
                cleaned = body
    return speaker, cleaned


def _parse_cue_subtitle_format(raw: str) -> list[dict[str, Any]]:
    """Shared parser for WebVTT and SubRip (SRT) publisher transcripts."""
    normalized = (raw or "").lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    segments: list[dict[str, Any]] = []
    skip_block = False
    current_start_ms: int | None = None
    current_end_ms: int | None = None
    cue_lines: list[str] = []

    def flush() -> None:
        nonlocal current_start_ms, current_end_ms, cue_lines
        if current_start_ms is not None and cue_lines:
            speaker, text = _extract_speaker_and_clean_cue(cue_lines)
            if text:
                end_ms = max(current_start_ms, current_end_ms if current_end_ms is not None else current_start_ms)
                segments.append(
                    {
                        "start_ms": current_start_ms,
                        "end_ms": end_ms,
                        "speaker": speaker,
                        "text": text,
                    }
                )
        current_start_ms = None
        current_end_ms = None
        cue_lines = []

    for raw_line in normalized.split("\n"):
        line = raw_line.strip()
        if not line:
            flush()
            skip_block = False
            continue
        if skip_block:
            continue
        if current_start_ms is None and (
            line.upper().startswith("WEBVTT")
            or line.upper().startswith(("NOTE", "STYLE", "REGION"))
        ):
            if not line.upper().startswith("WEBVTT"):
                skip_block = True
            continue
        if "-->" in line:
            flush()
            left, right = line.split("-->", 1)
            start_ms = _parse_timestamp_to_ms(left)
            end_ms = _parse_timestamp_to_ms(right)
            if start_ms is not None:
                current_start_ms = start_ms
                current_end_ms = end_ms if end_ms is not None else start_ms
            continue
        if current_start_ms is not None:
            cue_lines.append(line)

    flush()
    return segments


def parse_webvtt(raw: str) -> list[dict[str, Any]]:
    """Parse a publisher-supplied WebVTT transcript preserving timestamps and speaker turns."""
    return _parse_cue_subtitle_format(raw)


def parse_srt(raw: str) -> list[dict[str, Any]]:
    """Parse a publisher-supplied SubRip (SRT) transcript preserving timestamps and speaker turns."""
    return _parse_cue_subtitle_format(raw)


def parse_podcast_json_transcript(raw: str | dict[str, Any]) -> list[dict[str, Any]]:
    """Parse Podcasting 2.0 JSON transcript (`segments` with startTime/endTime/speaker/body)."""
    if isinstance(raw, str):
        try:
            payload = json.loads(raw.lstrip("\ufeff"))
        except json.JSONDecodeError:
            return []
    elif isinstance(raw, dict):
        payload = raw
    else:
        return []

    raw_segments = payload.get("segments") if isinstance(payload, dict) else None
    if not isinstance(raw_segments, list):
        return []

    segments: list[dict[str, Any]] = []
    for item in raw_segments:
        if not isinstance(item, dict):
            continue
        raw_text = item.get("body")
        if raw_text is None:
            raw_text = item.get("text")
        text = clean_transcript_text(_HTML_OR_CUE_TAG_RE.sub(" ", str(raw_text or "")))
        if not text:
            continue

        start_ms: int
        end_ms: int
        if item.get("start_ms") is not None:
            start_ms = max(0, int(round(float(item["start_ms"]))))
            end_ms = max(start_ms, int(round(float(item.get("end_ms", start_ms)))))
        else:
            raw_start = item.get("startTime")
            if raw_start is None:
                raw_start = item.get("start", 0.0)
            raw_end = item.get("endTime")
            if raw_end is None:
                raw_end = item.get("end", raw_start)
            start_ms = max(0, int(round(float(raw_start) * 1000)))
            end_ms = max(start_ms, int(round(float(raw_end) * 1000)))

        raw_speaker = item.get("speaker")
        speaker = clean_transcript_text(str(raw_speaker)) if isinstance(raw_speaker, str) and raw_speaker.strip() else None
        segments.append(
            {
                "start_ms": start_ms,
                "end_ms": end_ms,
                "speaker": speaker,
                "text": text,
            }
        )
    return segments


def parse_plain_text_transcript(raw: str) -> list[dict[str, Any]]:
    """Parse timestamped (`[MM:SS] Speaker: ...`) or paragraph plain-text transcripts."""
    normalized = (raw or "").lstrip("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    timed: list[dict[str, Any]] = []
    for raw_line in normalized.split("\n"):
        line = raw_line.strip()
        if not line:
            continue
        match = _BRACKET_TS_RE.match(line)
        if not match:
            continue
        hours = int(match.group(1) or 0)
        minutes = int(match.group(2))
        seconds = int(match.group(3))
        frac = match.group(4) or "0"
        start_ms = max(0, ((hours * 3600 + minutes * 60 + seconds) * 1000) + int(frac.ljust(3, "0")[:3]))
        speaker, text = _extract_speaker_and_clean_cue([match.group(5)])
        if text:
            timed.append({"start_ms": start_ms, "end_ms": start_ms, "speaker": speaker, "text": text})

    if timed:
        for idx, seg in enumerate(timed):
            if idx + 1 < len(timed):
                seg["end_ms"] = max(seg["start_ms"], timed[idx + 1]["start_ms"])
            else:
                seg["end_ms"] = seg["start_ms"] + 15_000
        return timed

    paragraphs = [p.strip() for p in re.split(r"\n\s*\n", normalized) if p.strip()]
    out: list[dict[str, Any]] = []
    for para in paragraphs:
        speaker, text = _extract_speaker_and_clean_cue(para.splitlines())
        if text:
            out.append({"start_ms": 0, "end_ms": 0, "speaker": speaker, "text": text})
    return out


def parse_publisher_transcript(
    content: str,
    *,
    content_type: str = "",
    url: str = "",
) -> list[dict[str, Any]]:
    """Parse publisher-supplied podcast transcript (JSON / WebVTT / SRT / plain text)."""
    raw = (content or "").lstrip("\ufeff")
    if not raw.strip():
        return []
    mime = (content_type or "").split(";", 1)[0].strip().lower()
    path = urlsplit(url).path.lower() if url else ""
    stripped = raw.lstrip()

    if mime in {"application/json", "application/podcast+json"} or path.endswith(".json") or stripped.startswith("{"):
        parsed = parse_podcast_json_transcript(raw)
        if parsed:
            return parsed
    if mime == "text/vtt" or path.endswith(".vtt") or stripped.upper().startswith("WEBVTT"):
        parsed = parse_webvtt(raw)
        if parsed:
            return parsed
    if mime in {"application/srt", "application/x-subrip", "text/srt"} or path.endswith(".srt") or "-->" in raw[:4096]:
        parsed = parse_srt(raw)
        if parsed:
            return parsed
    if mime == "text/html" or stripped.lower().startswith(("<!doctype html", "<html")):
        return []
    return parse_plain_text_transcript(raw)


@dataclass(frozen=True)
class PodcastTranscriptLink:
    """Publisher-declared `<podcast:transcript>` element from a podcast RSS feed."""

    url: str
    mime_type: str = ""
    language: str | None = None
    rel: str | None = None


def select_best_transcript_link(
    links: Sequence[PodcastTranscriptLink],
    *,
    preferred_language: str | None = None,
    resolve_dns: bool = False,
) -> PodcastTranscriptLink | None:
    """Select the highest-fidelity SSRF-safe publisher transcript link."""
    pref_primary = primary_language_subtag(preferred_language) if preferred_language else "und"
    ranked: list[tuple[tuple[int, int, int], PodcastTranscriptLink]] = []

    for idx, link in enumerate(links):
        try:
            safe_url = assert_safe_public_url(link.url, resolve_dns=resolve_dns)
        except UnsafeURLError:
            continue
        mime = (link.mime_type or "").split(";", 1)[0].strip().lower()
        if not mime:
            path = urlsplit(safe_url).path.lower()
            if path.endswith(".json"):
                mime = "application/json"
            elif path.endswith(".vtt"):
                mime = "text/vtt"
            elif path.endswith(".srt"):
                mime = "application/srt"
            elif path.endswith(".txt"):
                mime = "text/plain"
            elif path.endswith((".html", ".htm")):
                mime = "text/html"
        fmt_rank = _TRANSCRIPT_MIME_PRIORITY.get(mime, 5)
        link_primary = primary_language_subtag(link.language) if link.language else "und"
        lang_penalty = 0 if (pref_primary == "und" or link_primary == "und" or link_primary == pref_primary) else 1
        ranked.append(
            (
                (lang_penalty, fmt_rank, idx),
                PodcastTranscriptLink(
                    url=safe_url,
                    mime_type=mime,
                    language=link.language,
                    rel=link.rel,
                ),
            )
        )

    if not ranked:
        return None
    ranked.sort(key=lambda item: item[0])
    return ranked[0][1]


def _local_tag_name(tag: str) -> str:
    return tag.rsplit("}", 1)[-1].lower() if "}" in tag else tag.lower()


def _safe_canonical(raw_url: str | None) -> str:
    if not raw_url or not raw_url.strip():
        return ""
    try:
        canonical, _ = canonicalize_url(raw_url)
        return canonical
    except UnsafeURLError:
        return raw_url.strip()


def extract_rss_podcast_transcript_links(
    rss_xml: str,
    *,
    episode_audio_url: str | None = None,
    episode_guid: str | None = None,
    episode_title: str | None = None,
    base_url: str = "",
) -> list[PodcastTranscriptLink]:
    """Extract `<podcast:transcript>` links for a matching episode from RSS XML (XXE-safe)."""
    sanitized = _DOCTYPE_OR_ENTITY_RE.sub("", (rss_xml or "").lstrip("\ufeff"))
    if not sanitized.strip():
        return []
    try:
        root = ET.fromstring(sanitized)
    except ET.ParseError:
        return []

    items = [el for el in root.iter() if _local_tag_name(el.tag) == "item"]
    if not items:
        return []

    target_audio = _safe_canonical(episode_audio_url)
    target_guid = (episode_guid or "").strip()
    target_title = clean_transcript_text(episode_title or "").lower()

    matched_item: ET.Element | None = None
    best_title_overlap = 0
    target_title_words = {w for w in re.findall(r"[a-z0-9\u4e00-\u9fff]{2,}", target_title)}

    for item in items:
        enc_urls: list[str] = []
        item_guid = ""
        item_link = ""
        item_title = ""
        for child in item:
            name = _local_tag_name(child.tag)
            if name == "enclosure" and child.attrib.get("url"):
                enc_urls.append(_safe_canonical(child.attrib["url"]))
            elif name == "guid" and child.text:
                item_guid = child.text.strip()
            elif name == "link" and child.text:
                item_link = _safe_canonical(child.text)
            elif name == "title" and child.text:
                item_title = clean_transcript_text(child.text).lower()

        if target_audio and target_audio in enc_urls:
            matched_item = item
            break
        if target_guid and (item_guid == target_guid or item_link == _safe_canonical(target_guid)):
            matched_item = item
            break
        if target_title and item_title == target_title:
            matched_item = item
            break
        if target_title_words and item_title:
            overlap = sum(1 for w in target_title_words if w in item_title)
            if overlap > best_title_overlap and overlap >= min(2, len(target_title_words)):
                best_title_overlap = overlap
                matched_item = item

    if matched_item is None and len(items) == 1 and not (target_audio or target_guid or target_title):
        matched_item = items[0]
    if matched_item is None:
        return []

    links: list[PodcastTranscriptLink] = []
    for child in matched_item:
        if _local_tag_name(child.tag) != "transcript":
            continue
        raw_url = (child.attrib.get("url") or "").strip()
        if not raw_url:
            continue
        resolved_url = urljoin(base_url, raw_url) if base_url else raw_url
        links.append(
            PodcastTranscriptLink(
                url=resolved_url,
                mime_type=(child.attrib.get("type") or "").strip(),
                language=(child.attrib.get("language") or "").strip() or None,
                rel=(child.attrib.get("rel") or "").strip() or None,
            )
        )
    return links


def _fetch_safe_public_text(
    url: str,
    *,
    client: httpx.Client | None = None,
    timeout_seconds: float = 15.0,
    max_bytes: int = MAX_PUBLISHER_TRANSCRIPT_BYTES,
    resolve_dns: bool = False,
) -> tuple[int, str, str]:
    """SSRF-guarded bounded HTTP GET returning (status_code, content_type, decoded_text)."""
    current_url = assert_safe_public_url(url, resolve_dns=resolve_dns)
    http_cm = (
        nullcontext(client)
        if client is not None
        else httpx.Client(
            timeout=timeout_seconds,
            follow_redirects=False,
            headers={"User-Agent": "ReaderPodBot/0.1 (+https://getreaderpod.app)"},
        )
    )
    with http_cm as http:
        hops = 0
        while True:
            resp = http.get(current_url)
            if resp.status_code in {301, 302, 303, 307, 308} and resp.headers.get("location"):
                hops += 1
                if hops > MAX_PUBLISHER_REDIRECT_HOPS:
                    raise RuntimeError("Too many redirects while fetching publisher transcript.")
                current_url = assert_safe_public_url(
                    urljoin(current_url, resp.headers["location"]),
                    resolve_dns=resolve_dns,
                )
                continue
            raw_bytes = resp.content
            if len(raw_bytes) > max_bytes:
                raise RuntimeError("Publisher transcript exceeds maximum size limit.")
            content_type = resp.headers.get("content-type", "")
            return resp.status_code, content_type, raw_bytes.decode("utf-8", errors="replace")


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
    """Narrow speech-to-text fallback interface (e.g. Fish Audio transcribe-2-pro)."""

    provider_name: str

    def transcribe(
        self,
        audio_url: str,
        *,
        audio_language_hint: str | None = None,
    ) -> TranscriptTrack: ...


class PublisherPodcastTranscriptProvider:
    """Fetches and parses publisher-supplied podcast transcripts (`<podcast:transcript>` / VTT / SRT / JSON).

    Returns `[]` on 404/410 (confirmed absent -> allows clean STT fallback), and raises on transient
    5xx/network errors so `TranscriptResolver` fails closed (`PROVIDER_TEMPORARY_FAILURE`) without
    blindly triggering paid STT.
    """

    provider_name = "publisher_podcast_transcript"

    def __init__(
        self,
        *,
        transcript_url: str | None = None,
        transcript_type: str | None = None,
        rss_feed_url: str | None = None,
        episode_audio_url: str | None = None,
        episode_guid: str | None = None,
        episode_title: str | None = None,
        client: httpx.Client | None = None,
        timeout_seconds: float = 15.0,
        resolve_dns: bool = False,
    ) -> None:
        self.transcript_url = (transcript_url or "").strip() or None
        self.transcript_type = (transcript_type or "").strip() or None
        self.rss_feed_url = (rss_feed_url or "").strip() or None
        self.episode_audio_url = (episode_audio_url or "").strip() or None
        self.episode_guid = (episode_guid or "").strip() or None
        self.episode_title = (episode_title or "").strip() or None
        self._client = client
        self.timeout_seconds = timeout_seconds
        self.resolve_dns = resolve_dns

    def fetch_tracks(
        self,
        url: str,
        *,
        external_media_id: str | None = None,
        audio_language_hint: str | None = None,
    ) -> list[TranscriptTrack]:
        del external_media_id
        candidate_link: PodcastTranscriptLink | None = None

        http_cm = (
            nullcontext(self._client)
            if self._client is not None
            else httpx.Client(
                timeout=self.timeout_seconds,
                follow_redirects=False,
                headers={"User-Agent": "ReaderPodBot/0.1 (+https://getreaderpod.app)"},
            )
        )
        with http_cm as http_client:
            if self.transcript_url:
                candidate_link = select_best_transcript_link(
                    [
                        PodcastTranscriptLink(
                            url=self.transcript_url,
                            mime_type=self.transcript_type or "",
                            language=audio_language_hint,
                        )
                    ],
                    preferred_language=audio_language_hint,
                    resolve_dns=self.resolve_dns,
                )
                if candidate_link is None:
                    raise UnsafeURLError(f"Unsafe publisher transcript URL: {self.transcript_url}")
            elif self.rss_feed_url:
                status, _ct, rss_xml = _fetch_safe_public_text(
                    self.rss_feed_url,
                    client=http_client,
                    timeout_seconds=self.timeout_seconds,
                    resolve_dns=self.resolve_dns,
                )
                if status in {404, 410}:
                    return []
                if status >= 400:
                    raise RuntimeError(f"RSS feed fetch failed with HTTP {status}")
                links = extract_rss_podcast_transcript_links(
                    rss_xml,
                    episode_audio_url=self.episode_audio_url or url,
                    episode_guid=self.episode_guid,
                    episode_title=self.episode_title,
                    base_url=self.rss_feed_url,
                )
                candidate_link = select_best_transcript_link(
                    links,
                    preferred_language=audio_language_hint,
                    resolve_dns=self.resolve_dns,
                )

            if candidate_link is None:
                return []

            status, resp_ct, body = _fetch_safe_public_text(
                candidate_link.url,
                client=http_client,
                timeout_seconds=self.timeout_seconds,
                resolve_dns=self.resolve_dns,
            )
        if status in {404, 410}:
            return []
        if status >= 400:
            raise RuntimeError(f"Publisher transcript fetch failed with HTTP {status}")

        segments = parse_publisher_transcript(
            body,
            content_type=candidate_link.mime_type or resp_ct,
            url=candidate_link.url,
        )
        if not segments:
            return []

        audio_lang = normalize_language_tag(audio_language_hint, default="und")
        transcript_lang = normalize_language_tag(candidate_link.language or audio_lang, default=audio_lang)
        return [
            TranscriptTrack(
                audio_language=audio_lang,
                transcript_language=transcript_lang,
                source_kind="rss_transcript",
                segments=segments,
                is_translated_track=is_translated_caption(audio_lang, transcript_lang),
                provider_name=self.provider_name,
            )
        ]


class FishAudioSTTAdapter:
    """Adapts `FishAudioSTTService` to `STTProvider` for `TranscriptResolver`."""

    provider_name = "fish_audio_transcribe_2_pro"

    def __init__(
        self,
        service: Any | None = None,
        *,
        allow_paid_fallback: bool = False,
        budget_cap_usd: float | None = None,
        use_direct_fish_fallback: bool = False,
    ) -> None:
        self._service = service
        self.allow_paid_fallback = allow_paid_fallback
        self.budget_cap_usd = budget_cap_usd
        self.use_direct_fish_fallback = use_direct_fish_fallback

    def transcribe(
        self,
        audio_url: str,
        *,
        audio_language_hint: str | None = None,
    ) -> TranscriptTrack:
        service = self._service
        if service is None:
            from apps.audio.tts_providers import FishAudioSTTService

            service = FishAudioSTTService()
        result = service.transcribe_audio_url(
            audio_url,
            language=audio_language_hint,
            allow_paid_fallback=self.allow_paid_fallback,
            budget_cap_usd=self.budget_cap_usd,
            use_direct_fish_fallback=self.use_direct_fish_fallback,
        )
        detected_lang = normalize_language_tag(result.get("language") or audio_language_hint, default="und")
        return TranscriptTrack(
            audio_language=detected_lang,
            transcript_language=detected_lang,
            source_kind="stt",
            segments=list(result.get("segments") or []),
            is_translated_track=False,
            provider_name=str(result.get("provider") or self.provider_name),
        )


@dataclass
class TranscriptQualityBar:
    """Minimum quality bar before falling back to STT."""

    min_segments: int = 1
    min_total_chars: int = 20


@dataclass
class TranscriptResolver:
    """Strict Transcript-First, STT Fallback resolver (ADR 0005 & Issue #7 read-only reuse)."""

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
        """Build a stable episode cache key independent of dynamic-ad/audio metadata drift.

        Once a transcript is lawfully written, ordinary origin changes or `audio_version_hash`
        drift MUST reuse the cached transcript read-only instead of busting cache or re-running STT.
        """
        del audio_version_hash
        identity = (external_media_id or "").strip() or _safe_canonical(canonical_url)
        return hashlib.sha256(identity.encode("utf-8")).hexdigest()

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
            except UnsafeURLError:
                raise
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

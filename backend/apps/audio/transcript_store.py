"""Read-only transcript reuse and write-once persistence backed by PG + R2 (Issue #7).

Invariants:
- Once a lawful transcript (publisher-supplied or approved commercial STT) is successfully written,
  subsequent opens or requests reuse it strictly read-only with zero RSS/origin/VTT/STT calls.
- Failed or empty attempts persist nothing so first-time retry works cleanly.
- Zone C private transcripts enforce strict `owner_user_id` tenant isolation (`assert_can_read_article`).
"""

from __future__ import annotations

from typing import Any, Sequence
from uuid import UUID

from django.db import transaction

from apps.extraction.locators import LOCATOR_TRANSCRIPT_RE, build_transcript_segments
from apps.extraction.models import TranscriptDocument
from apps.extraction.transcripts import clean_transcript_text, normalize_language_tag
from apps.library.models import CanonicalArticle
from apps.library.storage import TenantIsolationError, assert_can_read_article, content_store


def build_r2_transcript_key(
    *,
    article_id: UUID | str,
    content_version: int,
    visibility_zone: str,
    owner_user_id: UUID | str | None = None,
) -> str:
    """Generate Zone A vs. Zone C R2 key for a canonical transcript JSON object."""
    if visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC:
        return f"public-catalog/{article_id}/transcript_v{content_version}.json"
    if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE:
        if not owner_user_id:
            raise TenantIsolationError("Zone C private transcript requires owner_user_id")
        return f"private/{owner_user_id}/{article_id}/transcript_v{content_version}.json"
    raise ValueError(f"Unknown visibility_zone: {visibility_zone}")


def _normalize_persisted_segments(raw_segments: Sequence[dict[str, Any]]) -> list[dict[str, Any]]:
    cleaned: list[dict[str, Any]] = []
    for seg in raw_segments:
        if not isinstance(seg, dict):
            continue
        text = clean_transcript_text(str(seg.get("text", "")))
        if not text:
            continue
        start_ms = max(0, int(seg.get("start_ms", 0)))
        end_ms = max(start_ms, int(seg.get("end_ms", start_ms)))
        raw_speaker = seg.get("speaker")
        speaker = clean_transcript_text(str(raw_speaker)) if isinstance(raw_speaker, str) and raw_speaker.strip() else None
        cleaned.append(
            {
                "locator_id": str(seg.get("locator_id") or "").strip(),
                "start_ms": start_ms,
                "end_ms": end_ms,
                "speaker": speaker,
                "text": text,
            }
        )
    if not cleaned:
        return []
    built = build_transcript_segments(cleaned)
    out: list[dict[str, Any]] = []
    for raw_item, built_seg in zip(cleaned, built, strict=True):
        seg_dict = built_seg.to_dict()
        existing_loc = raw_item["locator_id"]
        if existing_loc and LOCATOR_TRANSCRIPT_RE.match(existing_loc):
            seg_dict["locator_id"] = existing_loc
        out.append(seg_dict)
    return out


def load_completed_transcript(
    article: CanonicalArticle,
    *,
    requesting_user_id: UUID | str,
) -> dict[str, Any] | None:
    """Read an already-completed transcript strictly read-only with tenant isolation.

    Returns `None` if no valid completed transcript has been written yet.
    Raises `TenantIsolationError` if the requesting user is unauthorized for a Zone C asset.
    """
    assert_can_read_article(
        visibility_zone=article.visibility_zone,
        owner_user_id=article.owner_user_id,
        requesting_user_id=requesting_user_id,
    )

    docs = TranscriptDocument.objects.filter(article=article).order_by("-created_at")
    for doc in docs:
        try:
            assert_can_read_article(
                visibility_zone=doc.visibility_zone,
                owner_user_id=doc.owner_user_id,
                requesting_user_id=requesting_user_id,
            )
        except TenantIsolationError:
            continue
        if not doc.r2_transcript_key:
            continue
        payload = content_store.get_json(doc.r2_transcript_key)
        if not isinstance(payload, dict):
            continue
        raw_segments = payload.get("segments")
        if not isinstance(raw_segments, list) or not raw_segments:
            continue
        segments = _normalize_persisted_segments(raw_segments)
        if not segments:
            continue
        text = str(payload.get("text") or "").strip() or " ".join(s["text"] for s in segments)
        duration_seconds = payload.get("duration_seconds")
        if duration_seconds is None and segments:
            max_end = max(int(s["end_ms"]) for s in segments)
            duration_seconds = round(max_end / 1000.0, 3) if max_end > 0 else None
        return {
            "provider": str(payload.get("provider") or doc.source_kind),
            "model": payload.get("model"),
            "routed_via": str(payload.get("routed_via") or "persisted_readonly"),
            "source_kind": doc.source_kind,
            "audio_language": doc.audio_language,
            "transcript_language": doc.transcript_language,
            "is_translated_track": bool(doc.is_translated_track),
            "language": doc.transcript_language,
            "duration_seconds": duration_seconds,
            "text": text,
            "segments": segments,
            "reused": True,
        }
    return None


def persist_completed_transcript(
    *,
    article: CanonicalArticle,
    requesting_user_id: UUID | str,
    segments: Sequence[dict[str, Any]],
    source_kind: str,
    audio_language: str | None = None,
    transcript_language: str | None = None,
    is_translated_track: bool = False,
    provider: str = "",
    model: str | None = None,
    routed_via: str = "",
    duration_seconds: float | None = None,
    text: str = "",
    audio_version_hash: str = "",
) -> dict[str, Any] | None:
    """Persist a completed transcript write-once; returns existing transcript untouched if already present."""
    existing = load_completed_transcript(article, requesting_user_id=requesting_user_id)
    if existing is not None:
        return existing

    normalized_segments = _normalize_persisted_segments(segments)
    if not normalized_segments:
        return None

    audio_lang = normalize_language_tag(audio_language or article.detected_language, default="en")
    transcript_lang = normalize_language_tag(transcript_language or audio_lang, default=audio_lang)
    full_text = (text or "").strip() or " ".join(s["text"] for s in normalized_segments)
    resolved_duration = duration_seconds
    if resolved_duration is None:
        max_end = max(int(s["end_ms"]) for s in normalized_segments)
        resolved_duration = round(max_end / 1000.0, 3) if max_end > 0 else None

    visibility_zone = article.visibility_zone
    owner_user_id = (
        article.owner_user_id
        if visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
        else None
    )
    r2_key = build_r2_transcript_key(
        article_id=article.id,
        content_version=article.content_version,
        visibility_zone=visibility_zone,
        owner_user_id=owner_user_id,
    )
    stored_payload: dict[str, Any] = {
        "schema_version": 1,
        "article_id": str(article.id),
        "content_version": int(article.content_version),
        "source_kind": source_kind,
        "audio_language": audio_lang,
        "transcript_language": transcript_lang,
        "is_translated_track": bool(is_translated_track),
        "provider": provider or source_kind,
        "model": model,
        "routed_via": routed_via or ("publisher" if source_kind == "rss_transcript" else "cloudflare_ai_gateway"),
        "duration_seconds": resolved_duration,
        "text": full_text,
        "segments": normalized_segments,
    }

    with transaction.atomic():
        # There is no transcript row to lock on first completion. Serialize on the
        # episode before touching its shared object key, then reuse the winner.
        episode = (
            CanonicalArticle.objects.select_for_update(no_key=True)
            .only("visibility_zone", "owner_user", "content_version")
            .get(pk=article.pk)
        )
        existing_after = load_completed_transcript(episode, requesting_user_id=requesting_user_id)
        if existing_after is not None:
            return existing_after
        if (
            episode.content_version != article.content_version
            or episode.visibility_zone != article.visibility_zone
            or episode.owner_user_id != article.owner_user_id
        ):
            # The result belongs to an earlier version or storage scope.
            return None
        content_store.put_json(r2_key, stored_payload)
        TranscriptDocument.objects.create(
            article=article,
            audio_language=audio_lang[:16],
            transcript_language=transcript_lang[:16],
            source_kind=source_kind,
            is_translated_track=bool(is_translated_track),
            audio_version_hash=(audio_version_hash or "")[:64],
            r2_transcript_key=r2_key,
            visibility_zone=visibility_zone,
            owner_user_id=owner_user_id,
        )

    return {
        "provider": stored_payload["provider"],
        "model": stored_payload["model"],
        "routed_via": stored_payload["routed_via"],
        "source_kind": source_kind,
        "audio_language": audio_lang,
        "transcript_language": transcript_lang,
        "is_translated_track": bool(is_translated_track),
        "language": transcript_lang,
        "duration_seconds": resolved_duration,
        "text": full_text,
        "segments": normalized_segments,
        "reused": False,
    }

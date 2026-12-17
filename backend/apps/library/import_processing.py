"""Shared asynchronous import extraction helpers.

The queue/workflow path and the synchronous compatibility import path must persist
extracted canonical content through the same storage and status transitions.
"""

from __future__ import annotations

from datetime import datetime
from typing import Any

from django.db import transaction
from django.db.models import Q
from django.utils import timezone

from apps.extraction.models import ImportJob
from apps.extraction.service import ContentExtractionService
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    build_r2_markdown_key,
    build_r2_sidecar_key,
    is_storage_read_error,
    parse_r2_article_key,
)

ARTICLE_EXTRACTION_UPDATE_FIELDS = [
    "title",
    "authors",
    "word_count",
    "detected_language",
    "access_state",
    "fallback_reason",
    "r2_content_key",
    "content_json",
    "content_format",
    "r2_markdown_key",
    "r2_sidecar_key",
    "content_sha256",
    "updated_at",
]

NON_TEXT_BLOCK_TYPES = frozenset({"image", "cover", "video", "divider"})


def article_has_stored_content(article: CanonicalArticle) -> bool:
    return bool(article.r2_markdown_key or article.r2_content_key or article.content_json)


def has_readable_text_blocks(blocks: list[dict[str, Any]]) -> bool:
    """Return True when at least one non-media block contains alphanumeric prose."""
    return any(
        isinstance(block, dict)
        and block.get("block_type") not in NON_TEXT_BLOCK_TYPES
        and any(character.isalnum() for character in str(block.get("plain_text") or ""))
        for block in blocks
    )


def stored_body_matches_article_edition(
    article: CanonicalArticle, body: dict[str, Any]
) -> bool:
    """Verify a stored body matches the article's current ID, owner, and edition."""
    expected_article_id = str(article.id)
    if (
        body.get("article_id") != expected_article_id
        or body.get("content_version") != article.content_version
    ):
        return False

    source = body.get("source")
    storage_key = body.get("storage_key")
    if source == "r2_markdown":
        try:
            expected_md_key = build_r2_markdown_key(
                article_id=article.id,
                content_version=article.content_version,
                visibility_zone=article.visibility_zone,
                owner_user_id=article.owner_user_id,
            )
            expected_sidecar_key = build_r2_sidecar_key(
                article_id=article.id,
                content_version=article.content_version,
                visibility_zone=article.visibility_zone,
                owner_user_id=article.owner_user_id,
            )
        except (TenantIsolationError, ValueError):
            return False
        if storage_key != expected_md_key:
            return False
        sidecar_key = body.get("sidecar_key")
        if sidecar_key and sidecar_key != expected_sidecar_key:
            return False
    elif source == "r2_json" and storage_key:
        key_meta = parse_r2_article_key(storage_key)
        if key_meta is not None:
            if (
                key_meta["article_id"] != expected_article_id
                or key_meta["content_version"] != article.content_version
            ):
                return False
            if article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE:
                if not article.owner_user_id or key_meta["owner_user_id"] != str(
                    article.owner_user_id
                ):
                    return False
            elif key_meta["owner_user_id"] is not None:
                return False

    return True


def unreadable_web_import_status(
    source_type: str, access_state: str, blocks: list[dict[str, Any]],
) -> tuple[str, str, str] | None:
    """Classify only web article results that cannot promise readable text."""
    if source_type != CanonicalArticle.SourceType.WEB:
        return None
    if access_state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT:
        return LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, "unsupported_format"
    is_full = access_state in {
        CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.AUTHORIZED_FULL,
    }
    if access_state == CanonicalArticle.AccessState.METADATA_ONLY or (
        is_full and not has_readable_text_blocks(blocks)
    ):
        return LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK, "content_not_ready"
    return None


def _normalize_article_authors(raw_authors: Any) -> list[str]:
    if not isinstance(raw_authors, list):
        return []
    result: list[str] = []
    for entry in raw_authors:
        if isinstance(entry, str) and entry.strip():
            result.append(entry.strip())
        elif isinstance(entry, dict):
            name = str(entry.get("name", "")).strip()
            if name:
                result.append(name)
    return result


def record_bodyless_web_verdict(
    article: CanonicalArticle,
    access_state: str,
    reason: str,
    *,
    title: str | None = None,
    authors: list[Any] | None = None,
    published_at: datetime | None = None,
    detected_language: str | None = None,
) -> None:
    """Persist extracted metadata and terminal access_state without clobbering any stored body."""
    state = (
        CanonicalArticle.AccessState.UNSUPPORTED_FORMAT
        if access_state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT
        else CanonicalArticle.AccessState.METADATA_ONLY
    )
    clean_title = (title or "").strip() or article.title
    normalized_authors = _normalize_article_authors(authors)
    clean_authors = normalized_authors if normalized_authors else list(article.authors or [])
    clean_language = (detected_language or "").strip() or article.detected_language or "en"
    clean_published_at = (
        published_at if isinstance(published_at, datetime) else article.published_at
    )
    clean_reason = reason[:64]

    if CanonicalArticle.objects.filter(
        Q(r2_content_key__isnull=True) | Q(r2_content_key=""),
        pk=article.pk,
        content_version=article.content_version,
        r2_markdown_key="",
        r2_sidecar_key="",
        content_json__isnull=True,
    ).update(
        title=clean_title,
        authors=clean_authors,
        published_at=clean_published_at,
        word_count=0,
        detected_language=clean_language,
        access_state=state,
        fallback_reason=clean_reason,
        updated_at=timezone.now(),
    ):
        article.title = clean_title
        article.authors = clean_authors
        article.published_at = clean_published_at
        article.word_count = 0
        article.detected_language = clean_language
        article.access_state = state
        article.fallback_reason = clean_reason


@transaction.atomic
def finish_unreadable_web_import(
    item: LibraryItem,
    job: ImportJob,
    outcome: tuple[str, str, str],
    *,
    provider: str,
    latency_ms: int | None = None,
    cost_units: float | None = None,
) -> ImportJob:
    item.import_status, job.status, job.error_category = outcome
    item.save(update_fields=["import_status"])
    job.provider_used = provider[:64]
    job.completed_at = job.completed_at or timezone.now()
    fields = ["status", "error_category", "provider_used", "completed_at"]
    if latency_ms is not None:
        job.latency_ms = max(0, int(latency_ms))
        fields.append("latency_ms")
    if cost_units is not None:
        job.cost_units = max(0.0, float(cost_units))
        fields.append("cost_units")
    job.save(update_fields=fields)
    return job


def mark_import_job_extracted(
    *,
    article: CanonicalArticle,
    item: LibraryItem,
    job: ImportJob,
    extraction_service: ContentExtractionService | None = None,
    allow_origin: bool = True,
) -> ImportJob:
    """Extract and persist canonical content, then apply terminal job/item states idempotently."""
    if article_has_stored_content(article):
        terminal_status: tuple[str, str] | None = None
        if article.source_type == CanonicalArticle.SourceType.WEB:
            body = None
            if article.access_state in {
                CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.AUTHORIZED_FULL,
            }:
                try:
                    body = article_content_repo.read_article_content(article, requesting_user_id=item.user_id)
                except TenantIsolationError:
                    body = None
                except Exception as exc:
                    if not is_storage_read_error(exc):
                        raise
                    return finish_unreadable_web_import(
                        item,
                        job,
                        (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, "stored_content_unavailable"),
                        provider=job.provider_used or "stored_body",
                    )
            if body is not None and not stored_body_matches_article_edition(article, body):
                body = None
            outcome = unreadable_web_import_status(
                article.source_type, article.access_state, (body or {}).get("blocks") or [],
            )
            if outcome is not None:
                return finish_unreadable_web_import(item, job, outcome, provider=job.provider_used or "stored_body")
        if article.access_state in {
            CanonicalArticle.AccessState.PUBLIC_FULL,
            CanonicalArticle.AccessState.AUTHORIZED_FULL,
        }:
            terminal_status = (LibraryItem.ImportStatus.READY, ImportJob.Status.COMPLETED)
        elif article.access_state in {
            CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        }:
            terminal_status = (LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK)
        elif article.access_state in {
            CanonicalArticle.AccessState.FETCH_FAILED,
            CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
        }:
            terminal_status = (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED)

        if terminal_status is not None:
            item.import_status = terminal_status[0]
            item.save(update_fields=["import_status"])
            job.status = terminal_status[1]
            if job.status == ImportJob.Status.FAILED:
                job.error_category = (article.fallback_reason or article.access_state)[:64]
            job.completed_at = job.completed_at or timezone.now()
            job.save(update_fields=["status", "error_category", "completed_at"])
            return job

    if not allow_origin:
        return finish_unreadable_web_import(
            item, job,
            (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, "TimeoutError"),
            provider="edge",
        )
    service = extraction_service or ContentExtractionService()
    extracted = service.extract(article.canonical_url)
    with transaction.atomic():
        if article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC:
            # Public bytes are shared across owners. A result which arrived
            # while this source was in flight must not be overwritten.
            article.refresh_from_db(from_queryset=CanonicalArticle.objects.select_for_update())
            if article_has_stored_content(article):
                return mark_import_job_extracted(article=article, item=item, job=job, allow_origin=False)
        return _persist_import_extraction(article, item, job, extracted)


def _persist_import_extraction(article: CanonicalArticle, item: LibraryItem, job: ImportJob, extracted) -> ImportJob:
    content_payload = extracted.to_content_payload(
        str(article.id), content_version=article.content_version
    )
    blocks = list(content_payload.get("blocks") or [])
    outcome = unreadable_web_import_status(article.source_type, extracted.access_state, blocks)
    if outcome is not None:
        record_bodyless_web_verdict(
            article,
            extracted.access_state,
            extracted.fallback_reason or outcome[2],
            title=getattr(extracted, "title", None),
            authors=getattr(extracted, "authors", None),
            detected_language=getattr(extracted, "detected_language", None),
        )
        return finish_unreadable_web_import(
            item,
            job,
            outcome,
            provider=extracted.provider_used or "content_extraction",
            latency_ms=extracted.latency_ms,
            cost_units=extracted.cost_units,
        )
    article_content_repo.write_article_content(
        article,
        blocks=blocks,
        detected_language=extracted.detected_language or "en",
        save_article=False,
    )

    article.title = extracted.title or article.title
    article.authors = extracted.authors or []
    article.word_count = extracted.word_count
    article.detected_language = extracted.detected_language or "en"
    article.access_state = extracted.access_state
    article.fallback_reason = extracted.fallback_reason
    article.save(update_fields=ARTICLE_EXTRACTION_UPDATE_FIELDS)

    extracted_transcript = getattr(extracted, "transcript", None)
    if extracted_transcript is not None and extracted_transcript.segments:
        from apps.audio.transcript_store import persist_completed_transcript

        persist_completed_transcript(
            article=article,
            requesting_user_id=article.owner_user_id or item.user_id,
            segments=[seg.to_dict() for seg in extracted_transcript.segments],
            source_kind=extracted_transcript.source_kind,
            audio_language=extracted_transcript.audio_language,
            transcript_language=extracted_transcript.transcript_language,
            is_translated_track=extracted_transcript.is_translated_track,
            provider=extracted_transcript.provider_name or extracted_transcript.source_kind,
            audio_version_hash=extracted_transcript.audio_version_hash,
        )

    if extracted.access_state in {
        CanonicalArticle.AccessState.FETCH_FAILED,
        CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
    }:
        item.import_status = LibraryItem.ImportStatus.FAILED
        job.status = ImportJob.Status.FAILED
        job.error_category = (extracted.fallback_reason or extracted.access_state)[:64]
    elif extracted.access_state in (
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
    ):
        item.import_status = LibraryItem.ImportStatus.FALLBACK
        job.status = ImportJob.Status.FALLBACK
    else:
        item.import_status = LibraryItem.ImportStatus.READY
        job.status = ImportJob.Status.COMPLETED

    item.save(update_fields=["import_status"])
    job.provider_used = (extracted.provider_used or "content_extraction")[:64]
    job.latency_ms = max(0, int(extracted.latency_ms or 0))
    job.cost_units = max(0.0, float(extracted.cost_units or 0.0))
    job.completed_at = timezone.now()
    job.save(
        update_fields=[
            "status",
            "provider_used",
            "error_category",
            "latency_ms",
            "cost_units",
            "completed_at",
        ]
    )
    return job

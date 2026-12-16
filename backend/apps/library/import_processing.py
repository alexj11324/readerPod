"""Shared asynchronous import extraction helpers.

The queue/workflow path and the synchronous compatibility import path must persist
extracted canonical content through the same storage and status transitions.
"""

from __future__ import annotations

from typing import Any

from botocore.exceptions import BotoCoreError, ClientError
from django.db import transaction
from django.db.models import Q
from django.utils import timezone

from apps.extraction.models import ImportJob
from apps.extraction.service import ContentExtractionService
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import TenantIsolationError, article_content_repo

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


def article_has_stored_content(article: CanonicalArticle) -> bool:
    return bool(article.r2_markdown_key or article.r2_content_key or article.content_json)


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
    has_readable_text = any(
        block.get("block_type") not in {"image", "cover", "video", "divider"}
        and any(character.isalnum() for character in str(block.get("plain_text") or ""))
        for block in blocks
    )
    if access_state == CanonicalArticle.AccessState.METADATA_ONLY or (is_full and not has_readable_text):
        return LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK, "content_not_ready"
    return None


def record_bodyless_web_verdict(article: CanonicalArticle, access_state: str, reason: str) -> None:
    """Record a failed first capture without touching a populated or restricted article."""
    if article.access_state not in {
        CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.METADATA_ONLY,
    }:
        return
    state = (
        CanonicalArticle.AccessState.UNSUPPORTED_FORMAT
        if access_state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT
        else CanonicalArticle.AccessState.METADATA_ONLY
    )
    if CanonicalArticle.objects.filter(
        Q(r2_content_key__isnull=True) | Q(r2_content_key=""),
        pk=article.pk,
        access_state=article.access_state,
        content_version=article.content_version,
        r2_markdown_key="",
        r2_sidecar_key="",
        content_json__isnull=True,
    ).update(access_state=state, fallback_reason=reason, updated_at=timezone.now()):
        article.access_state = state
        article.fallback_reason = reason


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
                except (BotoCoreError, ClientError, OSError, ValueError, TypeError, AttributeError):
                    return finish_unreadable_web_import(
                        item,
                        job,
                        (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, "stored_content_unavailable"),
                        provider=job.provider_used or "stored_body",
                    )
            if body is not None and (
                body.get("article_id") != str(article.id)
                or body.get("content_version") != article.content_version
            ):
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

    service = extraction_service or ContentExtractionService()
    extracted = service.extract(article.canonical_url)
    content_payload = extracted.to_content_payload(
        str(article.id), content_version=article.content_version
    )
    blocks = list(content_payload.get("blocks") or [])
    outcome = unreadable_web_import_status(article.source_type, extracted.access_state, blocks)
    if outcome is not None:
        record_bodyless_web_verdict(article, extracted.access_state, outcome[2])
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

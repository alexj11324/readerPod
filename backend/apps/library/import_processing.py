"""Shared asynchronous import extraction helpers.

The queue/workflow path and the synchronous compatibility import path must persist
extracted canonical content through the same storage and status transitions.
"""

from __future__ import annotations

from django.utils import timezone

from apps.extraction.models import ImportJob
from apps.extraction.service import ContentExtractionService
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import article_content_repo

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
    article_content_repo.write_article_content(
        article,
        blocks=list(content_payload.get("blocks") or []),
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

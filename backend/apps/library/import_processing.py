"""Shared asynchronous import extraction helpers.

The queue/workflow path and the synchronous compatibility import path must persist
extracted canonical content through the same storage and status transitions.
"""

from __future__ import annotations

import os
import re
from contextlib import ExitStack
from datetime import datetime
from typing import Any

from django.conf import settings
from django.db import transaction
from django.db.models import Q, QuerySet
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.extraction.locators import (
    ALLOWED_BLOCK_TYPES,
    LOCATOR_ANY_RE,
    LOCATOR_BLOCK_RE,
    build_content_blocks,
)
from apps.extraction.markdown_content import CONTENT_FORMAT_MARKDOWN_V1, sha256_text
from apps.extraction.models import ImportJob
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.service import (
    ContentExtractionService,
    ExtractedContent,
    _is_unsupported_url_or_mime,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    build_r2_markdown_key,
    build_r2_sidecar_key,
    is_failed_fetch,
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
EXTENSION_IMPORT_PROVIDERS = frozenset({"authorized_dom", "url_only"})
CJK_CHAR_RE = re.compile(r"[\u4e00-\u9fff]")


class StorageWriteError(RuntimeError):
    """Raised when persisting canonical content to R2/object storage fails."""


def is_storage_write_error(exc: Exception) -> bool:
    return isinstance(exc, StorageWriteError)


def is_django_public_web_scraping_disabled() -> bool:
    """Return True when production Edge SSOT seals off direct Django public web HTML scraping."""
    raw = os.environ.get("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING")
    if raw is not None:
        return raw.strip().lower() in {"1", "true", "yes"}
    return bool(getattr(settings, "DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", False))


def infer_language_from_blocks(blocks: list[dict[str, Any]], fallback_title: str = "") -> str:
    sample = " ".join(str(b.get("plain_text", "")) for b in blocks[:20]) or fallback_title
    if not sample.strip():
        return "en"
    cjk_count = len(CJK_CHAR_RE.findall(sample))
    return "zh-Hans" if cjk_count >= max(8, int(len(sample) * 0.12)) else "en"


def compute_word_count_from_blocks(blocks: list[dict[str, Any]]) -> int:
    total = 0
    for blk in blocks:
        if blk.get("block_type") in ("image", "cover", "video", "divider"):
            continue
        text = str(blk.get("plain_text", "")).strip()
        if not text:
            continue
        cjk = len(CJK_CHAR_RE.findall(text))
        latin = len(re.findall(r"[A-Za-z0-9]+", text))
        total += cjk + latin
    return total


def bound_import_item(user: UserProfile, key: str) -> LibraryItem | None:
    return LibraryItem.objects.select_related("article").only(
        "user_id", "idempotency_key", "saved_at", "saved_via",
        "article__canonical_url", "article__source_type", "article__visibility_zone",
    ).filter(
        user=user, idempotency_key=key,
    ).first()


def _preserve_import_binding(item: LibraryItem) -> ImportJob:
    """Older saves can hold the only record of the key. Never infer its route from a retry."""
    article = item.article
    if item.saved_via == "browser_extension":
        provider = "authorized_dom" if article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE else "url_only"
    else:
        provider = f"existing_{item.saved_via}"
    receipt, _ = ImportJob.objects.get_or_create(
        user_id=item.user_id, idempotency_key=item.idempotency_key,
        defaults={
            "submitted_url": article.canonical_url, "source_type": article.source_type,
            "provider_used": provider,
            "status": ImportJob.Status.COMPLETED, "completed_at": item.saved_at,
        },
    )
    return receipt


def reserve_import_job(
    user: UserProfile, key: str, canonical_url: str, source_type: str, *, provider: str = "",
) -> tuple[ImportJob, bool]:
    """Reserve the same owner/key pair for both import routes before creating a save."""
    bound = bound_import_item(user, key)
    if bound is not None:
        return _preserve_import_binding(bound), False
    return ImportJob.objects.get_or_create(
        user=user, idempotency_key=key,
        defaults={"submitted_url": canonical_url, "source_type": source_type, "provider_used": provider},
    )


def matching_import_items(
    user: UserProfile, canonical_url: str, url_hash: str, *, private: bool,
) -> QuerySet[LibraryItem]:
    return LibraryItem.objects.select_related("article").filter(
        user=user, article__canonical_url=canonical_url, article__url_hash=url_hash,
        article__visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE if private else CanonicalArticle.VisibilityZone.PUBLIC,
        article__owner_user=user if private else None,
    )


def delete_library_item_records(
    item: LibraryItem, user: UserProfile, *, pending: ExitStack | None = None,
) -> list[str] | None:
    article = item.article
    owned = article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE and article.owner_user_id == user.pk
    if owned:
        # Serialize with authorized captures before snapshotting the last edition.
        article = CanonicalArticle.objects.select_for_update().filter(
            pk=article.pk, owner_user=user, visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        ).first()
        if article is None:  # A concurrent deletion already removed this edition and its saves.
            return
    if item.idempotency_key and (owned or (
        article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC and article.owner_user_id is None
    )):
        _preserve_import_binding(item)
    item.delete()
    if owned and not LibraryItem.objects.filter(article=article).exists():
        related = article_content_repo.private_article_artifacts(article)
        article_content_repo.delete_private_objects(article.pk, user.pk, related, pending=pending)
        article.delete()
        return related
    return None


def article_has_stored_content(article: CanonicalArticle) -> bool:
    return bool(article.r2_markdown_key or article.r2_content_key or article.content_json or article.content_sha256)


def article_stored_content_filter() -> Q:
    """Check persistence markers without loading the stored body into an import probe."""
    return (
        Q(r2_markdown_key__gt="") | Q(r2_content_key__gt="") | Q(content_sha256__gt="")
        | (Q(content_json__isnull=False) & ~Q(content_json={}))
    )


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


def unreadable_import_status(
    source_type: str, access_state: str, blocks: list[dict[str, Any]],
    fallback_reason: str | None, http_status: int | None = None,
) -> tuple[str, str, str] | None:
    """Reject failed responses for every source, and unreadable web articles."""
    if is_failed_fetch(access_state, fallback_reason):
        reason = fallback_reason or access_state
        if http_status is not None and http_status >= 300:
            reason = f"http_{http_status}"
        if access_state == CanonicalArticle.AccessState.PAYWALL_PREVIEW:
            return LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK, reason[:64]
        return LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, reason[:64]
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
    empty_edition = CanonicalArticle.objects.filter(
        Q(r2_content_key__isnull=True) | Q(r2_content_key=""),
        pk=article.pk,
        content_version=article.content_version,
        r2_markdown_key="",
        r2_sidecar_key="",
        content_json__isnull=True,
    )
    if is_failed_fetch(access_state, reason):
        # Leave publisher metadata intact, including updates made during the fetch.
        empty_edition.update(
            access_state=access_state, fallback_reason=reason[:64], updated_at=timezone.now()
        )
        article.refresh_from_db()
        return

    state = (
        access_state
        if access_state
        in {
            CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
            CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        }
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

    if empty_edition.update(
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
    original_key, original_status, attempt = item.idempotency_key, item.import_status, job.retry_count
    item.refresh_from_db(from_queryset=LibraryItem.objects.select_for_update())
    job.refresh_from_db(from_queryset=ImportJob.objects.select_for_update())
    if job.retry_count != attempt:
        return job
    # A newer authorized capture may have won while the old HTTP request was in flight.
    item_status, job.status, job.error_category = outcome
    if item.idempotency_key == original_key and item.import_status == original_status:
        item.import_status = item_status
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


def _reuse_stored_import(article: CanonicalArticle, item: LibraryItem, job: ImportJob) -> ImportJob:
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
        outcome = unreadable_import_status(
            article.source_type, article.access_state, (body or {}).get("blocks") or [],
            article.fallback_reason,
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

    return finish_unreadable_web_import(
        item, job, (LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK, "content_not_ready"),
        provider="stored_body",
    )


@transaction.atomic
def apply_preextracted_content(
    article: CanonicalArticle,
    item: LibraryItem,
    job: ImportJob,
    preextracted: Any,
) -> bool:
    """Persist canonical Edge-extracted Markdown/blocks directly into DB & R2 (ADR-0019 SSOT)."""
    article.refresh_from_db(from_queryset=CanonicalArticle.objects.select_for_update())
    if article_has_stored_content(article):
        return False

    def retain_unreadable_attempt(blocks: list[dict[str, Any]]) -> bool:
        outcome = unreadable_import_status(
            article.source_type, preextracted.access_state, blocks, preextracted.fallback_reason
        )
        if outcome is None:
            return False
        record_bodyless_web_verdict(
            article,
            preextracted.access_state,
            preextracted.fallback_reason or outcome[2],
            title=preextracted.title,
            authors=_normalize_article_authors(preextracted.authors),
            published_at=preextracted.published_at,
            detected_language=preextracted.detected_language,
        )
        finish_unreadable_web_import(
            item, job, outcome, provider=preextracted.extractor_provider or "edge_preextracted"
        )
        return True  # Terminal evidence for this attempt; do not start a second extraction.

    def persist_bodyless_empty_blocks() -> bool:
        """Exhaustively handle empty extracted blocks without EVER falling through to write_article_content."""
        state = preextracted.access_state
        provider = preextracted.extractor_provider or "edge_preextracted"
        if state in (
            CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        ):
            reason = (preextracted.fallback_reason or state)[:64]
            outcome = (LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK, reason)
        elif state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT:
            reason = (preextracted.fallback_reason or "unsupported_format")[:64]
            outcome = (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, reason)
        elif state == CanonicalArticle.AccessState.METADATA_ONLY:
            reason = (preextracted.fallback_reason or "content_not_ready")[:64]
            outcome = (LibraryItem.ImportStatus.FALLBACK, ImportJob.Status.FALLBACK, reason)
        elif state == CanonicalArticle.AccessState.FETCH_FAILED:
            reason = (preextracted.fallback_reason or "fetch_failed")[:64]
            outcome = (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, reason)
        else:
            return retain_unreadable_attempt([])
        record_bodyless_web_verdict(
            article,
            state,
            reason,
            title=preextracted.title,
            authors=_normalize_article_authors(preextracted.authors),
            published_at=preextracted.published_at,
            detected_language=preextracted.detected_language,
        )
        finish_unreadable_web_import(item, job, outcome, provider=provider)
        return True

    if preextracted.access_state in (
        CanonicalArticle.AccessState.METADATA_ONLY,
        CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
        CanonicalArticle.AccessState.FETCH_FAILED,
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
    ) and retain_unreadable_attempt([]):
        return True

    use_markdown = (
        preextracted.content_format == CONTENT_FORMAT_MARKDOWN_V1
        and preextracted.markdown_body is not None
        and bool(preextracted.markdown_body.strip())
    )
    if use_markdown and preextracted.content_sha256:
        normalized_md = preextracted.markdown_body.replace("\r\n", "\n").replace("\r", "\n")
        if sha256_text(normalized_md) != preextracted.content_sha256.strip().lower():
            # Fail closed on checksum mismatch if no blocks fallback is available
            use_markdown = False

    if use_markdown:
        from apps.extraction.markdown_content import parse_markdown_to_canonical_document

        parsed_doc = parse_markdown_to_canonical_document(
            preextracted.markdown_body or "",
            sidecar=preextracted.sidecar,
        )
        if retain_unreadable_attempt(parsed_doc["blocks"]):
            return True
        if not parsed_doc["blocks"]:
            return persist_bodyless_empty_blocks()
        detected_lang_pre = (
            preextracted.detected_language.strip()
            if preextracted.detected_language and preextracted.detected_language.strip()
            else infer_language_from_blocks(
                parsed_doc["blocks"], preextracted.title or article.title
            )
        )
        try:
            written = article_content_repo.write_article_content(
                article,
                markdown_body=preextracted.markdown_body,
                sidecar=preextracted.sidecar,
                detected_language=detected_lang_pre,
                save_article=False,
            )
        except TenantIsolationError:
            raise
        except Exception as exc:
            raise StorageWriteError(f"Failed to write preextracted markdown content: {exc}") from exc
        serialized_blocks = written["blocks"]
    else:
        raw_blocks = []
        for blk in preextracted.blocks:
            if blk.block_type not in ALLOWED_BLOCK_TYPES:
                continue
            raw_entry: dict[str, Any] = {
                "block_type": blk.block_type,
                "plain_text": blk.plain_text,
                "level": blk.level,
                "media_ref": blk.media_ref,
                "rich_spans": [sp.model_dump() for sp in blk.rich_spans] if blk.rich_spans else [],
            }
            for meta_key in ("video_url", "embed_url", "duration_seconds", "provider", "type"):
                val = getattr(blk, meta_key, None)
                if val is not None:
                    raw_entry[meta_key] = val
            raw_blocks.append(raw_entry)

        if not raw_blocks:
            return persist_bodyless_empty_blocks()

        built_blocks = build_content_blocks(raw_blocks)
        serialized_blocks = []
        for idx, built in enumerate(built_blocks):
            block_dict = built.to_dict()
            # Preserve Edge-computed locator_id if it already conforms to canonical locator format
            incoming_locator = (
                preextracted.blocks[idx].locator_id if idx < len(preextracted.blocks) else None
            )
            if incoming_locator and (
                LOCATOR_BLOCK_RE.match(incoming_locator) or LOCATOR_ANY_RE.match(incoming_locator)
            ):
                block_dict["locator_id"] = incoming_locator
            for meta_key in ("video_url", "embed_url", "duration_seconds", "provider", "type"):
                if meta_key in raw_blocks[idx]:
                    block_dict[meta_key] = raw_blocks[idx][meta_key]
            serialized_blocks.append(block_dict)

        if retain_unreadable_attempt(serialized_blocks):
            return True
        detected_lang_pre = (
            preextracted.detected_language.strip()
            if preextracted.detected_language and preextracted.detected_language.strip()
            else infer_language_from_blocks(serialized_blocks, preextracted.title or article.title)
        )
        try:
            written = article_content_repo.write_article_content(
                article,
                blocks=serialized_blocks,
                detected_language=detected_lang_pre,
                save_article=False,
            )
        except TenantIsolationError:
            raise
        except Exception as exc:
            raise StorageWriteError(f"Failed to write preextracted block content: {exc}") from exc
        serialized_blocks = written["blocks"]

    detected_language = (
        preextracted.detected_language.strip()
        if preextracted.detected_language and preextracted.detected_language.strip()
        else infer_language_from_blocks(serialized_blocks, preextracted.title or article.title)
    )
    word_count = (
        int(preextracted.word_count)
        if preextracted.word_count is not None and preextracted.word_count >= 0
        else compute_word_count_from_blocks(serialized_blocks)
    )

    article.title = (preextracted.title or "").strip() or article.title
    article.authors = _normalize_article_authors(preextracted.authors)
    if preextracted.published_at is not None:
        article.published_at = preextracted.published_at
    article.word_count = word_count
    article.detected_language = detected_language
    article.access_state = preextracted.access_state
    article.fallback_reason = preextracted.fallback_reason
    if isinstance(article.content_json, dict):
        article.content_json["detected_language"] = detected_language
    article.save(
        update_fields=[
            "title",
            "authors",
            "published_at",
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
    )

    if preextracted.access_state in (
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
    ):
        item.import_status = LibraryItem.ImportStatus.FALLBACK
        job.status = ImportJob.Status.FALLBACK
    else:
        item.import_status = LibraryItem.ImportStatus.READY
        job.status = ImportJob.Status.COMPLETED
    item.save(update_fields=["import_status"])
    job.provider_used = (preextracted.extractor_provider or "edge_preextracted")[:64]
    job.completed_at = timezone.now()
    job.save(update_fields=["status", "provider_used", "error_category", "completed_at"])
    return True


def mark_import_job_extracted(
    *,
    article: CanonicalArticle,
    item: LibraryItem,
    job: ImportJob,
    extraction_service: ContentExtractionService | None = None,
    preextracted_content: Any | None = None,
) -> ImportJob:
    """Extract and persist canonical content, then apply terminal job/item states idempotently."""
    # 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
    article.refresh_from_db()
    if article_has_stored_content(article):
        return _reuse_stored_import(article, item, job)

    if preextracted_content is not None:
        persisted = False
        try:
            persisted = apply_preextracted_content(
                article=article,
                item=item,
                job=job,
                preextracted=preextracted_content,
            )
        except Exception as exc:
            if is_storage_write_error(exc):
                raise
            article.refresh_from_db()
            persisted = False
        if persisted:
            job.refresh_from_db()
            return job
        article.refresh_from_db()
        if article_has_stored_content(article):
            return _reuse_stored_import(article, item, job)

    if (
        extraction_service is None
        and article.source_type == CanonicalArticle.SourceType.WEB
        and article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
        and is_django_public_web_scraping_disabled()
    ):
        with transaction.atomic():
            article.refresh_from_db(from_queryset=CanonicalArticle.objects.select_for_update())
            if article_has_stored_content(article):
                return _reuse_stored_import(article, item, job)
            policy = evaluate_extraction_policy(article.canonical_url or article.source_domain)
            if policy.decision == "blocklisted":
                record_bodyless_web_verdict(
                    article,
                    CanonicalArticle.AccessState.PAYWALL_PREVIEW,
                    "domain_blocklisted",
                )
                return finish_unreadable_web_import(
                    item,
                    job,
                    (
                        LibraryItem.ImportStatus.FALLBACK,
                        ImportJob.Status.FALLBACK,
                        "domain_blocklisted",
                    ),
                    provider="domain_blocklist",
                )
            if policy.decision == "paywall_handoff":
                record_bodyless_web_verdict(
                    article,
                    CanonicalArticle.AccessState.PAYWALL_PREVIEW,
                    "paywall_allowlist_handoff",
                )
                return finish_unreadable_web_import(
                    item,
                    job,
                    (
                        LibraryItem.ImportStatus.FALLBACK,
                        ImportJob.Status.FALLBACK,
                        "paywall_allowlist_handoff",
                    ),
                    provider="paywall_allowlist",
                )
            if _is_unsupported_url_or_mime(article.canonical_url, ""):
                record_bodyless_web_verdict(
                    article,
                    CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
                    "unsupported_mime",
                )
                return finish_unreadable_web_import(
                    item,
                    job,
                    (
                        LibraryItem.ImportStatus.FAILED,
                        ImportJob.Status.FAILED,
                        "unsupported_format",
                    ),
                    provider="edge_ssot_required",
                )
            record_bodyless_web_verdict(
                article,
                CanonicalArticle.AccessState.FETCH_FAILED,
                "edge_preextraction_required",
            )
            return finish_unreadable_web_import(
                item,
                job,
                (
                    LibraryItem.ImportStatus.FAILED,
                    ImportJob.Status.FAILED,
                    "edge_preextraction_required",
                ),
                provider="edge_ssot_required",
            )

    service = extraction_service or ContentExtractionService()
    extracted = service.extract(article.canonical_url)
    # Another initial acquisition may have published while this request was in flight.
    with transaction.atomic():
        article.refresh_from_db(from_queryset=CanonicalArticle.objects.select_for_update())
        if article_has_stored_content(article):
            return _reuse_stored_import(article, item, job)
        content_payload = extracted.to_content_payload(
            str(article.id), content_version=article.content_version
        )
        blocks = list(content_payload.get("blocks") or [])
        outcome = unreadable_import_status(
            article.source_type, extracted.access_state, blocks,
            extracted.fallback_reason, getattr(extracted, "http_status", None),
        )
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
        return _publish_extraction(article, item, job, extracted, blocks)


def _publish_extraction(
    article: CanonicalArticle, item: LibraryItem, job: ImportJob,
    extracted: ExtractedContent, blocks: list[dict[str, Any]],
) -> ImportJob:
    try:
        article_content_repo.write_article_content(
            article,
            blocks=blocks,
            detected_language=extracted.detected_language or "en",
            save_article=False,
        )
    except TenantIsolationError:
        raise
    except Exception as exc:
        raise StorageWriteError(f"Failed to write extracted article content: {exc}") from exc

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

    if extracted.access_state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT:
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

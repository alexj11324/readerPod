import base64
import hmac
import ipaddress
import json
import os
import re
from datetime import datetime
from typing import Annotated, Any, Literal
from urllib.parse import urlsplit
from uuid import UUID

from django.db import IntegrityError, transaction
from django.db.models import Max, Q
from django.http import JsonResponse
from django.utils import timezone
from ninja import Header, Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.auth import ExistingClerkBearerAuth, _extract_header, _get_worker_shared_secret
from apps.accounts.models import UserProfile
from apps.extraction.locators import (
    ALLOWED_BLOCK_TYPES,
    LOCATOR_ANY_RE,
    LOCATOR_BLOCK_RE,
    build_content_blocks,
)
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_JSON_V1,
    CONTENT_FORMAT_MARKDOWN_V1,
    sha256_text,
)
from apps.extraction.models import ImportJob, LibraryOriginAttempt, TranscriptDocument
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.import_processing import (
    article_has_stored_content,
    finish_unreadable_web_import,
    has_readable_text_blocks,
    mark_import_job_extracted,
    record_bodyless_web_verdict,
    stored_body_matches_article_edition,
    unreadable_web_import_status,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.reading import (
    ProgressConflict,
    apply_reading_change,
    completed_items,
    completion_fields,
)
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    assert_can_read_article,
    content_store,
    is_storage_read_error,
)
from apps.sync.service import append_direct_progress, lock_change_stream, reading_projection

router = Router(tags=["library"])

READING_WPM = 225
DEFAULT_PAGE_SIZE = 20
MAX_PAGE_SIZE = 100

SourceTypeLiteral = Literal[
    "web", "x_post", "x_article", "wechat", "youtube", "podcast", "pdf", "epub"
]
LibraryStateLiteral = Literal["inbox", "queue", "archive"]
SavedViaRequestLiteral = Literal["manual", "share_extension", "authorized_web"]
SavedViaLiteral = Literal["manual", "share_extension", "authorized_web", "rss", "file_import"]
ImportStatusLiteral = Literal["queued", "processing", "ready", "fallback", "failed"]
ImportJobStatusLiteral = Literal["queued", "fetching", "parsing", "completed", "fallback", "failed"]
AccessStateLiteral = Literal[
    "public_full",
    "metadata_only",
    "authorized_full",
    "paywall_preview",
    "partial_extraction",
    "fetch_failed",
    "unsupported_format",
]
ReadStatusLiteral = Literal["unread", "in_progress", "read"]
SortLiteral = Literal["manual", "date_added", "length", "publish_date"]
BulkActionLiteral = Literal["archive", "queue", "delete", "add_tags", "remove_tags"]
BlockTypeLiteral = Literal[
    "heading",
    "paragraph",
    "blockquote",
    "list_item",
    "code",
    "table",
    "formula",
    "image",
    "cover",
    "video",
    "tweet",
    "divider",
]
TranscriptSourceKindLiteral = Literal[
    "manual_caption",
    "auto_caption",
    "rss_transcript",
    "authorized_provider",
    "stt",
]


class ErrorResponseSchema(Schema):
    code: str
    message: str
    request_id: str | None = None


class ArticleSummarySchema(Schema):
    id: UUID
    source_type: SourceTypeLiteral
    canonical_url: str
    source_domain: str
    title: str
    authors: list[str]
    published_at: datetime | None = None
    detected_language: str
    access_state: AccessStateLiteral
    fallback_reason: str | None = None
    word_count: int
    duration_seconds: int | None = None
    content_version: int


class LibraryItemSchema(Schema):
    id: UUID
    article_id: UUID
    state: LibraryStateLiteral
    queue_order: float
    is_pinned: bool
    is_favorite: bool
    tags: list[str]
    note: str
    progress_locator_id: str | None = None
    progress_ratio: float
    is_completed: bool
    read_revision: int
    saved_via: SavedViaLiteral
    import_status: ImportStatusLiteral
    saved_at: datetime
    article: ArticleSummarySchema


class RichSpanSchema(Schema):
    start: int
    end: int
    kind: Literal["bold", "italic", "code", "strike", "link"]
    href: str | None = None


class PreextractedBlockSchema(Schema):
    locator_id: str | None = None
    position: int | None = None
    block_type: BlockTypeLiteral
    level: int | None = None
    plain_text: str = ""
    media_ref: str | None = None
    rich_spans: list[RichSpanSchema] = Field(default_factory=list)
    video_url: str | None = None
    embed_url: str | None = None
    duration_seconds: int | None = None
    provider: str | None = None
    type: str | None = None


class PreextractedContentSchema(Schema):
    title: str | None = None
    authors: list[str] = Field(default_factory=list)
    published_at: datetime | None = None
    detected_language: str | None = None
    access_state: AccessStateLiteral = "public_full"
    fallback_reason: str | None = None
    word_count: int | None = None
    hero_image_url: str | None = None
    extractor_provider: str | None = None
    content_format: str | None = None
    markdown_body: str | None = None
    content_sha256: str | None = None
    sidecar: dict[str, Any] | None = None
    blocks: list[PreextractedBlockSchema] = Field(default_factory=list)


class ImportRequestSchema(Schema):
    url: str
    saved_via: SavedViaRequestLiteral
    tags: list[str] = Field(default_factory=list)
    note: str = Field(default="", max_length=4000)
    x_save_mode: Literal["post", "linked_article"] | None = None
    original_url: str | None = None
    preextracted_content: PreextractedContentSchema | None = None


class ImportResponseSchema(Schema):
    deduplicated: bool
    import_job_id: UUID | None = None
    library_item: LibraryItemSchema


class ImportJobSchema(Schema):
    id: UUID
    status: ImportJobStatusLiteral
    source_type: SourceTypeLiteral
    provider_used: str | None = None
    error_category: str | None = None
    created_at: datetime
    completed_at: datetime | None = None


class LibraryItemListResponseSchema(Schema):
    items: list[LibraryItemSchema]
    next_cursor: str | None = None


class UpdateLibraryItemRequestSchema(Schema):
    state: LibraryStateLiteral | None = None
    queue_order: float | None = None
    is_pinned: bool | None = None
    is_favorite: bool | None = None
    tags: list[str] | None = None
    note: str | None = Field(default=None, max_length=4000)
    progress_locator_id: str | None = None
    progress_ratio: float | None = Field(default=None, ge=0.0, le=1.0, strict=True)
    read_action: Literal["mark_read", "mark_unread"] | None = None
    read_revision: int | None = Field(default=None, ge=0, strict=True)


class BulkLibraryActionRequestSchema(Schema):
    item_ids: list[UUID] = Field(min_length=1, max_length=200)
    action: BulkActionLiteral
    tags: list[str] = Field(default_factory=list)


class BulkLibraryActionResponseSchema(Schema):
    updated_count: int


class ContentBlockSchema(Schema):
    locator_id: str
    position: int
    block_type: BlockTypeLiteral
    level: int | None = None
    plain_text: str
    media_ref: str | None = None
    rich_spans: list[RichSpanSchema] = Field(default_factory=list)


class TranscriptSegmentSchema(Schema):
    locator_id: str
    start_ms: int
    end_ms: int
    speaker: str | None = None
    text: str


class TranscriptPayloadSchema(Schema):
    audio_language: str
    transcript_language: str
    source_kind: TranscriptSourceKindLiteral
    is_translated_track: bool
    segments: list[TranscriptSegmentSchema]


class ArticleContentPayloadSchema(Schema):
    schema_version: Literal[1] = 1
    article_id: UUID
    content_version: int
    detected_language: str
    blocks: list[ContentBlockSchema]
    transcript: TranscriptPayloadSchema | None = None
    content_format: str | None = None
    markdown_body: str | None = None
    content_sha256: str | None = None
    sidecar: dict[str, Any] | None = None


CJK_CHAR_RE = re.compile(r"[\u4e00-\u9fff]")


def _can_trust_preextracted_content(request: Any) -> bool:
    """Only accept pre-extracted Zone A content from trusted Edge Worker calls when a shared secret is configured."""
    expected_secret = _get_worker_shared_secret()
    if not expected_secret:
        return True
    provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
    return bool(provided_secret) and hmac.compare_digest(provided_secret, expected_secret)


def _infer_language_from_blocks(blocks: list[dict[str, Any]], fallback_title: str = "") -> str:
    sample = " ".join(str(b.get("plain_text", "")) for b in blocks[:20]) or fallback_title
    if not sample.strip():
        return "en"
    cjk_count = len(CJK_CHAR_RE.findall(sample))
    return "zh-Hans" if cjk_count >= max(8, int(len(sample) * 0.12)) else "en"


def _compute_word_count_from_blocks(blocks: list[dict[str, Any]]) -> int:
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


_VALID_SPAN_KINDS = frozenset({"bold", "italic", "code", "strike", "link"})


def _article_has_stored_content(article: CanonicalArticle) -> bool:
    return article_has_stored_content(article)


def _serialize_rich_spans(raw_spans: Any) -> list[RichSpanSchema]:
    if not isinstance(raw_spans, list):
        return []
    result: list[RichSpanSchema] = []
    for sp in raw_spans:
        if not isinstance(sp, dict):
            continue
        start = sp.get("start")
        end = sp.get("end")
        kind = sp.get("kind")
        if (
            isinstance(start, int)
            and isinstance(end, int)
            and not isinstance(start, bool)
            and not isinstance(end, bool)
            and isinstance(kind, str)
            and kind in _VALID_SPAN_KINDS
            and end >= start >= 0
        ):
            result.append(
                RichSpanSchema(
                    start=start,
                    end=end,
                    kind=kind,  # type: ignore[arg-type]
                    href=sp.get("href"),
                )
            )
    return result


def _apply_preextracted_content(
    article: CanonicalArticle,
    item: LibraryItem,
    job: ImportJob,
    preextracted: PreextractedContentSchema,
    *,
    require_readable: bool = False,
) -> bool:
    """Persist canonical Edge-extracted Markdown/blocks directly into DB & R2 (ADR-0019 SSOT)."""
    terminal_empty_block_states = (
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
        CanonicalArticle.AccessState.FETCH_FAILED,
    )
    def retain_unreadable_attempt(blocks: list[dict[str, Any]]) -> bool:
        outcome = unreadable_web_import_status(article.source_type, preextracted.access_state, blocks)
        if outcome is None:
            return False
        record_bodyless_web_verdict(
            article,
            preextracted.access_state,
            preextracted.fallback_reason or outcome[2],
            title=preextracted.title,
            authors=_normalize_authors(preextracted.authors),
            published_at=preextracted.published_at,
            detected_language=preextracted.detected_language,
        )
        finish_unreadable_web_import(
            item, job, outcome, provider=preextracted.extractor_provider or "edge_preextracted"
        )
        return True  # Terminal evidence for this attempt; do not start a second extraction.

    if preextracted.access_state in (
        CanonicalArticle.AccessState.METADATA_ONLY,
        CanonicalArticle.AccessState.UNSUPPORTED_FORMAT,
    ) and retain_unreadable_attempt([]):
        return True

    use_markdown = (
        preextracted.content_format == CONTENT_FORMAT_MARKDOWN_V1
        and preextracted.markdown_body is not None
        and bool(preextracted.markdown_body.strip())
    )
    if use_markdown and preextracted.content_sha256:
        normalized_md = preextracted.markdown_body.replace("\r\n", "\n").replace("\r", "\n")  # type: ignore[union-attr]
        if sha256_text(normalized_md) != preextracted.content_sha256.strip().lower():
            # Fail closed on checksum mismatch if no blocks fallback is available
            use_markdown = False

    if use_markdown:
        from apps.extraction.markdown_content import parse_markdown_to_canonical_document

        parsed_doc = parse_markdown_to_canonical_document(
            preextracted.markdown_body or "",
            sidecar=preextracted.sidecar,
        )
        if require_readable and not has_readable_text_blocks(parsed_doc["blocks"]):
            return False
        if retain_unreadable_attempt(parsed_doc["blocks"]):
            return True
        if not parsed_doc["blocks"] and preextracted.access_state not in terminal_empty_block_states:
            return False
        detected_lang_pre = (
            preextracted.detected_language.strip()
            if preextracted.detected_language and preextracted.detected_language.strip()
            else _infer_language_from_blocks(
                parsed_doc["blocks"], preextracted.title or article.title
            )
        )
        written = article_content_repo.write_article_content(
            article,
            markdown_body=preextracted.markdown_body,
            sidecar=preextracted.sidecar,
            detected_language=detected_lang_pre,
            save_article=False,
        )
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

        if not raw_blocks and preextracted.access_state not in terminal_empty_block_states:
            return False if require_readable else retain_unreadable_attempt([])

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

        if require_readable and not has_readable_text_blocks(serialized_blocks):
            return False
        if retain_unreadable_attempt(serialized_blocks):
            return True
        detected_lang_pre = (
            preextracted.detected_language.strip()
            if preextracted.detected_language and preextracted.detected_language.strip()
            else _infer_language_from_blocks(serialized_blocks, preextracted.title or article.title)
        )
        written = article_content_repo.write_article_content(
            article,
            blocks=serialized_blocks,
            detected_language=detected_lang_pre,
            save_article=False,
        )
        serialized_blocks = written["blocks"]

    detected_language = (
        preextracted.detected_language.strip()
        if preextracted.detected_language and preextracted.detected_language.strip()
        else _infer_language_from_blocks(serialized_blocks, preextracted.title or article.title)
    )
    word_count = (
        int(preextracted.word_count)
        if preextracted.word_count is not None and preextracted.word_count >= 0
        else _compute_word_count_from_blocks(serialized_blocks)
    )

    article.title = (preextracted.title or "").strip() or article.title
    article.authors = _normalize_authors(preextracted.authors)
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

    is_failed = preextracted.access_state == CanonicalArticle.AccessState.FETCH_FAILED
    is_fallback = preextracted.access_state in (
        CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
    )
    if is_failed:
        item.import_status = LibraryItem.ImportStatus.FAILED
        job.status = ImportJob.Status.FAILED
        job.error_category = (preextracted.fallback_reason or "fetch_failed")[:64]
    elif is_fallback:
        item.import_status = LibraryItem.ImportStatus.FALLBACK
        job.status = ImportJob.Status.FALLBACK
    else:
        item.import_status = LibraryItem.ImportStatus.READY
        job.status = ImportJob.Status.COMPLETED
        job.error_category = ""
    item.save(update_fields=["import_status"])
    job.provider_used = (preextracted.extractor_provider or "edge_preextracted")[:64]
    job.completed_at = timezone.now()
    job.save(update_fields=["status", "provider_used", "error_category", "completed_at"])
    return True


def _get_current_user(request: Any) -> UserProfile:
    user = getattr(request, "auth", None)
    if not isinstance(user, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return user


def validate_safe_public_url(raw_url: str, *, resolve_dns: bool = False) -> str:
    """Delegate to extraction SSRF guard and also enforce direct non-public IP literal blocking."""
    canonical = assert_safe_public_url(raw_url, resolve_dns=resolve_dns)
    host = urlsplit(canonical).hostname or ""
    try:
        ip = ipaddress.ip_address(host)
    except ValueError:
        return canonical
    if (
        ip.is_private
        or ip.is_loopback
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    ):
        raise UnsafeURLError(f"Blocked non-public IP address: {host}")
    return canonical


def _normalize_tags(tags: list[str]) -> list[str]:
    seen: set[str] = set()
    normalized: list[str] = []
    for raw in tags:
        clean = raw.strip().lower()
        if clean and clean not in seen:
            seen.add(clean)
            normalized.append(clean)
    return normalized


def _normalize_authors(raw_authors: Any) -> list[str]:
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


def _serialize_article(article: CanonicalArticle) -> ArticleSummarySchema:
    return ArticleSummarySchema(
        id=article.id,
        source_type=article.source_type,  # type: ignore[arg-type]
        canonical_url=article.canonical_url,
        source_domain=article.source_domain,
        title=article.title,
        authors=_normalize_authors(article.authors),
        published_at=article.published_at,
        detected_language=article.detected_language,
        access_state=article.access_state,  # type: ignore[arg-type]
        fallback_reason=article.fallback_reason or None,
        word_count=article.word_count,
        duration_seconds=article.duration_seconds,
        content_version=article.content_version,
    )


def _serialize_library_item(item: LibraryItem) -> LibraryItemSchema:
    return LibraryItemSchema(
        id=item.id,
        article_id=item.article_id,
        state=item.state,  # type: ignore[arg-type]
        queue_order=item.queue_order,
        is_pinned=item.is_pinned,
        is_favorite=item.is_favorite,
        tags=list(item.tags or []),
        note=item.note or "",
        progress_locator_id=item.progress_locator_id,
        progress_ratio=item.progress_ratio,
        **completion_fields(item),
        saved_via=item.saved_via,  # type: ignore[arg-type]
        import_status=item.import_status,  # type: ignore[arg-type]
        saved_at=item.saved_at,
        article=_serialize_article(item.article),
    )


def _serialize_import_job(job: ImportJob) -> ImportJobSchema:
    return ImportJobSchema(
        id=job.id,
        status=job.status,  # type: ignore[arg-type]
        source_type=job.source_type,  # type: ignore[arg-type]
        provider_used=job.provider_used or None,
        error_category=job.error_category or None,
        created_at=job.created_at,
        completed_at=job.completed_at,
    )


def _encode_cursor(offset: int) -> str:
    raw = json.dumps({"o": offset}).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii")


def _decode_cursor(cursor: str | None) -> int:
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
        raise ValueError("Invalid pagination cursor") from exc


def _estimated_minutes(article: CanonicalArticle) -> float:
    if article.duration_seconds is not None:
        return article.duration_seconds / 60.0
    return article.word_count / float(READING_WPM)


def _matches_query(item: LibraryItem, query_lower: str) -> bool:
    article = item.article
    if query_lower in (article.title or "").lower():
        return True
    if query_lower in (article.source_domain or "").lower():
        return True
    if query_lower in (item.note or "").lower():
        return True
    if any(query_lower in tag.lower() for tag in (item.tags or [])):
        return True
    return any(query_lower in author.lower() for author in _normalize_authors(article.authors))


def _delete_item_and_orphan_private_article(item: LibraryItem, user: UserProfile) -> None:
    article = item.article
    is_owned_private = (
        article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
        and article.owner_user_id == user.id
    )
    item.delete()

    if is_owned_private and not LibraryItem.objects.filter(article=article).exists():
        article_content_repo.delete_article_objects(article)
        article.delete()


@router.post(
    "/imports/existing-readable",
    response={200: ImportResponseSchema, 404: ErrorResponseSchema},
    include_in_schema=False,
    auth=ExistingClerkBearerAuth(),
)
def find_existing_readable_import(request: Any,
    payload: ImportRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    """Only the Edge importer may reuse a verified same-owner readable copy."""
    missing = Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
    secret = _get_worker_shared_secret()
    supplied = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
    purpose = _extract_header(request, "X-ReaderPod-Import-Replay", "HTTP_X_READERPOD_IMPORT_REPLAY")
    if not secret or not supplied or not hmac.compare_digest(secret, supplied) or purpose != "1":
        return missing
    if payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
        return missing
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return missing
    user = _get_current_user(request)
    try:
        safe_url = validate_safe_public_url(payload.url, resolve_dns=False)
        canonical_url, url_hash = canonicalize_url(safe_url)
    except UnsafeURLError:
        return missing
    job = ImportJob.objects.filter(user=user, idempotency_key=idempotency_key.strip()).first()
    if job is not None and job.submitted_url != canonical_url:
        return missing
    item = (
        LibraryItem.objects.select_related("article")
        .filter(
            user=user,
            article__url_hash=url_hash,
            article__canonical_url=canonical_url,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            import_status=LibraryItem.ImportStatus.READY,
        )
        .first()
    )
    if item is None or (job is not None and item.idempotency_key != idempotency_key.strip()):
        return missing
    try:
        document = article_content_repo.read_article_content(
            item.article, requesting_user_id=user.id
        )
    except TenantIsolationError:
        return missing
    except Exception as exc:
        if not is_storage_read_error(exc):
            raise
        return missing
    if (
        not document
        or not stored_body_matches_article_edition(item.article, document)
        or not has_readable_text_blocks(document.get("blocks") or [])
    ):
        return missing
    return Status(
        200,
        ImportResponseSchema(
            deduplicated=True,
            import_job_id=job.id if job is not None else None,
            library_item=_serialize_library_item(item),
        ),
    )


def _trusted_import_worker(request: Any) -> bool:
    secret = _get_worker_shared_secret()
    supplied = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
    return bool(secret and supplied and hmac.compare_digest(secret, supplied))


def _import_receipt(item: LibraryItem, job_id: UUID | None) -> Status:
    return Status(
        200, ImportResponseSchema(deduplicated=True, import_job_id=job_id, library_item=_serialize_library_item(item))
    )


def _import_state(status: int, code: str, message: str) -> Status:
    return Status(status, ErrorResponseSchema(code=code, message=message))


def _import_pending() -> Status:
    return _import_state(503, "import_pending", "The import has not finished yet.")


def _reserve_library_origin_attempt(
    user: UserProfile, idem_key: str, canonical_url: str, url_hash: str, *,
    trusted_body: bool = False, canonical_hash: str | None = None,
) -> LibraryOriginAttempt | Status:
    """One committed grant across gateways and Django, never held across publisher IO."""
    with transaction.atomic():
        # Serialize the identity decision before looking at older receipts or inserting.
        UserProfile.objects.select_for_update().only("id").get(pk=user.pk)
        attempt_for_key = LibraryOriginAttempt.objects.filter(user=user, idempotency_key=idem_key).first()
        if attempt_for_key is not None and attempt_for_key.url_hash != url_hash:
            return _import_state(409, "idempotency_key_conflict", "The import key belongs to another URL.")
        prior = ImportJob.objects.filter(user=user, idempotency_key=idem_key).first()
        if prior is not None and attempt_for_key is None:
            # Old versions had no grant row. Validate the key before creating anything.
            if prior.submitted_url != canonical_url:
                return _import_state(409, "idempotency_key_conflict", "The import key belongs to another URL.")
            item = LibraryItem.objects.select_related("article").filter(user=user, idempotency_key=idem_key).first()
            if item is not None and item.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC:
                return _import_state(409, "idempotency_key_conflict", "The import key belongs to a different import mode.")
            if item is None:
                return _import_pending()
            if not trusted_body or not _can_repair_timeout(prior, item, canonical_url):
                return _import_receipt(item, prior.id)
        if trusted_body and canonical_hash is not None and canonical_hash != url_hash:
            canonical_attempt = LibraryOriginAttempt.objects.filter(
                user=user, url_hash=canonical_hash, item__isnull=True,
            ).first()
            if canonical_attempt is not None:
                # A cache hit with an alias cannot jump ahead of an existing
                # claimant for the actual canonical URL either.
                return _unsettled_import_state(canonical_attempt)
        try:
            attempt, created = LibraryOriginAttempt.objects.get_or_create(
                user=user, url_hash=url_hash, defaults={"idempotency_key": idem_key},
            )
        except IntegrityError:
            return _import_state(409, "idempotency_key_conflict", "The import key belongs to another URL.")

    if created:
        return attempt
    if attempt.item_id:
        item = LibraryItem.objects.select_related("article").filter(pk=attempt.item_id, user=user).first()
        if item is not None:
            # Only a settled same-key timeout may reuse its receipt without a
            # grant header. A bare in-flight attempt never authorizes a writer.
            if (
                trusted_body and attempt.idempotency_key == idem_key and attempt.job is not None
                and _can_repair_timeout(attempt.job, item, canonical_url)
            ):
                return attempt
            return _import_receipt(item, attempt.job_id)
    return _unsettled_import_state(attempt)


def _unsettled_import_state(attempt: LibraryOriginAttempt) -> Status:
    if (timezone.now() - attempt.created_at).total_seconds() >= 45:
        return _import_state(504, "import_result_unavailable", "The original import result is unavailable.")
    return _import_pending()


def _can_repair_timeout(job: ImportJob, item: LibraryItem, canonical_url: str) -> bool:
    return (
        job.submitted_url == canonical_url
        and job.status == ImportJob.Status.FAILED
        and job.error_category == "TimeoutError"
        and item.idempotency_key == job.idempotency_key
        and item.import_status == LibraryItem.ImportStatus.FAILED
        and item.article.canonical_url == canonical_url
        and item.article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
        and item.article.source_type == CanonicalArticle.SourceType.WEB
    )


def _import_state_response(result: Status) -> JsonResponse:
    headers = {"Cache-Control": "private, no-store"}
    if result.status_code == 503:
        headers["Retry-After"] = "3"
    return JsonResponse(result.value.model_dump(mode="json"), status=result.status_code, headers=headers)


@router.post("/imports/origin-attempt", include_in_schema=False, auth=ExistingClerkBearerAuth())
def claim_library_origin_attempt(
    request: Any,
    payload: ImportRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    # Shared secret and a real, existing owner are both required. No source IO.
    if not _trusted_import_worker(request) or payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
        return JsonResponse({"code": "not_found"}, status=404)
    key = (idempotency_key or "").strip()
    if not 8 <= len(key) <= 128:
        return _import_state_response(_import_state(400, "invalid_idempotency_key", "Invalid import key."))
    try:
        canonical_url, url_hash = canonicalize_url(validate_safe_public_url(payload.url, resolve_dns=False))
    except UnsafeURLError:
        return _import_state_response(_import_state(400, "invalid_url", "Invalid import URL."))
    reservation = _reserve_library_origin_attempt(_get_current_user(request), key, canonical_url, url_hash)
    if isinstance(reservation, Status):
        return _import_state_response(reservation)
    return JsonResponse(
        {"attempt_id": str(reservation.id)}, status=201, headers={"Cache-Control": "private, no-store"}
    )


@router.post(
    "/imports",
    response={
        200: ImportResponseSchema, 201: ImportResponseSchema, 400: ErrorResponseSchema,
        409: ErrorResponseSchema, 503: ErrorResponseSchema, 504: ErrorResponseSchema,
    },
    operation_id="importContentUrl",
)
def import_content_url(
    request: Any,
    payload: ImportRequestSchema,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return Status(
            400,
            ErrorResponseSchema(
                code="invalid_idempotency_key",
                message="Idempotency-Key header is required and must be 8-128 characters.",
            ),
        )
    idem_key = idempotency_key.strip()

    try:
        safe_url = validate_safe_public_url(payload.url, resolve_dns=False)
        canonical_url, url_hash = canonicalize_url(safe_url)
    except UnsafeURLError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_url", message=str(exc)))

    origin_attempt = _extract_header(request, "X-ReaderPod-Edge-Origin-Attempt", "HTTP_X_READERPOD_EDGE_ORIGIN_ATTEMPT")
    if origin_attempt:
        if not _trusted_import_worker(request):
            return Status(400, ErrorResponseSchema(code="invalid_origin_attempt", message="Invalid import attempt."))
        try:
            attempt_id = UUID(origin_attempt)
        except ValueError:
            return Status(400, ErrorResponseSchema(code="invalid_origin_attempt", message="Invalid import attempt."))
        try:
            _, reserved_hash = canonicalize_url(validate_safe_public_url(payload.original_url or payload.url, resolve_dns=False))
        except UnsafeURLError:
            return Status(400, ErrorResponseSchema(code="invalid_origin_attempt", message="Invalid import attempt."))
        with transaction.atomic():
            attempt = LibraryOriginAttempt.objects.select_for_update().filter(
                pk=attempt_id, user=user, idempotency_key=idem_key, url_hash=reserved_hash,
            ).first()
            if attempt is None or payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
                return Status(400, ErrorResponseSchema(code="invalid_origin_attempt", message="Invalid import attempt."))
            result = _finish_import_content(request, payload, user, idem_key, canonical_url, url_hash, edge_origin_owned=True)
            return _record_library_origin_receipt(attempt, result)

    if payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
        return _finish_import_content(request, payload, user, idem_key, canonical_url, url_hash)

    trusted_body = payload.preextracted_content is not None and _can_trust_preextracted_content(request)
    reservation_hash = url_hash
    if trusted_body and payload.original_url and _trusted_import_worker(request):
        try:
            _, reservation_hash = canonicalize_url(validate_safe_public_url(payload.original_url, resolve_dns=False))
        except UnsafeURLError:
            return _import_state(400, "invalid_url", "Invalid original import URL.")
    reservation = _reserve_library_origin_attempt(
        user, idem_key, canonical_url, reservation_hash, trusted_body=trusted_body, canonical_hash=url_hash,
    )
    if isinstance(reservation, Status):
        return _import_state_response(reservation) if reservation.status_code == 503 else reservation
    if trusted_body:
        # An authenticated body can fill a new or previously settled matching
        # attempt only. It cannot start source acquisition or supersede a grant.
        with transaction.atomic():
            attempt = LibraryOriginAttempt.objects.select_for_update().get(pk=reservation.pk)
            result = _finish_import_content(
                request, payload, user, idem_key, canonical_url, url_hash, edge_origin_owned=True,
            )
            return _record_library_origin_receipt(attempt, result)
    result = _finish_import_content(request, payload, user, idem_key, canonical_url, url_hash)
    return _record_library_origin_receipt(reservation, result)


def _record_library_origin_receipt(attempt: LibraryOriginAttempt, result: Status) -> Status:
    receipt = result.value
    if isinstance(receipt, ImportResponseSchema):
        attempt.item_id = receipt.library_item.id
        attempt.job_id = receipt.import_job_id
        attempt.save(update_fields=["item", "job"])
    return result


def _finish_import_content(
    request: Any,
    payload: ImportRequestSchema,
    user: UserProfile,
    idem_key: str,
    canonical_url: str,
    url_hash: str,
    *,
    edge_origin_owned: bool = False,
):
    source_type = detect_source_type(canonical_url)
    normalized_tags = _normalize_tags(payload.tags)

    with transaction.atomic():
        if payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
            # Private imports never enter the public grant path. A public grant's
            # client key cannot be redirected into a private receipt, or vice versa.
            UserProfile.objects.select_for_update().only("id").get(pk=user.pk)
            if LibraryOriginAttempt.objects.filter(user=user, idempotency_key=idem_key).exists():
                return _import_state(409, "idempotency_key_conflict", "The import key belongs to a different import mode.")
        existing_job = ImportJob.objects.filter(user=user, idempotency_key=idem_key).first()
        if existing_job is not None:
            if existing_job.submitted_url != canonical_url:
                return _import_state(409, "idempotency_key_conflict", "The import key belongs to another URL.")
            existing_item = (
                LibraryItem.objects.select_related("article")
                .filter(user=user, idempotency_key=idem_key)
                .first()
            )
            if existing_item is None:
                existing_item = (
                    LibraryItem.objects.select_related("article")
                    .filter(user=user, article__url_hash=url_hash)
                    .first()
                )
            if existing_item is not None:
                needs_private = payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB
                is_private = existing_item.article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
                if is_private != needs_private:
                    return _import_state(409, "idempotency_key_conflict", "The import key belongs to a different import mode.")
                preextracted = payload.preextracted_content
                if (
                    _can_repair_timeout(existing_job, existing_item, canonical_url)
                    and payload.saved_via != LibraryItem.SavedVia.AUTHORIZED_WEB
                    and preextracted is not None
                    and preextracted.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
                    and _can_trust_preextracted_content(request)
                ):
                    # Serialize successful delivery on the original job, then
                    # check the article's current edition under its existing row.
                    existing_job = ImportJob.objects.select_for_update().get(id=existing_job.id)
                    existing_item = LibraryItem.objects.select_for_update().get(id=existing_item.id)
                    article = CanonicalArticle.objects.select_for_update().get(id=existing_item.article_id)
                    existing_item.article = article
                    if (
                        existing_job.status == ImportJob.Status.FAILED
                        and existing_job.error_category == "TimeoutError"
                        and existing_item.import_status == LibraryItem.ImportStatus.FAILED
                        and article.canonical_url == canonical_url
                        and article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
                        and article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
                        and not _article_has_stored_content(article)
                    ):
                        _apply_preextracted_content(
                            article, existing_item, existing_job, preextracted, require_readable=True
                        )
                return Status(
                    200,
                    ImportResponseSchema(
                        deduplicated=True,
                        import_job_id=existing_job.id,
                        library_item=_serialize_library_item(existing_item),
                    ),
                )

        if payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
            visibility_zone = CanonicalArticle.VisibilityZone.PRIVATE
            owner_user: UserProfile | None = user
            access_state = CanonicalArticle.AccessState.AUTHORIZED_FULL
            article, _ = CanonicalArticle.objects.get_or_create(
                visibility_zone=visibility_zone,
                owner_user=owner_user,
                url_hash=url_hash,
                defaults={
                    "source_type": source_type,
                    "canonical_url": canonical_url,
                    "source_domain": urlsplit(canonical_url).hostname or "",
                    "title": canonical_url,
                    "detected_language": "en",
                    "access_state": access_state,
                },
            )
        else:
            visibility_zone = CanonicalArticle.VisibilityZone.PUBLIC
            access_state = CanonicalArticle.AccessState.PUBLIC_FULL
            article, _ = CanonicalArticle.objects.get_or_create(
                visibility_zone=visibility_zone,
                url_hash=url_hash,
                defaults={
                    "source_type": source_type,
                    "canonical_url": canonical_url,
                    "owner_user": None,
                    "source_domain": urlsplit(canonical_url).hostname or "",
                    "title": canonical_url,
                    "detected_language": "en",
                    "access_state": access_state,
                },
            )

        if edge_origin_owned:
            article = CanonicalArticle.objects.select_for_update().get(pk=article.pk)

        existing_item = (
            LibraryItem.objects.select_related("article")
            .filter(user=user, article=article)
            .first()
        )
        if existing_item is not None:
            return Status(
                200,
                ImportResponseSchema(
                    deduplicated=True,
                    import_job_id=None,
                    library_item=_serialize_library_item(existing_item),
                ),
            )

        max_order = (
            LibraryItem.objects.filter(user=user, state=LibraryItem.State.QUEUE)
            .aggregate(max_order=Max("queue_order"))
            .get("max_order")
        )
        next_order = (max_order if max_order is not None else 0.0) + 1000.0

        job = ImportJob.objects.create(
            user=user,
            idempotency_key=idem_key,
            submitted_url=canonical_url,
            source_type=source_type,
            status=ImportJob.Status.QUEUED,
        )
        item = LibraryItem.objects.create(
            user=user,
            article=article,
            state=LibraryItem.State.QUEUE,
            queue_order=next_order,
            tags=normalized_tags,
            note=payload.note,
            saved_via=payload.saved_via,
            import_status=LibraryItem.ImportStatus.QUEUED,
            idempotency_key=idem_key,
        )
        item.article = article

    # ADR-0019 Single Source of Truth (SSOT): When the Cloudflare Edge Gateway has already
    # extracted canonical content via Defuddle/Readability/FxTwitter, persist it directly
    # into PostgreSQL + R2 without running Django's secondary BeautifulSoup scraper.
    persisted_from_edge = False
    if (
        payload.preextracted_content is not None
        and payload.saved_via != LibraryItem.SavedVia.AUTHORIZED_WEB
        and not _article_has_stored_content(article)
        and _can_trust_preextracted_content(request)
    ):
        try:
            persisted_from_edge = _apply_preextracted_content(
                article=article,
                item=item,
                job=job,
                preextracted=payload.preextracted_content,
            )
        except Exception:
            article.refresh_from_db()
            persisted_from_edge = False

    # Existing web content must be reopened by its real owner before reporting
    # READY. An unreadable stored pointer never starts a second extraction.
    # A real miss keeps the existing live-only extraction fallback.
    has_stored_content = _article_has_stored_content(article)
    if not persisted_from_edge and (
        (has_stored_content and article.source_type == CanonicalArticle.SourceType.WEB)
        or (not edge_origin_owned and not has_stored_content and not os.environ.get("PYTEST_CURRENT_TEST"))
    ):
        try:
            mark_import_job_extracted(article=article, item=item, job=job, allow_origin=not edge_origin_owned)
        except Exception as exc:
            finish_unreadable_web_import(
                item,
                job,
                (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, type(exc).__name__[:64]),
                provider=job.provider_used or "",
            )
    elif edge_origin_owned and not persisted_from_edge:
        finish_unreadable_web_import(
            item, job,
            (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, "TimeoutError"),
            provider="edge",
        )

    return Status(
        201,
        ImportResponseSchema(
            deduplicated=False,
            import_job_id=job.id,
            library_item=_serialize_library_item(item),
        ),
    )


@router.get(
    "/imports/{job_id}",
    response={200: ImportJobSchema, 404: ErrorResponseSchema},
    operation_id="getImportJobStatus",
)
def get_import_job_status(request: Any, job_id: UUID):
    user = _get_current_user(request)
    job = ImportJob.objects.filter(id=job_id, user=user).first()
    if job is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Import job not found."))
    return Status(200, _serialize_import_job(job))


@router.get(
    "/items",
    response={200: LibraryItemListResponseSchema, 400: ErrorResponseSchema},
    operation_id="listLibraryItems",
)
def list_library_items(
    request: Any,
    state: LibraryStateLiteral | None = None,
    source_type: SourceTypeLiteral | None = None,
    read_status: ReadStatusLiteral | None = None,
    max_minutes: Annotated[int | None, Query(ge=1)] = None,
    favorite: bool | None = None,
    tag: str | None = None,
    sort: SortLiteral = "manual",
    q: str | None = None,
    cursor: str | None = None,
    limit: Annotated[int, Query(ge=1, le=MAX_PAGE_SIZE)] = DEFAULT_PAGE_SIZE,
):
    user = _get_current_user(request)
    try:
        offset = _decode_cursor(cursor)
    except ValueError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_cursor", message=str(exc)))

    qs = LibraryItem.objects.select_related("article").filter(
        Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        | Q(article__owner_user=user),
        user=user,
    )
    if state is not None:
        qs = qs.filter(state=state)
    if source_type is not None:
        qs = qs.filter(article__source_type=source_type)
    if favorite is not None:
        qs = qs.filter(is_favorite=favorite)
    if read_status == "unread":
        qs = qs.exclude(completed_items()).filter(progress_ratio__lte=0.0)
    elif read_status == "in_progress":
        qs = qs.exclude(completed_items()).filter(progress_ratio__gt=0.0)
    elif read_status == "read":
        qs = qs.filter(completed_items())

    items = list(qs)

    if max_minutes is not None:
        items = [item for item in items if _estimated_minutes(item.article) <= float(max_minutes)]

    if tag is not None and tag.strip():
        target_tag = tag.strip().lower()
        items = [item for item in items if target_tag in [t.lower() for t in (item.tags or [])]]

    if q is not None and q.strip():
        query_lower = q.strip().lower()
        items = [item for item in items if _matches_query(item, query_lower)]

    if sort == "manual":
        items.sort(key=lambda i: (not i.is_pinned, i.queue_order, -i.saved_at.timestamp()))
    elif sort == "date_added":
        items.sort(key=lambda i: (not i.is_pinned, -i.saved_at.timestamp()))
    elif sort == "length":
        items.sort(
            key=lambda i: (
                not i.is_pinned,
                _estimated_minutes(i.article),
                -i.saved_at.timestamp(),
            )
        )
    elif sort == "publish_date":
        items.sort(
            key=lambda i: (
                not i.is_pinned,
                i.article.published_at is None,
                -(i.article.published_at.timestamp()) if i.article.published_at else 0.0,
                -i.saved_at.timestamp(),
            )
        )

    page = items[offset : offset + limit]
    next_cursor = _encode_cursor(offset + limit) if (offset + limit) < len(items) else None

    return Status(
        200,
        LibraryItemListResponseSchema(
            items=[_serialize_library_item(item) for item in page],
            next_cursor=next_cursor,
        ),
    )


@router.post(
    "/items/bulk",
    response={200: BulkLibraryActionResponseSchema},
    operation_id="bulkUpdateLibraryItems",
)
def bulk_update_library_items(request: Any, payload: BulkLibraryActionRequestSchema):
    user = _get_current_user(request)
    normalized_tags = _normalize_tags(payload.tags)

    with transaction.atomic():
        items = list(
            LibraryItem.objects.select_related("article").filter(
                user=user, id__in=payload.item_ids
            )
        )
        updated_count = len(items)

        if payload.action == "archive":
            now = timezone.now()
            for item in items:
                item.state = LibraryItem.State.ARCHIVE
                item.archived_at = now
                item.save(update_fields=["state", "archived_at"])
        elif payload.action == "queue":
            for item in items:
                item.state = LibraryItem.State.QUEUE
                item.archived_at = None
                item.save(update_fields=["state", "archived_at"])
        elif payload.action == "delete":
            for item in items:
                _delete_item_and_orphan_private_article(item, user)
        elif payload.action == "add_tags":
            for item in items:
                merged = _normalize_tags(list(item.tags or []) + normalized_tags)
                item.tags = merged
                item.save(update_fields=["tags"])
        elif payload.action == "remove_tags":
            remove_set = set(normalized_tags)
            for item in items:
                item.tags = [t for t in (item.tags or []) if t.lower() not in remove_set]
                item.save(update_fields=["tags"])

    return Status(200, BulkLibraryActionResponseSchema(updated_count=updated_count))


@router.get(
    "/items/{item_id}",
    response={200: LibraryItemSchema, 404: ErrorResponseSchema},
    operation_id="getLibraryItem",
)
def get_library_item(request: Any, item_id: UUID):
    user = _get_current_user(request)
    item = LibraryItem.objects.select_related("article").filter(id=item_id, user=user).first()
    if item is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
    try:
        assert_can_read_article(
            visibility_zone=item.article.visibility_zone,
            owner_user_id=item.article.owner_user_id,
            requesting_user_id=user.id,
        )
    except TenantIsolationError:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
    return Status(200, _serialize_library_item(item))


@router.patch(
    "/items/{item_id}",
    response={200: LibraryItemSchema, 404: ErrorResponseSchema, 409: ErrorResponseSchema},
    operation_id="updateLibraryItem",
)
@transaction.atomic
def update_library_item(request: Any, item_id: UUID, payload: UpdateLibraryItemRequestSchema):
    user = _get_current_user(request)
    fields_set = payload.model_fields_set
    if fields_set & {"read_action", "progress_ratio", "progress_locator_id"}:
        lock_change_stream(user)
    item = (
        LibraryItem.objects.select_for_update(of=("self",))
        .select_related("article").filter(id=item_id, user=user).first()
    )
    if item is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
    try:
        assert_can_read_article(
            visibility_zone=item.article.visibility_zone,
            owner_user_id=item.article.owner_user_id,
            requesting_user_id=user.id,
        )
    except TenantIsolationError:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    before = reading_projection(item)
    update_fields: list[str] = []

    if "state" in fields_set and payload.state is not None:
        item.state = payload.state
        update_fields.append("state")
        if payload.state == LibraryItem.State.ARCHIVE:
            item.archived_at = timezone.now()
        else:
            item.archived_at = None
        update_fields.append("archived_at")

    if "queue_order" in fields_set and payload.queue_order is not None:
        item.queue_order = payload.queue_order
        update_fields.append("queue_order")

    if "is_pinned" in fields_set and payload.is_pinned is not None:
        item.is_pinned = payload.is_pinned
        update_fields.append("is_pinned")

    if "is_favorite" in fields_set and payload.is_favorite is not None:
        item.is_favorite = payload.is_favorite
        update_fields.append("is_favorite")

    if "tags" in fields_set and payload.tags is not None:
        item.tags = _normalize_tags(payload.tags)
        update_fields.append("tags")

    if "note" in fields_set and payload.note is not None:
        item.note = payload.note
        update_fields.append("note")

    try:
        update_fields.extend(apply_reading_change(
            item, payload.model_dump(exclude_unset=True), positional=True,
        ))
    except ProgressConflict as exc:
        return Status(409, ErrorResponseSchema(code=str(exc), message="Reload this item and try again."))

    if update_fields:
        item.save(update_fields=update_fields)
        append_direct_progress(item, before)

    return Status(200, _serialize_library_item(item))


@router.delete(
    "/items/{item_id}",
    response={204: None, 404: ErrorResponseSchema},
    operation_id="deleteLibraryItem",
)
def delete_library_item(request: Any, item_id: UUID):
    user = _get_current_user(request)
    item = LibraryItem.objects.select_related("article").filter(id=item_id, user=user).first()
    if item is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    with transaction.atomic():
        _delete_item_and_orphan_private_article(item, user)

    return Status(204, None)


@router.get(
    "/items/{item_id}/content",
    response={200: ArticleContentPayloadSchema, 404: ErrorResponseSchema},
    operation_id="getArticleContent",
)
def get_article_content(
    request: Any,
    item_id: UUID,
    format: str | None = Query(default=None),
):
    user = _get_current_user(request)
    item = LibraryItem.objects.select_related("article").filter(id=item_id, user=user).first()
    if item is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    article = item.article
    try:
        raw_payload = article_content_repo.read_article_content(
            article, requesting_user_id=user.id
        )
    except TenantIsolationError:
        return Status(
            404, ErrorResponseSchema(code="not_found", message="Article content not found.")
        )

    if raw_payload is None:
        return Status(
            404,
            ErrorResponseSchema(
                code="content_not_ready", message="Article content has not been extracted yet."
            ),
        )

    header_fmt = _extract_header(
        request, "X-ReaderPod-Content-Format", "HTTP_X_READERPOD_CONTENT_FORMAT"
    )
    requested_fmt = (format or header_fmt or "").strip().lower() or None
    if requested_fmt is None or requested_fmt in {"markdown", CONTENT_FORMAT_MARKDOWN_V1}:
        include_markdown = raw_payload.get("content_format") == CONTENT_FORMAT_MARKDOWN_V1
    elif requested_fmt in {"json", CONTENT_FORMAT_JSON_V1}:
        include_markdown = False
    else:
        # Unknown future/unsupported format string: fail-safe fallback to canonical v1 blocks[]
        include_markdown = False

    blocks = [
        ContentBlockSchema(
            locator_id=blk["locator_id"],
            position=int(blk["position"]),
            block_type=blk["block_type"],
            level=blk.get("level"),
            plain_text=blk.get("plain_text", ""),
            media_ref=blk.get("media_ref"),
            rich_spans=_serialize_rich_spans(blk.get("rich_spans")),
        )
        for blk in raw_payload.get("blocks", [])
    ]

    transcript_payload: TranscriptPayloadSchema | None = None
    transcript_doc = (
        TranscriptDocument.objects.filter(article=article)
        .order_by("-created_at")
        .first()
    )
    if transcript_doc is not None:
        try:
            assert_can_read_article(
                visibility_zone=transcript_doc.visibility_zone,
                owner_user_id=transcript_doc.owner_user_id,
                requesting_user_id=user.id,
            )
            raw_transcript = content_store.get_json(transcript_doc.r2_transcript_key)
            if raw_transcript is not None:
                segments = [
                    TranscriptSegmentSchema(
                        locator_id=seg["locator_id"],
                        start_ms=int(seg["start_ms"]),
                        end_ms=int(seg["end_ms"]),
                        speaker=seg.get("speaker"),
                        text=seg.get("text", ""),
                    )
                    for seg in raw_transcript.get("segments", [])
                ]
                transcript_payload = TranscriptPayloadSchema(
                    audio_language=transcript_doc.audio_language,
                    transcript_language=transcript_doc.transcript_language,
                    source_kind=transcript_doc.source_kind,  # type: ignore[arg-type]
                    is_translated_track=transcript_doc.is_translated_track,
                    segments=segments,
                )
        except TenantIsolationError:
            transcript_payload = None

    return Status(
        200,
        ArticleContentPayloadSchema(
            schema_version=1,
            article_id=article.id,
            content_version=int(raw_payload.get("content_version", article.content_version)),
            detected_language=str(raw_payload.get("detected_language", article.detected_language)),
            blocks=blocks,
            transcript=transcript_payload,
            content_format=(
                CONTENT_FORMAT_MARKDOWN_V1 if include_markdown else CONTENT_FORMAT_JSON_V1
            ),
            markdown_body=raw_payload.get("markdown_body") if include_markdown else None,
            content_sha256=raw_payload.get("content_sha256") if include_markdown else None,
            sidecar=raw_payload.get("sidecar") if include_markdown else None,
        ),
    )

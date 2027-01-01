import base64
import hmac
import ipaddress
import json
import os
from datetime import datetime
from typing import Annotated, Any, Literal
from urllib.parse import urlsplit
from uuid import UUID

from django.db import connection, transaction
from django.db.models import Case, F, FloatField, Max, Q, TextField, Value, When
from django.db.models.functions import Cast
from django.http import HttpResponse
from django.utils import timezone
from ninja import Header, Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.auth import ExistingClerkBearerAuth, _extract_header, _get_worker_shared_secret
from apps.accounts.models import UserProfile
from apps.discovery.metadata_policy import discover_owner_paywall_held
from apps.discovery.models import CatalogItem
from apps.extraction.locators import (
    ALLOWED_BLOCK_TYPES,
    LOCATOR_ANY_RE,
    LOCATOR_BLOCK_RE,
    build_content_blocks,
)
from apps.extraction.markdown_content import (
    CONTENT_FORMAT_JSON_V1,
    CONTENT_FORMAT_MARKDOWN_V1,
    _sanitize_media_url,
    parse_markdown_to_canonical_document,
    sha256_text,
)
from apps.extraction.models import ImportJob, TranscriptDocument
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import (
    UnsafeURLError,
    assert_safe_public_url,
    canonicalize_url,
    detect_source_type,
)
from apps.library.import_processing import (
    EXTENSION_IMPORT_PROVIDERS,
    apply_preextracted_content,
    article_has_stored_content,
    article_stored_content_filter,
    bound_import_item,
    compute_word_count_from_blocks,
    finish_unreadable_web_import,
    has_readable_text_blocks,
    infer_language_from_blocks,
    is_storage_write_error,
    mark_import_job_extracted,
    matching_import_items,
    record_bodyless_web_verdict,
    reserve_import_job,
    stored_body_matches_article_edition,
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
    article_deletions_on_commit,
    assert_can_read_article,
    build_r2_markdown_key,
    build_r2_sidecar_key,
    content_store,
    effective_article_metadata,
    is_failed_fetch,
    is_storage_read_error,
)
from apps.sync.service import (
    append_direct_progress,
    delete_item_and_orphan_private_article,
    lock_change_stream,
    reading_projection,
    retry_private_deletion,
)

router = Router(tags=["library"])

READING_WPM = 225
DEFAULT_PAGE_SIZE = 20
MAX_PAGE_SIZE = 100

SourceTypeLiteral = Literal[
    "web", "x_post", "x_article", "wechat", "youtube", "podcast", "pdf", "epub"
]
LibraryStateLiteral = Literal["inbox", "queue", "archive"]
SavedViaRequestLiteral = Literal["manual", "share_extension", "authorized_web"]
SavedViaLiteral = Literal[
    "manual",
    "share_extension",
    "authorized_web",
    "rss",
    "file_import",
    "browser_extension",
    "newsletter_forwarding",
]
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
    canonical_url: str | None = None
    title: str | None = None
    authors: list[str] = Field(default_factory=list)
    published_at: datetime | None = None
    detected_language: str | None = None
    access_state: AccessStateLiteral = "public_full"
    fallback_reason: str | None = None
    word_count: int | None = None
    hero_image_url: str | None = None
    extractor_provider: str | None = None
    canonical_url: str | None = None
    content_format: str | None = None
    markdown_body: str | None = None
    content_sha256: str | None = None
    sidecar: dict[str, Any] | None = None
    blocks: list[PreextractedBlockSchema] = Field(default_factory=list)


class ReextractLibraryItemRequestSchema(Schema):
    preextracted_content: PreextractedContentSchema | None = None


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


class LibraryTagCountSchema(Schema):
    name: str
    count: int


class LibraryTagListResponseSchema(Schema):
    tags: list[LibraryTagCountSchema]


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


class LibraryItemReextractResponseSchema(Schema):
    library_item: LibraryItemSchema
    content: ArticleContentPayloadSchema
    hero_image_url: str | None = None


def _has_verified_worker_secret(request: Any) -> bool:
    """Require an explicitly configured and matching Worker secret (fail closed)."""
    expected_secret = _get_worker_shared_secret()
    if not expected_secret:
        return False
    provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
    return bool(provided_secret) and hmac.compare_digest(provided_secret, expected_secret)


def _has_manual_reextract_attestation(request: Any) -> bool:
    """Require BOTH verified Worker secret and explicit Edge manual-reextract attestation (fail closed)."""
    if not _has_verified_worker_secret(request):
        return False
    purpose = _extract_header(
        request,
        "X-ReaderPod-Manual-Reextract",
        "HTTP_X_READERPOD_MANUAL_REEXTRACT",
    )
    return purpose == "1"


def _is_reuse_provider(provider_used: str, reuse_provider: str) -> bool:
    return provider_used == reuse_provider or provider_used.startswith(f"{reuse_provider}:")


def _reuse_bound_item_id(provider_used: str, reuse_provider: str) -> UUID | None:
    prefix = f"{reuse_provider}:"
    if not provider_used.startswith(prefix):
        return None
    try:
        return UUID(hex=provider_used[len(prefix) :])
    except ValueError:
        return None


def _can_trust_preextracted_content(request: Any) -> bool:
    """Only accept pre-extracted Zone A content from trusted Edge Worker calls when a shared secret is configured."""
    expected_secret = _get_worker_shared_secret()
    if not expected_secret:
        return True
    provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
    return bool(provided_secret) and hmac.compare_digest(provided_secret, expected_secret)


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
) -> bool:
    """Persist canonical Edge-extracted Markdown/blocks directly into DB & R2 (ADR-0019 SSOT)."""
    return apply_preextracted_content(
        article=article,
        item=item,
        job=job,
        preextracted=preextracted,
    )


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


def _failed_json_ids(items: list[LibraryItem]) -> set[UUID]:
    # List and detail defer content_json. Batch the presence check without loading any bodies.
    ambiguous = [
        item.article_id for item in items
        if is_failed_fetch(item.article.access_state, item.article.fallback_reason)
        and not (item.article.r2_markdown_key or item.article.r2_content_key)
    ]
    return set(
        CanonicalArticle.objects.filter(pk__in=ambiguous, content_json__isnull=False)
        .values_list("pk", flat=True)
    )


def _serialize_article(article: CanonicalArticle, json_ids: set[UUID] | None = None) -> ArticleSummarySchema:
    metadata = effective_article_metadata(article, json_ids)
    return ArticleSummarySchema(
        id=article.id,
        source_type=article.source_type,  # type: ignore[arg-type]
        canonical_url=article.canonical_url,
        source_domain=article.source_domain,
        title=metadata.title,
        authors=_normalize_authors(metadata.authors),
        published_at=metadata.published_at,
        detected_language=metadata.detected_language,
        access_state=article.access_state,  # type: ignore[arg-type]
        fallback_reason=article.fallback_reason or None,
        word_count=metadata.word_count,
        duration_seconds=article.duration_seconds,
        content_version=article.content_version,
    )


def _serialize_library_item(item: LibraryItem, json_ids: set[UUID] | None = None) -> LibraryItemSchema:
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
        saved_via=item.client_saved_via,  # type: ignore[arg-type]
        import_status=item.import_status,  # type: ignore[arg-type]
        saved_at=item.saved_at,
        article=_serialize_article(item.article, json_ids),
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


def _matches_query(item: LibraryItem, query_lower: str, json_ids: set[UUID]) -> bool:
    article = item.article
    metadata = effective_article_metadata(article, json_ids)
    if query_lower in (metadata.title or "").lower():
        return True
    if query_lower in (article.source_domain or "").lower():
        return True
    if query_lower in (item.note or "").lower():
        return True
    if any(query_lower in tag.lower() for tag in (item.tags or [])):
        return True
    return any(query_lower in author.lower() for author in _normalize_authors(metadata.authors))


@router.post(
    "/imports/existing-readable",
    response={200: ImportResponseSchema, 404: ErrorResponseSchema},
    include_in_schema=False,
    auth=ExistingClerkBearerAuth(),
)
def find_existing_readable_import(request: Any,
    payload: ImportRequestSchema,
    response: HttpResponse,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    """Return a verified save receipt without reading an article or contacting its publisher."""
    missing = Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
    secret = _get_worker_shared_secret()
    supplied = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
    purpose = _extract_header(request, "X-ReaderPod-Import-Replay", "HTTP_X_READERPOD_IMPORT_REPLAY")
    if not secret or not supplied or not hmac.compare_digest(secret, supplied) or purpose != "1":
        return missing
    response["Cache-Control"] = "private, no-store"
    response["X-ReaderPod-Import-Lookup"] = "stored"
    if payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB:
        return missing
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return missing
    user = _get_current_user(request)
    try:
        safe_url = validate_safe_public_url(payload.url, resolve_dns=False)
        canonical_url, url_hash = canonicalize_url(safe_url)
        submitted_url = canonical_url
        if payload.original_url:
            safe_original_url = validate_safe_public_url(payload.original_url, resolve_dns=False)
            submitted_url, _ = canonicalize_url(safe_original_url)
    except UnsafeURLError:
        return missing
    idem_key = idempotency_key.strip()
    job = ImportJob.objects.filter(user=user, idempotency_key=idem_key).first()
    if job is None and bound_import_item(user, idem_key) is not None:
        return missing
    if job is not None and (
        job.submitted_url != submitted_url or job.provider_used in EXTENSION_IMPORT_PROVIDERS
    ):
        return missing
    # 文章首次收录成功后，禁止再次检查文章状态或回源。只有管理员明确撤回或更新才能改变已收录版本。
    # Only an affirmative miss may authorize Edge acquisition. An unavailable stored
    # body or a save belonging to another reader must go through the ordinary owner gate.
    if job is None and not CanonicalArticle.objects.filter(
        article_stored_content_filter(), visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        url_hash=url_hash,
    ).exists():
        response["X-ReaderPod-Import-Lookup"] = "miss"
        return missing
    if job is not None:
        if job.provider_used.startswith("existing_"):
            return missing
        bound_qs = (
            LibraryItem.objects.select_related("article")
            .defer("article__content_json")
            .filter(
                user=user,
                idempotency_key=idem_key,
                saved_via=payload.saved_via,
                article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                article__owner_user=None,
                article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
                article__content_format=CONTENT_FORMAT_MARKDOWN_V1,
                article__content_json__isnull=False,
                article__word_count__gt=0,
                import_status=LibraryItem.ImportStatus.READY,
            )
        )
        if submitted_url != canonical_url:
            bound_qs = bound_qs.filter(
                article__canonical_url=canonical_url, article__url_hash=url_hash,
            )
        item = bound_qs.first()
    else:
        item = (
            matching_import_items(user, canonical_url, url_hash, private=False)
            .defer("article__content_json")
            .filter(
                article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
                article__content_format=CONTENT_FORMAT_MARKDOWN_V1,
                article__content_json__isnull=False,
                article__word_count__gt=0,
                import_status=LibraryItem.ImportStatus.READY,
            )
            .first()
        )
    if item is None:
        return missing
    # Legacy or incomplete evidence falls back to the authenticated Django route,
    # never to an origin check. A key alone cannot prove that prose was published.
    receipt = job or (
        ImportJob.objects.filter(
            user=user, idempotency_key=item.idempotency_key,
        ).first()
        if item.idempotency_key
        else None
    )
    if (
        not receipt or receipt.status != ImportJob.Status.COMPLETED
        or not receipt.completed_at or receipt.error_category or receipt.provider_used in EXTENSION_IMPORT_PROVIDERS
        or receipt.provider_used.startswith("existing_")
    ):
        return missing
    article = item.article
    edition = dict(article_id=article.id, content_version=article.content_version, visibility_zone="public")
    if (
        len(article.content_sha256) != 64
        or article.r2_markdown_key != build_r2_markdown_key(**edition)
        or article.r2_sidecar_key != build_r2_sidecar_key(**edition)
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


@router.post(
    "/imports",
    response={200: ImportResponseSchema, 201: ImportResponseSchema, 400: ErrorResponseSchema},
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
        submitted_url = canonical_url
        if (
            payload.original_url
            and payload.saved_via != LibraryItem.SavedVia.AUTHORIZED_WEB
            and _has_verified_worker_secret(request)
        ):
            safe_original_url = validate_safe_public_url(payload.original_url, resolve_dns=False)
            submitted_url, _ = canonicalize_url(safe_original_url)
    except UnsafeURLError as exc:
        return Status(400, ErrorResponseSchema(code="invalid_url", message=str(exc)))

    source_type = detect_source_type(canonical_url)
    normalized_tags = _normalize_tags(payload.tags)
    reuse_provider = f"existing_{payload.saved_via}"
    is_private = payload.saved_via == LibraryItem.SavedVia.AUTHORIZED_WEB

    with transaction.atomic():
        job, claimed = reserve_import_job(user, idem_key, submitted_url, source_type)
        if not claimed:
            existing_item = None
            if job.submitted_url == submitted_url and job.provider_used not in EXTENSION_IMPORT_PROVIDERS:
                if _is_reuse_provider(job.provider_used, reuse_provider) and job.completed_at:
                    bound_id = _reuse_bound_item_id(job.provider_used, reuse_provider)
                    if bound_id is not None:
                        if not is_private:
                            bound_qs = (
                                LibraryItem.objects.select_related("article")
                                .defer("article__content_json")
                                .filter(
                                    pk=bound_id,
                                    user=user,
                                    saved_at__lte=job.completed_at,
                                    article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                                    article__owner_user=None,
                                )
                            )
                            if submitted_url != canonical_url:
                                bound_qs = bound_qs.filter(
                                    article__canonical_url=canonical_url, article__url_hash=url_hash,
                                )
                            existing_item = bound_qs.first()
                    else:
                        matching = matching_import_items(
                            user, canonical_url, url_hash, private=is_private
                        ).defer("article__content_json")
                        existing_item = matching.filter(saved_at__lte=job.completed_at).first()
                elif not job.provider_used.startswith("existing_"):
                    bound_qs = (
                        LibraryItem.objects.select_related("article")
                        .defer("article__content_json")
                        .filter(
                            user=user,
                            idempotency_key=idem_key,
                            saved_via=payload.saved_via,
                            article__visibility_zone=(
                                CanonicalArticle.VisibilityZone.PRIVATE
                                if is_private
                                else CanonicalArticle.VisibilityZone.PUBLIC
                            ),
                            article__owner_user=user if is_private else None,
                        )
                    )
                    if is_private or submitted_url != canonical_url:
                        bound_qs = bound_qs.filter(
                            article__canonical_url=canonical_url, article__url_hash=url_hash,
                        )
                    existing_item = bound_qs.first()
            if existing_item is not None:
                return Status(
                    200,
                    ImportResponseSchema(
                        deduplicated=True,
                        import_job_id=None if _is_reuse_provider(job.provider_used, reuse_provider) else job.id,
                        library_item=_serialize_library_item(
                            existing_item, _failed_json_ids([existing_item])
                        ),
                    ),
                )
            transaction.set_rollback(True)
            return Status(400, ErrorResponseSchema(
                code="invalid_idempotency_key", message="This key does not match an existing save.",
            ))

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

        existing_item = (
            LibraryItem.objects.select_related("article")
            .defer("article__content_json")
            .filter(user=user, article=article)
            .first()
        )
        if existing_item is not None:
            # Bind this explicit request while preserving the original save and its idempotency key.
            job.provider_used = (
                f"{reuse_provider}:{existing_item.id.hex}"
                if submitted_url != canonical_url
                else reuse_provider
            )
            job.status = ImportJob.Status.COMPLETED
            job.completed_at = timezone.now()
            job.save(update_fields=["provider_used", "status", "completed_at"])
            attempt = None
            if (
                existing_item.import_status in {LibraryItem.ImportStatus.FAILED, LibraryItem.ImportStatus.FALLBACK}
                and article.source_type == CanonicalArticle.SourceType.WEB
                and article.access_state not in {
                    CanonicalArticle.AccessState.PUBLIC_FULL, CanonicalArticle.AccessState.AUTHORIZED_FULL,
                }
                and not article_has_stored_content(article)
            ):
                attempt = ImportJob.objects.select_for_update().filter(
                    user=user, idempotency_key=existing_item.idempotency_key,
                    submitted_url__in={canonical_url, submitted_url},
                    status__in=[ImportJob.Status.FAILED, ImportJob.Status.FALLBACK],
                ).first()
            if attempt is None:
                return Status(
                    200,
                    ImportResponseSchema(
                        deduplicated=True,
                        import_job_id=None,
                        library_item=_serialize_library_item(
                            existing_item, _failed_json_ids([existing_item])
                        ),
                    ),
                )

            item, job = existing_item, attempt
            job.retry_count += 1
            job.status = ImportJob.Status.FETCHING
            job.processing_started_at = timezone.now()
            job.completed_at = None
            job.error_category = ""
            job.save(update_fields=["retry_count", "status", "processing_started_at", "completed_at", "error_category"])
        else:
            max_order = (
                LibraryItem.objects.filter(user=user, state=LibraryItem.State.QUEUE)
                .aggregate(max_order=Max("queue_order"))
                .get("max_order")
            )
            next_order = (max_order if max_order is not None else 0.0) + 1000.0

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
    storage_write_failed = False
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
        except Exception as exc:
            article.refresh_from_db()
            persisted_from_edge = False
            if is_storage_write_error(exc):
                storage_write_failed = True
                record_bodyless_web_verdict(
                    article,
                    CanonicalArticle.AccessState.FETCH_FAILED,
                    "storage_write_failed",
                )
                finish_unreadable_web_import(
                    item,
                    job,
                    (LibraryItem.ImportStatus.FAILED, ImportJob.Status.FAILED, "storage_write_failed"),
                    provider=(payload.preextracted_content.extractor_provider or "edge_preextracted")[:64],
                )

    # Existing web content must be reopened by its real owner before reporting
    # READY. An unreadable stored pointer never starts a second extraction.
    # A real miss keeps the existing live-only extraction fallback.
    has_stored_content = _article_has_stored_content(article)
    if (
        not persisted_from_edge
        and not storage_write_failed
        and (has_stored_content or not os.environ.get("PYTEST_CURRENT_TEST"))
    ):
        try:
            mark_import_job_extracted(article=article, item=item, job=job)
        except Exception as exc:
            if is_storage_write_error(exc):
                record_bodyless_web_verdict(
                    article,
                    CanonicalArticle.AccessState.FETCH_FAILED,
                    "storage_write_failed",
                )
            finish_unreadable_web_import(
                item,
                job,
                (
                    LibraryItem.ImportStatus.FAILED,
                    ImportJob.Status.FAILED,
                    "storage_write_failed" if is_storage_write_error(exc) else type(exc).__name__[:64],
                ),
                provider=job.provider_used or "",
            )

    return Status(
        200 if existing_item is not None else 201,
        ImportResponseSchema(
            deduplicated=existing_item is not None,
            import_job_id=None if existing_item is not None else job.id,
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
    "/tags",
    response={200: LibraryTagListResponseSchema},
    operation_id="listLibraryTags",
)
def list_library_tags(request: Any):
    user = _get_current_user(request)
    qs = LibraryItem.objects.filter(
        Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        | Q(article__owner_user=user),
        user=user,
    ).values_list("tags", flat=True)
    counts: dict[str, int] = {}
    for raw_tags in qs:
        if not isinstance(raw_tags, list):
            continue
        for tag in _normalize_tags([str(t) for t in raw_tags if t is not None]):
            counts[tag] = counts.get(tag, 0) + 1
    ordered = sorted(counts.items(), key=lambda entry: (-entry[1], entry[0]))
    return Status(
        200,
        LibraryTagListResponseSchema(
            tags=[LibraryTagCountSchema(name=name, count=count) for name, count in ordered]
        ),
    )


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

    qs = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(
            Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
            | Q(article__owner_user=user),
            user=user,
        )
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

    if max_minutes is not None:
        qs = qs.filter(
            Q(
                article__duration_seconds__isnull=False,
                article__duration_seconds__lte=max_minutes * 60,
            )
            | Q(
                article__duration_seconds__isnull=True,
                article__word_count__lte=max_minutes * READING_WPM,
            )
        )

    has_tag_filter = tag is not None and bool(tag.strip())
    has_query_filter = q is not None and bool(q.strip())
    target_tag = ""
    query_lower = ""

    if has_tag_filter:
        assert tag is not None
        target_tag = tag.strip().lower()
        tag_json_utf8 = json.dumps(target_tag, ensure_ascii=False)
        tag_json_ascii = json.dumps(target_tag, ensure_ascii=True)
        qs = qs.annotate(_tags_text=Cast("tags", TextField()))
        tag_q = Q(_tags_text__icontains=tag_json_utf8)
        if tag_json_ascii != tag_json_utf8:
            tag_q |= Q(_tags_text__icontains=tag_json_ascii)
        if connection.vendor == "postgresql":
            tag_q |= Q(tags__contains=[target_tag])
        qs = qs.filter(tag_q)

    if has_query_filter:
        assert q is not None
        query_clean = q.strip()
        query_lower = query_clean.lower()
        query_ascii = json.dumps(query_clean, ensure_ascii=True)[1:-1]
        qs = qs.annotate(
            _q_tags_text=Cast("tags", TextField()),
            _q_authors_text=Cast("article__authors", TextField()),
        )
        text_q = (
            Q(article__title__icontains=query_clean)
            | Q(article__canonical_url__icontains=query_clean)
            | Q(article__source_domain__icontains=query_clean)
            | Q(note__icontains=query_clean)
            | Q(_q_tags_text__icontains=query_clean)
            | Q(_q_authors_text__icontains=query_clean)
        )
        if query_ascii != query_clean:
            text_q |= Q(_q_tags_text__icontains=query_ascii) | Q(
                _q_authors_text__icontains=query_ascii
            )
        qs = qs.filter(text_q)

    if sort == "manual":
        ordered_qs = qs.order_by("-is_pinned", "queue_order", "-saved_at", "id")
    elif sort == "date_added":
        ordered_qs = qs.order_by("-is_pinned", "-saved_at", "id")
    elif sort == "length":
        estimated_minutes_expr = Case(
            When(
                article__duration_seconds__isnull=False,
                then=Cast(F("article__duration_seconds"), FloatField()) / Value(60.0),
            ),
            default=Cast(F("article__word_count"), FloatField()) / Value(float(READING_WPM)),
            output_field=FloatField(),
        )
        ordered_qs = qs.annotate(_estimated_minutes=estimated_minutes_expr).order_by(
            "-is_pinned", "_estimated_minutes", "-saved_at", "id"
        )
    elif sort == "publish_date":
        ordered_qs = qs.order_by(
            "-is_pinned",
            F("article__published_at").desc(nulls_last=True),
            "-saved_at",
            "id",
        )
    else:
        ordered_qs = qs.order_by("-is_pinned", "queue_order", "-saved_at", "id")

    if not has_tag_filter and not has_query_filter:
        rows = list(ordered_qs[offset : offset + limit + 1])
        page = rows[:limit]
        json_ids = _failed_json_ids(page)
        next_cursor = _encode_cursor(offset + limit) if len(rows) > limit else None
    else:
        need = offset + limit + 1
        matched: list[LibraryItem] = []
        json_ids = set()
        sql_offset = 0
        batch_size = min(max(need, limit + 1), MAX_PAGE_SIZE * 2)
        while len(matched) < need:
            batch = list(ordered_qs[sql_offset : sql_offset + batch_size])
            if not batch:
                break
            sql_offset += len(batch)
            batch_json_ids = _failed_json_ids(batch) if has_query_filter else set()
            for item in batch:
                if has_tag_filter and target_tag not in [t.lower() for t in (item.tags or [])]:
                    continue
                if has_query_filter and not _matches_query(item, query_lower, batch_json_ids):
                    continue
                matched.append(item)
                if item.article_id in batch_json_ids:
                    json_ids.add(item.article_id)
                if len(matched) >= need:
                    break
            if len(batch) < batch_size:
                break

        page = matched[offset : offset + limit]
        if not has_query_filter:
            json_ids = _failed_json_ids(page)
        next_cursor = _encode_cursor(offset + limit) if len(matched) > offset + limit else None

    return Status(
        200,
        LibraryItemListResponseSchema(
            items=[_serialize_library_item(item, json_ids) for item in page],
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
        if payload.action == "archive":
            updated_count = LibraryItem.objects.filter(
                user=user, id__in=payload.item_ids
            ).update(state=LibraryItem.State.ARCHIVE, archived_at=timezone.now())
        elif payload.action == "queue":
            updated_count = LibraryItem.objects.filter(
                user=user, id__in=payload.item_ids
            ).update(state=LibraryItem.State.QUEUE, archived_at=None)
        elif payload.action == "delete":
            items = list(
                LibraryItem.objects.select_related("article")
                .defer("article__content_json")
                .filter(user=user, id__in=payload.item_ids)
            )
            updated_count = len(items)
            with article_deletions_on_commit() as pending:
                for missing_id in set(payload.item_ids) - {item.pk for item in items}:
                    retry_private_deletion(user, missing_id, pending=pending)
                for item in items:
                    delete_item_and_orphan_private_article(item, user, pending=pending)
        elif payload.action == "add_tags":
            items = list(
                LibraryItem.objects.only("id", "tags").filter(user=user, id__in=payload.item_ids)
            )
            updated_count = len(items)
            for item in items:
                item.tags = _normalize_tags(list(item.tags or []) + normalized_tags)
            if items:
                LibraryItem.objects.bulk_update(items, ["tags"])
        elif payload.action == "remove_tags":
            items = list(
                LibraryItem.objects.only("id", "tags").filter(user=user, id__in=payload.item_ids)
            )
            updated_count = len(items)
            remove_set = set(normalized_tags)
            for item in items:
                item.tags = [t for t in (item.tags or []) if t.lower() not in remove_set]
            if items:
                LibraryItem.objects.bulk_update(items, ["tags"])
        else:
            updated_count = 0

    return Status(200, BulkLibraryActionResponseSchema(updated_count=updated_count))


@router.get(
    "/items/{item_id}",
    response={200: LibraryItemSchema, 404: ErrorResponseSchema},
    operation_id="getLibraryItem",
)
def get_library_item(request: Any, item_id: UUID):
    user = _get_current_user(request)
    item = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=item_id, user=user)
        .first()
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
    return Status(200, _serialize_library_item(item, _failed_json_ids([item])))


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
        .select_related("article")
        .defer("article__content_json")
        .filter(id=item_id, user=user)
        .first()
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

    return Status(200, _serialize_library_item(item, _failed_json_ids([item])))


@router.delete(
    "/items/{item_id}",
    response={204: None, 404: ErrorResponseSchema},
    operation_id="deleteLibraryItem",
)
def delete_library_item(request: Any, item_id: UUID):
    user = _get_current_user(request)
    item = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=item_id, user=user)
        .first()
    )
    if item is None:
        if retry_private_deletion(user, item_id):
            return Status(204, None)
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    with transaction.atomic():
        delete_item_and_orphan_private_article(item, user)

    return Status(204, None)


def _build_article_content_payload(
    request: Any,
    article: CanonicalArticle,
    user: UserProfile,
    raw_payload: dict[str, Any],
    format_param: str | None = None,
) -> ArticleContentPayloadSchema:
    header_fmt = _extract_header(
        request, "X-ReaderPod-Content-Format", "HTTP_X_READERPOD_CONTENT_FORMAT"
    )
    requested_fmt = (format_param or header_fmt or "").strip().lower() or None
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

    return ArticleContentPayloadSchema(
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
    )


def _extract_reextract_blocks(preextracted: PreextractedContentSchema) -> list[dict[str, Any]]:
    raw_blocks: list[dict[str, Any]] = []
    valid_source_blocks: list[PreextractedBlockSchema] = []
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
        valid_source_blocks.append(blk)

    if not raw_blocks:
        return []

    built_blocks = build_content_blocks(raw_blocks)
    serialized_blocks: list[dict[str, Any]] = []
    for idx, built in enumerate(built_blocks):
        block_dict = built.to_dict()
        incoming_locator = (
            valid_source_blocks[idx].locator_id if idx < len(valid_source_blocks) else None
        )
        if incoming_locator and (
            LOCATOR_BLOCK_RE.match(incoming_locator) or LOCATOR_ANY_RE.match(incoming_locator)
        ):
            block_dict["locator_id"] = incoming_locator
        for meta_key in ("video_url", "embed_url", "duration_seconds", "provider", "type"):
            if meta_key in raw_blocks[idx]:
                block_dict[meta_key] = raw_blocks[idx][meta_key]
        serialized_blocks.append(block_dict)
    return serialized_blocks


_REEXTRACT_ELIGIBLE_SOURCE_TYPES = frozenset(
    {CanonicalArticle.SourceType.WEB, CanonicalArticle.SourceType.X_POST}
)
_REEXTRACT_INELIGIBLE_SAVED_VIA = frozenset(
    {"file_import", LibraryItem.SavedVia.AUTHORIZED_WEB}
)


def _check_reextract_eligibility(item: LibraryItem, article: CanonicalArticle) -> tuple[str, str] | None:
    """Return `(error_code, message)` if the item/article cannot be re-extracted, else None."""
    if (
        article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
        or article.owner_user_id is not None
        or article.access_state == CanonicalArticle.AccessState.AUTHORIZED_FULL
        or item.saved_via in _REEXTRACT_INELIGIBLE_SAVED_VIA
        or item.client_saved_via in _REEXTRACT_INELIGIBLE_SAVED_VIA
        or article.source_type not in _REEXTRACT_ELIGIBLE_SOURCE_TYPES
    ):
        return (
            "reextract_not_eligible",
            "This library item is not eligible for public web re-extraction.",
        )
    if article.access_state == CanonicalArticle.AccessState.PAYWALL_PREVIEW:
        return (
            "reextract_withheld",
            "This article is classified as paywalled and cannot be overwritten via public re-extraction.",
        )
    try:
        validate_safe_public_url(article.canonical_url, resolve_dns=False)
    except UnsafeURLError:
        return (
            "reextract_not_eligible",
            "This library item does not have a valid public HTTP(S) URL for re-extraction.",
        )

    policy = evaluate_extraction_policy(article.canonical_url)
    if (
        policy.is_blocklisted
        or discover_owner_paywall_held(article.canonical_url)
        or discover_owner_paywall_held(article.source_domain)
    ):
        return (
            "reextract_withheld",
            "This publication is excluded from public re-extraction.",
        )

    if (
        CatalogItem.objects.filter(article_id=article.id)
        .filter(
            Q(
                rights_state__in=(
                    CatalogItem.RightsState.WITHDRAWN,
                    CatalogItem.RightsState.ACCESS_RESTRICTED,
                )
            )
            | Q(source__is_withdrawn=True)
        )
        .exists()
    ):
        return (
            "reextract_withheld",
            "This publication or article has been withdrawn or access-restricted.",
        )
    return None


@router.post(
    "/items/{item_id}/reextract",
    response={
        200: LibraryItemReextractResponseSchema,
        403: ErrorResponseSchema,
        404: ErrorResponseSchema,
        422: ErrorResponseSchema,
        502: ErrorResponseSchema,
    },
    operation_id="reextractLibraryItem",
)
def reextract_library_item(
    request: Any,
    item_id: UUID,
    payload: ReextractLibraryItemRequestSchema,
    format: str | None = Query(default=None),
):
    """Reuse an accepted edition; only complete an unaccepted first capture."""
    user = _get_current_user(request)
    if not _has_manual_reextract_attestation(request):
        return Status(
            403,
            ErrorResponseSchema(
                code="reextract_forbidden",
                message="Manual re-extraction requires a verified Edge Worker request.",
            ),
        )

    item = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=item_id, user=user)
        .first()
    )
    if item is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    article = item.article
    try:
        assert_can_read_article(
            visibility_zone=article.visibility_zone,
            owner_user_id=article.owner_user_id,
            requesting_user_id=user.id,
        )
    except TenantIsolationError:
        return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))

    proposed_hero = None
    with transaction.atomic():
        # All writers serialize on the canonical article. Lock the requesting owner's
        # still-present item before any storage mutation, then recheck rights and scope.
        locked_article = CanonicalArticle.objects.select_for_update().filter(id=article.id).first()
        if locked_article is None:
            return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
        locked_item = LibraryItem.objects.select_for_update().filter(
            id=item.id, user=user, article_id=locked_article.id
        ).first()
        if locked_item is None:
            return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
        locked_item.article = locked_article
        try:
            assert_can_read_article(
                visibility_zone=locked_article.visibility_zone,
                owner_user_id=locked_article.owner_user_id,
                requesting_user_id=user.id,
            )
        except TenantIsolationError:
            return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
        eligibility_error = _check_reextract_eligibility(locked_item, locked_article)
        if eligibility_error is not None:
            return Status(422, ErrorResponseSchema(code=eligibility_error[0], message=eligibility_error[1]))

        has_stored_content = article_has_stored_content(locked_article)
        accepted = locked_article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL and (
            has_stored_content or locked_item.import_status == LibraryItem.ImportStatus.READY
        )
        if not accepted:
            preextracted = payload.preextracted_content
            if preextracted is None:
                return Status(
                    422,
                    ErrorResponseSchema(
                        code="reextract_first_capture_required",
                        message="This article does not have an accepted edition yet.",
                    ),
                )
            if preextracted.access_state != CanonicalArticle.AccessState.PUBLIC_FULL:
                error_code = (
                    "reextract_withheld"
                    if preextracted.access_state == CanonicalArticle.AccessState.PAYWALL_PREVIEW
                    else "reextract_invalid_content"
                )
                return Status(
                    422,
                    ErrorResponseSchema(
                        code=error_code,
                        message="Only full public extracted content may complete the first edition.",
                    ),
                )

            if preextracted.canonical_url is not None and preextracted.canonical_url.strip():
                try:
                    safe_preextracted_url = validate_safe_public_url(
                        preextracted.canonical_url.strip(), resolve_dns=False
                    )
                except UnsafeURLError:
                    return Status(
                        422,
                        ErrorResponseSchema(
                            code="reextract_not_eligible",
                            message="Re-extracted canonical URL is not a safe public HTTP(S) URL.",
                        ),
                    )
                resolved_policy = evaluate_extraction_policy(safe_preextracted_url)
                if resolved_policy.is_blocklisted or discover_owner_paywall_held(safe_preextracted_url):
                    return Status(
                        422,
                        ErrorResponseSchema(
                            code="reextract_withheld",
                            message="Re-extracted publication is excluded from public re-extraction.",
                        ),
                    )

            use_markdown = (
                preextracted.content_format == CONTENT_FORMAT_MARKDOWN_V1
                or preextracted.markdown_body is not None
            )
            parsed_doc: dict[str, Any] | None = None
            parsed_blocks: list[dict[str, Any]]
            if use_markdown:
                if preextracted.markdown_body is None or not preextracted.markdown_body.strip():
                    return Status(
                        422,
                        ErrorResponseSchema(
                            code="reextract_invalid_content",
                            message="Re-extracted markdown body is empty.",
                        ),
                    )
                normalized_md = preextracted.markdown_body.replace("\r\n", "\n").replace("\r", "\n")
                if preextracted.content_sha256 is not None:
                    expected_sha = preextracted.content_sha256.strip().lower()
                    if not expected_sha or sha256_text(normalized_md) != expected_sha:
                        return Status(
                            422,
                            ErrorResponseSchema(
                                code="reextract_checksum_mismatch",
                                message="Re-extracted markdown SHA-256 checksum did not match.",
                            ),
                        )
                try:
                    parsed_doc = parse_markdown_to_canonical_document(
                        preextracted.markdown_body,
                        sidecar=preextracted.sidecar,
                    )
                except (ValueError, TypeError):
                    return Status(
                        422,
                        ErrorResponseSchema(
                            code="reextract_invalid_content",
                            message="Re-extracted markdown or sidecar payload is malformed.",
                        ),
                    )
                parsed_blocks = parsed_doc["blocks"]
            else:
                if preextracted.content_sha256 is not None:
                    return Status(
                        422,
                        ErrorResponseSchema(
                            code="reextract_invalid_content",
                            message="content_sha256 requires a markdown_body payload.",
                        ),
                    )
                parsed_blocks = _extract_reextract_blocks(preextracted)

            if not has_readable_text_blocks(parsed_blocks):
                return Status(
                    422,
                    ErrorResponseSchema(
                        code="reextract_invalid_content",
                        message="Re-extracted content did not contain readable text blocks.",
                    ),
                )

            with transaction.atomic():
                locked_error = _check_reextract_eligibility(locked_item, locked_article)
                if locked_error is not None:
                    return Status(422, ErrorResponseSchema(code=locked_error[0], message=locked_error[1]))

                detected_lang_pre = (
                    preextracted.detected_language.strip()
                    if preextracted.detected_language and preextracted.detected_language.strip()
                    else infer_language_from_blocks(
                        parsed_blocks, preextracted.title or locked_article.title
                    )
                )

                # Only old unaccepted stored artifacts need a new storage version.
                if has_stored_content:
                    locked_article.content_version = max(1, int(locked_article.content_version or 1)) + 1
                try:
                    if use_markdown:
                        written = article_content_repo.write_article_content(
                            locked_article,
                            parsed_doc=parsed_doc,
                            detected_language=detected_lang_pre,
                            save_article=False,
                        )
                    else:
                        written = article_content_repo.write_article_content(
                            locked_article,
                            blocks=parsed_blocks,
                            detected_language=detected_lang_pre,
                            save_article=False,
                        )
                except Exception:
                    transaction.set_rollback(True)
                    return Status(
                        502,
                        ErrorResponseSchema(
                            code="reextract_storage_failed",
                            message="Failed to persist re-extracted article content.",
                        ),
                    )

                serialized_blocks = written["blocks"]
                detected_language = (
                    preextracted.detected_language.strip()
                    if preextracted.detected_language and preextracted.detected_language.strip()
                    else infer_language_from_blocks(
                        serialized_blocks, preextracted.title or locked_article.title
                    )
                )
                word_count = (
                    int(preextracted.word_count)
                    if preextracted.word_count is not None and preextracted.word_count >= 0
                    else compute_word_count_from_blocks(serialized_blocks)
                )

                new_title = (preextracted.title or "").strip()
                if new_title:
                    locked_article.title = new_title
                new_authors = _normalize_authors(preextracted.authors)
                if new_authors:
                    locked_article.authors = new_authors
                if preextracted.published_at is not None:
                    locked_article.published_at = preextracted.published_at
                locked_article.word_count = word_count
                locked_article.detected_language = detected_language
                locked_article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
                locked_article.fallback_reason = None
                if isinstance(locked_article.content_json, dict):
                    locked_article.content_json["detected_language"] = detected_language
                locked_article.save(
                    update_fields=[
                        "content_version",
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

                locked_item = (
                    LibraryItem.objects.select_for_update()
                    .filter(id=item.id, user=user, article_id=locked_article.id)
                    .first()
                )
                if locked_item is None:
                    transaction.set_rollback(True)
                    return Status(
                        404, ErrorResponseSchema(code="not_found", message="Library item not found.")
                    )
                locked_item.article = locked_article
                if (
                    locked_item.saved_via in _REEXTRACT_INELIGIBLE_SAVED_VIA
                    or locked_item.client_saved_via in _REEXTRACT_INELIGIBLE_SAVED_VIA
                ):
                    transaction.set_rollback(True)
                    return Status(
                        422,
                        ErrorResponseSchema(
                            code="reextract_not_eligible",
                            message="This library item is not eligible for public web re-extraction.",
                        ),
                    )
                locked_item.import_status = LibraryItem.ImportStatus.READY
                locked_item.save(update_fields=["import_status"])

            proposed_hero = preextracted.hero_image_url

    # Read the immutable edition outside the database transaction. An accepted
    # orphan is not permission to acquire content again. If a reviewed correction,
    # withdrawal or owner change races this read, fail closed on the final check.
    try:
        raw_payload = article_content_repo.read_article_content(
            locked_article, requesting_user_id=user.id
        ) if not accepted or has_stored_content else None
    except TenantIsolationError:
        return Status(404, ErrorResponseSchema(code="not_found", message="Article content not found."))
    except Exception as exc:
        if not is_storage_read_error(exc):
            raise
        raw_payload = None
    if (
        raw_payload is None
        or not stored_body_matches_article_edition(locked_article, raw_payload)
        or (
            raw_payload.get("content_format") == CONTENT_FORMAT_MARKDOWN_V1
            and locked_article.content_sha256
            and raw_payload.get("content_sha256") != locked_article.content_sha256
        )
        or not has_readable_text_blocks(raw_payload.get("blocks") or [])
    ):
        return Status(502, ErrorResponseSchema(
            code="reextract_storage_failed", message="Stored article content is unavailable."
        ))

    hero_image_url = _sanitize_media_url(proposed_hero)
    if hero_image_url is None:
        for blk in raw_payload.get("blocks", []):
            if blk.get("block_type") == "cover" and blk.get("media_ref"):
                hero_image_url = _sanitize_media_url(blk.get("media_ref"))
                if hero_image_url is not None:
                    break

    # The payload builder also reads stored transcripts. Keep that I/O outside
    # both lock windows, and serialize fresh library metadata after revalidation.
    content_payload = _build_article_content_payload(request, locked_article, user, raw_payload, format)

    with transaction.atomic():
        current_article = CanonicalArticle.objects.select_for_update().filter(id=locked_article.id).first()
        if current_article is None:
            return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
        current_item = LibraryItem.objects.select_for_update().filter(
            id=item_id, user=user, article_id=current_article.id
        ).first()
        if current_item is None:
            return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
        current_item.article = current_article
        try:
            assert_can_read_article(
                visibility_zone=current_article.visibility_zone,
                owner_user_id=current_article.owner_user_id,
                requesting_user_id=user.id,
            )
        except TenantIsolationError:
            return Status(404, ErrorResponseSchema(code="not_found", message="Library item not found."))
        eligibility_error = _check_reextract_eligibility(current_item, current_article)
        if eligibility_error is not None:
            return Status(422, ErrorResponseSchema(code=eligibility_error[0], message=eligibility_error[1]))
        if any(
            getattr(current_article, name) != getattr(locked_article, name)
            for name in (
                "content_version", "updated_at", "visibility_zone", "owner_user_id",
                "access_state", "fallback_reason", "canonical_url", "source_type", "source_domain",
                "content_format", "r2_content_key", "r2_markdown_key", "r2_sidecar_key",
                "content_sha256", "content_json",
            )
        ):
            return Status(502, ErrorResponseSchema(
                code="reextract_edition_changed", message="The stored article edition changed; please retry."
            ))
        return Status(
            200,
            LibraryItemReextractResponseSchema(
                library_item=_serialize_library_item(current_item),
                content=content_payload,
                hero_image_url=hero_image_url,
            ),
        )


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
    item = (
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=item_id, user=user)
        .first()
    )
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

    return Status(200, _build_article_content_payload(request, article, user, raw_payload, format))

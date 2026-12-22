"""Service-to-service RSS ingestion endpoints used by Cloudflare Queue/Workflow."""

from __future__ import annotations

import base64
import json
from datetime import UTC, datetime, timedelta
from typing import Annotated, Any, Literal
from uuid import UUID

from django.db import transaction
from django.db.models import Case, Exists, IntegerField, OuterRef, Q, Value, When
from django.utils import timezone
from ninja import Query, Router, Schema, Status
from pydantic import Field

from apps.discovery.author_api import worker_secret_auth
from apps.extraction.models import ImportJob
from apps.extraction.security import UnsafeURLError, canonicalize_url
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.ingestion.service import (
    ACTIVE_SUBSCRIPTION_STATUSES,
    active_pro_subscription_q,
    poll_feed_source,
    resolve_feed_route_kind,
)
from apps.library.api import ErrorResponseSchema, PreextractedContentSchema
from apps.library.import_processing import is_storage_write_error, mark_import_job_extracted
from apps.library.models import CanonicalArticle, LibraryItem

router = Router(tags=["internal-ingestion"])
MAX_DUE_FEEDS_PER_TICK = 100
IMPORT_PROCESSING_LEASE_TIMEOUT = timedelta(minutes=3)

FeedRouteKindLiteral = Literal["direct", "rsshub"]
FeedTierLiteral = Literal["pro", "free"]


class InternalDueFeedSchema(Schema):
    id: UUID
    canonical_feed_url: str
    route_kind: FeedRouteKindLiteral = "direct"
    effective_tier: FeedTierLiteral = "free"
    etag: str = ""
    last_modified: str = ""


class InternalDueFeedsResponseSchema(Schema):
    feeds: list[InternalDueFeedSchema] = Field(default_factory=list)
    has_more: bool = False
    next_cursor: str | None = None


def _encode_due_feeds_cursor(feed: FeedSource) -> str:
    payload = {
        "t": int(getattr(feed, "_tier_priority", 1)),
        "nr": int(getattr(feed, "_next_poll_null_rank", 1 if feed.next_poll_at is not None else 0)),
        "np": feed.next_poll_at.astimezone(UTC).isoformat() if feed.next_poll_at is not None else None,
        "ca": feed.created_at.astimezone(UTC).isoformat(),
        "id": str(feed.id),
    }
    raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    return base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")


def _decode_due_feeds_cursor(
    raw_cursor: str,
) -> tuple[int, int, datetime | None, datetime, UUID]:
    padded = raw_cursor + "=" * (-len(raw_cursor) % 4)
    try:
        decoded = json.loads(base64.urlsafe_b64decode(padded.encode("ascii")).decode("utf-8"))
        if not isinstance(decoded, dict):
            raise ValueError("Cursor payload must be a JSON object")
        tier_priority = int(decoded["t"])
        null_rank = int(decoded["nr"])
        if tier_priority not in (0, 1) or null_rank not in (0, 1):
            raise ValueError("Invalid cursor rank values")
        raw_np = decoded.get("np")
        if null_rank == 0:
            if raw_np is not None:
                raise ValueError("Null-ranked cursor must have null next_poll_at")
            next_poll_at = None
        else:
            if not isinstance(raw_np, str):
                raise ValueError("Non-null cursor missing next_poll_at")
            next_poll_at = datetime.fromisoformat(raw_np)
            if next_poll_at.tzinfo is None:
                next_poll_at = next_poll_at.replace(tzinfo=UTC)
        created_at = datetime.fromisoformat(str(decoded["ca"]))
        if created_at.tzinfo is None:
            created_at = created_at.replace(tzinfo=UTC)
        feed_id = UUID(str(decoded["id"]))
        return tier_priority, null_rank, next_poll_at, created_at, feed_id
    except Exception as exc:
        raise ValueError("Malformed due feeds pagination cursor") from exc


def _due_feeds_after_cursor_q(
    tier_priority: int,
    null_rank: int,
    next_poll_at: datetime | None,
    created_at: datetime,
    feed_id: UUID,
) -> Q:
    if null_rank == 0:
        same_tier_after = Q(next_poll_at__isnull=False) | (
            Q(next_poll_at__isnull=True)
            & (Q(created_at__gt=created_at) | Q(created_at=created_at, id__gt=feed_id))
        )
    else:
        assert next_poll_at is not None
        same_tier_after = Q(next_poll_at__isnull=False) & (
            Q(next_poll_at__gt=next_poll_at)
            | Q(next_poll_at=next_poll_at, created_at__gt=created_at)
            | Q(next_poll_at=next_poll_at, created_at=created_at, id__gt=feed_id)
        )

    if tier_priority == 0:
        # Cursor was in Pro tier: remaining Pro rows after cursor OR all Free rows.
        return Q(_is_pro=False) | (Q(_is_pro=True) & same_tier_after)
    # Cursor was in Free tier: only remaining Free rows after cursor.
    return Q(_is_pro=False) & same_tier_after


class InternalPollFeedRequestSchema(Schema):
    feed_id: UUID | None = None
    canonical_feed_url: str | None = None
    etag: str = ""
    last_modified: str = ""
    triggered_at: str | None = None


class InternalImportJobSchema(Schema):
    job_id: UUID
    url: str
    user_id: str | None = None
    source_type: str | None = None


class InternalPollFeedResponseSchema(Schema):
    feed_id: UUID
    status: str
    entries_created: int = 0
    entries_skipped: int = 0
    new_import_jobs: list[InternalImportJobSchema] = Field(default_factory=list)
    error_code: str | None = None


class InternalImportProcessRequestSchema(Schema):
    job_id: UUID
    url: str
    user_id: str | None = None
    source_type: str | None = None
    idempotency_key: str | None = None
    preextracted_content: PreextractedContentSchema | None = None


class InternalImportProcessResponseSchema(Schema):
    job_id: UUID
    status: str
    deduplicated: bool = False
    error_category: str | None = None


@router.get(
    "/feeds/due",
    response={200: InternalDueFeedsResponseSchema, 400: ErrorResponseSchema},
    auth=worker_secret_auth,
    operation_id="listDueInternalFeeds",
)
def list_due_feeds(
    request: Any,
    limit: Annotated[int, Query(ge=1, le=MAX_DUE_FEEDS_PER_TICK)] = MAX_DUE_FEEDS_PER_TICK,
    cursor: str | None = None,
):
    now = timezone.now()
    active_subs = FeedSubscription.objects.filter(
        feed_id=OuterRef("pk"),
        status__in=ACTIVE_SUBSCRIPTION_STATUSES,
    )
    pro_subs = active_subs.filter(active_pro_subscription_q(now))

    qs = (
        FeedSource.objects.annotate(
            _has_active_sub=Exists(active_subs),
            _is_pro=Exists(pro_subs),
            _tier_priority=Case(
                When(_is_pro=True, then=Value(0)),
                default=Value(1),
                output_field=IntegerField(),
            ),
            _next_poll_null_rank=Case(
                When(next_poll_at__isnull=True, then=Value(0)),
                default=Value(1),
                output_field=IntegerField(),
            ),
        )
        .filter(_has_active_sub=True)
        .filter(Q(next_poll_at__isnull=True) | Q(next_poll_at__lte=now))
    )

    if cursor is not None and cursor.strip() != "":
        try:
            c_tier, c_null_rank, c_next_poll_at, c_created_at, c_id = _decode_due_feeds_cursor(
                cursor.strip()
            )
        except ValueError as exc:
            return Status(400, ErrorResponseSchema(code="invalid_cursor", message=str(exc)))
        qs = qs.filter(
            _due_feeds_after_cursor_q(c_tier, c_null_rank, c_next_poll_at, c_created_at, c_id)
        )

    rows = list(
        qs.order_by("_tier_priority", "_next_poll_null_rank", "next_poll_at", "created_at", "id")[
            : limit + 1
        ]
    )
    has_more = len(rows) > limit
    page = rows[:limit]
    next_cursor = _encode_due_feeds_cursor(page[-1]) if has_more and page else None

    return Status(
        200,
        InternalDueFeedsResponseSchema(
            feeds=[
                InternalDueFeedSchema(
                    id=feed.id,
                    canonical_feed_url=feed.canonical_feed_url,
                    route_kind=resolve_feed_route_kind(feed.canonical_feed_url),
                    effective_tier="pro" if getattr(feed, "_is_pro", False) else "free",
                    etag=feed.etag or "",
                    last_modified=feed.last_modified or "",
                )
                for feed in page
            ],
            has_more=has_more,
            next_cursor=next_cursor,
        ),
    )


@router.post(
    "/feeds/{feed_id}/poll",
    response={200: InternalPollFeedResponseSchema, 404: ErrorResponseSchema, 409: ErrorResponseSchema},
    auth=worker_secret_auth,
    operation_id="pollInternalFeed",
)
def poll_internal_feed(request: Any, feed_id: UUID, payload: InternalPollFeedRequestSchema):
    feed = FeedSource.objects.filter(id=feed_id).first()
    if feed is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Feed source not found."))
    if payload.feed_id is not None and payload.feed_id != feed.id:
        return Status(409, ErrorResponseSchema(code="feed_id_mismatch", message="Path and payload feed ids differ."))
    if payload.canonical_feed_url and payload.canonical_feed_url != feed.canonical_feed_url:
        return Status(
            409,
            ErrorResponseSchema(
                code="feed_url_mismatch",
                message="The workflow snapshot no longer matches the canonical feed URL.",
            ),
        )

    result = poll_feed_source(feed, create_import_jobs=True)
    return Status(
        200,
        InternalPollFeedResponseSchema(
            feed_id=feed.id,
            status=result.status,
            entries_created=result.entries_created,
            entries_skipped=result.entries_skipped,
            new_import_jobs=[InternalImportJobSchema(**job) for job in (result.new_import_jobs or [])],
            error_code=result.error_code,
        ),
    )


@router.post(
    "/imports/process",
    response={
        200: InternalImportProcessResponseSchema,
        404: ErrorResponseSchema,
        409: ErrorResponseSchema,
        503: ErrorResponseSchema,
    },
    auth=worker_secret_auth,
    operation_id="processInternalImportJob",
)
def process_internal_import_job(request: Any, payload: InternalImportProcessRequestSchema):
    job = ImportJob.objects.select_related("user").filter(id=payload.job_id).first()
    if job is None:
        return Status(404, ErrorResponseSchema(code="not_found", message="Import job not found."))

    if payload.user_id:
        allowed_user_ids = {str(job.user.id), job.user.clerk_user_id}
        if payload.user_id not in allowed_user_ids:
            return Status(409, ErrorResponseSchema(code="user_mismatch", message="Payload user does not own this import job."))

    try:
        canonical_url, url_hash = canonicalize_url(payload.url)
    except UnsafeURLError as exc:
        return Status(409, ErrorResponseSchema(code="invalid_url", message=str(exc)))
    if canonical_url != job.submitted_url:
        return Status(409, ErrorResponseSchema(code="url_mismatch", message="Payload URL does not match the import job."))

    item = (
        LibraryItem.objects.select_related("article")
        .filter(user=job.user, article__url_hash=url_hash, article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
        .first()
    )
    if item is None:
        return Status(
            404,
            ErrorResponseSchema(code="library_item_not_found", message="No library item exists for this import job."),
        )

    if job.status in {ImportJob.Status.COMPLETED, ImportJob.Status.FALLBACK, ImportJob.Status.FAILED}:
        return Status(
            200,
            InternalImportProcessResponseSchema(
                job_id=job.id,
                status=job.status,
                deduplicated=True,
                error_category=job.error_category or None,
            ),
        )

    with transaction.atomic():
        locked_job = ImportJob.objects.select_for_update().get(pk=job.pk)
        if locked_job.status in {ImportJob.Status.COMPLETED, ImportJob.Status.FALLBACK, ImportJob.Status.FAILED}:
            return Status(
                200,
                InternalImportProcessResponseSchema(
                    job_id=locked_job.id,
                    status=locked_job.status,
                    deduplicated=True,
                    error_category=locked_job.error_category or None,
                ),
            )
        now = timezone.now()
        lease_active = (
            locked_job.status == ImportJob.Status.FETCHING
            and locked_job.processing_started_at is not None
            and locked_job.processing_started_at > now - IMPORT_PROCESSING_LEASE_TIMEOUT
        )
        if lease_active:
            return Status(
                503,
                ErrorResponseSchema(
                    code="import_processing_in_progress",
                    message="Another queue delivery is currently processing this import job; retry after the short lease expires.",
                ),
            )
        locked_job.status = ImportJob.Status.FETCHING
        locked_job.processing_started_at = now
        locked_job.retry_count += 1
        locked_job.save(update_fields=["status", "processing_started_at", "retry_count"])

    try:
        if payload.preextracted_content is not None:
            processed = mark_import_job_extracted(
                article=item.article,
                item=item,
                job=locked_job,
                preextracted_content=payload.preextracted_content,
            )
        else:
            processed = mark_import_job_extracted(article=item.article, item=item, job=locked_job)
    except Exception as exc:
        if not is_storage_write_error(exc):
            raise
        # Release the active lease so Cloudflare Queue retry can immediately re-attempt after transient R2 failure.
        ImportJob.objects.filter(
            pk=locked_job.pk,
            status=ImportJob.Status.FETCHING,
            retry_count=locked_job.retry_count,
        ).update(status=ImportJob.Status.QUEUED, processing_started_at=None)
        return Status(
            503,
            ErrorResponseSchema(
                code="storage_temporarily_unavailable",
                message="Content storage write failed transiently; retry the import job.",
            ),
        )
    return Status(
        200,
        InternalImportProcessResponseSchema(
            job_id=processed.id,
            status=processed.status,
            deduplicated=False,
            error_category=processed.error_category or None,
        ),
    )

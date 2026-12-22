"""Service-to-service RSS ingestion endpoints used by Cloudflare Queue/Workflow."""

from __future__ import annotations

from datetime import timedelta
from typing import Any
from uuid import UUID

from django.db import transaction
from django.db.models import Q
from django.utils import timezone
from ninja import Router, Schema, Status
from pydantic import Field

from apps.discovery.author_api import worker_secret_auth
from apps.extraction.models import ImportJob
from apps.extraction.security import UnsafeURLError, canonicalize_url
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.ingestion.service import poll_feed_source
from apps.library.api import ErrorResponseSchema, PreextractedContentSchema
from apps.library.import_processing import is_storage_write_error, mark_import_job_extracted
from apps.library.models import CanonicalArticle, LibraryItem

router = Router(tags=["internal-ingestion"])
MAX_DUE_FEEDS_PER_TICK = 100
IMPORT_PROCESSING_LEASE_TIMEOUT = timedelta(minutes=3)


class InternalDueFeedSchema(Schema):
    id: UUID
    canonical_feed_url: str
    etag: str = ""
    last_modified: str = ""


class InternalDueFeedsResponseSchema(Schema):
    feeds: list[InternalDueFeedSchema] = Field(default_factory=list)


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
    response={200: InternalDueFeedsResponseSchema},
    auth=worker_secret_auth,
    operation_id="listDueInternalFeeds",
)
def list_due_feeds(request: Any):
    now = timezone.now()
    due = (
        FeedSource.objects.filter(
            subscriptions__status__in=[FeedSubscription.Status.ACTIVE, FeedSubscription.Status.ERROR]
        )
        .filter(Q(next_poll_at__isnull=True) | Q(next_poll_at__lte=now))
        .distinct()
        .order_by("next_poll_at", "created_at")[:MAX_DUE_FEEDS_PER_TICK]
    )
    return Status(
        200,
        InternalDueFeedsResponseSchema(
            feeds=[
                InternalDueFeedSchema(
                    id=feed.id,
                    canonical_feed_url=feed.canonical_feed_url,
                    etag=feed.etag or "",
                    last_modified=feed.last_modified or "",
                )
                for feed in due
            ]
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

"""Service-to-service RSS ingestion endpoints used by Cloudflare Queue/Workflow."""

from __future__ import annotations

import json
from datetime import timedelta
from typing import Any
from uuid import UUID

from django.core.exceptions import RequestDataTooBig
from django.db import transaction
from django.db.models import Q
from django.utils import timezone
from ninja import Router, Schema, Status
from pydantic import Field

from apps.discovery.author_api import worker_secret_auth
from apps.discovery.paired_rpc import confirmed, verified_mount
from apps.extraction.models import ImportJob
from apps.extraction.security import UnsafeURLError, canonicalize_url
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.ingestion.service import poll_feed_source
from apps.library.api import ErrorResponseSchema
from apps.library.import_processing import mark_import_job_extracted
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

    processed = mark_import_job_extracted(article=item.article, item=item, job=locked_job)
    return Status(
        200,
        InternalImportProcessResponseSchema(
            job_id=processed.id,
            status=processed.status,
            deduplicated=False,
            error_category=processed.error_category or None,
        ),
    )


# Queue service only. Capture is never triggered by a reader GET, a public URL,
# or by a guessed grant in a user request. No caption body enters API errors.
def _caption_action(request, action):
    from django.http import JsonResponse

    from apps.extraction import publisher_intake

    mounted = verified_mount(request)

    def reply(status, *, code=200):
        return confirmed(JsonResponse(status, status=code), mounted)

    if (
        request.GET
        or request.headers.get("Cookie")
        or any(k in request.headers for k in ("Authorization", "X-ReaderPod-Api-User-Id"))
    ):
        return reply({"status": "denied"}, code=403)
    try:
        if request.content_type != "application/json" or len(request.body) > 2 * 1024 * 1024:
            return reply({"status": "invalid"}, code=400)
        values = json.loads(request.body)
        fields = {"article_id"}
        if action == "commit":
            fields.update({"edition", "media_sha256", "url", "mime", "language", "caption"})
        if (
            not isinstance(values, dict)
            or values.keys() != fields
            or not all(isinstance(v, str) and v for v in values.values())
            or str(UUID(values["article_id"])) != values["article_id"]
        ):
            return reply({"status": "invalid"}, code=400)
    except (ValueError, TypeError, RecursionError, RequestDataTooBig):
        return reply({"status": "invalid"}, code=400)
    try:
        handler = publisher_intake.plan if action == "plan" else publisher_intake.commit
        return reply(handler(**values))
    except Exception:
        return reply({"status": "unavailable"}, code=503)


@router.post("/publisher-captions/plan", auth=worker_secret_auth, include_in_schema=False)
def publisher_caption_plan(request):
    return _caption_action(request, "plan")


@router.post("/publisher-captions/commit", auth=worker_secret_auth, include_in_schema=False)
def publisher_caption_commit(request):
    return _caption_action(request, "commit")

import os
import secrets
from datetime import datetime
from typing import Annotated, Any, Literal
from uuid import UUID

from django.conf import settings
from django.http import HttpResponse
from ninja import Header, Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.models import UserProfile
from apps.sync.models import ExportJob
from apps.sync.service import (
    RecentHistoryChanged,
    create_and_build_export,
    get_erasure_status_by_token,
    get_or_create_entitlement,
    get_sync_snapshot,
    initiate_and_execute_erasure,
    process_revenuecat_webhook,
    pull_sync_deltas,
    push_sync_mutations,
    search_user_library,
    serialize_entitlement,
    serialize_export_job,
)

router = Router(tags=["sync-portability"])

EntityTypeLiteral = Literal[
    "library_item",
    "highlight",
    "note",
    "reading_progress",
    "listening_progress",
    "history_event",
]
SnapshotEntityTypeLiteral = Literal[
    "library_item",
    "highlight",
    "note",
    "listening_progress",
    "history_event",
    "recent_read",
]
OperationLiteral = Literal["upsert", "delete"]
PlatformLiteral = Literal["ios", "ipados"]


class ErrorResponseSchema(Schema):
    error_code: str
    message: str
    request_id: str | None = None


class SyncMutationSchema(Schema):
    mutation_id: UUID
    entity_type: EntityTypeLiteral
    entity_id: UUID
    operation: OperationLiteral
    base_version: int | None = None
    client_ts: datetime
    payload: dict[str, Any] = Field(default_factory=dict)


class SyncPushRequestSchema(Schema):
    device_id: str = Field(min_length=8, max_length=128)
    platform: PlatformLiteral
    device_name: str = Field(default="", max_length=128)
    app_version: str = Field(max_length=32)
    mutations: list[SyncMutationSchema] = Field(min_length=1, max_length=100)


class SyncMutationResultSchema(Schema):
    mutation_id: UUID
    status: Literal["applied", "conflict_merged", "duplicate_ignored", "rejected"]
    server_seq: int | None = None
    entity_version: int | None = None
    merged_payload: dict[str, Any] | None = None
    error_code: str | None = None


class SyncPushResponseSchema(Schema):
    server_cursor: int
    results: list[SyncMutationResultSchema]


class SyncChangeEntrySchema(Schema):
    seq: int
    entity_type: EntityTypeLiteral
    entity_id: UUID
    operation: OperationLiteral
    entity_version: int
    payload: dict[str, Any]
    origin_device_id: str
    created_at: datetime


class SyncPullResponseSchema(Schema):
    resync_required: bool
    min_valid_cursor: int
    next_cursor: int
    has_more: bool
    changes: list[SyncChangeEntrySchema]


class RecentHistoryChangedSchema(Schema):
    detail: Literal["refresh_recent_history"]


class SyncSnapshotResponseSchema(Schema):
    snapshot_cursor: int
    entity_type: SnapshotEntityTypeLiteral
    next_page_token: str | None = None
    items: list[dict[str, Any]]


class SearchHitSchema(Schema):
    hit_type: Literal["article", "transcript", "highlight", "note"]
    library_item_id: UUID
    article_id: UUID
    locator_id: str | None = None
    title: str
    authors: list[str]
    state: Literal["inbox", "queue", "archive"]
    snippet: str
    score: float


class SearchResponseSchema(Schema):
    query: str
    total: int
    hits: list[SearchHitSchema]


class UserEntitlementSchema(Schema):
    tier: Literal["free", "pro"]
    status: Literal["active", "grace_period", "billing_retry", "expired", "revoked"]
    pro_entitlement_active: bool
    product_id: str | None = None
    expires_at: datetime | None = None
    grace_period_expires_at: datetime | None = None
    verified_at: datetime


class RevenueCatEventSchema(Schema):
    id: str
    type: str
    app_user_id: str
    product_id: str | None = None
    entitlement_ids: list[str] = Field(default_factory=list)
    expiration_at_ms: int | None = None
    event_timestamp_ms: int
    store: str = "APP_STORE"


class RevenueCatWebhookPayloadSchema(Schema):
    api_version: str
    event: RevenueCatEventSchema


class RevenueCatWebhookResponseSchema(Schema):
    status: Literal["applied", "ignored_duplicate", "ignored_stale"]
    event_id: str


class CreateExportRequestSchema(Schema):
    include_markdown: bool = True
    notify_by_email: bool = True


class ExportJobSchema(Schema):
    id: UUID
    status: Literal["queued", "running", "ready", "expired", "failed"]
    format: Literal["zip_json_markdown"]
    download_url: str | None = None
    file_size_bytes: int | None = None
    sha256_checksum: str | None = None
    expires_at: datetime | None = None
    created_at: datetime
    completed_at: datetime | None = None


class CreateErasureRequestSchema(Schema):
    confirmation_phrase: str
    recent_auth_token: str


class ErasureAuditReceiptSchema(Schema):
    receipt_id: UUID
    user_id_sha256: str
    pg_rows_deleted: dict[str, int]
    deleted_r2_prefixes: list[str]
    r2_objects_deleted: int
    r2_verified_empty: bool
    clerk_deleted: bool
    completed_at: datetime


class ErasureRequestStatusSchema(Schema):
    job_id: UUID
    status: Literal[
        "pending",
        "purging_pg",
        "purging_r2",
        "verifying_r2",
        "deleting_clerk",
        "completed",
        "failed",
    ]
    receipt_token: str | None = None
    requested_at: datetime
    receipt: ErasureAuditReceiptSchema | None = None


def _get_current_user(request: Any) -> UserProfile:
    user = getattr(request, "auth", None)
    if not isinstance(user, UserProfile):
        raise PermissionError("Authenticated UserProfile required")
    return user


def _verify_revenuecat_webhook_auth(request: Any) -> bool:
    expected = getattr(
        settings,
        "REVENUECAT_WEBHOOK_SECRET",
        os.environ.get("REVENUECAT_WEBHOOK_SECRET", "dev-revenuecat-webhook-secret"),
    )
    auth_header = request.headers.get("Authorization", "")
    if not auth_header.startswith("Bearer "):
        return False
    provided = auth_header[len("Bearer ") :].strip()
    return bool(expected) and secrets.compare_digest(provided, expected)


# The parent router already mounts /sync. Keep the old, double-prefixed paths
# callable for existing clients without advertising them to new SDKs.
@router.post(
    "/push",
    response={200: SyncPushResponseSchema, 400: ErrorResponseSchema},
    operation_id="pushSyncMutations",
)
@router.post(
    "/sync/push",
    response={200: SyncPushResponseSchema, 400: ErrorResponseSchema},
    url_name="legacy_sync_push",
    include_in_schema=False,
)
def push_sync_mutations_endpoint(request: Any, payload: SyncPushRequestSchema):
    user = _get_current_user(request)
    res = push_sync_mutations(
        user=user,
        device_id=payload.device_id,
        platform=payload.platform,
        device_name=payload.device_name,
        app_version=payload.app_version,
        mutations=[m.model_dump() for m in payload.mutations],
    )
    return Status(200, SyncPushResponseSchema(**res))


@router.get(
    "/pull",
    response={200: SyncPullResponseSchema},
    operation_id="pullSyncDeltas",
)
@router.get(
    "/sync/pull",
    response={200: SyncPullResponseSchema},
    url_name="legacy_sync_pull",
    include_in_schema=False,
)
def pull_sync_deltas_endpoint(
    request: Any,
    cursor: Annotated[int, Query(ge=0)],
    device_id: Annotated[str, Query(min_length=8, max_length=128)],
    limit: Annotated[int, Query(ge=1, le=200)] = 100,
):
    user = _get_current_user(request)
    res = pull_sync_deltas(user=user, cursor=cursor, device_id=device_id, limit=limit)
    return Status(200, SyncPullResponseSchema(**res))


@router.get(
    "/snapshot",
    response={200: SyncSnapshotResponseSchema, 409: RecentHistoryChangedSchema},
    operation_id="getSyncSnapshot",
)
@router.get(
    "/sync/snapshot",
    response={200: SyncSnapshotResponseSchema, 409: RecentHistoryChangedSchema},
    url_name="legacy_sync_snapshot",
    include_in_schema=False,
)
def get_sync_snapshot_endpoint(
    request: Any,
    response: HttpResponse,
    entity_type: SnapshotEntityTypeLiteral,
    page_token: str | None = None,
    limit: Annotated[int, Query(ge=1, le=200)] = 100,
):
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    user = _get_current_user(request)
    try:
        res = get_sync_snapshot(
            user=user,
            entity_type=entity_type,
            page_token=page_token,
            limit=limit,
        )
    except RecentHistoryChanged:
        return Status(409, RecentHistoryChangedSchema(detail="refresh_recent_history"))
    return Status(200, SyncSnapshotResponseSchema(**res))


@router.get(
    "/search",
    response={200: SearchResponseSchema},
    operation_id="searchUserLibrary",
)
def search_user_library_endpoint(
    request: Any,
    q: Annotated[str, Query(min_length=1, max_length=256)],
    scope: Literal["all", "articles", "highlights", "notes"] = "all",
    state: Literal["inbox", "queue", "archive"] | None = None,
    limit: Annotated[int, Query(ge=1, le=50)] = 20,
    offset: Annotated[int, Query(ge=0)] = 0,
):
    user = _get_current_user(request)
    res = search_user_library(
        user=user,
        q=q,
        scope=scope,
        state=state,
        limit=limit,
        offset=offset,
    )
    return Status(200, SearchResponseSchema(**res))


@router.get(
    "/entitlements/me",
    response={200: UserEntitlementSchema},
    operation_id="getMyEntitlement",
)
def get_my_entitlement(request: Any):
    user = _get_current_user(request)
    entitlement = get_or_create_entitlement(user)
    return Status(200, UserEntitlementSchema(**serialize_entitlement(entitlement, user)))


@router.post(
    "/entitlements/sync",
    response={200: UserEntitlementSchema},
    operation_id="reconcileRevenueCatEntitlement",
)
def reconcile_revenuecat_entitlement(request: Any):
    user = _get_current_user(request)
    entitlement = get_or_create_entitlement(user)
    return Status(200, UserEntitlementSchema(**serialize_entitlement(entitlement, user)))


@router.post(
    "/billing/webhooks/revenuecat",
    auth=None,
    response={200: RevenueCatWebhookResponseSchema, 401: ErrorResponseSchema},
    operation_id="ingestRevenueCatWebhook",
)
def ingest_revenuecat_webhook(request: Any, payload: RevenueCatWebhookPayloadSchema):
    if not _verify_revenuecat_webhook_auth(request):
        return Status(
            401,
            ErrorResponseSchema(
                error_code="invalid_webhook_auth",
                message="Invalid RevenueCat webhook authorization secret.",
            ),
        )
    res = process_revenuecat_webhook(payload.event.model_dump())
    return Status(200, RevenueCatWebhookResponseSchema(**res))


@router.post(
    "/portability/exports",
    response={200: ExportJobSchema, 202: ExportJobSchema, 400: ErrorResponseSchema},
    operation_id="createPersonalDataExport",
)
def create_personal_data_export(
    request: Any,
    payload: CreateExportRequestSchema | None = None,
    idempotency_key: str | None = Header(default=None, alias="Idempotency-Key"),
):
    user = _get_current_user(request)
    if not idempotency_key or not (8 <= len(idempotency_key.strip()) <= 128):
        return Status(
            400,
            ErrorResponseSchema(
                error_code="invalid_idempotency_key",
                message="Idempotency-Key header is required and must be 8-128 characters.",
            ),
        )
    include_md = payload.include_markdown if payload is not None else True
    job, deduplicated = create_and_build_export(
        user=user,
        idempotency_key=idempotency_key.strip(),
        include_markdown=include_md,
    )
    return Status(200 if deduplicated else 202, ExportJobSchema(**serialize_export_job(job)))


@router.get(
    "/portability/exports/{job_id}",
    response={200: ExportJobSchema, 404: ErrorResponseSchema},
    operation_id="getPersonalDataExport",
)
def get_personal_data_export(request: Any, job_id: UUID):
    user = _get_current_user(request)
    job = ExportJob.objects.filter(id=job_id, user=user).first()
    if job is None:
        return Status(
            404,
            ErrorResponseSchema(error_code="not_found", message="Export job not found."),
        )
    return Status(200, ExportJobSchema(**serialize_export_job(job)))


@router.post(
    "/account/erasure-requests",
    response={202: ErasureRequestStatusSchema, 400: ErrorResponseSchema},
    operation_id="requestPermanentAccountErasure",
)
def request_permanent_account_erasure(request: Any, payload: CreateErasureRequestSchema):
    user = _get_current_user(request)
    try:
        erasure_req, receipt, receipt_token = initiate_and_execute_erasure(
            user=user,
            confirmation_phrase=payload.confirmation_phrase,
            recent_auth_token=payload.recent_auth_token,
        )
    except ValueError as exc:
        return Status(
            400,
            ErrorResponseSchema(error_code="invalid_erasure_request", message=str(exc)),
        )

    return Status(
        202,
        ErasureRequestStatusSchema(
            job_id=erasure_req.id,
            status=erasure_req.status,  # type: ignore[arg-type]
            receipt_token=receipt_token,
            requested_at=erasure_req.requested_at,
            receipt=ErasureAuditReceiptSchema(
                receipt_id=receipt.receipt_id,
                user_id_sha256=receipt.user_id_sha256,
                pg_rows_deleted=dict(receipt.pg_rows_deleted_json),
                deleted_r2_prefixes=list(receipt.r2_deleted_prefixes_json),
                r2_objects_deleted=receipt.r2_objects_deleted,
                r2_verified_empty=receipt.r2_verified_empty,
                clerk_deleted=receipt.clerk_deleted,
                completed_at=receipt.completed_at,
            ),
        ),
    )


@router.get(
    "/account/erasure-requests/{job_id}",
    auth=None,
    response={200: ErasureRequestStatusSchema, 404: ErrorResponseSchema},
    operation_id="getAccountErasureStatus",
)
def get_account_erasure_status(
    request: Any,
    job_id: UUID,
    receipt_token: str = Query(...),
):
    found = get_erasure_status_by_token(job_id=job_id, receipt_token=receipt_token)
    if found is None:
        return Status(
            404,
            ErrorResponseSchema(
                error_code="not_found",
                message="Erasure request not found or invalid receipt token.",
            ),
        )
    erasure_req, receipt = found
    receipt_schema = None
    if receipt is not None:
        receipt_schema = ErasureAuditReceiptSchema(
            receipt_id=receipt.receipt_id,
            user_id_sha256=receipt.user_id_sha256,
            pg_rows_deleted=dict(receipt.pg_rows_deleted_json),
            deleted_r2_prefixes=list(receipt.r2_deleted_prefixes_json),
            r2_objects_deleted=receipt.r2_objects_deleted,
            r2_verified_empty=receipt.r2_verified_empty,
            clerk_deleted=receipt.clerk_deleted,
            completed_at=receipt.completed_at,
        )
    return Status(
        200,
        ErasureRequestStatusSchema(
            job_id=erasure_req.id,
            status=erasure_req.status,  # type: ignore[arg-type]
            receipt_token=None,
            requested_at=erasure_req.requested_at,
            receipt=receipt_schema,
        ),
    )

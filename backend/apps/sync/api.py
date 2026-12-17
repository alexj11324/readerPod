import os
import secrets
from datetime import datetime
from typing import Annotated, Any, Literal
from uuid import UUID

from django.conf import settings
from django.http import HttpResponse
from ninja import Header, Query, Router, Schema, Status
from pydantic import Field

from apps.accounts.auth import ExistingClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.sync.models import ExportJob
from apps.sync.service import (
    REQUIRED_CONFIRMATION_PHRASE,
    AccountErasureUnavailableError,
    AccountErasureUpstreamError,
    OwnerStorageReconciliationError,
    RecentHistoryChanged,
    create_and_build_export,
    execute_permanent_account_erasure,
    get_or_create_entitlement,
    get_sync_snapshot,
    process_clerk_user_deleted_webhook,
    process_revenuecat_webhook,
    pull_sync_deltas,
    read_account_erasure_receipt,
    push_sync_mutations,
    search_user_library,
    serialize_entitlement,
    serialize_export_job,
    valid_erasure_receipt_secret,
    verify_clerk_svix_webhook_signature,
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
    recent_auth_token: str | None = None
    receipt_request_id: UUID | None = None
    receipt_access_secret: str | None = None


class ErasureCompletionReceiptSchema(Schema):
    receipt_id: UUID
    erasure_request_id: UUID
    status: Literal["completed"]
    clerk_deleted: bool
    r2_verified_empty: bool
    apple_token_revoked: bool
    apple_manual_revocation_required: bool
    completed_at: datetime


class ClerkWebhookResponseSchema(Schema):
    status: Literal["erased", "already_erased", "ignored"]
    event_type: str
    receipt_id: str | None = None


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


@router.post(
    "/push",
    response={200: SyncPushResponseSchema, 400: ErrorResponseSchema},
    operation_id="pushSyncMutations",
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


def _account_erasure_unavailable(response: HttpResponse):
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    return Status(
        503,
        ErrorResponseSchema(
            error_code="account_erasure_unavailable",
            message="Account deletion is currently unavailable. Your request did not start.",
        ),
    )


@router.post(
    "/account/erasure-requests",
    auth=ExistingClerkBearerAuth(),
    response={
        200: ErasureCompletionReceiptSchema,
        400: ErrorResponseSchema,
        502: ErrorResponseSchema,
        503: ErrorResponseSchema,
    },
    operation_id="requestPermanentAccountErasure",
)
def request_permanent_account_erasure(
    request: Any,
    payload: CreateErasureRequestSchema,
    response: HttpResponse,
):
    user = _get_current_user(request)
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    if payload.confirmation_phrase != REQUIRED_CONFIRMATION_PHRASE:
        return Status(
            400,
            ErrorResponseSchema(
                error_code="invalid_erasure_request",
                message="Confirmation phrase must match 'DELETE MY ACCOUNT' exactly.",
            ),
        )
    if payload.receipt_request_id is None or not valid_erasure_receipt_secret(payload.receipt_access_secret):
        return _account_erasure_unavailable(response)
    try:
        outcome = execute_permanent_account_erasure(
            user=user, request_id=payload.receipt_request_id, receipt_secret=payload.receipt_access_secret,
        )
    except AccountErasureUnavailableError:
        return _account_erasure_unavailable(response)
    except AccountErasureUpstreamError:
        return Status(
            502,
            ErrorResponseSchema(
                error_code="clerk_erasure_failed",
                message="Account deletion could not be confirmed. It may still be pending.",
            ),
        )
    except OwnerStorageReconciliationError:
        return Status(
            502,
            ErrorResponseSchema(
                error_code="owner_storage_erasure_failed",
                message="Account deletion is not confirmed; owner storage reconciliation remains pending.",
            ),
        )
    return Status(
        200,
        ErasureCompletionReceiptSchema(
            receipt_id=outcome.receipt_id,
            erasure_request_id=outcome.erasure_request_id,
            status="completed",
            clerk_deleted=outcome.clerk_deleted,
            r2_verified_empty=outcome.r2_verified_empty,
            apple_token_revoked=outcome.apple_token_revoked,
            apple_manual_revocation_required=outcome.apple_manual_revocation_required,
            completed_at=outcome.completed_at,
        ),
    )


@router.get(
    "/account/erasure-requests/{job_id}",
    auth=None,
    response={200: ErasureCompletionReceiptSchema, 202: ErrorResponseSchema, 404: ErrorResponseSchema, 503: ErrorResponseSchema},
    operation_id="getAccountErasureStatus",
)
def get_account_erasure_status(request: Any, job_id: UUID, response: HttpResponse):
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    scheme, _, secret = request.headers.get("Authorization", "").partition(" ")
    if scheme.lower() != "erasurereceipt":
        if not ExistingClerkBearerAuth()(request):
            return Status(401, ErrorResponseSchema(error_code="sign_in_required", message="Sign in required."))
        return _account_erasure_unavailable(response)
    recognized, receipt = read_account_erasure_receipt(request_id=job_id, receipt_secret=secret)
    if not recognized:
        return Status(404, ErrorResponseSchema(error_code="erasure_receipt_not_found", message="Receipt not found."))
    if receipt is None:
        return Status(202, ErrorResponseSchema(error_code="account_erasure_pending", message="Deletion is not yet confirmed."))
    return Status(200, ErasureCompletionReceiptSchema(
        receipt_id=receipt.receipt_id, erasure_request_id=receipt.erasure_request_id,
        status="completed", clerk_deleted=True, r2_verified_empty=True,
        apple_token_revoked=False, apple_manual_revocation_required=True,
        completed_at=receipt.completed_at,
    ))


@router.post(
    "/webhooks/clerk",
    auth=None,
    response={
        200: ClerkWebhookResponseSchema, 400: ErrorResponseSchema, 401: ErrorResponseSchema, 502: ErrorResponseSchema,
    },
    operation_id="ingestClerkWebhook",
)
def ingest_clerk_webhook(request: Any, response: HttpResponse):
    response["Cache-Control"] = "private, no-store"
    raw_body = bytes(getattr(request, "body", b"") or b"")
    svix_id = request.headers.get("svix-id", "")
    svix_timestamp = request.headers.get("svix-timestamp", "")
    svix_signature = request.headers.get("svix-signature", "")
    if not verify_clerk_svix_webhook_signature(
        raw_body,
        svix_id=svix_id,
        svix_timestamp=svix_timestamp,
        svix_signature=svix_signature,
    ):
        return Status(
            401,
            ErrorResponseSchema(
                error_code="invalid_webhook_auth",
                message="Invalid Clerk Svix webhook signature.",
            ),
        )
    try:
        import json as _json

        payload = _json.loads(raw_body.decode("utf-8"))
        if not isinstance(payload, dict):
            raise ValueError("Expected JSON object")
    except Exception:
        return Status(
            400,
            ErrorResponseSchema(
                error_code="invalid_webhook_payload",
                message="Webhook body must be a valid JSON object.",
            ),
        )
    try:
        res = process_clerk_user_deleted_webhook(payload)
    except (OwnerStorageReconciliationError, AccountErasureUnavailableError):
        return Status(502, ErrorResponseSchema(
            error_code="owner_storage_erasure_failed",
            message="Owner storage reconciliation remains pending.",
        ))
    return Status(200, ClerkWebhookResponseSchema(**res))

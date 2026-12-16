import hmac
import os
import secrets
from datetime import datetime
from typing import Annotated, Any, Literal
from uuid import UUID

import jwt
from django.conf import settings
from django.core.exceptions import RequestDataTooBig
from django.http import HttpResponse
from django.utils.cache import patch_vary_headers
from ninja import Header, Query, Router, Schema, Status
from ninja.errors import HttpError
from ninja.security import HttpBearer
from pydantic import ConfigDict, Field, StrictInt, ValidationError

from apps.accounts.auth import (
    ClerkBearerAuth,
    _get_worker_shared_secret,
    _source_pinned,
    _valid_clerk_session,
    existing_product_owner,
)
from apps.accounts.models import UserProfile
from apps.sync.models import ErasureRequest, ExportJob
from apps.sync.service import (
    ErasureOperationallyUnavailable,
    LibrarySearchChanged,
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
search_router = Router(tags=["search"])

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
    capabilities: list[str] = Field(default_factory=lambda: [
        "library_read_edition_v1", "library_read_action_edition_v1",
        "library_note_cas_v1", "reader_anchors_v2",
    ])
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


class SearchContinuationResponseSchema(SearchResponseSchema):
    search_continuity: Literal["v1"]
    next_page_token: str | None


class SearchChangedSchema(Schema):
    detail: Literal["refresh_library_search"]


class SearchBodySchema(Schema):
    model_config = ConfigDict(extra="forbid")

    q: str = Field(strict=True, min_length=1, max_length=256)
    scope: Literal["all", "articles", "highlights", "notes"] = "all"
    state: Literal["inbox", "queue", "archive"] | None = None
    limit: StrictInt = Field(default=20, ge=1, le=50)
    continuity: Literal["v1"] = "v1"
    page_token: str | None = Field(default=None, strict=True, min_length=1, max_length=256, pattern=r"^[A-Za-z0-9_:\-]+$")


class InvalidSearchBodySchema(Schema):
    detail: Literal["invalid_search_request"]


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
    policy: Literal["readerpod-erasure-v1"] | None = None
    # A negative-only route holds both clients without asking for an extra
    # bearer-like field. This is never step-up evidence or admission.
    recent_auth_token: str = ""


class ErasureRecoveryStatusSchema(Schema):
    job_id: UUID
    policy: Literal["readerpod-erasure-v1"]
    status: Literal["pending"]
    apple_revocation: Literal["pending"]


def _private(response: HttpResponse) -> None:
    response["Cache-Control"] = "private, no-store"
    response["Referrer-Policy"] = "no-referrer"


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


class PairedSyncOwnerAuth(HttpBearer):
    """Exactly the existing Clerk owner, paired through this authenticated Worker."""

    def authenticate(self, request: Any, token: str) -> UserProfile | None:
        from readerpod.release_readiness import mounted_artifact_id

        secret = _get_worker_shared_secret()
        declared_owner = request.headers.get("X-ReaderPod-Api-User-Id", "")
        if (
            not secret or not declared_owner
            or not hmac.compare_digest(request.headers.get("X-Worker-Secret", "").encode(), secret.encode())
        ):
            return None
        mounted = mounted_artifact_id()
        if (not mounted or mounted != request.headers.get("X-ReaderPod-Expected-Django-Artifact")
                or not _source_pinned()):
            raise HttpError(503, "sync_pair_unavailable")
        try:
            payload = ClerkBearerAuth.verified_clerk_payload(token)
        except (jwt.exceptions.PyJWKClientConnectionError, jwt.exceptions.PyJWKSetError, OSError) as exc:
            raise HttpError(503, "sync_pair_unavailable") from exc
        except (jwt.PyJWTError, TypeError, ValueError, OverflowError):
            return None
        if (
            not isinstance(payload, dict)
            or not _valid_clerk_session(payload, from_browser="Origin" in request.headers)
            or payload["sub"] != declared_owner
        ):
            return None
        # An unverified or missing owner is never provisioned by the private
        # command boundary. Both mounted identity and Clerk actor are known first.
        request.readerpod_verified_session = {
            key: payload[key] for key in ("iss","sub","sid","iat","nbf","exp","fva","act","sts","aud","azp")
            if key in payload
        }
        return existing_product_owner(declared_owner)


paired_sync_owner = PairedSyncOwnerAuth()


def _confirm_sync_peer(response: HttpResponse) -> None:
    from readerpod.release_readiness import mounted_artifact_id

    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    if mounted := mounted_artifact_id():
        response["X-ReaderPod-Django-Artifact"] = mounted


@router.post(
    "/internal/push-v1",
    auth=paired_sync_owner,
    response={200: SyncPushResponseSchema, 400: ErrorResponseSchema},
    include_in_schema=False,
    operation_id="pushSyncMutations",
)
def push_sync_mutations_endpoint(request: Any, payload: SyncPushRequestSchema, response: HttpResponse):
    user = _get_current_user(request)
    res = push_sync_mutations(
        user=user,
        device_id=payload.device_id,
        platform=payload.platform,
        device_name=payload.device_name,
        app_version=payload.app_version,
        mutations=[m.model_dump() for m in payload.mutations],
    )
    _confirm_sync_peer(response)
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
    "/internal/snapshot-v1",
    auth=paired_sync_owner,
    include_in_schema=False,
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
    _confirm_sync_peer(response)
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
    page = SyncSnapshotResponseSchema(**res)
    if _valid_clerk_session(request.readerpod_verified_session):
        page.capabilities.append("discover_save_v1")
    return Status(200, page)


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


_SEARCH_POST_RESPONSE = {
    200: SearchContinuationResponseSchema, 400: InvalidSearchBodySchema, 409: SearchChangedSchema,
}
_SEARCH_POST_BODY = {"requestBody": {
    "required": True, "content": {"application/json": {"schema": SearchBodySchema.model_json_schema()}},
}}


@search_router.post(
    "/search", response=_SEARCH_POST_RESPONSE, operation_id="searchUserLibraryJSON", openapi_extra=_SEARCH_POST_BODY,
)
def search_user_library_json(request: Any, response: HttpResponse):
    _private(response)
    patch_vary_headers(response, ["Authorization"])
    user = _get_current_user(request)
    if request.GET or request.content_type != "application/json":
        return Status(400, InvalidSearchBodySchema(detail="invalid_search_request"))
    try:
        # Validate with a route-local fixed error, including malformed JSON.
        # Neither a rejected field value nor the search itself belongs in the response.
        raw = request.body
        if len(raw) > 8192:
            return Status(400, InvalidSearchBodySchema(detail="invalid_search_request"))
        payload = SearchBodySchema.model_validate_json(raw)
    except (RequestDataTooBig, ValidationError):
        return Status(400, InvalidSearchBodySchema(detail="invalid_search_request"))
    try:
        res = search_user_library(
            user=user, q=payload.q, scope=payload.scope, state=payload.state, limit=payload.limit,
            continuity=True, page_token=payload.page_token,
        )
    except LibrarySearchChanged:
        return Status(409, SearchChangedSchema(detail="refresh_library_search"))
    return Status(200, SearchContinuationResponseSchema(**res))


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
    response={400: ErrorResponseSchema, 503: ErrorResponseSchema},
    operation_id="requestPermanentAccountErasure",
)
def request_permanent_account_erasure(
    request: Any, payload: CreateErasureRequestSchema, response: HttpResponse,
):
    user = _get_current_user(request)
    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "Authorization"
    try:
        initiate_and_execute_erasure(
            user=user,
            confirmation_phrase=payload.confirmation_phrase,
            recent_auth_token=payload.recent_auth_token,
        )
    except ErasureOperationallyUnavailable:
        return Status(
            503,
            ErrorResponseSchema(
                error_code="account_erasure_unavailable",
                message="Account deletion is currently unavailable. Your request did not start.",
            ),
        )
    except ValueError as exc:
        return Status(
            400,
            ErrorResponseSchema(error_code="invalid_erasure_request", message=str(exc)),
        )


@router.get(
    "/account/erasure-requests/{job_id}",
    auth=None,
    response={200: ErasureRecoveryStatusSchema, 404: ErrorResponseSchema, 503: ErrorResponseSchema},
    operation_id="getAccountErasureStatus",
)
def get_account_erasure_status(
    request: Any,
    response: HttpResponse,
    job_id: UUID,
):
    from readerpod.release_readiness import mounted_artifact_id

    response["Cache-Control"] = "private, no-store"
    response["Vary"] = "X-ReaderPod-Erasure-Receipt, Authorization"
    secret = _get_worker_shared_secret()
    mounted = mounted_artifact_id()
    if not secret or not hmac.compare_digest(
        request.headers.get("X-Worker-Secret", "").encode(), secret.encode(),
    ):
        return Status(404, ErrorResponseSchema(
            error_code="not_found", message="Erasure request not found or invalid receipt token.",
        ))
    if not mounted or mounted != request.headers.get("X-ReaderPod-Expected-Django-Artifact") or not _source_pinned():
        return Status(503, ErrorResponseSchema(
            error_code="account_erasure_unavailable",
            message="Account deletion status is currently unavailable.",
        ))
    response["X-ReaderPod-Django-Artifact"] = mounted
    receipt_token = request.headers.get("X-ReaderPod-Erasure-Receipt")
    expected_path = f"/v1/sync/account/erasure-requests/{job_id}"
    found = None if (request.path_info != expected_path or request.META.get("QUERY_STRING")) else get_erasure_status_by_token(
        job_id=job_id, receipt_token=receipt_token,
    )
    if found is None:
        return Status(
            404,
            ErrorResponseSchema(
                error_code="not_found",
                message="Erasure request not found or invalid receipt token.",
            ),
        )
    erasure_req, _ = found
    if erasure_req.status not in {
        ErasureRequest.Status.PENDING, ErasureRequest.Status.PURGING_PG,
        ErasureRequest.Status.PURGING_R2, ErasureRequest.Status.VERIFYING_R2,
        ErasureRequest.Status.DELETING_CLERK,
    }:
        # Historical booleans do not prove issuer, Apple or storage completion.
        return Status(503, ErrorResponseSchema(
            error_code="account_erasure_unavailable",
            message="Account deletion status is currently unavailable.",
        ))
    return Status(
        200,
        ErasureRecoveryStatusSchema(
            job_id=erasure_req.id,
            policy="readerpod-erasure-v1",
            status="pending",
            apple_revocation="pending",
        ),
    )

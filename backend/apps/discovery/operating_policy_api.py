"""Authenticated service/operator API for Discover hot-updatable operating policy & audit."""

from __future__ import annotations

import hmac
import json
from typing import Any, Literal
from uuid import UUID, uuid4

from django.http import HttpResponse
from ninja import Query, Router, Schema, Status
from ninja.security.base import AuthBase
from pydantic import Field

from apps.accounts.auth import _extract_header, _get_worker_shared_secret
from apps.discovery.author_api import WORKER_SERVICE, _WorkerServicePrincipal, worker_secret_auth
from apps.discovery.operating_policy import (
    OPERATING_POLICY_PROPAGATION_TTL_SECONDS,
    OperatingPolicyConflictError,
    OperatingPolicyUnavailable,
    OperatingPolicyValidationError,
    apply_discover_source_update,
    apply_operating_policy_update,
    list_operating_policy_audit,
    list_operating_policy_revisions,
    read_operating_policy,
    record_rejected_audit,
    record_unauthorized_policy_attempt,
    rollback_operating_policy,
)
from apps.library.api import ErrorResponseSchema

router = Router(tags=["discovery-operating-policy"])

OPERATING_POLICY_REVISION_HEADER = "X-ReaderPod-Operating-Policy-Revision"
OPERATING_POLICY_DIGEST_HEADER = "X-ReaderPod-Operating-Policy-Digest"

_FORBIDDEN_PAYWALL_KEYS = frozenset(
    {
        "paywall",
        "paywall_domains",
        "owner_paywall",
        "owner_paywall_domains",
        "discover_owner_paywall",
        "paywall_allowlist",
        "known_paywalled_domains",
        "domains",
    }
)


class AuditedPolicyWriteAuth(AuthBase):
    """Fail-closed service auth that durably audits every unauthorized mutation attempt."""

    openapi_type = "apiKey"
    openapi_scheme = "workerSecret"

    def __call__(self, request: Any) -> _WorkerServicePrincipal | None:
        expected_secret = _get_worker_shared_secret()
        provided_secret = _extract_header(request, "X-Worker-Secret", "HTTP_X_WORKER_SECRET")
        forwarded_user_id = _extract_header(
            request, "X-ReaderPod-Api-User-Id", "HTTP_X_READERPOD_API_USER_ID"
        )
        if (
            not forwarded_user_id
            and expected_secret
            and provided_secret
            and hmac.compare_digest(provided_secret, expected_secret)
        ):
            return WORKER_SERVICE

        correlation_id = _extract_header(request, "X-Request-Id", "HTTP_X_REQUEST_ID") or ""
        try:
            record_unauthorized_policy_attempt(
                method=getattr(request, "method", "POST"),
                path=getattr(request, "path", "/v1/discover/catalog/operating-policy"),
                has_user_proxy=bool(forwarded_user_id),
                correlation_id=correlation_id,
            )
        except Exception:
            # Never fail open if audit persistence encounters a transient error.
            pass
        return None


audited_policy_write_auth = AuditedPolicyWriteAuth()


class PublisherTiersSchema(Schema):
    top_publishers: list[str]
    ordinary_publishers: list[str]


class ConcentrationLimitsSchema(Schema):
    top_publisher_ceiling_pct: int
    normal_publisher_ceiling_pct: int
    independent_daily_cap: int


class SourceOverrideSchema(Schema):
    source_id: str | None = None
    target_feed_url: str
    is_active: bool | None = None
    feed_url_override: str | None = None


class DiscoverOperatingPolicySchema(Schema):
    schema_version: int
    revision: int
    digest: str
    updated_at: str | None = None
    updated_by: str
    reason: str
    propagation_ttl_seconds: int = OPERATING_POLICY_PROPAGATION_TTL_SECONDS
    publisher_tiers: PublisherTiersSchema
    concentration_limits: ConcentrationLimitsSchema
    source_overrides: list[SourceOverrideSchema] = Field(default_factory=list)


class DiscoverOperatingPolicyAuditEntrySchema(Schema):
    schema_version: int
    command_id: str
    occurred_at: str
    actor: str
    action: str
    target: str
    reason: str
    outcome: Literal["accepted", "rejected"]
    rejection_code: str | None = None
    expected_revision: int | None = None
    observed_revision: int | None = None
    resulting_revision: int | None = None
    source_revision: int | None = None
    correlation_id: str = ""
    before: Any = None
    after: Any = None


class DiscoverOperatingPolicyMutationResponseSchema(Schema):
    policy: DiscoverOperatingPolicySchema
    audit: DiscoverOperatingPolicyAuditEntrySchema


class DiscoverSourceUpdateResponseSchema(Schema):
    policy: DiscoverOperatingPolicySchema
    source: dict[str, Any]
    audit: DiscoverOperatingPolicyAuditEntrySchema


class DiscoverOperatingPolicyRevisionsResponseSchema(Schema):
    revisions: list[DiscoverOperatingPolicySchema]


class DiscoverOperatingPolicyAuditResponseSchema(Schema):
    entries: list[DiscoverOperatingPolicyAuditEntrySchema]


def _set_policy_headers(response: HttpResponse, policy_dict: dict[str, Any]) -> None:
    response["Cache-Control"] = "private, no-store"
    response[OPERATING_POLICY_REVISION_HEADER] = str(policy_dict["revision"])
    response[OPERATING_POLICY_DIGEST_HEADER] = str(policy_dict["digest"])


def _parse_json_object(
    request: Any,
    *,
    action: str,
    target: str,
    allowed_keys: frozenset[str],
) -> tuple[dict[str, Any] | None, Status | None]:
    correlation_id = _extract_header(request, "X-Request-Id", "HTTP_X_REQUEST_ID") or ""
    raw_body = getattr(request, "body", b"") or b""
    if len(raw_body) > 65_536:
        record_rejected_audit(
            actor="service",
            action=action,
            target=target,
            reason="Operating policy request payload exceeded maximum size.",
            rejection_code="payload_too_large",
            correlation_id=correlation_id,
        )
        return None, Status(
            400, ErrorResponseSchema(code="payload_too_large", message="Request payload too large.")
        )
    try:
        parsed = json.loads(raw_body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        record_rejected_audit(
            actor="service",
            action=action,
            target=target,
            reason="Operating policy mutation contained malformed JSON.",
            rejection_code="invalid_json",
            correlation_id=correlation_id,
        )
        return None, Status(
            400, ErrorResponseSchema(code="invalid_json", message="Request body must be valid JSON.")
        )
    if not isinstance(parsed, dict):
        record_rejected_audit(
            actor="service",
            action=action,
            target=target,
            reason="Operating policy mutation body must be a JSON object.",
            rejection_code="invalid_policy_schema",
            correlation_id=correlation_id,
        )
        return None, Status(
            422,
            ErrorResponseSchema(code="invalid_policy_schema", message="Request body must be a JSON object."),
        )

    keys = set(parsed.keys())
    if keys & _FORBIDDEN_PAYWALL_KEYS:
        record_rejected_audit(
            actor=str(parsed.get("actor") or "service"),
            action=action,
            target=target,
            reason=str(parsed.get("reason") or "Attempted paywall field mutation via operating policy."),
            rejection_code="paywall_policy_out_of_scope",
            expected_revision=parsed.get("expected_revision")
            if type(parsed.get("expected_revision")) is int
            else None,
            correlation_id=correlation_id,
        )
        return None, Status(
            422,
            ErrorResponseSchema(
                code="paywall_policy_out_of_scope",
                message="Owner paywall domains and approval rules cannot be modified through operating policy.",
            ),
        )
    unknown = sorted(keys - allowed_keys)
    if unknown:
        record_rejected_audit(
            actor=str(parsed.get("actor") or "service"),
            action=action,
            target=target,
            reason=str(parsed.get("reason") or "Unknown field in operating policy mutation."),
            rejection_code="invalid_policy_schema",
            expected_revision=parsed.get("expected_revision")
            if type(parsed.get("expected_revision")) is int
            else None,
            correlation_id=correlation_id,
            requested={"unknown_fields": unknown},
        )
        return None, Status(
            422,
            ErrorResponseSchema(
                code="invalid_policy_schema",
                message=f"Unknown field(s): {', '.join(unknown)}.",
            ),
        )
    return parsed, None


def _parse_command_id(
    parsed: dict[str, Any], *, action: str, target: str, correlation_id: str
) -> tuple[UUID | None, Status | None]:
    raw_cmd = parsed.get("command_id")
    if raw_cmd is None:
        return uuid4(), None
    if not isinstance(raw_cmd, str):
        record_rejected_audit(
            actor=str(parsed.get("actor") or "service"),
            action=action,
            target=target,
            reason=str(parsed.get("reason") or "Invalid command_id."),
            rejection_code="invalid_command_id",
            correlation_id=correlation_id,
        )
        return None, Status(
            422, ErrorResponseSchema(code="invalid_command_id", message="command_id must be a valid UUID.")
        )
    try:
        return UUID(raw_cmd), None
    except ValueError:
        record_rejected_audit(
            actor=str(parsed.get("actor") or "service"),
            action=action,
            target=target,
            reason=str(parsed.get("reason") or "Invalid command_id."),
            rejection_code="invalid_command_id",
            correlation_id=correlation_id,
        )
        return None, Status(
            422, ErrorResponseSchema(code="invalid_command_id", message="command_id must be a valid UUID.")
        )


@router.get(
    "/catalog/operating-policy",
    auth=worker_secret_auth,
    response={200: DiscoverOperatingPolicySchema, 503: ErrorResponseSchema},
    operation_id="getDiscoverOperatingPolicy",
)
def get_discover_operating_policy(request: Any, response: HttpResponse):
    """Return the single authoritative Discover operating policy snapshot from PostgreSQL."""
    response["Cache-Control"] = "private, no-store"
    try:
        policy = read_operating_policy()
    except OperatingPolicyUnavailable:
        return Status(
            503,
            ErrorResponseSchema(
                code="discover_operating_policy_unavailable",
                message="Discover operating policy authority is unavailable or corrupted.",
            ),
        )
    payload = policy.to_dict()
    _set_policy_headers(response, payload)
    return Status(200, DiscoverOperatingPolicySchema(**payload))


@router.post(
    "/catalog/operating-policy",
    auth=audited_policy_write_auth,
    response={
        200: DiscoverOperatingPolicyMutationResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
        409: ErrorResponseSchema,
        422: ErrorResponseSchema,
        503: ErrorResponseSchema,
    },
    operation_id="updateDiscoverOperatingPolicy",
)
def update_discover_operating_policy(request: Any, response: HttpResponse):
    """Hot-update publisher display tiers, concentration caps, and/or source overrides with audit."""
    response["Cache-Control"] = "private, no-store"
    correlation_id = _extract_header(request, "X-Request-Id", "HTTP_X_REQUEST_ID") or ""
    parsed, err = _parse_json_object(
        request,
        action="update_policy",
        target="discover_operating_policy",
        allowed_keys=frozenset(
            {
                "expected_revision",
                "command_id",
                "actor",
                "reason",
                "publisher_tiers",
                "concentration_limits",
                "source_overrides",
            }
        ),
    )
    if err is not None:
        return err
    assert parsed is not None
    command_id, cmd_err = _parse_command_id(
        parsed,
        action="update_policy",
        target="discover_operating_policy",
        correlation_id=correlation_id,
    )
    if cmd_err is not None:
        return cmd_err
    assert command_id is not None

    try:
        policy, audit_entry = apply_operating_policy_update(
            expected_revision=parsed.get("expected_revision"),
            command_id=command_id,
            actor=parsed.get("actor"),
            reason=parsed.get("reason"),
            publisher_tiers=parsed.get("publisher_tiers"),
            concentration_limits=parsed.get("concentration_limits"),
            source_overrides=parsed.get("source_overrides"),
            correlation_id=correlation_id,
        )
    except OperatingPolicyUnavailable:
        return Status(
            503,
            ErrorResponseSchema(
                code="discover_operating_policy_unavailable",
                message="Discover operating policy authority is unavailable or corrupted.",
            ),
        )
    except OperatingPolicyConflictError as exc:
        return Status(409, ErrorResponseSchema(code=exc.code, message=exc.message))
    except OperatingPolicyValidationError as exc:
        code = 404 if exc.code == "source_not_found" else 422
        return Status(code, ErrorResponseSchema(code=exc.code, message=exc.message))

    policy_dict = policy.to_dict()
    _set_policy_headers(response, policy_dict)
    return Status(
        200,
        DiscoverOperatingPolicyMutationResponseSchema(
            policy=DiscoverOperatingPolicySchema(**policy_dict),
            audit=DiscoverOperatingPolicyAuditEntrySchema(**audit_entry),
        ),
    )


@router.post(
    "/catalog/operating-policy/sources",
    auth=audited_policy_write_auth,
    response={
        200: DiscoverSourceUpdateResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
        409: ErrorResponseSchema,
        422: ErrorResponseSchema,
        503: ErrorResponseSchema,
    },
    operation_id="updateDiscoverOperatingSource",
)
def update_discover_operating_source(request: Any, response: HttpResponse):
    """Hot-update an enrolled DiscoverySource's enable/pause flag or feed endpoint with audit."""
    response["Cache-Control"] = "private, no-store"
    correlation_id = _extract_header(request, "X-Request-Id", "HTTP_X_REQUEST_ID") or ""
    parsed, err = _parse_json_object(
        request,
        action="update_source",
        target="discovery_source",
        allowed_keys=frozenset(
            {
                "expected_revision",
                "command_id",
                "actor",
                "reason",
                "source_id",
                "target_feed_url",
                "is_active",
                "feed_url",
            }
        ),
    )
    if err is not None:
        return err
    assert parsed is not None
    command_id, cmd_err = _parse_command_id(
        parsed,
        action="update_source",
        target="discovery_source",
        correlation_id=correlation_id,
    )
    if cmd_err is not None:
        return cmd_err
    assert command_id is not None

    raw_source_id = parsed.get("source_id")
    source_uuid: UUID | None = None
    if raw_source_id is not None:
        if not isinstance(raw_source_id, str):
            record_rejected_audit(
                command_id=command_id,
                actor=str(parsed.get("actor") or "service"),
                action="update_source",
                target="discovery_source",
                reason=str(parsed.get("reason") or "Invalid source_id."),
                rejection_code="invalid_source_id",
                correlation_id=correlation_id,
            )
            return Status(
                422, ErrorResponseSchema(code="invalid_source_id", message="source_id must be a valid UUID.")
            )
        try:
            source_uuid = UUID(raw_source_id)
        except ValueError:
            record_rejected_audit(
                command_id=command_id,
                actor=str(parsed.get("actor") or "service"),
                action="update_source",
                target="discovery_source",
                reason=str(parsed.get("reason") or "Invalid source_id."),
                rejection_code="invalid_source_id",
                correlation_id=correlation_id,
            )
            return Status(
                422, ErrorResponseSchema(code="invalid_source_id", message="source_id must be a valid UUID.")
            )

    try:
        policy, source_snap, audit_entry = apply_discover_source_update(
            expected_revision=parsed.get("expected_revision"),
            command_id=command_id,
            actor=parsed.get("actor"),
            reason=parsed.get("reason"),
            source_id=source_uuid,
            target_feed_url=parsed.get("target_feed_url"),
            is_active=parsed.get("is_active"),
            feed_url=parsed.get("feed_url"),
            correlation_id=correlation_id,
        )
    except OperatingPolicyUnavailable:
        return Status(
            503,
            ErrorResponseSchema(
                code="discover_operating_policy_unavailable",
                message="Discover operating policy authority is unavailable or corrupted.",
            ),
        )
    except OperatingPolicyConflictError as exc:
        return Status(409, ErrorResponseSchema(code=exc.code, message=exc.message))
    except OperatingPolicyValidationError as exc:
        code = 404 if exc.code == "source_not_found" else 422
        return Status(code, ErrorResponseSchema(code=exc.code, message=exc.message))

    policy_dict = policy.to_dict()
    _set_policy_headers(response, policy_dict)
    return Status(
        200,
        DiscoverSourceUpdateResponseSchema(
            policy=DiscoverOperatingPolicySchema(**policy_dict),
            source=source_snap,
            audit=DiscoverOperatingPolicyAuditEntrySchema(**audit_entry),
        ),
    )


@router.post(
    "/catalog/operating-policy/rollback",
    auth=audited_policy_write_auth,
    response={
        200: DiscoverOperatingPolicyMutationResponseSchema,
        400: ErrorResponseSchema,
        404: ErrorResponseSchema,
        409: ErrorResponseSchema,
        422: ErrorResponseSchema,
        503: ErrorResponseSchema,
    },
    operation_id="rollbackDiscoverOperatingPolicy",
)
def rollback_discover_operating_policy(request: Any, response: HttpResponse):
    """Roll back the Discover operating policy to a historical accepted revision."""
    response["Cache-Control"] = "private, no-store"
    correlation_id = _extract_header(request, "X-Request-Id", "HTTP_X_REQUEST_ID") or ""
    parsed, err = _parse_json_object(
        request,
        action="rollback_policy",
        target="discover_operating_policy",
        allowed_keys=frozenset({"target_revision", "expected_revision", "command_id", "actor", "reason"}),
    )
    if err is not None:
        return err
    assert parsed is not None
    command_id, cmd_err = _parse_command_id(
        parsed,
        action="rollback_policy",
        target="discover_operating_policy",
        correlation_id=correlation_id,
    )
    if cmd_err is not None:
        return cmd_err
    assert command_id is not None

    try:
        policy, audit_entry = rollback_operating_policy(
            target_revision=parsed.get("target_revision"),
            expected_revision=parsed.get("expected_revision"),
            command_id=command_id,
            actor=parsed.get("actor"),
            reason=parsed.get("reason"),
            correlation_id=correlation_id,
        )
    except OperatingPolicyUnavailable:
        return Status(
            503,
            ErrorResponseSchema(
                code="discover_operating_policy_unavailable",
                message="Discover operating policy authority is unavailable or corrupted.",
            ),
        )
    except OperatingPolicyConflictError as exc:
        return Status(409, ErrorResponseSchema(code=exc.code, message=exc.message))
    except OperatingPolicyValidationError as exc:
        code = 404 if exc.code == "revision_not_found" else 422
        return Status(code, ErrorResponseSchema(code=exc.code, message=exc.message))

    policy_dict = policy.to_dict()
    _set_policy_headers(response, policy_dict)
    return Status(
        200,
        DiscoverOperatingPolicyMutationResponseSchema(
            policy=DiscoverOperatingPolicySchema(**policy_dict),
            audit=DiscoverOperatingPolicyAuditEntrySchema(**audit_entry),
        ),
    )


@router.get(
    "/catalog/operating-policy/revisions",
    auth=worker_secret_auth,
    response={200: DiscoverOperatingPolicyRevisionsResponseSchema, 503: ErrorResponseSchema},
    operation_id="listDiscoverOperatingPolicyRevisions",
)
def get_discover_operating_policy_revisions(
    request: Any,
    response: HttpResponse,
    limit: int = Query(default=20, ge=1, le=100),
):
    response["Cache-Control"] = "private, no-store"
    try:
        revisions = list_operating_policy_revisions(limit=limit)
    except OperatingPolicyUnavailable:
        return Status(
            503,
            ErrorResponseSchema(
                code="discover_operating_policy_unavailable",
                message="Discover operating policy authority is unavailable or corrupted.",
            ),
        )
    return Status(
        200,
        DiscoverOperatingPolicyRevisionsResponseSchema(
            revisions=[DiscoverOperatingPolicySchema(**item) for item in revisions]
        ),
    )


@router.get(
    "/catalog/operating-policy/audit",
    auth=worker_secret_auth,
    response={200: DiscoverOperatingPolicyAuditResponseSchema},
    operation_id="listDiscoverOperatingPolicyAudit",
)
def get_discover_operating_policy_audit(
    request: Any,
    response: HttpResponse,
    limit: int = Query(default=50, ge=1, le=200),
    outcome: Literal["accepted", "rejected"] | None = Query(default=None),
    action: str | None = Query(default=None),
    target: str | None = Query(default=None),
):
    response["Cache-Control"] = "private, no-store"
    entries = list_operating_policy_audit(limit=limit, outcome=outcome, action=action, target=target)
    return Status(
        200,
        DiscoverOperatingPolicyAuditResponseSchema(
            entries=[DiscoverOperatingPolicyAuditEntrySchema(**item) for item in entries]
        ),
    )

import hashlib
from typing import Annotated, Any, Literal

from django.db import DatabaseError, transaction
from django.db.models import FilteredRelation, Q
from django.http import JsonResponse
from ninja import Router, Schema
from pydantic import ConfigDict, Field

from apps.accounts.models import UserProfile
from apps.discovery.author_api import worker_secret_auth
from apps.discovery.exposure_contract import FinalExposureExchange, exchange_final_exposure
from apps.discovery.viewport_history_models import DiscoverViewportFact, DiscoverViewportScope
from readerpod.release_readiness import mounted_artifact_id

router = Router(tags=["internal-discover"])
PROTOCOL = "discover-viewport-owner-v2"
ACCOUNT_HISTORY = hashlib.sha256(b"viewport-account-history-v1").hexdigest()
WorkKey = Annotated[str, Field(pattern=r"^[a-f0-9]{32}$")]
ScopeDigest = Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]


class ViewportExchange(Schema):
    model_config = ConfigDict(extra="forbid")
    protocol: Literal["discover-viewport-owner-v2"]
    subject: str = Field(min_length=1, max_length=128)
    scope_digest: ScopeDigest
    may_initialize: bool
    acknowledged: list[WorkKey] = Field(max_length=96)
    candidates: list[WorkKey] = Field(max_length=96)


def response(payload: dict[str, Any], status: int) -> JsonResponse:
    return JsonResponse(payload, status=status, headers={"Cache-Control": "private, no-store"})


def confirmed_intersection(reader_id, candidates: list[str]) -> list[str] | None:
    scopes = DiscoverViewportScope.objects.filter(reader_id=reader_id, scope_digest=ACCOUNT_HISTORY, is_active=True)
    if not candidates:
        return [] if scopes.exists() else None
    # LEFT JOIN retains a real current-but-empty scope. Read it in one
    # statement so revoke/unknown is not mislabeled as an empty success.
    rows = list(scopes.annotate(matches=FilteredRelation(
        "discoverviewportfact",
        condition=Q(discoverviewportfact__work_key__in=candidates),
    )).order_by("matches__work_key").values_list("matches__work_key", flat=True))
    return [key for key in rows if key is not None] if rows else None


@transaction.atomic
def acknowledge_and_intersect(reader_id, payload: ViewportExchange) -> list[str] | None:
    if not payload.acknowledged:
        result = confirmed_intersection(reader_id, payload.candidates)
        if result is not None or not payload.may_initialize:
            return result
        # Only scope creation may take the account row lock. Recheck under
        # the lock, and never replace an existing inactive tombstone.
        if not UserProfile.objects.select_for_update().filter(pk=reader_id).first():
            return None
        scope, created = DiscoverViewportScope.objects.get_or_create(
            reader_id=reader_id, scope_digest=ACCOUNT_HISTORY,
        )
        return [] if created else confirmed_intersection(reader_id, payload.candidates)
    # Acknowledgments serialize against revocation on this feature row only.
    scope = DiscoverViewportScope.objects.select_for_update().filter(
        reader_id=reader_id, scope_digest=ACCOUNT_HISTORY, is_active=True,
    ).first()
    if scope is None:
        return None
    DiscoverViewportFact.objects.bulk_create(
        [DiscoverViewportFact(scope=scope, work_key=key) for key in payload.acknowledged],
        ignore_conflicts=True,
    )
    return list(DiscoverViewportFact.objects.filter(scope=scope, work_key__in=payload.candidates)
                .order_by("work_key").values_list("work_key", flat=True))


@router.post("/catalog/viewport-history", auth=worker_secret_auth, operation_id="exchangeDiscoverViewportHistory")
def exchange_discover_viewport_history(request: Any, payload: ViewportExchange | FinalExposureExchange) -> JsonResponse:
    if isinstance(payload, FinalExposureExchange):
        return exchange_final_exposure(request, payload)
    mounted = mounted_artifact_id()
    expected = request.headers.get("X-ReaderPod-Expected-Django-Artifact")
    if (mounted is not None or expected is not None) and (not mounted or mounted != expected):
        return response({"code": "discover_viewport_unavailable"}, 503)
    if payload.scope_digest != ACCOUNT_HISTORY:
        return response({"code": "discover_viewport_scope_invalid"}, 422)
    if len(set(payload.acknowledged)) != len(payload.acknowledged) or len(set(payload.candidates)) != len(payload.candidates):
        return response({"code": "discover_viewport_invalid"}, 422)
    try:
        # Never use ClerkBearerAuth's get_or_create path for this service request.
        actor = UserProfile.objects.filter(clerk_user_id=payload.subject).values_list("pk", flat=True).first()
        seen = acknowledge_and_intersect(actor, payload) if actor is not None else None
    except DatabaseError:
        return response({"code": "discover_viewport_unavailable"}, 503)
    if seen is None:
        return response({"code": "discover_viewport_unavailable"}, 503)
    confirmed = response({"protocol": PROTOCOL, "state": "current", "seen": seen}, 200)
    if mounted is not None:
        confirmed["X-ReaderPod-Django-Artifact"] = mounted
    return confirmed

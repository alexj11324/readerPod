"""The final-order exposure variant of the existing private viewport exchange."""

import hashlib
import hmac
import time
from typing import Annotated, Any, Literal

from django.db import DatabaseError, transaction
from django.http import JsonResponse
from ninja import Schema
from pydantic import UUID4, ConfigDict, Field

from apps.accounts.auth import _get_worker_shared_secret
from apps.accounts.models import UserProfile
from apps.discovery.exposure_quota import ExposureCard, check_final_recommendations, publisher_key
from apps.discovery.exposure_scan import Placement, WindowWork, apply_window_work
from readerpod.release_readiness import mounted_artifact_id

POLICY = "recommendation-exposure-v1"
PROOF = "X-ReaderPod-Discover-Exposure-Proof"
_SELF = "readerpod:recommendation-exposure-v1\n"
Tag = Annotated[str, Field(pattern=r"^[a-f0-9]{32}$")]
Digest = Annotated[str, Field(pattern=r"^[a-f0-9]{64}$")]
Ordinal = Annotated[int, Field(ge=0, strict=True)]


class FinalCard(Schema):
    model_config = ConfigDict(extra="forbid")
    work: Tag
    publisher: str = Field(max_length=253)


class ScannedOffer(FinalCard):
    ordinal: Ordinal


class ScanStep(Schema):
    model_config = ConfigDict(extra="forbid")
    lease: UUID4
    scope: Digest
    operation: Digest
    revision: Ordinal
    current_count: Ordinal
    start: Ordinal
    examined_through: Ordinal
    checked: list[Ordinal] = Field(max_length=96)
    denied: list[Ordinal] = Field(max_length=96)
    approved: list[ScannedOffer] = Field(max_length=96)
    card_ordinals: list[Ordinal] = Field(max_length=96)
    reclaim_start: Ordinal | None = None


class FinalExposureExchange(Schema):
    model_config = ConfigDict(extra="forbid")
    protocol: Literal["recommendation-exposure-v1"]
    day: str = Field(pattern=r"^\d{4}-\d{2}-\d{2}$")
    subject: str = Field(min_length=1, max_length=128)
    sent_at: int = Field(strict=True)
    preceding: list[Tag] = Field(max_length=19)
    cards: list[FinalCard] = Field(max_length=96)
    scan: ScanStep | None = None


def exchange_final_exposure(request: Any, payload: FinalExposureExchange) -> JsonResponse:
    def response(data: dict, status: int = 200) -> JsonResponse:
        return JsonResponse(data, status=status, headers={"Cache-Control": "private, no-store", "Vary": "Authorization"})

    # The generic authenticated Worker can also forward ordinary Django
    # calls. Its shared secret alone cannot authorize this write on behalf
    # of any account.
    raw = request.body
    secret = _get_worker_shared_secret()
    digest = hashlib.sha256(raw).hexdigest()
    if len(raw) > 38_000 or not secret or abs(time.time() - payload.sent_at) > 60:
        return response({"code": "exposure_not_authorized"}, 403)
    expected = hmac.digest(secret.encode(), (_SELF + digest).encode(), "sha256").hex()
    supplied = request.headers.get(PROOF, "")
    if len(supplied) != 64 or not hmac.compare_digest(supplied.encode(), expected.encode()):
        return response({"code": "exposure_not_authorized"}, 403)
    mounted = mounted_artifact_id()
    expect = request.headers.get("X-ReaderPod-Expected-Django-Artifact")
    if (mounted is not None or expect is not None) and (not mounted or mounted != expect):
        return response({"code": "discover_selection_unavailable"}, 503)
    try:
        reader = UserProfile.objects.filter(clerk_user_id=payload.subject).first()
        if reader is None:
            return response({"code": "exposure_not_authorized"}, 403)
        scan = payload.scan
        if scan is None:
            selected = check_final_recommendations(
                reader, payload.day, [ExposureCard(card.work, card.publisher) for card in payload.cards],
                payload.preceding,
            )
        else:
            selected = _commit_scan_and_exposures(reader, payload)
    except ValueError:
        return response({"code": "invalid_exposure_window"}, 400)
    except DatabaseError:
        return response({"code": "discover_selection_unavailable"}, 503)
    if selected is None:
        return response({"code": "discover_selection_unavailable"}, 503)
    reply = response({"protocol": POLICY, "window": digest, **selected})
    if mounted:
        reply["X-ReaderPod-Django-Artifact"] = mounted
    return reply


@transaction.atomic
def _commit_scan_and_exposures(reader: UserProfile, payload: FinalExposureExchange) -> dict | None:
    scan = payload.scan
    assert scan is not None
    candidates = {offer.ordinal:offer for offer in scan.approved}
    if (payload.cards or len(candidates) != len(scan.approved) or
            len(set(scan.card_ordinals)) != len(scan.card_ordinals) or
            not set(scan.card_ordinals) <= candidates.keys()):
        raise ValueError("invalid scan proposal")
    proposal = [candidates[pos] for pos in scan.card_ordinals]
    selected = check_final_recommendations(
        reader, payload.day, [ExposureCard(row.work, row.publisher) for row in proposal],
        payload.preceding, carry_offers=tuple(ExposureCard(row.work, row.publisher) for row in scan.approved),
    )
    if selected is None:
        return None
    cap_held = set(selected.pop("quota_held", []))
    top = publisher_key("reuters.com")
    progress = apply_window_work(reader, scan.lease, scan.scope, payload.day, WindowWork(
        revision=scan.revision, operation=scan.operation, current_count=scan.current_count,
        start=scan.start, examined_through=scan.examined_through,
        checked=tuple(scan.checked), denied=tuple(scan.denied),
        approved=tuple(Placement(row.ordinal, publisher_key(row.publisher), publisher_key(row.publisher) == top)
                       for row in scan.approved),
        issued=tuple(proposal[i].ordinal for i in selected["selected"]),
        reclaim_start=scan.reclaim_start,
    ), quota_held=frozenset(row.ordinal for row in scan.approved if row.work in cap_held))
    if progress is None:
        # A stale/conflicting work receipt must not consume a publisher slot.
        transaction.set_rollback(True)
        return None
    return {**selected, "scan": {
        "revision":progress["revision"],
        "examined_through":progress["examined_through"],
        "remaining": progress["remaining"], "finished": progress["finished"],
        "reclaim": progress["reclaim"],
        "carry":[row[0] for row in progress["carry"]],
    }}

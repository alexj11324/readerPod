"""Short-lived work for the single Discover Home owner, never a candidate pool."""

import hashlib
import json
import re
from dataclasses import asdict, dataclass
from datetime import UTC, datetime, time, timedelta
from uuid import UUID

from django.db import models, transaction
from django.db.models.fields.json import KeyTransform
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.exposure_quota import _MergeJSON
from apps.discovery.models import DiscoverRecommendationSnapshot

_SCOPE = re.compile(r"[0-9a-f]{64}")
_MASK = re.compile(r"[0-9a-f]{24}")
_KEY = re.compile(r"[0-9a-f]{32}")
_POLICY = "discover-scan-work-v1"
_WINDOW = 96
_CARRY = 20


@dataclass(frozen=True)
class Placement:
    ordinal: int
    publisher_key: str
    extra_top_slot: bool = False


@dataclass(frozen=True)
class WindowWork:
    """One exact ordered scan step, after current authority checks."""

    revision: int
    operation: str
    current_count: int
    start: int
    examined_through: int
    checked: tuple[int, ...]
    denied: tuple[int, ...]
    approved: tuple[Placement, ...]
    issued: tuple[int, ...]
    reclaim_start: int | None = None


def _part(position: int) -> str:
    return f"b{position // _WINDOW}"


def _flag(position: int) -> int:
    return 1 << (position % _WINDOW)


def _scope(reader: UserProfile, lease: UUID) -> str:
    return f"user:{reader.pk}:discover-scan:{lease}"


def _wire_mask(value: int) -> str:
    return f"{value:024x}"


def _read_mask(cell: dict, name: str) -> int:
    raw = cell.get(name, "0" * 24)
    if not isinstance(raw, str) or _MASK.fullmatch(raw) is None:
        raise ValueError("invalid scan mask")
    return int(raw, 16)


def _lease(
    reader: UserProfile, lease: UUID, scope: str, day: str, now: datetime,
):
    return DiscoverRecommendationSnapshot.objects.filter(
        user=reader, snapshot_scope_key=_scope(reader, lease), interest_version=scope,
        policy_version=_POLICY, catalog_version=day, ranking_engine="home_scan_only",
        expires_at__gt=now, is_invalidated=False,
    )


def _position_valid(position: int, size: int) -> bool:
    return type(position) is int and 0 <= position < size


def _validate(work: WindowWork) -> None:
    if (_SCOPE.fullmatch(work.operation) is None or work.revision < 0 or work.current_count < 0 or
            not 0 <= work.start <= work.examined_through <= work.current_count or
            (work.reclaim_start is not None and not _position_valid(work.reclaim_start,work.current_count))):
        raise ValueError("invalid scan request")
    positions = set(work.checked)
    distinct_approved = {row.ordinal for row in work.approved}
    if (len(positions) > _WINDOW or len(positions) != len(work.checked) or
            any(not _position_valid(p, work.current_count) or p < work.start for p in positions) or
            len(distinct_approved) != len(work.approved) or
            len(set(work.denied)) != len(work.denied) or len(set(work.issued)) != len(work.issued) or
            set(work.denied) & distinct_approved or set(work.denied) | distinct_approved != positions or
            not set(work.issued) <= distinct_approved or
            any(_KEY.fullmatch(row.publisher_key) is None for row in work.approved)):
        raise ValueError("invalid scan positions")


@transaction.atomic
def apply_window_work(
    reader: UserProfile,
    lease: UUID,
    scope: str,
    day: str,
    work: WindowWork,
    *,
    now: datetime | None = None,
    quota_held: frozenset[int] = frozenset(),
) -> dict | None:
    """Commit examined, definitively denied and actually issued separately.

    The Worker still selects candidates and checks their current authority.
    This existing snapshot row stores ordinal masks only; no raw article data,
    no admissions or authorizations and no recalled full ranking list.
    """
    current = (now or timezone.now()).astimezone(UTC)
    if reader is None or day != current.date().isoformat() or _SCOPE.fullmatch(scope) is None:
        return None
    _validate(work)
    if not quota_held <= {row.ordinal for row in work.approved} or quota_held & set(work.issued):
        raise ValueError("invalid carry quota result")
    bounds = min(current + timedelta(minutes=15), datetime.combine(current.date() + timedelta(days=1), time.min, UTC))
    name = _scope(reader, lease)
    fingerprint = hashlib.sha256(json.dumps(asdict(work), separators=(",", ":")).encode()).hexdigest()
    if work.revision == 0:
        if (work.examined_through - work.start > _WINDOW or
                not set(range(work.start, work.examined_through)) <= set(work.checked)):
            return None
        expired = list(
            DiscoverRecommendationSnapshot.objects.filter(
                user=reader, policy_version=_POLICY, ranking_engine="home_scan_only", expires_at__lte=current,
            ).exclude(snapshot_scope_key=name).order_by("expires_at").values_list("pk",flat=True)[:4]
        )
        if expired:
            DiscoverRecommendationSnapshot.objects.filter(pk__in=expired).delete()
        DiscoverRecommendationSnapshot.objects.bulk_create(
            [DiscoverRecommendationSnapshot(
                user=reader, snapshot_scope_key=name, interest_version=scope,
                policy_version=_POLICY, catalog_version=day, ranking_engine="home_scan_only", expires_at=bounds,
            )], ignore_conflicts=True,
        )

    parts = sorted({_part(p) for p in work.checked})
    cells = {f"m{i}": KeyTransform(part, "payload_json") for i, part in enumerate(parts)}
    record = (
        _lease(reader, lease, scope, day, current).select_for_update()
        .annotate(progress=KeyTransform("progress", "payload_json"), **cells)
        .values_list("pk", "progress", *cells).first()
    )
    if record is None:
        return None
    pk, previous, *parts_data = record
    if previous is None and work.revision != 0:
        return None
    prior = previous or {
        "revision": 0, "examined_through": work.start, "start": work.start,
        "current_count": work.current_count, "remaining": work.current_count - work.start,
        "overflow": False, "carry": [], "operation": None, "reclaim":None, "reclaimed_issued":0,
        "issued": [],
    }
    if prior["operation"] == work.operation and work.revision + 1 == prior["revision"]:
        return prior if prior["fingerprint"] == fingerprint else None
    if (prior["revision"] != work.revision or prior["start"] != work.start or
            prior["current_count"] != work.current_count or work.examined_through < prior["examined_through"]):
        return None
    # A forward scan cannot jump a raw gap. Carry may be elsewhere, but the
    # claimed newly traversed positions must all appear in this work step.
    if work.examined_through - prior["examined_through"] > _WINDOW:
        return None
    if not set(range(prior["examined_through"], work.examined_through)) <= set(work.checked):
        return None
    reclaim = prior["reclaim"]
    if (reclaim is None) != (work.reclaim_start is None):
        return None
    if reclaim:
        if reclaim["start"] != work.reclaim_start:
            return None
        settled = int(reclaim["settled"],16)
        complete = {
            p for p in range(reclaim["start"],reclaim["end"]) if not (settled & _flag(p))
        }
        if not complete <= set(work.checked):
            return None

    field = {part: data or {} for part, data in zip(parts, parts_data, strict=True)}
    masks = {part: {flag: _read_mask(cell, flag) for flag in ("checked", "denied", "issued")}
             for part, cell in field.items()}
    consumed = 0
    for name, group in (("checked", work.checked), ("denied", work.denied), ("issued", work.issued)):
        for position in group:
            mask = masks[_part(position)]
            used = (mask["issued"] | mask["denied"]) & _flag(position)
            if name == "issued" and used:
                return None
            if name != "checked" and not used:
                consumed += 1
            mask[name] |= _flag(position)
    # An exhausted owner-day slot affects this carry optimization only.
    # It is not a rights denial, a consumed position, or a replay input.
    skipped = set(work.denied) | set(work.issued) | quota_held
    carry = {value[0]: value for value in prior["carry"] if value[0] not in skipped}
    for row in work.approved:
        mask = masks[_part(row.ordinal)]
        if (mask["denied"] | mask["issued"]) & _flag(row.ordinal):
            carry.pop(row.ordinal, None)
        elif row.ordinal not in skipped:
            carry[row.ordinal] = [row.ordinal, row.publisher_key, row.extra_top_slot]
    pending: list[list] = []
    counts: dict[str, int] = {}
    for offer in sorted(carry.values()):
        ordinal, publisher, extra = offer
        if counts.get(publisher, 0) >= (2 if extra else 1):
            continue
        pending.append([ordinal, publisher, extra])
        counts[publisher] = counts.get(publisher, 0) + 1
        if len(pending) == _CARRY:
            break
    remainder = prior["remaining"] - consumed
    reclaim_next = None
    finished = False
    reclaimed_issued = prior["reclaimed_issued"]
    if work.examined_through >= work.current_count and remainder > 0:
        probe = work.start
        if reclaim:
            probe = reclaim["end"]
            reclaimed_issued += len(work.issued)
            if probe >= work.current_count and reclaimed_issued:
                # A complete pass with genuine issuance may replenish. A pass
                # with zero issuance stops rather than endlessly scanning.
                probe = work.start
                reclaimed_issued = 0
        if probe < work.current_count:
            end = min(work.current_count, probe + _WINDOW - len(pending), (probe // _WINDOW + 1) * _WINDOW)
            part = _part(probe)
            state = masks.get(part)
            if state is None:
                old = (DiscoverRecommendationSnapshot.objects.filter(pk=pk)
                       .annotate(cell=KeyTransform(part, "payload_json")).values_list("cell",flat=True).first() or {})
                state = {kind:_read_mask(old,kind) for kind in ("issued","denied")}
            reclaim_next = {"start":probe, "end":end, "settled":_wire_mask(state["issued"] | state["denied"])}
        else:
            finished = True
    progress = {
        "fingerprint": fingerprint, "start": work.start, "current_count": work.current_count,
        "remaining": remainder, "finished":finished,
        "overflow": prior["overflow"] or len(carry) > len(pending),
        "revision":work.revision + 1, "operation":work.operation, "examined_through":work.examined_through,
        "carry":pending, "issued":list(work.issued), "reclaim":reclaim_next, "reclaimed_issued":reclaimed_issued,
    }
    updates = {"progress":progress} | {
        part: {flag:_wire_mask(value) for flag,value in flags.items()} for part,flags in masks.items()
    }
    DiscoverRecommendationSnapshot.objects.filter(pk=pk).update(
        payload_json=_MergeJSON(models.F("payload_json"), models.Value(updates, output_field=models.JSONField())),
    )
    return progress


def load_window_work(
    reader: UserProfile, lease: UUID, scope: str, day: str, revision: int, *, now: datetime | None = None,
) -> dict | None:
    current = (now or timezone.now()).astimezone(UTC)
    if reader is None or day != current.date().isoformat() or _SCOPE.fullmatch(scope) is None:
        return None
    progress = (
        _lease(reader, lease, scope, day, current)
        .annotate(progress=KeyTransform("progress", "payload_json"))
        .values_list("progress", flat=True).first()
    )
    return progress if progress and progress["revision"] == revision else None

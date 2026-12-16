"""One current reader/item fact, independent from the mutable resume position.

All callers lock the owner-scoped LibraryItem in their existing transaction.
Legacy completion is exact (1), never guessed at 95%, on open or on archive.
"""

import math
from datetime import datetime
from typing import Any

from django.db.models import Q
from django.utils import timezone

from apps.library.models import LibraryItem


class ProgressConflict(ValueError):
    """Client must re-read the current owner-scoped row before retrying."""


def completed_items() -> Q:
    return Q(read_completed=True) | Q(read_completed__isnull=True, progress_ratio=1.0)


def completion_fields(item: LibraryItem) -> dict[str, Any]:
    return {
        "is_completed": item.is_completed,
        "read_revision": item.read_revision or 0,
    }


def apply_reading_change(
    item: LibraryItem,
    values: dict[str, Any],
    *,
    client_ts: datetime | None = None,
    sync: bool = False,
    positional: bool = False,
) -> list[str]:
    """Validate a single intent before changing this locked row or its caller's side effects."""
    ratio = values.get("progress_ratio")
    action = values.get("read_action")
    revision = values.get("read_revision")
    locator_set = "progress_locator_id" in values or "locator_id" in values
    locator = values.get("progress_locator_id", values.get("locator_id"))
    seek = values.get("is_explicit_seek", False)
    if not (ratio is not None or locator_set or action is not None):
        return []
    if action not in (None, "mark_read", "mark_unread") or type(seek) is not bool:
        raise ProgressConflict("invalid_read_action")
    if action is not None and (ratio is not None or locator_set or seek):
        raise ProgressConflict("ambiguous_read_action")
    if ratio is not None and (type(ratio) not in (int, float) or not 0 <= ratio <= 1 or not math.isfinite(ratio)):
        raise ProgressConflict("invalid_progress_ratio")
    if locator is not None and (not isinstance(locator, str) or len(locator) > 48):
        raise ProgressConflict("invalid_progress_locator")
    if "progress_locator_id" in values and "locator_id" in values and values["locator_id"] != locator:
        raise ProgressConflict("ambiguous_progress_locator")
    if seek and ratio is None:
        raise ProgressConflict("missing_progress_ratio")
    current_revision = item.read_revision or 0
    # Legacy position-only clients remain compatible until the first explicit
    # mark. Afterwards we need positive evidence the device saw that reset:
    # timestamps alone cannot make a pre-reset delayed command valid.
    if current_revision or action is not None or revision is not None:
        if type(revision) is not int or revision != current_revision:
            raise ProgressConflict("read_revision_conflict")

    now = timezone.now()
    when = now
    if sync:
        if not isinstance(client_ts, datetime) or timezone.is_naive(client_ts):
            raise ProgressConflict("invalid_progress_time")
        if client_ts > now:
            raise ProgressConflict("future_progress_time")
        # Clamping two future writes to arrival time would reverse their order.
        when = client_ts
    if item.progress_observed_at is not None and when <= item.progress_observed_at:
        raise ProgressConflict("stale_progress")

    # Snapshot any exact legacy completion BEFORE a seek can overwrite it.
    completed = item.is_completed
    fields = ["progress_observed_at", "read_completed"]
    item.progress_observed_at = when
    if action is not None:
        item.read_revision = current_revision + 1
        completed = action == "mark_read"
        fields.append("read_revision")
        if not completed:
            # Existing Mark Unread also resets the resume position; a seek to
            # zero on its own is never an instruction to undo a completion.
            item.progress_ratio = 0.0
            item.progress_locator_id = None
            # Ordinary position writes must never move this explicit command fence.
            item.marked_unread_at = when
            item.marked_unread_revision = item.read_revision
            fields.extend(["progress_ratio", "progress_locator_id", "marked_unread_at", "marked_unread_revision"])
    elif positional or seek or ratio is None or ratio >= item.progress_ratio:
        if ratio is not None:
            item.progress_ratio = float(ratio)
            completed = completed or ratio == 1.0
            fields.append("progress_ratio")
        if locator_set:
            item.progress_locator_id = locator
            fields.append("progress_locator_id")
    item.read_completed = completed
    return fields

"""Atomic native anchor edit contract. No offset conversion or inferred selection.

The rich reader record owns the optional rendering metadata. Its sync projection
owns the revision. Caller holds the per-user stream lock for all decisions below.
"""

from datetime import datetime
from typing import Any

from apps.audio.models import Highlight as Anchor
from apps.library.models import LibraryItem
from apps.sync.models import Highlight, Note


class AnchorConflict(ValueError):
    pass


def _require(condition: bool, code: str = "invalid_anchor") -> None:
    if not condition:
        raise AnchorConflict(code)


def _check_version(payload: dict, anchor: Anchor | None) -> bool:
    if "anchor_version" not in payload:
        _require(not (anchor and anchor.selection), "unsupported_anchor_version")
        return False
    _require(
        type(payload["anchor_version"]) is int and payload["anchor_version"] == 2,
        "unsupported_anchor_version",
    )
    _require(anchor is None or bool(anchor.selection), "unsupported_anchor_version")
    return True


def _check_refs(
    payload: dict, item: LibraryItem, anchor: Anchor | None, base: int | None, revision: int
) -> None:
    _require(
        type(base) is int
        and base == revision
        and payload.get("library_item_id") == str(item.pk)
        and payload.get("article_id") == str(item.article_id)
        and type(payload.get("content_version")) is int
        and payload["content_version"] == item.article.content_version
        and (
            not anchor
            or (
                anchor.library_item_id == item.pk
                and anchor.article_id == item.article_id
                and anchor.content_version == payload["content_version"]
                and anchor.start_locator_id == payload.get("locator_id")
                and not anchor.deleted_at
            )
        ),
        "anchor_conflict",
    )


def _client_date(value: Any) -> str | None:
    if value is not None:
        _require(isinstance(value, str) and len(value) <= 40)
        try:
            parsed = datetime.fromisoformat(value)
        except ValueError as exc:
            raise AnchorConflict("invalid_anchor") from exc
        _require(parsed.tzinfo is not None)
    return value


def prepare_native_highlight(
    h: Highlight, anchor: Anchor | None, payload: dict, base: int | None, deleting: bool
) -> dict | None:
    if not _check_version(payload, anchor):
        return None
    _require(not h.version or anchor is not None, "unsupported_anchor_version")
    _check_refs(payload, h.library_item, anchor, base, h.version)
    _require(not h.deleted_at, "anchor_conflict")
    current = (
        {
            str(key): revision
            for key, revision in h.notes.filter(
                user_id=h.user_id, library_item_id=h.library_item_id, deleted_at__isnull=True
            ).values_list("id", "version")
        }
        if h.version
        else {}
    )
    expected = payload.get("base_note_versions", {} if not h.version else None)
    _require(
        isinstance(expected, dict)
        and all(type(v) is int for v in expected.values())
        and expected == current,
        "anchor_conflict",
    )
    if deleting:
        return anchor.selection
    _require(payload.get("kind") == "highlight" and "note_body" not in payload)
    _require(
        isinstance(payload.get("quoted_text"), str) and 0 < len(payload["quoted_text"]) <= 8000
    )
    _require(
        isinstance(payload.get("view_language"), str)
        and 0 < len(payload["view_language"].strip())
        and len(payload["view_language"]) <= 16
    )
    _require(payload.get("color") in Highlight.Color.values)
    start = payload.get("start_utf16")
    length = payload.get("length_utf16")
    _require(
        (start is None and length is None)
        or (
            type(start) is int
            and type(length) is int
            and start >= 0
            and length > 0
            and start + length <= 2147483647
        )
    )
    for k in ("prefix_context", "suffix_context"):
        _require(payload.get(k) is None or (isinstance(payload[k], str) and len(payload[k]) <= 512))
    track = payload.get("track")
    inferred = payload.get("is_legacy_track_inferred")
    _require(
        type(inferred) is bool
        and (
            (track is None and inferred) or (track in ("original", "translation") and not inferred)
        )
    )
    _require(payload.get("presentation_style") in ("highlight", "underline"))
    selection = {
        "anchor_version": 2,
        "start_utf16": start,
        "length_utf16": length,
        "prefix_context": payload.get("prefix_context"),
        "suffix_context": payload.get("suffix_context"),
        "track": track,
        "is_legacy_track_inferred": inferred,
        "presentation_style": payload["presentation_style"],
        "client_created_at": _client_date(payload.get("client_created_at")),
        "client_updated_at": _client_date(payload.get("client_updated_at")),
    }
    if anchor:
        _require(
            anchor.quoted_text == payload["quoted_text"]
            and all(
                anchor.selection.get(k) == value
                for k, value in selection.items()
                if k not in {"presentation_style", "client_updated_at"}
            ),
            "anchor_conflict",
        )
    # Zero legacy offsets denote an unknown selection, not a fabricated 0...quote.length range.
    projection = {
        "view_mode": "translated" if track == "translation" else "original",
        "start_offset": start or 0,
        "end_offset": start + length if length else 0,
        "start_locator_id": payload.get("locator_id"),
        "end_locator_id": payload.get("locator_id"),
    }
    _require(all(payload.get(key, value) == value for key, value in projection.items()))
    payload.update(projection)
    return selection


def check_native_note(
    user, existing: Note | None, payload: dict, base: int | None, deleting: bool
) -> None:
    parent = existing.highlight_id if existing else payload.get("highlight_id")
    anchor = Anchor.objects.filter(user=user, pk=parent).first() if parent else None
    if not _check_version(payload, anchor):
        return
    _require(
        anchor is not None and payload.get("highlight_id") == str(anchor.pk), "anchor_conflict"
    )
    _require(
        not existing
        or (not existing.deleted_at and existing.library_item_id == anchor.library_item_id),
        "anchor_conflict",
    )
    item = LibraryItem.readable_by(user).filter(pk=anchor.library_item_id).first()
    _require(item is not None, "library_item_not_found")
    _check_refs(payload, item, anchor, base, existing.version if existing else 0)
    version = payload.get("base_highlight_version")
    _require(
        type(version) is int
        and Highlight.objects.filter(
            pk=anchor.pk,
            user=user,
            article_id=item.article_id,
            library_item_id=item.pk,
            version=version,
            deleted_at__isnull=True,
            locator_id=anchor.start_locator_id,
        ).exists(),
        "anchor_conflict",
    )
    _require(
        (existing is not None)
        if deleting
        else (isinstance(payload.get("body"), str) and 0 < len(payload["body"]) <= 16000)
    )


def changed_selection_replay(log, payload, base_version) -> bool:
    """A stale retry may read its original acknowledgement, never overwrite another user's edits."""
    previous = log.payload_json
    if not (previous.get("anchor_version") or "anchor_version" in payload):
        return False
    if (
        payload.get("anchor_version") != 2
        or previous.get("anchor_version") != 2
        or base_version != log.entity_version - 1
    ):
        return True
    ignored = {"base_highlight_version", "base_note_versions"}
    if log.operation == "delete":
        ignored.add("body")
    return any(previous.get(k) != v for k, v in payload.items() if k not in ignored)

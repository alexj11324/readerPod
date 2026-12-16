import hashlib
import io
import json
import re
import secrets
import zipfile
from datetime import UTC, datetime, timedelta
from itertools import chain
from typing import Any, Literal, NoReturn
from urllib.parse import quote
from uuid import UUID, uuid4
from xml.sax.saxutils import escape as xml_escape

import boto3
from botocore.exceptions import ClientError
from django.conf import settings
from django.core import signing
from django.core.exceptions import ValidationError
from django.core.serializers.json import DjangoJSONEncoder
from django.db import DataError, IntegrityError, transaction
from django.db.models import F, Max, Q
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.audio.models import Highlight as ReaderAnchor
from apps.extraction.reader_transcripts import TranscriptIndex
from apps.ingestion.models import FeedSubscription
from apps.library.discover_binding import may_try_saved_body
from apps.library.discover_bookmark import episodes_for
from apps.library.metadata import normalize_authors, serialize_saved_article
from apps.library.models import CanonicalArticle, LibraryItem
from apps.library.reading import ProgressConflict, apply_reading_change, completion_fields
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
)
from apps.library.text_matching import matching_snippet, search_key
from apps.sync.anchors import anchor_fields, anchor_metadata, reader_anchor, reader_note
from apps.sync.models import (
    EntitlementEvent,
    ErasureAuditReceipt,
    ErasureRequest,
    ExportJob,
    Highlight,
    ListeningProgress,
    Note,
    ReadingHistoryEvent,
    SyncChangeLog,
    SyncCursor,
    UserEntitlement,
)
from apps.sync.native_anchors import (
    AnchorConflict,
    changed_selection_replay,
    check_native_note,
    prepare_native_highlight,
)

TOMBSTONE_RETENTION_DAYS = 30
EXPORT_TTL_HOURS = 24
REQUIRED_CONFIRMATION_PHRASE = "DELETE MY ACCOUNT"


class ExportArchiveStore:
    """Binary Cloudflare R2 store for portability ZIPs with in-memory fallback for tests."""

    def __init__(self) -> None:
        self._memory: dict[str, bytes] = {}

    def _r2_enabled(self) -> bool:
        return bool(
            settings.CLOUDFLARE_R2_ENDPOINT
            and settings.CLOUDFLARE_R2_ACCESS_KEY_ID
            and settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        )

    def _client(self) -> Any:
        return boto3.client(
            "s3",
            endpoint_url=settings.CLOUDFLARE_R2_ENDPOINT,
            aws_access_key_id=settings.CLOUDFLARE_R2_ACCESS_KEY_ID,
            aws_secret_access_key=settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY,
            region_name="auto",
        )

    def put_bytes(
        self, key: str, data: bytes, content_type: str = "application/octet-stream"
    ) -> None:
        if self._r2_enabled():
            self._client().put_object(
                Bucket=settings.CLOUDFLARE_R2_BUCKET,
                Key=key,
                Body=data,
                ContentType=content_type,
            )
            return
        self._memory[key] = data

    def get_bytes(self, key: str) -> bytes | None:
        if self._r2_enabled():
            try:
                resp = self._client().get_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
                return resp["Body"].read()
            except ClientError:
                return None
        return self._memory.get(key)

    def list_prefix(self, prefix: str) -> list[str]:
        if self._r2_enabled():
            keys: list[str] = []
            paginator = self._client().get_paginator("list_objects_v2")
            for page in paginator.paginate(Bucket=settings.CLOUDFLARE_R2_BUCKET, Prefix=prefix):
                for obj in page.get("Contents", []):
                    keys.append(obj["Key"])
            return keys
        return sorted(k for k in self._memory if k.startswith(prefix))

    def delete_prefix(self, prefix: str) -> int:
        keys = self.list_prefix(prefix)
        if not keys:
            return 0
        if self._r2_enabled():
            client = self._client()
            for key in keys:
                client.delete_object(Bucket=settings.CLOUDFLARE_R2_BUCKET, Key=key)
            return len(keys)
        for key in keys:
            self._memory.pop(key, None)
        return len(keys)

    def build_signed_download_url(self, key: str, expires_in: int = 900) -> str:
        if self._r2_enabled():
            return self._client().generate_presigned_url(
                "get_object",
                Params={"Bucket": settings.CLOUDFLARE_R2_BUCKET, "Key": key},
                ExpiresIn=expires_in,
            )
        return f"https://r2.readerpod.example/{quote(key)}?expires_in={expires_in}"

    def clear_memory(self) -> None:
        self._memory.clear()


export_archive_store = ExportArchiveStore()


def _normalize_tags(tags: list[str]) -> list[str]:
    seen: set[str] = set()
    normalized: list[str] = []
    for raw in tags:
        clean = str(raw).strip().lower()
        if clean and clean not in seen:
            seen.add(clean)
            normalized.append(clean)
    return normalized


def _parse_dt(value: Any) -> datetime:
    if isinstance(value, datetime):
        return value if value.tzinfo else value.replace(tzinfo=UTC)
    if isinstance(value, str):
        parsed = datetime.fromisoformat(value)
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=UTC)
    return timezone.now()


def _serialize_highlight(h: Highlight, anchor: ReaderAnchor | None = None) -> dict[str, Any]:
    return {
        **anchor_fields(anchor),
        **(anchor.selection or {} if anchor else {}),
        "id": str(h.id),
        "library_item_id": str(h.library_item_id),
        "article_id": str(h.article_id),
        "locator_id": h.locator_id,
        "start_offset": h.start_offset,
        "end_offset": h.end_offset,
        "quoted_text": h.quoted_text,
        "color": h.color,
        "version": h.version,
        "created_at": h.created_at.isoformat() if h.created_at else None,
        "updated_at": h.updated_at.isoformat() if h.updated_at else None,
        "deleted_at": h.deleted_at.isoformat() if h.deleted_at else None,
    }


def _serialize_note(n: Note, anchor: ReaderAnchor | None = None) -> dict[str, Any]:
    extra = {}
    if anchor and anchor.selection:
        extra = {"anchor_version": 2, "content_version": anchor.content_version,
                 "article_id": str(anchor.article_id)}
    return {
        **extra,
        "id": str(n.id),
        "library_item_id": str(n.library_item_id),
        "highlight_id": str(n.highlight_id) if n.highlight_id else None,
        "locator_id": n.locator_id,
        "body": n.body,
        "version": n.version,
        "has_conflict": n.has_conflict,
        "conflict_merged_at": n.conflict_merged_at.isoformat() if n.conflict_merged_at else None,
        "created_at": n.created_at.isoformat() if n.created_at else None,
        "updated_at": n.updated_at.isoformat() if n.updated_at else None,
        "deleted_at": n.deleted_at.isoformat() if n.deleted_at else None,
    }


def _serialize_library_item_sync(item: LibraryItem) -> dict[str, Any]:
    return {
        "id": str(item.id),
        "article_id": str(item.article_id),
        "state": item.state,
        "queue_order": item.queue_order,
        "is_pinned": item.is_pinned,
        "is_favorite": item.is_favorite,
        "tags": list(item.tags or []),
        "note": item.note or "",
        "progress_locator_id": item.progress_locator_id,
        "progress_ratio": item.progress_ratio,
        **completion_fields(item),
        "read_content_version": item.article.content_version,
        "saved_via": item.saved_via,
        "import_status": item.import_status,
        **({"save_mode": "link_only"} if item.is_discover_link else {}),
        **({"guarded_published_body": True} if may_try_saved_body(item) else {}),
        "saved_at": item.saved_at.isoformat() if item.saved_at else None,
        "archived_at": item.archived_at.isoformat() if item.archived_at else None,
    }


def _serialize_listening_progress(lp: ListeningProgress) -> dict[str, Any]:
    return {
        "id": str(lp.id),
        "library_item_id": str(lp.library_item_id),
        "locator_id": lp.locator_id,
        "audio_language": lp.audio_language,
        "audio_position_ms": lp.audio_position_ms,
        "playback_rate": lp.playback_rate,
        "is_explicit_seek": lp.is_explicit_seek,
        "version": lp.version,
        "updated_at": lp.updated_at.isoformat() if lp.updated_at else None,
    }


def _serialize_history_event(ev: ReadingHistoryEvent) -> dict[str, Any]:
    return {
        "id": str(ev.id),
        "library_item_id": str(ev.library_item_id) if ev.library_item_id else None,
        **({"article_id": str(ev.verified_article_id), "reading_evidence": "foreground-v1"}
           if ev.verified_article_id else {}),
        "event_type": ev.event_type,
        "locator_id": ev.locator_id,
        "duration_seconds": ev.duration_seconds,
        "occurred_at": ev.occurred_at.isoformat() if ev.occurred_at else None,
    }


def get_current_server_cursor(user: UserProfile) -> int:
    max_seq = SyncChangeLog.objects.filter(user=user).aggregate(m=Max("seq")).get("m")
    return int(max_seq or 0)


def compute_min_valid_cursor(user: UserProfile) -> int:
    cutoff = timezone.now() - timedelta(days=TOMBSTONE_RETENTION_DAYS)
    oldest_expired = (
        SyncChangeLog.objects.filter(user=user, created_at__lt=cutoff)
        .aggregate(m=Max("seq"))
        .get("m")
    )
    return int(oldest_expired or 0)


def _apply_highlight_mutation(
    *, user: UserProfile, entity_id: UUID, operation: str,
    base_version: int | None, payload: dict[str, Any],
) -> tuple[str, int, dict[str, Any], str | None]:
    h = Highlight.objects.filter(
        pk=entity_id, user=user, library_item__in=LibraryItem.readable_by(user),
        article_id=F("library_item__article_id"),
    ).select_related("library_item__article").first()
    deleting = operation == SyncChangeLog.Operation.DELETE
    if h is None:
        if deleting:
            return "rejected", 0, {}, "highlight_not_found"
        if not payload.get("library_item_id"):
            return "rejected", 0, {}, "missing_library_item_id"
        item = LibraryItem.readable_by(user).filter(pk=payload["library_item_id"]).first()
        if item is None:
            return "rejected", 0, {}, "library_item_not_found"
        h = Highlight(id=entity_id, user=user, library_item=item, article=item.article, version=0)
    elif payload.get("library_item_id", str(h.library_item_id)) != str(h.library_item_id):
        return "rejected", 0, {}, "library_item_mismatch"

    if payload.get("article_id", str(h.article_id)) != str(h.article_id):
        return "rejected", 0, {}, "article_mismatch"
    existing = ReaderAnchor.objects.filter(
        pk=h.pk, user=user, library_item_id=h.library_item_id, article_id=h.article_id,
    ).first()
    if not h.version and existing is not None:
        return "rejected", 0, {}, "anchor_conflict"
    selection = prepare_native_highlight(h, existing, payload, base_version, deleting)
    if h.deleted_at:
        # A retried delete or a late edit must never resurrect a tombstone.
        if not deleting:
            return "rejected", 0, {}, "highlight_deleted"
        return "applied", h.version, _serialize_highlight(h, existing), None
    if existing:
        metadata = anchor_fields(existing)
        if any(payload.get(k, v) != v for k, v in metadata.items()) or payload.get("locator_id", h.locator_id) != h.locator_id:
            return "rejected", 0, {}, "anchor_conflict"
    else:
        source = {**payload, "locator_id": h.locator_id} if h.version else payload
        metadata = anchor_metadata(h.library_item, source)

    if selection is not None:
        metadata["selection"] = selection
    stale = base_version is not None and base_version < h.version
    if deleting:
        if not stale:
            h.deleted_at = timezone.now()
    else:
        if not stale:
            start = payload.get("start_offset", h.start_offset)
            end = payload.get("end_offset", h.end_offset)
            if (type(start) is not int or type(end) is not int
                or min(start, end) < 0 or max(start, end) > 2147483647
                or (metadata["start_locator_id"] == metadata["end_locator_id"]
                    and (end < start or (end == start and metadata["kind"] == "highlight" and selection is None)))):
                return "rejected", 0, {}, "invalid_highlight_offsets"
            h.locator_id = metadata["start_locator_id"]
            h.start_offset, h.end_offset = start, end
            h.quoted_text = payload.get("quoted_text", h.quoted_text)
        h.color = payload.get("color", h.color)
        if h.color not in Highlight.Color.values or not isinstance(h.quoted_text, str) or len(h.quoted_text) > 8000:
            return "rejected", 0, {}, "invalid_highlight"

    h.version += 1
    h.save(force_insert=h._state.adding)
    anchor = reader_anchor(h, metadata)
    if h.deleted_at:
        # The reader endpoint and offline mutation must produce the same child tombstones.
        for note in h.notes.filter(user=user, library_item_id=h.library_item_id, deleted_at__isnull=True):
            note.deleted_at = h.deleted_at
            note.version += 1
            note.save(update_fields=["deleted_at", "version", "updated_at"])
            reader_note(note)
            append_server_change(
                user_id=user.pk, entity_id=note.pk, entity_type=SyncChangeLog.EntityType.NOTE,
                snapshot=_serialize_note(note, anchor), version=note.version, deleted=True,
            )
    return ("conflict_merged" if stale else "applied"), h.version, _serialize_highlight(h, anchor), None


def _project_note(n: Note) -> dict[str, Any]:
    return _serialize_note(n, reader_note(n))


def _apply_note_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    operation: str,
    base_version: int | None,
    payload: dict[str, Any],
    device_label: str,
) -> tuple[str, int, dict[str, Any], str | None]:
    existing = Note.objects.filter(id=entity_id, user=user, library_item__in=LibraryItem.readable_by(user)).first()
    check_native_note(user, existing, payload, base_version, operation == SyncChangeLog.Operation.DELETE)
    if existing is not None:
        if (payload.get("library_item_id", str(existing.library_item_id)) != str(existing.library_item_id)
            or ("highlight_id" in payload and payload["highlight_id"] != (str(existing.highlight_id) if existing.highlight_id else None))):
            return "rejected", 0, {}, "note_anchor_mismatch"
        if existing.deleted_at:
            if operation == SyncChangeLog.Operation.DELETE:
                return "applied", existing.version, _project_note(existing), None
            return "rejected", 0, {}, "note_deleted"
    if operation != SyncChangeLog.Operation.DELETE and (
        not isinstance(payload.get("body"), str) or len(payload["body"]) > 16000
    ):
        return "rejected", 0, {}, "invalid_note"

    if operation == SyncChangeLog.Operation.DELETE:
        if existing is None:
            return "rejected", 0, {}, "note_not_found"
        if base_version is not None and base_version < existing.version:
            # Never discard a newer concurrent note edit on stale delete.
            existing.deleted_at = None
            existing.has_conflict = True
            existing.conflict_merged_at = timezone.now()
            existing.version += 1
            existing.save(
                update_fields=[
                    "deleted_at",
                    "has_conflict",
                    "conflict_merged_at",
                    "version",
                    "updated_at",
                ]
            )
            return "conflict_merged", existing.version, _project_note(existing), None
        existing.deleted_at = timezone.now()
        existing.version += 1
        existing.save(update_fields=["deleted_at", "version", "updated_at"])
        return "applied", existing.version, _project_note(existing), None

    incoming_body = str(payload.get("body", ""))
    if existing is not None:
        if (
            base_version is not None
            and base_version < existing.version
            and incoming_body.strip() != existing.body.strip()
        ):
            # Non-destructive conflict preservation: NEVER discard either version.
            divider = f"\n\n---\n[Conflict merged from {device_label}]\n"
            existing.body = f"{existing.body}{divider}{incoming_body}"
            existing.has_conflict = True
            existing.conflict_merged_at = timezone.now()
            existing.deleted_at = None
            existing.version += 1
            existing.save(
                update_fields=[
                    "body",
                    "has_conflict",
                    "conflict_merged_at",
                    "deleted_at",
                    "version",
                    "updated_at",
                ]
            )
            return "conflict_merged", existing.version, _project_note(existing), None

        existing.body = incoming_body
        existing.deleted_at = None
        if "locator_id" in payload:
            existing.locator_id = payload.get("locator_id")
        existing.version += 1
        existing.save(update_fields=["body", "deleted_at", "locator_id", "version", "updated_at"])
        return "applied", existing.version, _project_note(existing), None

    library_item_id = payload.get("library_item_id")
    if not library_item_id:
        return "rejected", 0, {}, "missing_library_item_id"
    item = LibraryItem.readable_by(user).filter(id=library_item_id).first()
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    highlight_obj: Highlight | None = None
    highlight_id = payload.get("highlight_id")
    if highlight_id:
        highlight_obj = Highlight.objects.filter(
            id=highlight_id, user=user, library_item=item, article_id=item.article_id, deleted_at__isnull=True,
        ).first()
        if highlight_obj is None or payload.get("locator_id", highlight_obj.locator_id) != highlight_obj.locator_id:
            return "rejected", 0, {}, "note_anchor_mismatch"

    note = Note.objects.create(
        id=entity_id,
        user=user,
        library_item=item,
        highlight=highlight_obj,
        locator_id=payload.get("locator_id")
        or (highlight_obj.locator_id if highlight_obj else None),
        body=incoming_body,
        version=1,
    )
    return "applied", note.version, _project_note(note), None


_READ_STATUS_ACTIONS = {
    "mark_read_edition_v1": "mark_read",
    "mark_unread_edition_v1": "mark_unread",
}
_UNBOUND_READ_STATUS_ACTIONS = {"mark_read", "mark_unread"}
_READ_INTENT_KEY = "_read_intent_sha256"


def _verified_saved_items(user: UserProfile):
    # Scope both the Library row and the linked work. A malformed/foreign
    # Library association is not authorization to lock or read its article.
    return LibraryItem.objects.filter(
        Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, article__owner_user__isnull=True)
        | Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE, article__owner_user_id=user.pk),
        user=user,
    )


def _typed_read_intent_mode(kind: str, payload: dict[str, Any]) -> str | None:
    action = payload.get("read_action")
    if isinstance(action, str) and action in _READ_STATUS_ACTIONS:
        return "status"
    if (
        kind in {"library_item", "reading_progress"}
        and isinstance(action, str)
        and action in _UNBOUND_READ_STATUS_ACTIONS
    ):
        return "unbound"
    if kind == "history_event" and payload.get("reading_evidence") == "foreground-v1":
        return "history"
    return None


def _typed_read_intent(user: UserProfile, mut: dict[str, Any], payload: dict[str, Any]) -> tuple[str | None, str | None]:
    """Digest only the closed, supported command, without request-attempt or device state."""
    kind = mut["entity_type"]
    mode = _typed_read_intent_mode(kind, payload)
    if mode is None:
        return None, None
    if mode == "unbound":
        # These bytes cannot assert a current-edition intent, even if the
        # owner still has an old queued operation or matching receipt.
        raise ProgressConflict("read_edition_binding_required")
    explicit = mode == "status"
    action = payload.get("read_action")
    if mut["operation"] != "upsert" or mut.get("base_version") is not None:
        raise ProgressConflict("invalid_read_edition" if explicit else "invalid_read_session")
    normalized = dict(payload)
    observed = mut.get("client_ts")
    if explicit:
        allowed = {"read_action", "read_revision", "read_content_version"}
        if kind == "library_item" and action == "mark_read_edition_v1" and payload.get("state") == "archive":
            allowed.add("state")
        if (
            kind not in ("library_item", "reading_progress") or set(payload) != allowed
            or type(payload.get("read_revision")) is not int or payload["read_revision"] < 0
            or type(payload.get("read_content_version")) is not int or payload["read_content_version"] < 1
        ):
            raise ProgressConflict("invalid_read_edition")
        if not isinstance(observed, datetime) or timezone.is_naive(observed):
            raise ProgressConflict("invalid_progress_time")
    else:
        if set(payload) != {"library_item_id", "article_id", "content_version", "reading_evidence",
                            "event_type", "duration_seconds", "occurred_at"}:
            raise ProgressConflict("invalid_read_session")
        observed = _saved_observation_time(payload.get("occurred_at"))
        if observed is None or type(payload.get("content_version")) is not int or payload["content_version"] < 1:
            raise ProgressConflict("invalid_read_session")
        normalized["occurred_at"] = observed.isoformat(timespec="microseconds")
    immutable = [
        str(user.pk), str(UUID(str(mut["mutation_id"]))), kind, str(UUID(str(mut["entity_id"]))),
        mut["operation"], observed.astimezone(UTC).isoformat(timespec="microseconds"), normalized,
    ]
    digest = hashlib.sha256(json.dumps(immutable, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    return mode, digest


def _lock_typed_read_articles(user: UserProfile, mutations: list[dict[str, Any]]) -> None:
    if len(mutations) < 2:
        return
    item_ids = set()
    for mut in mutations:
        payload = mut.get("payload") or {}
        action = payload.get("read_action")
        if isinstance(action, str) and action in _READ_STATUS_ACTIONS:
            candidate = mut["entity_id"]
        elif mut["entity_type"] == "history_event" and payload.get("reading_evidence") == "foreground-v1":
            candidate = payload.get("library_item_id")
        else:
            continue
        try:
            item_ids.add(UUID(str(candidate)))
        except (TypeError, ValueError):
            continue
    if len(item_ids) > 1:
        scope = _verified_saved_items(user).filter(pk__in=item_ids).values("article_id")
        list(CanonicalArticle.objects.filter(pk__in=scope).order_by("pk").select_for_update(
            no_key=True,
        ).values_list("pk", flat=True))


def _public_sync_payload(payload: dict[str, Any]) -> dict[str, Any]:
    return {key: value for key, value in payload.items() if key != _READ_INTENT_KEY}


def _apply_versioned_read_status(
    *, user: UserProfile, entity_id: UUID, payload: dict[str, Any], client_ts: datetime,
) -> tuple[str, int, dict[str, Any], str | None]:
    item = _verified_saved_items(user).select_related("article").select_for_update(
        of=("self", "article"), no_key=True,
    ).filter(pk=entity_id).first()
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"
    if item.article.content_version != payload["read_content_version"]:
        return "rejected", 0, {}, "stale_edition"
    try:
        attrs = {**payload, "read_action": _READ_STATUS_ACTIONS[payload["read_action"]]}
        changed = apply_reading_change(item, attrs, client_ts=client_ts, sync=True)
    except ProgressConflict as exc:
        return "rejected", 0, {}, str(exc)
    if payload.get("state") == "archive":
        item.state = LibraryItem.State.ARCHIVE
        item.archived_at = timezone.now()
        changed.extend(["state", "archived_at"])
    item.save(update_fields=changed)
    return "applied", item.read_revision, _serialize_library_item_sync(item), None


def _apply_library_item_mutation(
    *,
    client_ts: datetime | None,
    user: UserProfile,
    entity_id: UUID,
    operation: str,
    base_version: int | None,
    payload: dict[str, Any],
    device_label: str,
) -> tuple[str, int, dict[str, Any], str | None]:
    item = LibraryItem.objects.select_for_update().filter(id=entity_id, user=user).first()
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    if operation == SyncChangeLog.Operation.DELETE:
        snapshot = _serialize_library_item_sync(item)
        item.delete()
        return "applied", 1, snapshot, None

    status = "applied"
    update_fields: list[str] = []

    if "state" in payload and payload["state"] in {
        LibraryItem.State.INBOX,
        LibraryItem.State.QUEUE,
        LibraryItem.State.ARCHIVE,
    }:
        item.state = payload["state"]
        update_fields.append("state")
        item.archived_at = timezone.now() if item.state == LibraryItem.State.ARCHIVE else None
        update_fields.append("archived_at")

    if "queue_order" in payload and payload["queue_order"] is not None:
        item.queue_order = float(payload["queue_order"])
        update_fields.append("queue_order")

    if "is_pinned" in payload and payload["is_pinned"] is not None:
        item.is_pinned = bool(payload["is_pinned"])
        update_fields.append("is_pinned")

    if "is_favorite" in payload and payload["is_favorite"] is not None:
        item.is_favorite = bool(payload["is_favorite"])
        update_fields.append("is_favorite")

    # Tombstone-aware add-wins tag union.
    if "tags" in payload or "added_tags" in payload or "removed_tags" in payload:
        existing_tags = _normalize_tags(list(item.tags or []))
        incoming_tags = _normalize_tags(list(payload.get("tags") or []))
        added_tags = _normalize_tags(list(payload.get("added_tags") or []))
        removed_tags = set(_normalize_tags(list(payload.get("removed_tags") or [])))
        add_set = set(added_tags) | set(incoming_tags)
        effective_removed = removed_tags - add_set
        merged_tags = [
            t for t in _normalize_tags(existing_tags + incoming_tags + added_tags)
            if t not in effective_removed
        ]
        item.tags = merged_tags
        update_fields.append("tags")

    if "note" in payload and payload["note"] is not None:
        incoming_note = payload["note"]
        if not isinstance(incoming_note, str) or len(incoming_note) > 4000:
            return "rejected", 0, {}, "invalid_note"
        if "base_note" in payload:
            # Exact comparison under the owner and row lock, independent of unrelated progress writes.
            if not isinstance(payload["base_note"], str) or (item.note not in (payload["base_note"], incoming_note)):
                return "rejected", 0, {}, "note_conflict"
            item.note = incoming_note
        elif base_version is not None and item.note and not incoming_note.strip():
            return "rejected", 0, {}, "note_conflict"
        elif (
            base_version is not None
            and item.note
            and incoming_note
            and item.note.strip() != incoming_note.strip()
        ):
            item.note = f"{item.note}\n\n---\n[Conflict merged from {device_label}]\n{incoming_note}"
            status = "conflict_merged"
        else:
            item.note = incoming_note
        update_fields.append("note")

    try:
        update_fields.extend(apply_reading_change(item, payload, client_ts=client_ts, sync=True))
    except ProgressConflict as exc:
        return "rejected", 0, {}, str(exc)

    if update_fields:
        item.save(update_fields=list(dict.fromkeys(update_fields)))

    version = (base_version or 0) + 1
    return status, version, _serialize_library_item_sync(item), None


def _apply_reading_progress_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    payload: dict[str, Any],
    client_ts: datetime | None,
) -> tuple[str, int, dict[str, Any], str | None]:
    library_item_id = payload.get("library_item_id") or entity_id
    item = LibraryItem.objects.select_for_update().filter(id=library_item_id, user=user).first()
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    try:
        fields = apply_reading_change(item, payload, client_ts=client_ts, sync=True)
    except ProgressConflict as exc:
        return "rejected", 0, {}, str(exc)
    if not fields:
        return "rejected", 0, {}, "missing_progress"
    item.save(update_fields=fields)

    return (
        "applied",
        1,
        reading_projection(item),
        None,
    )


def _apply_listening_progress_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    payload: dict[str, Any],
) -> tuple[str, int, dict[str, Any], str | None]:
    library_item_id = payload.get("library_item_id") or entity_id
    item = LibraryItem.objects.filter(id=library_item_id, user=user).first()
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    pos_ms = max(0, int(payload.get("audio_position_ms", 0)))
    is_explicit_seek = bool(payload.get("is_explicit_seek", False))
    locator_id = str(payload.get("locator_id", ""))
    audio_lang = str(payload.get("audio_language", "en"))
    playback_rate = float(payload.get("playback_rate", 1.0))

    existing = ListeningProgress.objects.filter(user=user, library_item=item).first()
    if existing is None:
        lp = ListeningProgress.objects.create(
            id=entity_id,
            user=user,
            library_item=item,
            locator_id=locator_id,
            audio_language=audio_lang,
            audio_position_ms=pos_ms,
            playback_rate=playback_rate,
            is_explicit_seek=is_explicit_seek,
            version=1,
        )
        return "applied", lp.version, _serialize_listening_progress(lp), None

    if is_explicit_seek or pos_ms >= existing.audio_position_ms:
        existing.audio_position_ms = pos_ms
        existing.locator_id = locator_id or existing.locator_id
        existing.audio_language = audio_lang or existing.audio_language
        existing.playback_rate = playback_rate
        existing.is_explicit_seek = is_explicit_seek
        existing.version += 1
        existing.save(
            update_fields=[
                "audio_position_ms",
                "locator_id",
                "audio_language",
                "playback_rate",
                "is_explicit_seek",
                "version",
                "updated_at",
            ]
        )
    return "applied", existing.version, _serialize_listening_progress(existing), None


def _insert_verified_history(
    *, user: UserProfile, article: CanonicalArticle, item: LibraryItem | None,
    session_id: UUID, occurred_at: datetime, duration: int,
    completed: bool = False,
    proof: tuple[str, str] | None = None,
) -> tuple[ReadingHistoryEvent, bool] | None:
    """Only called after the owner and concrete work were established by this request."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Reading history requires the private change-stream transaction")
    if (
        session_id.version != 4 or type(duration) is not int or not 15 <= duration <= 86400
        or timezone.is_naive(occurred_at) or occurred_at > timezone.now()
    ):
        return None
    values = {
        "user_id": user.pk, "library_item_id": item.pk if item else None,
        "verified_article_id": article.pk,
        "event_type": (ReadingHistoryEvent.EventType.COMPLETED if completed
                       else ReadingHistoryEvent.EventType.READ_SESSION),
        "duration_seconds": duration, "occurred_at": occurred_at,
        "published_read_proof_sha256": _published_read_proof(*proof) if proof else None,
        "published_content_version": article.content_version if proof else None,
    }
    try:
        # Scope the lookup. Never serialize a different owner's colliding UUID.
        with transaction.atomic():
            event, created = ReadingHistoryEvent.objects.get_or_create(
                pk=session_id, user=user, defaults=values,
            )
    except IntegrityError:
        return None
    if not created and any(getattr(event, key) != value for key, value in values.items()):
        return None
    return event, created


def _published_read_proof(digest: str, edition: str) -> str:
    return hashlib.sha256(f"discover-reading-v1:{digest}:{edition}".encode()).hexdigest()


def lookup_published_read_session(
    *, user: UserProfile, digest: str, edition: str, session_id: UUID, occurred_at: datetime,
    duration: int, completed: bool,
) -> Literal["matched", "missing", "conflict"]:
    """Observe exact committed owner receipt only; never read mutable publication/rights."""
    event = ReadingHistoryEvent.objects.filter(pk=session_id, user=user).first()
    if event is None:
        return "missing"
    expected = ReadingHistoryEvent.EventType.COMPLETED if completed else ReadingHistoryEvent.EventType.READ_SESSION
    if (
        session_id.version != 4 or timezone.is_naive(occurred_at) or event.library_item_id is not None
        or event.verified_article_id is None or event.event_type != expected
        or event.duration_seconds != duration or event.occurred_at != occurred_at
    ):
        return "conflict"
    if not event.published_content_version or event.published_read_proof_sha256 != _published_read_proof(digest, edition):
        return "conflict"
    return "matched"


def captured_completion(user, item, proof):
    """Only a completed, accepted unsaved session for this exact rendering.

    Existing explicit read state, including mark-unread, always wins. The
    private receipt is observed, never moved, synthesized or replayed.
    """
    if (
        item.read_revision or item.read_completed is not None or item.progress_ratio
        or item.progress_locator_id or item.progress_observed_at or proof is None
    ):
        return None
    event = ReadingHistoryEvent.objects.filter(
        user=user, verified_article_id=item.article_id, library_item__isnull=True,
        published_read_proof_sha256=_published_read_proof(proof.url_hash, proof.publication_version),
        published_content_version=proof.content_version,
        event_type=ReadingHistoryEvent.EventType.COMPLETED, duration_seconds__range=(15, 86400),
        occurred_at__lte=timezone.now(),
    ).order_by("-occurred_at", "-id").first()
    if not event:
        return None
    item.read_completed = True
    item.read_revision = 1
    item.progress_observed_at = event.occurred_at
    return event.pk


def append_published_session(
    *, user: UserProfile, article: CanonicalArticle, session_id: UUID, occurred_at: datetime, duration: int,
    completed: bool, proof: tuple[str, str] | None = None,
) -> bool:
    """Private receipt for an unsaved, currently proven public article, never a Queue write."""
    result = _insert_verified_history(
        user=user, article=article, item=None, session_id=session_id, occurred_at=occurred_at, duration=duration,
        completed=completed, proof=proof,
    )
    if result is None:
        return False
    event, created = result
    if created:
        SyncChangeLog.objects.create(
            user=user, entity_type=SyncChangeLog.EntityType.HISTORY_EVENT,
            entity_id=event.pk, operation=SyncChangeLog.Operation.UPSERT,
            payload_json=_serialize_history_event(event), origin_device_id="server:discover",
            mutation_id=uuid4(),
        )
    return True


def _saved_observation_time(value: Any) -> datetime | None:
    # datetime.fromisoformat alone silently truncates excess fractional digits.
    if not isinstance(value, str) or not re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}"
        r"(?:\.[0-9]{1,6})?(?:Z|[+-][0-9]{2}:[0-5][0-9])", value,
    ):
        return None
    try:
        return datetime.fromisoformat(value).astimezone(UTC)
    except (ValueError, OverflowError):
        return None


def _saved_observation_conflict(
    log: SyncChangeLog, kind: str, entity: UUID, operation: str, payload: dict[str, Any],
) -> bool:
    """A prior verified history acknowledgment is evidence only for the same observation."""
    receipt = log.payload_json
    history = SyncChangeLog.EntityType.HISTORY_EVENT
    old = log.entity_type == history and receipt.get("reading_evidence") == "foreground-v1"
    new = kind == history and payload.get("reading_evidence") == "foreground-v1"
    if not old and not new:
        return False
    instant = _saved_observation_time(payload.get("occurred_at"))
    return not (
        old and new and log.entity_id == entity and log.operation == operation == "upsert"
        and receipt.get("id") == str(entity)
        and instant is not None and instant == _saved_observation_time(receipt.get("occurred_at"))
        and type(payload.get("duration_seconds")) is int
        and all(payload.get(field) == receipt.get(field) for field in (
            "article_id", "library_item_id", "event_type", "duration_seconds",
        ))
    )


def _saved_read_session(
    user: UserProfile, item: LibraryItem, session_id: UUID, payload: dict[str, Any],
) -> tuple[str, int, dict[str, Any], str | None]:
    rejected = ("rejected", 0, {}, "invalid_read_session")
    article = item.article
    if (
        payload.get("reading_evidence") != "foreground-v1"
        or payload.get("event_type") != ReadingHistoryEvent.EventType.READ_SESSION
        or payload.get("article_id") != str(article.pk)
        or type(payload.get("content_version")) is not int
        or payload.get("content_version") != article.content_version
        or article.source_type in {CanonicalArticle.SourceType.PODCAST, CanonicalArticle.SourceType.YOUTUBE}
        or not (
            (article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
             and article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC and not article.owner_user_id)
            or (article.access_state == CanonicalArticle.AccessState.AUTHORIZED_FULL
                and article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE and article.owner_user_id == user.pk)
        )
    ):
        return rejected
    observed = _saved_observation_time(payload.get("occurred_at"))
    if observed is None:
        return rejected
    result = _insert_verified_history(
        user=user, item=item, article=article, session_id=session_id, occurred_at=observed,
        duration=payload.get("duration_seconds", 0),
    )
    if not result or not result[1]:
        # A normal replay was already acknowledged by (user, mutation_id).
        return rejected
    return "applied", 1, _serialize_history_event(result[0]), None


def _apply_history_event_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    payload: dict[str, Any],
) -> tuple[str, int, dict[str, Any], str | None]:
    library_item_id = payload.get("library_item_id")
    if not library_item_id:
        return "rejected", 0, {}, "missing_library_item_id"
    try:
        library_item_id = UUID(str(library_item_id))
    except ValueError:
        return "rejected", 0, {}, "library_item_not_found"
    facts = ("self", "article") if payload.get("reading_evidence") == "foreground-v1" else ("self",)
    item = _verified_saved_items(user).select_related("article").select_for_update(
        of=facts, no_key=True,
    ).filter(pk=library_item_id).first()
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"
    if "reading_evidence" in payload:
        return _saved_read_session(user, item, entity_id, payload)

    # Compatibility records remain exportable, never proof of actual reading.
    try:
        with transaction.atomic():
            ev, _ = ReadingHistoryEvent.objects.get_or_create(
                id=entity_id, user=user, library_item=item, verified_article__isnull=True,
                defaults={
                    "event_type": str(payload.get("event_type", ReadingHistoryEvent.EventType.OPENED)),
                    "locator_id": payload.get("locator_id"),
                    "duration_seconds": max(0, int(payload.get("duration_seconds", 0))),
                    "occurred_at": _parse_dt(payload.get("occurred_at")),
                },
            )
    except (IntegrityError, TypeError, ValueError):
        return "rejected", 0, {}, "invalid_history_event"
    return "applied", 1, _serialize_history_event(ev), None


def lock_change_stream(user: UserProfile) -> None:
    # Sequences are assigned before commit. Serialize writers of the same
    # private stream before any item locks, so cursor N+1 cannot overtake N.
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Sync writers require an atomic transaction")
    UserProfile.objects.select_for_update(no_key=True).only("pk").get(pk=user.pk)


def reading_projection(item: LibraryItem) -> dict[str, Any]:
    return {
        "library_item_id": str(item.id),
        "progress_locator_id": item.progress_locator_id,
        "progress_ratio": item.progress_ratio,
        **completion_fields(item),
    }


def append_server_change(
    *, user_id: UUID, entity_type: str, entity_id: UUID, snapshot: dict[str, Any],
    deleted: bool = False, version: int = 1,
) -> None:
    """The caller must hold the owner lock from before the write, through this projection."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Direct write and delta require the same atomic transaction")
    SyncChangeLog.objects.create(
        user_id=user_id,
        entity_type=entity_type,
        entity_id=entity_id,
        entity_version=version,
        operation=SyncChangeLog.Operation.DELETE if deleted else SyncChangeLog.Operation.UPSERT,
        payload_json=snapshot,
        origin_device_id="server:library",
        mutation_id=uuid4(),
    )


def append_direct_library_change(item: LibraryItem) -> None:
    """Same already-locked owner transaction; the private grant is never serialized."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Direct library write and delta require the same transaction")
    SyncChangeLog.objects.create(
        user_id=item.user_id,
        entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
        entity_id=item.pk,
        operation=SyncChangeLog.Operation.UPSERT,
        payload_json=_serialize_library_item_sync(item),
        origin_device_id="server:library",
        mutation_id=uuid4(),
    )



def append_direct_progress(item: LibraryItem, before: dict[str, Any]) -> None:
    """Within the caller's owner lock + item write, never on_commit or best effort."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Direct progress and delta require the same atomic transaction")
    snapshot = reading_projection(item)
    if before != snapshot:
        SyncChangeLog.objects.create(
            user_id=item.user_id,
            entity_type=SyncChangeLog.EntityType.READING_PROGRESS,
            entity_id=item.pk,
            operation=SyncChangeLog.Operation.UPSERT,
            payload_json=snapshot,
            origin_device_id="server:library",
            mutation_id=uuid4(),
        )


def push_sync_mutations(
    *,
    user: UserProfile,
    device_id: str,
    platform: str,
    app_version: str,
    mutations: list[dict[str, Any]],
    device_name: str = "",
) -> dict[str, Any]:
    """Apply a batch of offline mutations idempotently with non-destructive conflict resolution."""
    device_label = device_name or device_id
    results: list[dict[str, Any]] = []

    with transaction.atomic():
        lock_change_stream(user)
        _lock_typed_read_articles(user, mutations)
        for mut in mutations:
            mutation_id = UUID(str(mut["mutation_id"]))
            entity_type = str(mut["entity_type"])
            entity_id = UUID(str(mut["entity_id"]))
            operation = str(mut["operation"])
            base_version = mut.get("base_version")
            payload = dict(mut.get("payload") or {})

            existing_log = SyncChangeLog.objects.filter(
                user=user, mutation_id=mutation_id
            ).first()
            replay_conflict = (
                "read_session_intent_conflict"
                if existing_log and existing_log.payload_json.get("reading_evidence") == "foreground-v1"
                else "mutation_identity_conflict"
            )
            try:
                read_mode, intent_digest = _typed_read_intent(user, mut, payload)
            except ProgressConflict as error:
                code = str(error)
                results.append({
                    "mutation_id": mutation_id, "status": "rejected", "server_seq": None,
                    "entity_version": None, "merged_payload": None,
                    "error_code": replay_conflict if existing_log and code != "read_edition_binding_required" else code,
                })
                continue
            if existing_log is not None:
                stored_intent = existing_log.payload_json.get(_READ_INTENT_KEY)
                if (intent_digest is not None or stored_intent is not None) and stored_intent != intent_digest:
                    results.append({
                        "mutation_id": mutation_id, "status": "rejected", "server_seq": None,
                        "entity_version": None, "merged_payload": None,
                        "error_code": replay_conflict,
                    })
                    continue
                annotation = entity_type in (SyncChangeLog.EntityType.HIGHLIGHT, SyncChangeLog.EntityType.NOTE)
                typed_annotation = annotation and (
                    "anchor_version" in payload or existing_log.payload_json.get("anchor_version") == 2
                )
                explicit_note = entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM and "base_note" in payload
                if (typed_annotation or explicit_note) and (
                    existing_log.entity_type != entity_type
                    or existing_log.entity_id != entity_id
                    or existing_log.operation != operation
                    or (typed_annotation and changed_selection_replay(existing_log, payload, base_version))
                    or (explicit_note and payload.get("note") != existing_log.payload_json.get("note"))
                ):
                    results.append({
                        "mutation_id": mutation_id, "status": "rejected", "error_code": "mutation_identity_conflict",
                        "merged_payload": None, "server_seq": None, "entity_version": None,
                    })
                    continue
                if _saved_observation_conflict(existing_log, entity_type, entity_id, operation, payload):
                    results.append({
                        "mutation_id": mutation_id, "status": "rejected",
                        "error_code": "read_session_intent_conflict", "merged_payload": None,
                        "server_seq": None, "entity_version": None,
                    })
                    continue
                results.append(
                    {
                        "mutation_id": mutation_id,
                        "status": "duplicate_ignored",
                        "server_seq": existing_log.seq,
                        "entity_version": existing_log.entity_version,
                        "merged_payload": _public_sync_payload(existing_log.payload_json),
                        "error_code": None,
                    }
                )
                continue

            if read_mode == "status":
                status, ver, snap, err = _apply_versioned_read_status(
                    user=user, entity_id=entity_id, payload=payload, client_ts=mut["client_ts"],
                )
            elif entity_type in (SyncChangeLog.EntityType.HIGHLIGHT, SyncChangeLog.EntityType.NOTE):
                try:
                    # Annotation projection and any child tombstones share this savepoint.
                    with transaction.atomic():
                        if entity_type == SyncChangeLog.EntityType.HIGHLIGHT:
                            status, ver, snap, err = _apply_highlight_mutation(
                                user=user, entity_id=entity_id, operation=operation,
                                base_version=base_version, payload=payload,
                            )
                        else:
                            status, ver, snap, err = _apply_note_mutation(
                                user=user, entity_id=entity_id, operation=operation,
                                base_version=base_version, payload=payload, device_label=device_label,
                            )
                        if status == "rejected":
                            transaction.set_rollback(True)
                except AnchorConflict as exc:
                    status, ver, snap, err = "rejected", 0, {}, str(exc)
                except IntegrityError:
                    status, ver, snap, err = "rejected", 0, {}, "entity_identity_conflict"
                except (TypeError, ValueError, OverflowError, ValidationError, DataError):
                    status, ver, snap, err = "rejected", 0, {}, "invalid_mutation"
            elif entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM:
                status, ver, snap, err = _apply_library_item_mutation(
                    client_ts=mut.get("client_ts"),
                    user=user,
                    entity_id=entity_id,
                    operation=operation,
                    base_version=base_version,
                    payload=payload,
                    device_label=device_label,
                )
            elif entity_type == SyncChangeLog.EntityType.READING_PROGRESS:
                status, ver, snap, err = _apply_reading_progress_mutation(
                    client_ts=mut.get("client_ts"),
                    user=user,
                    entity_id=entity_id,
                    payload=payload,
                )
            elif entity_type == SyncChangeLog.EntityType.LISTENING_PROGRESS:
                status, ver, snap, err = _apply_listening_progress_mutation(
                    user=user,
                    entity_id=entity_id,
                    payload=payload,
                )
            elif entity_type == SyncChangeLog.EntityType.HISTORY_EVENT and operation == "upsert":
                status, ver, snap, err = _apply_history_event_mutation(
                    user=user,
                    entity_id=entity_id,
                    payload=payload,
                )
            else:
                status, ver, snap, err = "rejected", 0, {}, "unsupported_entity_type"

            if status == "rejected":
                results.append(
                    {
                        "mutation_id": mutation_id,
                        "status": "rejected",
                        "server_seq": None,
                        "entity_version": None,
                        "merged_payload": None,
                        "error_code": err,
                    }
                )
                continue

            log_entry = SyncChangeLog.objects.create(
                user=user,
                entity_type=entity_type,
                entity_id=entity_id,
                operation="upsert" if status == "conflict_merged" else operation,
                entity_version=ver,
                payload_json={**snap, _READ_INTENT_KEY: intent_digest} if intent_digest else snap,
                origin_device_id=device_id,
                mutation_id=mutation_id,
            )
            results.append(
                {
                    "mutation_id": mutation_id,
                    "status": status,
                    "server_seq": log_entry.seq,
                    "entity_version": ver,
                    "merged_payload": snap if (
                        status == "conflict_merged" or snap.get("anchor_version") == 2
                        or (entity_type == SyncChangeLog.EntityType.READING_PROGRESS)
                        or (entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM and payload.get("read_action"))
                        or (entity_type == SyncChangeLog.EntityType.HISTORY_EVENT and snap.get("reading_evidence"))
                    ) else None,
                    "error_code": None,
                }
            )

        server_cursor = get_current_server_cursor(user)
        # A rejected-only batch of typed Saved reads is a receipt-free
        # refusal. Keep generic sync device/cursor bookkeeping unchanged.
        read_only_batch = bool(mutations) and all(
            _typed_read_intent_mode(mut["entity_type"], mut.get("payload") or {})
            for mut in mutations
        )
        if not read_only_batch or any(result["status"] != "rejected" for result in results):
            cursor_obj, _ = SyncCursor.objects.update_or_create(
                user=user,
                device_id=device_id,
                defaults={
                    "platform": platform,
                    "device_name": device_name,
                    "app_version": app_version,
                },
            )
            if server_cursor > cursor_obj.last_synced_cursor:
                cursor_obj.last_synced_cursor = server_cursor
                cursor_obj.save(update_fields=["last_synced_cursor", "last_seen_at"])

    return {"server_cursor": server_cursor, "results": results}


def pull_sync_deltas(
    *,
    user: UserProfile,
    cursor: int,
    device_id: str,
    limit: int = 100,
) -> dict[str, Any]:
    """Pull strictly monotonic changes after cursor, flagging resync if cursor is stale."""
    min_valid = compute_min_valid_cursor(user)
    if cursor > 0 and min_valid > 0 and cursor < min_valid:
        return {
            "resync_required": True,
            "min_valid_cursor": min_valid,
            "next_cursor": cursor,
            "has_more": False,
            "changes": [],
        }

    rows = list(
        SyncChangeLog.objects.filter(user=user, seq__gt=cursor).order_by("seq")[: limit + 1]
    )
    has_more = len(rows) > limit
    page = rows[:limit]
    next_cursor = page[-1].seq if page else cursor

    SyncCursor.objects.update_or_create(
        user=user,
        device_id=device_id,
        defaults={"last_synced_cursor": next_cursor},
    )

    changes = [
        {
            "seq": row.seq,
            "entity_type": row.entity_type,
            "entity_id": row.entity_id,
            "operation": row.operation,
            "entity_version": row.entity_version,
            "payload": _public_sync_payload(row.payload_json),
            "origin_device_id": row.origin_device_id,
            "created_at": row.created_at,
        }
        for row in page
    ]
    return {
        "resync_required": False,
        "min_valid_cursor": min_valid,
        "next_cursor": next_cursor,
        "has_more": has_more,
        "changes": changes,
    }


class RecentHistoryChanged(Exception):
    """A private history continuation must restart at the current first page."""


def _recent_read_snapshot(
    *, user: UserProfile, snapshot_cursor: int, page_token: str | None, limit: int,
) -> dict[str, Any]:
    """Restore an owner's latest genuine visit per work. Never authorize article text here."""
    from django.core import signing
    from django.db.models import F, Window
    from django.db.models.functions import RowNumber

    from apps.discovery.service import _active_discover_base_qs

    signer = signing.Signer(salt=f"readerpod.recent.read.v2:{user.pk}")
    offset = 0
    boundary = None
    if page_token:
        try:
            offset, stamp, boundary = signer.unsign_object(page_token)
            if type(offset) is not int or offset < 1 or stamp != snapshot_cursor or not isinstance(boundary, str):
                raise ValueError
        except (signing.BadSignature, TypeError, ValueError):
            raise RecentHistoryChanged from None

    query = (
        ReadingHistoryEvent.objects.filter(
            user=user, verified_article__isnull=False,
            event_type__in=[ReadingHistoryEvent.EventType.READ_SESSION, ReadingHistoryEvent.EventType.COMPLETED],
        ).select_related("verified_article").annotate(
            per_work=Window(
                expression=RowNumber(), partition_by=[F("verified_article_id")],
                order_by=[F("occurred_at").desc(), F("id").desc()],
            )
        ).filter(per_work=1).order_by("-occurred_at", "-id")
    )
    # Direct removal can cascade a visit without creating a progress delta.
    # Recheck the exact preceding boundary in this same query, including
    # when the boundary was the only result. Never emit a shifted suffix.
    # Keep the event identifier out of the URL by signing it separately.
    rows = list(query[max(0, offset - 1) : offset + limit + 1])
    if boundary is not None:
        if not rows or signer.signature(str(rows[0].pk)) != boundary:
            raise RecentHistoryChanged
        rows = rows[1:]
    page = rows[:limit]
    work_ids = [event.verified_article_id for event in page]
    library = dict(LibraryItem.objects.filter(user=user, article_id__in=work_ids).values_list("article_id", "pk"))
    public = {
        row.article_id: row for row in _active_discover_base_qs().filter(
            article_id__in=work_ids, article__owner_user__isnull=True,
            article__access_state__in=["public_full", "metadata_only"],
        )
    }
    entries = []
    for event in page:
        article = event.verified_article
        saved_id = library.get(article.pk)
        published = public.get(article.pk)
        entry = {
            "id": str(event.pk), "article_id": str(article.pk), "occurred_at": event.occurred_at.isoformat(),
            "library_item_id": None, "title": None, "canonical_url": None,
        }
        if saved_id and article.owner_user_id in (None, user.pk):
            entry.update(library_item_id=str(saved_id), title=article.title)
        elif published and published.url_hash == article.url_hash and published.canonical_url == article.canonical_url:
            # Metadata for a deliberate visit to the original publisher only.
            # No cached body, private title, article entitlement or implicit navigation.
            entry.update(title=article.title, canonical_url=published.canonical_url)
        entries.append(entry)

    if get_current_server_cursor(user) != snapshot_cursor:
        raise RecentHistoryChanged
    next_token = None
    if len(rows) > limit:
        next_token = signer.sign_object([offset + limit, snapshot_cursor, signer.signature(str(page[-1].pk))])
    return {
        "entity_type": "recent_read", "snapshot_cursor": snapshot_cursor, "items": entries,
        "next_page_token": next_token,
    }


def get_sync_snapshot(
    *,
    user: UserProfile,
    entity_type: str,
    page_token: str | None = None,
    limit: int = 100,
) -> dict[str, Any]:
    """Return paginated authoritative snapshot pinned to the user's current server cursor."""
    offset = int(page_token) if page_token and page_token.isdigit() else 0
    snapshot_cursor = get_current_server_cursor(user)

    if entity_type == "recent_read":
        return _recent_read_snapshot(
            user=user, snapshot_cursor=snapshot_cursor, page_token=page_token, limit=limit,
        )
    if entity_type == "library_item":
        qs = _verified_saved_items(user).select_related("article").order_by("saved_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        episodes = episodes_for(row.article for row in rows[:limit] if not row.is_discover_link)
        items = []
        for row in rows[:limit]:
            article = serialize_saved_article(row, episodes=episodes)
            if may_try_saved_body(row):
                article = article.model_copy(update={"access_state":"metadata_only","word_count":0})
            items.append({**_serialize_library_item_sync(row), "article":article.model_dump()})
    elif entity_type == "highlight":
        qs = Highlight.objects.filter(
            user=user, deleted_at__isnull=True, library_item__in=LibraryItem.readable_by(user),
            article_id=F("library_item__article_id"),
        ).order_by("created_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        anchors = {(a.pk, a.library_item_id, a.article_id): a for a in ReaderAnchor.objects.filter(
            user=user, pk__in=[r.pk for r in rows[:limit]], deleted_at__isnull=True
        )}
        items = [_serialize_highlight(r, anchors.get((r.pk, r.library_item_id, r.article_id))) for r in rows[:limit]]
    elif entity_type == "note":
        qs = Note.objects.filter(
            valid_note_links(user), user=user, deleted_at__isnull=True, library_item__in=LibraryItem.readable_by(user)
        ).order_by("created_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        anchors = {(a.pk, a.library_item_id): a for a in ReaderAnchor.objects.filter(
            user=user, pk__in=[r.highlight_id for r in rows[:limit] if r.highlight_id],
            article_id=F("library_item__article_id"), deleted_at__isnull=True
        )}
        items = [_serialize_note(r, anchors.get((r.highlight_id, r.library_item_id))) for r in rows[:limit]]
    elif entity_type == "listening_progress":
        qs = ListeningProgress.objects.filter(user=user, library_item__in=LibraryItem.readable_by(user)).order_by("updated_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        items = [_serialize_listening_progress(r) for r in rows[:limit]]
    elif entity_type == "history_event":
        qs = ReadingHistoryEvent.objects.filter(user=user).order_by("occurred_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        items = [_serialize_history_event(r) for r in rows[:limit]]
    else:
        rows = []
        items = []

    next_token = str(offset + limit) if len(rows) > limit else None
    return {
        "snapshot_cursor": snapshot_cursor,
        "entity_type": entity_type,
        "next_page_token": next_token,
        "items": items,
    }


def valid_note_links(user: UserProfile) -> Q:
    return Q(highlight__isnull=True) | Q(
        highlight__user=user, highlight__deleted_at__isnull=True, highlight__library_item_id=F("library_item_id"),
        highlight__article_id=F("library_item__article_id"),
    )


class LibrarySearchChanged(Exception):
    """A negotiated continuation must restart instead of skipping changed hits."""


def _search_page(
    user: UserProfile, q: str, scope: str, state: str | None, limit: int,
    offset: int, hits: list[dict[str, Any]], continuity: bool, page_token: str | None,
) -> dict[str, Any]:
    result = {"query": q, "total": len(hits), "hits": hits[offset : offset + limit]}
    if not continuity and page_token is None:
        return result
    if not continuity or offset != 0:
        raise LibrarySearchChanged
    signer = signing.TimestampSigner(salt=f"readerpod.library-search.v1:{user.pk}")
    # The observed projection, not the sync stream alone, determines whether
    # text refreshes, archives or removals affected this ordered result window.
    digest = hashlib.sha256()
    encoder = DjangoJSONEncoder(ensure_ascii=True, separators=(",", ":"), sort_keys=True)
    for value in chain(([q, scope, state, limit],), hits):
        digest.update(encoder.encode(value).encode("ascii"))
        digest.update(b"\n")
    stamp = digest.hexdigest()
    if page_token is not None:
        try:
            offset, earlier = signer.unsign_object(page_token, max_age=600)
            if type(offset) is not int or not (0 < offset < len(hits)) or earlier != stamp:
                raise ValueError
        except (signing.BadSignature, TypeError, ValueError):
            raise LibrarySearchChanged from None
    end = offset + limit
    return {
        "query": q,
        "total": len(hits),
        "hits": hits[offset:end],
        "search_continuity": "v1",
        "next_page_token": signer.sign_object([end, stamp]) if end < len(hits) else None,
    }


def search_user_library(
    *,
    user: UserProfile,
    q: str,
    scope: str = "all",
    state: str | None = None,
    limit: int = 20,
    offset: int = 0,
    continuity: bool = False,
    page_token: str | None = None,
) -> dict[str, Any]:
    """Strict tenant-scoped full-text search across user's Zone B + authorized Zone C content."""
    needle = search_key(q.strip())
    if not needle:
        return _search_page(user, q, scope, state, limit, offset, [], continuity, page_token)

    hits: list[dict[str, Any]] = []
    item_qs = LibraryItem.readable_by(user)
    if state:
        item_qs = item_qs.filter(state=state)
    item_by_id = {item.id: item for item in item_qs.order_by("id")}

    def match(
        item: LibraryItem, kind: str, text: str, score: float, locator_id: str | None = None
    ) -> bool:
        snippet = matching_snippet(text, needle)
        if snippet is None:
            return False
        hits.append({
            "hit_type": kind, "library_item_id": item.id, "article_id": item.article_id,
            "locator_id": locator_id, "title": item.article.title,
            "authors": normalize_authors(item.article.authors), "state": item.state,
            "snippet": snippet, "score": score,
        })
        return True

    if scope in {"all", "articles"}:
        # Use the same readable transcript as the reader without a query for every item.
        transcripts = TranscriptIndex(
            (item.article for item in item_by_id.values() if item.permits_full_content), user.pk,
        )
        for item in item_by_id.values():
            article = item.article
            metadata = [*normalize_authors(article.authors), *(item.tags or [])]
            if match(item, "article", article.title, 10.0) or any(
                match(item, "article", value, 9.0) for value in metadata if isinstance(value, str)
            ):
                continue
            raw = article_content_repo.read_library_content(
                item, requesting_user_id=user.id, allow_preview=True,
            )
            if any(
                match(item, "article", blk.get("plain_text"), 6.0, blk.get("locator_id"))
                for blk in (raw or {}).get("blocks", [])
            ):
                continue
            if item.permits_full_content:
                for seg in transcripts.segments(article):
                    if match(item, "transcript", seg.get("text"), 6.0, seg.get("locator_id")):
                        break

    if scope in {"all", "highlights"}:
        for hl in Highlight.objects.filter(
            user=user, deleted_at__isnull=True, library_item_id__in=item_by_id
        ).order_by("id"):
            item = item_by_id[hl.library_item_id]
            if hl.article_id == item.article_id:
                match(item, "highlight", hl.quoted_text, 8.0, hl.locator_id)

    if scope in {"all", "notes"}:
        for item in item_by_id.values():
            match(item, "note", item.note, 7.5)
        for note in Note.objects.filter(
            valid_note_links(user), user=user, deleted_at__isnull=True, library_item_id__in=item_by_id
        ).order_by("id"):
            match(item_by_id[note.library_item_id], "note", note.body, 7.5, note.locator_id)

    hits.sort(key=lambda h: (-h["score"], search_key(h["title"]), str(h["library_item_id"])))
    return _search_page(user, q, scope, state, limit, offset, hits, continuity, page_token)


def get_or_create_entitlement(user: UserProfile) -> UserEntitlement:
    entitlement, _ = UserEntitlement.objects.get_or_create(
        user=user,
        defaults={
            "tier": UserEntitlement.Tier.PRO
            if user.pro_entitlement_active
            else UserEntitlement.Tier.FREE,
            "status": UserEntitlement.Status.ACTIVE
            if user.pro_entitlement_active
            else UserEntitlement.Status.EXPIRED,
            "revenuecat_app_user_id": str(user.id),
            "store": UserEntitlement.Store.NONE,
        },
    )
    return entitlement


def serialize_entitlement(entitlement: UserEntitlement, user: UserProfile) -> dict[str, Any]:
    return {
        "tier": entitlement.tier,
        "status": entitlement.status,
        "pro_entitlement_active": bool(user.pro_entitlement_active),
        "product_id": entitlement.product_id,
        "expires_at": entitlement.expires_at,
        "grace_period_expires_at": entitlement.grace_period_expires_at,
        "verified_at": timezone.now(),
    }


def _resolve_user_for_revenuecat(app_user_id: str) -> UserProfile | None:
    ent = (
        UserEntitlement.objects.select_related("user")
        .filter(revenuecat_app_user_id=app_user_id)
        .first()
    )
    if ent is not None:
        return ent.user
    try:
        uid = UUID(app_user_id)
        user = UserProfile.objects.filter(id=uid).first()
        if user is not None:
            return user
    except ValueError:
        pass
    return UserProfile.objects.filter(clerk_user_id=app_user_id).first()


def _ms_to_dt(ms: int | None) -> datetime | None:
    if ms is None:
        return None
    return datetime.fromtimestamp(ms / 1000.0, tz=UTC)


def process_revenuecat_webhook(event: dict[str, Any]) -> dict[str, str]:
    """Idempotently process RevenueCat StoreKit 2 lifecycle events with zero data loss."""
    event_id = str(event["id"])
    event_type = str(event["type"]).upper()
    app_user_id = str(event["app_user_id"])
    event_ts_ms = int(event["event_timestamp_ms"])
    expiration_ms = event.get("expiration_at_ms")
    product_id = event.get("product_id")
    raw_store = str(event.get("store", "APP_STORE")).lower()

    store_map = {
        "app_store": UserEntitlement.Store.APP_STORE,
        "promotional": UserEntitlement.Store.PROMOTIONAL,
    }
    store = store_map.get(raw_store, UserEntitlement.Store.APP_STORE)

    with transaction.atomic():
        if EntitlementEvent.objects.filter(event_id=event_id).exists():
            return {"status": "ignored_duplicate", "event_id": event_id}

        user = _resolve_user_for_revenuecat(app_user_id)
        if user is None:
            EntitlementEvent.objects.create(
                event_id=event_id,
                user=None,
                event_type=event_type,
                event_timestamp_ms=event_ts_ms,
                processed_status=EntitlementEvent.ProcessedStatus.FAILED,
            )
            return {"status": "ignored_stale", "event_id": event_id}

        entitlement = get_or_create_entitlement(user)
        if event_ts_ms < entitlement.last_event_timestamp_ms:
            EntitlementEvent.objects.create(
                event_id=event_id,
                user=user,
                event_type=event_type,
                event_timestamp_ms=event_ts_ms,
                processed_status=EntitlementEvent.ProcessedStatus.IGNORED_STALE,
            )
            return {"status": "ignored_stale", "event_id": event_id}

        expires_at = _ms_to_dt(expiration_ms)
        now = timezone.now()

        if event_type in {
            "INITIAL_PURCHASE",
            "RENEWAL",
            "UNCANCELLATION",
            "PRODUCT_CHANGE",
            "NON_RENEWING_PURCHASE",
        }:
            entitlement.tier = UserEntitlement.Tier.PRO
            entitlement.status = UserEntitlement.Status.ACTIVE
            entitlement.expires_at = expires_at
            entitlement.grace_period_expires_at = None
            pro_active = True
        elif event_type == "BILLING_ISSUE":
            entitlement.tier = UserEntitlement.Tier.PRO
            entitlement.status = UserEntitlement.Status.GRACE_PERIOD
            entitlement.grace_period_expires_at = expires_at or (now + timedelta(days=7))
            pro_active = True
        elif event_type == "CANCELLATION":
            # User stays Pro until current paid period ends; zero data loss.
            still_valid = bool(expires_at and expires_at > now)
            entitlement.tier = UserEntitlement.Tier.PRO if still_valid else UserEntitlement.Tier.FREE
            entitlement.status = (
                UserEntitlement.Status.ACTIVE if still_valid else UserEntitlement.Status.EXPIRED
            )
            entitlement.expires_at = expires_at
            pro_active = still_valid
        elif event_type in {"REFUND", "SUBSCRIPTION_REVOKED"}:
            entitlement.tier = UserEntitlement.Tier.FREE
            entitlement.status = UserEntitlement.Status.REVOKED
            entitlement.expires_at = expires_at or now
            pro_active = False
        else:
            # EXPIRATION or unknown downgrade: downgrade to free with ZERO data loss.
            entitlement.tier = UserEntitlement.Tier.FREE
            entitlement.status = UserEntitlement.Status.EXPIRED
            entitlement.expires_at = expires_at or now
            pro_active = False

        if product_id:
            entitlement.product_id = str(product_id)
        entitlement.store = store
        entitlement.last_event_id = event_id
        entitlement.last_event_timestamp_ms = event_ts_ms
        entitlement.save()

        if user.pro_entitlement_active != pro_active:
            user.pro_entitlement_active = pro_active
            user.save(update_fields=["pro_entitlement_active", "updated_at"])

        EntitlementEvent.objects.create(
            event_id=event_id,
            user=user,
            event_type=event_type,
            event_timestamp_ms=event_ts_ms,
            processed_status=EntitlementEvent.ProcessedStatus.APPLIED,
        )

    return {"status": "applied", "event_id": event_id}


def _slugify(title: str, fallback: str) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")
    return (slug[:60] or fallback).strip("-")


def build_opml_xml(user: UserProfile) -> str:
    subs = FeedSubscription.objects.select_related("feed").filter(user=user).order_by("created_at")
    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<opml version="2.0">',
        "  <head>",
        "    <title>ReaderPod Subscriptions</title>",
        f"    <dateCreated>{timezone.now().isoformat()}</dateCreated>",
        "  </head>",
        "  <body>",
    ]
    for sub in subs:
        feed = sub.feed
        title = xml_escape(feed.title or feed.canonical_feed_url, {'"': "&quot;"})
        xml_url = xml_escape(feed.canonical_feed_url, {'"': "&quot;"})
        html_url = xml_escape(feed.site_url or "", {'"': "&quot;"})
        lines.append(
            f'    <outline text="{title}" title="{title}" type="rss" '
            f'xmlUrl="{xml_url}" htmlUrl="{html_url}" />'
        )
    lines.extend(["  </body>", "</opml>"])
    return "\n".join(lines) + "\n"


def _build_item_markdown(
    item: LibraryItem,
    highlights: list[Highlight],
    notes: list[Note],
) -> str:
    article = item.article
    tags_yaml = json.dumps(list(item.tags or []))
    lines = [
        "---",
        f"title: {json.dumps(article.title)}",
        f"url: {json.dumps(article.canonical_url)}",
        f"source_type: {json.dumps(article.source_type)}",
        f"state: {json.dumps(item.state)}",
        f"tags: {tags_yaml}",
        f"saved_at: {json.dumps(item.saved_at.isoformat() if item.saved_at else '')}",
        "---",
        "",
        f"# {article.title}",
        "",
        f"Source: {article.canonical_url}",
        "",
    ]
    if item.note:
        lines.extend(["## Article Note", "", item.note, ""])
    if highlights:
        lines.append("## Highlights")
        lines.append("")
        for hl in highlights:
            lines.append(f"> {hl.quoted_text}")
            lines.append(f"<!-- locator_id: {hl.locator_id} | color: {hl.color} -->")
            lines.append("")
    if notes:
        lines.append("## Notes")
        lines.append("")
        for note in notes:
            anchor = f" ({note.locator_id})" if note.locator_id else ""
            lines.append(f"-{anchor} {note.body}")
        lines.append("")
    try:
        stored_content = article_content_repo.read_article_content(
            article, requesting_user_id=item.user_id
        )
    except TenantIsolationError:
        stored_content = None
    if stored_content and stored_content.get("markdown_body"):
        lines.extend(["## Article Content", "", str(stored_content["markdown_body"]), ""])
    return "\n".join(lines)


def create_and_build_export(
    *,
    user: UserProfile,
    idempotency_key: str,
    include_markdown: bool = True,
) -> tuple[ExportJob, bool]:
    """Idempotently build an open JSON + Markdown + OPML ZIP archive in R2."""
    existing = ExportJob.objects.filter(user=user, idempotency_key=idempotency_key).first()
    if existing is not None:
        return existing, True

    job = ExportJob.objects.create(
        user=user,
        idempotency_key=idempotency_key,
        format="zip_json_markdown",
        include_markdown=include_markdown,
        status=ExportJob.Status.RUNNING,
    )

    items = list(
        LibraryItem.objects.select_related("article").filter(user=user).order_by("saved_at")
    )
    highlights = list(
        Highlight.objects.filter(user=user, deleted_at__isnull=True).order_by("created_at")
    )
    notes = list(Note.objects.filter(user=user, deleted_at__isnull=True).order_by("created_at"))
    listening = list(ListeningProgress.objects.filter(user=user))
    history = list(ReadingHistoryEvent.objects.filter(user=user).order_by("occurred_at"))

    hl_by_item: dict[UUID, list[Highlight]] = {}
    for hl in highlights:
        hl_by_item.setdefault(hl.library_item_id, []).append(hl)
    notes_by_item: dict[UUID, list[Note]] = {}
    for note in notes:
        notes_by_item.setdefault(note.library_item_id, []).append(note)

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, mode="w", compression=zipfile.ZIP_DEFLATED) as zf:
        manifest = {
            "schema_version": 1,
            "exported_at": timezone.now().isoformat(),
            "user_id": str(user.id),
            "counts": {
                "library_items": len(items),
                "highlights": len(highlights),
                "notes": len(notes),
                "listening_progress": len(listening),
                "history_events": len(history),
            },
        }
        zf.writestr("manifest.json", json.dumps(manifest, indent=2, ensure_ascii=False))

        library_payload = [
            {
                **_serialize_library_item_sync(item),
                "article": {
                    "id": str(item.article.id),
                    "source_type": item.article.source_type,
                    "canonical_url": item.article.canonical_url,
                    "source_domain": item.article.source_domain,
                    "title": item.article.title,
                    "authors": list(item.article.authors or []),
                    "detected_language": item.article.detected_language,
                },
            }
            for item in items
        ]
        zf.writestr("library.json", json.dumps(library_payload, indent=2, ensure_ascii=False))
        zf.writestr(
            "highlights.json",
            json.dumps([_serialize_highlight(h) for h in highlights], indent=2, ensure_ascii=False),
        )
        zf.writestr(
            "notes.json",
            json.dumps([_serialize_note(n) for n in notes], indent=2, ensure_ascii=False),
        )
        zf.writestr(
            "listening_progress.json",
            json.dumps(
                [_serialize_listening_progress(lp) for lp in listening],
                indent=2,
                ensure_ascii=False,
            ),
        )
        zf.writestr(
            "reading_history.json",
            json.dumps([_serialize_history_event(ev) for ev in history], indent=2, ensure_ascii=False),
        )
        zf.writestr("subscriptions.opml", build_opml_xml(user))

        if include_markdown:
            used_names: set[str] = set()
            for idx, item in enumerate(items, start=1):
                base = _slugify(item.article.title, f"article-{idx}")
                name = base
                counter = 2
                while name in used_names:
                    name = f"{base}-{counter}"
                    counter += 1
                used_names.add(name)
                md = _build_item_markdown(
                    item,
                    hl_by_item.get(item.id, []),
                    notes_by_item.get(item.id, []),
                )
                zf.writestr(f"markdown/{name}.md", md)

    zip_bytes = buf.getvalue()
    checksum = hashlib.sha256(zip_bytes).hexdigest()
    r2_key = f"exports/{user.id}/{job.id}.zip"
    export_archive_store.put_bytes(r2_key, zip_bytes, content_type="application/zip")

    now = timezone.now()
    job.status = ExportJob.Status.READY
    job.r2_object_key = r2_key
    job.file_size_bytes = len(zip_bytes)
    job.sha256_checksum = checksum
    job.completed_at = now
    job.expires_at = now + timedelta(hours=EXPORT_TTL_HOURS)
    job.save(
        update_fields=[
            "status",
            "r2_object_key",
            "file_size_bytes",
            "sha256_checksum",
            "completed_at",
            "expires_at",
        ]
    )
    return job, False


def serialize_export_job(job: ExportJob) -> dict[str, Any]:
    download_url: str | None = None
    if job.status == ExportJob.Status.READY and job.r2_object_key:
        download_url = export_archive_store.build_signed_download_url(job.r2_object_key)
    return {
        "id": job.id,
        "status": job.status,
        "format": job.format,
        "download_url": download_url,
        "file_size_bytes": job.file_size_bytes,
        "sha256_checksum": job.sha256_checksum,
        "expires_at": job.expires_at,
        "created_at": job.created_at,
        "completed_at": job.completed_at,
    }


class ErasureOperationallyUnavailable(RuntimeError):
    """No genuine issuer-backed erasure workflow is commissioned in this source pair."""


def initiate_and_execute_erasure(
    *,
    user: UserProfile,
    confirmation_phrase: str,
    recent_auth_token: str,
) -> NoReturn:
    """Keep the user entry point, without ever claiming an unverifiable erasure."""
    if confirmation_phrase != REQUIRED_CONFIRMATION_PHRASE:
        raise ValueError("Confirmation phrase must match 'DELETE MY ACCOUNT' exactly.")
    # A string-shaped step-up token is not verified issuer authority, and the
    # old receipt discarded the subject before it could prove no recreation.
    # Never touch PG, R2, Clerk, or issue a fake pending/completed receipt here.
    raise ErasureOperationallyUnavailable("Account erasure is currently unavailable.")


def get_erasure_status_by_token(
    *, job_id: UUID, receipt_token: str | None
) -> tuple[ErasureRequest, ErasureAuditReceipt | None] | None:
    if not receipt_token or re.fullmatch(r"[A-Za-z0-9_-]{43}", receipt_token) is None:
        return None
    erasure_req = ErasureRequest.objects.filter(id=job_id).first()
    if erasure_req is None:
        return None
    token_hash = hashlib.sha256(receipt_token.encode("utf-8")).hexdigest()
    if not secrets.compare_digest(token_hash, erasure_req.receipt_token_hash):
        return None
    receipt = ErasureAuditReceipt.objects.filter(erasure_request_id=erasure_req.id).first()
    return erasure_req, receipt

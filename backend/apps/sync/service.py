import hashlib
import io
import json
import logging
import os
import re
import secrets
import threading
import zipfile
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from itertools import batched
from typing import Any
from urllib.parse import quote
from uuid import UUID, uuid4
from xml.sax.saxutils import escape as xml_escape

from django.conf import settings
from django.db import IntegrityError, connection, transaction
from django.db.models import Max, Q
from django.db.models.functions import Lower
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.metadata_policy import discover_owner_paywall_held
from apps.discovery.models import CatalogItem
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.markdown_content import CONTENT_FORMAT_MARKDOWN_V1
from apps.extraction.models import ImportJob, TranscriptDocument
from apps.ingestion.models import FeedSubscription
from apps.library.import_processing import delete_library_item_records
from apps.library.models import CanonicalArticle, ContentMigrationLedger, LibraryItem
from apps.library.reading import ProgressConflict, apply_reading_change, completion_fields
from apps.library.storage import (
    TenantIsolationError,
    article_content_repo,
    article_deletions_on_commit,
    assert_can_read_article,
    content_store,
    effective_article_metadata,
    is_failed_fetch,
)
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
from apps.translation.models import (
    TranslationArtifact,
    TranslationJob,
    TranslationQuotaLedger,
    TranslationSegment,
    UserLanguagePreference,
)

TOMBSTONE_RETENTION_DAYS = 30
EXPORT_TTL_HOURS = 24
REQUIRED_CONFIRMATION_PHRASE = "DELETE MY ACCOUNT"
CLERK_API_BASE_URL = "https://api.clerk.com"

logger = logging.getLogger(__name__)


class ClerkErasureUnavailableError(RuntimeError):
    """Raised when Clerk identity deletion is not configured (fail closed -> HTTP 503)."""


class ClerkDeletionFailedError(RuntimeError):
    """Raised when Clerk rejects or fails user deletion (fail closed, no fabricated receipt)."""

    def __init__(self, message: str, *, status_code: int | None = None) -> None:
        super().__init__(message)
        self.status_code = status_code


class ExportArchiveStore:
    """Binary Cloudflare R2 store for portability ZIPs with in-memory fallback for tests."""

    def __init__(self) -> None:
        self._memory: dict[str, bytes] = {}
        self._client_lock = threading.Lock()
        self._cached_client: Any = None
        self._cached_client_key: tuple[str, str, str] | None = None

    def _r2_enabled(self) -> bool:
        return bool(
            settings.CLOUDFLARE_R2_ENDPOINT
            and settings.CLOUDFLARE_R2_ACCESS_KEY_ID
            and settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY
        )

    def _client(self) -> Any:
        key = (
            str(settings.CLOUDFLARE_R2_ENDPOINT or ""),
            str(settings.CLOUDFLARE_R2_ACCESS_KEY_ID or ""),
            str(settings.CLOUDFLARE_R2_SECRET_ACCESS_KEY or ""),
        )
        if self._cached_client is not None and self._cached_client_key == key:
            return self._cached_client
        with self._client_lock:
            if self._cached_client is not None and self._cached_client_key == key:
                return self._cached_client
            import boto3
            from botocore.config import Config

            self._cached_client = boto3.client(
                "s3",
                endpoint_url=key[0],
                aws_access_key_id=key[1],
                aws_secret_access_key=key[2],
                region_name="auto",
                config=Config(
                    connect_timeout=5,
                    read_timeout=60,
                    max_pool_connections=16,
                ),
            )
            self._cached_client_key = key
            return self._cached_client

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
            from botocore.exceptions import ClientError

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
            deleted = 0
            for chunk in batched(keys, 1000):
                response = client.delete_objects(
                    Bucket=settings.CLOUDFLARE_R2_BUCKET,
                    Delete={"Objects": [{"Key": key} for key in chunk], "Quiet": True},
                )
                if response and response.get("Errors"):
                    raise RuntimeError("R2 could not delete all export archive objects.")
                deleted += len(chunk)
            return deleted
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


def _serialize_highlight(h: Highlight) -> dict[str, Any]:
    return {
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


def _serialize_note(n: Note) -> dict[str, Any]:
    return {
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
        "saved_via": item.client_saved_via,
        "import_status": item.import_status,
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


@dataclass
class _PushBatchContext:
    """Pre-fetched entities and staged writes for a single atomic push_sync_mutations batch."""

    library_items: dict[UUID, LibraryItem] = field(default_factory=dict)
    highlights: dict[UUID, Highlight] = field(default_factory=dict)
    notes: dict[UUID, Note] = field(default_factory=dict)
    listening: dict[UUID, ListeningProgress] = field(default_factory=dict)
    new_highlights: list[Highlight] = field(default_factory=list)
    new_highlight_ids: set[UUID] = field(default_factory=set)
    dirty_highlights: dict[UUID, Highlight] = field(default_factory=dict)
    new_notes: list[Note] = field(default_factory=list)
    new_note_ids: set[UUID] = field(default_factory=set)
    dirty_notes: dict[UUID, Note] = field(default_factory=dict)
    new_listening: list[ListeningProgress] = field(default_factory=list)
    new_listening_ids: set[UUID] = field(default_factory=set)
    dirty_listening: dict[UUID, ListeningProgress] = field(default_factory=dict)
    dirty_library_items: dict[UUID, tuple[LibraryItem, set[str]]] = field(default_factory=dict)


def _try_uuid(raw: Any) -> UUID | None:
    if isinstance(raw, UUID):
        return raw
    if not raw:
        return None
    try:
        return UUID(str(raw))
    except (ValueError, TypeError, AttributeError):
        return None


def _flush_push_batch_entities(ctx: _PushBatchContext) -> None:
    """Flush staged entity creates/updates in FK-safe order with bulk SQL statements."""
    if ctx.dirty_library_items:
        items_to_update: list[LibraryItem] = []
        update_field_set: set[str] = set()
        for item, fields in ctx.dirty_library_items.values():
            items_to_update.append(item)
            update_field_set.update(fields)
        if items_to_update and update_field_set:
            LibraryItem.objects.bulk_update(
                items_to_update, sorted(update_field_set), batch_size=500
            )
        ctx.dirty_library_items.clear()

    if ctx.new_highlights:
        Highlight.objects.bulk_create(ctx.new_highlights, batch_size=500)
        ctx.new_highlights.clear()
        ctx.new_highlight_ids.clear()

    if ctx.dirty_highlights:
        Highlight.objects.bulk_update(
            list(ctx.dirty_highlights.values()),
            ["color", "quoted_text", "start_offset", "end_offset", "deleted_at", "version", "updated_at"],
            batch_size=500,
        )
        ctx.dirty_highlights.clear()

    if ctx.new_notes:
        Note.objects.bulk_create(ctx.new_notes, batch_size=500)
        ctx.new_notes.clear()
        ctx.new_note_ids.clear()

    if ctx.dirty_notes:
        Note.objects.bulk_update(
            list(ctx.dirty_notes.values()),
            [
                "body",
                "deleted_at",
                "locator_id",
                "has_conflict",
                "conflict_merged_at",
                "version",
                "updated_at",
            ],
            batch_size=500,
        )
        ctx.dirty_notes.clear()

    if ctx.new_listening:
        ListeningProgress.objects.bulk_create(ctx.new_listening, batch_size=500)
        ctx.new_listening.clear()
        ctx.new_listening_ids.clear()

    if ctx.dirty_listening:
        ListeningProgress.objects.bulk_update(
            list(ctx.dirty_listening.values()),
            [
                "audio_position_ms",
                "locator_id",
                "audio_language",
                "playback_rate",
                "is_explicit_seek",
                "version",
                "updated_at",
            ],
            batch_size=500,
        )
        ctx.dirty_listening.clear()


def _apply_highlight_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    operation: str,
    base_version: int | None,
    payload: dict[str, Any],
    batch_ctx: _PushBatchContext | None = None,
) -> tuple[str, int, dict[str, Any], str | None]:
    existing = (
        batch_ctx.highlights.get(entity_id)
        if batch_ctx is not None
        else Highlight.objects.filter(id=entity_id, user=user).first()
    )
    now = timezone.now()
    if operation == SyncChangeLog.Operation.DELETE:
        if existing is None:
            return "rejected", 0, {}, "highlight_not_found"
        if base_version is not None and base_version < existing.version:
            # Never discard a newer highlight edit on stale delete.
            existing.deleted_at = None
            existing.version += 1
            existing.updated_at = now
            if batch_ctx is not None:
                if existing.id not in batch_ctx.new_highlight_ids:
                    batch_ctx.dirty_highlights[existing.id] = existing
            else:
                existing.save(update_fields=["deleted_at", "version", "updated_at"])
            return "conflict_merged", existing.version, _serialize_highlight(existing), None
        existing.deleted_at = now
        existing.version += 1
        existing.updated_at = now
        if batch_ctx is not None:
            if existing.id not in batch_ctx.new_highlight_ids:
                batch_ctx.dirty_highlights[existing.id] = existing
        else:
            existing.save(update_fields=["deleted_at", "version", "updated_at"])
        return "applied", existing.version, _serialize_highlight(existing), None

    # Upsert: additive by client UUID; overlapping ranges coexist.
    if existing is not None:
        status = "applied"
        if base_version is not None and base_version < existing.version:
            # Concurrent edit on the same highlight: preserve quoted_text & offsets,
            # apply non-destructive metadata update (color), and clear any tombstone.
            if payload.get("color"):
                existing.color = str(payload["color"])
            existing.deleted_at = None
            existing.version += 1
            existing.updated_at = now
            if batch_ctx is not None:
                if existing.id not in batch_ctx.new_highlight_ids:
                    batch_ctx.dirty_highlights[existing.id] = existing
            else:
                existing.save(update_fields=["color", "deleted_at", "version", "updated_at"])
            status = "conflict_merged"
        else:
            if payload.get("color"):
                existing.color = str(payload["color"])
            if payload.get("quoted_text"):
                existing.quoted_text = str(payload["quoted_text"])
            if "start_offset" in payload and "end_offset" in payload:
                start = int(payload["start_offset"])
                end = int(payload["end_offset"])
                if end > start >= 0:
                    existing.start_offset = start
                    existing.end_offset = end
            existing.deleted_at = None
            existing.version += 1
            existing.updated_at = now
            if batch_ctx is not None:
                if existing.id not in batch_ctx.new_highlight_ids:
                    batch_ctx.dirty_highlights[existing.id] = existing
            else:
                existing.save(
                    update_fields=[
                        "color",
                        "quoted_text",
                        "start_offset",
                        "end_offset",
                        "deleted_at",
                        "version",
                        "updated_at",
                    ]
                )
        return status, existing.version, _serialize_highlight(existing), None

    library_item_id = payload.get("library_item_id")
    if not library_item_id:
        return "rejected", 0, {}, "missing_library_item_id"
    item_uuid = _try_uuid(library_item_id)
    if item_uuid is None:
        return "rejected", 0, {}, "library_item_not_found"
    item = (
        batch_ctx.library_items.get(item_uuid)
        if batch_ctx is not None
        else LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(id=item_uuid, user=user)
        .first()
    )
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    start_offset = int(payload.get("start_offset", 0))
    end_offset = int(payload.get("end_offset", 0))
    if start_offset < 0 or end_offset <= start_offset:
        return "rejected", 0, {}, "invalid_highlight_offsets"

    if batch_ctx is not None:
        highlight = Highlight(
            id=entity_id,
            user=user,
            library_item=item,
            article=item.article,
            locator_id=str(payload.get("locator_id", "")),
            start_offset=start_offset,
            end_offset=end_offset,
            quoted_text=str(payload.get("quoted_text", "")),
            color=str(payload.get("color", Highlight.Color.YELLOW)),
            version=1,
            created_at=now,
            updated_at=now,
        )
        batch_ctx.highlights[entity_id] = highlight
        batch_ctx.new_highlights.append(highlight)
        batch_ctx.new_highlight_ids.add(entity_id)
    else:
        highlight = Highlight.objects.create(
            id=entity_id,
            user=user,
            library_item=item,
            article=item.article,
            locator_id=str(payload.get("locator_id", "")),
            start_offset=start_offset,
            end_offset=end_offset,
            quoted_text=str(payload.get("quoted_text", "")),
            color=str(payload.get("color", Highlight.Color.YELLOW)),
            version=1,
        )
    return "applied", highlight.version, _serialize_highlight(highlight), None


def _apply_note_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    operation: str,
    base_version: int | None,
    payload: dict[str, Any],
    device_label: str,
    batch_ctx: _PushBatchContext | None = None,
) -> tuple[str, int, dict[str, Any], str | None]:
    existing = (
        batch_ctx.notes.get(entity_id)
        if batch_ctx is not None
        else Note.objects.filter(id=entity_id, user=user).first()
    )
    now = timezone.now()
    if operation == SyncChangeLog.Operation.DELETE:
        if existing is None:
            return "rejected", 0, {}, "note_not_found"
        if base_version is not None and base_version < existing.version:
            # Never discard a newer concurrent note edit on stale delete.
            existing.deleted_at = None
            existing.has_conflict = True
            existing.conflict_merged_at = now
            existing.version += 1
            existing.updated_at = now
            if batch_ctx is not None:
                if existing.id not in batch_ctx.new_note_ids:
                    batch_ctx.dirty_notes[existing.id] = existing
            else:
                existing.save(
                    update_fields=[
                        "deleted_at",
                        "has_conflict",
                        "conflict_merged_at",
                        "version",
                        "updated_at",
                    ]
                )
            return "conflict_merged", existing.version, _serialize_note(existing), None
        existing.deleted_at = now
        existing.version += 1
        existing.updated_at = now
        if batch_ctx is not None:
            if existing.id not in batch_ctx.new_note_ids:
                batch_ctx.dirty_notes[existing.id] = existing
        else:
            existing.save(update_fields=["deleted_at", "version", "updated_at"])
        return "applied", existing.version, _serialize_note(existing), None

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
            existing.conflict_merged_at = now
            existing.deleted_at = None
            existing.version += 1
            existing.updated_at = now
            if batch_ctx is not None:
                if existing.id not in batch_ctx.new_note_ids:
                    batch_ctx.dirty_notes[existing.id] = existing
            else:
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
            return "conflict_merged", existing.version, _serialize_note(existing), None

        existing.body = incoming_body
        existing.deleted_at = None
        if "locator_id" in payload:
            existing.locator_id = payload.get("locator_id")
        existing.version += 1
        existing.updated_at = now
        if batch_ctx is not None:
            if existing.id not in batch_ctx.new_note_ids:
                batch_ctx.dirty_notes[existing.id] = existing
        else:
            existing.save(update_fields=["body", "deleted_at", "locator_id", "version", "updated_at"])
        return "applied", existing.version, _serialize_note(existing), None

    library_item_id = payload.get("library_item_id")
    if not library_item_id:
        return "rejected", 0, {}, "missing_library_item_id"
    item_uuid = _try_uuid(library_item_id)
    if item_uuid is None:
        return "rejected", 0, {}, "library_item_not_found"
    item = (
        batch_ctx.library_items.get(item_uuid)
        if batch_ctx is not None
        else LibraryItem.objects.filter(id=item_uuid, user=user).first()
    )
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    highlight_obj: Highlight | None = None
    highlight_id = payload.get("highlight_id")
    if highlight_id:
        hl_uuid = _try_uuid(highlight_id)
        if hl_uuid is not None:
            highlight_obj = (
                batch_ctx.highlights.get(hl_uuid)
                if batch_ctx is not None
                else Highlight.objects.filter(id=hl_uuid, user=user).first()
            )

    if batch_ctx is not None:
        note = Note(
            id=entity_id,
            user=user,
            library_item=item,
            highlight=highlight_obj,
            locator_id=payload.get("locator_id")
            or (highlight_obj.locator_id if highlight_obj else None),
            body=incoming_body,
            version=1,
            created_at=now,
            updated_at=now,
        )
        batch_ctx.notes[entity_id] = note
        batch_ctx.new_notes.append(note)
        batch_ctx.new_note_ids.add(entity_id)
    else:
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
    return "applied", note.version, _serialize_note(note), None


_PRIVATE_PURGE = "_retired_private_artifacts"


def _client_change_payload(snapshot: dict[str, Any]) -> dict[str, Any]:
    """Deletion recovery is server-only. Never put object keys on the sync wire."""
    if _PRIVATE_PURGE not in snapshot:
        return snapshot
    return {key: value for key, value in snapshot.items() if key != _PRIVATE_PURGE}


def delete_item_and_orphan_private_article(
    item: LibraryItem, user: UserProfile, *, pending: ExitStack | None = None,
) -> None:
    """Direct deletes record the same owner-scoped tombstone as a sync delete."""
    lock_change_stream(user)
    item_id, article_id = item.pk, item.article_id
    related = delete_library_item_records(item, user, pending=pending)
    if related is not None:
        SyncChangeLog.objects.create(
            user=user, entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM, entity_id=item_id,
            operation=SyncChangeLog.Operation.DELETE, origin_device_id="server:library", mutation_id=uuid4(),
            payload_json={"id": str(item_id), "article_id": str(article_id), _PRIVATE_PURGE: related},
        )


def retry_private_deletion(user: UserProfile, item_id: UUID, *, pending: ExitStack | None = None) -> bool:
    """Only a committed orphan deletion authorizes a retry. Ignore caller-supplied article IDs and keys."""
    proof = SyncChangeLog.objects.filter(
        user=user, entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM, entity_id=item_id,
        operation=SyncChangeLog.Operation.DELETE, payload_json__has_key=_PRIVATE_PURGE,
    ).order_by("-seq").values_list("payload_json", flat=True).first()
    if not proof or proof.get("id") != str(item_id):
        return False
    article_id = UUID(proof["article_id"])
    if CanonicalArticle.objects.filter(pk=article_id).exists() or LibraryItem.objects.filter(pk=item_id).exists():
        return False
    article_content_repo.delete_private_objects(article_id, user.pk, proof[_PRIVATE_PURGE], pending=pending)
    return True


def _apply_library_item_mutation(
    *,
    pending: ExitStack,
    client_ts: datetime | None,
    user: UserProfile,
    entity_id: UUID,
    operation: str,
    base_version: int | None,
    payload: dict[str, Any],
    device_label: str,
    batch_ctx: _PushBatchContext | None = None,
) -> tuple[str, int, dict[str, Any], str | None]:
    if "approved_article_version" in payload:
        return "rejected", 0, {}, "server_owned_article_correction"
    if batch_ctx is not None:
        item = batch_ctx.library_items.get(entity_id)
    else:
        items = LibraryItem.objects.filter(id=entity_id, user=user)
        item = (
            items.select_related("article").defer("article__content_json")
            if operation == SyncChangeLog.Operation.DELETE
            else items.select_for_update()
        ).first()
    if item is None:
        if operation == SyncChangeLog.Operation.DELETE and retry_private_deletion(user, entity_id, pending=pending):
            return "applied", 1, {"id": str(entity_id)}, None
        return "rejected", 0, {}, "library_item_not_found"

    if operation == SyncChangeLog.Operation.DELETE:
        if batch_ctx is not None:
            _flush_push_batch_entities(batch_ctx)
        snapshot = _serialize_library_item_sync(item)
        related = delete_library_item_records(item, user, pending=pending)
        if batch_ctx is not None:
            batch_ctx.library_items.pop(entity_id, None)
            for hl_id in [k for k, v in batch_ctx.highlights.items() if v.library_item_id == entity_id]:
                batch_ctx.highlights.pop(hl_id, None)
            for note_id in [k for k, v in batch_ctx.notes.items() if v.library_item_id == entity_id]:
                batch_ctx.notes.pop(note_id, None)
            batch_ctx.listening.pop(entity_id, None)
        if related is not None:
            snapshot[_PRIVATE_PURGE] = related
        return "applied", 1, snapshot, None

    # Validate & apply reading progress FIRST so a rejected ProgressConflict can NEVER
    # leave partially mutated non-progress fields on a shared batch_ctx LibraryItem instance.
    try:
        reading_fields = apply_reading_change(item, payload, client_ts=client_ts, sync=True)
    except ProgressConflict as exc:
        return "rejected", 0, {}, str(exc)

    status = "applied"
    update_fields: list[str] = list(reading_fields)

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
        incoming_note = str(payload["note"])
        if (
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

    if update_fields:
        if batch_ctx is not None:
            existing_entry = batch_ctx.dirty_library_items.get(item.id)
            field_set = existing_entry[1] if existing_entry is not None else set()
            field_set.update(update_fields)
            batch_ctx.dirty_library_items[item.id] = (item, field_set)
        else:
            item.save(update_fields=list(dict.fromkeys(update_fields)))

    version = (base_version or 0) + 1
    return status, version, _serialize_library_item_sync(item), None


def _apply_reading_progress_mutation(
    *,
    user: UserProfile,
    entity_id: UUID,
    payload: dict[str, Any],
    client_ts: datetime | None,
    batch_ctx: _PushBatchContext | None = None,
) -> tuple[str, int, dict[str, Any], str | None]:
    library_item_id = _try_uuid(payload.get("library_item_id") or entity_id)
    if library_item_id is None:
        return "rejected", 0, {}, "library_item_not_found"
    item = (
        batch_ctx.library_items.get(library_item_id)
        if batch_ctx is not None
        else LibraryItem.objects.select_for_update().filter(id=library_item_id, user=user).first()
    )
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    try:
        fields = apply_reading_change(item, payload, client_ts=client_ts, sync=True)
    except ProgressConflict as exc:
        return "rejected", 0, {}, str(exc)
    if not fields:
        return "rejected", 0, {}, "missing_progress"
    if batch_ctx is not None:
        existing_entry = batch_ctx.dirty_library_items.get(item.id)
        field_set = existing_entry[1] if existing_entry is not None else set()
        field_set.update(fields)
        batch_ctx.dirty_library_items[item.id] = (item, field_set)
    else:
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
    batch_ctx: _PushBatchContext | None = None,
) -> tuple[str, int, dict[str, Any], str | None]:
    library_item_id = _try_uuid(payload.get("library_item_id") or entity_id)
    if library_item_id is None:
        return "rejected", 0, {}, "library_item_not_found"
    item = (
        batch_ctx.library_items.get(library_item_id)
        if batch_ctx is not None
        else LibraryItem.objects.filter(id=library_item_id, user=user).first()
    )
    if item is None:
        return "rejected", 0, {}, "library_item_not_found"

    pos_ms = max(0, int(payload.get("audio_position_ms", 0)))
    is_explicit_seek = bool(payload.get("is_explicit_seek", False))
    locator_id = str(payload.get("locator_id", ""))
    audio_lang = str(payload.get("audio_language", "en"))
    playback_rate = float(payload.get("playback_rate", 1.0))

    existing = (
        batch_ctx.listening.get(item.id)
        if batch_ctx is not None
        else ListeningProgress.objects.filter(user=user, library_item=item).first()
    )
    now = timezone.now()
    if existing is None:
        if batch_ctx is not None:
            lp = ListeningProgress(
                id=entity_id,
                user=user,
                library_item=item,
                locator_id=locator_id,
                audio_language=audio_lang,
                audio_position_ms=pos_ms,
                playback_rate=playback_rate,
                is_explicit_seek=is_explicit_seek,
                version=1,
                updated_at=now,
            )
            batch_ctx.listening[item.id] = lp
            batch_ctx.new_listening.append(lp)
            batch_ctx.new_listening_ids.add(entity_id)
        else:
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
        existing.updated_at = now
        if batch_ctx is not None:
            if existing.id not in batch_ctx.new_listening_ids:
                batch_ctx.dirty_listening[existing.id] = existing
        else:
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


def append_published_session(
    *, user: UserProfile, article: CanonicalArticle, session_id: UUID, occurred_at: datetime, duration: int,
    completed: bool,
) -> bool:
    """Private receipt for an unsaved, currently proven public article, never a Queue write."""
    result = _insert_verified_history(
        user=user, article=article, item=None, session_id=session_id, occurred_at=occurred_at, duration=duration,
        completed=completed,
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
    batch_ctx: _PushBatchContext | None = None,
) -> tuple[str, int, dict[str, Any], str | None]:
    library_item_id = payload.get("library_item_id")
    if not library_item_id:
        return "rejected", 0, {}, "missing_library_item_id"
    try:
        library_item_id = UUID(str(library_item_id))
    except ValueError:
        return "rejected", 0, {}, "library_item_not_found"
    item = (
        batch_ctx.library_items.get(library_item_id)
        if batch_ctx is not None
        else LibraryItem.objects.select_for_update()
        .select_related("article")
        .defer("article__content_json")
        .filter(id=library_item_id, user=user)
        .first()
    )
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


ARTICLE_CORRECTION_ORIGIN = "server:article-correction"
_RESERVED_SERVER_ORIGIN = "server:"


def public_correction_article_allowed(article: CanonicalArticle) -> bool:
    """Stored public edition authority, not an origin or publisher check."""
    return (
        article.source_type == CanonicalArticle.SourceType.WEB
        and article.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC
        and article.owner_user_id is None
        and article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
        and not evaluate_extraction_policy(article.canonical_url).is_blocklisted
        and not discover_owner_paywall_held(article.canonical_url)
        and not discover_owner_paywall_held(article.source_domain)
        and not CatalogItem.objects.filter(article_id=article.pk).filter(
            Q(rights_state__in=(CatalogItem.RightsState.WITHDRAWN, CatalogItem.RightsState.ACCESS_RESTRICTED))
            | Q(source__is_withdrawn=True)
        ).exists()
    )


def public_correction_holder(item: LibraryItem) -> bool:
    """Exclude private/authorized and local-file captures from correction delivery."""
    return item.saved_via not in (
        LibraryItem.SavedVia.AUTHORIZED_WEB, LibraryItem.SavedVia.FILE_IMPORT,
        LibraryItem.SavedVia.NEWSLETTER_FORWARDING,
    )


def append_library_item_change(
    item: LibraryItem,
    *,
    operation: str = SyncChangeLog.Operation.UPSERT,
    origin_device_id: str = "server:extension",
    approved_article_version: int | None = None,
) -> SyncChangeLog:
    """Append a library_item change log entry inside the caller's locked atomic transaction."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Library item sync delta requires an atomic transaction")
    payload = _serialize_library_item_sync(item)
    if approved_article_version is not None:
        if (
            origin_device_id != ARTICLE_CORRECTION_ORIGIN
            or operation != SyncChangeLog.Operation.UPSERT
            or approved_article_version < 2
            or item.article.content_version != approved_article_version
            or not public_correction_holder(item)
        ):
            raise ValueError("Invalid server correction hint")
        payload["approved_article_version"] = approved_article_version
    elif origin_device_id == ARTICLE_CORRECTION_ORIGIN:
        raise ValueError("Server correction requires an approved article version")
    return SyncChangeLog.objects.create(
        user_id=item.user_id,
        entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
        entity_id=item.pk,
        operation=operation,
        payload_json=payload,
        origin_device_id=origin_device_id,
        mutation_id=uuid4(),
    )


def append_highlight_change(
    highlight: Any,
    *,
    operation: str = SyncChangeLog.Operation.UPSERT,
    origin_device_id: str = "server:annotations",
) -> SyncChangeLog:
    """Append an audio.Highlight change log entry inside the caller's locked atomic transaction."""
    if not transaction.get_connection().in_atomic_block:
        raise RuntimeError("Highlight sync delta requires an atomic transaction")
    payload = {
        "id": str(highlight.id),
        "library_item_id": str(highlight.library_item_id),
        "article_id": str(highlight.article_id),
        "content_version": int(getattr(highlight, "content_version", 1)),
        "kind": str(getattr(highlight, "kind", "highlight")),
        "locator_id": str(getattr(highlight, "start_locator_id", "")),
        "start_locator_id": str(getattr(highlight, "start_locator_id", "")),
        "end_locator_id": str(getattr(highlight, "end_locator_id", "")),
        "start_offset": int(getattr(highlight, "start_offset", 0)),
        "end_offset": int(getattr(highlight, "end_offset", 0)),
        "quoted_text": str(getattr(highlight, "quoted_text", "") or ""),
        "prefix_context": str(getattr(highlight, "prefix_context", "") or ""),
        "suffix_context": str(getattr(highlight, "suffix_context", "") or ""),
        "note_body": str(getattr(highlight, "note_body", "") or ""),
        "color": str(getattr(highlight, "color", "yellow")),
        "view_language": str(getattr(highlight, "view_language", "en")),
        "view_mode": str(getattr(highlight, "view_mode", "original")),
        "track": str(getattr(highlight, "track", "original")),
        "presentation_style": str(getattr(highlight, "presentation_style", "highlight")),
        "source_context": str(getattr(highlight, "source_context", "reader")),
        "web_selector": dict(getattr(highlight, "web_selector_json", None) or {}),
        "created_at": highlight.created_at.isoformat() if highlight.created_at else None,
        "updated_at": highlight.updated_at.isoformat() if highlight.updated_at else None,
        "deleted_at": highlight.deleted_at.isoformat() if highlight.deleted_at else None,
    }
    return SyncChangeLog.objects.create(
        user_id=highlight.user_id,
        entity_type=SyncChangeLog.EntityType.HIGHLIGHT,
        entity_id=highlight.pk,
        operation=operation,
        payload_json=payload,
        origin_device_id=origin_device_id,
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
    if device_id.startswith(_RESERVED_SERVER_ORIGIN):
        return {"server_cursor": get_current_server_cursor(user), "results": [
            {"mutation_id": UUID(str(mut["mutation_id"])), "status": "rejected",
             "server_seq": None, "entity_version": None, "merged_payload": None,
             "error_code": "reserved_server_origin"}
            for mut in mutations
        ]}

    parsed_mutations = [
        {
            "mutation_id": UUID(str(mut["mutation_id"])),
            "entity_type": str(mut["entity_type"]),
            "entity_id": UUID(str(mut["entity_id"])),
            "operation": str(mut["operation"]),
            "base_version": mut.get("base_version"),
            "payload": dict(mut.get("payload") or {}),
            "client_ts": mut.get("client_ts"),
        }
        for mut in mutations
    ]

    with transaction.atomic(), article_deletions_on_commit() as pending:
        lock_change_stream(user)
        cursor_obj, _ = SyncCursor.objects.update_or_create(
            user=user,
            device_id=device_id,
            defaults={
                "platform": platform,
                "device_name": device_name,
                "app_version": app_version,
            },
        )

        # Bulk pre-fetch existing SyncChangeLog entries for idempotency checks.
        all_mutation_ids = [m["mutation_id"] for m in parsed_mutations]
        existing_logs: dict[UUID, SyncChangeLog] = (
            {
                log.mutation_id: log
                for log in SyncChangeLog.objects.filter(user=user, mutation_id__in=all_mutation_ids)
            }
            if all_mutation_ids
            else {}
        )

        # Collect entity IDs referenced by non-duplicate mutations for bulk pre-fetching.
        library_item_ids: set[UUID] = set()
        highlight_ids: set[UUID] = set()
        note_ids: set[UUID] = set()
        listening_item_ids: set[UUID] = set()
        lock_library_items = False

        for m in parsed_mutations:
            if m["mutation_id"] in existing_logs:
                continue
            et = m["entity_type"]
            eid = m["entity_id"]
            pl = m["payload"]
            if et == SyncChangeLog.EntityType.HIGHLIGHT:
                highlight_ids.add(eid)
                li_id = _try_uuid(pl.get("library_item_id"))
                if li_id is not None:
                    library_item_ids.add(li_id)
            elif et == SyncChangeLog.EntityType.NOTE:
                note_ids.add(eid)
                li_id = _try_uuid(pl.get("library_item_id"))
                if li_id is not None:
                    library_item_ids.add(li_id)
                hl_id = _try_uuid(pl.get("highlight_id"))
                if hl_id is not None:
                    highlight_ids.add(hl_id)
            elif et == SyncChangeLog.EntityType.LIBRARY_ITEM:
                library_item_ids.add(eid)
                if m["operation"] != SyncChangeLog.Operation.DELETE:
                    lock_library_items = True
            elif et == SyncChangeLog.EntityType.READING_PROGRESS:
                li_id = _try_uuid(pl.get("library_item_id") or eid)
                if li_id is not None:
                    library_item_ids.add(li_id)
                lock_library_items = True
            elif et == SyncChangeLog.EntityType.LISTENING_PROGRESS:
                li_id = _try_uuid(pl.get("library_item_id") or eid)
                if li_id is not None:
                    library_item_ids.add(li_id)
                    listening_item_ids.add(li_id)
            elif et == SyncChangeLog.EntityType.HISTORY_EVENT and m["operation"] == "upsert":
                li_id = _try_uuid(pl.get("library_item_id"))
                if li_id is not None:
                    library_item_ids.add(li_id)
                lock_library_items = True

        batch_ctx = _PushBatchContext()
        if library_item_ids:
            li_qs = (
                LibraryItem.objects.select_related("article")
                .defer("article__content_json")
                .filter(user=user, id__in=library_item_ids)
            )
            if lock_library_items:
                li_qs = li_qs.select_for_update(of=("self",))
            batch_ctx.library_items = {obj.id: obj for obj in li_qs}
        if highlight_ids:
            batch_ctx.highlights = {
                obj.id: obj for obj in Highlight.objects.filter(user=user, id__in=highlight_ids)
            }
        if note_ids:
            batch_ctx.notes = {
                obj.id: obj for obj in Note.objects.filter(user=user, id__in=note_ids)
            }
        if listening_item_ids:
            batch_ctx.listening = {
                obj.library_item_id: obj
                for obj in ListeningProgress.objects.filter(
                    user=user, library_item_id__in=listening_item_ids
                )
            }

        pending_logs: list[SyncChangeLog] = []
        pending_log_results: list[tuple[dict[str, Any], SyncChangeLog]] = []
        batch_logs_by_mut_id: dict[UUID, SyncChangeLog] = {}

        def _flush_pending_logs() -> None:
            if not pending_logs:
                return
            SyncChangeLog.objects.bulk_create(pending_logs, batch_size=500)
            for res_dict, log_obj in pending_log_results:
                res_dict["server_seq"] = log_obj.seq
            for log_obj in pending_logs:
                existing_logs[log_obj.mutation_id] = log_obj
            pending_logs.clear()
            pending_log_results.clear()
            batch_logs_by_mut_id.clear()

        for m in parsed_mutations:
            mutation_id = m["mutation_id"]
            entity_type = m["entity_type"]
            entity_id = m["entity_id"]
            operation = m["operation"]
            base_version = m["base_version"]
            payload = m["payload"]

            existing_log = existing_logs.get(mutation_id) or batch_logs_by_mut_id.get(mutation_id)
            if existing_log is not None:
                if (
                    entity_type == existing_log.entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM
                    and operation == existing_log.operation == SyncChangeLog.Operation.DELETE
                    and entity_id == existing_log.entity_id
                ):
                    if existing_log.seq is None:
                        _flush_pending_logs()
                    retry_private_deletion(user, entity_id, pending=pending)
                if _saved_observation_conflict(existing_log, entity_type, entity_id, operation, payload):
                    results.append({
                        "mutation_id": mutation_id, "status": "rejected",
                        "error_code": "read_session_intent_conflict", "merged_payload": None,
                        "server_seq": None, "entity_version": None,
                    })
                    continue
                dup_res = {
                    "mutation_id": mutation_id,
                    "status": "duplicate_ignored",
                    "server_seq": existing_log.seq,
                    "entity_version": existing_log.entity_version,
                    "merged_payload": _client_change_payload(existing_log.payload_json),
                    "error_code": None,
                }
                results.append(dup_res)
                if existing_log.seq is None:
                    pending_log_results.append((dup_res, existing_log))
                continue

            if entity_type == SyncChangeLog.EntityType.HIGHLIGHT:
                status, ver, snap, err = _apply_highlight_mutation(
                    user=user,
                    entity_id=entity_id,
                    operation=operation,
                    base_version=base_version,
                    payload=payload,
                    batch_ctx=batch_ctx,
                )
            elif entity_type == SyncChangeLog.EntityType.NOTE:
                status, ver, snap, err = _apply_note_mutation(
                    user=user,
                    entity_id=entity_id,
                    operation=operation,
                    base_version=base_version,
                    payload=payload,
                    device_label=device_label,
                    batch_ctx=batch_ctx,
                )
            elif entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM:
                if operation == SyncChangeLog.Operation.DELETE and entity_id not in batch_ctx.library_items:
                    _flush_pending_logs()
                status, ver, snap, err = _apply_library_item_mutation(
                    pending=pending,
                    client_ts=m["client_ts"],
                    user=user,
                    entity_id=entity_id,
                    operation=operation,
                    base_version=base_version,
                    payload=payload,
                    device_label=device_label,
                    batch_ctx=batch_ctx,
                )
            elif entity_type == SyncChangeLog.EntityType.READING_PROGRESS:
                status, ver, snap, err = _apply_reading_progress_mutation(
                    client_ts=m["client_ts"],
                    user=user,
                    entity_id=entity_id,
                    payload=payload,
                    batch_ctx=batch_ctx,
                )
            elif entity_type == SyncChangeLog.EntityType.LISTENING_PROGRESS:
                status, ver, snap, err = _apply_listening_progress_mutation(
                    user=user,
                    entity_id=entity_id,
                    payload=payload,
                    batch_ctx=batch_ctx,
                )
            elif entity_type == SyncChangeLog.EntityType.HISTORY_EVENT and operation == "upsert":
                status, ver, snap, err = _apply_history_event_mutation(
                    user=user,
                    entity_id=entity_id,
                    payload=payload,
                    batch_ctx=batch_ctx,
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

            log_entry = SyncChangeLog(
                user=user,
                entity_type=entity_type,
                entity_id=entity_id,
                operation=operation,
                entity_version=ver,
                payload_json=snap,
                origin_device_id=device_id,
                mutation_id=mutation_id,
            )
            pending_logs.append(log_entry)
            batch_logs_by_mut_id[mutation_id] = log_entry
            res_dict: dict[str, Any] = {
                "mutation_id": mutation_id,
                "status": status,
                "server_seq": None,
                "entity_version": ver,
                "merged_payload": _client_change_payload(snap) if (
                    status == "conflict_merged"
                    or (entity_type == SyncChangeLog.EntityType.READING_PROGRESS)
                    or (entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM and payload.get("read_action"))
                    or (entity_type == SyncChangeLog.EntityType.HISTORY_EVENT and snap.get("reading_evidence"))
                ) else None,
                "error_code": None,
            }
            results.append(res_dict)
            pending_log_results.append((res_dict, log_entry))

        _flush_push_batch_entities(batch_ctx)
        last_created_seq: int | None = None
        if pending_logs:
            last_entry = pending_logs[-1]
            _flush_pending_logs()
            last_created_seq = int(last_entry.seq)

        server_cursor = (
            last_created_seq if last_created_seq is not None else get_current_server_cursor(user)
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
    article_corrections: bool = False,
) -> dict[str, Any]:
    """Pull monotonic changes; upgraded readers may replay retained correction hints."""
    min_valid = compute_min_valid_cursor(user)
    if not article_corrections and cursor > 0 and min_valid > 0 and cursor < min_valid:
        return {
            "resync_required": True,
            "min_valid_cursor": min_valid,
            "next_cursor": cursor,
            "has_more": False,
            "changes": [],
        }

    stream = SyncChangeLog.objects.filter(user=user, seq__gt=cursor)
    if article_corrections and cursor < min_valid:
        # Only the server-identified correction hints can cross the normal expiry
        # boundary. No expired ordinary payload is replayed.
        stream = stream.filter(Q(seq__gt=min_valid) | Q(
            origin_device_id=ARTICLE_CORRECTION_ORIGIN,
            entity_type=SyncChangeLog.EntityType.LIBRARY_ITEM,
            operation=SyncChangeLog.Operation.UPSERT,
        ))
    rows = list(stream.order_by("seq")[: limit + 1])
    has_more = len(rows) > limit
    page = rows[:limit]
    next_cursor = page[-1].seq if page else cursor
    if article_corrections and not has_more:
        # All retained hints at or below the expiry floor have been scanned.
        next_cursor = max(next_cursor, min_valid)

    if not page:
        existing_cursor = (
            SyncCursor.objects.filter(user=user, device_id=device_id)
            .only("id", "last_synced_cursor")
            .first()
        )
        if existing_cursor is None or existing_cursor.last_synced_cursor < next_cursor:
            SyncCursor.objects.update_or_create(
                user=user,
                device_id=device_id,
                defaults={"last_synced_cursor": next_cursor},
            )
    else:
        SyncCursor.objects.update_or_create(
            user=user,
            device_id=device_id,
            defaults={"last_synced_cursor": next_cursor},
        )

    correction_rows = [row for row in page if row.origin_device_id == ARTICLE_CORRECTION_ORIGIN]
    holders = {
        item.pk: item for item in LibraryItem.objects.filter(
            user=user, pk__in=[row.entity_id for row in correction_rows],
            article__source_type=CanonicalArticle.SourceType.WEB,
            article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            article__owner_user_id__isnull=True,
            article__access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        ).select_related("article").defer("article__content_json")
    } if article_corrections and correction_rows else {}
    rights: dict[UUID, bool] = {}
    changes = []
    for row in page:
        payload = _client_change_payload(row.payload_json)
        if row.origin_device_id == ARTICLE_CORRECTION_ORIGIN:
            # An older consumer cannot install a correction safely. Preserve
            # its cursor/pagination contract but omit this server-only hint
            # entirely; triggering an ordinary metadata refresh could stamp
            # old body blocks with the new edition number.
            if not article_corrections:
                continue
            else:
                holder = holders.get(row.entity_id)
                version = payload.get("approved_article_version")
                if (
                    holder is None or not public_correction_holder(holder)
                    or payload.get("article_id") != str(holder.article_id)
                    or type(version) is not int or version < 2 or version > holder.article.content_version
                ):
                    continue
                if holder.article_id not in rights:
                    rights[holder.article_id] = public_correction_article_allowed(holder.article)
                if not rights[holder.article_id]:
                    continue
                payload = {"article_id": str(holder.article_id), "approved_article_version": version}
        changes.append({
            "seq": row.seq,
            "entity_type": row.entity_type,
            "entity_id": row.entity_id,
            "operation": row.operation,
            "entity_version": row.entity_version,
            "payload": payload,
            "origin_device_id": row.origin_device_id,
            "created_at": row.created_at,
        })
    return {
        "resync_required": False,
        "min_valid_cursor": min_valid,
        "next_cursor": next_cursor,
        "has_more": has_more,
        "changes": changes,
    }


class RecentHistoryChanged(Exception):
    """A private history continuation must restart at the current first page."""


def _failed_article_json_ids(articles: list[CanonicalArticle]) -> set[UUID]:
    candidates = [
        a.pk
        for a in articles
        if is_failed_fetch(a.access_state, a.fallback_reason)
        and not (a.r2_markdown_key or a.r2_content_key)
    ]
    if not candidates:
        return set()
    return set(
        CanonicalArticle.objects.filter(
            pk__in=candidates, content_json__isnull=False
        ).values_list("pk", flat=True)
    )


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
        ).select_related("verified_article").defer("verified_article__content_json").annotate(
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
    failed_json_ids = _failed_article_json_ids([event.verified_article for event in page])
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
            entry.update(
                library_item_id=str(saved_id),
                title=effective_article_metadata(article, json_ids=failed_json_ids).title,
            )
        elif published and published.url_hash == article.url_hash and published.canonical_url == article.canonical_url:
            # Metadata for a deliberate visit to the original publisher only.
            # No cached body, private title, article entitlement or implicit navigation.
            entry.update(
                title=effective_article_metadata(article, json_ids=failed_json_ids).title,
                canonical_url=published.canonical_url,
            )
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
        qs = LibraryItem.objects.filter(user=user).select_related("article").defer("article__content_json").order_by("saved_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        items = [_serialize_library_item_sync(r) for r in rows[:limit]]
    elif entity_type == "highlight":
        qs = Highlight.objects.filter(user=user, deleted_at__isnull=True).order_by(
            "created_at", "id"
        )
        rows = list(qs[offset : offset + limit + 1])
        items = [_serialize_highlight(r) for r in rows[:limit]]
    elif entity_type == "note":
        qs = Note.objects.filter(user=user, deleted_at__isnull=True).order_by("created_at", "id")
        rows = list(qs[offset : offset + limit + 1])
        items = [_serialize_note(r) for r in rows[:limit]]
    elif entity_type == "listening_progress":
        qs = ListeningProgress.objects.filter(user=user).order_by("updated_at", "id")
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


def _make_snippet(text: str, query_lower: str, radius: int = 60) -> str:
    idx = text.lower().find(query_lower)
    if idx < 0:
        return text[: radius * 2]
    start = max(0, idx - radius)
    end = min(len(text), idx + len(query_lower) + radius)
    prefix = "..." if start > 0 else ""
    suffix = "..." if end < len(text) else ""
    return f"{prefix}{text[start:end]}{suffix}"


def _search_r2_article_body_fast(
    *,
    visibility_zone: str,
    owner_user_id: UUID | None,
    access_state: str | None,
    fallback_reason: str | None,
    content_format: str | None,
    r2_markdown_key: str | None,
    r2_content_key: str | None,
    requesting_user_id: UUID,
    query_lower: str,
) -> tuple[str | None, str | None]:
    """Search R2 article body text directly without markdown-it-py AST parsing or DB access."""
    try:
        assert_can_read_article(
            visibility_zone=visibility_zone,
            owner_user_id=owner_user_id,
            requesting_user_id=requesting_user_id,
        )
    except TenantIsolationError:
        return None, None

    if access_state == "metadata_only" or is_failed_fetch(access_state, fallback_reason):
        return None, None

    prefer_markdown = bool(getattr(settings, "CONTENT_READ_PREFER_MARKDOWN", True))
    if prefer_markdown and content_format == CONTENT_FORMAT_MARKDOWN_V1 and r2_markdown_key:
        md_text = content_store.get_text(r2_markdown_key)
        if md_text is not None:
            if query_lower in md_text.lower():
                return md_text, None
            return None, None

    if r2_content_key:
        raw_payload = content_store.get_json(r2_content_key)
        if isinstance(raw_payload, dict):
            for blk in raw_payload.get("blocks", []):
                if not isinstance(blk, dict):
                    continue
                text = str(blk.get("plain_text", ""))
                if query_lower in text.lower():
                    return text, blk.get("locator_id")
            return None, None

    return None, None


def search_user_library(
    *,
    user: UserProfile,
    q: str,
    scope: str = "all",
    state: str | None = None,
    limit: int = 20,
    offset: int = 0,
) -> dict[str, Any]:
    """Strict tenant-scoped full-text search across user's Zone B + authorized Zone C content."""
    query_clean = q.strip()
    query_lower = query_clean.lower()
    if not query_clean:
        return {"query": q, "total": 0, "hits": []}

    hits: list[dict[str, Any]] = []
    matched_item_ids: set[UUID] = set()

    if scope in {"all", "highlights"}:
        hl_qs = (
            Highlight.objects.select_related("library_item__article")
            .defer("library_item__article__content_json")
            .filter(
                user=user,
                deleted_at__isnull=True,
                library_item__user=user,
                quoted_text__icontains=query_clean,
            )
        )
        if state:
            hl_qs = hl_qs.filter(library_item__state=state)
        hl_rows = list(hl_qs)
        hl_json_ids = _failed_article_json_ids([hl.library_item.article for hl in hl_rows])
        for hl in hl_rows:
            metadata = effective_article_metadata(hl.library_item.article, json_ids=hl_json_ids)
            authors = [
                a if isinstance(a, str) else str(a.get("name", ""))
                for a in (metadata.authors or [])
            ]
            hits.append(
                {
                    "hit_type": "highlight",
                    "library_item_id": hl.library_item_id,
                    "article_id": hl.article_id,
                    "locator_id": hl.locator_id,
                    "title": metadata.title,
                    "authors": authors,
                    "state": hl.library_item.state,
                    "snippet": _make_snippet(hl.quoted_text, query_lower),
                    "score": 8.0,
                }
            )

    if scope in {"all", "notes"}:
        note_qs = (
            Note.objects.select_related("library_item__article")
            .defer("library_item__article__content_json")
            .filter(
                user=user,
                deleted_at__isnull=True,
                library_item__user=user,
                body__icontains=query_clean,
            )
        )
        if state:
            note_qs = note_qs.filter(library_item__state=state)
        note_rows = list(note_qs)
        note_json_ids = _failed_article_json_ids([n.library_item.article for n in note_rows])
        for note in note_rows:
            metadata = effective_article_metadata(note.library_item.article, json_ids=note_json_ids)
            authors = [
                a if isinstance(a, str) else str(a.get("name", ""))
                for a in (metadata.authors or [])
            ]
            hits.append(
                {
                    "hit_type": "note",
                    "library_item_id": note.library_item_id,
                    "article_id": note.library_item.article_id,
                    "locator_id": note.locator_id,
                    "title": metadata.title,
                    "authors": authors,
                    "state": note.library_item.state,
                    "snippet": _make_snippet(note.body, query_lower),
                    "score": 7.5,
                }
            )

    if scope in {"all", "articles"}:
        item_base_qs = (
            LibraryItem.objects.select_related("article")
            .defer("article__content_json")
            .filter(user=user)
        )
        if state:
            item_base_qs = item_base_qs.filter(state=state)

        # Match titles in SQL first before touching any R2 objects.
        title_items = list(
            item_base_qs.filter(article__title__icontains=query_clean).order_by("article__title", "id")
        )
        title_json_ids = _failed_article_json_ids([it.article for it in title_items])
        for item in title_items:
            article = item.article
            try:
                assert_can_read_article(
                    visibility_zone=article.visibility_zone,
                    owner_user_id=article.owner_user_id,
                    requesting_user_id=user.id,
                )
            except TenantIsolationError:
                continue

            metadata = effective_article_metadata(article, json_ids=title_json_ids)
            if query_lower not in (metadata.title or "").lower():
                continue
            authors = [
                a if isinstance(a, str) else str(a.get("name", ""))
                for a in (metadata.authors or [])
            ]
            matched_item_ids.add(item.id)
            hits.append(
                {
                    "hit_type": "article",
                    "library_item_id": item.id,
                    "article_id": article.id,
                    "locator_id": None,
                    "title": metadata.title,
                    "authors": authors,
                    "state": item.state,
                    "snippet": _make_snippet(metadata.title, query_lower),
                    "score": 10.0,
                }
            )

        # Body hits have score 6.0 (strictly below title=10.0, highlight=8.0, note=7.5).
        # Scan a single unified candidate list ordered by the EXACT final sort key
        # (Lower("article__title"), "id"), stopping at offset + limit + 1 so:
        #   - every page slice is 100% deterministic, disjoint, and alphabetically ordered,
        #   - total > offset + len(hits) truthfully signals whether a next page exists, and
        #   - large libraries still early-exit without downloading hundreds of R2 articles.
        target_hits = offset + limit + 1
        remaining_needed = target_hits - len(hits)
        if remaining_needed > 0:
            candidate_qs = (
                item_base_qs.exclude(id__in=matched_item_ids)
                .exclude(
                    article__access_state__in=[
                        CanonicalArticle.AccessState.METADATA_ONLY,
                        CanonicalArticle.AccessState.FETCH_FAILED,
                    ]
                )
                .filter(
                    Q(article__visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC)
                    | Q(
                        article__visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                        article__owner_user=user,
                    )
                )
                .order_by(Lower("article__title"), "id")
            )
            candidates = list(candidate_qs)
            body_hits_found = 0
            if candidates:
                chunk_size = min(max(remaining_needed, 8), 16)
                with ThreadPoolExecutor(max_workers=min(8, len(candidates))) as pool:
                    for chunk in batched(candidates, chunk_size):
                        # Fetch any legacy PG-only content_json payloads for this chunk on the
                        # main thread (never share Django DB connections across worker threads).
                        pg_only_ids = [
                            it.article_id
                            for it in chunk
                            if not (it.article.r2_markdown_key or it.article.r2_content_key)
                        ]
                        pg_payloads: dict[UUID, Any] = (
                            dict(
                                CanonicalArticle.objects.filter(
                                    id__in=pg_only_ids, content_json__isnull=False
                                ).values_list("id", "content_json")
                            )
                            if pg_only_ids
                            else {}
                        )
                        pg_json_ids = set(pg_payloads.keys())

                        r2_positions: list[int] = []
                        r2_specs: list[tuple[Any, ...]] = []
                        for pos, it in enumerate(chunk):
                            if it.article.r2_markdown_key or it.article.r2_content_key:
                                r2_positions.append(pos)
                                r2_specs.append(
                                    (
                                        it.article.visibility_zone,
                                        it.article.owner_user_id,
                                        it.article.access_state,
                                        it.article.fallback_reason,
                                        it.article.content_format,
                                        it.article.r2_markdown_key,
                                        it.article.r2_content_key,
                                    )
                                )

                        chunk_matches: list[tuple[str | None, str | None]] = [
                            (None, None) for _ in chunk
                        ]
                        if r2_specs:
                            r2_results = list(
                                pool.map(
                                    lambda spec: _search_r2_article_body_fast(
                                        visibility_zone=spec[0],
                                        owner_user_id=spec[1],
                                        access_state=spec[2],
                                        fallback_reason=spec[3],
                                        content_format=spec[4],
                                        r2_markdown_key=spec[5],
                                        r2_content_key=spec[6],
                                        requesting_user_id=user.id,
                                        query_lower=query_lower,
                                    ),
                                    r2_specs,
                                )
                            )
                            for pos, match in zip(r2_positions, r2_results, strict=True):
                                chunk_matches[pos] = match

                        # Evaluate PG-only entries in this chunk on the main thread in exact order.
                        for pos, it in enumerate(chunk):
                            if it.article.r2_markdown_key or it.article.r2_content_key:
                                continue
                            article = it.article
                            try:
                                assert_can_read_article(
                                    visibility_zone=article.visibility_zone,
                                    owner_user_id=article.owner_user_id,
                                    requesting_user_id=user.id,
                                )
                            except TenantIsolationError:
                                continue
                            if is_failed_fetch(article.access_state, article.fallback_reason):
                                continue
                            raw_payload = pg_payloads.get(article.id)
                            if not isinstance(raw_payload, dict):
                                continue
                            for blk in raw_payload.get("blocks", []):
                                if not isinstance(blk, dict):
                                    continue
                                text = str(blk.get("plain_text", ""))
                                if query_lower in text.lower():
                                    chunk_matches[pos] = (text, blk.get("locator_id"))
                                    break

                        for item, (matched_text, locator_id) in zip(
                            chunk, chunk_matches, strict=True
                        ):
                            if matched_text is None:
                                continue
                            article = item.article
                            metadata = effective_article_metadata(
                                article,
                                json_ids=pg_json_ids if article.id in pg_json_ids else set(),
                            )
                            authors = [
                                a if isinstance(a, str) else str(a.get("name", ""))
                                for a in (metadata.authors or [])
                            ]
                            hits.append(
                                {
                                    "hit_type": "article",
                                    "library_item_id": item.id,
                                    "article_id": article.id,
                                    "locator_id": locator_id,
                                    "title": metadata.title,
                                    "authors": authors,
                                    "state": item.state,
                                    "snippet": _make_snippet(matched_text, query_lower),
                                    "score": 6.0,
                                }
                            )
                            body_hits_found += 1
                            if body_hits_found >= remaining_needed:
                                break
                        if body_hits_found >= remaining_needed:
                            break

    hits.sort(key=lambda h: (-h["score"], h["title"].lower(), str(h["library_item_id"])))
    total = len(hits)
    return {"query": q, "total": total, "hits": hits[offset : offset + limit]}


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
        "trial_expires_at": user.trial_expires_at,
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
    expected_environment = settings.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT.upper()
    if expected_environment not in {"SANDBOX", "PRODUCTION"} or event.get("environment") != expected_environment:
        # The same integration can deliver sandbox and production events. Do not even
        # resolve the account, consume an event ID or advance its clock for the wrong store.
        return {"status": "ignored_environment", "event_id": event_id}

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

        # This legacy table projects only the Pro entitlement; it must never promote
        # a Plus-only purchase to Pro, nor revoke Pro because an unrelated product expired.
        if "pro" not in (event.get("entitlement_ids") or []):
            return {"status": "ignored_entitlement", "event_id": event_id}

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

        prev_pro_active = bool(user.pro_entitlement_active)
        prev_trial_expires_at = user.trial_expires_at
        prev_tier = entitlement.tier
        prev_status = entitlement.status

        expires_at = _ms_to_dt(expiration_ms)
        now = timezone.now()
        period_type = str(event.get("period_type") or "").upper()
        explicit_trial_ms = event.get("trial_expiration_at_ms")
        if explicit_trial_ms is None:
            explicit_trial_ms = event.get("trial_expires_at_ms")
        next_trial_expires_at = user.trial_expires_at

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
            if explicit_trial_ms is not None:
                next_trial_expires_at = _ms_to_dt(int(explicit_trial_ms))
            elif period_type == "TRIAL":
                next_trial_expires_at = expires_at
            elif period_type == "NORMAL":
                next_trial_expires_at = None
        elif event_type == "BILLING_ISSUE":
            grace_until = _ms_to_dt(event.get("grace_period_expiration_at_ms"))
            in_grace = grace_until is not None and grace_until > now
            pro_active = in_grace or (expires_at is not None and expires_at > now)
            entitlement.tier = UserEntitlement.Tier.PRO if pro_active else UserEntitlement.Tier.FREE
            entitlement.status = (
                UserEntitlement.Status.GRACE_PERIOD if in_grace else
                UserEntitlement.Status.ACTIVE if pro_active else UserEntitlement.Status.BILLING_RETRY
            )
            entitlement.expires_at = expires_at
            entitlement.grace_period_expires_at = grace_until
            if explicit_trial_ms is not None:
                next_trial_expires_at = _ms_to_dt(int(explicit_trial_ms))
            elif not pro_active:
                next_trial_expires_at = None
        elif event_type in {"CANCELLATION", "SUBSCRIPTION_EXTENDED"}:
            # User stays Pro until current paid period ends; zero data loss.
            still_valid = bool(expires_at and expires_at > now)
            entitlement.tier = UserEntitlement.Tier.PRO if still_valid else UserEntitlement.Tier.FREE
            entitlement.status = (
                UserEntitlement.Status.ACTIVE if still_valid else UserEntitlement.Status.EXPIRED
            )
            entitlement.expires_at = expires_at
            pro_active = still_valid
            if explicit_trial_ms is not None:
                next_trial_expires_at = _ms_to_dt(int(explicit_trial_ms))
            elif period_type == "TRIAL":
                next_trial_expires_at = expires_at if still_valid else None
            elif not still_valid:
                next_trial_expires_at = None
        elif event_type in {"REFUND", "SUBSCRIPTION_REVOKED"}:
            entitlement.tier = UserEntitlement.Tier.FREE
            entitlement.status = UserEntitlement.Status.REVOKED
            entitlement.expires_at = expires_at or now
            pro_active = False
            next_trial_expires_at = None
        elif event_type == "EXPIRATION":
            entitlement.tier = UserEntitlement.Tier.FREE
            entitlement.status = UserEntitlement.Status.EXPIRED
            entitlement.expires_at = expires_at or now
            pro_active = False
            next_trial_expires_at = None
        else:
            # Unknown events are not evidence of a grant or revocation.
            return {"status": "ignored_event_type", "event_id": event_id}

        if product_id:
            entitlement.product_id = str(product_id)
        entitlement.store = store
        entitlement.last_event_id = event_id
        entitlement.last_event_timestamp_ms = event_ts_ms
        entitlement.save()

        user_update_fields: list[str] = []
        if user.pro_entitlement_active != pro_active:
            user.pro_entitlement_active = pro_active
            user_update_fields.append("pro_entitlement_active")
        if user.trial_expires_at != next_trial_expires_at:
            user.trial_expires_at = next_trial_expires_at
            user_update_fields.append("trial_expires_at")
        if user_update_fields:
            user_update_fields.append("updated_at")
            user.save(update_fields=user_update_fields)

        EntitlementEvent.objects.create(
            event_id=event_id,
            user=user,
            event_type=event_type,
            event_timestamp_ms=event_ts_ms,
            processed_status=EntitlementEvent.ProcessedStatus.APPLIED,
        )

        if (
            pro_active != prev_pro_active
            or next_trial_expires_at != prev_trial_expires_at
            or entitlement.tier != prev_tier
            or entitlement.status != prev_status
        ):
            reconcile_user = user
            reconcile_now = now

            def _reconcile_feeds_after_commit() -> None:
                try:
                    from apps.ingestion.service import reconcile_feed_cadences_for_user

                    reconcile_feed_cadences_for_user(reconcile_user, now=reconcile_now)
                except Exception:
                    logger.warning(
                        "Failed to reconcile feed cadences after RevenueCat webhook "
                        "event_id=%s user_id=%s",
                        event_id,
                        reconcile_user.pk,
                        exc_info=True,
                    )

            transaction.on_commit(_reconcile_feeds_after_commit)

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
    title = effective_article_metadata(article).title
    tags_yaml = json.dumps(list(item.tags or []))
    lines = [
        "---",
        f"title: {json.dumps(title)}",
        f"url: {json.dumps(article.canonical_url)}",
        f"source_type: {json.dumps(article.source_type)}",
        f"state: {json.dumps(item.state)}",
        f"tags: {tags_yaml}",
        f"saved_at: {json.dumps(item.saved_at.isoformat() if item.saved_at else '')}",
        "---",
        "",
        f"# {title}",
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
        LibraryItem.objects.select_related("article")
        .defer("article__content_json")
        .filter(user=user)
        .order_by("saved_at")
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

        export_failed_json_ids = _failed_article_json_ids([item.article for item in items])
        metadata = {
            item.id: effective_article_metadata(item.article, json_ids=export_failed_json_ids)
            for item in items
        }
        library_payload = [
            {
                **_serialize_library_item_sync(item),
                "article": {
                    "id": str(item.article.id),
                    "source_type": item.article.source_type,
                    "canonical_url": item.article.canonical_url,
                    "source_domain": item.article.source_domain,
                    "title": metadata[item.id].title,
                    "authors": list(metadata[item.id].authors or []),
                    "detected_language": metadata[item.id].detected_language,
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
                base = _slugify(metadata[item.id].title, f"article-{idx}")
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


def _stores_share_r2_bucket() -> bool:
    """True when content_store and export_archive_store target the exact same live R2 bucket."""
    return bool(content_store.is_r2_enabled and export_archive_store._r2_enabled())


def _purge_r2_prefixes_for_user(user_id: UUID) -> tuple[list[str], int, bool]:
    from apps.audio.service import audio_store
    from apps.extended.service import document_binary_store

    prefixes = [f"private/{user_id}/", f"exports/{user_id}/"]
    total_deleted = 0
    shared_r2 = _stores_share_r2_bucket()

    for prefix in prefixes:
        if shared_r2:
            # All stores share one live R2 bucket; sweep each prefix ONCE using batched
            # S3 delete_objects (chunks of 1,000) instead of sweeping the same bucket twice.
            total_deleted += export_archive_store.delete_prefix(prefix)
        else:
            # Local/in-memory fallback stores keep separate dictionaries/directories.
            total_deleted += content_store.delete_prefix(prefix)
            total_deleted += export_archive_store.delete_prefix(prefix)
            total_deleted += document_binary_store.delete_local_prefix(prefix)
            total_deleted += audio_store.delete_local_prefix(prefix)

    # Verify 0 objects remain under user's Zone C / export prefixes.
    verified_empty = True
    for prefix in prefixes:
        if shared_r2:
            if export_archive_store.list_prefix(prefix):
                verified_empty = False
        else:
            if export_archive_store.list_prefix(prefix):
                verified_empty = False
            if (
                content_store.list_prefix(prefix)
                or document_binary_store.list_local_prefix(prefix)
                or audio_store.list_local_prefix(prefix)
            ):
                verified_empty = False

    return prefixes, total_deleted, verified_empty


def _purge_extended_app_rows_if_present(user_id: UUID) -> dict[str, int]:
    """Purge 007 extended-sources Zone B/C tables if installed in the DB."""
    deleted: dict[str, int] = {}
    existing_tables = set(connection.introspection.table_names())
    try:
        from apps.extended.models import (
            AiPodcastEpisode,
            BrowserExtensionToken,
            ExportDeliveryLog,
            ExportIntegration,
            ExtendedDocument,
            ExtensionOAuthCode,
            GmailConnection,
            NewsletterAlias,
        )
    except ImportError:
        return deleted

    for label, model, owner_field in (
        ("extended_delivery_log", ExportDeliveryLog, "integration__user_id"),
        ("extended_export_integration", ExportIntegration, "user_id"),
        ("extended_ai_podcast", AiPodcastEpisode, "user_id"),
        ("extended_document", ExtendedDocument, "user_id"),
        ("extended_oauth_code", ExtensionOAuthCode, "user_id"),
        ("extended_browser_token", BrowserExtensionToken, "user_id"),
        ("extended_gmail_connection", GmailConnection, "user_id"),
        ("extended_newsletter_alias", NewsletterAlias, "user_id"),
    ):
        if model._meta.db_table in existing_tables:
            count, _ = model.objects.filter(**{owner_field: user_id}).delete()
            if count:
                deleted[label] = count
    return deleted


@dataclass(frozen=True)
class OwnerStoragePurgeResult:
    pg_rows_deleted: dict[str, int]
    deleted_r2_prefixes: list[str]
    r2_objects_deleted: int
    r2_verified_empty: bool


def _purge_owner_pg_rows(user_id: UUID) -> dict[str, int]:
    """Delete ONLY the target owner's Zone B/C Postgres rows inside an active transaction."""
    pg_deleted: dict[str, int] = {}
    for label, qs in (
        ("notes", Note.objects.filter(user_id=user_id)),
        ("highlights", Highlight.objects.filter(user_id=user_id)),
        ("listening_progress", ListeningProgress.objects.filter(user_id=user_id)),
        ("reading_history", ReadingHistoryEvent.objects.filter(user_id=user_id)),
        ("sync_change_log", SyncChangeLog.objects.filter(user_id=user_id)),
        ("sync_cursor", SyncCursor.objects.filter(user_id=user_id)),
        ("export_jobs", ExportJob.objects.filter(user_id=user_id)),
        ("entitlement_events", EntitlementEvent.objects.filter(user_id=user_id)),
        ("user_entitlement", UserEntitlement.objects.filter(user_id=user_id)),
        ("feed_subscriptions", FeedSubscription.objects.filter(user_id=user_id)),
        ("import_jobs", ImportJob.objects.filter(user_id=user_id)),
        ("library_items", LibraryItem.objects.filter(user_id=user_id)),
        ("translation_jobs", TranslationJob.objects.filter(user_id=user_id)),
        ("translation_quota_ledgers", TranslationQuotaLedger.objects.filter(user_id=user_id)),
        ("user_language_preferences", UserLanguagePreference.objects.filter(user_id=user_id)),
        (
            "private_translation_segments",
            TranslationSegment.objects.filter(
                artifact__visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                artifact__owner_user_id=user_id,
            ),
        ),
        (
            "private_translations",
            TranslationArtifact.objects.filter(
                visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                owner_user_id=user_id,
            ),
        ),
        (
            "private_transcripts",
            TranscriptDocument.objects.filter(
                visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                owner_user_id=user_id,
            ),
        ),
        (
            "private_articles",
            CanonicalArticle.objects.filter(
                visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
                owner_user_id=user_id,
            ),
        ),
        (
            "content_migration_ledger",
            ContentMigrationLedger.objects.filter(owner_user_id=user_id),
        ),
    ):
        count, _ = qs.delete()
        pg_deleted[label] = count

    pg_deleted.update(_purge_extended_app_rows_if_present(user_id))

    # Delete UserProfile itself (Zone B identity; cascades any remaining FK-owned rows).
    user_count, _ = UserProfile.objects.filter(id=user_id).delete()
    pg_deleted["user_profile"] = user_count
    return pg_deleted


def _purge_owner_application_storage(*, user: UserProfile) -> OwnerStoragePurgeResult:
    """Purge ONLY the target owner's private/export R2 prefixes and Zone B/C PG rows.

    Runs R2 deletion & empty verification OUTSIDE transaction.atomic() so no DB locks are
    held during network storage I/O. Fails closed before touching Postgres if any owner
    storage key cannot be verified empty, preserving retryability with zero partial PG deletion.
    Never creates fabricated ErasureAuditReceipt rows or claims Clerk/Apple/processor erasure.
    """
    user_id = user.id
    deleted_prefixes, r2_deleted_count, r2_verified_empty = _purge_r2_prefixes_for_user(user_id)
    if not r2_verified_empty:
        raise RuntimeError("Owner storage could not be verified empty.")

    with transaction.atomic():
        pg_deleted = _purge_owner_pg_rows(user_id)

    return OwnerStoragePurgeResult(
        pg_rows_deleted=pg_deleted,
        deleted_r2_prefixes=deleted_prefixes,
        r2_objects_deleted=r2_deleted_count,
        r2_verified_empty=r2_verified_empty,
    )


def _get_clerk_secret_key() -> str:
    configured = getattr(settings, "CLERK_SECRET_KEY", None)
    if configured is None:
        configured = os.environ.get("CLERK_SECRET_KEY", "")
    return str(configured).strip()


def delete_clerk_user(
    clerk_user_id: str,
    *,
    secret_key: str | None = None,
    http_client: Any = None,
) -> int:
    """Delete the Clerk identity via Backend API, failing closed on missing config or failure.

    Treats HTTP 200 (unless JSON body explicitly reports deleted=false), 204, and 404 as deleted.
    Raises ClerkErasureUnavailableError when CLERK_SECRET_KEY is not configured, and
    ClerkDeletionFailedError on 401/403/5xx/unexpected responses or network failures.
    """
    resolved_key = secret_key.strip() if secret_key is not None else _get_clerk_secret_key()
    if not resolved_key:
        raise ClerkErasureUnavailableError(
            "Account deletion is currently unavailable: CLERK_SECRET_KEY is not configured. "
            "Your account and data were not deleted."
        )

    subject = (clerk_user_id or "").strip()
    if not subject:
        raise ClerkDeletionFailedError(
            "Cannot verify Clerk identity deletion: missing Clerk user identifier."
        )

    import httpx

    base_url = (
        str(
            getattr(settings, "CLERK_API_BASE_URL", None)
            or os.environ.get("CLERK_API_BASE_URL")
            or CLERK_API_BASE_URL
        )
        .strip()
        .rstrip("/")
    )
    url = f"{base_url}/v1/users/{quote(subject, safe='')}"
    headers = {
        "Authorization": f"Bearer {resolved_key}",
        "Accept": "application/json",
    }
    timeout = httpx.Timeout(connect=5.0, read=15.0, write=5.0, pool=5.0)

    try:
        if http_client is not None:
            resp = http_client.delete(url, headers=headers, timeout=timeout)
        else:
            resp = httpx.delete(url, headers=headers, timeout=timeout)
    except httpx.HTTPError as exc:
        raise ClerkDeletionFailedError(
            f"Clerk user deletion request failed ({type(exc).__name__}). "
            "Your account and data were not deleted."
        ) from exc

    if resp.status_code == 200:
        raw_content = getattr(resp, "content", b"")
        if raw_content:
            try:
                body = resp.json()
            except ValueError:
                body = None
            if isinstance(body, dict) and body.get("deleted") is False:
                raise ClerkDeletionFailedError(
                    "Clerk did not confirm user deletion. Your account and data were not deleted.",
                    status_code=200,
                )
        return 200

    if resp.status_code in {204, 404}:
        return resp.status_code

    raise ClerkDeletionFailedError(
        f"Clerk user deletion failed with HTTP {resp.status_code}. "
        "Your account and data were not deleted.",
        status_code=resp.status_code,
    )


def execute_verified_account_erasure(
    *,
    user: UserProfile,
    confirmation_phrase: str,
    clerk_secret_key: str | None = None,
    http_client: Any = None,
) -> tuple[ErasureRequest, ErasureAuditReceipt]:
    """Perform verified end-to-end permanent account erasure (App Store 5.1.1(v)).

    Safety invariants:
    - Exact confirmation phrase check (`DELETE MY ACCOUNT`).
    - Fail closed if `CLERK_SECRET_KEY` is missing (zero DB/R2 side effects, zero receipts).
    - Verified Clerk Backend API deletion MUST succeed BEFORE purging user storage or emitting
      an audit receipt; any Clerk 401/403/5xx/network failure aborts cleanly with zero deletion.
    - Atomically purges all Zone B/C Postgres rows & `private/<user_id>/` + `exports/<user_id>/`
      R2 objects (rolling back PG if any owner storage key remains), then records an honest
      `ErasureRequest(COMPLETED)` (retaining `clerk_user_id` for anti-resurrection fencing per #307)
      and a non-PII `ErasureAuditReceipt` with `clerk_deleted=True` and `r2_verified_empty=True`.
    - Zone A shared public content and peer user accounts remain 100% untouched.
    """
    if confirmation_phrase != REQUIRED_CONFIRMATION_PHRASE:
        raise ValueError("Confirmation phrase must match 'DELETE MY ACCOUNT' exactly.")

    user_id = user.id
    clerk_user_id = (user.clerk_user_id or "").strip()

    # Step 1: Verify Clerk identity deletion BEFORE purging any first-party data or creating receipts.
    delete_clerk_user(
        clerk_user_id,
        secret_key=clerk_secret_key,
        http_client=http_client,
    )

    # Step 2: Check idempotency/existence before touching R2, then purge R2 OUTSIDE any DB tx.
    existing_req = ErasureRequest.objects.filter(user_id=user_id).first()
    if existing_req is not None:
        existing_receipt = ErasureAuditReceipt.objects.filter(
            erasure_request_id=existing_req.id
        ).first()
        if (
            existing_req.status == ErasureRequest.Status.COMPLETED
            and existing_receipt is not None
        ):
            return existing_req, existing_receipt
        raise RuntimeError("An incomplete erasure request already exists for this account.")

    if not UserProfile.objects.filter(id=user_id).exists():
        raise RuntimeError("Account profile no longer exists for erasure.")

    # Purge & verify R2 prefixes completely OUTSIDE transaction.atomic() so no DB locks
    # are held during storage I/O. Fails closed before touching PG if any key remains.
    deleted_prefixes, r2_deleted_count, r2_verified_empty = _purge_r2_prefixes_for_user(user_id)
    if not r2_verified_empty:
        raise RuntimeError("Owner storage could not be verified empty.")

    # Step 3: Short pure-Postgres transaction to purge Zone B/C rows and persist request + receipt.
    user_id_sha256 = hashlib.sha256(f"readerpod-erasure:{user_id}".encode()).hexdigest()

    with transaction.atomic():
        locked_user = UserProfile.objects.select_for_update().filter(id=user_id).first()
        existing_req = ErasureRequest.objects.filter(user_id=user_id).first()
        if existing_req is not None:
            existing_receipt = ErasureAuditReceipt.objects.filter(
                erasure_request_id=existing_req.id
            ).first()
            if (
                existing_req.status == ErasureRequest.Status.COMPLETED
                and existing_receipt is not None
            ):
                return existing_req, existing_receipt
            raise RuntimeError("An incomplete erasure request already exists for this account.")

        if locked_user is None:
            raise RuntimeError("Account profile no longer exists for erasure.")

        pg_deleted = _purge_owner_pg_rows(user_id)

        erasure_req = ErasureRequest.objects.create(
            user_id=user_id,
            clerk_user_id=clerk_user_id,
            status=ErasureRequest.Status.COMPLETED,
            receipt_token_hash="",
            workflow_instance_id=f"sync-erasure-{uuid4().hex[:12]}",
        )
        receipt = ErasureAuditReceipt.objects.create(
            erasure_request_id=erasure_req.id,
            user_id_sha256=user_id_sha256,
            pg_rows_deleted_json=pg_deleted,
            r2_deleted_prefixes_json=deleted_prefixes,
            r2_objects_deleted=r2_deleted_count,
            r2_verified_empty=r2_verified_empty,
            clerk_deleted=True,
        )

    return erasure_req, receipt


def get_erasure_status_for_owner(
    *,
    job_id: UUID,
    owner_user_id: UUID | None,
    owner_clerk_user_id: str,
) -> tuple[ErasureRequest, ErasureAuditReceipt | None] | None:
    """Return erasure status and audit receipt ONLY if job_id belongs to the authenticated owner."""
    erasure_req = ErasureRequest.objects.filter(id=job_id).first()
    if erasure_req is None:
        return None
    owns_by_user_id = owner_user_id is not None and erasure_req.user_id == owner_user_id
    owns_by_clerk_id = bool(
        owner_clerk_user_id
        and erasure_req.clerk_user_id
        and secrets.compare_digest(erasure_req.clerk_user_id, owner_clerk_user_id)
    )
    if not (owns_by_user_id or owns_by_clerk_id):
        return None
    receipt = ErasureAuditReceipt.objects.filter(erasure_request_id=erasure_req.id).first()
    return erasure_req, receipt


def serialize_erasure_status(
    erasure_req: ErasureRequest,
    receipt: ErasureAuditReceipt | None,
) -> dict[str, Any]:
    receipt_payload: dict[str, Any] | None = None
    if receipt is not None:
        receipt_payload = {
            "receipt_id": receipt.receipt_id,
            "user_id_sha256": receipt.user_id_sha256,
            "pg_rows_deleted": dict(receipt.pg_rows_deleted_json or {}),
            "deleted_r2_prefixes": list(receipt.r2_deleted_prefixes_json or []),
            "r2_objects_deleted": int(receipt.r2_objects_deleted),
            "r2_verified_empty": bool(receipt.r2_verified_empty),
            "clerk_deleted": bool(receipt.clerk_deleted),
            "completed_at": receipt.completed_at,
        }
    return {
        "job_id": erasure_req.id,
        "status": erasure_req.status,
        "receipt_token": None,
        "requested_at": erasure_req.requested_at,
        "receipt": receipt_payload,
    }

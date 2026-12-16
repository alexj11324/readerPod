import uuid
from typing import ClassVar

from django.db import models

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle, LibraryItem


class SyncCursor(models.Model):
    """Per-user, per-device monotonic sync cursor state (Zone B)."""

    class Platform(models.TextChoices):
        IOS = "ios", "iOS"
        IPADOS = "ipados", "iPadOS"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="sync_cursors")
    device_id = models.CharField(max_length=128)
    platform = models.CharField(max_length=16, choices=Platform.choices, default=Platform.IOS)
    device_name = models.CharField(max_length=128, blank=True, default="")
    app_version = models.CharField(max_length=32, default="0.1.0")
    last_synced_cursor = models.BigIntegerField(default=0)
    last_seen_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "sync"
        db_table = "sync_device"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(fields=["user", "device_id"], name="uniq_sync_user_device"),
        ]

    def __str__(self) -> str:
        return f"{self.user_id}:{self.device_id}@{self.last_synced_cursor}"


SyncDevice = SyncCursor


class SyncChangeLog(models.Model):
    """Append-only monotonic change log powering delta pull and idempotent push (Zone B)."""

    class EntityType(models.TextChoices):
        LIBRARY_ITEM = "library_item", "Library Item"
        HIGHLIGHT = "highlight", "Highlight"
        NOTE = "note", "Note"
        READING_PROGRESS = "reading_progress", "Reading Progress"
        LISTENING_PROGRESS = "listening_progress", "Listening Progress"
        HISTORY_EVENT = "history_event", "Reading History Event"

    class Operation(models.TextChoices):
        UPSERT = "upsert", "Upsert"
        DELETE = "delete", "Delete"

    seq = models.BigAutoField(primary_key=True)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="sync_changes")
    entity_type = models.CharField(max_length=32, choices=EntityType.choices)
    entity_id = models.UUIDField(db_index=True)
    operation = models.CharField(max_length=16, choices=Operation.choices)
    entity_version = models.PositiveIntegerField(default=1)
    payload_json = models.JSONField(default=dict)
    origin_device_id = models.CharField(max_length=128)
    mutation_id = models.UUIDField()
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "sync"
        db_table = "sync_change_log"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "mutation_id"], name="uniq_sync_user_mutation_id"
            ),
        ]
        indexes: ClassVar[list[models.Index]] = [
            models.Index(fields=["user", "seq"], name="idx_sync_change_user_seq"),
        ]


class Highlight(models.Model):
    """Additive, client-UUID highlight anchored to deterministic locator_id (Zone B)."""

    class Color(models.TextChoices):
        YELLOW = "yellow", "Yellow"
        BLUE = "blue", "Blue"
        GREEN = "green", "Green"
        PINK = "pink", "Pink"
        PURPLE = "purple", "Purple"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="sync_highlights")
    library_item = models.ForeignKey(
        LibraryItem, on_delete=models.CASCADE, related_name="sync_highlights"
    )
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="sync_highlights"
    )
    locator_id = models.CharField(max_length=48, db_index=True)
    start_offset = models.PositiveIntegerField()
    end_offset = models.PositiveIntegerField()
    quoted_text = models.TextField()
    color = models.CharField(max_length=24, choices=Color.choices, default=Color.YELLOW)
    version = models.PositiveIntegerField(default=1)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    deleted_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "sync"
        db_table = "sync_highlight"


class Note(models.Model):
    """User-authored note with non-destructive conflict preservation (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="notes")
    library_item = models.ForeignKey(LibraryItem, on_delete=models.CASCADE, related_name="notes")
    highlight = models.ForeignKey(
        Highlight, on_delete=models.SET_NULL, null=True, blank=True, related_name="notes"
    )
    locator_id = models.CharField(max_length=48, null=True, blank=True)
    body = models.TextField()
    version = models.PositiveIntegerField(default=1)
    has_conflict = models.BooleanField(default=False)
    conflict_merged_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    deleted_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "sync"
        db_table = "sync_note"


class ListeningProgress(models.Model):
    """Cross-device synchronized audio listening position (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="listening_progress"
    )
    library_item = models.ForeignKey(
        LibraryItem, on_delete=models.CASCADE, related_name="listening_progress"
    )
    locator_id = models.CharField(max_length=48)
    audio_language = models.CharField(max_length=16, default="en")
    audio_position_ms = models.PositiveIntegerField(default=0)
    playback_rate = models.FloatField(default=1.0)
    is_explicit_seek = models.BooleanField(default=False)
    version = models.PositiveIntegerField(default=1)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "sync"
        db_table = "sync_listening_progress"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "library_item"], name="uniq_sync_listening_user_item"
            ),
        ]


class ReadingHistoryEvent(models.Model):
    """Append-only reading and listening session history (Zone B)."""

    class EventType(models.TextChoices):
        OPENED = "opened", "Opened"
        READ_SESSION = "read_session", "Read Session"
        COMPLETED = "completed", "Completed"
        LISTENED_SESSION = "listened_session", "Listened Session"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="reading_history")
    library_item = models.ForeignKey(
        LibraryItem, null=True, blank=True, on_delete=models.CASCADE, related_name="reading_history"
    )
    # Positive association only. Unversioned historical events remain unknown.
    verified_article = models.ForeignKey(
        CanonicalArticle, null=True, blank=True, on_delete=models.CASCADE, related_name="+"
    )
    event_type = models.CharField(max_length=24, choices=EventType.choices)
    locator_id = models.CharField(max_length=48, null=True, blank=True)
    published_read_proof_sha256 = models.CharField(editable=False, max_length=64, null=True)
    published_content_version = models.PositiveIntegerField(editable=False, null=True)
    duration_seconds = models.PositiveIntegerField(default=0)
    occurred_at = models.DateTimeField(db_index=True)

    class Meta:
        app_label = "sync"
        db_table = "sync_reading_history_event"


class UserEntitlement(models.Model):
    """Authoritative server-verified Pro subscription entitlement state."""

    class Tier(models.TextChoices):
        FREE = "free", "Free"
        PRO = "pro", "Pro"

    class Status(models.TextChoices):
        ACTIVE = "active", "Active"
        GRACE_PERIOD = "grace_period", "Grace Period"
        BILLING_RETRY = "billing_retry", "Billing Retry"
        EXPIRED = "expired", "Expired"
        REVOKED = "revoked", "Revoked"

    class Store(models.TextChoices):
        APP_STORE = "app_store", "App Store"
        PROMOTIONAL = "promotional", "Promotional"
        NONE = "none", "None"

    user = models.OneToOneField(
        UserProfile, on_delete=models.CASCADE, primary_key=True, related_name="entitlement"
    )
    tier = models.CharField(max_length=16, choices=Tier.choices, default=Tier.FREE)
    status = models.CharField(max_length=24, choices=Status.choices, default=Status.EXPIRED)
    revenuecat_app_user_id = models.CharField(max_length=128, unique=True)
    product_id = models.CharField(max_length=128, null=True, blank=True)
    store = models.CharField(max_length=24, choices=Store.choices, default=Store.NONE)
    expires_at = models.DateTimeField(null=True, blank=True)
    grace_period_expires_at = models.DateTimeField(null=True, blank=True)
    last_event_id = models.CharField(max_length=128, blank=True, default="")
    last_event_timestamp_ms = models.BigIntegerField(default=0)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "sync"
        db_table = "accounts_user_entitlement"


class EntitlementEvent(models.Model):
    """Idempotent audit log of processed RevenueCat StoreKit 2 webhook events."""

    class ProcessedStatus(models.TextChoices):
        APPLIED = "applied", "Applied"
        IGNORED_STALE = "ignored_stale", "Ignored Stale"
        IGNORED_DUPLICATE = "ignored_duplicate", "Ignored Duplicate"
        FAILED = "failed", "Failed"

    event_id = models.CharField(max_length=128, primary_key=True)
    user = models.ForeignKey(
        UserProfile,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="entitlement_events",
    )
    event_type = models.CharField(max_length=64)
    event_timestamp_ms = models.BigIntegerField()
    processed_status = models.CharField(max_length=24, choices=ProcessedStatus.choices)
    received_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "sync"
        db_table = "accounts_entitlement_webhook_event"


EntitlementWebhookEvent = EntitlementEvent


class ExportJob(models.Model):
    """Personal data portability export archive job (Zone B -> R2 exports/<user_id>/<id>.zip)."""

    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        RUNNING = "running", "Running"
        READY = "ready", "Ready"
        EXPIRED = "expired", "Expired"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="export_jobs")
    idempotency_key = models.CharField(max_length=128)
    format = models.CharField(max_length=32, default="zip_json_markdown")
    include_markdown = models.BooleanField(default=True)
    status = models.CharField(max_length=24, choices=Status.choices, default=Status.QUEUED)
    r2_object_key = models.TextField(null=True, blank=True)
    file_size_bytes = models.BigIntegerField(null=True, blank=True)
    sha256_checksum = models.CharField(max_length=64, null=True, blank=True)
    expires_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    completed_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "sync"
        db_table = "portability_export_job"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "idempotency_key"], name="uniq_export_user_idempotency"
            ),
        ]


class ErasureRequest(models.Model):
    """Permanent account + Zone B/C PG & R2 erasure workflow state."""

    class Status(models.TextChoices):
        PENDING = "pending", "Pending"
        PURGING_PG = "purging_pg", "Purging Postgres"
        PURGING_R2 = "purging_r2", "Purging R2"
        VERIFYING_R2 = "verifying_r2", "Verifying R2"
        DELETING_CLERK = "deleting_clerk", "Deleting Clerk"
        COMPLETED = "completed", "Completed"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user_id = models.UUIDField(unique=True)
    clerk_user_id = models.CharField(max_length=128, blank=True, default="")
    status = models.CharField(max_length=24, choices=Status.choices, default=Status.PENDING)
    receipt_token_hash = models.CharField(max_length=64, blank=True, default="")
    workflow_instance_id = models.CharField(max_length=128, blank=True, default="")
    requested_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "sync"
        db_table = "accounts_erasure_request"


class ErasureAuditReceipt(models.Model):
    """Retained non-PII compliance proof for completed permanent account erasure."""

    receipt_id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    erasure_request_id = models.UUIDField(unique=True)
    user_id_sha256 = models.CharField(max_length=64)
    pg_rows_deleted_json = models.JSONField(default=dict)
    r2_deleted_prefixes_json = models.JSONField(default=list)
    r2_objects_deleted = models.PositiveIntegerField(default=0)
    r2_verified_empty = models.BooleanField(default=False)
    clerk_deleted = models.BooleanField(default=False)
    completed_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "sync"
        db_table = "accounts_erasure_audit_receipt"

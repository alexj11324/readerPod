import uuid

from django.db import models
from django.db.models import Q

from apps.accounts.models import UserProfile


class CanonicalArticle(models.Model):
    class SourceType(models.TextChoices):
        WEB = "web", "Web Article"
        X_POST = "x_post", "X Post / Thread"
        X_ARTICLE = "x_article", "X Article"
        WECHAT = "wechat", "WeChat Official Account"
        YOUTUBE = "youtube", "YouTube Video"
        PODCAST = "podcast", "Podcast Episode"

    class VisibilityZone(models.TextChoices):
        PUBLIC = "public", "Zone A (Public)"
        PRIVATE = "private", "Zone C (Private)"

    class AccessState(models.TextChoices):
        PUBLIC_FULL = "public_full", "Public Full"
        METADATA_ONLY = "metadata_only", "Metadata Only"
        AUTHORIZED_FULL = "authorized_full", "Authorized Full"
        PAYWALL_PREVIEW = "paywall_preview", "Paywall Preview"
        PARTIAL_EXTRACTION = "partial_extraction", "Partial Extraction"
        FETCH_FAILED = "fetch_failed", "Fetch Failed"
        UNSUPPORTED_FORMAT = "unsupported_format", "Unsupported Format"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    source_type = models.CharField(max_length=24, choices=SourceType.choices, default=SourceType.WEB)
    canonical_url = models.TextField(db_index=True)
    url_hash = models.CharField(max_length=64, db_index=True)
    external_media_id = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    visibility_zone = models.CharField(
        max_length=16, choices=VisibilityZone.choices, default=VisibilityZone.PUBLIC
    )
    owner_user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, null=True, blank=True, related_name="private_articles"
    )
    source_domain = models.CharField(max_length=255)
    title = models.TextField()
    authors = models.JSONField(default=list)
    published_at = models.DateTimeField(null=True, blank=True)
    detected_language = models.CharField(max_length=16, default="en")
    content_version = models.PositiveIntegerField(default=1)
    access_state = models.CharField(
        max_length=24, choices=AccessState.choices, default=AccessState.PUBLIC_FULL
    )
    fallback_reason = models.CharField(max_length=64, null=True, blank=True)
    r2_content_key = models.TextField(null=True, blank=True)
    content_json = models.JSONField(null=True, blank=True)
    content_format = models.CharField(max_length=24, default="json_v1", db_index=True)
    r2_markdown_key = models.CharField(max_length=512, blank=True, default="")
    r2_sidecar_key = models.CharField(max_length=512, blank=True, default="")
    content_sha256 = models.CharField(max_length=64, blank=True, default="")
    word_count = models.PositiveIntegerField(default=0)
    duration_seconds = models.PositiveIntegerField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        db_table = "library_canonical_article"
        constraints = [
            models.UniqueConstraint(
                fields=["url_hash"],
                condition=Q(visibility_zone="public"),
                name="uniq_public_canonical_url_hash",
            ),
            models.UniqueConstraint(
                fields=["owner_user", "url_hash"],
                condition=Q(visibility_zone="private"),
                name="uniq_private_owner_url_hash",
            ),
        ]

    def __str__(self) -> str:
        return f"[{self.source_type}] {self.title[:60]}"


class LibraryItem(models.Model):
    class State(models.TextChoices):
        INBOX = "inbox", "Inbox"
        QUEUE = "queue", "Queue"
        ARCHIVE = "archive", "Archive"

    class SavedVia(models.TextChoices):
        MANUAL = "manual", "Manual URL Paste"
        SHARE_EXTENSION = "share_extension", "Share Extension"
        AUTHORIZED_WEB = "authorized_web", "Authorized Web Capture"
        RSS = "rss", "RSS Subscription"
        FILE_IMPORT = "file_import", "File Import"
        BROWSER_EXTENSION = "browser_extension", "Browser Extension"
        NEWSLETTER_FORWARDING = "newsletter_forwarding", "Newsletter Forwarding"

    class ImportStatus(models.TextChoices):
        QUEUED = "queued", "Queued"
        PROCESSING = "processing", "Processing"
        READY = "ready", "Ready"
        FALLBACK = "fallback", "Fallback Web"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="library_items")
    article = models.ForeignKey(CanonicalArticle, on_delete=models.CASCADE, related_name="library_items")
    state = models.CharField(max_length=16, choices=State.choices, default=State.QUEUE, db_index=True)
    queue_order = models.FloatField(default=0.0, db_index=True)
    is_pinned = models.BooleanField(default=False)
    is_favorite = models.BooleanField(default=False)
    tags = models.JSONField(default=list)
    note = models.TextField(blank=True, default="")
    progress_locator_id = models.CharField(max_length=48, null=True, blank=True)
    progress_ratio = models.FloatField(default=0.0)
    read_completed = models.BooleanField(null=True, blank=True)
    read_revision = models.PositiveBigIntegerField(null=True, blank=True)
    progress_observed_at = models.DateTimeField(null=True, blank=True)
    saved_via = models.CharField(max_length=24, choices=SavedVia.choices, default=SavedVia.MANUAL)
    import_status = models.CharField(
        max_length=24, choices=ImportStatus.choices, default=ImportStatus.READY
    )
    idempotency_key = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    saved_at = models.DateTimeField(auto_now_add=True)
    archived_at = models.DateTimeField(null=True, blank=True)

    @property
    def client_saved_via(self) -> str:
        if self.saved_via == "browser_extension":
            return (
                self.SavedVia.AUTHORIZED_WEB
                if self.article.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE
                else self.SavedVia.SHARE_EXTENSION
            )
        return self.saved_via

    @property
    def is_completed(self) -> bool:
        return self.read_completed if self.read_completed is not None else self.progress_ratio == 1.0

    class Meta:
        db_table = "library_item"
        constraints = [
            models.UniqueConstraint(fields=["user", "article"], name="uniq_user_article_library_item"),
        ]

    def __str__(self) -> str:
        return f"{self.user_id} | {self.state} | {self.article.title[:40]}"


class ContentMigrationLedger(models.Model):
    """Audit & resumability ledger for zero-network historical json_v1 -> markdown_v1 migration."""

    class EntityKind(models.TextChoices):
        ARTICLE = "article", "Canonical Article"
        TRANSLATION = "translation", "Translation Artifact"

    class Status(models.TextChoices):
        PENDING = "pending", "Pending"
        MIGRATED = "migrated", "Migrated"
        VERIFIED = "verified", "Verified"
        SKIPPED_METADATA_ONLY = "skipped_metadata_only", "Skipped (Metadata Only)"
        FAILED = "failed", "Failed"
        ROLLED_BACK = "rolled_back", "Rolled Back"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    run_id = models.CharField(max_length=64, db_index=True)
    entity_kind = models.CharField(max_length=24, choices=EntityKind.choices, db_index=True)
    entity_id = models.UUIDField(db_index=True)
    visibility_zone = models.CharField(max_length=16, default=CanonicalArticle.VisibilityZone.PUBLIC)
    owner_user_id = models.UUIDField(null=True, blank=True, db_index=True)
    content_version = models.PositiveIntegerField(default=1)
    source_r2_key = models.CharField(max_length=512, blank=True, default="")
    source_sha256 = models.CharField(max_length=64, blank=True, default="")
    target_md_key = models.CharField(max_length=512, blank=True, default="")
    target_sidecar_key = models.CharField(max_length=512, blank=True, default="")
    target_md_sha256 = models.CharField(max_length=64, blank=True, default="")
    target_sidecar_sha256 = models.CharField(max_length=64, blank=True, default="")
    status = models.CharField(
        max_length=32, choices=Status.choices, default=Status.PENDING, db_index=True
    )
    locator_count_before = models.PositiveIntegerField(default=0)
    locator_count_after = models.PositiveIntegerField(default=0)
    locator_parity_ok = models.BooleanField(default=False)
    loss_report_json = models.JSONField(default=dict, blank=True)
    rollback_pointer_json = models.JSONField(default=dict, blank=True)
    error_code = models.CharField(max_length=64, blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        db_table = "library_content_migration_ledger"
        constraints = [
            models.UniqueConstraint(
                fields=["run_id", "entity_kind", "entity_id"],
                name="uniq_migration_ledger_run_entity",
            )
        ]

    def __str__(self) -> str:
        return f"{self.run_id} | {self.entity_kind}:{self.entity_id} | {self.status}"

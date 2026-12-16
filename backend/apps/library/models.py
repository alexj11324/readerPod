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
        NEWSLETTER = "newsletter", "Newsletter"
        PDF = "pdf", "PDF"
        EPUB = "epub", "EPUB"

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

    @property
    def permits_full_content(self) -> bool:
        """Current classification, not a stored object key, grants full-text use.

        Tenant checks still apply. A private capture can never authorize a
        shared copy, and a terminal import status alone is not a read grant.
        """
        if self.visibility_zone == self.VisibilityZone.PUBLIC and self.owner_user_id is None:
            return self.access_state == self.AccessState.PUBLIC_FULL
        return bool(
            self.visibility_zone == self.VisibilityZone.PRIVATE
            and self.owner_user_id is not None
            and self.access_state in {self.AccessState.PUBLIC_FULL, self.AccessState.AUTHORIZED_FULL}
        )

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
        NEWSLETTER_FORWARDING = "newsletter_forwarding", "Newsletter Forwarding"
        GMAIL_OAUTH = "gmail_oauth", "Gmail"
        BROWSER_EXTENSION = "browser_extension", "Browser Extension"
        FILE_IMPORT = "file_import", "File Import"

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
    marked_unread_at = models.DateTimeField(null=True, blank=True)
    marked_unread_revision = models.PositiveBigIntegerField(null=True, blank=True)
    # No article body, credentials or general entitlement. Fallback remains
    # the safe legacy projection; a current read needs two distinct checks.
    discover_read_grant = models.JSONField(null=True, editable=False)
    saved_via = models.CharField(max_length=24, choices=SavedVia.choices, default=SavedVia.MANUAL)
    import_status = models.CharField(
        max_length=24, choices=ImportStatus.choices, default=ImportStatus.READY
    )
    idempotency_key = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    saved_at = models.DateTimeField(auto_now_add=True)
    archived_at = models.DateTimeField(null=True, blank=True)

    @classmethod
    def readable_by(cls, user: UserProfile):
        zone = CanonicalArticle.VisibilityZone
        return cls.objects.select_related("article").filter(
            Q(article__visibility_zone=zone.PUBLIC, article__owner_user__isnull=True)
            | Q(article__visibility_zone=zone.PRIVATE, article__owner_user_id=user.pk),
            user=user,
        )

    @property
    def is_discover_link(self) -> bool:
        return isinstance(self.discover_read_grant, dict) and self.discover_read_grant.get("save_mode") == "link_only"

    @property
    def permits_full_content(self) -> bool:
        return (
            not self.is_discover_link and self.import_status == self.ImportStatus.READY
            and self.article.permits_full_content
        )

    @property
    def permits_preview(self) -> bool:
        # A fallback import may expose its classified excerpt, never a stale
        # full body, an independent transcript, or generated derivatives.
        article = self.article
        return (
            self.discover_read_grant is None and self.import_status == self.ImportStatus.FALLBACK
            and article.access_state in {
                CanonicalArticle.AccessState.PAYWALL_PREVIEW,
                CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
            }
            and isinstance(article.content_json, dict)
            and article.content_json.get("excerpt_kind") == article.access_state
            and article.content_json.get("article_id") == str(article.pk)
            and article.content_json.get("content_version") == article.content_version
        )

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

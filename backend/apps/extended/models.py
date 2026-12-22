import uuid
from typing import ClassVar

from django.db import models

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle

AI_PODCAST_DISCLOSURE_LABEL = "AI-Generated Discussion (Not a Faithful Full-Text Reading)"


class NewsletterAlias(models.Model):
    """Dedicated Cloudflare Email Routing forwarding address per user (Zone B)."""

    class Status(models.TextChoices):
        ACTIVE = "active", "Active"
        ROTATED = "rotated", "Rotated"
        DISABLED = "disabled", "Disabled"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="newsletter_aliases"
    )
    local_part = models.CharField(max_length=64, unique=True)
    domain = models.CharField(max_length=128, default="mail.readerpod.example")
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.ACTIVE)
    blocked_senders = models.JSONField(default=list)
    forward_confirmations = models.BooleanField(default=True)
    created_at = models.DateTimeField(auto_now_add=True)
    rotated_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "extended"
        db_table = "newsletters_alias"

    @property
    def address(self) -> str:
        return f"{self.local_part}@{self.domain}"


class GmailConnection(models.Model):
    """Optional Gmail OAuth newsletter sync connection with minimal gmail.readonly scope (Zone B)."""

    class Status(models.TextChoices):
        DISCONNECTED = "disconnected", "Disconnected"
        ACTIVE = "active", "Active"
        REVOKED = "revoked", "Revoked"
        ERROR = "error", "Error"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.OneToOneField(
        UserProfile, on_delete=models.CASCADE, related_name="gmail_connection"
    )
    gmail_address = models.CharField(max_length=255, blank=True, default="")
    encrypted_refresh_token = models.BinaryField(null=True, blank=True)
    selected_senders = models.JSONField(default=list)
    selected_labels = models.JSONField(default=list)
    last_history_id = models.CharField(max_length=64, null=True, blank=True)
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.DISCONNECTED)
    last_error_code = models.CharField(max_length=64, null=True, blank=True)
    last_synced_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "extended"
        db_table = "newsletters_gmail_connection"


class BrowserExtensionToken(models.Model):
    """Import-only bearer token for Safari, Chrome, or Firefox browser extensions (Zone B)."""

    class Browser(models.TextChoices):
        SAFARI = "safari", "Safari"
        CHROME = "chrome", "Chrome"
        FIREFOX = "firefox", "Firefox"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="extension_tokens"
    )
    browser = models.CharField(max_length=16, choices=Browser.choices)
    label = models.CharField(max_length=128)
    token_hash = models.CharField(max_length=64, unique=True)
    scopes = models.JSONField(default=list)
    last_used_at = models.DateTimeField(null=True, blank=True)
    revoked_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "extended"
        db_table = "accounts_browser_extension_token"


class ExtensionOAuthCode(models.Model):
    """Single-use short-lived OAuth 2.0 + PKCE (S256) authorization code (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="extension_oauth_codes"
    )
    code_hash = models.CharField(max_length=64, unique=True)
    client_id = models.CharField(max_length=64)
    browser = models.CharField(
        max_length=16,
        choices=BrowserExtensionToken.Browser.choices,
        default=BrowserExtensionToken.Browser.CHROME,
    )
    label = models.CharField(max_length=128, blank=True, default="ReaderPod Browser Extension")
    scopes = models.JSONField(default=list)
    code_challenge = models.CharField(max_length=128)
    code_challenge_method = models.CharField(max_length=16, default="S256")
    redirect_uri = models.CharField(max_length=512)
    expires_at = models.DateTimeField()
    consumed_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "extended"
        db_table = "accounts_extension_oauth_code"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(fields=["user", "created_at"], name="idx_ext_oauth_user_created"),
        ]


class ExtendedDocument(models.Model):
    """DRM-free PDF or EPUB document asset with TOC & CFI<->locator_id bridge (Zone C)."""

    class AssetKind(models.TextChoices):
        PDF = "pdf", "PDF"
        EPUB = "epub", "EPUB"

    class Status(models.TextChoices):
        UPLOADING = "uploading", "Uploading"
        PROCESSING = "processing", "Processing"
        READY = "ready", "Ready"
        FALLBACK_ORIGINAL_ONLY = "fallback_original_only", "Fallback Original Only"
        FAILED = "failed", "Failed"

    class DrmStatus(models.TextChoices):
        PENDING = "pending", "Pending"
        DRM_FREE = "drm_free", "DRM Free"
        DRM_REJECTED = "drm_rejected", "DRM Rejected"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="extended_documents"
    )
    article = models.OneToOneField(
        CanonicalArticle,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="document_asset",
    )
    asset_kind = models.CharField(max_length=16, choices=AssetKind.choices)
    original_filename = models.CharField(max_length=255)
    r2_binary_key = models.TextField()
    r2_locator_map_key = models.TextField(null=True, blank=True)
    file_size_bytes = models.BigIntegerField()
    sha256 = models.CharField(max_length=64)
    status = models.CharField(max_length=32, choices=Status.choices, default=Status.UPLOADING)
    page_or_spine_count = models.PositiveIntegerField(default=0)
    has_text_layer = models.BooleanField(default=True)
    drm_status = models.CharField(
        max_length=24, choices=DrmStatus.choices, default=DrmStatus.PENDING
    )
    toc_json = models.JSONField(default=list)
    locator_mappings_json = models.JSONField(default=list)
    tags = models.JSONField(default=list)
    error_code = models.CharField(max_length=64, null=True, blank=True)
    idempotency_key = models.CharField(max_length=128, blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "extended"
        db_table = "documents_asset"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(fields=["user", "sha256"], name="uniq_doc_user_sha256"),
        ]


DocumentAsset = ExtendedDocument


class ExportIntegration(models.Model):
    """PKM & reading export connector configuration (Notion, Readwise, Obsidian, Kindle)."""

    class Provider(models.TextChoices):
        NOTION = "notion", "Notion"
        READWISE = "readwise", "Readwise"
        OBSIDIAN = "obsidian", "Obsidian"
        KINDLE = "kindle", "Kindle"

    class Status(models.TextChoices):
        DISCONNECTED = "disconnected", "Disconnected"
        ACTIVE = "active", "Active"
        PAUSED = "paused", "Paused"
        REVOKED = "revoked", "Revoked"
        ERROR = "error", "Error"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="export_integrations"
    )
    provider = models.CharField(max_length=24, choices=Provider.choices)
    encrypted_credentials = models.BinaryField(null=True, blank=True)
    config_json = models.JSONField(default=dict)
    auto_sync_enabled = models.BooleanField(default=False)
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.DISCONNECTED)
    last_synced_at = models.DateTimeField(null=True, blank=True)
    last_error_code = models.CharField(max_length=64, null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "extended"
        db_table = "exports_integration"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "provider"], name="uniq_export_integration_user_provider"
            ),
        ]


class ExportDeliveryLog(models.Model):
    """Idempotent delivery tracking for PKM exports to prevent duplicate sync entries."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    integration = models.ForeignKey(
        ExportIntegration, on_delete=models.CASCADE, related_name="delivery_logs"
    )
    entity_type = models.CharField(max_length=24)
    entity_id = models.UUIDField()
    content_hash = models.CharField(max_length=64)
    external_id = models.CharField(max_length=255, null=True, blank=True)
    status = models.CharField(max_length=16, default="synced")
    synced_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "extended"
        db_table = "exports_delivery_log"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["integration", "entity_type", "entity_id"],
                name="uniq_export_delivery_entity",
            ),
        ]


class AiPodcastEpisode(models.Model):
    """Optional Pro-gated AI Dual-Host Podcast discussion (distinct from faithful TTS)."""

    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        SCRIPTING = "scripting", "Scripting"
        SYNTHESIZING = "synthesizing", "Synthesizing"
        READY = "ready", "Ready"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="ai_podcast_episodes"
    )
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="ai_podcast_episodes"
    )
    target_language = models.CharField(max_length=16)
    status = models.CharField(max_length=24, choices=Status.choices, default=Status.QUEUED)
    disclosure_label = models.CharField(max_length=128, default=AI_PODCAST_DISCLOSURE_LABEL)
    r2_audio_key = models.TextField(null=True, blank=True)
    r2_script_key = models.TextField(null=True, blank=True)
    duration_seconds = models.PositiveIntegerField(null=True, blank=True)
    cost_units = models.FloatField(default=0.0)
    idempotency_key = models.CharField(max_length=128, blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True)
    completed_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "extended"
        db_table = "audio_ai_podcast_episode"

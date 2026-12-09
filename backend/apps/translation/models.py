import uuid
from typing import ClassVar

from django.db import models
from django.db.models import Q

from apps.accounts.models import UserProfile
from apps.discovery.models import CatalogItem
from apps.library.models import CanonicalArticle


class UserLanguagePreference(models.Model):
    """Per-user reader display mode & Discover card translation toggle (extends accounts.UserProfile)."""

    class ReaderDisplayMode(models.TextChoices):
        ORIGINAL = "original", "Original"
        FULL_TRANSLATION = "full_translation", "Full Translation"
        BILINGUAL = "bilingual", "Bilingual"

    user = models.OneToOneField(
        UserProfile,
        on_delete=models.CASCADE,
        primary_key=True,
        related_name="language_preference",
    )
    default_reader_mode = models.CharField(
        max_length=24, choices=ReaderDisplayMode.choices, default=ReaderDisplayMode.ORIGINAL
    )
    # 2026-12-09 Discover V2 Decision (#8/#11/#14): Discover defaults to original language only.
    translate_discover_cards = models.BooleanField(default=False)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "translation"
        db_table = "translation_user_language_preference"


class DiscoverCardTranslation(models.Model):
    """Zone A bounded on-demand translation cache for Discover card titles & summaries."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="card_translations"
    )
    content_version = models.PositiveIntegerField(default=1)
    source_lang = models.CharField(max_length=16, default="en")
    target_lang = models.CharField(max_length=16, db_index=True)
    translated_title = models.TextField()
    translated_summary = models.TextField(blank=True, default="")
    disclosure_label = models.CharField(max_length=128)
    provider_model = models.CharField(max_length=128, default="cf-ai-gateway/default")
    prompt_version = models.CharField(max_length=16, default="v1")
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "translation"
        db_table = "translation_discover_card"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["catalog_item", "content_version", "target_lang", "prompt_version"],
                name="uniq_discover_card_translation",
            )
        ]


class TranslationArtifact(models.Model):
    """Permission-scoped Zone A (public) or Zone C (private) full-text translation artifact."""

    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        IN_PROGRESS = "in_progress", "In Progress"
        PARTIAL_FAILED = "partial_failed", "Partial Failed"
        COMPLETED = "completed", "Completed"
        CANCELLED = "cancelled", "Cancelled"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="translation_artifacts"
    )
    content_version = models.PositiveIntegerField(default=1)
    source_lang = models.CharField(max_length=16, default="en")
    target_lang = models.CharField(max_length=16, db_index=True)
    visibility_zone = models.CharField(
        max_length=16,
        choices=CanonicalArticle.VisibilityZone.choices,
        default=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    owner_user = models.ForeignKey(
        UserProfile,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="private_translation_artifacts",
    )
    prompt_version = models.CharField(max_length=16, default="v1")
    provider_model = models.CharField(max_length=128, default="cf-ai-gateway/default")
    status = models.CharField(max_length=24, choices=Status.choices, default=Status.QUEUED)
    total_segments = models.PositiveIntegerField(default=0)
    completed_segments = models.PositiveIntegerField(default=0)
    failed_segment_indices = models.JSONField(default=list)
    glossary_json = models.JSONField(default=dict)
    r2_translation_key = models.TextField()
    content_format = models.CharField(max_length=24, default="json_v1", db_index=True)
    r2_markdown_key = models.CharField(max_length=512, blank=True, default="")
    r2_sidecar_key = models.CharField(max_length=512, blank=True, default="")
    translation_sha256 = models.CharField(max_length=64, blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "translation"
        db_table = "translation_article_cache"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["article", "content_version", "target_lang", "prompt_version"],
                condition=Q(visibility_zone="public"),
                name="uniq_public_translation_artifact",
            ),
            models.UniqueConstraint(
                fields=["owner_user", "article", "content_version", "target_lang", "prompt_version"],
                condition=Q(visibility_zone="private"),
                name="uniq_private_translation_artifact",
            ),
        ]

    def clean(self) -> None:
        if self.visibility_zone == CanonicalArticle.VisibilityZone.PRIVATE and not self.owner_user_id:
            raise ValueError("Zone C private TranslationArtifact requires owner_user.")
        if self.visibility_zone == CanonicalArticle.VisibilityZone.PUBLIC and self.owner_user_id:
            raise ValueError("Zone A public TranslationArtifact must not set owner_user.")

    def save(self, *args, **kwargs) -> None:
        self.clean()
        super().save(*args, **kwargs)


# Alias matching specs/003-cross-language-reading/data-model.md
ArticleTranslationCache = TranslationArtifact


class TranslationSegment(models.Model):
    """Per-segment translation state enabling progressive rendering and targeted partial retry."""

    class Status(models.TextChoices):
        PENDING = "pending", "Pending"
        COMPLETED = "completed", "Completed"
        FAILED = "failed", "Failed"
        SKIPPED_PASSTHROUGH = "skipped_passthrough", "Skipped Passthrough"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    artifact = models.ForeignKey(
        TranslationArtifact, on_delete=models.CASCADE, related_name="segments"
    )
    segment_index = models.PositiveIntegerField()
    locator_ids = models.JSONField(default=list)
    status = models.CharField(max_length=24, choices=Status.choices, default=Status.PENDING)
    translated_blocks = models.JSONField(default=list)
    error_category = models.CharField(max_length=64, null=True, blank=True)
    latency_ms = models.PositiveIntegerField(null=True, blank=True)
    input_tokens = models.PositiveIntegerField(default=0)
    output_tokens = models.PositiveIntegerField(default=0)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "translation"
        db_table = "translation_segment"
        ordering: ClassVar[list[str]] = ["segment_index"]
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["artifact", "segment_index"],
                name="uniq_translation_artifact_segment_index",
            )
        ]


class TranslationJob(models.Model):
    """Zone B idempotent translation execution record with latency & cost telemetry."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    idempotency_key = models.CharField(max_length=128, db_index=True)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="translation_jobs"
    )
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="translation_jobs"
    )
    artifact = models.ForeignKey(
        TranslationArtifact, on_delete=models.CASCADE, related_name="jobs"
    )
    target_lang = models.CharField(max_length=16)
    priority_locator_id = models.CharField(max_length=48, null=True, blank=True)
    status = models.CharField(
        max_length=24,
        choices=TranslationArtifact.Status.choices,
        default=TranslationArtifact.Status.QUEUED,
    )
    first_segment_latency_ms = models.PositiveIntegerField(null=True, blank=True)
    total_latency_ms = models.PositiveIntegerField(null=True, blank=True)
    input_tokens = models.PositiveIntegerField(default=0)
    output_tokens = models.PositiveIntegerField(default=0)
    estimated_cost_microusd = models.PositiveIntegerField(default=0)
    error_category = models.CharField(max_length=64, null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    completed_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "translation"
        db_table = "translation_job"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "idempotency_key"],
                name="uniq_user_translation_idempotency_key",
            )
        ]


class TranslationQuotaLedger(models.Model):
    """Zone B per-user monthly token & cost ledger for translation quota enforcement."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="translation_quota_ledgers"
    )
    period_key = models.CharField(max_length=16)
    input_tokens = models.BigIntegerField(default=0)
    output_tokens = models.BigIntegerField(default=0)
    estimated_cost_microusd = models.BigIntegerField(default=0)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "translation"
        db_table = "translation_quota_ledger"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "period_key"],
                name="uniq_user_translation_quota_period",
            )
        ]

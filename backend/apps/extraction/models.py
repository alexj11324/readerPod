import uuid

from django.db import models

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle


class TranscriptDocument(models.Model):
    class SourceKind(models.TextChoices):
        MANUAL_CAPTION = "manual_caption", "Manual Caption"
        AUTO_CAPTION = "auto_caption", "Auto Caption"
        RSS_TRANSCRIPT = "rss_transcript", "Creator RSS Transcript"
        AUTHORIZED_PROVIDER = "authorized_provider", "Authorized Provider"
        STT = "stt", "STT Fallback"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    article = models.ForeignKey(CanonicalArticle, on_delete=models.CASCADE, related_name="transcripts")
    audio_language = models.CharField(max_length=16, default="en")
    transcript_language = models.CharField(max_length=16, default="en")
    source_kind = models.CharField(max_length=32, choices=SourceKind.choices)
    is_translated_track = models.BooleanField(default=False)
    audio_version_hash = models.CharField(max_length=64, blank=True, default="")
    r2_transcript_key = models.TextField()
    visibility_zone = models.CharField(
        max_length=16,
        choices=CanonicalArticle.VisibilityZone.choices,
        default=CanonicalArticle.VisibilityZone.PUBLIC,
    )
    owner_user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, null=True, blank=True, related_name="private_transcripts"
    )
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        db_table = "extraction_transcript_document"


class ImportJob(models.Model):
    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        FETCHING = "fetching", "Fetching"
        PARSING = "parsing", "Parsing"
        COMPLETED = "completed", "Completed"
        FALLBACK = "fallback", "Fallback"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    idempotency_key = models.CharField(max_length=128, db_index=True)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="import_jobs")
    submitted_url = models.TextField()
    source_type = models.CharField(
        max_length=24, choices=CanonicalArticle.SourceType.choices, default=CanonicalArticle.SourceType.WEB
    )
    provider_used = models.CharField(max_length=64, blank=True, default="")
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.QUEUED)
    retry_count = models.PositiveIntegerField(default=0)
    processing_started_at = models.DateTimeField(null=True, blank=True)
    error_category = models.CharField(max_length=64, blank=True, default="")
    latency_ms = models.PositiveIntegerField(null=True, blank=True)
    cost_units = models.FloatField(default=0.0)
    created_at = models.DateTimeField(auto_now_add=True)
    completed_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        db_table = "extraction_import_job"
        constraints = [
            models.UniqueConstraint(
                fields=["user", "idempotency_key"], name="uniq_user_import_idempotency_key"
            )
        ]


class LibraryOriginAttempt(models.Model):
    """Durable, per-owner grant for a single public Library source acquisition."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE)
    url_hash = models.CharField(max_length=64)
    idempotency_key = models.CharField(max_length=128)
    item = models.ForeignKey("library.LibraryItem", null=True, on_delete=models.CASCADE)
    job = models.ForeignKey(ImportJob, null=True, on_delete=models.SET_NULL)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        constraints = [
            models.UniqueConstraint(fields=["user", "url_hash"], name="uniq_library_origin_attempt_url"),
            models.UniqueConstraint(fields=["user", "idempotency_key"], name="uniq_library_origin_attempt_key"),
        ]

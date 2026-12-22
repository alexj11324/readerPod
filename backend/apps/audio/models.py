import uuid
from decimal import Decimal
from typing import ClassVar

from django.db import models
from django.db.models import Q

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle, LibraryItem


class Highlight(models.Model):
    """Locator-bound highlight, note anchor, or bookmark (Zone B)."""

    class Kind(models.TextChoices):
        HIGHLIGHT = "highlight", "Highlight"
        NOTE = "note", "Note"
        BOOKMARK = "bookmark", "Bookmark"

    class Color(models.TextChoices):
        YELLOW = "yellow", "Yellow"
        BLUE = "blue", "Blue"
        GREEN = "green", "Green"
        PINK = "pink", "Pink"
        PURPLE = "purple", "Purple"

    class ViewMode(models.TextChoices):
        ORIGINAL = "original", "Original"
        TRANSLATED = "translated", "Translated"
        BILINGUAL = "bilingual", "Bilingual"

    class Track(models.TextChoices):
        ORIGINAL = "original", "Original"
        TRANSLATION = "translation", "Translation"
        TRANSLATED = "translated", "Translated"

    class PresentationStyle(models.TextChoices):
        HIGHLIGHT = "highlight", "Highlight"
        UNDERLINE = "underline", "Underline"

    class SourceContext(models.TextChoices):
        READER = "reader", "Reader"
        WEB = "web", "Open Web"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="highlights")
    library_item = models.ForeignKey(
        LibraryItem, on_delete=models.CASCADE, related_name="highlights"
    )
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="highlights"
    )
    content_version = models.PositiveIntegerField(default=1)
    kind = models.CharField(max_length=16, choices=Kind.choices, default=Kind.HIGHLIGHT)
    start_locator_id = models.CharField(max_length=48, blank=True, default="", db_index=True)
    end_locator_id = models.CharField(max_length=48, blank=True, default="")
    start_offset = models.PositiveIntegerField(default=0)
    end_offset = models.PositiveIntegerField(default=0)
    quoted_text = models.TextField(blank=True, default="")
    prefix_context = models.CharField(max_length=128, blank=True, default="")
    suffix_context = models.CharField(max_length=128, blank=True, default="")
    note_body = models.TextField(blank=True, default="")
    color = models.CharField(max_length=16, choices=Color.choices, default=Color.YELLOW)
    view_language = models.CharField(max_length=16, default="en")
    view_mode = models.CharField(
        max_length=16, choices=ViewMode.choices, default=ViewMode.ORIGINAL
    )
    track = models.CharField(max_length=16, choices=Track.choices, default=Track.ORIGINAL)
    presentation_style = models.CharField(
        max_length=16, choices=PresentationStyle.choices, default=PresentationStyle.HIGHLIGHT
    )
    source_context = models.CharField(
        max_length=16, choices=SourceContext.choices, default=SourceContext.READER
    )
    web_selector_json = models.JSONField(default=dict, blank=True)
    idempotency_key = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    deleted_at = models.DateTimeField(null=True, blank=True, db_index=True)

    class Meta:
        app_label = "audio"
        db_table = "library_annotation"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["user", "library_item", "deleted_at"],
                name="idx_highlight_user_item_del",
            ),
            models.Index(
                fields=["user", "-updated_at"],
                name="idx_highlight_user_updated",
            ),
        ]

    def __str__(self) -> str:
        return f"{self.kind}:{self.start_locator_id} ({self.user_id})"


class AnnotationNote(models.Model):
    """Structured user note bound to a Highlight anchor (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    highlight = models.ForeignKey(
        Highlight, on_delete=models.CASCADE, related_name="notes"
    )
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="annotation_notes")
    library_item = models.ForeignKey(
        LibraryItem, on_delete=models.CASCADE, related_name="annotation_notes"
    )
    body = models.TextField(blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    deleted_at = models.DateTimeField(null=True, blank=True, db_index=True)

    class Meta:
        app_label = "audio"
        db_table = "audio_annotation_note"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["user", "library_item", "deleted_at"],
                name="idx_ann_note_user_item_del",
            ),
        ]

    def __str__(self) -> str:
        return f"Note({self.highlight_id}): {self.body[:40]}"


class AudioTrack(models.Model):
    """Synthesized Original or Translated TTS track for an article (Zone A or Zone C)."""

    class AudioMode(models.TextChoices):
        ORIGINAL = "original", "Original"
        TRANSLATED = "translated", "Translated"

    class VisibilityZone(models.TextChoices):
        PUBLIC = "public", "Zone A (Public)"
        PRIVATE = "private", "Zone C (Private)"

    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        SYNTHESIZING = "synthesizing", "Synthesizing"
        PARTIAL = "partial", "Partial"
        READY = "ready", "Ready"
        FAILED = "failed", "Failed"
        CANCELLED = "cancelled", "Cancelled"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="audio_tracks"
    )
    content_version = models.PositiveIntegerField(default=1)
    translation_version = models.PositiveIntegerField(null=True, blank=True)
    audio_mode = models.CharField(
        max_length=16, choices=AudioMode.choices, default=AudioMode.ORIGINAL
    )
    language = models.CharField(max_length=16, default="en")
    voice_id = models.CharField(max_length=64)
    provider_name = models.CharField(max_length=32)
    provider_version = models.CharField(max_length=32, default="v1")
    visibility_zone = models.CharField(
        max_length=16, choices=VisibilityZone.choices, default=VisibilityZone.PUBLIC
    )
    owner_user = models.ForeignKey(
        UserProfile,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="private_audio_tracks",
    )
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.QUEUED)
    total_segments = models.PositiveIntegerField(default=0)
    ready_segments = models.PositiveIntegerField(default=0)
    total_duration_ms = models.PositiveIntegerField(default=0)
    idempotency_key = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "audio"
        db_table = "audio_track"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=[
                    "article",
                    "content_version",
                    "translation_version",
                    "audio_mode",
                    "language",
                    "voice_id",
                    "provider_version",
                ],
                condition=Q(visibility_zone="public"),
                name="uniq_public_audio_track_key",
            ),
            models.UniqueConstraint(
                fields=[
                    "owner_user",
                    "article",
                    "content_version",
                    "translation_version",
                    "audio_mode",
                    "language",
                    "voice_id",
                    "provider_version",
                ],
                condition=Q(visibility_zone="private"),
                name="uniq_private_audio_track_key",
            ),
        ]

    def __str__(self) -> str:
        return f"AudioTrack({self.audio_mode}:{self.language}:{self.voice_id}:{self.status})"


class AudioSegment(models.Model):
    """Ordered block-aligned audio chunk with deterministic locator_id timestamp cues."""

    class AudioFormat(models.TextChoices):
        AAC = "aac", "AAC"
        MP3 = "mp3", "MP3"
        OPUS = "opus", "Opus"

    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        SYNTHESIZING = "synthesizing", "Synthesizing"
        READY = "ready", "Ready"
        FAILED = "failed", "Failed"
        CANCELLED = "cancelled", "Cancelled"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    track = models.ForeignKey(AudioTrack, on_delete=models.CASCADE, related_name="segments")
    segment_index = models.PositiveIntegerField()
    locator_ids = models.JSONField(default=list)
    r2_audio_key = models.TextField(null=True, blank=True)
    audio_format = models.CharField(
        max_length=16, choices=AudioFormat.choices, default=AudioFormat.AAC
    )
    duration_ms = models.PositiveIntegerField(default=0)
    char_count = models.PositiveIntegerField(default=0)
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.QUEUED)
    retry_count = models.PositiveIntegerField(default=0)
    error_code = models.CharField(max_length=64, null=True, blank=True)
    timestamp_cues = models.JSONField(default=list)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "audio"
        db_table = "audio_segment"
        ordering: ClassVar[list[str]] = ["segment_index"]
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["track", "segment_index"], name="uniq_audio_track_segment_index"
            ),
        ]

    def __str__(self) -> str:
        return f"AudioSegment({self.track_id}#{self.segment_index}:{self.status})"


class AudioQuotaLedger(models.Model):
    """Per-synthesis TTS quota, cache-hit, and cost telemetry ledger (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="audio_quota_entries"
    )
    track = models.ForeignKey(AudioTrack, on_delete=models.CASCADE, related_name="quota_entries")
    segment = models.ForeignKey(
        AudioSegment, on_delete=models.SET_NULL, null=True, blank=True, related_name="quota_entries"
    )
    provider_name = models.CharField(max_length=32)
    language = models.CharField(max_length=16)
    char_count = models.PositiveIntegerField(default=0)
    duration_ms = models.PositiveIntegerField(default=0)
    cache_hit = models.BooleanField(default=False)
    latency_ms = models.PositiveIntegerField(default=0)
    estimated_cost_usd = models.DecimalField(
        max_digits=10, decimal_places=6, default=Decimal("0.000000")
    )
    billing_period = models.CharField(max_length=7, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "audio"
        db_table = "audio_tts_usage_ledger"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["user", "billing_period", "cache_hit"],
                name="idx_audio_quota_user_period",
            ),
        ]


class AudioPlaybackQueueItem(models.Model):
    """Per-user ordered audio listening queue and resume position (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="audio_queue_items"
    )
    library_item = models.ForeignKey(
        LibraryItem, on_delete=models.CASCADE, related_name="audio_queue_items"
    )
    audio_mode = models.CharField(
        max_length=16, choices=AudioTrack.AudioMode.choices, default=AudioTrack.AudioMode.ORIGINAL
    )
    language = models.CharField(max_length=16, default="en")
    voice_id = models.CharField(max_length=64, null=True, blank=True)
    queue_order = models.FloatField(default=0.0, db_index=True)
    last_locator_id = models.CharField(max_length=48, null=True, blank=True)
    last_offset_ms = models.PositiveIntegerField(default=0)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "audio"
        db_table = "audio_playback_queue"
        ordering: ClassVar[list[str]] = ["queue_order"]
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "library_item"], name="uniq_user_audio_queue_item"
            ),
        ]

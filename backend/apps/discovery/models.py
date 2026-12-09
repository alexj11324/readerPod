import uuid
from typing import ClassVar

from django.db import models
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle


class DiscoverySource(models.Model):
    """Zone A compliant public discovery source (RSS/Atom, HN API, or Editorial Seed)."""

    class SourceKind(models.TextChoices):
        RSS = "rss", "RSS / Atom Feed"
        HN_API = "hn_api", "Hacker News Public API"
        EDITORIAL_SEED = "editorial_seed", "Editorial Seed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    source_kind = models.CharField(
        max_length=24, choices=SourceKind.choices, default=SourceKind.RSS
    )
    name = models.CharField(max_length=255)
    feed_url = models.TextField(unique=True)
    site_domain = models.CharField(max_length=255, db_index=True)
    default_topics = models.JSONField(default=list)
    language_hint = models.CharField(max_length=16, default="en")
    is_active = models.BooleanField(default=True, db_index=True)
    poll_interval_minutes = models.PositiveIntegerField(default=60)
    etag = models.CharField(max_length=255, null=True, blank=True)
    last_modified = models.CharField(max_length=255, null=True, blank=True)
    consecutive_failures = models.PositiveIntegerField(default=0)
    last_polled_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_source"

    def __str__(self) -> str:
        return f"[{self.source_kind}] {self.name}"


class CatalogItem(models.Model):
    """Zone A public catalog item eligible for Discover sections."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    article = models.OneToOneField(
        CanonicalArticle, on_delete=models.CASCADE, related_name="catalog_item"
    )
    source = models.ForeignKey(
        DiscoverySource,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="catalog_items",
    )
    canonical_url = models.TextField()
    url_hash = models.CharField(max_length=64, unique=True)
    title = models.TextField()
    summary = models.TextField(blank=True, default="")
    cover_image_url = models.TextField(null=True, blank=True)
    authors = models.JSONField(default=list)
    source_name = models.CharField(max_length=255)
    source_domain = models.CharField(max_length=255, db_index=True)
    detected_language = models.CharField(max_length=16, default="en", db_index=True)
    topics = models.JSONField(default=list)
    reading_time_minutes = models.PositiveIntegerField(default=5)
    published_at = models.DateTimeField(default=timezone.now, db_index=True)
    quality_score = models.FloatField(default=0.75, db_index=True)
    is_timeless_classic = models.BooleanField(default=False, db_index=True)
    is_dead_link = models.BooleanField(default=False, db_index=True)
    is_suppressed = models.BooleanField(default=False, db_index=True)
    last_checked_at = models.DateTimeField(null=True, blank=True)
    # Stored as float list for SQLite test parity & PlanetScale Postgres pgvector migration path
    embedding = models.JSONField(null=True, blank=True)
    embedding_model = models.CharField(max_length=128, blank=True, default="")
    embedding_updated_at = models.DateTimeField(null=True, blank=True, db_index=True)
    ranking_features = models.JSONField(default=dict, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_catalog_item"

    def clean(self) -> None:
        if self.article_id and (
            self.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC
            or self.article.access_state != CanonicalArticle.AccessState.PUBLIC_FULL
        ):
            raise ValueError(
                "Zone A integrity violation: CatalogItem requires a public_full Zone A article."
            )

    def save(self, *args, **kwargs) -> None:
        self.clean()
        super().save(*args, **kwargs)

    def __str__(self) -> str:
        return f"{self.title[:60]} ({self.source_domain})"


# Alias matching specs/002-discover-and-cold-start/data-model.md
DiscoveryCatalogItem = CatalogItem


class EditorialPick(models.Model):
    """Zone A curator-managed editorial placement for Top Picks or Timeless Classics."""

    class SectionKey(models.TextChoices):
        TOP_PICKS = "top_picks", "Top Picks"
        TIMELESS_CLASSICS = "timeless_classics", "Timeless Classics"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="editorial_picks"
    )
    section_key = models.CharField(
        max_length=32, choices=SectionKey.choices, default=SectionKey.TOP_PICKS, db_index=True
    )
    curator_note = models.CharField(max_length=200, blank=True, default="")
    priority = models.IntegerField(default=100)
    starts_at = models.DateTimeField(default=timezone.now, db_index=True)
    ends_at = models.DateTimeField(null=True, blank=True, db_index=True)
    is_active = models.BooleanField(default=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_editorial_pick"
        ordering: ClassVar[list[str]] = ["priority", "-starts_at"]


class ExternalTrendSignal(models.Model):
    """Zone A external trend signal (e.g., Hacker News public API)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="external_trend_signals"
    )
    provider = models.CharField(max_length=32, default="hacker_news", db_index=True)
    external_item_id = models.CharField(max_length=64)
    external_rank = models.PositiveIntegerField(default=1)
    external_score = models.IntegerField(default=0)
    captured_at = models.DateTimeField(default=timezone.now, db_index=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_external_trend_signal"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["provider", "external_item_id"],
                name="uniq_external_trend_provider_item",
            )
        ]


class PlatformEngagementSignal(models.Model):
    """Zone A non-PII aggregated engagement metrics with time-decay and min-threshold guard."""

    class WindowBucket(models.TextChoices):
        HOURS_24 = "24h", "24 Hours"
        DAYS_7 = "7d", "7 Days"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="engagement_signals"
    )
    window_bucket = models.CharField(
        max_length=16, choices=WindowBucket.choices, default=WindowBucket.HOURS_24
    )
    unique_valid_reads = models.PositiveIntegerField(default=0)
    unique_completions = models.PositiveIntegerField(default=0)
    unique_favorites = models.PositiveIntegerField(default=0)
    unique_highlights = models.PositiveIntegerField(default=0)
    unique_shares = models.PositiveIntegerField(default=0)
    unique_valid_listens = models.PositiveIntegerField(default=0)
    decayed_score = models.FloatField(default=0.0, db_index=True)
    meets_min_threshold = models.BooleanField(default=False, db_index=True)
    computed_at = models.DateTimeField(default=timezone.now)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_engagement_signal"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["catalog_item", "window_bucket"],
                name="uniq_engagement_catalog_window",
            )
        ]


class UserSignal(models.Model):
    """Zone B internal deduplicated engagement signal per (user, catalog_item, event_type)."""

    class EventType(models.TextChoices):
        VALID_READ = "valid_read", "Valid Read"
        COMPLETION = "completion", "Completion"
        FAVORITE = "favorite", "Favorite"
        HIGHLIGHT = "highlight", "Highlight"
        SHARE = "share", "Share"
        VALID_LISTEN = "valid_listen", "Valid Listen"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="discovery_signals")
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="user_signals"
    )
    event_type = models.CharField(max_length=24, choices=EventType.choices)
    dwell_seconds = models.PositiveIntegerField(null=True, blank=True)
    is_anomaly_flagged = models.BooleanField(default=False, db_index=True)
    created_at = models.DateTimeField(default=timezone.now, db_index=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_engagement_dedup"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "catalog_item", "event_type"],
                name="uniq_user_catalog_event_type",
            )
        ]


# Alias matching specs/002-discover-and-cold-start/data-model.md
EngagementEventDedup = UserSignal


class UserPreference(models.Model):
    """Zone B per-user Discover personalization settings and interest centroid."""

    user = models.OneToOneField(
        UserProfile,
        on_delete=models.CASCADE,
        primary_key=True,
        related_name="discovery_preference",
    )
    personalization_enabled = models.BooleanField(default=True)
    preferred_topics = models.JSONField(default=list)
    interest_embedding = models.JSONField(null=True, blank=True)
    last_reset_at = models.DateTimeField(null=True, blank=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_user_preference"


# Alias matching specs/002-discover-and-cold-start/data-model.md
UserDiscoveryPreference = UserPreference


class UserDiscoveryFeedback(models.Model):
    """Zone B per-user 'Not Interested' suppression rules (article, author, source, topic)."""

    class TargetType(models.TextChoices):
        ARTICLE = "article", "Article"
        AUTHOR = "author", "Author"
        SOURCE = "source", "Source"
        TOPIC = "topic", "Topic"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="discovery_feedback"
    )
    target_type = models.CharField(max_length=16, choices=TargetType.choices)
    target_value = models.CharField(max_length=255)
    feedback_kind = models.CharField(max_length=24, default="not_interested")
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_user_feedback"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["user", "target_type", "target_value"],
                name="uniq_user_feedback_target",
            )
        ]


class AuthorProfile(models.Model):
    """Zone A canonical author registry with attribution-safe avatar metadata."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    display_name = models.CharField(max_length=255, db_index=True)
    normalized_name = models.CharField(max_length=255, db_index=True)
    bio = models.TextField(blank=True, default="")
    personal_website = models.URLField(max_length=1000, blank=True, default="")
    primary_domain = models.CharField(max_length=255, blank=True, default="", db_index=True)
    same_as_urls = models.JSONField(default=list, blank=True)
    social_handles = models.JSONField(default=dict, blank=True)
    avatar_source_url = models.URLField(max_length=1000, blank=True, default="")
    avatar_r2_key = models.CharField(max_length=512, blank=True, default="")
    avatar_source = models.CharField(max_length=64, blank=True, default="")
    avatar_license = models.CharField(max_length=128, blank=True, default="")
    avatar_attribution = models.CharField(max_length=255, blank=True, default="")
    avatar_cache_allowed = models.BooleanField(default=False)
    feed_url = models.URLField(max_length=1000, blank=True, default="")
    identity_conflict = models.BooleanField(default=False, db_index=True)
    verified_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_author_profile"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["normalized_name", "primary_domain"],
                name="idx_author_norm_name_domain",
            ),
        ]

    def __str__(self) -> str:
        if self.primary_domain:
            return f"{self.display_name} ({self.primary_domain})"
        return self.display_name


class PublisherProfile(models.Model):
    """Zone A canonical publisher registry keyed by normalized domain."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    domain = models.CharField(max_length=255, unique=True, db_index=True)
    display_name = models.CharField(max_length=255)
    logo_source_url = models.URLField(max_length=1000, blank=True, default="")
    logo_r2_key = models.CharField(max_length=512, blank=True, default="")
    logo_source = models.CharField(max_length=64, blank=True, default="")
    logo_cache_allowed = models.BooleanField(default=False)
    feed_url = models.URLField(max_length=1000, blank=True, default="")
    verified_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_publisher_profile"

    def __str__(self) -> str:
        return f"{self.display_name} ({self.domain})"

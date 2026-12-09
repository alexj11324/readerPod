import uuid
from typing import ClassVar

from django.db import models
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle


class DiscoverySource(models.Model):
    """Zone A compliant public discovery source (RSS/Atom, HN API, Curated, Podcast Charts)."""

    class SourceKind(models.TextChoices):
        RSS = "rss", "RSS / Atom Feed"
        HN_API = "hn_api", "Hacker News Public API"
        EDITORIAL_SEED = "editorial_seed", "Editorial Seed"
        KAGI_SMALLWEB = "kagi_smallweb", "Kagi Small Web Atom"
        LOBSTERS_RSS = "lobsters_rss", "Lobsters RSS"
        CURATED_LIST = "curated_list", "Cross-Media Curated Feed"
        PODCAST_CHART = "podcast_chart", "Podcast Episodes Chart"
        X_RANKING_FEED = "x_ranking_feed", "X Articles Ranking Feed"
        SUBSTACK_CURATED = "substack_curated", "Substack Curated / Top Posts"
        MEDIUM_CURATED = "medium_curated", "Medium Topic Picks / RSS"

    class SourceCategory(models.TextChoices):
        X_ARTICLES = "x_articles", "X Articles"
        SUBSTACK = "substack", "Substack"
        MEDIUM = "medium", "Medium"
        CROSS_MEDIA_CURATED = "cross_media_curated", "Cross-Media Curated"
        TRADITIONAL_MEDIA = "traditional_media", "Traditional Media"
        INDEPENDENT_BLOG = "independent_blog", "Independent Blog"
        TECH_COMMUNITY = "tech_community", "Tech Community"
        PODCAST_EPISODES = "podcast_episodes", "Podcast Episodes"

    class LicenseStatus(models.TextChoices):
        VERIFIED_COMMERCIAL = "verified_commercial", "Verified Commercial License"
        VERIFIED_PUBLIC_FEED = "verified_public_feed", "Verified Public Feed / Free API"
        UNVERIFIED = "unverified", "Unverified (Disabled)"
        RESTRICTED = "restricted", "Restricted / Prohibited by Terms (Disabled)"

    class DisplayScope(models.TextChoices):
        METADATA_ONLY = "metadata_only", "Metadata & Link Only"
        METADATA_AND_EXCERPT = "metadata_and_excerpt", "Metadata & Publisher Excerpt"
        PUBLIC_FULL_AUTHORIZED = "public_full_authorized", "Public / Licensed Full Text"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    source_kind = models.CharField(
        max_length=24, choices=SourceKind.choices, default=SourceKind.RSS
    )
    source_category = models.CharField(
        max_length=32,
        choices=SourceCategory.choices,
        default=SourceCategory.INDEPENDENT_BLOG,
        db_index=True,
    )
    name = models.CharField(max_length=255)
    feed_url = models.TextField(unique=True)
    site_domain = models.CharField(max_length=255, db_index=True)
    default_topics = models.JSONField(default=list)
    language_hint = models.CharField(max_length=16, default="en")
    is_active = models.BooleanField(default=True, db_index=True)
    license_status = models.CharField(
        max_length=32,
        choices=LicenseStatus.choices,
        default=LicenseStatus.VERIFIED_PUBLIC_FEED,
        db_index=True,
    )
    license_evidence_url = models.URLField(max_length=1000, blank=True, default="")
    display_scope = models.CharField(
        max_length=32,
        choices=DisplayScope.choices,
        default=DisplayScope.METADATA_AND_EXCERPT,
    )
    discovery_method = models.CharField(max_length=64, blank=True, default="curated_directory")
    feed_verified_at = models.DateTimeField(null=True, blank=True)
    daily_candidate_budget = models.PositiveIntegerField(default=35)
    is_withdrawn = models.BooleanField(default=False, db_index=True)
    poll_interval_minutes = models.PositiveIntegerField(default=1440)
    etag = models.CharField(max_length=255, null=True, blank=True)
    last_modified = models.CharField(max_length=255, null=True, blank=True)
    consecutive_failures = models.PositiveIntegerField(default=0)
    last_polled_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    @property
    def is_collection_permitted(self) -> bool:
        """Fail-closed source gate: unknown/restricted/withdrawn sources NEVER collect."""
        return (
            self.is_active
            and not self.is_withdrawn
            and self.license_status
            in {
                self.LicenseStatus.VERIFIED_COMMERCIAL,
                self.LicenseStatus.VERIFIED_PUBLIC_FEED,
            }
        )

    class Meta:
        app_label = "discovery"
        db_table = "discovery_source"

    def __str__(self) -> str:
        return f"[{self.source_kind}] {self.name}"


class CatalogItem(models.Model):
    """Zone A public catalog item eligible for Discover sections (Discover V2)."""

    class ContentKind(models.TextChoices):
        ARTICLE = "article", "Web Article"
        X_ARTICLE = "x_article", "X Long Article"
        X_POST = "x_post", "X Post / Thread"
        PODCAST_EPISODE = "podcast_episode", "Podcast Episode"
        VIDEO = "video", "Video"

    class RightsState(models.TextChoices):
        METADATA_ONLY = "metadata_only", "Metadata Only"
        PUBLIC_OR_LICENSED_FULL = "public_or_licensed_full", "Public or Licensed Full Text"
        AUTHORIZED_PRIVATE_FULL = "authorized_private_full", "Authorized Private Full Text"
        PARTIAL_PREVIEW = "partial_preview", "Partial Preview"
        ACCESS_RESTRICTED = "access_restricted", "Access Restricted"
        TRANSIENT_ERROR = "transient_error", "Transient Error"
        WITHDRAWN = "withdrawn", "Withdrawn"

    class TriageAction(models.TextChoices):
        PASS = "pass", "Pass"
        DOWNRANK = "downrank", "Downrank"
        SUPPRESS_FROM_DISCOVER = "suppress_from_discover", "Suppress From Discover"
        UNCERTAIN = "uncertain", "Uncertain / Review"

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
    # Honest publish date (Issue #11 §3B): NULL when unknown; NEVER fabricate with ingestion time.
    published_at = models.DateTimeField(null=True, blank=True, db_index=True)
    discovered_at = models.DateTimeField(default=timezone.now, db_index=True)
    # Honest quality score (Issue #11 §3B/4B): NULL when unassessed; never fabricate 0.92.
    quality_score = models.FloatField(null=True, blank=True, db_index=True)
    quality_score_source = models.CharField(max_length=64, blank=True, default="")
    content_kind = models.CharField(
        max_length=24, choices=ContentKind.choices, default=ContentKind.ARTICLE, db_index=True
    )
    rights_state = models.CharField(
        max_length=32,
        choices=RightsState.choices,
        default=RightsState.METADATA_ONLY,
        db_index=True,
    )
    license_basis = models.CharField(max_length=128, blank=True, default="")
    content_hash = models.CharField(max_length=64, blank=True, default="", db_index=True)
    content_version = models.PositiveIntegerField(default=1)
    external_guid = models.CharField(max_length=255, blank=True, default="", db_index=True)
    audio_enclosure_url = models.URLField(max_length=1000, blank=True, default="")
    duration_seconds = models.PositiveIntegerField(null=True, blank=True)
    triage_action = models.CharField(
        max_length=32, choices=TriageAction.choices, default=TriageAction.PASS, db_index=True
    )
    canonical_duplicate_of = models.ForeignKey(
        "self",
        null=True,
        blank=True,
        on_delete=models.SET_NULL,
        related_name="semantic_duplicates",
    )
    event_cluster_id = models.CharField(max_length=64, blank=True, default="", db_index=True)
    is_timeless_classic = models.BooleanField(default=False, db_index=True)
    is_dead_link = models.BooleanField(default=False, db_index=True)
    is_suppressed = models.BooleanField(default=False, db_index=True)
    last_checked_at = models.DateTimeField(null=True, blank=True)
    # Legacy nullable columns kept for safe backward compatibility / rollback only (unused in Discover V2).
    embedding = models.JSONField(null=True, blank=True)
    embedding_model = models.CharField(max_length=128, blank=True, default="")
    embedding_updated_at = models.DateTimeField(null=True, blank=True, db_index=True)
    ranking_features = models.JSONField(default=dict, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_catalog_item"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["is_dead_link", "is_suppressed", "triage_action", "-published_at"],
                name="idx_catalog_active_pub",
            ),
            models.Index(
                fields=["detected_language", "content_kind", "-discovered_at"],
                name="idx_catalog_lang_kind_disc",
            ),
        ]

    def clean(self) -> None:
        if self.article_id:
            if self.article.visibility_zone != CanonicalArticle.VisibilityZone.PUBLIC:
                raise ValueError(
                    "Zone A integrity violation: CatalogItem requires a Zone A public article."
                )
            allowed_access = {
                CanonicalArticle.AccessState.PUBLIC_FULL,
                CanonicalArticle.AccessState.PAYWALL_PREVIEW,
            }
            if self.article.access_state not in allowed_access:
                raise ValueError(
                    "Zone A integrity violation: CatalogItem requires public_full or metadata-only paywall_preview."
                )
            if (
                self.article.access_state == CanonicalArticle.AccessState.PAYWALL_PREVIEW
                and self.rights_state == self.RightsState.PUBLIC_OR_LICENSED_FULL
            ):
                raise ValueError(
                    "Zone A integrity violation: paywall_preview article cannot be marked public_or_licensed_full."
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
    enrichment_layer = models.CharField(max_length=32, default="pending", db_index=True)
    enrichment_status = models.CharField(max_length=32, default="pending", db_index=True)
    last_enriched_at = models.DateTimeField(null=True, blank=True, db_index=True)
    article_count = models.PositiveIntegerField(default=0)
    fetched_page_urls = models.JSONField(default=list, blank=True)
    next_archive_urls = models.JSONField(default=list, blank=True)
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
    is_multi_author = models.BooleanField(default=False, db_index=True)
    rsshub_namespace = models.CharField(max_length=128, blank=True, default="")
    logo_source_url = models.URLField(max_length=1000, blank=True, default="")
    logo_r2_key = models.CharField(max_length=512, blank=True, default="")
    logo_source = models.CharField(max_length=64, blank=True, default="")
    logo_cache_allowed = models.BooleanField(default=False)
    brand_color_hex = models.CharField(max_length=16, blank=True, default="")
    brand_colors = models.JSONField(default=list, blank=True)
    brand_color_source = models.CharField(max_length=64, blank=True, default="")
    logo_svg_r2_key = models.CharField(max_length=512, blank=True, default="")
    logo_dark_r2_key = models.CharField(max_length=512, blank=True, default="")
    logo_dark_svg_r2_key = models.CharField(max_length=512, blank=True, default="")
    symbol_svg_r2_key = models.CharField(max_length=512, blank=True, default="")
    icon_r2_key = models.CharField(max_length=512, blank=True, default="")
    brand_description = models.TextField(blank=True, default="")
    brand_industry = models.CharField(max_length=128, blank=True, default="")
    social_links = models.JSONField(default=list, blank=True)
    firecrawl_attempted_at = models.DateTimeField(null=True, blank=True)
    feed_url = models.URLField(max_length=1000, blank=True, default="")
    verified_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_publisher_profile"

    def __str__(self) -> str:
        return f"{self.display_name} ({self.domain})"


class AuthorIdentity(models.Model):
    """Zone A per-domain/platform identity handle linking a canonical author across sites."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    author = models.ForeignKey(
        AuthorProfile, on_delete=models.CASCADE, related_name="identities"
    )
    domain = models.CharField(max_length=255, db_index=True)
    platform = models.CharField(max_length=32, default="web", db_index=True)
    profile_slug = models.CharField(max_length=255, blank=True, default="", db_index=True)
    profile_url = models.TextField(blank=True, default="")
    profile_url_hash = models.CharField(max_length=64, blank=True, default="", db_index=True)
    rsshub_route = models.CharField(max_length=512, blank=True, default="")
    feed_url = models.TextField(blank=True, default="")
    verified_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_author_identity"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["domain", "profile_url_hash"],
                condition=~models.Q(profile_url_hash=""),
                name="uniq_author_identity_domain_url_hash",
            ),
        ]
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["domain", "profile_slug"],
                name="idx_author_id_dom_slug",
            ),
        ]

    def __str__(self) -> str:
        return f"{self.author.display_name} @ {self.domain} ({self.platform})"


class AuthorArticle(models.Model):
    """Zone A canonical bibliography entry persisted in the Author Registry SSOT."""

    class ContentKind(models.TextChoices):
        ARTICLE = "article", "Article"
        PODCAST = "podcast", "Podcast"
        NEWSLETTER = "newsletter", "Newsletter"
        X_ARTICLE = "x_article", "X Article"
        VIDEO = "video", "Video"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    author = models.ForeignKey(
        AuthorProfile, on_delete=models.CASCADE, related_name="articles"
    )
    canonical_url = models.TextField()
    url_hash = models.CharField(max_length=64, db_index=True)
    title = models.TextField()
    summary = models.TextField(blank=True, default="")
    source_domain = models.CharField(max_length=255, db_index=True)
    source_name = models.CharField(max_length=255, blank=True, default="")
    content_kind = models.CharField(
        max_length=24,
        choices=ContentKind.choices,
        default=ContentKind.ARTICLE,
        db_index=True,
    )
    audio_url = models.TextField(blank=True, default="")
    cover_image_url = models.TextField(blank=True, default="")
    published_at = models.DateTimeField(null=True, blank=True, db_index=True)
    reading_time_minutes = models.PositiveIntegerField(default=5)
    acquisition_layer = models.CharField(max_length=32, default="rsshub", db_index=True)
    catalog_item = models.ForeignKey(
        CatalogItem,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="author_articles",
    )
    canonical_article = models.ForeignKey(
        CanonicalArticle,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="author_articles",
    )
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_author_article"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["author", "url_hash"],
                name="uniq_author_article_author_url_hash",
            ),
        ]
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["author", "-published_at"],
                name="idx_author_article_pub",
            ),
            models.Index(
                fields=["author", "content_kind", "-published_at"],
                name="idx_author_art_kind_pub",
            ),
        ]

    def __str__(self) -> str:
        return f"{self.title[:60]} ({self.author.display_name})"


class AuthorEnrichmentJob(models.Model):
    """Audit and idempotency ledger for two-layer Author Registry enrichment runs."""

    class Status(models.TextChoices):
        QUEUED = "queued", "Queued"
        RUNNING = "running", "Running"
        COMPLETED = "completed", "Completed"
        PARTIAL = "partial", "Partial"
        FAILED = "failed", "Failed"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    author = models.ForeignKey(
        AuthorProfile,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="enrichment_jobs",
    )
    requested_name = models.CharField(max_length=255, blank=True, default="")
    requested_domain = models.CharField(max_length=255, blank=True, default="", db_index=True)
    requested_article_url = models.TextField(blank=True, default="")
    status = models.CharField(
        max_length=24, choices=Status.choices, default=Status.QUEUED, db_index=True
    )
    layer_used = models.CharField(max_length=32, blank=True, default="")
    firecrawl_endpoints_used = models.JSONField(default=list, blank=True)
    articles_discovered = models.PositiveIntegerField(default=0)
    error_message = models.TextField(blank=True, default="")
    idempotency_key = models.CharField(max_length=160, unique=True)
    started_at = models.DateTimeField(null=True, blank=True)
    completed_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True, db_index=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_author_enrichment_job"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["requested_domain", "status", "-created_at"],
                name="idx_author_enrich_dom_stat",
            ),
        ]

    def __str__(self) -> str:
        return f"[{self.status}] {self.requested_name or self.requested_domain} ({self.layer_used or 'pending'})"


class CuratorProfile(models.Model):
    """Zone A public curator / recommender directory with verifiable provenance URL."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    slug = models.CharField(max_length=128, unique=True, db_index=True)
    display_name = models.CharField(max_length=255)
    homepage_url = models.URLField(max_length=1000, blank=True, default="")
    evidence_url = models.URLField(max_length=1000, blank=True, default="")
    topics = models.JSONField(default=list, blank=True)
    is_active = models.BooleanField(default=True, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_curator_profile"

    def __str__(self) -> str:
        return f"{self.display_name} ({self.slug})"


class ArticleDiscoveryEvidence(models.Model):
    """Zone A provenance linking a CatalogItem to each source/curator/daily run that surfaced it."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="discovery_evidence"
    )
    source = models.ForeignKey(
        DiscoverySource,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="discovery_evidence",
    )
    curator = models.ForeignKey(
        CuratorProfile,
        on_delete=models.SET_NULL,
        null=True,
        blank=True,
        related_name="discovery_evidence",
    )
    daily_run_date = models.CharField(max_length=16, db_index=True)
    source_rank = models.PositiveIntegerField(null=True, blank=True)
    external_score = models.IntegerField(null=True, blank=True)
    evidence_url = models.TextField(blank=True, default="")
    captured_at = models.DateTimeField(default=timezone.now, db_index=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_article_evidence"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(
                fields=["catalog_item", "source", "daily_run_date"],
                name="uniq_article_source_daily_evidence",
            )
        ]


class ArticleDecision(models.Model):
    """Persisted TypeSafe Jev structured decision per (article version, evidence level, question set)."""

    class EvidenceLevel(models.TextChoices):
        METADATA_ONLY = "metadata_only", "Metadata Only"
        EXCERPT = "excerpt", "Excerpt / Description"
        FULL_TEXT = "full_text", "Full Authorized Text"

    class DecisionStatus(models.TextChoices):
        COMPLETED = "completed", "Completed"
        FAILED = "failed", "Failed"
        SKIPPED_BUDGET = "skipped_budget", "Skipped (Budget Cap)"
        UNCONFIGURED = "unconfigured", "Skipped (Unconfigured)"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    catalog_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="jev_decisions"
    )
    idempotency_key = models.CharField(max_length=160, unique=True)
    content_hash = models.CharField(max_length=64, db_index=True)
    content_version = models.PositiveIntegerField(default=1)
    visibility_scope = models.CharField(max_length=32, default="zone_a_public", db_index=True)
    evidence_level = models.CharField(
        max_length=24, choices=EvidenceLevel.choices, default=EvidenceLevel.EXCERPT
    )
    evidence_hash = models.CharField(max_length=64, db_index=True)
    model_id = models.CharField(max_length=64, default="jev-1.14.0")
    question_set_version = models.CharField(max_length=64, default="article_intel_v1")
    answers_json = models.JSONField(default=dict)
    composite_score = models.FloatField(null=True, blank=True, db_index=True)
    triage_action = models.CharField(
        max_length=32,
        choices=CatalogItem.TriageAction.choices,
        default=CatalogItem.TriageAction.PASS,
        db_index=True,
    )
    primary_topic = models.CharField(max_length=64, blank=True, default="", db_index=True)
    secondary_topics = models.JSONField(default=list)
    content_type = models.CharField(max_length=64, blank=True, default="")
    audience_depth = models.CharField(max_length=32, blank=True, default="")
    timeliness_type = models.CharField(max_length=32, blank=True, default="")
    input_tokens = models.PositiveIntegerField(default=0)
    output_tokens = models.PositiveIntegerField(default=0)
    estimated_cost_usd = models.FloatField(default=0.0)
    status = models.CharField(
        max_length=24, choices=DecisionStatus.choices, default=DecisionStatus.COMPLETED
    )
    request_correlation_id = models.CharField(max_length=64, blank=True, default="")
    manually_overridden = models.BooleanField(default=False)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_article_decision"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["catalog_item", "content_version", "question_set_version"],
                name="idx_decision_item_ver_qset",
            )
        ]


class ArticlePairRelation(models.Model):
    """Persisted TypeSafe Jev pair judgement for semantic dedup (undirected) and related value (directed)."""

    class DirectionMode(models.TextChoices):
        UNDIRECTED_DEDUP = "undirected_dedup", "Undirected Semantic Dedup"
        DIRECTED_RELATED = "directed_related", "Directed Related / Complementary"

    class RelationChoice(models.TextChoices):
        DUPLICATE = "duplicate", "Substantive Duplicate"
        SAME_EVENT = "same_event", "Same Event, Distinct Coverage"
        COMPLEMENTARY = "complementary", "Complementary / Adds New Info"
        SAME_TOPIC = "same_topic", "Same Topic, Different Story"
        UNRELATED = "unrelated", "Unrelated"
        UNKNOWN = "unknown", "Unknown / Insufficient Evidence"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    source_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="outgoing_pair_relations"
    )
    target_item = models.ForeignKey(
        CatalogItem, on_delete=models.CASCADE, related_name="incoming_pair_relations"
    )
    direction_mode = models.CharField(
        max_length=24, choices=DirectionMode.choices, default=DirectionMode.UNDIRECTED_DEDUP
    )
    pair_key = models.CharField(max_length=180, unique=True)
    relation_choice = models.CharField(
        max_length=24, choices=RelationChoice.choices, default=RelationChoice.UNKNOWN, db_index=True
    )
    same_event_prob = models.FloatField(default=0.0)
    adds_new_info_prob = models.FloatField(default=0.0)
    insufficient_evidence_prob = models.FloatField(default=0.0)
    relation_confidence = models.FloatField(default=0.0)
    validated_duplicate = models.BooleanField(default=False, db_index=True)
    related_score = models.FloatField(default=0.0, db_index=True)
    model_id = models.CharField(max_length=64, default="jev-1.14.0")
    question_set_version = models.CharField(max_length=64, default="pair_dedup_v1")
    input_tokens = models.PositiveIntegerField(default=0)
    estimated_cost_usd = models.FloatField(default=0.0)
    answers_json = models.JSONField(default=dict)
    manually_overridden = models.BooleanField(default=False)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_article_pair_relation"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["source_item", "direction_mode", "-related_score"],
                name="idx_pair_src_dir_score",
            )
        ]


class DiscoverRecommendationSnapshot(models.Model):
    """Persisted per-user/anonymous recommendation feed snapshot invalidated on preference/feedback changes."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile,
        on_delete=models.CASCADE,
        null=True,
        blank=True,
        related_name="discover_snapshots",
    )
    snapshot_scope_key = models.CharField(max_length=160, unique=True)
    interest_version = models.CharField(max_length=64, default="v1")
    policy_version = models.CharField(max_length=64, default="discover_v2")
    catalog_version = models.CharField(max_length=64, default="v1")
    ranking_engine = models.CharField(max_length=64, default="sql_rules_hybrid")
    payload_json = models.JSONField(default=dict)
    is_invalidated = models.BooleanField(default=False, db_index=True)
    generated_at = models.DateTimeField(default=timezone.now, db_index=True)
    expires_at = models.DateTimeField(db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_recommendation_snapshot"


class DiscoverDailyRunLedger(models.Model):
    """Audit ledger for each 24h Discover daily run — proves zero background generative AI & tracks spend."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    run_date = models.CharField(max_length=16, unique=True, db_index=True)
    status = models.CharField(max_length=24, default="completed")
    sources_eligible = models.PositiveIntegerField(default=0)
    sources_synced = models.PositiveIntegerField(default=0)
    sources_skipped_license = models.PositiveIntegerField(default=0)
    sources_not_modified = models.PositiveIntegerField(default=0)
    sources_failed = models.PositiveIntegerField(default=0)
    raw_candidates = models.PositiveIntegerField(default=0)
    items_created = models.PositiveIntegerField(default=0)
    items_deduplicated_exact = models.PositiveIntegerField(default=0)
    items_deduplicated_semantic = models.PositiveIntegerField(default=0)
    jev_calls = models.PositiveIntegerField(default=0)
    jev_skipped_duplicate = models.PositiveIntegerField(default=0)
    jev_input_tokens = models.PositiveIntegerField(default=0)
    jev_estimated_cost_usd = models.FloatField(default=0.0)
    # Explicit Zero-Background-AI Release Gate Counters (MUST remain 0 across 7-day gate!)
    translation_calls = models.PositiveIntegerField(default=0)
    summary_calls = models.PositiveIntegerField(default=0)
    tts_calls = models.PositiveIntegerField(default=0)
    stt_calls = models.PositiveIntegerField(default=0)
    embedding_calls = models.PositiveIntegerField(default=0)
    google_ranking_calls = models.PositiveIntegerField(default=0)
    paid_search_calls = models.PositiveIntegerField(default=0)
    paid_x_api_calls = models.PositiveIntegerField(default=0)
    per_source_metrics = models.JSONField(default=dict, blank=True)
    started_at = models.DateTimeField(default=timezone.now)
    completed_at = models.DateTimeField(null=True, blank=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_daily_run_ledger"


class ProviderCallLedger(models.Model):
    """Unified billing & request-trace ledger for Discover V2 provider calls and $5/mo Jev hard cap."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    provider = models.CharField(max_length=64, db_index=True)
    model_id = models.CharField(max_length=128, blank=True, default="")
    task_kind = models.CharField(max_length=64, db_index=True)
    budget_bucket = models.CharField(max_length=32, default="discover_shared", db_index=True)
    billing_month = models.CharField(max_length=7, db_index=True)
    input_tokens = models.PositiveIntegerField(default=0)
    output_tokens = models.PositiveIntegerField(default=0)
    estimated_cost_usd = models.FloatField(default=0.0)
    latency_ms = models.PositiveIntegerField(default=0)
    http_status = models.PositiveIntegerField(default=200)
    succeeded = models.BooleanField(default=True)
    error_code = models.CharField(max_length=64, blank=True, default="")
    request_correlation_id = models.CharField(max_length=64, blank=True, default="")
    created_at = models.DateTimeField(auto_now_add=True, db_index=True)

    class Meta:
        app_label = "discovery"
        db_table = "discovery_provider_call_ledger"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["provider", "budget_bucket", "billing_month"],
                name="idx_ledger_prov_bucket_mo",
            )
        ]

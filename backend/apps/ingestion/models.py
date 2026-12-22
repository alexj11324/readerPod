import uuid

from django.db import models

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle


class FeedSource(models.Model):
    class RouteKind(models.TextChoices):
        DIRECT = "direct", "Direct"
        RSSHUB = "rsshub", "RSSHub"

    class EffectiveTier(models.TextChoices):
        FREE = "free", "Free"
        PRO = "pro", "Pro"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    canonical_feed_url = models.TextField(unique=True)
    title = models.CharField(max_length=255, blank=True, default="")
    site_url = models.TextField(blank=True, default="")
    route_kind = models.CharField(
        max_length=16,
        choices=RouteKind.choices,
        default=RouteKind.DIRECT,
        db_default=RouteKind.DIRECT,
    )
    effective_tier = models.CharField(
        max_length=16,
        choices=EffectiveTier.choices,
        default=EffectiveTier.FREE,
        db_default=EffectiveTier.FREE,
    )
    direct_fallback_url = models.TextField(blank=True, default="", db_default="")
    etag = models.CharField(max_length=255, blank=True, default="")
    last_modified = models.CharField(max_length=255, blank=True, default="")
    poll_interval_minutes = models.PositiveIntegerField(default=60)
    next_poll_at = models.DateTimeField(null=True, blank=True, db_index=True)
    consecutive_failures = models.PositiveIntegerField(default=0)
    last_error_code = models.CharField(max_length=64, blank=True, default="")
    last_polled_at = models.DateTimeField(null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        db_table = "ingestion_feed_source"

    def __str__(self) -> str:
        return self.title or self.canonical_feed_url


class FeedSourceArticle(models.Model):
    """Strong foreign-key attribution linking a FeedSource to its Zone A CanonicalArticles."""

    id = models.BigAutoField(primary_key=True)
    feed = models.ForeignKey(
        FeedSource,
        on_delete=models.CASCADE,
        related_name="feed_articles",
        db_index=False,
    )
    article = models.ForeignKey(
        CanonicalArticle,
        on_delete=models.CASCADE,
        related_name="feed_source_links",
    )
    published_at = models.DateTimeField(null=True, blank=True)
    discovered_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        db_table = "ingestion_feed_source_article"
        constraints = [
            models.UniqueConstraint(
                fields=["feed", "article"],
                name="uniq_feed_source_article",
            ),
        ]

    def __str__(self) -> str:
        return f"{self.feed_id} -> {self.article_id}"


class FeedSubscription(models.Model):
    class Status(models.TextChoices):
        ACTIVE = "active", "Active"
        PAUSED = "paused", "Paused"
        ERROR = "error", "Error"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(UserProfile, on_delete=models.CASCADE, related_name="feed_subscriptions")
    feed = models.ForeignKey(FeedSource, on_delete=models.CASCADE, related_name="subscriptions")
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.ACTIVE)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        db_table = "ingestion_feed_subscription"
        constraints = [
            models.UniqueConstraint(fields=["user", "feed"], name="uniq_user_feed_subscription"),
        ]

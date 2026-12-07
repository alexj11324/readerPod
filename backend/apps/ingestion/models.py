import uuid

from django.db import models

from apps.accounts.models import UserProfile


class FeedSource(models.Model):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    canonical_feed_url = models.TextField(unique=True)
    title = models.CharField(max_length=255, blank=True, default="")
    site_url = models.TextField(blank=True, default="")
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

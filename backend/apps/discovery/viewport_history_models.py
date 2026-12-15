from django.db import models


class DiscoverViewportScope(models.Model):
    reader = models.ForeignKey("accounts.UserProfile", on_delete=models.CASCADE)
    scope_digest = models.CharField(max_length=64)
    is_active = models.BooleanField(default=True)

    class Meta:
        app_label = "discovery"
        constraints = [
            models.UniqueConstraint(fields=("reader", "scope_digest"), name="discover_view_scope_unique"),
        ]


class DiscoverViewportFact(models.Model):
    scope = models.ForeignKey(DiscoverViewportScope, on_delete=models.CASCADE)
    work_key = models.CharField(max_length=32)
    first_shown_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "discovery"
        constraints = [
            models.UniqueConstraint(fields=("scope", "work_key"), name="discover_view_fact_unique"),
        ]

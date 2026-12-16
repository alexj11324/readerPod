"""Private per-owner preference epoch and immutable accepted operation receipts."""

from typing import ClassVar

from django.db import models


class DiscoverPreferenceEpoch(models.Model):
    user = models.OneToOneField("accounts.UserProfile", on_delete=models.CASCADE, primary_key=True)
    reset_epoch = models.UUIDField()
    revision = models.PositiveBigIntegerField()

    class Meta:
        app_label = "discovery"
        db_table = "discover_preference_epoch"


class DiscoverPreferenceCommand(models.Model):
    user = models.ForeignKey("accounts.UserProfile", on_delete=models.CASCADE)
    operation_id = models.UUIDField()
    intent_sha256 = models.CharField(max_length=64)
    applied_revision = models.PositiveBigIntegerField()
    applied_reset_epoch = models.UUIDField()

    class Meta:
        app_label = "discovery"
        db_table = "discover_preference_command"
        constraints: ClassVar[list[models.BaseConstraint]] = [
            models.UniqueConstraint(fields=["user", "operation_id"], name="discover_preference_owner_operation"),
        ]

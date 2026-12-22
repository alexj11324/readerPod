import uuid

from django.db import models


class UserProfile(models.Model):
    """Internal ReaderPod user decoupled from external auth vendor (ADR 0003)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    clerk_user_id = models.CharField(max_length=128, unique=True, db_index=True)
    email = models.EmailField(max_length=255, blank=True, default="", db_index=True)
    preferred_read_lang = models.CharField(max_length=16, default="zh-Hans")
    preferred_audio_lang = models.CharField(max_length=16, default="zh-Hans")
    pro_entitlement_active = models.BooleanField(default=False)
    trial_expires_at = models.DateTimeField(null=True, blank=True)
    # Existing rows (including legacy clients) are returning owners without a backfill.
    onboarding_pending = models.BooleanField(default=False, db_default=False)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    class Meta:
        db_table = "accounts_user"

    def __str__(self) -> str:
        return f"{self.clerk_user_id} ({self.email or 'no-email'})"

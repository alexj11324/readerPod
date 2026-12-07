import uuid
from decimal import Decimal
from typing import ClassVar

from django.db import models

from apps.accounts.models import UserProfile
from apps.library.models import CanonicalArticle, LibraryItem


class CoReaderThread(models.Model):
    """Per-user Zone B Co-Reader conversation scoped to a LibraryItem & content_version."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="co_reader_threads"
    )
    library_item = models.ForeignKey(
        LibraryItem, on_delete=models.CASCADE, related_name="co_reader_threads"
    )
    article = models.ForeignKey(
        CanonicalArticle, on_delete=models.CASCADE, related_name="co_reader_threads"
    )
    content_version = models.PositiveIntegerField(default=1)
    title = models.CharField(max_length=255, blank=True, default="")
    allow_external_context = models.BooleanField(default=True)
    idempotency_key = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)
    deleted_at = models.DateTimeField(null=True, blank=True, db_index=True)

    class Meta:
        app_label = "ai_companion"
        db_table = "ai_companion_thread"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["user", "library_item", "deleted_at", "-updated_at"],
                name="idx_cr_thread_user_item",
            ),
        ]

    def __str__(self) -> str:
        return f"CoReaderThread({self.id}:{self.title[:40]})"


class CoReaderMessage(models.Model):
    """User prompt or grounded assistant message with verified locator_id citations (Zone B)."""

    class Role(models.TextChoices):
        USER = "user", "User"
        ASSISTANT = "assistant", "Assistant"

    class ActionKind(models.TextChoices):
        QA = "qa", "Q&A"
        EXPLAIN_TERM = "explain_term", "Explain Term"
        BACKGROUND = "background", "Background Context"
        FOLLOWUP = "followup", "Follow-up"

    class Status(models.TextChoices):
        STREAMING = "streaming", "Streaming"
        COMPLETED = "completed", "Completed"
        CANCELLED = "cancelled", "Cancelled"
        FAILED = "failed", "Failed"

    class VerificationStatus(models.TextChoices):
        ALL_VERIFIED = "all_verified", "All Verified"
        STRIPPED_INVALID = "stripped_invalid", "Stripped Invalid"
        NO_CITATIONS = "no_citations", "No Citations"
        NOT_APPLICABLE = "not_applicable", "Not Applicable"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    thread = models.ForeignKey(
        CoReaderThread, on_delete=models.CASCADE, related_name="messages"
    )
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="co_reader_messages"
    )
    role = models.CharField(max_length=16, choices=Role.choices)
    action_kind = models.CharField(
        max_length=24, choices=ActionKind.choices, default=ActionKind.QA
    )
    response_language = models.CharField(max_length=16, default="en")
    selected_locator_ids = models.JSONField(default=list)
    selected_quote = models.TextField(blank=True, default="")
    content_markdown = models.TextField(blank=True, default="")
    answer_sections = models.JSONField(default=list)
    citations = models.JSONField(default=list)
    external_sources = models.JSONField(default=list)
    status = models.CharField(max_length=16, choices=Status.choices, default=Status.COMPLETED)
    verification_status = models.CharField(
        max_length=24,
        choices=VerificationStatus.choices,
        default=VerificationStatus.NOT_APPLICABLE,
    )
    stripped_citation_count = models.PositiveIntegerField(default=0)
    error_code = models.CharField(max_length=64, null=True, blank=True)
    idempotency_key = models.CharField(max_length=128, null=True, blank=True, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "ai_companion"
        db_table = "ai_companion_message"
        ordering: ClassVar[list[str]] = ["created_at"]
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["thread", "created_at"],
                name="idx_cr_msg_thread_created",
            ),
            models.Index(
                fields=["user", "idempotency_key"],
                name="idx_cr_msg_user_idem",
            ),
        ]

    def __str__(self) -> str:
        return f"CoReaderMessage({self.role}:{self.status}:{self.verification_status})"


class CoReaderUsageLedger(models.Model):
    """Per-message Co-Reader token, latency, citation-stripping & USD cost telemetry (Zone B)."""

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.ForeignKey(
        UserProfile, on_delete=models.CASCADE, related_name="co_reader_usage_entries"
    )
    thread = models.ForeignKey(
        CoReaderThread, on_delete=models.CASCADE, related_name="usage_entries"
    )
    message = models.ForeignKey(
        CoReaderMessage, on_delete=models.CASCADE, related_name="usage_entries"
    )
    gateway_provider = models.CharField(max_length=32, default="cloudflare-ai-gateway")
    gateway_model = models.CharField(max_length=64, default="default")
    prompt_tokens = models.PositiveIntegerField(default=0)
    completion_tokens = models.PositiveIntegerField(default=0)
    ttft_ms = models.PositiveIntegerField(null=True, blank=True)
    latency_ms = models.PositiveIntegerField(default=0)
    stripped_citations = models.PositiveIntegerField(default=0)
    external_retrieval_used = models.BooleanField(default=False)
    estimated_cost_usd = models.DecimalField(
        max_digits=10, decimal_places=6, default=Decimal("0.000000")
    )
    billing_period = models.CharField(max_length=7, db_index=True)
    created_at = models.DateTimeField(auto_now_add=True)

    class Meta:
        app_label = "ai_companion"
        db_table = "ai_companion_usage_ledger"
        indexes: ClassVar[list[models.Index]] = [
            models.Index(
                fields=["user", "billing_period"],
                name="idx_cr_usage_user_period",
            ),
        ]

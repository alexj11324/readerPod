"""Daily coverage facts and confirmed owner decisions in the existing run ledger."""

import json
from datetime import date
from hashlib import sha256
from typing import Annotated, Literal
from uuid import UUID

from django.db import transaction
from django.utils import timezone
from ninja import Schema
from pydantic import Field, model_validator

from apps.discovery.models import DiscoverDailyRunLedger, DiscoverySource
from apps.discovery.registry import is_valid_publisher_domain, normalize_domain

REVIEW_METRICS_KEY = "publisher_source_reviews_v1"


class PublisherCaptureEvidence(Schema):
    publisher: str = Field(min_length=3, max_length=253)
    sources: int = Field(ge=1, strict=True)
    durable_captured_distinct: int | None = Field(ge=0, strict=True)
    incomplete_source_observations: int = Field(ge=0, strict=True)
    status: Literal["intake_unconfirmed", "captured", "observation_incomplete", "zero_captured"]
    dispositions: dict[
        Literal["not_attempted", "unavailable", "invalid_feed", "conditional_unchanged",
                "verified_empty_feed", "sampled", "parsed"],
        Annotated[int, Field(ge=1, strict=True)],
    ] = Field(default_factory=dict)

    @model_validator(mode="after")
    def check_evidence(self):
        count = self.durable_captured_distinct
        expected = (
            "intake_unconfirmed" if count is None else "captured" if count > 0
            else "observation_incomplete" if self.incomplete_source_observations else "zero_captured"
        )
        if (
            not is_valid_publisher_domain(self.publisher)
            or normalize_domain(self.publisher) != self.publisher
            or self.incomplete_source_observations > self.sources
            or (self.dispositions and sum(self.dispositions.values()) != self.sources)
            or self.status != expected
        ):
            raise ValueError("Invalid publisher capture evidence.")
        return self


class SourceCaptureEvidence(Schema):
    outbox_fingerprint: str = Field(pattern=r"^[a-f0-9]{64}$")
    publishers: list[PublisherCaptureEvidence]

    @model_validator(mode="after")
    def check_exact_publishers(self):
        keys = {row.publisher for row in self.publishers}
        if len(keys) != len(self.publishers):
            raise ValueError("Duplicate publisher capture evidence.")
        return self


def preserve_source_reviews(incoming, current):
    if REVIEW_METRICS_KEY in current:
        return {**incoming, REVIEW_METRICS_KEY: current[REVIEW_METRICS_KEY]}
    return incoming


def current_source_review_evidence(ledger: DiscoverDailyRunLedger, publisher: str):
    snapshot = (ledger.per_source_metrics or {}).get("edge_snapshot") or {}
    evidence = snapshot.get("source_capture")
    if not isinstance(evidence, dict):
        return None
    parsed = SourceCaptureEvidence.model_validate(evidence)
    row = next((row for row in parsed.publishers if row.publisher == publisher), None)
    if row is None:
        enrolled = DiscoverySource.objects.filter(site_domain=publisher).exists()
        # This is evidence about the exact configured identity, never about
        # inferred aliases, and does not turn missing observation into zero.
        status = "publisher_unobserved" if enrolled else "no_exact_enrollment"
        coverage = {"publisher": publisher, "sources": None,
                    "durable_captured_distinct": None, "incomplete_source_observations": None, "status": status}
    else:
        coverage = row.model_dump(mode="json")
    facts = {"day": ledger.run_date, "outbox": parsed.outbox_fingerprint, **coverage}
    digest = sha256(json.dumps(facts, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    return {**facts, "digest": digest}


@transaction.atomic
def record_source_review(
    *, day: str, publisher: str, expected_evidence: str, action_id: UUID,
    verified_owner: str, approved_priorities: frozenset[str],
    reason: Literal["confirmed_zero_intake", "observation_incomplete"],
    action: Literal["check_source", "check_enrollment", "no_change"],
):
    """A trusted owner boundary must supply verified identity and approved priority.

    This internal reducer never modifies lifecycle/policy or contacts a source.
    Current evidence and the original completed review are deliberately separate.
    """
    if (day != date.fromisoformat(day).isoformat() or publisher not in approved_priorities
            or not is_valid_publisher_domain(publisher) or normalize_domain(publisher) != publisher):
        raise ValueError("Source review scope is not approved.")
    if not verified_owner or len(verified_owner) > 128 or action not in {"check_source", "check_enrollment", "no_change"}:
        raise ValueError("Invalid source review action.")
    ledger = DiscoverDailyRunLedger.objects.select_for_update().filter(run_date=day, status="completed").first()
    if not ledger:
        raise ValueError("No completed intake partition.")
    metrics = ledger.per_source_metrics or {}
    reviews = dict(metrics.get(REVIEW_METRICS_KEY) or {})
    decision = {
        "action_id": str(action_id), "owner": verified_owner, "evidence": expected_evidence,
        "reason": reason, "action": action,
    }
    previous = reviews.get(publisher)
    if previous:
        if all(previous.get(field) == value for field, value in decision.items()):
            return previous
        raise ValueError("This publisher/day has a confirmed review.")
    evidence = current_source_review_evidence(ledger, publisher)
    if evidence is None or evidence["digest"] != expected_evidence:
        raise ValueError("Source review requires exact current evidence.")
    status = evidence["status"]
    if not (
        (status == "zero_captured" and reason == "confirmed_zero_intake")
        or (status in {"observation_incomplete", "intake_unconfirmed", "publisher_unobserved", "no_exact_enrollment"}
            and reason == "observation_incomplete")
    ):
        raise ValueError("Review reason does not match the committed evidence.")
    result = {
        **decision, "reviewed_at": timezone.now().isoformat(), "observed_status": status,
        "observed_outbox": evidence["outbox"],
        "observed_captured_distinct": evidence["durable_captured_distinct"],
        "observed_dispositions": evidence.get("dispositions") or {},
    }
    reviews[publisher] = result
    ledger.per_source_metrics = {**metrics, REVIEW_METRICS_KEY: reviews}
    ledger.save(update_fields=["per_source_metrics"])
    return result

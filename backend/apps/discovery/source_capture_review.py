"""Daily coverage facts and confirmed owner decisions in the existing run ledger."""

import json
from collections import Counter
from datetime import date
from hashlib import sha256
from typing import Annotated, Literal
from uuid import UUID

from django.db import transaction
from django.db.models import Q
from django.utils import timezone
from ninja import Schema
from pydantic import Field, model_validator

from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    DiscoverDailyRunLedger,
    DiscoverySource,
)
from apps.discovery.public_metadata import directory_feed_key, feed_identity_key
from apps.discovery.registry import is_valid_publisher_domain, normalize_domain

REVIEW_METRICS_KEY = "publisher_source_reviews_v1"


CaptureDisposition = Literal[
    "not_attempted", "unavailable", "invalid_feed", "conditional_unchanged",
    "verified_empty_feed", "sampled", "parsed",
]


CaptureNotAttemptedReason = Literal["withdrawn", "paused", "policy_hold", "unverified", "budget_deferred", "unknown"]


class PublicationIndexEvidence(Schema):
    parsed: int = Field(ge=0, le=3, strict=True)
    partial: int = Field(ge=0, le=3, strict=True)
    malformed: int = Field(ge=0, le=3, strict=True)
    unavailable: int = Field(ge=0, le=3, strict=True)


class SourceCaptureSettlement(Schema):
    feed_ref: str = Field(pattern=r"^[a-f0-9]{64}$")
    disposition: CaptureDisposition
    raw_entries: int | None = Field(ge=0, strict=True)
    observed_distinct: int | None = Field(ge=0, strict=True)
    durable_captured_distinct: int | None = Field(ge=0, strict=True)
    index_evidence: PublicationIndexEvidence | None = None
    not_attempted_reason: CaptureNotAttemptedReason | None = None

    @property
    def observation_complete(self):
        return self.disposition == "verified_empty_feed" or (
            self.disposition == "parsed" and self.raw_entries is not None
            and self.raw_entries == self.observed_distinct
        )

    @model_validator(mode="after")
    def check_settlement(self):
        observed = self.observed_distinct
        count = self.durable_captured_distinct
        parsed = self.disposition in {"verified_empty_feed", "sampled", "parsed"}
        index = self.index_evidence
        if "not_attempted_reason" in self.model_fields_set and (
            self.disposition != "not_attempted" or self.not_attempted_reason is None
        ):
            raise ValueError("Invalid nonattempt reason.")
        if index is not None and (
            not 1 <= index.parsed + index.partial + index.malformed + index.unavailable <= 3
            or self.disposition != ("sampled" if index.parsed or index.partial else "unavailable")
            or self.raw_entries is not None
        ):
            raise ValueError("Invalid bounded index evidence.")
        if (
            (parsed != (observed is not None))
            or (not parsed and self.raw_entries is not None)
            or (self.disposition == "verified_empty_feed" and (self.raw_entries != 0 or observed != 0))
            or (self.raw_entries is not None and (observed or 0) > self.raw_entries)
            or (count is not None and count > (observed or 0))
        ):
            raise ValueError("Invalid source capture settlement.")
        return self


class PublisherCaptureEvidence(Schema):
    publisher: str = Field(min_length=3, max_length=253)
    sources: int = Field(ge=1, strict=True)
    durable_captured_distinct: int | None = Field(ge=0, strict=True)
    incomplete_source_observations: int = Field(ge=0, strict=True)
    status: Literal["intake_unconfirmed", "captured", "observation_incomplete", "zero_captured"]
    dispositions: dict[CaptureDisposition, Annotated[int, Field(ge=1, strict=True)]] = Field(min_length=1)
    receipts: list[SourceCaptureSettlement] = Field(min_length=1)

    @model_validator(mode="after")
    def check_evidence(self):
        count = self.durable_captured_distinct
        incomplete = sum(not row.observation_complete for row in self.receipts)
        captures = [row.durable_captured_distinct for row in self.receipts]
        capture_total = None if any(value is None for value in captures) else sum(value or 0 for value in captures)
        expected = (
            "intake_unconfirmed" if count is None else "captured" if count > 0
            else "observation_incomplete" if incomplete else "zero_captured"
        )
        if (
            not is_valid_publisher_domain(self.publisher)
            or normalize_domain(self.publisher) != self.publisher
            or self.sources != len(self.receipts)
            or len({row.feed_ref for row in self.receipts}) != self.sources
            or self.incomplete_source_observations != incomplete
            or count != capture_total
            or self.dispositions != dict(Counter(row.disposition for row in self.receipts))
            or self.status != expected
        ):
            raise ValueError("Invalid publisher capture evidence.")
        return self


class SourceCaptureEvidence(Schema):
    completion: Literal["items", "verified_empty"]
    outbox_fingerprint: str = Field(pattern=r"^[a-f0-9]{64}$")
    publishers: list[PublisherCaptureEvidence]

    @model_validator(mode="after")
    def check_exact_publishers(self):
        keys = {row.publisher for row in self.publishers}
        if not keys or len(keys) != len(self.publishers):
            raise ValueError("Missing or duplicate publisher capture evidence.")
        if self.completion == "verified_empty":
            sources = [receipt for pub in self.publishers for receipt in pub.receipts]
            if not any(row.disposition == "verified_empty_feed" for row in sources) or any(
                row.disposition not in {"verified_empty_feed", "not_attempted"}
                or row.durable_captured_distinct != 0 for row in sources
            ):
                raise ValueError("Verified empty intake must have complete known-empty source evidence.")
        return self


def capture_settlement_digest(day: str, capture: dict) -> str:
    return sha256(json.dumps([day, capture], sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()).hexdigest()


def preserve_source_reviews(incoming, current):
    if REVIEW_METRICS_KEY in current:
        return {**incoming, REVIEW_METRICS_KEY: current[REVIEW_METRICS_KEY]}
    return incoming


def discover_polling_source_rows():
    """Same candidate rows as the protected Worker polling states endpoint."""
    return DiscoverySource.objects.exclude(source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED).exclude(
        discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    )


def _directory_alias_ids(keys: set[str], *, include_active: bool) -> list[int]:
    if not keys:
        return []
    rows = discover_polling_source_rows()
    if not include_active:
        rows = rows.filter(Q(is_active=False) | Q(is_withdrawn=True))
    return [
        pk for pk, feed_url in rows.values_list("pk", "feed_url").iterator()
        if directory_feed_key(feed_url) in keys
    ]


def _locked_source_review_rows(labels: tuple[str, str], alias_ids: list[int]):
    # One lock pass in common order, including currently active peers. Lock
    # before reading lifecycle flags; dates/publisher labels can share peers.
    return list(
        discover_polling_source_rows().filter(Q(site_domain__in=labels) | Q(pk__in=alias_ids))
        .order_by("pk").select_for_update()
        .values_list("site_domain", "feed_url", "is_active", "is_withdrawn", "feed_verified_at")
    )


def _directory_keys(rows) -> set[str]:
    return {key for feed_url, *_ in rows if (key := directory_feed_key(feed_url))}


def current_source_review_evidence(ledger: DiscoverDailyRunLedger, publisher: str, *, lock_enrollment=False):
    snapshot = (ledger.per_source_metrics or {}).get("edge_snapshot") or {}
    evidence = snapshot.get("source_capture")
    if not isinstance(evidence, dict):
        return None
    parsed = SourceCaptureEvidence.model_validate(evidence)
    row = next((row for row in parsed.publishers if row.publisher == publisher), None)
    labels = (publisher, "www." + publisher)
    sources = discover_polling_source_rows().filter(site_domain__in=labels).order_by("pk")
    needs_aliases = row is not None and row.status == "zero_captured"
    negative_alias = False
    if lock_enrollment:
        preview_keys = (
            {key for feed_url in sources.values_list("feed_url", flat=True) if (key := directory_feed_key(feed_url))}
            if needs_aliases else set()
        )
        aliases = _directory_alias_ids(preview_keys, include_active=True)
        locked_rows = _locked_source_review_rows(labels, aliases)
        source_rows = [fields for label, *fields in locked_rows if label in labels]
        if needs_aliases:
            locked_keys = _directory_keys(source_rows)
            negative_alias = locked_keys != preview_keys or any(
                (not active or withdrawn) and directory_feed_key(feed_url) in locked_keys
                for _, feed_url, active, withdrawn, _ in locked_rows
            )
    else:
        source_rows = list(sources.values_list("feed_url", "is_active", "is_withdrawn", "feed_verified_at"))
    enrolled = {
        sha256(feed_url.encode()).hexdigest(): active and not withdrawn and verified_at is not None
        for feed_url, active, withdrawn, verified_at in source_rows
        if feed_identity_key(feed_url)
    }
    if row is None:
        status = "publisher_unobserved" if enrolled else "no_exact_enrollment"
        coverage = {
            "publisher": publisher, "sources": None, "durable_captured_distinct": None,
            "incomplete_source_observations": None, "status": status,
        }
    else:
        coverage = row.model_dump(mode="json", exclude={"receipts"})
        reported = {receipt.feed_ref for receipt in row.receipts}
        status = (
            "no_exact_enrollment" if not enrolled else "enrollment_mismatch" if reported != set(enrolled)
            else "observation_incomplete" if row.status == "zero_captured" and (
                not all(enrolled.values()) or negative_alias or (
                    not lock_enrollment and bool(_directory_alias_ids(_directory_keys(source_rows), include_active=False))
                )
            )
            else row.status
        )
        coverage.update(status=status, exact_feed_refs=sorted(reported))
        index_observations = [receipt.index_evidence for receipt in row.receipts if receipt.index_evidence is not None]
        if index_observations:
            coverage["index_observations"] = {
                key: sum(getattr(index, key) for index in index_observations)
                for key in ("parsed", "partial", "malformed", "unavailable")
            }
        not_attempted = [receipt for receipt in row.receipts if receipt.disposition == "not_attempted"]
        if any(receipt.not_attempted_reason is not None for receipt in not_attempted):
            coverage["not_attempted_reasons"] = dict(Counter(
                receipt.not_attempted_reason or "unknown" for receipt in not_attempted
            ))
        if status != row.status:
            coverage["durable_captured_distinct"] = None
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
    evidence = current_source_review_evidence(ledger, publisher, lock_enrollment=True)
    if evidence is None or evidence["digest"] != expected_evidence:
        raise ValueError("Source review requires exact current evidence.")
    status = evidence["status"]
    if not (
        (status == "zero_captured" and reason == "confirmed_zero_intake")
        or (status in {"observation_incomplete", "intake_unconfirmed", "publisher_unobserved", "no_exact_enrollment", "enrollment_mismatch"}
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

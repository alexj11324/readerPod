from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from hashlib import sha256
from threading import Barrier
from uuid import uuid4

import pytest
from django.db import connections

from apps.discovery.catalog_sync_api import (
    DiscoverCatalogSyncRunSchema,
    _upsert_edge_daily_run_ledger,
)
from apps.discovery.models import DiscoverDailyRunLedger, DiscoverySource
from apps.discovery.source_capture_review import (
    REVIEW_METRICS_KEY,
    current_source_review_evidence,
    record_source_review,
)

DAY = "2026-12-16"
ZERO = "stable-source.example.org"
NOT_ENROLLED = "missing-enrollment.example.org"
NOT_OBSERVED = "missing-observation.example.org"
UNCHANGED = "unchanged-feed.example.org"
FAILED = "failed-feed.example.org"
PRIORITY = frozenset({ZERO, NOT_ENROLLED, NOT_OBSERVED, UNCHANGED, FAILED})


def _replicate(char="a", minute=0, *, complete=True):
    for domain in (ZERO, UNCHANGED, FAILED):
        DiscoverySource.objects.get_or_create(
            feed_url=f"https://{domain}/feed", defaults={"site_domain": domain, "name": domain, "feed_verified_at": datetime(2026, 12, 16, 4, tzinfo=UTC)},
        )
    rows = [
        {
            "publisher": domain,
            "sources": 1,
            "status": status,
            "incomplete_source_observations": incomplete,
            "durable_captured_distinct": 0, "dispositions": {disposition: 1},
            "receipts": [{"feed_ref": sha256(f"https://{domain}/feed".encode()).hexdigest(),
                          "disposition": disposition, "raw_entries": 0 if disposition == "verified_empty_feed" else None,
                          "observed_distinct": 0 if disposition == "verified_empty_feed" else None,
                          "durable_captured_distinct": 0}],
        }
        for domain, status, incomplete, disposition in [
            (ZERO, "zero_captured" if complete else "observation_incomplete", 0 if complete else 1,
             "verified_empty_feed" if complete else "unavailable"),
            (UNCHANGED, "observation_incomplete", 1, "conditional_unchanged"),
            (FAILED, "observation_incomplete", 1, "unavailable"),
        ]
    ]
    _upsert_edge_daily_run_ledger(DAY, DiscoverCatalogSyncRunSchema(
        generated_at=datetime(2026, 12, 16, 5, minute, tzinfo=UTC),
        completion_time_source="daily_run_marker",
        item_identity_fingerprint=char * 64, item_count=1,
        source_capture={"completion": "items", "outbox_fingerprint": char * 64, "publishers": rows},
    ))


def _evidence(publisher=ZERO):
    return current_source_review_evidence(DiscoverDailyRunLedger.objects.get(run_date=DAY), publisher)


def _action(publisher=ZERO, **overrides):
    return dict(
        day=DAY, publisher=publisher, expected_evidence=_evidence(publisher)["digest"],
        action_id=uuid4(), verified_owner="synthetic-owner:42", approved_priorities=PRIORITY,
        reason="confirmed_zero_intake", action="check_source",
    ) | overrides


@pytest.mark.django_db
def test_verified_zero_is_not_304_failure_or_absent_enrollment():
    _replicate()
    DiscoverySource.objects.create(name="Verified but not in observed receipt", site_domain=NOT_OBSERVED,
                                   feed_url="https://" + NOT_OBSERVED + "/feed")
    assert _evidence()["status"] == "zero_captured"
    assert _evidence(NOT_ENROLLED)["status"] == "no_exact_enrollment"
    assert _evidence(NOT_OBSERVED)["status"] == "publisher_unobserved"
    assert _evidence(UNCHANGED)["dispositions"] == {"conditional_unchanged": 1}
    assert _evidence(FAILED)["dispositions"] == {"unavailable": 1}
    for domain in [NOT_ENROLLED, NOT_OBSERVED, UNCHANGED, FAILED]:
        with pytest.raises(ValueError, match="reason"):
            record_source_review(**_action(domain))
    with pytest.raises(ValueError, match="scope"):
        record_source_review(**_action(approved_priorities=frozenset()))
    with pytest.raises(ValueError, match="partition"):
        record_source_review(**_action(day="2026-12-15"))
    reasoned = record_source_review(**_action(FAILED, reason="observation_incomplete"))
    assert reasoned["observed_status"] == "observation_incomplete"
    assert set(DiscoverDailyRunLedger.objects.get().per_source_metrics[REVIEW_METRICS_KEY]) == {FAILED}


@pytest.mark.django_db(transaction=True)
def test_one_confirmed_owner_review_survives_concurrent_attempts_and_corrected_replays():
    _replicate()
    choices = [_action(action="no_change"), _action(action="check_source")]
    gate = Barrier(len(choices))

    def attempt(intent):
        try:
            gate.wait(timeout=5)
            return record_source_review(**intent)
        except ValueError:
            return None
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=2) as pool:
        replies = list(pool.map(attempt, choices))
    assert sum(reply is not None for reply in replies) == 1
    reviewed = next(reply for reply in replies if reply)
    winner = next(choice for choice in choices if str(choice["action_id"]) == reviewed["action_id"])
    assert reviewed["reason"] == "confirmed_zero_intake"
    assert reviewed["observed_outbox"] == "a" * 64
    assert reviewed["observed_dispositions"] == {"verified_empty_feed": 1}
    _replicate("b", 1, complete=False)
    assert _evidence()["status"] == "observation_incomplete"
    _replicate()  # Old duplicate must not roll back current facts or the review.
    assert _evidence()["status"] == "observation_incomplete"
    assert record_source_review(**winner) == reviewed
    with pytest.raises(ValueError, match="confirmed review"):
        record_source_review(**(winner | {"verified_owner": "synthetic-owner:43"}))
    assert DiscoverDailyRunLedger.objects.get().per_source_metrics[REVIEW_METRICS_KEY][ZERO] == reviewed



@pytest.mark.django_db
def test_zero_requires_exact_live_enrollment_not_a_sibling_or_unregistered_fallback():
    _replicate()
    first = _evidence()
    assert first["status"] == "zero_captured"
    DiscoverySource.objects.filter(site_domain=ZERO).update(feed_url="https://" + ZERO + "/sibling-feed")
    wrong = _evidence()
    assert wrong["status"] == "enrollment_mismatch" and wrong["durable_captured_distinct"] is None
    with pytest.raises(ValueError, match="reason"):
        record_source_review(**_action())
    DiscoverySource.objects.filter(site_domain=ZERO).update(
        feed_url="https://" + ZERO + "/feed", feed_verified_at=None,
    )
    assert _evidence()["status"] == "observation_incomplete"
    DiscoverySource.objects.filter(site_domain=ZERO).delete()
    assert _evidence()["status"] == "no_exact_enrollment"
    with pytest.raises(ValueError, match="current evidence"):
        record_source_review(**_action(expected_evidence=first["digest"]))


@pytest.mark.parametrize(
    ("disposition", "observed", "index", "valid"),
    [
        ("sampled", 0, {"parsed": 1, "partial": 0, "malformed": 1, "unavailable": 1}, True),
        ("sampled", 1, {"parsed": 1, "partial": 0, "malformed": 0, "unavailable": 0}, True),
        ("sampled", 1, {"parsed": 0, "partial": 1, "malformed": 0, "unavailable": 0}, True),
        ("unavailable", None, {"parsed": 0, "partial": 0, "malformed": 1, "unavailable": 2}, True),
        ("verified_empty_feed", 0, {"parsed": 3, "partial": 0, "malformed": 0, "unavailable": 0}, False),
        ("unavailable", None, {"parsed": 2, "partial": 0, "malformed": 1, "unavailable": 0}, False),
        ("sampled", 0, {"parsed": 0, "partial": 0, "malformed": 0, "unavailable": 0}, False),
    ],
)
def test_bounded_index_counts_cannot_certify_publisher_zero(disposition, observed, index, valid):
    from pydantic import ValidationError

    from apps.discovery.source_capture_review import SourceCaptureSettlement

    data = {
        "feed_ref": "a" * 64,
        "disposition": disposition,
        "raw_entries": 0 if disposition == "verified_empty_feed" else None,
        "observed_distinct": observed,
        "durable_captured_distinct": 0,
        "index_evidence": index,
    }
    if not valid:
        with pytest.raises(ValidationError, match="Invalid bounded index evidence"):
            SourceCaptureSettlement.model_validate(data)
        return
    model = SourceCaptureSettlement.model_validate(data)
    assert not model.observation_complete
    assert model.model_dump(mode="json", exclude_unset=True)["index_evidence"] == index

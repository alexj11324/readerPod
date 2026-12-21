from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from hashlib import sha256
from threading import Barrier
from uuid import uuid4

import pytest
from django.db import OperationalError, connection, connections, transaction

from apps.discovery.catalog_sync_api import (
    DiscoverCatalogSyncRunSchema,
    _upsert_edge_daily_run_ledger,
)
from apps.discovery.models import DiscoverDailyRunLedger, DiscoverySource
from apps.discovery.source_capture_review import (
    REVIEW_METRICS_KEY,
    capture_settlement_digest,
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
    settlement = {"completion": "items", "outbox_fingerprint": char * 64, "publishers": rows}
    _upsert_edge_daily_run_ledger(DAY, DiscoverCatalogSyncRunSchema(
        generated_at=datetime(2026, 12, 16, 5, minute, tzinfo=UTC),
        completion_time_source="daily_run_marker",
        item_identity_fingerprint=char * 64, item_count=1,
        source_capture=settlement, source_capture_digest=capture_settlement_digest(DAY, settlement),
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


@pytest.mark.django_db
@pytest.mark.parametrize("withdrawn", [False, True], ids=["legacy-pause", "explicit-withdrawal"])
def test_zero_does_not_ignore_cross_labeled_negative_feed_alias(withdrawn):
    from apps.discovery.public_metadata import directory_feed_key

    _replicate()
    primary = DiscoverySource.objects.get(site_domain=ZERO)
    alias_url = f"https://{ZERO.upper()}:443/feed/"
    assert alias_url != primary.feed_url
    assert directory_feed_key(alias_url) == directory_feed_key(primary.feed_url)
    assert _evidence()["status"] == "zero_captured"
    alias = DiscoverySource.objects.create(
        site_domain="historical-label.example.org", name="Synthetic historic alias",
        feed_url=alias_url, is_active=withdrawn, is_withdrawn=withdrawn,
        feed_verified_at=datetime(2026, 12, 16, 4, tzinfo=UTC),
    )
    # Must fail closed even though the sealed source report contains only the
    # original publisher row and both raw URLs are legal unique strings.
    assert _evidence()["status"] in {"observation_incomplete", "enrollment_mismatch"}
    assert _evidence()["durable_captured_distinct"] is None
    with pytest.raises(ValueError, match="reason"):
        record_source_review(**_action())
    alias.refresh_from_db()
    assert alias.is_active is withdrawn and alias.is_withdrawn is withdrawn


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("withdrawn", [False, True], ids=["pause", "withdrawal"])
@pytest.mark.parametrize("existing", [False, True], ids=["inserted-before-scan", "flips-before-lock"])
def test_committed_concurrent_alias_prevents_review_from_prior_zero(monkeypatch, withdrawn, existing):
    from threading import Event

    from apps.discovery import source_capture_review as review

    if connection.vendor != "postgresql":
        pytest.skip("PostgreSQL row locks")
    _replicate()
    alias_url = f"https://{ZERO.upper()}:443/feed/"
    alias_fields = {
        "site_domain": "historical-label.example.org", "name": "Synthetic concurrent alias",
        "feed_url": alias_url, "feed_verified_at": datetime(2026, 12, 16, 4, tzinfo=UTC),
    }
    existing_id = DiscoverySource.objects.create(is_active=True, **alias_fields).pk if existing else None
    prior = _evidence()
    assert prior["status"] == "zero_captured"
    decision = _action(expected_evidence=prior["digest"])
    before_alias_lock = Event()
    writer_committed = Event()
    real_alias_ids = review._directory_alias_ids

    def at_alias_read(keys, *, include_active):
        # Freeze identity scan on the selected side of the writer, never use
        # timeouts/sleeps to guess whether the other transaction won the race.
        if not include_active:
            return real_alias_ids(keys, include_active=False)
        if existing:
            ids = real_alias_ids(keys, include_active=True)
            assert existing_id in ids
        before_alias_lock.set()
        assert writer_committed.wait(5), "isolated writer did not commit"
        return ids if existing else real_alias_ids(keys, include_active=True)

    def change_alias():
        try:
            assert before_alias_lock.wait(5), "isolated reviewer did not reach its alias observation"
            flags = {"is_active": withdrawn, "is_withdrawn": withdrawn}
            if existing:
                assert DiscoverySource.objects.filter(pk=existing_id).update(**flags) == 1
                alias_id = existing_id
            else:
                alias_id = DiscoverySource.objects.create(**alias_fields, **flags).pk
            writer_committed.set()
            return alias_id
        finally:
            connections.close_all()

    monkeypatch.setattr(review, "_directory_alias_ids", at_alias_read)
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(change_alias)
        with pytest.raises(ValueError, match="exact current evidence"):
            record_source_review(**decision)
        alias_id = pending.result(timeout=5)

    current = _evidence()
    assert current["status"] == "observation_incomplete"
    assert current["digest"] != prior["digest"]
    assert current["durable_captured_distinct"] is None
    assert not DiscoverDailyRunLedger.objects.get(run_date=DAY).per_source_metrics.get(REVIEW_METRICS_KEY)
    alias = DiscoverySource.objects.get(pk=alias_id)
    assert (alias.is_active, alias.is_withdrawn) == (withdrawn, withdrawn)


@pytest.mark.django_db(transaction=True)
def test_confirmed_zero_locks_active_exact_alias_but_not_distinct_path(monkeypatch):
    from apps.discovery import source_capture_review as review

    if connection.vendor != "postgresql":
        pytest.skip("PostgreSQL row locks")
    _replicate()
    alias = DiscoverySource.objects.create(
        site_domain="historical-label.example.org", name="Synthetic exact alias", is_active=True,
        feed_url=f"https://{ZERO.upper()}:443/feed/",
    )
    different = DiscoverySource.objects.create(
        site_domain="historical-label.example.org", name="Synthetic distinct case", is_active=True,
        feed_url=f"https://{ZERO.upper()}:443/Feed/",
    )
    real_locks = review._locked_source_review_rows

    def assert_writer_scope():
        try:
            with pytest.raises(OperationalError) as conflict:
                with transaction.atomic():
                    DiscoverySource.objects.select_for_update(nowait=True).get(pk=alias.pk)
            cause = conflict.value.__cause__
            assert (getattr(cause, "sqlstate", None) or getattr(cause, "pgcode", None)) == "55P03"
            with transaction.atomic():
                DiscoverySource.objects.select_for_update(nowait=True).get(pk=different.pk)
        finally:
            connections.close_all()

    def with_writer_check(labels, alias_ids):
        locked = real_locks(labels, alias_ids)
        with ThreadPoolExecutor(max_workers=1) as pool:
            pool.submit(assert_writer_scope).result(timeout=5)
        return locked

    monkeypatch.setattr(review, "_locked_source_review_rows", with_writer_check)
    reviewed = record_source_review(**_action())
    assert reviewed["observed_status"] == "zero_captured"
    assert reviewed["observed_outbox"] == "a" * 64


@pytest.mark.django_db
def test_read_source_capture_evidence_uses_settled_provenance_without_writing():
    import json
    from io import StringIO

    from django.core.management import call_command
    from django.core.management.base import CommandError

    def read(publisher, day=DAY):
        output = StringIO()
        call_command("read_source_capture_evidence", day=day, publisher=publisher, stdout=output)
        return json.loads(output.getvalue())

    assert read(ZERO)["status"] == "completed_partition_missing"
    _replicate()
    original = DiscoverDailyRunLedger.objects.get(run_date=DAY)
    zero = read(ZERO)
    assert zero == {
        "day": DAY, "publisher": ZERO, "status": "zero_captured",
        "durable_captured_distinct": 0, "dispositions": {"verified_empty_feed": 1},
        "evidence_digest": _evidence()["digest"], "outbox_fingerprint": "a" * 64,
        "settlement_digest": original.per_source_metrics["edge_snapshot"]["source_capture_digest"],
        "completed_at": "2026-12-16T05:00:00Z",
    }
    for publisher, detail in [(UNCHANGED, "conditional_unchanged"), (FAILED, "unavailable")]:
        ambiguous = read(publisher)
        assert ambiguous["status"] == "observation_incomplete"
        assert ambiguous["durable_captured_distinct"] is None
        assert ambiguous["dispositions"] == {detail: 1}
        assert ambiguous["outbox_fingerprint"] == zero["outbox_fingerprint"]
    assert read(NOT_ENROLLED)["status"] == "no_exact_enrollment"
    assert read(NOT_ENROLLED)["durable_captured_distinct"] is None
    assert read(ZERO, "2026-12-15")["durable_captured_distinct"] is None
    with pytest.raises(CommandError, match="exact ISO UTC day"):
        read(ZERO.upper())
    with pytest.raises(CommandError, match="exact ISO UTC day"):
        read(ZERO, "20261216")
    assert DiscoverDailyRunLedger.objects.get(run_date=DAY).per_source_metrics == original.per_source_metrics
    assert DiscoverySource.objects.count() == 3
    assert "feed_ref" not in zero and "owner" not in zero

    # Only fixture setup mutates the isolated ledger. The operator read must
    # not turn a legacy/unsealed or malformed payload into confirmed zero.
    from copy import deepcopy

    for marker, expected in [
        (None, "settled_intake_evidence_missing"),
        ("malformed-marker", "settled_intake_evidence_invalid"),
        ({"malformed": True}, "settled_intake_evidence_invalid"),
    ]:
        altered = deepcopy(original.per_source_metrics)
        altered["edge_snapshot"]["source_capture"] = marker
        DiscoverDailyRunLedger.objects.filter(pk=original.pk).update(per_source_metrics=altered)
        result = read(ZERO)
        assert result["status"] == expected and result["durable_captured_distinct"] is None
        assert "evidence_digest" not in result and "outbox_fingerprint" not in result
        assert DiscoverDailyRunLedger.objects.get(pk=original.pk).per_source_metrics == altered
    for fields in [
        {"source_capture_digest": None}, {"source_capture_digest": "f" * 64},
        {"generated_at": "2026-12-16T05:01:00Z"},
        {"item_count": 0}, {"item_count": None}, {"item_count": True}, {"item_count": -1},
    ]:
        altered = deepcopy(original.per_source_metrics)
        altered["edge_snapshot"].update(fields)
        DiscoverDailyRunLedger.objects.filter(pk=original.pk).update(per_source_metrics=altered)
        result = read(ZERO)
        assert result["status"] == "settled_intake_evidence_unbound"
        assert result["durable_captured_distinct"] is None
        assert "evidence_digest" not in result and "settlement_digest" not in result

    # This settlement is independently well-formed and its digest matches;
    # the only contradiction is the nonzero item count outside that digest.
    altered = deepcopy(original.per_source_metrics)
    snapshot = altered["edge_snapshot"]
    settlement = snapshot["source_capture"]
    settlement["completion"] = "verified_empty"
    settlement["publishers"] = [row for row in settlement["publishers"] if row["publisher"] == ZERO]
    snapshot["source_capture_digest"] = capture_settlement_digest(DAY, settlement)
    assert snapshot["item_count"] == 1
    DiscoverDailyRunLedger.objects.filter(pk=original.pk).update(per_source_metrics=altered)
    result = read(ZERO)
    assert result["status"] == "settled_intake_evidence_unbound" and result["durable_captured_distinct"] is None
    assert "settlement_digest" not in result and "outbox_fingerprint" not in result

    snapshot["item_count"] = 0
    DiscoverDailyRunLedger.objects.filter(pk=original.pk).update(per_source_metrics=altered)
    result = read(ZERO)
    assert result["status"] == "zero_captured" and result["durable_captured_distinct"] == 0


@pytest.mark.django_db
@pytest.mark.parametrize(("disposition", "raw", "observed", "count", "status", "reported"), [
    ("not_attempted", None, None, 0, "observation_incomplete", None),
    ("invalid_feed", None, None, 0, "observation_incomplete", None),
    ("sampled", None, 3, 0, "observation_incomplete", None),
    ("parsed", 5, 3, 0, "observation_incomplete", None),
    ("parsed", 3, 3, None, "intake_unconfirmed", None),
    ("parsed", 3, 3, 0, "zero_captured", 0),
    ("parsed", 1, 1, 1, "captured", 1),
    ("parsed", 7, 5, 2, "captured", 2),
])
def test_read_source_capture_evidence_distinguishes_nonattempt_and_capture(
    disposition, raw, observed, count, status, reported,
):
    import json
    from io import StringIO

    from django.core.management import call_command

    _replicate()
    source = DiscoverDailyRunLedger.objects.get(run_date=DAY).per_source_metrics["edge_snapshot"]
    settlement = source["source_capture"]
    settlement["outbox_fingerprint"] = "b" * 64
    publisher = next(row for row in settlement["publishers"] if row["publisher"] == ZERO)
    publisher.update(status=status, dispositions={disposition: 1}, durable_captured_distinct=count,
                     incomplete_source_observations=int(raw is None or raw != observed))
    publisher["receipts"][0].update(
        disposition=disposition, raw_entries=raw, observed_distinct=observed,
        durable_captured_distinct=count,
    )
    source.update(generated_at=datetime(2026, 12, 16, 5, 1, tzinfo=UTC), item_count=max(1, count or 0),
                  item_identity_fingerprint="b" * 64,
                  source_capture_digest=capture_settlement_digest(DAY, settlement))
    assert _upsert_edge_daily_run_ledger(DAY, DiscoverCatalogSyncRunSchema.model_validate(source))
    output = StringIO()
    call_command("read_source_capture_evidence", day=DAY, publisher=ZERO, stdout=output)
    value = json.loads(output.getvalue())
    assert value["status"] == status and value["dispositions"] == {disposition: 1}
    assert value["durable_captured_distinct"] == reported
    assert value["evidence_digest"] == _evidence()["digest"]
    assert value["outbox_fingerprint"] == "b" * 64
    assert value["settlement_digest"] == source["source_capture_digest"]


@pytest.mark.django_db
@pytest.mark.parametrize("withdrawn", [True, False])
@pytest.mark.parametrize("host", [ZERO.upper(), f"{ZERO}:443", f"{ZERO.upper()}:443"])
@pytest.mark.parametrize("path", ["/feed", "/feed/", "/another-feed"])
def test_source_review_uses_the_observed_feed_identity_even_after_relabeling(host, path, withdrawn):
    from apps.discovery.public_metadata import directory_feed_key

    _replicate()
    recorded = _evidence()
    alias = f"https://{host}{path}"
    DiscoverySource.objects.create(
        site_domain="previous-label.example.org", name="Historical publisher", feed_url=alias,
        is_active=withdrawn, is_withdrawn=withdrawn,
        feed_verified_at=datetime(2026, 12, 16, 4, tzinfo=UTC),
    )
    matches = path.rstrip("/") == "/feed"
    assert (directory_feed_key(alias) == directory_feed_key(f"https://{ZERO}/feed")) is matches
    if matches:
        assert _evidence()["status"] in {"observation_incomplete", "enrollment_mismatch"}
        with pytest.raises(ValueError):
            record_source_review(**_action(expected_evidence=recorded["digest"]))
    else:
        assert _evidence() == recorded

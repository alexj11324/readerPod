"""No-egress optional Worker to Django/PostgreSQL exact intake handshake."""

import json
import os
import subprocess
from datetime import UTC, datetime
from io import StringIO
from pathlib import Path

import pytest
from django.core.management import call_command
from django.utils import timezone

from apps.discovery.models import DiscoverDailyRunLedger, DiscoverySource


@pytest.mark.django_db(transaction=True)
@pytest.mark.skipif(not os.environ.get("READERPOD_MANUAL_LOOPBACK_GUARD"), reason="explicit no-egress Node guard required")
def test_source_nonattempt_reason_worker_django_pair(live_server, monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "example")
    for name in ("paused", "empty"):
        publisher = f"{name}.example.org"
        DiscoverySource.objects.create(
            name=f"Synthetic {name} publisher",
            site_domain=publisher,
            feed_url=f"https://{publisher}/rss",
            is_active=name != "paused",
            feed_verified_at=timezone.now(),
        )
    day = datetime.now(UTC).date().isoformat()
    url = live_server.url.replace("localhost", "127.0.0.1")
    assert url.startswith("http://127.0.0.1:")
    infra = Path(__file__).resolve().parents[4] / "infra"
    result = subprocess.run(
        [
            "node", "--import", os.environ["READERPOD_MANUAL_LOOPBACK_GUARD"],
            "--import", "./workers/__tests__/ts-loader.mjs", "--test",
            "--experimental-test-isolation=none", "--test-reporter=tap",
            "--test-name-pattern=^completed source receipt separates actual",
            "workers/__tests__/daily-reading.test.mjs",
        ],
        cwd=infra,
        env={**os.environ, "READERPOD_TEST_LOCAL_SOURCE_SETTLEMENT_D": url},
        check=False,
        capture_output=True,
        text=True,
        timeout=85,
    )
    assert result.returncode == 0, result.stdout[-5000:] + result.stderr[-1000:]
    assert "# tests 1" in result.stdout and "# pass 1" in result.stdout and "# skipped 0" in result.stdout
    ledger = DiscoverDailyRunLedger.objects.get(run_date=day, status="completed")
    original = ledger.per_source_metrics
    edge = original["edge_snapshot"]
    capture = edge["source_capture"]
    assert capture["completion"] == "items"
    for name, status, count in (("paused", "observation_incomplete", None), ("empty", "zero_captured", 0)):
        output = StringIO()
        call_command("read_source_capture_evidence", day=day, publisher=f"{name}.example.org", stdout=output)
        receipt = json.loads(output.getvalue())
        assert receipt["status"] == status and receipt["durable_captured_distinct"] == count
        assert receipt["settlement_digest"] == edge["source_capture_digest"]
        assert receipt["outbox_fingerprint"] == capture["outbox_fingerprint"]
        if name == "paused":
            assert receipt["not_attempted_reasons"] == {"paused": 1}
        else:
            assert "not_attempted_reasons" not in receipt
    assert DiscoverDailyRunLedger.objects.get(pk=ledger.pk).per_source_metrics == original

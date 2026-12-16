"""The owner-day budget never hides a valid cohort behind spent publishers."""

import hashlib
import hmac
import json
from datetime import UTC, datetime, timedelta
from types import SimpleNamespace
from uuid import uuid4

import pytest
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.models import UserProfile
from apps.discovery.catalog_sync_api import router as catalog
from apps.discovery.exposure_contract import PROOF
from apps.discovery.exposure_quota import ExposureCard, check_final_recommendations, publisher_key
from apps.discovery.models import DiscoverRecommendationSnapshot

ARTIFACT = "b" * 64
SECRET = "synthetic-exposure-only"
SCOPE = "e" * 64
FIRST = datetime(2026, 1, 25, 12, tzinfo=UTC)


def work_tag(value):
    return hashlib.sha256(f"synthetic-work:{value}".encode()).hexdigest()[:32]


@pytest.mark.django_db
def test_spent_day_publishers_leave_live_alternatives_and_reappear_next_day(monkeypatch):
    current = FIRST
    subject = "synthetic-owner-a"
    owner = UserProfile.objects.create(clerk_user_id=subject)
    monkeypatch.setenv("WORKER_SHARED_SECRET", SECRET)
    monkeypatch.setattr("apps.discovery.exposure_contract.mounted_artifact_id", lambda: ARTIFACT)
    monkeypatch.setattr("apps.discovery.exposure_contract.time", SimpleNamespace(time=lambda: current.timestamp()))
    monkeypatch.setattr("django.utils.timezone.now", lambda: current)
    app = NinjaAPI(urls_namespace="synthetic_owner_carry")
    app.add_router("/discover", catalog)
    client = TestClient(app)
    spent = [f"independent-{i}.example.org" for i in range(20)]
    allowed = [f"other-{i}.example.org" for i in range(24)]
    domains = dict(enumerate(spent)) | {
        block * 76 + 28 + i: allowed[block * 6 + i] for block in range(4) for i in range(6)
    }

    def send(payload):
        raw = json.dumps(payload, separators=(",", ":")).encode()
        digest = hashlib.sha256(raw).hexdigest()
        proof = hmac.digest(SECRET.encode(), f"readerpod:recommendation-exposure-v1\n{digest}".encode(), "sha256").hex()
        result = client.post("/discover/catalog/viewport-history", data=raw, headers={
            "Content-Type": "application/json",
            "X-Worker-Secret": SECRET,
            "X-ReaderPod-Expected-Django-Artifact": ARTIFACT,
            PROOF: proof,
        })
        if result.status_code == 200:
            assert result["X-ReaderPod-Django-Artifact"] == ARTIFACT
            assert result.json()["window"] == digest
            assert "quota_held" not in result.json()
        return result

    def drive(actor_sub):
        lease = str(uuid4())
        carry = []
        published = []
        for revision in range(4):
            start, end = revision * 76, (revision + 1) * 76
            checked = set(carry) | set(range(start, end))
            assert len(checked) <= 96
            present = sorted(checked & domains.keys())
            payload = {
                "protocol": "recommendation-exposure-v1", "day": current.date().isoformat(),
                "subject": actor_sub, "sent_at": int(current.timestamp()), "preceding": [], "cards": [],
                "scan": {
                    "lease": lease, "scope": SCOPE, "revision": revision,
                    "operation": hashlib.sha256(f"{lease}:{revision}".encode()).hexdigest(),
                    "current_count": 304, "start": 0, "examined_through": end, "checked": sorted(checked),
                    "denied": sorted(checked - set(present)), "card_ordinals": present,
                    "approved": [{"ordinal": i, "publisher": domains[i], "work": work_tag(i)} for i in present],
                },
            }
            result = send(payload)
            assert result.status_code == 200, result.content
            receipt = result.json()
            assert not receipt["scan"]["finished"]
            published.extend(present[i] for i in receipt["selected"])
            if published:
                # The exact same request can be retried after losing a committed receipt.
                replay = send(payload)
                assert replay.status_code == 200
                assert replay.json() == receipt
                return published, payload, receipt
            carry = receipt["scan"]["carry"]
            assert all(domains[i] in allowed for i in carry)
        pytest.fail("24 current alternatives were stranded across four 76-position frames")

    for seed in range(2):
        first = [ExposureCard(work_tag(f"spent:{seed}:{host}"), host) for host in spent]
        result = check_final_recommendations(owner, current.date().isoformat(), first, [])
        assert result and len(result["selected"]) == 20

    shown, last_request, receipt = drive(subject)
    assert len(shown) == 24 and {domains[i] for i in shown} == set(allowed)
    assert receipt["scan"]["remaining"] == 20  # not an eligibility deletion or an issued slot
    day_state = DiscoverRecommendationSnapshot.objects.get(user=owner, policy_version="discover-exposure-1")
    assert {len(day_state.payload_json[publisher_key(host)]) for host in spent} == {2}
    assert {len(day_state.payload_json[publisher_key(host)]) for host in allowed} == {1}

    # A different signed reader gets their own quota; a new day does not
    # carry the old user's work receipt or turn the skipped rows ineligible.
    other = UserProfile.objects.create(clerk_user_id="synthetic-owner-b")
    other_shown, _, _ = drive(other.clerk_user_id)
    assert len(other_shown) == 26 and {domains[i] for i in other_shown} >= set(spent)
    current += timedelta(days=1)
    old = {**last_request, "sent_at": int(current.timestamp())}
    assert send(old).status_code == 503
    day_state.refresh_from_db()
    assert day_state.catalog_version == FIRST.date().isoformat()
    next_day, _, _ = drive(subject)
    assert len(next_day) == 26 and {domains[i] for i in next_day} >= set(spent)
    day_state.refresh_from_db()
    assert day_state.catalog_version == current.date().isoformat()

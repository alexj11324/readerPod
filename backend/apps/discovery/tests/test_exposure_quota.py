import hashlib
import hmac
import json
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from threading import Barrier

import pytest
from django.db import close_old_connections, connection
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.models import UserProfile
from apps.discovery.exposure_quota import ExposureCard, check_final_recommendations, publisher_key
from apps.discovery.models import DiscoverRecommendationSnapshot, DiscoverySource
from apps.discovery.viewport_history_api import router

pytestmark = pytest.mark.django_db
NOW = datetime(2026, 12, 15, 22, 30, tzinfo=UTC)
DAY = NOW.date().isoformat()
INDEPENDENT = "independent.fixture.example.org"
REUTERS = "reuters.com"


def card(domain, n):
    return ExposureCard(work=hashlib.sha256(f"{domain}:{n}".encode()).hexdigest()[:32], publisher=domain)


@pytest.fixture
def papers():
    domains = [f"paper-{i}.fixture.example.org" for i in range(55)]
    DiscoverySource.objects.bulk_create([
        DiscoverySource(name=domain, site_domain=domain, feed_url=f"https://{domain}/rss",
                        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA)
        for domain in domains
    ] + [DiscoverySource(name="Independent", site_domain=INDEPENDENT, feed_url=f"https://{INDEPENDENT}/rss")])
    return domains


def assert_ceilings(cards):
    for i in range(19, len(cards)):
        window = cards[i-19:i+1]
        for domain in {entry.publisher for entry in window}:
            assert sum(entry.publisher == domain for entry in window) <= (2 if domain == REUTERS else 1)


@pytest.mark.parametrize("reuters,expected", [(0, 0), (1, 1), (2, 2), (6, 2)])
def test_only_existing_ordered_selected_cards_at_exact_ceilings_across_cursor(papers, reuters, expected):
    reader = UserProfile.objects.create(clerk_user_id="quota_fixture_regular")
    input_rows = [card(REUTERS, i) for i in range(reuters)]
    input_rows += [card(papers[0], i) for i in range(30)]
    input_rows += [card(domain, 0) for domain in papers[1:24]]
    first = check_final_recommendations(reader, DAY, input_rows, [], now=NOW)
    chosen = [input_rows[i] for i in first["selected"]]
    assert len(chosen) == 24 + expected
    assert sum(entry.publisher == REUTERS for entry in chosen) == expected
    assert sum(entry.publisher == papers[0] for entry in chosen) == 1
    assert first["selected"] == sorted(first["selected"])
    more = [card(papers[0], 200)] + [card(REUTERS, i+500) for i in range(reuters)]
    more += [card(domain, 200) for domain in papers[24:]]
    next_page = check_final_recommendations(reader, DAY, more, first["tail"], now=NOW)
    continuation = [more[i] for i in next_page["selected"]]
    assert len(continuation) >= 20
    assert_ceilings(chosen + continuation)
    assert not DiscoverRecommendationSnapshot.objects.exists(), "regular publisher rate alone is cursor-local"


def test_signed_replay_day_isolation_and_no_partial_reservation(papers):
    alice = UserProfile.objects.create(clerk_user_id="quota_fixture_a")
    bob = UserProfile.objects.create(clerk_user_id="quota_fixture_b")
    alternatives = [card(domain, 1) for domain in papers[:19]]
    def issue(reader, n, *, now=NOW):
        return check_final_recommendations(reader, now.date().isoformat(), [card(INDEPENDENT, n), *alternatives], [], now=now)
    assert issue(None, 1) is None
    for reader in (alice, bob):
        assert issue(reader, 1)["selected"] == list(range(20))
        assert issue(reader, 2)["selected"] == list(range(20))
        assert issue(reader, 1)["selected"] == list(range(20))
        assert issue(reader, 3)["selected"] == []
        existing = DiscoverRecommendationSnapshot.objects.get(user=reader)
        assert set(existing.payload_json[publisher_key(INDEPENDENT)]) == {card(INDEPENDENT, 1).work, card(INDEPENDENT, 2).work}
        # An ordinary account preference reset cannot replenish a day cap.
        DiscoverRecommendationSnapshot.objects.filter(user=reader).update(is_invalidated=True)
        assert issue(reader, 3)["selected"] == []
        assert issue(reader, 3, now=NOW+timedelta(days=1))["selected"] == list(range(20))
        retained = DiscoverRecommendationSnapshot.objects.get(user=reader)
        assert retained.pk == existing.pk
        assert retained.payload_json == {publisher_key(INDEPENDENT): [card(INDEPENDENT, 3).work]}
        assert issue(reader, 1, now=NOW) is None
    assert UserProfile.objects.count() == 2
    assert check_final_recommendations(alice, DAY, alternatives, [], now=NOW+timedelta(days=1)) is None


def test_denominator_is_complete_actual_output_and_no_full_state_read(papers):
    reader = UserProfile.objects.create(clerk_user_id="quota_fixture_partial")
    rows = [card(INDEPENDENT, n) for n in range(10)] + [card(domain, 3) for domain in papers[:18]]
    assert check_final_recommendations(reader, DAY, rows, [], now=NOW) == {"selected": [], "tail": []}
    fact = DiscoverRecommendationSnapshot.objects.get(user=reader)
    assert fact.payload_json == {}
    with CaptureQueriesContext(connection) as q:
        assert check_final_recommendations(reader, DAY, [card(papers[18], 3), *rows], [], now=NOW)["selected"]
    sql = [entry["sql"] for entry in q.captured_queries]
    locked = next(line for line in sql if " FOR UPDATE" in line)
    assert "-> '" + publisher_key(INDEPENDENT) in locked
    assert not any("content_" in query for query in sql)
    assert len([line for line in sql if "discovery_source" in line]) == 1


@pytest.mark.django_db(transaction=True)
def test_two_concurrent_final_recommendations_cannot_spend_one_remaining_slot(papers):
    alice = UserProfile.objects.create(clerk_user_id="quota_fixture_concurrent")
    alternatives = [card(domain, 1) for domain in papers[:19]]
    assert check_final_recommendations(alice, DAY, [card(INDEPENDENT, 1), *alternatives], [], now=NOW)["selected"]
    opened = Barrier(2)
    def attempt(n):
        close_old_connections()
        try:
            owner = UserProfile.objects.get(pk=alice.pk)
            opened.wait(timeout=5)
            return len(check_final_recommendations(owner, DAY, [card(INDEPENDENT, n), *alternatives], [], now=NOW)["selected"])
        finally:
            close_old_connections()
    with ThreadPoolExecutor(max_workers=2) as workers:
        outcomes = sorted(workers.map(attempt, (2, 3)))
    assert outcomes == [0,20]
    spent = DiscoverRecommendationSnapshot.objects.get(user=alice).payload_json[publisher_key(INDEPENDENT)]
    assert len(set(spent)) == 2


def test_actual_private_recording_variant_preserves_old_and_refuses_forged_or_wrong_release(papers, monkeypatch):
    import time
    secret = "synthetic-only-verified-worker"
    artifact = "b" * 64
    monkeypatch.setenv("WORKER_SHARED_SECRET", secret)
    monkeypatch.setattr("apps.discovery.exposure_contract.mounted_artifact_id", lambda: artifact)
    api = NinjaAPI(urls_namespace="test_final_discover_exposure_api")
    api.add_router("/discover", router)
    client = TestClient(api)
    reader = UserProfile.objects.create(clerk_user_id="quota_fixture_recording")
    url = "/discover/catalog/viewport-history"
    request = {
        "protocol": "recommendation-exposure-v1", "day": datetime.now(UTC).date().isoformat(),
        "subject": reader.clerk_user_id, "sent_at": int(time.time()), "preceding": [],
        "cards": [{"publisher": domain, "work": card(domain, 1).work}
                  for domain in [INDEPENDENT, *papers[:20]]],
    }
    def proof(data):
        digest = hashlib.sha256(json.dumps(data).encode()).hexdigest()
        return digest, hmac.digest(secret.encode(), ("readerpod:recommendation-exposure-v1\n"+digest).encode(),
                                   "sha256").hex()
    digest, signed = proof(request)
    base = {"X-Worker-Secret": secret, "X-ReaderPod-Expected-Django-Artifact": artifact}
    assert client.post(url, headers=base, json=request).status_code == 403
    assert client.post(url, headers={**base,"X-ReaderPod-Discover-Exposure-Proof":signed},
                       json={**request,"subject":"other"}).status_code == 403
    assert client.post(url, headers={**base,"X-ReaderPod-Discover-Exposure-Proof":signed,
                                    "X-ReaderPod-Expected-Django-Artifact":"a"*64},json=request).status_code == 503
    unsigned = {**request, "subject": None}
    _, guest_signature = proof(unsigned)
    assert client.post(url, headers={**base, "X-ReaderPod-Discover-Exposure-Proof": guest_signature},
                       json=unsigned).status_code == 422
    assert not DiscoverRecommendationSnapshot.objects.exists()
    good = client.post(url, headers={**base,"X-ReaderPod-Discover-Exposure-Proof":signed},json=request)
    assert good.status_code == 200, good.content
    assert good["X-ReaderPod-Django-Artifact"] == artifact
    assert good["Cache-Control"] == "private, no-store"
    assert good.json()["window"] == digest
    assert good.json()["selected"] == list(range(21))
    assert len(good.json()["tail"]) == 19


def test_actual_final_denominator_keeps_58_after_one_late_removal(papers):
    reader = UserProfile.objects.create(clerk_user_id="quota_fixture_denominator")
    main = papers[0]
    remaining = [card(f"distinct-{n}.fixture.example.org", 42) for n in range(57)]
    for slot in (0, 20, 40):
        remaining.insert(slot, card(main, slot))
    assert len(remaining) == 60
    full = check_final_recommendations(reader, DAY, remaining, [], now=NOW)
    assert full["selected"] == list(range(60))
    assert sum(remaining[i].publisher == main for i in full["selected"]) == 3
    late = remaining[:-1]  # independently unrenderable after the terminal authority check
    exact = check_final_recommendations(reader, DAY, late, [], now=NOW)
    assert exact["selected"] == [i for i in range(59) if i != 40]
    chosen = [late[i] for i in exact["selected"]]
    assert sum(entry.publisher == main for entry in chosen) == 2
    assert len(chosen) == 58
    assert_ceilings(chosen)
    assert check_final_recommendations(reader, DAY, late[:8], [], now=NOW) == {"selected": [], "tail": []}

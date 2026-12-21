"""Discover feed GET resilience, Edge evergreen parity, and dismissed_* projection guards."""

import logging
import math
import re
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest
from django.db import connection
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.api import router as discovery_router
from apps.discovery.jev.scoring import (
    EVERGREEN_DEEP_FRESHNESS_FLOOR,
    EVERGREEN_DEEP_HALF_LIFE_DAYS,
    compute_discover_rank_score,
)
from apps.discovery.models import DiscoverRecommendationSnapshot
from apps.discovery.service import build_discover_feed, submit_feedback

EDGE_DISCOVER_TS = Path(__file__).resolve().parents[4] / "infra" / "workers" / "discover.ts"


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="feedres_alice", email="feedres_alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="feedres_bob", email="feedres_bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def discover_client(monkeypatch, users):
    token_map = {"tok-alice": users["alice"], "tok-bob": users["bob"]}

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_discover_feed_resilience_api")
    test_api.add_router("/discover", discovery_router)
    return TestClient(test_api), test_api


# --- 1. Best-effort snapshot write must never fail the GET -------------------------------------


@pytest.mark.django_db
def test_snapshot_bulk_create_database_error_keeps_feed_get_200(discover_client, users, monkeypatch, caplog):
    client, _ = discover_client
    calls = {"n": 0}

    def failing_bulk_create(*args, **kwargs):
        calls["n"] += 1
        # Trigger a *real* database error so that, without a savepoint, PostgreSQL would mark the
        # surrounding (test/request) transaction as aborted and every later query would fail.
        with connection.cursor() as cursor:
            cursor.execute("SELECT * FROM readerpod_table_that_does_not_exist_for_snapshot_guard")

    monkeypatch.setattr(DiscoverRecommendationSnapshot.objects, "bulk_create", failing_bulk_create)

    with caplog.at_level(logging.WARNING, logger="apps.discovery.service"):
        resp = client.get("/discover/feed", headers={"Authorization": "Bearer tok-alice"})

    assert resp.status_code == 200
    body = resp.json()
    assert "sections" in body
    assert calls["n"] == 1
    records = [r for r in caplog.records if r.getMessage() == "discover_snapshot_persist_failed"]
    assert records, "snapshot write failure must be logged as a structured warning"
    record = records[0]
    assert record.event == "discover_snapshot_persist_failed"
    assert record.snapshot_scope_key.startswith(f"user:{users['alice'].id}:")
    assert record.user_id == str(users["alice"].id)
    assert record.error_class

    # Outer transaction is not poisoned: further queries still work on the same connection.
    assert UserProfile.objects.filter(pk=users["alice"].pk).exists()
    assert DiscoverRecommendationSnapshot.objects.count() == 0

    # A failed write must not be memoized as persisted; the next GET retries and still succeeds.
    resp_again = client.get("/discover/feed", headers={"Authorization": "Bearer tok-alice"})
    assert resp_again.status_code == 200
    assert calls["n"] == 2


@pytest.mark.django_db
def test_snapshot_database_error_is_swallowed_for_direct_service_call(users, monkeypatch):
    from django.db import DatabaseError

    def raise_db_error(*args, **kwargs):
        raise DatabaseError("simulated snapshot write outage")

    monkeypatch.setattr(DiscoverRecommendationSnapshot.objects, "bulk_create", raise_db_error)
    body = build_discover_feed(user=users["alice"])
    assert body["personalization_state"].startswith("cold_start")
    assert body["dismissed_authors"] == []


# --- 2. evergreen_deep half-life / floor parity with Edge --------------------------------------


def _freshness_only(timeliness_type: str, age_days: float) -> float:
    now = datetime(2026, 12, 21, tzinfo=UTC)
    ref = now - timedelta(days=age_days)
    # quality=0 and all affinities 0 => the score equals the freshness component exactly.
    return compute_discover_rank_score(
        published_at=ref,
        discovered_at=ref,
        now=now,
        timeliness_type=timeliness_type,
        jev_composite_score=0.0,
    )


def test_evergreen_deep_constants_match_edge_values():
    assert EVERGREEN_DEEP_HALF_LIFE_DAYS == 45.0
    assert EVERGREEN_DEEP_FRESHNESS_FLOOR == 0.35


def test_evergreen_deep_constants_match_edge_source():
    if not EDGE_DISCOVER_TS.exists():
        pytest.skip("Edge worker source not present in this checkout")
    source = EDGE_DISCOVER_TS.read_text(encoding="utf-8")
    half_life = re.search(r"JEV_TIMELINESS_HALF_LIFE_DAYS[^{]*\{[^}]*evergreen_deep:\s*([0-9.]+)", source)
    floor = re.search(
        r'evergreenFloor\s*=\s*item\.jev_timeliness_type\s*===\s*"evergreen_deep"(?:\s*&&\s*[^?]+)?\s*\?\s*([0-9.]+)',
        source,
    )
    assert half_life and floor, "Edge evergreen_deep half-life/floor declarations moved; update parity guard"
    assert float(half_life.group(1)) == EVERGREEN_DEEP_HALF_LIFE_DAYS
    assert float(floor.group(1)) == EVERGREEN_DEEP_FRESHNESS_FLOOR


@pytest.mark.parametrize(
    ("age_days", "expected"),
    [
        (0.0, 1.0),
        (45.0, 0.5),  # exactly one Edge half-life
        (60.0, math.exp(-math.log(2.0) * 60.0 / 45.0)),
        (90.0, 0.35),  # 0.25 decay clamps to the Edge floor
        (5 * 365.0, 0.35),
    ],
)
def test_evergreen_deep_freshness_matches_edge_curve(age_days, expected):
    assert _freshness_only("evergreen_deep", age_days) == pytest.approx(expected, abs=1e-5)


def test_non_evergreen_timeliness_curves_unchanged():
    assert _freshness_only("breaking_news", 2.0) == pytest.approx(0.5, abs=1e-5)
    assert _freshness_only("timely_discussion", 21.0) == pytest.approx(0.5, abs=1e-5)
    assert _freshness_only("timely_discussion", 5 * 365.0) == pytest.approx(0.001, abs=1e-5)


# --- 3. dismissed_authors / dismissed_sources / dismissed_topics projection --------------------


@pytest.mark.django_db
def test_feed_projects_entity_dismissals_additively(discover_client, users):
    client, _ = discover_client
    alice, bob = users["alice"], users["bob"]
    t0 = datetime(2026, 12, 1, tzinfo=UTC)

    submit_feedback(user=alice, action="not_interested", target_type="author", target_value="Ben Thompson", event_at=t0)
    submit_feedback(user=alice, action="not_interested", target_type="author", target_value="Tim Urban", event_at=t0)
    submit_feedback(user=alice, action="not_interested", target_type="source", target_value="WaitButWhy.com", event_at=t0)
    submit_feedback(user=alice, action="not_interested", target_type="topic", target_value="Crypto", event_at=t0)
    submit_feedback(user=alice, action="not_interested", target_type="topic", target_value="sports", event_at=t0)
    # Undone dismissals must not be projected.
    submit_feedback(
        user=alice,
        action="undo_not_interested",
        target_type="author",
        target_value="Tim Urban",
        event_at=t0 + timedelta(minutes=1),
    )
    # Another reader's dismissals must never leak.
    submit_feedback(user=bob, action="not_interested", target_type="source", target_value="bob-only.example", event_at=t0)

    resp = client.get("/discover/feed", headers={"Authorization": "Bearer tok-alice"})
    assert resp.status_code == 200
    body = resp.json()
    # Existing fields are untouched.
    for key in ("personalization_state", "generated_at", "sections", "dismissed_article_urls"):
        assert key in body
    assert body["dismissed_authors"] == ["ben-thompson"]
    assert body["dismissed_sources"] == ["waitbutwhy.com"]
    assert body["dismissed_topics"] == ["crypto", "sports"]

    bob_body = client.get("/discover/feed", headers={"Authorization": "Bearer tok-bob"}).json()
    assert bob_body["dismissed_authors"] == []
    assert bob_body["dismissed_sources"] == ["bob-only.example"]
    assert bob_body["dismissed_topics"] == []

    from readerpod.api import api

    schema = api.get_openapi_schema()["components"]["schemas"]["DiscoverFeedResponseSchema"]
    for field in ("dismissed_authors", "dismissed_sources", "dismissed_topics"):
        prop = schema["properties"][field]
        assert prop["type"] == "array"
        assert prop["items"]["type"] == "string"
        assert field not in schema.get("required", []), "additive fields must stay optional on the wire"
    assert "dismissed_article_urls" in schema["properties"]


@pytest.mark.django_db
def test_anonymous_feed_has_empty_dismissal_lists():
    body = build_discover_feed(user=None)
    assert body["dismissed_article_urls"] == []
    assert body["dismissed_authors"] == []
    assert body["dismissed_sources"] == []
    assert body["dismissed_topics"] == []

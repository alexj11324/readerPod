"""Discover feed GET resilience, Edge evergreen parity, and dismissed_* projection guards."""

import json
import logging
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest
from django.db import connection
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.api import router as discovery_router
from apps.discovery.jev.scoring import compute_discover_rank_score
from apps.discovery.models import DiscoverRecommendationSnapshot
from apps.discovery.service import build_discover_feed, submit_feedback

EVERGREEN = json.loads(
    (Path(__file__).resolve().parents[4] / "evals" / "discover-evergreen.json").read_text(encoding="utf-8")
)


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


@pytest.mark.parametrize(
    ("age_days", "expected"),
    [(row["age_days"], row["retained"]) for row in EVERGREEN["checkpoints"]],
)
def test_evergreen_deep_freshness_matches_edge_curve(age_days, expected):
    retained = _freshness_only("evergreen_deep", age_days) / _freshness_only("evergreen_deep", 0)
    assert retained == pytest.approx(expected, abs=1e-5)


def test_evergreen_freshness_never_rebounds_or_disappears_with_age():
    anchors = {row["age_days"] for row in EVERGREEN["checkpoints"]}
    ages = sorted(anchors.union(EVERGREEN["other_ages_days"]))
    scores = [_freshness_only("evergreen_deep", age) for age in ages]
    assert scores == sorted(scores, reverse=True)
    assert scores[0] > scores[-1] > 0
    assert scores[-1] == scores[-2]


def test_older_evergreen_essays_remain_competitive_but_yield_to_equally_good_new_essays():
    for age in EVERGREEN["other_ages_days"]:
        old_news = _freshness_only("timely_discussion", age)
        classic = _freshness_only("evergreen_deep", age)
        assert old_news < classic < _freshness_only("evergreen_deep", 0)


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


# --- 4. Hot-path personalized projection SQL query budget & invariants -------------------------


@pytest.mark.django_db
def test_personalized_projection_query_budget_and_invariants(users):
    from django.test.utils import CaptureQueriesContext

    from apps.discovery import service as discovery_service
    from apps.discovery.models import (
        AuthorIdentity,
        AuthorProfile,
        CatalogItem,
        DiscoverySource,
        UserPreference,
        UserSignal,
    )
    from apps.library.models import CanonicalArticle, LibraryItem

    alice = users["alice"]
    UserPreference.objects.create(
        user=alice,
        personalization_enabled=True,
        preferred_topics=["ai", "systems"],
    )
    src = DiscoverySource.objects.create(
        name="Systems Weekly",
        feed_url="https://systems.example.org/rss.xml",
        site_domain="systems.example.org",
    )
    now = datetime(2026, 12, 22, 12, 0, tzinfo=UTC)
    items: list[CatalogItem] = []
    for idx in range(12):
        url = f"https://systems.example.org/essays/{idx}"
        url_hash = f"{idx + 1:064x}"
        art = CanonicalArticle.objects.create(
            canonical_url=url,
            url_hash=url_hash,
            source_domain="systems.example.org",
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            title=f"Distributed Systems Essay {idx}",
            word_count=1500,
        )
        items.append(
            CatalogItem.objects.create(
                article=art,
                source=src,
                canonical_url=url,
                url_hash=url_hash,
                title=f"Distributed Systems Essay {idx}",
                summary=f"Deep engineering write-up on distributed consensus and AI serving {idx}.",
                authors=[{"name": f"Writer {idx}", "slug": f"writer-{idx}"}],
                source_name="Systems Weekly",
                source_domain="systems.example.org",
                topics=["ai", "systems"] if idx % 2 == 0 else ["design"],
                published_at=None if idx == 1 else now - timedelta(hours=idx + 1),
                discovered_at=now - timedelta(hours=idx + 1),
                quality_score=0.9 - idx * 0.02,
                triage_action=CatalogItem.TriageAction.PASS,
                rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
            )
        )

    # Read anchor for Because You Read + saved-completed item + completion signal + unread override + dismissal
    UserSignal.objects.create(
        user=alice,
        catalog_item=items[0],
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=120,
        created_at=now - timedelta(hours=1),
    )
    LibraryItem.objects.create(user=alice, article=items[2].article, read_completed=True)
    UserSignal.objects.create(
        user=alice,
        catalog_item=items[3],
        event_type=UserSignal.EventType.COMPLETION,
        dwell_seconds=180,
        created_at=now - timedelta(minutes=30),
    )
    # Mark-unread override on items[4]: completion signal exists, but LibraryItem has read_revision > 0 & read_completed=False
    UserSignal.objects.create(
        user=alice,
        catalog_item=items[4],
        event_type=UserSignal.EventType.COMPLETION,
        dwell_seconds=180,
        created_at=now - timedelta(minutes=25),
    )
    LibraryItem.objects.create(
        user=alice, article=items[4].article, read_completed=False, read_revision=1
    )
    submit_feedback(
        user=alice,
        action="not_interested",
        target_type="article",
        target_value=str(items[5].id),
        event_at=now,
    )

    window = ",".join(item.url_hash for item in items)
    discovery_service._clear_discover_perf_caches()

    # Warm the snapshot cache once, then assert tight query budget on steady-state refresh.
    pos_cold = discovery_service.completed_window_positions(alice, window)
    assert pos_cold == "2,3"
    feed_cold = build_discover_feed(user=alice, limit_per_section=10, now=now, personalized_only=True)

    with CaptureQueriesContext(connection) as warm_ctx:
        pos_warm = discovery_service.completed_window_positions(alice, window)
        feed_warm = build_discover_feed(user=alice, limit_per_section=10, now=now, personalized_only=True)

    warm_sql = [
        q["sql"].lower()
        for q in warm_ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]
    assert pos_warm == "2,3"
    assert [s["section_key"] for s in feed_warm["sections"]] == ["for_you", "because_you_read"]
    assert feed_warm["sections"] == feed_cold["sections"]
    assert feed_warm["dismissed_article_urls"] == [items[5].canonical_url]

    returned_ids = {
        str(card["catalog_item_id"])
        for sec in feed_warm["sections"]
        for card in sec["cards"]
    }
    assert str(items[2].id) not in returned_ids, "saved-completed item must stay excluded"
    assert str(items[3].id) not in returned_ids, "completion-signal item must stay excluded"
    assert str(items[5].id) not in returned_ids, "dismissed item must stay excluded"
    assert str(items[4].id) in returned_ids, "explicitly marked-unread item must remain eligible"

    # Tight steady-state SQL round-trip budget (completed_window_positions + personalized_only build_discover_feed).
    # PostgreSQL executes 1 additional GIN-indexed JSONB recall query (_json_metadata_candidate_recall).
    max_warm_queries = 10 if connection.vendor == "postgresql" else 9
    assert len(warm_sql) <= max_warm_queries, (
        f"Expected <= {max_warm_queries} warm SQL queries, got {len(warm_sql)}: {warm_sql}"
    )
    if connection.vendor == "postgresql":
        assert any(
            "union all" in q and '"published_at" is not null' in q and "coalesce" not in q
            for q in warm_sql
        ), "PostgreSQL recency recall must use indexed UNION ALL without COALESCE sort"
    assert not any("discovery_author_identity" in q for q in warm_sql), (
        "AuthorIdentity query must be skipped when no AuthorProfile rows match"
    )
    assert not any("discovery_recommendation_snapshot" in q for q in warm_sql)

    # Verify AuthorIdentity resolution still works via index-only lookup (without joining AuthorProfile)
    # when a known AuthorProfile writes on a secondary domain.
    prof = AuthorProfile.objects.create(
        display_name="Writer 4",
        normalized_name="writer 4",
        primary_domain="primary-blog.example.org",
        avatar_source_url="https://primary-blog.example.org/writer4.jpg",
    )
    AuthorIdentity.objects.create(
        author=prof,
        domain="systems.example.org",
        platform="web",
        profile_slug="writer-4",
        profile_url="https://systems.example.org/authors/writer-4",
        profile_url_hash="a" * 64,
    )
    with CaptureQueriesContext(connection) as ident_ctx:
        author_map = discovery_service._lookup_card_authors([items[4]])
    assert author_map[("writer 4", "systems.example.org")] == (
        prof.id,
        "https://primary-blog.example.org/writer4.jpg",
    )
    ident_queries = [q["sql"].lower() for q in ident_ctx.captured_queries if "discovery_author_identity" in q["sql"].lower()]
    assert len(ident_queries) == 1
    assert "join" not in ident_queries[0], "AuthorIdentity lookup must avoid joining full AuthorProfile rows"

    # Verify _bm25_candidate_recall skips hydration query when all IDs are already in known_items.
    monkeypatch_rows = [(items[6].id, 1.0, 0.9)]
    with CaptureQueriesContext(connection) as bm25_ctx:
        class _FakeCursor:
            def __enter__(self): return self
            def __exit__(self, *args): return False
            def execute(self, *args, **kwargs): return None
            def fetchall(self): return monkeypatch_rows

        orig_tin = discovery_service._tin_indexes_available
        orig_cursor = connection.cursor
        try:
            discovery_service._tin_indexes_available = lambda: True
            connection.cursor = lambda *a, **kw: _FakeCursor()
            hits = discovery_service._bm25_candidate_recall(
                base_qs=discovery_service._active_discover_base_qs().select_related(None),
                query_texts=["distributed", "consensus"],
                exclude_ids=set(),
                suppression=discovery_service._SuppressionFilter(set(), set(), set(), set()),
                known_items={items[6].id: items[6]},
            )
        finally:
            discovery_service._tin_indexes_available = orig_tin
            connection.cursor = orig_cursor
    assert [h.item.id for h in hits] == [items[6].id]
    assert len(bm25_ctx.captured_queries) == 0, "known_items hit must skip redundant DB hydration query"


def test_postgres_recency_recall_compiles_to_indexed_union_without_coalesce_sort():
    from django.db.backends.postgresql.base import DatabaseWrapper as PgWrapper
    from django.db.backends.postgresql.compiler import SQLCompiler as PgCompiler

    from apps.discovery import service as discovery_service

    pg_conn = PgWrapper(
        {
            "ENGINE": "django.db.backends.postgresql",
            "NAME": "test",
            "USER": "",
            "PASSWORD": "",
            "HOST": "",
            "PORT": "",
            "ATOMIC_REQUESTS": False,
            "AUTOCOMMIT": True,
            "CONN_MAX_AGE": 0,
            "CONN_HEALTH_CHECKS": False,
            "OPTIONS": {},
            "TIME_ZONE": "UTC",
        }
    )
    fake_user = UserProfile(id="11111111-1111-4111-8111-111111111111", clerk_user_id="pg_sql_check")
    base_qs = discovery_service._exclude_completed_for_user(
        discovery_service._active_discover_base_qs()
        .select_related(None)
        .defer(*discovery_service._DEFERRED_CATALOG_CARD_FIELDS),
        fake_user,
    )
    dated = base_qs.filter(published_at__isnull=False).order_by("-published_at", "-discovered_at")[:150]
    undated = base_qs.filter(published_at__isnull=True).order_by("-discovered_at")[:150]
    sql, _ = PgCompiler(dated.union(undated, all=True).query, pg_conn, using="default").as_sql()
    assert "UNION ALL" in sql
    assert sql.count("LIMIT 150") == 2
    assert "COALESCE" not in sql
    assert "NOT EXISTS" in sql

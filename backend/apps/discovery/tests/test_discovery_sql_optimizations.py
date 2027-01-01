"""Permanent SQL and query-count regression tests for Discover hot-path & sync optimizations."""

from __future__ import annotations

import hashlib
import math
from datetime import UTC, datetime, timedelta

import pytest
from django.db import connection
from django.db.backends.postgresql.base import DatabaseWrapper as PgWrapper
from django.db.backends.postgresql.compiler import SQLCompiler as PgCompiler
from django.test.utils import CaptureQueriesContext
from django.utils import timezone
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery import service as discovery_service
from apps.discovery.catalog_sync_api import router as catalog_sync_router
from apps.discovery.directory_authority import build_directory_authority
from apps.discovery.models import (
    ArticleDecision,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    PlatformEngagementSignal,
    UserPreference,
    UserSignal,
)
from apps.library.models import CanonicalArticle, LibraryItem

pytestmark = pytest.mark.django_db

WORKER_SECRET = "test-sql-opt-worker-secret"
AUTH_HEADERS = {"X-Worker-Secret": WORKER_SECRET}


def _pg_wrapper() -> PgWrapper:
    conn = PgWrapper(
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
    # Offline SQL compilation for select_for_update queries (no live DB connection needed).
    conn.get_autocommit = lambda: False  # type: ignore[method-assign]
    return conn


@pytest.fixture
def sync_client(monkeypatch, db):
    monkeypatch.setenv("WORKER_SHARED_SECRET", WORKER_SECRET)
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: None)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_discovery_sql_opt_api")
    test_api.add_router("/discover", catalog_sync_router)
    return TestClient(test_api)


def _sync_batch_payload(
    urls: list[str],
    *,
    sync_key: str = "full:2026-12-22:batch-1",
    run_date: str = "2026-12-22",
    source_slug: str = "perf-tech-blog",
    feed_url: str = "https://perfblog.example.org/rss.xml",
    manual_feed_url: str | None = None,
    include_sources: bool = True,
) -> dict:
    sources = (
        [
            {
                "slug": source_slug,
                "name": "Perf Tech Blog",
                "domain": "perfblog.example.org",
                "feed_url": feed_url,
                "adapter": "rss",
                "source_category": "independent_blog",
                "topics": ["engineering"],
                "daily_candidate_budget": 25,
            }
        ]
        if include_sources
        else []
    )
    items = []
    for idx, url in enumerate(urls):
        item: dict = {
            "canonical_url": url,
            "title": f"Deep Systems Essay {idx}",
            "summary": f"Substantive analysis of query planning {idx}.",
            "author_name": f"Author {idx}",
            "source_slug": source_slug,
            "source_name": "Perf Tech Blog",
            "source_domain": "perfblog.example.org",
            "cover_image_url": f"https://cdn.perfblog.example.org/cover-{idx}.jpg",
            "detected_language": "en",
            "topics": ["engineering", "systems"],
            "reading_time_minutes": 8,
            "word_count": 1600,
            "published_at": "2026-12-22T01:00:00Z",
            "discovered_at": "2026-12-22T01:05:00Z",
            "content_kind": "article",
            "external_guid": f"perf:{idx}",
            "metadata_enrichment_state": "succeeded",
            "quality_weight": 0.88,
            "external_bookmarks": 42,
        }
        if manual_feed_url is not None:
            item["manual_feed_url"] = manual_feed_url
        items.append(item)
    return {
        "run_date": run_date,
        "sync_key": sync_key,
        "sources": sources,
        "items": items,
    }


def _create_public_item(
    *,
    url: str,
    title: str,
    summary: str = "Detailed systems engineering essay on databases and query plans.",
    source: DiscoverySource | None = None,
    source_domain: str = "systems.example.org",
    topics: list[str] | None = None,
    published_at: datetime | None = None,
    quality_score: float | None = 0.85,
    access_state: str = CanonicalArticle.AccessState.PUBLIC_FULL,
) -> CatalogItem:
    url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
    ts = published_at or timezone.now() - timedelta(hours=2)
    article = CanonicalArticle.objects.create(
        canonical_url=url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=access_state,
        source_domain=source_domain,
        title=title,
        detected_language="en",
        published_at=ts,
    )
    return CatalogItem.objects.create(
        article=article,
        source=source,
        canonical_url=url,
        url_hash=url_hash,
        title=title,
        summary=summary,
        source_name=source.name if source else source_domain,
        source_domain=source_domain,
        detected_language="en",
        topics=topics if topics is not None else ["engineering"],
        published_at=ts,
        discovered_at=ts,
        quality_score=quality_score,
        rights_state=CatalogItem.RightsState.METADATA_ONLY,
        triage_action=CatalogItem.TriageAction.PASS,
    )


# ---------------------------------------------------------------------------
# P0-4: upsert_discover_catalog_batch SQL optimizations
# ---------------------------------------------------------------------------


def test_upsert_batch_skips_n_plus_one_article_reloads_and_noop_updates(sync_client):
    urls = [f"https://perfblog.example.org/posts/sql-opt-{i}" for i in range(5)]
    initial_payload = _sync_batch_payload(urls, sync_key="full:2026-12-22:run-1")

    first_resp = sync_client.post("/discover/catalog/upsert-batch", headers=AUTH_HEADERS, json=initial_payload)
    assert first_resp.status_code == 200, first_resp.content
    assert first_resp.json()["items_upserted"] == 5

    # 1. Exact replay: zero standalone CanonicalArticle SELECTs, zero CatalogItem UPDATEs,
    #    zero CanonicalArticle UPDATEs (word_count already set).
    with CaptureQueriesContext(connection) as replay_ctx:
        replay_resp = sync_client.post(
            "/discover/catalog/upsert-batch", headers=AUTH_HEADERS, json=initial_payload
        )
    assert replay_resp.status_code == 200, replay_resp.content
    assert replay_resp.json()["items_upserted"] == 5

    replay_sqls = [q["sql"] for q in replay_ctx.captured_queries]
    standalone_article_selects = [
        sql
        for sql in replay_sqls
        if 'FROM "library_canonical_article"' in sql and 'FROM "discovery_catalog_item"' not in sql
    ]
    catalog_updates = [sql for sql in replay_sqls if sql.startswith('UPDATE "discovery_catalog_item"')]
    article_updates = [sql for sql in replay_sqls if sql.startswith('UPDATE "library_canonical_article"')]

    assert standalone_article_selects == [], f"Unexpected standalone CanonicalArticle SELECTs: {standalone_article_selects}"
    assert catalog_updates == [], f"Unchanged replay must skip CatalogItem UPDATEs: {catalog_updates}"
    assert article_updates == [], f"Existing word_count must skip CanonicalArticle UPDATEs: {article_updates}"

    # 2. Metadata-unchanged sync with a new sync_key: UPDATE touches only ranking_features + updated_at
    #    (enabling PostgreSQL HOT updates without touching GIN/TIN-indexed columns).
    next_sync_payload = _sync_batch_payload(urls, sync_key="full:2026-12-22:run-2")
    with CaptureQueriesContext(connection) as hot_ctx:
        hot_resp = sync_client.post(
            "/discover/catalog/upsert-batch", headers=AUTH_HEADERS, json=next_sync_payload
        )
    assert hot_resp.status_code == 200, hot_resp.content
    assert hot_resp.json()["items_upserted"] == 5

    hot_sqls = [q["sql"] for q in hot_ctx.captured_queries]
    hot_standalone_article_selects = [
        sql
        for sql in hot_sqls
        if 'FROM "library_canonical_article"' in sql and 'FROM "discovery_catalog_item"' not in sql
    ]
    hot_catalog_updates = [sql for sql in hot_sqls if sql.startswith('UPDATE "discovery_catalog_item"')]
    assert hot_standalone_article_selects == []
    assert len(hot_catalog_updates) == 5
    for update_sql in hot_catalog_updates:
        set_clause = update_sql.split("SET ", 1)[1].split(" WHERE ", 1)[0]
        assert '"ranking_features"' in set_clause
        assert '"updated_at"' in set_clause
        for indexed_col in ('"topics"', '"authors"', '"title"', '"summary"'):
            assert indexed_col not in set_clause, f"HOT-update violated; touched {indexed_col}: {update_sql}"


def test_upsert_batch_select_for_update_locks_only_catalog_item_on_postgres():
    qs = CatalogItem.objects.select_related("article").select_for_update(of=("self",)).filter(url_hash="a" * 64)
    sql, _ = PgCompiler(qs.query, _pg_wrapper(), using="default").as_sql()
    assert 'FOR UPDATE OF "discovery_catalog_item"' in sql
    assert 'library_canonical_article' in sql  # joined via select_related
    assert 'FOR UPDATE OF "discovery_catalog_item", "library_canonical_article"' not in sql


def test_upsert_batch_manual_refresh_hoists_inactive_alias_query_out_of_loop(sync_client):
    active_source = DiscoverySource.objects.create(
        name="Manual Active Feed",
        feed_url="https://manual-opt.example.org/rss.xml",
        site_domain="manual-opt.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    DiscoverySource.objects.create(
        name="Unrelated Paused Feed",
        feed_url="https://paused-other.example.org/rss.xml",
        site_domain="paused-other.example.org",
        is_active=False,
        is_withdrawn=False,
    )

    urls = [f"https://manual-opt.example.org/article-{i}" for i in range(4)]
    payload = _sync_batch_payload(
        urls,
        sync_key="free-refresh:manual:hoist-check",
        source_slug="manual-active",
        feed_url=active_source.feed_url,
        manual_feed_url=active_source.feed_url,
        include_sources=False,
    )
    for item in payload["items"]:
        item["source_domain"] = "manual-opt.example.org"

    with CaptureQueriesContext(connection) as ctx:
        resp = sync_client.post("/discover/catalog/upsert-batch", headers=AUTH_HEADERS, json=payload)
    assert resp.status_code == 200, resp.content
    assert resp.json()["items_upserted"] == 4

    inactive_alias_queries = [
        q["sql"]
        for q in ctx.captured_queries
        if f'FROM "{DiscoverySource._meta.db_table}"' in q["sql"]
        and '"is_active"' in q["sql"]
        and '"is_withdrawn"' in q["sql"]
        and " OR " in q["sql"]
    ]
    assert len(inactive_alias_queries) == 1, (
        f"Expected hoisted inactive/withdrawn alias query to run once per batch, saw {len(inactive_alias_queries)}"
    )

    # Correctness check: a paused alias with the same canonical feed key must still block manual refresh.
    DiscoverySource.objects.create(
        name="Paused Case Alias",
        feed_url="https://MANUAL-OPT.EXAMPLE.ORG/rss.xml",
        site_domain="manual-opt.example.org",
        is_active=False,
        is_withdrawn=False,
    )
    blocked_resp = sync_client.post("/discover/catalog/upsert-batch", headers=AUTH_HEADERS, json=payload)
    assert blocked_resp.status_code == 200, blocked_resp.content
    assert blocked_resp.json()["blocked_items"] == 4
    assert blocked_resp.json()["items_upserted"] == 0


# ---------------------------------------------------------------------------
# P0-3: Lightweight source_kind filtering & no LOWER(...) scans on source-directory
# ---------------------------------------------------------------------------


def test_source_directory_source_kind_and_acquisition_skip_lower_author_scans(sync_client):
    DiscoverySource.objects.create(
        name="Apple Podcasts Tech Chart",
        feed_url="https://feeds.podcasts.example.org/tech.xml",
        site_domain="podcasts.example.org",
        source_kind=DiscoverySource.SourceKind.PODCAST_CHART,
        source_category=DiscoverySource.SourceCategory.PODCAST_EPISODES,
        default_topics=["podcasts"],
    )
    DiscoverySource.objects.create(
        name="Custom Substack Blog",
        feed_url="https://essays.custom.example.org/feed",
        site_domain="essays.custom.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        default_topics=["essays"],
    )
    author = AuthorProfile.objects.create(
        display_name="Substack Writer",
        normalized_name="substack writer",
        primary_domain="essays.custom.example.org",
        feed_url="https://essays.custom.example.org/feed",
    )
    AuthorIdentity.objects.create(
        author=author,
        platform="substack",
        domain="www.essays.custom.example.org",
    )

    # 1. source_kind=podcast_chart skips BOTH AuthorProfile and AuthorIdentity completely.
    with CaptureQueriesContext(connection) as podcast_ctx:
        podcast_resp = sync_client.get(
            "/discover/catalog/source-directory?source_kind=podcast_chart",
            headers=AUTH_HEADERS,
        )
    assert podcast_resp.status_code == 200, podcast_resp.content
    podcast_sources = podcast_resp.json()["sources"]
    assert len(podcast_sources) == 1
    assert podcast_sources[0]["kind"] == "podcast"
    assert podcast_sources[0]["feed_url"] == "https://feeds.podcasts.example.org/tech.xml"
    podcast_sql = " ".join(q["sql"].lower() for q in podcast_ctx.captured_queries)
    assert "discovery_author_profile" not in podcast_sql
    assert "discovery_author_identity" not in podcast_sql
    assert "lower(" not in podcast_sql

    # 2. purpose=acquisition + source_kind=podcast_chart executes only the single DiscoverySource query.
    with CaptureQueriesContext(connection) as acq_podcast_ctx:
        acq_podcast_resp = sync_client.get(
            "/discover/catalog/source-directory?purpose=acquisition&source_kind=podcast_chart",
            headers=AUTH_HEADERS,
        )
    assert acq_podcast_resp.status_code == 200, acq_podcast_resp.content
    assert len(acq_podcast_resp.json()["sources"]) == 1
    assert acq_podcast_resp.json()["sources"][0]["topics"] == []
    assert len(acq_podcast_ctx.captured_queries) == 1

    # 3. purpose=acquisition (all source kinds) skips AuthorProfile and uses indexed platform='substack'
    #    with zero LOWER(...) / LIKE scans while preserving Substack classification.
    with CaptureQueriesContext(connection) as acq_ctx:
        acq_resp = sync_client.get(
            "/discover/catalog/source-directory?purpose=acquisition",
            headers=AUTH_HEADERS,
        )
    assert acq_resp.status_code == 200, acq_resp.content
    by_feed = {row["feed_url"]: row for row in acq_resp.json()["sources"]}
    assert by_feed["https://essays.custom.example.org/feed"]["source_category"] == "substack"
    acq_sql = " ".join(q["sql"].lower() for q in acq_ctx.captured_queries)
    assert "discovery_author_profile" not in acq_sql
    assert "lower(" not in acq_sql
    assert " like " not in acq_sql

    # 4. Backward compatibility when source_kind is omitted: returns both sources and author metadata.
    legacy_resp = sync_client.get("/discover/catalog/source-directory", headers=AUTH_HEADERS)
    assert legacy_resp.status_code == 200, legacy_resp.content
    legacy_by_feed = {row["feed_url"]: row for row in legacy_resp.json()["sources"]}
    assert len(legacy_by_feed) == 2
    assert legacy_by_feed["https://essays.custom.example.org/feed"]["default_author"] == "Substack Writer"


# ---------------------------------------------------------------------------
# P1-5: get_related_catalog_items uses NOT EXISTS anti-joins (no NOT IN union)
# ---------------------------------------------------------------------------


def test_get_related_catalog_items_uses_not_exists_without_not_in_subplan():
    user = UserProfile.objects.create(clerk_user_id="related-anti-join-user", email="related@example.org")
    anchor = _create_public_item(
        url="https://systems.example.org/anchor-query-plans",
        title="PostgreSQL Query Planner Deep Dive",
        topics=["engineering", "databases"],
    )
    unread_related = _create_public_item(
        url="https://systems.example.org/unread-index-scans",
        title="PostgreSQL Index Scans and Anti-Joins",
        topics=["engineering", "databases"],
    )
    completed_lib = _create_public_item(
        url="https://systems.example.org/completed-lib-item",
        title="PostgreSQL Completed Library Article",
        topics=["engineering", "databases"],
    )
    completed_sig = _create_public_item(
        url="https://systems.example.org/completed-sig-item",
        title="PostgreSQL Completed Signal Article",
        topics=["engineering", "databases"],
    )
    read_sig = _create_public_item(
        url="https://systems.example.org/valid-read-item",
        title="PostgreSQL Valid Read Article",
        topics=["engineering", "databases"],
    )

    LibraryItem.objects.create(user=user, article=completed_lib.article, read_completed=True)
    UserSignal.objects.create(
        user=user,
        catalog_item=completed_sig,
        event_type=UserSignal.EventType.COMPLETION,
        dwell_seconds=90,
    )
    UserSignal.objects.create(
        user=user,
        catalog_item=read_sig,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=60,
    )

    with CaptureQueriesContext(connection) as ctx:
        cards = discovery_service.get_related_catalog_items(
            anchor_item=anchor,
            user=user,
            limit=5,
        )

    returned_ids = {str(card["catalog_item_id"]) for card in cards}
    assert returned_ids == {str(unread_related.id)}

    catalog_recall_sqls = [
        q["sql"]
        for q in ctx.captured_queries
        if 'FROM "discovery_catalog_item"' in q["sql"] and "NOT EXISTS" in q["sql"]
    ]
    assert catalog_recall_sqls, "Expected get_related_catalog_items recall queries to use NOT EXISTS"
    for sql in catalog_recall_sqls:
        assert "NOT IN" not in sql, f"Unexpected NOT IN subplan in related recall SQL: {sql}"
        assert sql.count("NOT EXISTS") >= 3, f"Expected 3 NOT EXISTS anti-joins (lib, completion, reads): {sql}"

    # After history reset, the valid_read item is eligible again while Library completion stays excluded.
    UserPreference.objects.create(user=user, last_reset_at=timezone.now() + timedelta(seconds=1))
    cards_after_reset = discovery_service.get_related_catalog_items(
        anchor_item=anchor,
        user=user,
        limit=5,
    )
    returned_after_reset = {str(card["catalog_item_id"]) for card in cards_after_reset}
    assert str(unread_related.id) in returned_after_reset
    assert str(read_sig.id) in returned_after_reset
    assert str(completed_lib.id) not in returned_after_reset


# ---------------------------------------------------------------------------
# P2-1: Single UserSignal query in _recompute_platform_engagement + CatalogItem-only lock
# ---------------------------------------------------------------------------


def test_recompute_platform_engagement_single_user_signal_query_exact_parity():
    now = datetime(2026, 12, 22, 12, 0, 0, tzinfo=UTC)
    item = _create_public_item(
        url="https://systems.example.org/engagement-rollup",
        title="Engagement Rollup Test Article",
        published_at=now - timedelta(days=3),
    )
    u1 = UserProfile.objects.create(clerk_user_id="eng-u1", email="u1@example.org")
    u2 = UserProfile.objects.create(clerk_user_id="eng-u2", email="u2@example.org")
    u3 = UserProfile.objects.create(clerk_user_id="eng-u3", email="u3@example.org")
    u4 = UserProfile.objects.create(clerk_user_id="eng-u4", email="u4@example.org")

    # Within 24h (6h ago): u1 valid_read + completion
    s1 = UserSignal.objects.create(
        user=u1, catalog_item=item, event_type=UserSignal.EventType.VALID_READ, dwell_seconds=60
    )
    s2 = UserSignal.objects.create(
        user=u1, catalog_item=item, event_type=UserSignal.EventType.COMPLETION, dwell_seconds=120
    )
    # Between 24h and 7d (48h ago): u2 valid_read
    s3 = UserSignal.objects.create(
        user=u2, catalog_item=item, event_type=UserSignal.EventType.VALID_READ, dwell_seconds=45
    )
    # Older than 7d (8d ago): u3 valid_read (excluded from both)
    s4 = UserSignal.objects.create(
        user=u3, catalog_item=item, event_type=UserSignal.EventType.VALID_READ, dwell_seconds=45
    )
    # Anomaly-flagged within 24h: u4 favorite (excluded from both)
    s5 = UserSignal.objects.create(
        user=u4,
        catalog_item=item,
        event_type=UserSignal.EventType.FAVORITE,
        is_anomaly_flagged=True,
    )
    UserSignal.objects.filter(pk__in=[s1.pk, s2.pk, s5.pk]).update(created_at=now - timedelta(hours=6))
    UserSignal.objects.filter(pk=s3.pk).update(created_at=now - timedelta(hours=48))
    UserSignal.objects.filter(pk=s4.pk).update(created_at=now - timedelta(days=8))

    with CaptureQueriesContext(connection) as ctx:
        discovery_service._recompute_platform_engagement(item, now=now, min_unique_users=2)

    signal_table = UserSignal._meta.db_table
    signal_selects = [q["sql"] for q in ctx.captured_queries if f'FROM "{signal_table}"' in q["sql"]]
    assert len(signal_selects) == 1, f"Expected 1 UserSignal query, saw {len(signal_selects)}: {signal_selects}"
    assert '"dwell_seconds"' not in signal_selects[0].split("FROM")[0]

    sig_24h = PlatformEngagementSignal.objects.get(
        catalog_item=item, window_bucket=PlatformEngagementSignal.WindowBucket.HOURS_24
    )
    sig_7d = PlatformEngagementSignal.objects.get(
        catalog_item=item, window_bucket=PlatformEngagementSignal.WindowBucket.DAYS_7
    )

    ln2 = math.log(2.0)
    expected_24h = (
        discovery_service.EVENT_WEIGHTS[UserSignal.EventType.VALID_READ] * math.exp(-ln2 * 6.0 / 12.0)
        + discovery_service.EVENT_WEIGHTS[UserSignal.EventType.COMPLETION] * math.exp(-ln2 * 6.0 / 12.0)
    )
    expected_7d = (
        discovery_service.EVENT_WEIGHTS[UserSignal.EventType.VALID_READ] * math.exp(-ln2 * 6.0 / 72.0)
        + discovery_service.EVENT_WEIGHTS[UserSignal.EventType.COMPLETION] * math.exp(-ln2 * 6.0 / 72.0)
        + discovery_service.EVENT_WEIGHTS[UserSignal.EventType.VALID_READ] * math.exp(-ln2 * 48.0 / 72.0)
    )

    assert sig_24h.unique_valid_reads == 1
    assert sig_24h.unique_completions == 1
    assert sig_24h.meets_min_threshold is False
    assert sig_24h.decayed_score == pytest.approx(round(expected_24h, 6))

    assert sig_7d.unique_valid_reads == 2
    assert sig_7d.unique_completions == 1
    assert sig_7d.meets_min_threshold is True
    assert sig_7d.decayed_score == pytest.approx(round(expected_7d, 6))


def test_record_published_reading_event_avoids_duplicate_item_lookup_and_article_lock():
    user = UserProfile.objects.create(clerk_user_id="pub-read-lock-user", email="publock@example.org")
    item = _create_public_item(
        url="https://systems.example.org/published-read-lock",
        title="Published Read Lock Efficiency",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )

    # Verify the Postgres lock SQL locks ONLY discovery_catalog_item (never library_canonical_article).
    lock_qs = discovery_service._active_discover_base_qs().select_for_update(of=("self",)).filter(
        url_hash=item.url_hash, article__url_hash=item.url_hash
    )
    pg_sql, _ = PgCompiler(lock_qs.query, _pg_wrapper(), using="default").as_sql()
    assert 'FOR UPDATE OF "discovery_catalog_item"' in pg_sql
    assert 'FOR UPDATE OF "discovery_catalog_item", "library_canonical_article"' not in pg_sql

    with CaptureQueriesContext(connection) as ctx:
        accepted = discovery_service.record_published_reading_event(
            user=user,
            digest=item.url_hash,
            event_type=UserSignal.EventType.VALID_READ,
            dwell_seconds=45,
        )
    assert accepted is True

    catalog_selects = [
        q["sql"]
        for q in ctx.captured_queries
        if q["sql"].startswith("SELECT") and 'FROM "discovery_catalog_item"' in q["sql"]
    ]
    assert len(catalog_selects) == 1, f"Expected single locked CatalogItem query, saw {len(catalog_selects)}"

    signal_table = UserSignal._meta.db_table
    engagement_rollup_selects = [
        q["sql"]
        for q in ctx.captured_queries
        if f'FROM "{signal_table}"' in q["sql"]
        and '"event_type"' in q["sql"].split("FROM")[0]
        and '"id"' not in q["sql"].split("FROM")[0]
    ]
    assert len(engagement_rollup_selects) == 1


# ---------------------------------------------------------------------------
# P2-3: directory_authority eliminates giant source_id IN (...) list via join
# ---------------------------------------------------------------------------


def test_directory_authority_uses_source_join_instead_of_giant_source_id_in_list():
    now = timezone.now()
    eligible_a = DiscoverySource.objects.create(
        name="Eligible Journal A",
        feed_url="https://journal-a.example.org/rss.xml",
        site_domain="journal-a.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    eligible_b = DiscoverySource.objects.create(
        name="Eligible Journal B",
        feed_url="https://journal-b.example.org/rss.xml",
        site_domain="journal-b.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    # Inactive, withdrawn, failing, non-subscribable, and alias-vetoed sources must all be excluded.
    inactive_src = DiscoverySource.objects.create(
        name="Inactive Journal",
        feed_url="https://inactive.example.org/rss.xml",
        site_domain="inactive.example.org",
        is_active=False,
        is_withdrawn=False,
    )
    withdrawn_src = DiscoverySource.objects.create(
        name="Withdrawn Journal",
        feed_url="https://withdrawn.example.org/rss.xml",
        site_domain="withdrawn.example.org",
        is_active=True,
        is_withdrawn=True,
    )
    failing_src = DiscoverySource.objects.create(
        name="Failing Journal",
        feed_url="https://failing.example.org/rss.xml",
        site_domain="failing.example.org",
        is_active=True,
        is_withdrawn=False,
        consecutive_failures=5,
    )
    podcast_src = DiscoverySource.objects.create(
        name="Non-Subscribable Podcast Chart",
        feed_url="https://podcast-chart.example.org/chart.xml",
        site_domain="podcast-chart.example.org",
        source_kind=DiscoverySource.SourceKind.PODCAST_CHART,
        is_active=True,
        is_withdrawn=False,
    )
    # Alias-vetoed pair: one healthy row + one withdrawn alias sharing canonical feed key.
    vetoed_healthy = DiscoverySource.objects.create(
        name="Vetoed Healthy Feed",
        feed_url="https://vetoed.example.org/feed",
        site_domain="vetoed.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    DiscoverySource.objects.create(
        name="Vetoed Withdrawn Alias",
        feed_url="http://vetoed.example.org/feed/",
        site_domain="vetoed.example.org",
        is_active=True,
        is_withdrawn=True,
    )

    item_a = _create_public_item(
        url="https://journal-a.example.org/post-1",
        title="Journal A Scored Post",
        source=eligible_a,
        source_domain="journal-a.example.org",
        topics=["engineering"],
        published_at=now - timedelta(days=2),
        quality_score=0.9,
    )
    item_b = _create_public_item(
        url="https://journal-b.example.org/post-1",
        title="Journal B Decision Fallback Post",
        source=eligible_b,
        source_domain="journal-b.example.org",
        topics=["science"],
        published_at=now - timedelta(days=3),
        quality_score=None,
    )
    ArticleDecision.objects.create(
        catalog_item=item_b,
        idempotency_key="dir-auth-fallback-b",
        content_hash=item_b.url_hash,
        evidence_hash="b" * 64,
        composite_score=0.82,
        status=ArticleDecision.DecisionStatus.COMPLETED,
    )
    PlatformEngagementSignal.objects.create(
        catalog_item=item_a,
        window_bucket=PlatformEngagementSignal.WindowBucket.DAYS_7,
        decayed_score=4.5,
        meets_min_threshold=True,
        computed_at=now,
    )
    for bad_src, slug in (
        (inactive_src, "inactive"),
        (withdrawn_src, "withdrawn"),
        (failing_src, "failing"),
        (podcast_src, "podcast"),
        (vetoed_healthy, "vetoed"),
    ):
        _create_public_item(
            url=f"https://{slug}.example.org/post-1",
            title=f"{slug} post",
            source=bad_src,
            source_domain=bad_src.site_domain,
            topics=["news"],
            published_at=now - timedelta(days=1),
            quality_score=0.95,
        )

    with CaptureQueriesContext(connection) as ctx:
        result = build_directory_authority(now=now)

    returned_feeds = {src.feed_url: src for src in result.sources}
    assert set(returned_feeds.keys()) == {eligible_a.feed_url, eligible_b.feed_url}
    assert returned_feeds[eligible_a.feed_url].recent_posts_7d == 1
    assert returned_feeds[eligible_a.feed_url].recent_posts_30d == 1
    assert returned_feeds[eligible_a.feed_url].avg_quality_score == pytest.approx(0.9)
    assert returned_feeds[eligible_b.feed_url].avg_quality_score == pytest.approx(0.82)

    catalog_agg_queries = [
        q["sql"]
        for q in ctx.captured_queries
        if 'FROM "discovery_catalog_item"' in q["sql"] and "GROUP BY" in q["sql"]
    ]
    assert len(catalog_agg_queries) == 1
    agg_sql = catalog_agg_queries[0]
    assert 'INNER JOIN "discovery_source"' in agg_sql
    assert eligible_a.id.hex not in agg_sql and str(eligible_a.id) not in agg_sql
    assert eligible_b.id.hex not in agg_sql and str(eligible_b.id) not in agg_sql


@pytest.mark.django_db
def test_bounded_dated_undated_pg_sql_uses_materialized_cutoff_and_single_triage_predicate():
    """PostgreSQL bounded recency query keeps 1 round trip with MIN(published_at) cutoff and clean triage predicate."""
    pg = _pg_wrapper()
    qs = discovery_service._active_discover_base_qs().select_related(None).defer(
        *discovery_service._DEFERRED_CATALOG_CARD_FIELDS
    )
    sql, params = discovery_service._build_bounded_dated_undated_pg_sql(
        qs,
        bounded_limit=150,
        compiler_conn=pg,
    )
    assert sql.startswith("WITH dated AS MATERIALIZED (")
    assert "MIN(published_at)" in sql
    assert "'-infinity'::timestamptz" in sql
    assert sql.count("%s") == len(params)
    assert "coalesce" not in sql.lower()
    # `_active_discover_base_qs()` must emit `triage_action = %s` directly without redundant `IN (...)`.
    assert "triage_action IN" not in sql


@pytest.mark.django_db
def test_json_metadata_recall_uses_21_day_fast_window_and_falls_back_on_sparse_results(monkeypatch):
    """On PostgreSQL, JSONB recall compiles one InitPlan-gated progressive query and falls back only on heavy suppression."""
    from django.db.backends.postgresql.base import DatabaseWrapper

    pg = DatabaseWrapper(
        {
            "ENGINE": "django.db.backends.postgresql",
            "NAME": "test",
            "USER": "",
            "PASSWORD": "",
            "HOST": "",
            "PORT": "",
            "OPTIONS": {},
            "ATOMIC_REQUESTS": False,
            "AUTOCOMMIT": True,
            "CONN_MAX_AGE": 0,
            "CONN_HEALTH_CHECKS": False,
            "DISABLE_SERVER_SIDE_CURSORS": False,
            "TIME_ZONE": "UTC",
        }
    )
    now = datetime(2026, 12, 25, 12, 0, tzinfo=UTC)
    prog_sql, prog_params = discovery_service._build_progressive_cutoff_pg_sql(
        discovery_service._active_discover_base_qs().filter(topics__contains=["ai"]),
        bounded_limit=150,
        window_raw_limit=175,
        cutoff=now - timedelta(days=21),
        compiler_conn=pg,
    )
    assert prog_sql.startswith("WITH recent_dated AS MATERIALIZED (")
    assert "recent_undated AS MATERIALIZED (" in prog_sql
    assert "older_dated AS MATERIALIZED (" in prog_sql
    assert "UNION ALL" in prog_sql
    assert "coalesce" not in prog_sql.lower()
    assert prog_sql.count("%s") == len(prog_params)

    broad_items = [
        _create_public_item(
            url=f"https://broad.example.org/{i}",
            title=f"Broad AI Essay {i}",
            source_domain=f"broad{i % 3}.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=2),
        )
        for i in range(4)
    ]
    sparse_old = _create_public_item(
        url="https://niche.example.org/old",
        title="Historical Niche Essay",
        source_domain="niche.example.org",
        topics=["niche-topic"],
        published_at=now - timedelta(days=90),
    )

    recorded_queries: list[str] = []
    unbounded_fallbacks: list[datetime | None] = []
    active_raw_rows: list[CatalogItem] = broad_items

    monkeypatch.setattr(discovery_service, "_build_progressive_cutoff_pg_sql", lambda *a, **kw: ("SELECT 1", []))
    monkeypatch.setattr(
        CatalogItem.objects,
        "raw",
        lambda sql, params=(): (recorded_queries.append(sql), list(active_raw_rows))[1],
    )
    monkeypatch.setattr(
        discovery_service,
        "_fetch_bounded_dated_undated_rows",
        lambda qs, *, bounded_limit, cutoff=None: (unbounded_fallbacks.append(cutoff), [sparse_old])[1],
    )
    monkeypatch.setattr(discovery_service, "_is_postgresql", lambda: True)
    monkeypatch.setattr(connection.features, "supports_slicing_ordering_in_compound", True)

    hits_broad = discovery_service._json_metadata_candidate_recall(
        base_qs=CatalogItem.objects.all(),
        topic_slugs=["ai"],
        exclude_ids=set(),
        suppression=discovery_service._SuppressionFilter(set(), set(), set(), set()),
        limit=3,
        now=now,
    )
    assert len(hits_broad) == 3
    assert len(recorded_queries) == 1 and len(unbounded_fallbacks) == 0

    # Sparse topic (< window_raw_limit) already scanned older_* inside the single query: ZERO second query!
    recorded_queries.clear()
    unbounded_fallbacks.clear()
    active_raw_rows = [sparse_old]
    hits_sparse = discovery_service._json_metadata_candidate_recall(
        base_qs=CatalogItem.objects.all(),
        topic_slugs=["niche-topic"],
        exclude_ids=set(),
        suppression=discovery_service._SuppressionFilter(set(), set(), set(), set()),
        limit=10,
        now=now,
    )
    assert len(recorded_queries) == 1 and len(unbounded_fallbacks) == 0
    assert sparse_old in hits_sparse

    # Only if recent saturated `window_raw_limit` (short-circuiting `older_*` in SQL) AND suppression
    # filtered down below `limit`, fall back cleanly to unbounded recall.
    muted_recent = [
        _create_public_item(
            url=f"https://muted-recent.example.org/{i}",
            title=f"Muted AI Essay {i}",
            source_domain="muted-recent.example.org",
            topics=["ai"],
            published_at=now - timedelta(days=1),
        )
        for i in range(28)
    ]
    recorded_queries.clear()
    unbounded_fallbacks.clear()
    active_raw_rows = muted_recent
    hits_suppressed = discovery_service._json_metadata_candidate_recall(
        base_qs=CatalogItem.objects.all(),
        topic_slugs=["ai"],
        exclude_ids=set(),
        suppression=discovery_service._SuppressionFilter(set(), set(), {"muted-recent.example.org"}, set()),
        limit=3,
        now=now,
    )
    assert len(recorded_queries) == 1
    assert unbounded_fallbacks == [None]
    assert sparse_old in hits_suppressed


@pytest.mark.django_db
def test_bm25_recall_skips_completed_subqueries_when_reader_is_none_and_uses_hydrate_qs(monkeypatch):
    """Anonymous BM25 omits library/dedup NOT EXISTS subqueries and hydrates missing IDs via `hydrate_qs`."""
    item = _create_public_item(
        url="https://bm25-opt.example.org/essay",
        title="Postgres Index Tuning",
        topics=["databases"],
    )
    reader = UserProfile.objects.create(clerk_user_id="bm25_reader_guard", email="bm25guard@example.com")
    executed_sql: list[tuple[str, list]] = []

    class FakeCursor:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def execute(self, sql, params):
            executed_sql.append((sql, list(params)))

        def fetchall(self):
            return [(item.id, 2.5, 0.95)]

    monkeypatch.setattr(discovery_service, "_tin_indexes_available", lambda: True)
    monkeypatch.setattr(connection, "cursor", lambda: FakeCursor())

    hydrate_calls: list[str] = []

    class TrackingQS:
        def filter(self, **kwargs):
            hydrate_calls.append("hydrate_qs")
            assert kwargs.get("id__in") == [item.id]
            return [item]

    hits = discovery_service._bm25_candidate_recall(
        base_qs=CatalogItem.objects.none(),
        hydrate_qs=TrackingQS(),  # type: ignore[arg-type]
        query_texts=["postgres", "tuning"],
        exclude_ids=set(),
        suppression=discovery_service._SuppressionFilter(set(), set(), set(), set()),
        reader=None,
    )
    assert len(hits) == 1 and hits[0].item.id == item.id
    assert len(executed_sql) == 1
    assert "FROM library_item li" not in executed_sql[0][0]
    assert "FROM discovery_engagement_dedup e" not in executed_sql[0][0]
    assert hydrate_calls == ["hydrate_qs"]

    # When reader is provided, BM25 completion exclusion must match `_qualified_signals()`
    # for verified `metadata_only` reads with >= MIN_VALID_DWELL_SECONDS (no read leakage via `hydrate_qs`).
    executed_sql.clear()
    hits_auth = discovery_service._bm25_candidate_recall(
        base_qs=CatalogItem.objects.none(),
        hydrate_qs=TrackingQS(),  # type: ignore[arg-type]
        query_texts=["postgres", "tuning"],
        exclude_ids=set(),
        suppression=discovery_service._SuppressionFilter(set(), set(), set(), set()),
        reader=reader,
    )
    assert len(hits_auth) == 1
    auth_sql, auth_params = executed_sql[0]
    assert "a.access_state = 'metadata_only'" in auth_sql
    assert "e.published_body_verified = TRUE" in auth_sql
    assert "e.dwell_seconds >= %s" in auth_sql
    assert discovery_service.MIN_VALID_DWELL_SECONDS in auth_params


@pytest.mark.django_db
def test_directory_authority_consolidates_writer_language_and_aggregates_decisions_in_sql():
    """Writer metrics consolidate stats + language into 1 AuthorArticle scan and aggregate ArticleDecision in SQL."""
    now = timezone.now()
    author_scored = AuthorProfile.objects.create(
        display_name="Scored Writer",
        normalized_name="scored writer",
        primary_domain="scored.example.org",
        feed_url="https://scored.example.org/rss.xml",
        identity_conflict=False,
        article_count=2,
        verified_at=now - timedelta(days=5),
    )
    author_unscored_with_dec = AuthorProfile.objects.create(
        display_name="Fallback Decision Writer",
        normalized_name="fallback decision writer",
        primary_domain="fallback-dec.example.org",
        feed_url="https://fallback-dec.example.org/rss.xml",
        identity_conflict=False,
        article_count=3,
        verified_at=now - timedelta(days=4),
    )
    author_unscored_empty = AuthorProfile.objects.create(
        display_name="No Decision Writer",
        normalized_name="no decision writer",
        primary_domain="empty-dec.example.org",
        feed_url="https://empty-dec.example.org/rss.xml",
        identity_conflict=False,
        article_count=4,
    )

    scored_item = _create_public_item(
        url="https://scored.example.org/p1",
        title="Scored Item",
        source_domain="scored.example.org",
        published_at=now - timedelta(days=2),
        quality_score=0.85,
    )
    scored_item.detected_language = "en"
    scored_item.save(update_fields=["detected_language"])
    AuthorArticle.objects.create(
        author=author_scored,
        canonical_url=scored_item.canonical_url,
        url_hash=scored_item.url_hash,
        title=scored_item.title,
        source_domain="scored.example.org",
        published_at=scored_item.published_at,
        catalog_item=scored_item,
    )

    # Unscored item with multiple ArticleDecisions (must pick latest updated/created and clamp to [0, 1])
    dec_item_1 = _create_public_item(
        url="https://fallback-dec.example.org/p1",
        title="Fallback One",
        source_domain="fallback-dec.example.org",
        published_at=now - timedelta(days=1),
        quality_score=None,
    )
    dec_item_1.detected_language = "ja"
    dec_item_1.save(update_fields=["detected_language"])
    old_dec = ArticleDecision.objects.create(
        catalog_item=dec_item_1,
        idempotency_key="writer-dec-old",
        content_hash=dec_item_1.url_hash,
        evidence_hash="1" * 64,
        composite_score=0.2,
        status=ArticleDecision.DecisionStatus.COMPLETED,
    )
    ArticleDecision.objects.filter(pk=old_dec.pk).update(updated_at=now - timedelta(days=2))
    ArticleDecision.objects.create(
        catalog_item=dec_item_1,
        idempotency_key="writer-dec-new-clamped",
        content_hash=dec_item_1.url_hash,
        evidence_hash="2" * 64,
        composite_score=1.4,
        status=ArticleDecision.DecisionStatus.COMPLETED,
    )
    AuthorArticle.objects.create(
        author=author_unscored_with_dec,
        canonical_url=dec_item_1.canonical_url,
        url_hash=dec_item_1.url_hash,
        title=dec_item_1.title,
        source_domain="fallback-dec.example.org",
        published_at=dec_item_1.published_at,
        catalog_item=dec_item_1,
    )

    # Second unscored item with failed decision (ignored) + valid 0.5 decision
    dec_item_2 = _create_public_item(
        url="https://fallback-dec.example.org/p2",
        title="Fallback Two",
        source_domain="fallback-dec.example.org",
        published_at=now - timedelta(days=3),
        quality_score=None,
    )
    dec_item_2.detected_language = "ja"
    dec_item_2.save(update_fields=["detected_language"])
    ArticleDecision.objects.create(
        catalog_item=dec_item_2,
        idempotency_key="writer-dec-2-ok",
        content_hash=dec_item_2.url_hash,
        evidence_hash="3" * 64,
        composite_score=0.5,
        status=ArticleDecision.DecisionStatus.COMPLETED,
    )
    ArticleDecision.objects.create(
        catalog_item=dec_item_2,
        idempotency_key="writer-dec-2-failed",
        content_hash=dec_item_2.url_hash,
        evidence_hash="4" * 64,
        composite_score=0.99,
        status=ArticleDecision.DecisionStatus.FAILED,
    )
    AuthorArticle.objects.create(
        author=author_unscored_with_dec,
        canonical_url=dec_item_2.canonical_url,
        url_hash=dec_item_2.url_hash,
        title=dec_item_2.title,
        source_domain="fallback-dec.example.org",
        published_at=dec_item_2.published_at,
        catalog_item=dec_item_2,
    )

    # Unscored item without any ArticleDecision
    no_dec_item = _create_public_item(
        url="https://empty-dec.example.org/p1",
        title="No Decision Item",
        source_domain="empty-dec.example.org",
        published_at=now - timedelta(days=1),
        quality_score=None,
    )
    AuthorArticle.objects.create(
        author=author_unscored_empty,
        canonical_url=no_dec_item.canonical_url,
        url_hash=no_dec_item.url_hash,
        title=no_dec_item.title,
        source_domain="empty-dec.example.org",
        published_at=no_dec_item.published_at,
        catalog_item=no_dec_item,
    )

    with CaptureQueriesContext(connection) as ctx:
        res = build_directory_authority(now=now)

    writers_by_id = {w.id: w for w in res.writers}
    assert writers_by_id[str(author_scored.id)].language == "en"
    assert writers_by_id[str(author_unscored_with_dec.id)].language == "ja"
    # Quality component = ((min(1.0, 1.4) + 0.5) / 2) * 40 = 0.75 * 40 = 30.0 (+ recency/depth/verified)
    dec_writer_score = writers_by_id[str(author_unscored_with_dec.id)].authority_score
    empty_writer_score = writers_by_id[str(author_unscored_empty.id)].authority_score
    assert dec_writer_score > empty_writer_score + 20.0

    sqls = [q["sql"].lower() for q in ctx.captured_queries]
    author_article_queries = [s for s in sqls if 'from "discovery_author_article"' in s]
    # Only: (1) consolidated stats+lang, (2) SQL-aggregated unscored decisions,
    # (3) missing_lang canonical fallback, (4) topic sample, (5) source attribution — NO raw pair dump!
    lang_queries = [s for s in author_article_queries if '"detected_language"' in s]
    assert len(lang_queries) == 1, f"CatalogItem language must be folded into main AuthorArticle agg: {lang_queries}"
    assert "group by" in lang_queries[0]

    # Never select raw (author_id, catalog_item_id) pairs without GROUP BY for fallback.
    raw_pair_queries = [
        s
        for s in author_article_queries
        if '"catalog_item_id"' in s and "group by" not in s and "limit" not in s
    ]
    assert raw_pair_queries == [], f"Unexpected unaggregated AuthorArticle UUID pair scan: {raw_pair_queries}"
    # Never issue a standalone ArticleDecision IN (...) list for unscored writer items.
    standalone_decision_queries = [
        s
        for s in sqls
        if s.strip().startswith('select "discovery_article_decision"')
    ]
    assert standalone_decision_queries == [], f"Expected ArticleDecision aggregation inside SQL: {standalone_decision_queries}"


def test_build_discover_feed_bm25_hydration_defers_canonical_article_join(monkeypatch):
    """BM25 missing_ids hydration in build_discover_feed must not join library_canonical_article."""
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="bm25-no-join-u1", email="bm25-no-join@example.org")
    UserPreference.objects.create(
        user=user, personalization_enabled=True, preferred_topics=["durable-systems"]
    )
    src = DiscoverySource.objects.create(
        name="Evergreen Blog",
        feed_url="https://evergreen-join.example.org/rss.xml",
        site_domain="evergreen-join.example.org",
        is_active=True,
    )
    url = "https://evergreen-join.example.org/articles/systems"
    url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
    art = CanonicalArticle.objects.create(
        url_hash=url_hash,
        canonical_url=url,
        source_domain="evergreen-join.example.org",
        title="Durable Systems Architecture",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    evergreen = CatalogItem.objects.create(
        article=art,
        source=src,
        url_hash=url_hash,
        canonical_url=url,
        title="Durable Systems Architecture",
        summary="Long-lived distributed systems design notes.",
        source_name="Evergreen Blog",
        source_domain="evergreen-join.example.org",
        topics=["durable-systems"],
        rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
        triage_action=CatalogItem.TriageAction.PASS,
        published_at=now - timedelta(days=30),
    )

    bm25_hydrate_sqls: list[str] = []

    def fake_bm25_recall(*, hydrate_qs=None, **kwargs):
        assert hydrate_qs is not None
        with CaptureQueriesContext(connection) as hctx:
            rows = list(hydrate_qs.filter(id__in=[evergreen.id]))
        bm25_hydrate_sqls.extend(q["sql"].lower() for q in hctx.captured_queries)
        return [
            discovery_service.BM25RecallHit(
                item=rows[0], relative_score=0.95, evidence="bm25_title_summary"
            )
        ]

    monkeypatch.setattr(discovery_service, "_bm25_candidate_recall", fake_bm25_recall)
    feed = discovery_service.build_discover_feed(
        user=user, limit_per_section=10, personalized_only=True, now=now
    )
    assert any(
        card["catalog_item_id"] == evergreen.id
        for sec in feed["sections"]
        if sec["section_key"] == "for_you"
        for card in sec["cards"]
    )
    assert bm25_hydrate_sqls
    assert all("library_canonical_article" in sql for sql in bm25_hydrate_sqls)  # WHERE filter EXISTS/IN may ref or join
    # SELECT projection itself must never select library_canonical_article columns via select_related("article").
    for sql in bm25_hydrate_sqls:
        select_clause = sql.split(" from ", 1)[0]
        assert '"library_canonical_article"' not in select_clause, f"Unexpected CanonicalArticle column in SELECT: {select_clause}"

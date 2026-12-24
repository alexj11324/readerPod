"""Pillars 1, 2, 4 & 5: SQL Query Budgets, 10x Scale-Shape Tests, Real Postgres EXPLAIN Gate,
and PerformanceTelemetryMiddleware verification.
"""

from __future__ import annotations

import hashlib
import json
import logging
import time
from datetime import UTC, datetime, timedelta
from typing import Any

import pytest
from django.db import connection
from django.http import HttpRequest, HttpResponse
from django.test import Client, RequestFactory
from django.test.utils import CaptureQueriesContext

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.ai_companion.models import CoReaderThread
from apps.core.perf_middleware import (
    PerformanceTelemetryMiddleware,
    format_server_timing,
)
from apps.discovery.models import CatalogItem, UserPreference, UserSignal
from apps.discovery.service import (
    SQL_BOUNDED_RECALL_LIMIT,
    _assemble_section_candidates,
    _SuppressionFilter,
    build_discover_feed,
)
from apps.library.models import CanonicalArticle, LibraryItem
from apps.sync.models import Highlight


def _url_hash(url: str) -> str:
    return hashlib.sha256(url.encode("utf-8")).hexdigest()


def _seed_articles_and_library_items(
    *,
    user: UserProfile,
    count: int,
    prefix: str,
) -> list[LibraryItem]:
    now = datetime(2026, 12, 20, 12, 0, tzinfo=UTC)
    articles: list[CanonicalArticle] = []
    for idx in range(count):
        url = f"https://scale-{prefix}.example.com/posts/{idx}"
        articles.append(
            CanonicalArticle(
                source_type=CanonicalArticle.SourceType.WEB,
                canonical_url=url,
                url_hash=_url_hash(url),
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                source_domain=f"scale-{prefix}.example.com",
                title=f"Scale Fixture Article {prefix} #{idx}",
                authors=[f"Author {idx % 7}"],
                published_at=now - timedelta(hours=idx),
                detected_language="en",
                access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
                content_json={
                    "blocks": [
                        {
                            "locator_id": f"p-{idx}-0",
                            "text": "x" * 2048,
                        }
                    ]
                },
                word_count=1200 + idx * 10,
            )
        )
    CanonicalArticle.objects.bulk_create(articles)

    items = [
        LibraryItem(
            user=user,
            article=article,
            state=LibraryItem.State.QUEUE,
            queue_order=float(idx),
            tags=[f"topic-{idx % 5}"],
        )
        for idx, article in enumerate(articles)
    ]
    LibraryItem.objects.bulk_create(items)
    return items


def _seed_catalog_items(*, count: int, prefix: str) -> list[CatalogItem]:
    now = datetime(2026, 12, 20, 12, 0, tzinfo=UTC)
    articles: list[CanonicalArticle] = []
    for idx in range(count):
        url = f"https://catalog-{prefix}-{idx % 12}.example.com/essays/{idx}"
        articles.append(
            CanonicalArticle(
                source_type=CanonicalArticle.SourceType.WEB,
                canonical_url=url,
                url_hash=_url_hash(url),
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                source_domain=f"catalog-{prefix}-{idx % 12}.example.com",
                title=f"Catalog Essay {prefix} #{idx}",
                authors=[f"Writer {idx % 10}"],
                published_at=now - timedelta(hours=idx + 1),
                detected_language="en",
                access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
                word_count=1500,
            )
        )
    CanonicalArticle.objects.bulk_create(articles)

    catalog_items = [
        CatalogItem(
            article=article,
            canonical_url=article.canonical_url,
            url_hash=article.url_hash,
            title=article.title,
            summary=f"Summary for {article.title}",
            authors=article.authors,
            source_name=f"Publisher {idx % 12}",
            source_domain=article.source_domain,
            detected_language="en",
            topics=["technology", f"subtopic-{idx % 4}"],
            reading_time_minutes=6,
            published_at=article.published_at,
            discovered_at=now - timedelta(minutes=idx),
            quality_score=0.85,
            content_kind=CatalogItem.ContentKind.ARTICLE,
            rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
            triage_action=CatalogItem.TriageAction.PASS,
            is_dead_link=False,
            is_suppressed=False,
        )
        for idx, article in enumerate(articles)
    ]
    CatalogItem.objects.bulk_create(catalog_items)
    return catalog_items


def _collect_pg_plan_node_types(plan_node: dict[str, Any]) -> set[str]:
    node_types: set[str] = set()
    node_type = plan_node.get("Node Type")
    if isinstance(node_type, str):
        node_types.add(node_type)
    for child in plan_node.get("Plans", []) or []:
        if isinstance(child, dict):
            node_types.update(_collect_pg_plan_node_types(child))
    return node_types


def _pg_explain_queryset(qs: Any) -> list[dict[str, Any]]:
    raw = qs.explain(format="json")
    if isinstance(raw, str):
        return json.loads(raw)
    return raw


@pytest.fixture
def auth_perf_client(monkeypatch, db):
    user = UserProfile.objects.create(
        clerk_user_id="user_perf_gate",
        email="perf-gate@example.com",
    )

    def fake_authenticate(self, request, token: str):
        return user if token == "tok-perf" else None

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    return Client(), user


# ---------------------------------------------------------------------------
# Pillar 5: PerformanceTelemetryMiddleware Tests
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_perf_middleware_emits_server_timing_and_counts_sql_when_debug_false(settings, caplog):
    settings.DEBUG = False
    settings.PERF_SLO_MAX_SQL_COUNT = 50
    settings.PERF_SLO_MAX_SQL_MS = 5000.0
    settings.PERF_SLO_MAX_TOTAL_MS = 5000.0

    def view(request: HttpRequest) -> HttpResponse:
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            cursor.fetchone()
            cursor.execute("SELECT 2")
            cursor.fetchone()
        return HttpResponse("ok", status=200)

    middleware = PerformanceTelemetryMiddleware(view)
    request = RequestFactory().get("/v1/library/items")
    request.request_id = "req_perf_0001"  # type: ignore[attr-defined]

    with caplog.at_level(logging.WARNING, logger="readerpod.perf"):
        response = middleware(request)

    assert response.status_code == 200
    header = response["Server-Timing"]
    assert "total;dur=" in header
    assert 'db;dur=' in header
    assert 'desc="sql_count=2"' in header
    assert not any("perf_slo_breach" in rec.getMessage() for rec in caplog.records)


@pytest.mark.django_db
def test_perf_middleware_emits_structured_slo_breach_on_sql_count_or_duration(settings, caplog):
    settings.PERF_SLO_MAX_SQL_COUNT = 1
    settings.PERF_SLO_MAX_SQL_MS = 5000.0
    settings.PERF_SLO_MAX_TOTAL_MS = 5.0

    def slow_chatty_view(request: HttpRequest) -> HttpResponse:
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            cursor.execute("SELECT 2")
        time.sleep(0.01)
        resp = HttpResponse("ok", status=200)
        resp["Server-Timing"] = "upstream;dur=1.00"
        return resp

    middleware = PerformanceTelemetryMiddleware(slow_chatty_view)
    request = RequestFactory().get("/v1/discover/feed")
    request.request_id = "req_slo_breach_1"  # type: ignore[attr-defined]

    with caplog.at_level(logging.WARNING, logger="readerpod.perf"):
        response = middleware(request)

    assert response["Server-Timing"].startswith("upstream;dur=1.00, total;dur=")
    breach_records = [r for r in caplog.records if "perf_slo_breach" in r.getMessage()]
    assert len(breach_records) == 1
    payload = json.loads(breach_records[0].getMessage())
    assert payload["event"] == "perf_slo_breach"
    assert payload["request_id"] == "req_slo_breach_1"
    assert payload["path"] == "/v1/discover/feed"
    assert payload["sql_count"] == 2
    assert any(b.startswith("sql_count:2>1") for b in payload["breaches"])
    assert any(b.startswith("total_ms:") for b in payload["breaches"])


@pytest.mark.django_db
def test_perf_middleware_propagates_view_exceptions_cleanly(settings, caplog):
    settings.PERF_SLO_MAX_SQL_COUNT = 0

    def failing_view(request: HttpRequest) -> HttpResponse:
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
        raise RuntimeError("boom-from-view")

    middleware = PerformanceTelemetryMiddleware(failing_view)
    request = RequestFactory().get("/v1/library/items")

    with caplog.at_level(logging.WARNING, logger="readerpod.perf"):
        with pytest.raises(RuntimeError, match="boom-from-view"):
            middleware(request)

    # Wrapper cleaned up and breach still recorded safely with failed=True
    assert len(connection.execute_wrappers) == 0
    breach_records = [r for r in caplog.records if "perf_slo_breach" in r.getMessage()]
    assert len(breach_records) == 1
    payload = json.loads(breach_records[0].getMessage())
    assert payload["failed"] is True
    assert payload["status"] == 500


def test_format_server_timing_helper():
    formatted = format_server_timing(total_ms=14.25, sql_ms=3.5, sql_count=4)
    assert formatted == 'total;dur=14.25, db;dur=3.50;desc="sql_count=4"'


# ---------------------------------------------------------------------------
# Pillar 1 + Pillar 2: SQL Query Budgets & 10x Scale-Shape Assertions
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_library_list_and_detail_query_budgets_are_o1_at_scale_and_defer_content_json(
    auth_perf_client,
):
    client, user = auth_perf_client
    headers = {"HTTP_AUTHORIZATION": "Bearer tok-perf"}

    # Phase A: seed 10 items, measure query count on list + get
    small_items = _seed_articles_and_library_items(user=user, count=10, prefix="small")
    with CaptureQueriesContext(connection) as small_list_ctx:
        resp_small = client.get("/v1/library/items?limit=25", **headers)
    assert resp_small.status_code == 200
    assert len(resp_small.json()["items"]) == 10

    # Phase B: scale up to 70 library items + 50 highlights + 20 CoReaderThreads
    more_items = _seed_articles_and_library_items(user=user, count=60, prefix="large")
    all_items = small_items + more_items

    Highlight.objects.bulk_create(
        [
            Highlight(
                user=user,
                library_item=all_items[idx % len(all_items)],
                article=all_items[idx % len(all_items)].article,
                locator_id=f"p-{idx}-0",
                start_offset=0,
                end_offset=32,
                quoted_text=f"Highlighted sentence #{idx}",
            )
            for idx in range(50)
        ]
    )
    CoReaderThread.objects.bulk_create(
        [
            CoReaderThread(
                user=user,
                library_item=all_items[idx % len(all_items)],
                article=all_items[idx % len(all_items)].article,
                title=f"Thread #{idx}",
            )
            for idx in range(20)
        ]
    )

    with CaptureQueriesContext(connection) as large_list_ctx:
        resp_large = client.get("/v1/library/items?limit=25", **headers)
    assert resp_large.status_code == 200
    assert len(resp_large.json()["items"]) == 25

    # O(1) scale-shape guarantee: query count does NOT grow with item count
    assert len(large_list_ctx) == len(small_list_ctx), (
        f"list_library_items scaled with data size: 10 items={len(small_list_ctx)} queries vs "
        f"70 items={len(large_list_ctx)} queries"
    )
    assert len(large_list_ctx) <= 4, f"Expected <=4 SQL queries, got {len(large_list_ctx)}"

    # Verify content_json is NOT selected on list_library_items
    for query in large_list_ctx:
        assert "content_json" not in query["sql"], f"content_json leaked into list SQL: {query['sql']}"

    # Verify get_library_item stays O(1) and defers content_json
    target_id = str(all_items[0].id)
    with CaptureQueriesContext(connection) as detail_ctx:
        resp_detail = client.get(f"/v1/library/items/{target_id}", **headers)
    assert resp_detail.status_code == 200
    assert len(detail_ctx) <= 4, f"Expected <=4 SQL queries on detail, got {len(detail_ctx)}"
    for query in detail_ctx:
        assert "content_json" not in query["sql"], (
            f"content_json leaked into detail SQL: {query['sql']}"
        )


@pytest.mark.django_db
def test_build_discover_feed_personalized_only_query_budget_scales_o1(db):
    user = UserProfile.objects.create(
        clerk_user_id="user_discover_scale",
        email="discover-scale@example.com",
    )
    _seed_catalog_items(count=10, prefix="small")

    # Warm UserDiscoveryPreference row creation once before measuring steady-state reads.
    build_discover_feed(user=user, personalized_only=True, limit_per_section=10)

    with CaptureQueriesContext(connection) as small_ctx:
        small_feed = build_discover_feed(user=user, personalized_only=True, limit_per_section=10)
    assert "sections" in small_feed

    # Add 30 more catalog items (4x total) and re-measure
    _seed_catalog_items(count=30, prefix="large")

    with CaptureQueriesContext(connection) as large_ctx:
        large_feed = build_discover_feed(user=user, personalized_only=True, limit_per_section=10)
    assert "sections" in large_feed

    # Steady-state query count must stay strictly O(1) and bounded
    assert len(large_ctx) <= 18, f"Expected <=18 SQL queries, got {len(large_ctx)}"
    assert len(large_ctx) <= len(small_ctx) + 2, (
        f"build_discover_feed(personalized_only=True) query count scaled unexpectedly: "
        f"10 items={len(small_ctx)} vs 40 items={len(large_ctx)}"
    )


# ---------------------------------------------------------------------------
# Pillar 4: Real PostgreSQL 16 EXPLAIN (FORMAT JSON) Index-Usage Gate
# ---------------------------------------------------------------------------


def test_pg_plan_node_extractor_identifies_index_and_seq_scans():
    sample_plan = {
        "Node Type": "Limit",
        "Plans": [
            {
                "Node Type": "Index Scan",
                "Index Name": "idx_catalog_active_pub",
            }
        ],
    }
    assert "Index Scan" in _collect_pg_plan_node_types(sample_plan)


@pytest.mark.django_db
def test_postgres_explain_verifies_index_usage_on_catalog_library_and_threads(db):
    """Run real `EXPLAIN (FORMAT JSON)` on PostgreSQL 16 in Backend CI.

    On local SQLite runs this test exits cleanly without spurious failure; on
    PostgreSQL (CI Backend Postgres 16 job) it seeds enough rows for the planner
    to evaluate real index selectivity, runs `ANALYZE`, and asserts indexed access
    paths on `CatalogItem`, `LibraryItem`, and `CoReaderThread`.
    """
    if connection.vendor != "postgresql":
        pytest.skip(f"PostgreSQL EXPLAIN gate requires postgresql (active: {connection.vendor})")

    user_a = UserProfile.objects.create(clerk_user_id="pg_explain_a", email="pg_a@example.com")
    user_b = UserProfile.objects.create(clerk_user_id="pg_explain_b", email="pg_b@example.com")

    # Seed enough rows across multiple users/publications so tables span multiple heap pages
    # and the Postgres cost-based planner evaluates genuine index selectivity.
    catalog_items = _seed_catalog_items(count=450, prefix="pgexp")
    lib_items_a = _seed_articles_and_library_items(user=user_a, count=40, prefix="pga")
    _seed_articles_and_library_items(user=user_b, count=450, prefix="pgb")

    CoReaderThread.objects.bulk_create(
        [
            CoReaderThread(
                user=user_b,
                library_item=lib_items_a[0],
                article=lib_items_a[0].article,
                title=f"Noise thread {idx}",
            )
            for idx in range(400)
        ]
        + [
            CoReaderThread(
                user=user_a,
                library_item=lib_items_a[0],
                article=lib_items_a[0].article,
                title="Target user thread",
            )
        ]
    )

    with connection.cursor() as cursor:
        cursor.execute("ANALYZE discovery_catalog_item")
        cursor.execute("ANALYZE library_item")
        cursor.execute("ANALYZE ai_companion_thread")

    index_node_types = {"Index Scan", "Index Only Scan", "Bitmap Index Scan"}

    # 1. CatalogItem active feed ordering uses `idx_catalog_active_pub`
    catalog_qs = (
        CatalogItem.objects.filter(
            is_dead_link=False,
            is_suppressed=False,
            triage_action=CatalogItem.TriageAction.PASS,
        )
        .order_by("-published_at")[:20]
    )
    catalog_plan = _pg_explain_queryset(catalog_qs)
    catalog_nodes = _collect_pg_plan_node_types(catalog_plan[0]["Plan"])
    assert catalog_nodes & index_node_types, (
        f"Expected index scan on CatalogItem active feed query, got plan nodes: {catalog_nodes}\n"
        f"Plan: {json.dumps(catalog_plan, indent=2)}"
    )

    # 2. CatalogItem point lookup by unique `url_hash`
    target_hash = catalog_items[0].url_hash
    hash_qs = CatalogItem.objects.filter(url_hash=target_hash)
    hash_plan = _pg_explain_queryset(hash_qs)
    hash_nodes = _collect_pg_plan_node_types(hash_plan[0]["Plan"])
    assert hash_nodes & index_node_types, (
        f"Expected index scan on CatalogItem url_hash lookup, got: {hash_nodes}"
    )

    # 3. LibraryItem selective lookup by `(user, article)` uses `uniq_user_article_library_item`
    lib_qs = LibraryItem.objects.filter(user=user_a, article=lib_items_a[0].article)
    lib_plan = _pg_explain_queryset(lib_qs)
    lib_nodes = _collect_pg_plan_node_types(lib_plan[0]["Plan"])
    assert lib_nodes & index_node_types, (
        f"Expected index scan on LibraryItem(user, article) lookup, got: {lib_nodes}"
    )

    # 4. CoReaderThread lookup by `(user, library_item, deleted_at, -updated_at)` uses `idx_cr_thread_user_item`
    thread_qs = CoReaderThread.objects.filter(
        user=user_a,
        library_item=lib_items_a[0],
        deleted_at__isnull=True,
    ).order_by("-updated_at")[:10]
    thread_plan = _pg_explain_queryset(thread_qs)
    thread_nodes = _collect_pg_plan_node_types(thread_plan[0]["Plan"])
    assert thread_nodes & index_node_types, (
        f"Expected index scan on CoReaderThread(user, library_item, deleted_at), got: {thread_nodes}"
    )


@pytest.mark.django_db
def test_recency_cache_reuses_strict_subset_queries(db):
    user = UserProfile.objects.create(
        clerk_user_id="user_recency_subset",
        email="recency-subset@example.com",
    )
    UserPreference.objects.create(user=user, preferred_topics=["engineering"])
    items = _seed_catalog_items(count=25, prefix="subset")
    anchor = items[0]
    signal = UserSignal.objects.create(
        user=user,
        catalog_item=anchor,
        event_type=UserSignal.EventType.VALID_READ,
    )

    suppression = _SuppressionFilter(articles=set(), authors=set(), sources=set(), topics=set())
    now = datetime(2026, 12, 20, 12, 0, tzinfo=UTC)

    # First populate recency_cache for frozenset() (e.g. from a superset/unfiltered scan),
    # then assemble `because_you_read` which excludes `{anchor.id}` (`frozenset() <= {anchor.id}`).
    recency_cache: dict = {}
    recency_raw_cache: dict = {}
    _assemble_section_candidates(
        "for_you",
        user=user,
        pref=user.discovery_preference,
        recent_signals=[],
        suppression=suppression,
        now=now,
        preferred_topics_override=["engineering"],
        recency_cache=recency_cache,
        recency_raw_cache=recency_raw_cache,
    )
    assert frozenset() in recency_cache

    with CaptureQueriesContext(connection) as reuse_ctx:
        because_rows, _ = _assemble_section_candidates(
            "because_you_read",
            user=user,
            pref=user.discovery_preference,
            recent_signals=[signal],
            suppression=suppression,
            now=now,
            recency_cache=recency_cache,
            recency_raw_cache=recency_raw_cache,
        )

    assert len(because_rows) > 0
    assert all(item.id != anchor.id for item, _ in because_rows)
    # `_sql_bounded_candidate_recall` filters by `triage_action` and orders by `-published_at`.
    # Reusing the cached `frozenset()` scan must skip executing a duplicate CatalogItem recency scan.
    recency_sql_queries = [
        q["sql"]
        for q in reuse_ctx
        if "discovery_catalog_item" in q["sql"] and "ORDER BY" in q["sql"] and "LIMIT" in q["sql"]
    ]
    assert len(recency_sql_queries) == 0, f"Expected 0 duplicate recency SQL queries, got: {recency_sql_queries}"

    # Verify exact parity with uncached `because_you_read` execution
    fresh_rows, _ = _assemble_section_candidates(
        "because_you_read",
        user=user,
        pref=user.discovery_preference,
        recent_signals=[signal],
        suppression=suppression,
        now=now,
        recency_cache={},
    )
    assert [item.id for item, _ in because_rows] == [item.id for item, _ in fresh_rows]


@pytest.mark.django_db
def test_recency_cache_does_not_falsely_reuse_when_suppression_drops_top_window_items(db):
    """When catalog exceeds SQL_BOUNDED_RECALL_LIMIT and suppression drops a row in the raw SQL window,
    excluding an item that might shift row #151 into the window MUST re-query SQL cleanly.
    """
    user = UserProfile.objects.create(
        clerk_user_id="user_recency_suppressed",
        email="recency-suppressed@example.com",
    )
    UserPreference.objects.create(user=user, preferred_topics=["engineering"])

    total_items = SQL_BOUNDED_RECALL_LIMIT + 10
    now = datetime(2026, 12, 20, 12, 0, tzinfo=UTC)
    catalog_rows = _seed_catalog_items(count=total_items, prefix="sup")

    # In `_seed_catalog_items`, index 0 is newest and index -1 is oldest (outside top-150 limit).
    newest_item = catalog_rows[0]
    valid_anchor = catalog_rows[1]
    suppressed_in_window = catalog_rows[2]
    older_outside_top_limit = catalog_rows[-1]
    suppression = _SuppressionFilter(
        articles={str(newest_item.id), str(suppressed_in_window.id)},
        authors=set(),
        sources=set(),
        topics=set(),
    )
    signal = UserSignal.objects.create(
        user=user,
        catalog_item=valid_anchor,
        event_type=UserSignal.EventType.VALID_READ,
    )

    recency_cache: dict = {}
    recency_raw_cache: dict = {}
    _assemble_section_candidates(
        "for_you",
        user=user,
        pref=user.discovery_preference,
        recent_signals=[signal],
        suppression=suppression,
        now=now,
        recency_cache=recency_cache,
        recency_raw_cache=recency_raw_cache,
    )
    cached_key = frozenset({valid_anchor.id})
    assert cached_key in recency_cache
    # Because 2 items in top-150 were suppressed, len(cached_rows) is 148 (< 150), EVEN THOUGH catalog has 160!
    assert len(recency_cache[cached_key]) == SQL_BOUNDED_RECALL_LIMIT - 2
    assert recency_raw_cache[cached_key][0] == SQL_BOUNDED_RECALL_LIMIT

    # Case A: If another excluded ID (`suppressed_in_window.id`) is in the raw window,
    # it MUST re-query SQL so `older_outside_top_limit` or row 151 shifts in!
    signal_extra = UserSignal.objects.create(
        user=user,
        catalog_item=suppressed_in_window,
        event_type=UserSignal.EventType.VALID_READ,
    )
    with CaptureQueriesContext(connection) as ctx_requery:
        res_requery, _ = _assemble_section_candidates(
            "because_you_read",
            user=user,
            pref=user.discovery_preference,
            recent_signals=[signal, signal_extra],
            suppression=suppression,
            now=now,
            recency_cache=recency_cache,
            recency_raw_cache=recency_raw_cache,
        )
    recency_sql_a = [
        q["sql"]
        for q in ctx_requery
        if "discovery_catalog_item" in q["sql"] and "ORDER BY" in q["sql"] and "LIMIT" in q["sql"]
    ]
    assert len(recency_sql_a) == 1, "Must re-query SQL when excluded ID was inside raw top-N window"
    fresh_a, _ = _assemble_section_candidates(
        "because_you_read",
        user=user,
        pref=user.discovery_preference,
        recent_signals=[signal, signal_extra],
        suppression=suppression,
        now=now,
        recency_cache={},
    )
    assert [item.id for item, _ in res_requery] == [item.id for item, _ in fresh_a]

    # Case B: When `extra_excluded` is `older_outside_top_limit.id` (disjoint from `raw_ids`),
    # subset reuse IS mathematically safe even though `suppressed` shrunk `cached_rows` below 150!
    signal_outside = UserSignal.objects.create(
        user=user,
        catalog_item=older_outside_top_limit,
        event_type=UserSignal.EventType.VALID_READ,
    )
    with CaptureQueriesContext(connection) as ctx_disjoint:
        res_disjoint, _ = _assemble_section_candidates(
            "because_you_read",
            user=user,
            pref=user.discovery_preference,
            recent_signals=[signal, signal_outside],
            suppression=suppression,
            now=now,
            recency_cache=recency_cache,
            recency_raw_cache=recency_raw_cache,
        )
    recency_sql_b = [
        q["sql"]
        for q in ctx_disjoint
        if "discovery_catalog_item" in q["sql"] and "ORDER BY" in q["sql"] and "LIMIT" in q["sql"]
    ]
    assert len(recency_sql_b) == 0, "Expected subset reuse when extra excluded ID is disjoint from raw top-N SQL window"
    fresh_b, _ = _assemble_section_candidates(
        "because_you_read",
        user=user,
        pref=user.discovery_preference,
        recent_signals=[signal, signal_outside],
        suppression=suppression,
        now=now,
        recency_cache={},
    )
    assert [item.id for item, _ in res_disjoint] == [item.id for item, _ in fresh_b]

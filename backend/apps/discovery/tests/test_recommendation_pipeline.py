from __future__ import annotations

import importlib
import json
import math
from datetime import timedelta
from types import SimpleNamespace
from typing import Any

import httpx
import pytest
from django.core.management import call_command
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.embeddings import (
    EMBEDDING_DIMENSIONS,
    MAX_BATCH_SIZE,
    EmbeddingConfigurationError,
    GeminiEmbeddingClient,
    embed_catalog_items,
    format_pgvector_literal,
    normalize_vector,
    persist_catalog_embedding,
)
from apps.discovery.models import CatalogItem, UserPreference, UserSignal
from apps.discovery.reranker import (
    DEFAULT_RANKING_MODEL,
    DEFAULT_RANKING_TIMEOUT_SECONDS,
    GoogleRankingAPIClient,
    RerankCandidate,
)
from apps.discovery.service import (
    _stage1_vector_recall,
    _SuppressionFilter,
    _upsert_public_catalog_item,
    build_discover_feed,
    get_discover_section_page,
    get_related_catalog_items,
)

migration_0003 = importlib.import_module(
    "apps.discovery.migrations.0003_pgvector_hnsw_and_ranking"
)


def _unit_vec(index: int, dims: int = EMBEDDING_DIMENSIONS) -> list[float]:
    vec = [0.0] * dims
    vec[index % dims] = 1.0
    return vec


def _make_catalog_item(
    *,
    slug: str,
    title: str,
    domain: str = "example.com",
    source_name: str = "Example",
    topics: list[str] | None = None,
    authors: list[str] | None = None,
    embedding: list[float] | None = None,
    published_at: Any = None,
    quality_score: float = 0.85,
) -> CatalogItem:
    return _upsert_public_catalog_item(
        raw_url=f"https://{domain}/articles/{slug}",
        title=title,
        summary=f"Deep dive essay about {title}.",
        authors=authors or [f"Author {slug}"],
        source_name=source_name,
        topics=topics or ["ai", "systems"],
        published_at=published_at or timezone.now(),
        quality_score=quality_score,
        embedding=embedding,
    )


# ---------------------------------------------------------------------------
# 1. Migration & Model Support
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_migrations_are_in_sync_and_catalog_item_fields_persist():
    # Verifies both `migrate --check` and `makemigrations --check --dry-run`
    call_command("migrate", "--check", verbosity=0)
    call_command("makemigrations", "--check", "--dry-run", verbosity=0)

    now = timezone.now()
    item = _make_catalog_item(slug="model-fields", title="PGVector Ranking Fields")
    item.embedding_model = "text-embedding-004"
    item.embedding_updated_at = now
    item.ranking_features = {"freshness": 0.92, "stage2_score": 0.87}
    item.save(update_fields=["embedding_model", "embedding_updated_at", "ranking_features"])

    refreshed = CatalogItem.objects.get(id=item.id)
    assert refreshed.embedding_model == "text-embedding-004"
    assert refreshed.embedding_updated_at == now
    assert refreshed.ranking_features == {"freshness": 0.92, "stage2_score": 0.87}


def test_pgvector_migration_skips_sqlite_and_applies_on_postgresql():
    sqlite_executed: list[str] = []
    sqlite_editor = SimpleNamespace(
        connection=SimpleNamespace(vendor="sqlite"),
        execute=sqlite_executed.append,
    )
    migration_0003.apply_pgvector_hnsw(None, sqlite_editor)
    migration_0003.reverse_pgvector_hnsw(None, sqlite_editor)
    assert sqlite_executed == []

    pg_executed: list[str] = []
    pg_editor = SimpleNamespace(
        connection=SimpleNamespace(vendor="postgresql"),
        execute=pg_executed.append,
    )
    migration_0003.apply_pgvector_hnsw(None, pg_editor)
    assert len(pg_executed) == 3
    assert "CREATE EXTENSION IF NOT EXISTS vector" in pg_executed[0]
    assert "embedding_vec vector(768)" in pg_executed[1]
    assert "discovery_catalog_embedding_hnsw_idx" in pg_executed[2]
    assert "USING hnsw (embedding_vec vector_cosine_ops)" in pg_executed[2]

    pg_reverse: list[str] = []
    pg_rev_editor = SimpleNamespace(
        connection=SimpleNamespace(vendor="postgresql"),
        execute=pg_reverse.append,
    )
    migration_0003.reverse_pgvector_hnsw(None, pg_rev_editor)
    assert len(pg_reverse) == 2
    assert "DROP INDEX IF EXISTS discovery_catalog_embedding_hnsw_idx" in pg_reverse[0]
    assert "DROP COLUMN IF EXISTS embedding_vec" in pg_reverse[1]


# ---------------------------------------------------------------------------
# 2. Gemini Embedding Client & Persistence
# ---------------------------------------------------------------------------


def test_gemini_embedding_batches_up_to_32_and_normalizes():
    requests_seen: list[dict[str, Any]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content.decode("utf-8"))
        requests_seen.append(
            {
                "url": str(request.url),
                "headers": dict(request.headers),
                "count": len(body["instances"]),
                "dims": body["parameters"]["outputDimensionality"],
            }
        )
        predictions = [
            {"embeddings": {"values": [3.0, 4.0] + [0.0] * (EMBEDDING_DIMENSIONS - 2)}}
            for _ in body["instances"]
        ]
        return httpx.Response(200, json={"predictions": predictions})

    http_client = httpx.Client(transport=httpx.MockTransport(handler))
    client = GeminiEmbeddingClient(
        model="gemini-embedding-001",
        account_id="acct_123",
        gateway_id="readerpod-gw",
        cf_aig_token="cf-secret-token",
        byok_alias="vertex-default",
        vertex_project_id="demo-proj",
        vertex_location="us-central1",
        http_client=http_client,
    )

    texts = [f"Article #{i}" for i in range(40)]
    vectors = client.embed_texts(texts)

    assert vectors is not None
    assert len(vectors) == 40
    assert [r["count"] for r in requests_seen] == [MAX_BATCH_SIZE, 8]
    assert all(r["dims"] == EMBEDDING_DIMENSIONS for r in requests_seen)
    assert "google-vertex-ai/v1/projects/demo-proj/locations/us-central1/publishers/google/models/gemini-embedding-001:predict" in requests_seen[0]["url"]
    assert requests_seen[0]["headers"]["cf-aig-authorization"] == "Bearer cf-secret-token"
    assert requests_seen[0]["headers"]["cf-aig-byok-alias"] == "vertex-default"

    # L2-normalized: [3, 4, 0, ...] -> [0.6, 0.8, 0, ...]
    assert vectors[0][0] == pytest.approx(0.6, abs=1e-5)
    assert vectors[0][1] == pytest.approx(0.8, abs=1e-5)
    norm = math.sqrt(sum(v * v for v in vectors[0]))
    assert norm == pytest.approx(1.0, abs=1e-4)
    http_client.close()


def test_gemini_embedding_retries_on_429_and_503_and_fails_closed_on_401():
    attempts = {"n": 0}
    sleeps: list[float] = []

    def flaky_handler(request: httpx.Request) -> httpx.Response:
        attempts["n"] += 1
        if attempts["n"] == 1:
            return httpx.Response(429, headers={"Retry-After": "0.25"}, json={"error": "rate_limited"})
        if attempts["n"] == 2:
            return httpx.Response(503, json={"error": "unavailable"})
        return httpx.Response(
            200,
            json={"predictions": [{"embeddings": {"values": _unit_vec(0)}}]},
        )

    http_client = httpx.Client(transport=httpx.MockTransport(flaky_handler))
    client = GeminiEmbeddingClient(
        vertex_project_id="demo-proj",
        vertex_access_token="oauth-token",
        http_client=http_client,
        sleep_fn=sleeps.append,
        retry_base_seconds=0.1,
    )
    vectors = client.embed_texts(["Resilient article"])
    assert vectors is not None and len(vectors) == 1
    assert attempts["n"] == 3
    assert sleeps == [0.25, 0.2]
    http_client.close()

    # Non-retryable 401 fails closed immediately
    auth_attempts = {"n": 0}

    def auth_fail_handler(request: httpx.Request) -> httpx.Response:
        auth_attempts["n"] += 1
        return httpx.Response(401, json={"error": "unauthorized"})

    bad_http = httpx.Client(transport=httpx.MockTransport(auth_fail_handler))
    bad_client = GeminiEmbeddingClient(
        vertex_project_id="demo-proj",
        vertex_access_token="expired",
        http_client=bad_http,
        sleep_fn=lambda _: None,
    )
    assert bad_client.embed_texts(["No retry"]) is None
    assert auth_attempts["n"] == 1
    bad_http.close()


@pytest.mark.django_db
def test_gemini_embedding_unconfigured_fails_closed_and_embed_catalog_items_persists(monkeypatch):
    for key in (
        "CF_AI_GATEWAY_ACCOUNT_ID",
        "CF_ACCOUNT_ID",
        "CF_AI_GATEWAY_ID",
        "CF_AIG_GATEWAY_ID",
        "CF_AIG_TOKEN",
        "CLOUDFLARE_AI_GATEWAY_TOKEN",
        "AI_GATEWAY_COMPAT_URL",
        "CLOUDFLARE_AI_GATEWAY_COMPAT_URL",
        "AI_PROVIDER_API_KEY",
        "VERTEX_ACCESS_TOKEN",
        "GOOGLE_CLOUD_ACCESS_TOKEN",
    ):
        monkeypatch.delenv(key, raising=False)

    item1 = _make_catalog_item(slug="embed-1", title="Systems Architecture")
    item2 = _make_catalog_item(slug="embed-2", title="Compiler Design")

    unconfigured = GeminiEmbeddingClient()
    assert not unconfigured.is_configured()
    assert unconfigured.embed_texts(["hello"]) is None
    with pytest.raises(EmbeddingConfigurationError):
        unconfigured.embed_texts(["hello"], raise_on_unconfigured=True)

    skipped_stats = embed_catalog_items(limit=10, client=unconfigured)
    assert skipped_stats == {"processed": 0, "updated": 0, "skipped": 2, "failed": 0}

    # Now run with mocked HTTP client
    def handler(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content.decode("utf-8"))
        preds = [
            {"embeddings": {"values": _unit_vec(idx)}}
            for idx in range(len(body["instances"]))
        ]
        return httpx.Response(200, json={"predictions": preds})

    http_client = httpx.Client(transport=httpx.MockTransport(handler))
    configured = GeminiEmbeddingClient(
        model="text-embedding-004",
        vertex_project_id="demo-proj",
        vertex_access_token="tok",
        http_client=http_client,
    )
    stats = embed_catalog_items(limit=10, client=configured)
    assert stats == {"processed": 2, "updated": 2, "skipped": 0, "failed": 0}
    item1.refresh_from_db()
    item2.refresh_from_db()
    assert item1.embedding is not None and len(item1.embedding) == EMBEDDING_DIMENSIONS
    assert item1.embedding_model == "text-embedding-004"
    assert item1.embedding_updated_at is not None
    http_client.close()


@pytest.mark.django_db
def test_persist_catalog_embedding_updates_pgvector_on_postgresql(monkeypatch):
    item = _make_catalog_item(slug="pg-persist", title="PGVector Persist")
    executed: list[tuple[str, list[Any]]] = []

    class FakeCursor:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def execute(self, sql: str, params: list[Any]):
            executed.append((sql, params))

    fake_conn = SimpleNamespace(vendor="postgresql", cursor=lambda: FakeCursor())
    monkeypatch.setattr("apps.discovery.embeddings.connection", fake_conn)

    vec = _unit_vec(3)
    persist_catalog_embedding(item, vec, model_name="text-embedding-004")

    assert len(executed) == 1
    sql, params = executed[0]
    assert "UPDATE discovery_catalog_item SET embedding_vec = %s::vector WHERE id = %s" in sql
    assert params[0] == format_pgvector_literal(normalize_vector(vec))
    assert params[1] == str(item.id)


# ---------------------------------------------------------------------------
# 3. Google Discovery Engine Ranking API & Deterministic Fallback
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_google_ranking_api_reranks_enforces_diversity_and_emits_telemetry():
    now = timezone.now()
    # 3 items from same publisher ("samepub.com") + 1 from "otherpub.com"
    a1 = _make_catalog_item(slug="pub-a1", title="SamePub One", domain="samepub.com", published_at=now)
    a2 = _make_catalog_item(slug="pub-a2", title="SamePub Two", domain="samepub.com", published_at=now)
    a3 = _make_catalog_item(slug="pub-a3", title="SamePub Three", domain="samepub.com", published_at=now)
    b1 = _make_catalog_item(slug="pub-b1", title="OtherPub One", domain="otherpub.com", published_at=now)

    captured_req: dict[str, Any] = {}
    telemetry_events: list[tuple[str, dict[str, Any], str]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        captured_req["url"] = str(request.url)
        captured_req["headers"] = dict(request.headers)
        captured_req["body"] = json.loads(request.content.decode("utf-8"))
        # Rank a3 highest, then a2, then a1 (3rd from samepub -> must be capped!), then b1
        return httpx.Response(
            200,
            json={
                "records": [
                    {"id": str(a3.id), "score": 0.98},
                    {"id": str(a2.id), "score": 0.91},
                    {"id": str(a1.id), "score": 0.85},
                    {"id": str(b1.id), "score": 0.72},
                ]
            },
        )

    http_client = httpx.Client(transport=httpx.MockTransport(handler))
    reranker = GoogleRankingAPIClient(
        project_id="readerpod-gcp",
        access_token="gcp-oauth-token",
        http_client=http_client,
        telemetry_fn=lambda ev, props, uid: telemetry_events.append((ev, props, uid)),
    )
    assert reranker.timeout_seconds == DEFAULT_RANKING_TIMEOUT_SECONDS

    reason = {"reason_type": "topic_match", "label": "AI", "is_external_signal": False, "anchor_article_id": None}
    result = reranker.rerank(
        [
            RerankCandidate(item=a1, reason=reason, stage1_score=1.0),
            RerankCandidate(item=a2, reason=reason, stage1_score=0.9),
            RerankCandidate(item=a3, reason=reason, stage1_score=0.5),
            RerankCandidate(item=b1, reason=reason, stage1_score=0.4),
        ],
        query="AI systems architecture",
        section_key="for_you",
        max_per_publisher=2,
        now=now,
        distinct_id="user-1",
    )

    assert captured_req["url"] == (
        "https://discoveryengine.googleapis.com/v1/"
        "projects/readerpod-gcp/locations/global/"
        "rankingConfigs/default_ranking_config:rank"
    )
    assert captured_req["body"]["model"] == DEFAULT_RANKING_MODEL
    assert captured_req["headers"]["authorization"] == "Bearer gcp-oauth-token"

    assert result.used_api is True
    assert result.fallback_reason is None
    # a3 and a2 kept (2 from samepub.com), a1 dropped by publisher cap, b1 promoted!
    returned_ids = [item.id for item, _ in result.candidates]
    assert returned_ids == [a3.id, a2.id, b1.id]

    assert len(telemetry_events) == 1
    ev_name, ev_props, ev_uid = telemetry_events[0]
    assert ev_name == "ranking_api_rerank_completed"
    assert ev_props["section_key"] == "for_you"
    assert ev_props["returned_count"] == 3
    assert ev_uid == "user-1"
    http_client.close()


@pytest.mark.django_db
@pytest.mark.parametrize("failure_mode", ["unconfigured", "http_500", "timeout"])
def test_google_ranking_api_graceful_fallback_on_unconfigured_500_and_timeout(
    monkeypatch, failure_mode: str
):
    for key in (
        "GOOGLE_RANKING_PROJECT_ID",
        "GOOGLE_CLOUD_PROJECT",
        "VERTEX_PROJECT_ID",
        "GOOGLE_RANKING_ACCESS_TOKEN",
        "GOOGLE_CLOUD_ACCESS_TOKEN",
        "GOOGLE_RANKING_API_KEY",
    ):
        monkeypatch.delenv(key, raising=False)

    now = timezone.now()
    query_vec = [1.0, 0.0, 0.0]
    high_sim_fresh = _make_catalog_item(
        slug=f"fb-high-{failure_mode}",
        title="High Sim Fresh",
        domain="alpha.com",
        embedding=[0.99, 0.01, 0.0],
        published_at=now,
    )
    low_sim_old = _make_catalog_item(
        slug=f"fb-low-{failure_mode}",
        title="Low Sim Old",
        domain="beta.com",
        embedding=[0.1, 0.9, 0.0],
        published_at=now - timedelta(days=30),
    )

    telemetry_events: list[tuple[str, dict[str, Any], str]] = []
    http_client: httpx.Client | None = None

    if failure_mode == "unconfigured":
        reranker = GoogleRankingAPIClient(
            telemetry_fn=lambda ev, props, uid: telemetry_events.append((ev, props, uid)),
        )
    elif failure_mode == "http_500":
        http_client = httpx.Client(
            transport=httpx.MockTransport(lambda req: httpx.Response(500, text="boom"))
        )
        reranker = GoogleRankingAPIClient(
            project_id="readerpod-gcp",
            access_token="tok",
            http_client=http_client,
            telemetry_fn=lambda ev, props, uid: telemetry_events.append((ev, props, uid)),
        )
    else:
        def timeout_handler(req: httpx.Request) -> httpx.Response:
            raise httpx.ReadTimeout("timed out", request=req)

        http_client = httpx.Client(transport=httpx.MockTransport(timeout_handler))
        reranker = GoogleRankingAPIClient(
            project_id="readerpod-gcp",
            access_token="tok",
            http_client=http_client,
            telemetry_fn=lambda ev, props, uid: telemetry_events.append((ev, props, uid)),
        )

    reason = {"reason_type": "topic_match", "label": "AI", "is_external_signal": False, "anchor_article_id": None}
    result = reranker.rerank(
        [
            RerankCandidate(item=low_sim_old, reason=reason, stage1_score=0.0),
            RerankCandidate(item=high_sim_fresh, reason=reason, stage1_score=0.0),
        ],
        query="AI engineering",
        section_key="for_you",
        query_embedding=query_vec,
        now=now,
    )

    assert result.used_api is False
    assert result.fallback_reason == failure_mode
    assert [item.id for item, _ in result.candidates] == [high_sim_fresh.id, low_sim_old.id]
    assert len(telemetry_events) == 1
    assert telemetry_events[0][0] == "ranking_api_fallback"
    assert telemetry_events[0][1]["reason"] == failure_mode
    if http_client is not None:
        http_client.close()


# ---------------------------------------------------------------------------
# 4. Two-Stage Retrieval & Reranking in service.py
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_two_stage_discover_feed_section_page_and_related_articles_with_diversity_cap():
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="recsys_u1", email="recsys@example.com")

    anchor = _make_catalog_item(
        slug="anchor-systems",
        title="Distributed Consensus Explained",
        domain="anchorpub.com",
        topics=["systems", "distributed"],
        embedding=[1.0, 0.0, 0.0],
        published_at=now - timedelta(hours=2),
    )
    # 3 candidate items from "mega.com" + 1 from "indie.org"
    m1 = _make_catalog_item(
        slug="mega-1",
        title="Mega Distributed One",
        domain="mega.com",
        topics=["systems", "distributed"],
        embedding=[0.95, 0.05, 0.0],
        published_at=now - timedelta(hours=1),
    )
    m2 = _make_catalog_item(
        slug="mega-2",
        title="Mega Distributed Two",
        domain="mega.com",
        topics=["systems", "distributed"],
        embedding=[0.92, 0.08, 0.0],
        published_at=now - timedelta(hours=1),
    )
    m3 = _make_catalog_item(
        slug="mega-3",
        title="Mega Distributed Three",
        domain="mega.com",
        topics=["systems", "distributed"],
        embedding=[0.90, 0.10, 0.0],
        published_at=now - timedelta(hours=1),
    )
    indie = _make_catalog_item(
        slug="indie-1",
        title="Indie Raft Notes",
        domain="indie.org",
        topics=["systems", "distributed"],
        embedding=[0.70, 0.30, 0.0],
        published_at=now - timedelta(hours=1),
    )

    UserPreference.objects.create(
        user=user,
        personalization_enabled=True,
        preferred_topics=["systems"],
        interest_embedding=[1.0, 0.0, 0.0],
    )
    UserSignal.objects.create(
        user=user,
        catalog_item=anchor,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=120,
    )

    # Persist a Jev directed-related relation promoting indie for anchor
    from apps.discovery.models import ArticlePairRelation

    ArticlePairRelation.objects.create(
        source_item=anchor,
        target_item=indie,
        direction_mode=ArticlePairRelation.DirectionMode.DIRECTED_RELATED,
        pair_key=f"related:{anchor.id}:{indie.id}",
        relation_choice=ArticlePairRelation.RelationChoice.COMPLEMENTARY,
        validated_duplicate=False,
        related_score=0.95,
    )

    # Even if a deprecated GoogleRankingAPIClient is passed, Discover V2 MUST make 0 calls to it
    google_ranking_calls = 0

    def ranking_handler(request: httpx.Request) -> httpx.Response:
        nonlocal google_ranking_calls
        google_ranking_calls += 1
        return httpx.Response(200, json={"records": []})

    http_client = httpx.Client(transport=httpx.MockTransport(ranking_handler))
    reranker = GoogleRankingAPIClient(
        project_id="readerpod-gcp",
        access_token="tok",
        http_client=http_client,
        telemetry_fn=lambda *_: None,
    )

    # 1. build_discover_feed
    feed = build_discover_feed(user=user, limit_per_section=10, now=now, reranker=reranker)
    sections_by_key = {s["section_key"]: s for s in feed["sections"]}
    assert "for_you" in sections_by_key
    assert "because_you_read" in sections_by_key

    for_you_ids = [c["catalog_item_id"] for c in sections_by_key["for_you"]["cards"]]
    # mega.com capped at 2 (plus indie -> 3 total, m1 dropped by publisher cap)
    assert len(for_you_ids) == 3
    assert indie.id in for_you_ids
    assert sum(1 for cid in for_you_ids if cid in {m1.id, m2.id, m3.id}) == 2

    byr_ids = [c["catalog_item_id"] for c in sections_by_key["because_you_read"]["cards"]]
    # Persisted Jev ArticlePairRelation promotes indie to #1; mega.com capped at 2
    assert byr_ids[0] == indie.id
    assert len(byr_ids) == 3
    assert sum(1 for cid in byr_ids if cid in {m1.id, m2.id, m3.id}) == 2

    # 2. get_discover_section_page honors SQL-bounded recall & publisher cap
    page = get_discover_section_page(
        section_key="for_you", user=user, limit=10, now=now, reranker=reranker
    )
    page_ids = [c["catalog_item_id"] for c in page["cards"]]
    assert page_ids == for_you_ids

    # 3. get_related_catalog_items honors persisted Jev pair relations + publisher cap & excludes anchor
    related = get_related_catalog_items(
        article_id=anchor.article_id, user=user, limit=5, now=now, reranker=reranker
    )
    related_ids = [c["catalog_item_id"] for c in related]
    assert anchor.id not in related_ids
    assert related_ids[0] == indie.id
    assert len(related_ids) == 3
    assert google_ranking_calls == 0

    http_client.close()


@pytest.mark.django_db
def test_stage1_vector_recall_uses_pgvector_cosine_operator_on_postgresql(monkeypatch):
    item_a = _make_catalog_item(slug="pg-a", title="PGVector A", embedding=_unit_vec(0))
    item_b = _make_catalog_item(slug="pg-b", title="PGVector B", embedding=_unit_vec(1))

    executed_sql: list[str] = []

    class FakeCursor:
        def __enter__(self):
            return self

        def __exit__(self, *args):
            return False

        def execute(self, sql: str, params: list[Any]):
            executed_sql.append(sql)

        def fetchall(self):
            return [(item_b.id, 0.94), (item_a.id, 0.42)]

    fake_conn = SimpleNamespace(vendor="postgresql", cursor=lambda: FakeCursor())
    monkeypatch.setattr("apps.discovery.service.connection", fake_conn)

    recalled = _stage1_vector_recall(
        query_embedding=_unit_vec(1),
        base_qs=CatalogItem.objects.select_related("article").all(),
        exclude_ids=set(),
        suppression=_SuppressionFilter(set(), set(), set(), set()),
        limit=10,
    )

    assert len(executed_sql) == 1
    assert "embedding_vec <=> %s::vector" in executed_sql[0]
    assert list(recalled.keys()) == [item_b.id, item_a.id]
    assert recalled[item_b.id][1] == pytest.approx(0.94)

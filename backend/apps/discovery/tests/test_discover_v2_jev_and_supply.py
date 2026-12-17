"""Comprehensive Discover V2 Tests: TypeSafe Jev SDK, Truth Tables, Dedup, 24h Supply, SQL Recall & 7-Day Zero-AI Gate."""

from __future__ import annotations

import importlib
import importlib.util
import json
from datetime import UTC, datetime, timedelta
from typing import Any
from urllib.parse import urlsplit

import httpx2
import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext
from django.utils import timezone

from apps.discovery.evals import (
    audit_seven_day_ledgers,
    evaluate_article_intelligence_suite,
    evaluate_dedup_suite,
    evaluate_ranking_suite,
)
from apps.discovery.jev.client import (
    CIRCUIT_BREAKER_THRESHOLD,
    JevDecisionClient,
    estimate_jev_cost_usd,
)
from apps.discovery.jev.questions import build_article_intel_questions
from apps.discovery.jev.scoring import (
    CompositeWeights,
    compute_discover_rank_score,
    evaluate_article_triage,
    evaluate_pair_relation,
)
from apps.discovery.models import (
    ArticleDiscoveryEvidence,
    CatalogItem,
    DiscoverDailyRunLedger,
    DiscoverRecommendationSnapshot,
    DiscoverySource,
    ProviderCallLedger,
    UserPreference,
    UserSignal,
)
from apps.discovery.service import (
    build_discover_feed,
    get_related_catalog_items,
    record_engagement_event,
    reset_personalization,
    submit_feedback,
    update_preferences,
)
from apps.discovery.supply import (
    HttpConditionalResponse,
    find_bounded_dedup_candidates,
    is_non_essay_discover_candidate,
    parse_rss_candidates,
    run_daily_discover_pipeline,
    seed_discover_v2_multi_category_sources,
)
from apps.library.models import CanonicalArticle, UserProfile

# ---------------------------------------------------------------------------
# Helpers for deterministic TypeSafe System One Wire Responses
# ---------------------------------------------------------------------------

SCORE_LEGEND = {
    0: "Promotional shell",
    1: "Brief update",
    2: "Solid reporting",
    3: "Deep original investigation",
}


def _noul_ans(val: float) -> dict[str, Any]:
    return {"type": "noul", "noul": val}


def _choice_ans(choice: str, probs: dict[str, float], conf: float | None = None) -> dict[str, Any]:
    return {
        "type": "choice",
        "choice": choice,
        "confidence": conf if conf is not None else probs.get(choice, 0.9),
        "probabilities": probs,
    }


def _score_ans(score: float, conf: float = 0.88) -> dict[str, Any]:
    return {
        "type": "score",
        "score": score,
        "confidence": conf,
        "legend": SCORE_LEGEND,
        "probabilities": {0: 0.05, 1: 0.10, 2: 0.25, 3: 0.60},
    }


def _article_answers(
    *,
    promo: float = 0.05,
    seo: float = 0.04,
    substantive: float = 0.92,
    topic: str = "software-engineering",
    secondary: tuple[str, float] | None = ("ai", 0.30),
    fits_topic: float = 0.95,
    content_type: str = "essay_analysis",
    depth_level: str = "practitioner",
    timeliness: str = "evergreen_deep",
    depth_score: float = 2.7,
    mismatch: float | None = 0.05,
    noise: float | None = 0.04,
) -> dict[str, Any]:
    topic_probs = {topic: 0.68}
    if secondary:
        topic_probs[secondary[0]] = secondary[1]
    ans: dict[str, Any] = {
        "is_promotional_dominant": _noul_ans(promo),
        "is_seo_filler_or_repetitive": _noul_ans(seo),
        "has_substantive_information": _noul_ans(substantive),
        "content_type": _choice_ans(content_type, {content_type: 0.9, "other": 0.1}),
        "fits_canonical_topic": _noul_ans(fits_topic),
        "primary_topic": _choice_ans(topic, topic_probs),
        "audience_depth": _choice_ans(depth_level, {depth_level: 0.9, "general_intro": 0.1}),
        "timeliness_type": _choice_ans(timeliness, {timeliness: 0.85, "timely_discussion": 0.15}),
        "substantive_depth_score": _score_ans(depth_score),
    }
    if mismatch is not None:
        ans["headline_body_mismatch"] = _noul_ans(mismatch)
    if noise is not None:
        ans["has_parse_navigation_noise"] = _noul_ans(noise)
    return ans


def _make_item(
    *,
    slug: str,
    title: str,
    domain: str = "example.org",
    author_name: str = "Ada Lovelace",
    topics: list[str] | None = None,
    summary: str = "Detailed technical essay explaining systems architecture.",
    published_at: datetime | None = None,
    quality_score: float | None = None,
) -> CatalogItem:
    url = f"https://{domain}/{slug}"
    url_hash = f"h_{slug}_{domain}"[:64]
    author_slug = author_name.lower().replace(" ", "-")
    article = CanonicalArticle.objects.create(
        url_hash=url_hash,
        canonical_url=url,
        source_domain=domain,
        title=title,
        authors=[author_name],
        published_at=published_at,
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        word_count=1400,
    )
    return CatalogItem.objects.create(
        article=article,
        url_hash=url_hash,
        canonical_url=url,
        title=title,
        summary=summary,
        authors=[{"name": author_name, "slug": author_slug}],
        source_name=domain,
        source_domain=domain,
        detected_language="en",
        topics=topics or ["software-engineering"],
        reading_time_minutes=6,
        published_at=published_at,
        quality_score=quality_score,
    )


# ---------------------------------------------------------------------------
# 1. Deterministic Truth Tables, Conflict-Resolved Dedup & Weight Re-Scoring
# ---------------------------------------------------------------------------


def test_truth_table_never_auto_suppresses_metadata_only_and_protects_legitimate_formats() -> None:
    # 1. High slop probabilities on metadata_only -> MUST downrank, NEVER suppress
    meta_slop = evaluate_article_triage(
        _article_answers(promo=0.96, seo=0.95, substantive=0.10, mismatch=None, noise=None),
        evidence_level="metadata_only",
    )
    assert meta_slop.triage_action == "downrank"
    assert "slop_signal_metadata_only_downranked" in meta_slop.reasons

    # 2. Same signal WITH excerpt/full_text evidence -> suppresses cleanly
    full_slop = evaluate_article_triage(
        _article_answers(promo=0.96, seo=0.91, substantive=0.12),
        evidence_level="excerpt",
    )
    assert full_slop.triage_action == "suppress_from_discover"

    # 3. Substantive short news / beginner tutorial / opinion / sponsored-with-substance -> PASS
    short_news = evaluate_article_triage(
        _article_answers(
            promo=0.12,
            seo=0.15,
            substantive=0.82,
            content_type="news_report",
            depth_level="general_intro",
            depth_score=1.8,
        ),
        evidence_level="excerpt",
    )
    assert short_news.triage_action == "pass"

    # 4. Changing composite weights in code updates score WITHOUT re-running Jev inference
    answers = _article_answers(depth_score=3.0, substantive=0.90, promo=0.10, seo=0.10)
    ev_v1 = evaluate_article_triage(answers, weights=CompositeWeights(version="v1"))
    ev_v2 = evaluate_article_triage(
        answers,
        weights=CompositeWeights(
            version="v2",
            depth_score_weight=0.70,
            substantive_noul_weight=0.10,
            non_promo_weight=0.10,
            non_seo_weight=0.10,
        ),
    )
    assert ev_v1.weights_version == "v1"
    assert ev_v2.weights_version == "v2"
    assert ev_v2.composite_score != ev_v1.composite_score


def test_evergreen_deep_articles_remain_recallable_across_years():
    now = datetime(2026, 12, 10, tzinfo=UTC)
    old_date = now - timedelta(days=5 * 365)
    common = {
        "published_at": old_date,
        "discovered_at": old_date,
        "now": now,
        "jev_composite_score": 0.8,
        "triage_action": "pass",
        "topic_affinity": 1.0,
        "author_affinity": 0.0,
        "lexical_relevance": 0.4,
        "source_prior": 0.8,
    }

    evergreen_score = compute_discover_rank_score(timeliness_type="evergreen_deep", **common)
    timely_score = compute_discover_rank_score(timeliness_type="timely_discussion", **common)

    assert evergreen_score > timely_score
    assert evergreen_score - timely_score > 0.2, (
        "Evergreen articles must not be effectively erased from cross-year recall by short freshness decay"
    )


def test_evidence_gating_omits_body_questions_for_metadata_only() -> None:
    meta_qs = build_article_intel_questions(evidence_level="metadata_only")
    full_qs = build_article_intel_questions(evidence_level="full_text")
    assert "headline_body_mismatch" not in meta_qs
    assert "has_parse_navigation_noise" not in meta_qs
    assert "headline_body_mismatch" in full_qs
    assert "has_parse_navigation_noise" in full_qs
    assert "fits_canonical_topic" in meta_qs


def test_semantic_dedup_conflict_resolution_prevents_false_fold() -> None:
    # 1. Validated duplicate: high prob, low new info, sufficient evidence
    dup = evaluate_pair_relation(
        {
            "pair_relationship": _choice_ans("duplicate", {"duplicate": 0.96, "same_event": 0.04}),
            "is_same_event": _noul_ans(0.98),
            "b_adds_new_substantive_info": _noul_ans(0.08),
            "insufficient_evidence": _noul_ans(0.05),
        }
    )
    assert dup.validated_duplicate is True
    assert dup.relation_choice == "duplicate"
    assert dup.conflict_resolved is False

    # 2. Conflict: choice says duplicate, BUT companion Noul says B adds substantive new info (>= 0.55)
    conflict = evaluate_pair_relation(
        {
            "pair_relationship": _choice_ans("duplicate", {"duplicate": 0.92, "same_event": 0.08}),
            "is_same_event": _noul_ans(0.95),
            "b_adds_new_substantive_info": _noul_ans(0.74),
            "insufficient_evidence": _noul_ans(0.05),
        }
    )
    assert conflict.validated_duplicate is False
    assert conflict.relation_choice == "same_event"
    assert conflict.conflict_resolved is True

    # 3. Insufficient evidence -> unknown (never folded)
    sparse = evaluate_pair_relation(
        {
            "pair_relationship": _choice_ans("duplicate", {"duplicate": 0.95, "insufficient_evidence": 0.05}),
            "is_same_event": _noul_ans(0.70),
            "b_adds_new_substantive_info": _noul_ans(0.10),
            "insufficient_evidence": _noul_ans(0.68),
        }
    )
    assert sparse.validated_duplicate is False
    assert sparse.relation_choice == "unknown"


# ---------------------------------------------------------------------------
# 2. TypeSafe SDK Integration: MockTransport, $5 Cap, Privacy Guard, 429 & Circuit Breaker
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_jev_sdk_client_persists_once_enforces_budget_cap_and_privacy_guard() -> None:
    captured_requests: list[dict[str, Any]] = []

    def mock_handler(request: httpx2.Request) -> httpx2.Response:
        assert request.headers.get("authorization") == "Bearer ts_test_key"
        payload = json.loads(request.content.decode("utf-8"))
        captured_requests.append(payload)
        return httpx2.Response(
            200,
            json={
                "model": "jev-1.14.0",
                "usage": {"input_tokens": 1800, "output_tokens": 0},
                "answers": _article_answers(topic="ai", secondary=("software-engineering", 0.31)),
            },
        )

    client = JevDecisionClient(
        api_key="ts_test_key",
        model="jev-1.14.0",
        shared_monthly_budget_usd=5.0,
        transport=httpx2.MockTransport(mock_handler),
    )

    # Privacy guard blocks user_id / email / private_body BEFORE any HTTP request
    priv_res = client.evaluate_state(
        state={"title": "Hello", "user_id": "clerk_123", "email": "alice@example.com"},
        questions=build_article_intel_questions(),
        task_kind="article_intelligence",
    )
    assert priv_res.ok is False
    assert priv_res.unavailable_reason == "privacy_violation"
    assert len(captured_requests) == 0

    # First article evaluation calls SDK once & persists ArticleDecision + ProviderCallLedger
    item = _make_item(slug="jev-llm-post", title="Deterministic Verification with System One")
    dec1, triage1, reused1 = client.evaluate_and_persist_article(item)
    assert dec1 is not None and triage1 is not None
    assert reused1 is False
    assert len(captured_requests) == 1
    assert dec1.primary_topic == "ai"
    assert "software-engineering" in dec1.secondary_topics
    assert dec1.input_tokens == 1800
    assert dec1.output_tokens == 0
    assert dec1.estimated_cost_usd == pytest.approx(estimate_jev_cost_usd(1800))

    item.refresh_from_db()
    assert item.quality_score == pytest.approx(triage1.composite_score)
    assert item.triage_action == "pass"
    assert "ai" in item.topics

    # Idempotency: second call on same item & content_version makes ZERO additional API calls!
    dec2, triage2, reused2 = client.evaluate_and_persist_article(item)
    assert dec2 is not None and triage2 is not None
    assert reused2 is True
    assert dec2.id == dec1.id
    assert len(captured_requests) == 1

    # Verify Cloudflare native unified `/ai/run` + `cf-aig-gateway-id` transport (zero Custom Provider needed)
    gw_requests: list[tuple[str, dict[str, str], dict[str, Any]]] = []

    def gw_handler(request: httpx2.Request) -> httpx2.Response:
        gw_requests.append(
            (
                str(request.url),
                {k.lower(): v for k, v in request.headers.items()},
                json.loads(request.content.decode("utf-8")),
            )
        )
        return httpx2.Response(
            200,
            json={
                "success": True,
                "result": {
                    "model": "jev-1.14.0",
                    "usage": {"input_tokens": 900, "output_tokens": 0},
                    "answers": _article_answers(topic="ai"),
                },
            },
        )

    gw_client = JevDecisionClient(
        cf_aig_token="cf_ai_run_token",
        cf_account_id="acct_cf_1",
        cf_aig_gateway_id="readerpod-ai-gateway",
        transport=httpx2.MockTransport(gw_handler),
    )
    assert gw_client.uses_cloudflare_ai_gateway is True
    gw_res = gw_client.evaluate_state(
        state={"title": "AI Gateway Routed Article"},
        questions=build_article_intel_questions(evidence_level="metadata_only"),
        task_kind="article_intelligence",
    )
    assert gw_res.ok is True
    assert gw_requests[0][0] == "https://api.cloudflare.com/client/v4/accounts/acct_cf_1/ai/run"
    assert gw_requests[0][1]["authorization"] == "Bearer cf_ai_run_token"
    assert gw_requests[0][1]["cf-aig-gateway-id"] == "readerpod-ai-gateway"
    gw_metadata = json.loads(gw_requests[0][1]["cf-aig-metadata"])
    assert gw_metadata == {
        "action": "discover:jev_article_intel",
        "trigger": "system_discover_jev",
        "surface": "django_backend",
    }
    assert gw_requests[0][2]["model"] == "typesafe/jev-1.14.0"
    assert gw_requests[0][2]["input"]["state"]["title"] == "AI Gateway Routed Article"

    # Hard $5.00/mo budget cap enforcement (fail-closed, zero paid fallback!)
    month = timezone.now().strftime("%Y-%m")
    ProviderCallLedger.objects.create(
        provider="typesafe_jev",
        model_id="jev-1.14.0",
        task_kind="article_intelligence",
        budget_bucket="discover_shared",
        billing_month=month,
        input_tokens=119_000_000,
        output_tokens=0,
        estimated_cost_usd=4.99995,
        succeeded=True,
    )
    item2 = _make_item(slug="jev-budget-blocked", title="Over Budget Item")
    blocked_dec, blocked_triage, _ = client.evaluate_and_persist_article(item2)
    assert blocked_dec is None and blocked_triage is None
    assert len(captured_requests) == 1  # ZERO API calls after hitting $5/mo cap!


@pytest.mark.django_db
def test_jev_sdk_handles_429_retry_after_and_trips_circuit_breaker() -> None:
    attempts = 0

    def rate_limit_then_ok(request: httpx2.Request) -> httpx2.Response:
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            return httpx2.Response(
                429,
                headers={"Retry-After": "0"},
                json={"error": {"message": "Rate limited"}},
            )
        return httpx2.Response(
            200,
            json={
                "model": "jev-1.14.0",
                "usage": {"input_tokens": 900, "output_tokens": 0},
                "answers": _article_answers(),
            },
        )

    retrying_client = JevDecisionClient(
        api_key="ts_test_key",
        max_retries=2,
        transport=httpx2.MockTransport(rate_limit_then_ok),
    )
    res = retrying_client.evaluate_state(
        state={"title": "Retry After Test"},
        questions=build_article_intel_questions(evidence_level="metadata_only"),
        task_kind="article_intelligence",
    )
    assert res.ok is True
    assert attempts == 2

    # Persistent 500s open circuit breaker cleanly without raising
    always_fail_calls = 0

    def always_500(request: httpx2.Request) -> httpx2.Response:
        nonlocal always_fail_calls
        always_fail_calls += 1
        return httpx2.Response(500, json={"error": {"message": "upstream failure"}})

    failing_client = JevDecisionClient(
        api_key="ts_test_key",
        max_retries=0,
        transport=httpx2.MockTransport(always_500),
    )
    for _ in range(CIRCUIT_BREAKER_THRESHOLD):
        r = failing_client.evaluate_state(
            state={"title": "CB"},
            questions=build_article_intel_questions(evidence_level="metadata_only"),
            task_kind="article_intelligence",
        )
        assert r.ok is False

    calls_before_open = always_fail_calls
    open_res = failing_client.evaluate_state(
        state={"title": "CB Open"},
        questions=build_article_intel_questions(evidence_level="metadata_only"),
        task_kind="article_intelligence",
    )
    assert open_res.ok is False
    assert open_res.unavailable_reason == "circuit_open"
    assert always_fail_calls == calls_before_open


@pytest.mark.django_db
def test_dedup_pair_folds_only_direct_duplicates_and_forbids_transitive_merging() -> None:
    now = timezone.now()
    a = _make_item(slug="dup-a", title="Rust Async Runtime Deep Dive", published_at=now, quality_score=0.90)
    b = _make_item(slug="dup-b", title="Rust Async Runtime Deep Dive (Mirror)", published_at=now, quality_score=0.70)
    c = _make_item(slug="dup-c", title="Rust Async Runtime Deep Dive (Summary)", published_at=now, quality_score=0.60)

    def dup_handler(request: httpx2.Request) -> httpx2.Response:
        return httpx2.Response(
            200,
            json={
                "model": "jev-1.14.0",
                "usage": {"input_tokens": 1100, "output_tokens": 0},
                "answers": {
                    "pair_relationship": _choice_ans("duplicate", {"duplicate": 0.97, "same_event": 0.03}),
                    "is_same_event": _noul_ans(0.99),
                    "b_adds_new_substantive_info": _noul_ans(0.05),
                    "insufficient_evidence": _noul_ans(0.02),
                },
            },
        )

    client = JevDecisionClient(api_key="ts_test_key", transport=httpx2.MockTransport(dup_handler))
    rel_ab, ev_ab, _ = client.evaluate_and_persist_dedup_pair(a, b)
    assert rel_ab is not None and ev_ab is not None and ev_ab.validated_duplicate is True
    b.refresh_from_db()
    assert b.canonical_duplicate_of_id == a.id

    # Now evaluate (b, c): because b is already folded (`b.canonical_duplicate_of_id` is set),
    # NO transitive chain merging (`c -> b -> a`) is allowed!
    client.evaluate_and_persist_dedup_pair(b, c)
    c.refresh_from_db()
    assert c.canonical_duplicate_of_id is None


# ---------------------------------------------------------------------------
# 3. Daily 24h Supply Pipeline, XWorkMind License Gate, Podcasts, ETag/304 & Full Retention
# ---------------------------------------------------------------------------


SAMPLE_RSS_NO_DATE = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0"><channel><title>Small Web</title>
  <item>
    <title>How SQLite Achieves Zero-Copy Durability</title>
    <link>https://indieblog.example.org/sqlite-durability?utm_source=rss</link>
    <description>Deep engineering notes on WAL framing and fsync guarantees.</description>
  </item>
  <item>
    <title>Undated Essay Without Description</title>
    <link>https://indieblog.example.org/undated-essay</link>
  </item>
</channel></rss>"""

SAMPLE_HN_TOP = json.dumps([101, 102])
SAMPLE_HN_ITEM_101 = json.dumps(
    {
        "id": 101,
        "type": "story",
        "title": "PostgreSQL B-Tree Vacuum Internals",
        "url": "https://pgnotes.example.org/btree-vacuum",
        "by": "pgdev",
        "score": 412,
        "time": 1765200000,
    }
)
SAMPLE_HN_ITEM_102 = json.dumps(
    {
        "id": 102,
        "type": "story",
        "title": "PostgreSQL B-Tree Vacuum Internals (HN Duplicate)",
        "url": "https://pgnotes.example.org/btree-vacuum?ref=hn",
        "by": "otheruser",
        "score": 90,
        "time": 1765200500,
    }
)

SAMPLE_APPLE_PODCASTS = json.dumps(
    {
        "feed": {
            "results": [
                {
                    "id": "ep-9001",
                    "name": "Inside Modern Compilers",
                    "artistName": "Systems Cast",
                    "url": "https://podcasts.apple.com/us/podcast/systems-cast/id123456?i=9001",
                    "releaseDate": "2026-12-08",
                    "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/cover.jpg",
                    "genres": [{"name": "Technology"}],
                }
            ]
        }
    }
)


def test_license_and_vector_contract_migration_is_state_only_expand_phase() -> None:
    migration = importlib.import_module(
        "apps.discovery.migrations.0008_remove_discover_source_license_gate"
    ).Migration
    operation = migration.operations[0]
    assert len(operation.database_operations) == 3
    assert all(type(op).__name__ == "AlterField" for op in operation.database_operations)
    assert CatalogItem._meta.get_field("rights_basis").db_column == "license_basis"
    assert (
        DiscoverDailyRunLedger._meta.get_field("sources_skipped_inactive").db_column
        == "sources_skipped_license"
    )


def test_legacy_embedding_and_google_ranking_runtime_paths_are_removed() -> None:
    """Prevent future agents from reviving the retired dual-track ranking stack."""
    assert importlib.util.find_spec("apps.discovery.embeddings") is None

    from apps.discovery import reranker, service

    assert not hasattr(reranker, "GoogleRankingAPIClient")
    assert not hasattr(service, "_stage1_vector_recall")
    catalog_field_names = {field.name for field in CatalogItem._meta.fields}
    preference_field_names = {field.name for field in UserPreference._meta.fields}
    assert "embedding" not in catalog_field_names
    assert "embedding_model" not in catalog_field_names
    assert "embedding_updated_at" not in catalog_field_names
    assert "interest_embedding" not in preference_field_names


SAMPLE_XWORKMIND_HTML = """<!doctype html><html><body>
<li data-card="article"><a title="How to get dangerously good with AI agents" href="/en/rankings/articles/overseas/2128546860163879229">Title</a>
<img src="https://pbs.twimg.com/media/HYodiixXkAAIgGf?format=jpg&amp;name=small"/>
<span title="Bookmarks 109,685">110K</span>
<a href="https://x.com/gregisenberg/status/2128546860163879229">Open</a></li>
<script>self.__next_f.push([1,"{\\"href\\":\\"/en/rankings/articles/overseas/2128550948322558103\\",\\"prefetch\\":false,\\"title\\":\\"$$4.6M of YouTube Scripting Knowledge\\"} Bookmarks 2,540 https://pbs.twimg.com/media/HYohqNcWkAApCxo?format=jpg https://x.com/FaradayYouTube/status/2128550948322558103"])</script>
</body></html>"""


@pytest.mark.django_db
def test_daily_source_seed_cannot_issue_or_restore_publisher_authority() -> None:
    # First creation is lawful. Subsequent operator choices are not defaults.
    seeded = seed_discover_v2_multi_category_sources()
    held = [s for s in seeded if s.is_active and s.display_scope == DiscoverySource.DisplayScope.METADATA_AND_EXCERPT]
    paused, withdrawn, restricted = held[:3]
    for src in (paused, withdrawn, restricted):
        src.is_active = src is restricted
        src.is_withdrawn = src is withdrawn
        src.display_scope = DiscoverySource.DisplayScope.METADATA_ONLY
        src.daily_candidate_budget = 2
        src.poll_interval_minutes = 3000
        src.save()
    expected = {row.pk: row.updated_at for row in (paused, withdrawn, restricted)}
    for _ in range(2):
        by_id = {row.pk: row for row in seed_discover_v2_multi_category_sources()}
        assert len(by_id) == len(seeded)
        assert not by_id[paused.pk].is_active
        assert not by_id[withdrawn.pk].is_active and by_id[withdrawn.pk].is_withdrawn
        assert by_id[restricted.pk].is_active
        for pk, updated_at in expected.items():
            assert by_id[pk].display_scope == DiscoverySource.DisplayScope.METADATA_ONLY
            assert by_id[pk].daily_candidate_budget == 2
            assert by_id[pk].poll_interval_minutes == 3000
            assert by_id[pk].updated_at == updated_at

    fetched: list[str] = []

    def conditional(url: str, *_args: object) -> HttpConditionalResponse:
        fetched.append(url)
        return HttpConditionalResponse(status_code=304)

    ledger = run_daily_discover_pipeline(
        run_date="2026-01-02", sources=[by_id[pk] for pk in expected], fetcher=conditional, run_dedup=False,
    )
    assert fetched == [restricted.feed_url]
    assert ledger.sources_skipped_inactive == 2


@pytest.mark.django_db
def test_daily_source_seed_still_honors_explicit_restrictions(monkeypatch: pytest.MonkeyPatch) -> None:
    from dataclasses import replace

    from apps.discovery import supply

    spec = next(s for s in supply.DISCOVER_V2_MULTI_CATEGORY_SOURCES if s.is_active and
                s.display_scope == DiscoverySource.DisplayScope.METADATA_AND_EXCERPT)
    monkeypatch.setattr(supply, "DISCOVER_V2_MULTI_CATEGORY_SOURCES", [spec])
    original, = seed_discover_v2_multi_category_sources()
    assert original.is_active and original.display_scope == spec.display_scope
    blocked = replace(spec, is_active=False, display_scope=DiscoverySource.DisplayScope.METADATA_ONLY)
    monkeypatch.setattr(supply, "DISCOVER_V2_MULTI_CATEGORY_SOURCES", [blocked])
    tightened, = seed_discover_v2_multi_category_sources()
    assert tightened.pk == original.pk and not tightened.is_active
    assert tightened.display_scope == DiscoverySource.DisplayScope.METADATA_ONLY
    monkeypatch.setattr(supply, "DISCOVER_V2_MULTI_CATEGORY_SOURCES", [spec])
    restored, = seed_discover_v2_multi_category_sources()
    assert not restored.is_active and restored.display_scope == DiscoverySource.DisplayScope.METADATA_ONLY


@pytest.mark.django_db
def test_daily_supply_24h_idempotency_xworkmind_podcasts_etag_and_zero_ai() -> None:
    seeded = seed_discover_v2_multi_category_sources()
    by_slug = {s.name: s for s in seeded}

    xworkmind = DiscoverySource.objects.get(site_domain="xworkmind.com")
    assert xworkmind.is_active is True
    assert not hasattr(xworkmind, "license_status")

    kagi = by_slug["Kagi Small Web"]
    hn = by_slug["Hacker News"]
    podcasts = by_slug["Apple Podcasts Top Episodes"]

    fetch_log: list[tuple[str, str | None]] = []

    def fake_fetcher(
        url: str,
        etag: str | None,
        last_modified: str | None,
        timeout: float,
    ) -> HttpConditionalResponse:
        fetch_log.append((url, etag))
        host = (urlsplit(url).hostname or "").lower()
        if host == "xworkmind.com" or host.endswith(".xworkmind.com"):
            return HttpConditionalResponse(status_code=200, text=SAMPLE_XWORKMIND_HTML)
        if url == kagi.feed_url:
            if etag == '"kagi-etag-1"':
                return HttpConditionalResponse(status_code=304, etag='"kagi-etag-1"')
            return HttpConditionalResponse(status_code=200, text=SAMPLE_RSS_NO_DATE, etag='"kagi-etag-1"')
        if url == hn.feed_url:
            return HttpConditionalResponse(status_code=200, text=SAMPLE_HN_TOP)
        if url.endswith("/item/101.json"):
            return HttpConditionalResponse(status_code=200, text=SAMPLE_HN_ITEM_101)
        if url.endswith("/item/102.json"):
            return HttpConditionalResponse(status_code=200, text=SAMPLE_HN_ITEM_102)
        if url == podcasts.feed_url:
            return HttpConditionalResponse(status_code=200, text=SAMPLE_APPLE_PODCASTS)
        return HttpConditionalResponse(status_code=304)

    jev_calls_seen = 0

    def mock_jev(request: httpx2.Request) -> httpx2.Response:
        nonlocal jev_calls_seen
        jev_calls_seen += 1
        body = json.loads(request.content.decode("utf-8"))
        if "pair_relationship" in body.get("questions", {}):
            return httpx2.Response(
                200,
                json={
                    "model": "jev-1.14.0",
                    "usage": {"input_tokens": 900, "output_tokens": 0},
                    "answers": {
                        "pair_relationship": _choice_ans("unrelated", {"unrelated": 0.95, "duplicate": 0.05}),
                        "is_same_event": _noul_ans(0.05),
                        "b_adds_new_substantive_info": _noul_ans(0.90),
                        "insufficient_evidence": _noul_ans(0.05),
                    },
                },
            )
        return httpx2.Response(
            200,
            json={
                "model": "jev-1.14.0",
                "usage": {"input_tokens": 1200, "output_tokens": 0},
                "answers": _article_answers(),
            },
        )

    jev_client = JevDecisionClient(api_key="ts_test_key", transport=httpx2.MockTransport(mock_jev))
    selected_sources = [kagi, hn, podcasts, xworkmind]

    # Day 1 run
    ledger1 = run_daily_discover_pipeline(
        run_date="2026-12-09",
        sources=selected_sources,
        fetcher=fake_fetcher,
        jev_client=jev_client,
    )
    assert ledger1.status == "completed"
    assert ledger1.sources_skipped_inactive == 0
    assert ledger1.sources_synced == 4
    assert ledger1.raw_candidates == 7  # 2 Kagi + 2 HN + 1 Podcast + 2 XWorkMind
    assert ledger1.items_created == 6  # HN 102 exact URL-deduped against 101
    assert ledger1.items_deduplicated_exact == 1
    assert ledger1.jev_skipped_duplicate >= 1
    assert ledger1.translation_calls == 0
    assert ledger1.summary_calls == 0
    assert ledger1.tts_calls == 0
    assert ledger1.stt_calls == 0
    assert ledger1.embedding_calls == 0
    assert ledger1.google_ranking_calls == 0
    assert ledger1.paid_search_calls == 0
    assert ledger1.paid_x_api_calls == 0

    # XWorkMind X Articles stored cleanly with honest published_at=None and content_kind=x_article
    xwm_items = list(CatalogItem.objects.filter(content_kind=CatalogItem.ContentKind.X_ARTICLE))
    assert len(xwm_items) == 2
    assert any(it.title == "How to get dangerously good with AI agents" for it in xwm_items)
    assert any(it.title == "$4.6M of YouTube Scripting Knowledge" for it in xwm_items)
    assert all(it.published_at is None for it in xwm_items)

    # Honest metadata verification
    undated = CatalogItem.objects.get(canonical_url="https://indieblog.example.org/undated-essay")
    assert undated.published_at is None
    assert undated.summary == ""  # Never fabricated!

    # Podcast episode stored cleanly as podcast_episode (metadata_only, zero STT/TTS)
    pod_item = CatalogItem.objects.get(content_kind=CatalogItem.ContentKind.PODCAST_EPISODE)
    assert pod_item.title == "Inside Modern Compilers"
    assert pod_item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert ArticleDiscoveryEvidence.objects.filter(catalog_item=pod_item, daily_run_date="2026-12-09").exists()

    # Same-day 24h idempotency: second call on 2026-12-09 makes ZERO HTTP fetches and ZERO Jev calls!
    fetches_after_day1 = len(fetch_log)
    jev_after_day1 = jev_calls_seen
    ledger1_repeat = run_daily_discover_pipeline(
        run_date="2026-12-09",
        sources=selected_sources,
        fetcher=fake_fetcher,
        jev_client=jev_client,
    )
    assert ledger1_repeat.id == ledger1.id
    assert len(fetch_log) == fetches_after_day1
    assert jev_calls_seen == jev_after_day1

    # Day 2 run: Kagi sends saved ETag '"kagi-etag-1"' -> receives 304 Not Modified!
    kagi.refresh_from_db()
    assert kagi.etag == '"kagi-etag-1"'
    ledger2 = run_daily_discover_pipeline(
        run_date="2026-12-10",
        sources=[kagi],
        fetcher=fake_fetcher,
        jev_client=jev_client,
    )
    assert ledger2.sources_not_modified == 1
    assert ledger2.items_created == 0


# ---------------------------------------------------------------------------
# 4. SQL-Bounded Recall, Snapshot Persistence & Instant Invalidation, No Embedding Writes
# ---------------------------------------------------------------------------


@pytest.mark.django_db
def test_sql_bounded_recall_snapshot_invalidation_and_zero_embedding_writes() -> None:
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="v2_sql_user", email="sql@example.com")
    pref = UserPreference.objects.create(
        user=user,
        personalization_enabled=True,
        preferred_topics=["software-engineering", "ai"],
    )

    items = [
        _make_item(
            slug=f"cat-item-{idx}",
            title=f"Systems Paper {idx}",
            domain=f"pub{idx % 6}.example.org",
            author_name=f"Author {idx}",
            topics=["software-engineering", "ai"],
            published_at=now - timedelta(hours=idx),
            quality_score=0.80,
        )
        for idx in range(18)
    ]

    # Engagement events must not depend on any embedding state.
    recorded = record_engagement_event(
        user=user,
        catalog_item_id=items[0].id,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=95,
    )
    assert recorded is True
    pref.refresh_from_db()
    assert not hasattr(pref, "interest_embedding")

    # Verify build_discover_feed executes bounded SQL queries with LIMIT (no full-table CatalogItem scan)
    with CaptureQueriesContext(connection) as ctx:
        feed = build_discover_feed(user=user, limit_per_section=10, now=now)

    catalog_selects = [
        q["sql"] for q in ctx.captured_queries if "discovery_catalog_item" in q["sql"].lower()
    ]
    assert catalog_selects
    assert all("limit" in sql.lower() for sql in catalog_selects), (
        f"Unbounded CatalogItem query detected: {catalog_selects}"
    )

    # Full qualified catalog is recalled into For You (not truncated to Top Picks!)
    sections_by_key = {s["section_key"]: s for s in feed["sections"]}
    assert "for_you" in sections_by_key
    assert len(sections_by_key["for_you"]["cards"]) == 10
    # Discover V2 cards stay in original language by default
    assert all(c["translated_title"] is None for c in sections_by_key["for_you"]["cards"])

    # Snapshot persisted for personalized user and invalidated immediately on feedback / pref / reset
    snap = DiscoverRecommendationSnapshot.objects.get(user=user)
    assert snap.is_invalidated is False

    submit_feedback(
        user=user,
        action="not_interested",
        target_type="article",
        target_value=str(items[1].id),
    )
    snap.refresh_from_db()
    assert snap.is_invalidated is True

    # Re-build creates fresh active snapshot; update_preferences invalidates it
    build_discover_feed(user=user, limit_per_section=10, now=now)
    snap.refresh_from_db()
    assert snap.is_invalidated is False

    update_preferences(user=user, preferred_topics=["ai"])
    snap.refresh_from_db()
    assert snap.is_invalidated is True

    # Re-build & reset_personalization invalidates it
    build_discover_feed(user=user, limit_per_section=10, now=now)
    reset_personalization(user=user, scope="history")
    snap.refresh_from_db()
    assert snap.is_invalidated is True

    # Dedup candidate finder stays strictly bounded (<= 20)
    dedup_cands = find_bounded_dedup_candidates(items[0], max_candidates=12)
    assert len(dedup_cands) <= 12

    # Related articles also strictly SQL-bounded
    related = get_related_catalog_items(article_id=items[0].article_id, user=user, limit=6, now=now)
    assert len(related) <= 6
    assert all(c["catalog_item_id"] != items[0].id for c in related)


# ---------------------------------------------------------------------------
# 5. Offline Eval Harness & 7-Day Production-Equivalent Zero-Background-AI Gate
# ---------------------------------------------------------------------------


def test_offline_eval_harness_verifies_classification_antislop_dedup_and_ranking_gates() -> None:
    examples = [
        {"gold_topic": "ai", "gold_is_slop": False, "evidence_level": "excerpt", "answers": _article_answers(topic="ai")},
        {"gold_topic": "science", "gold_is_slop": False, "evidence_level": "excerpt", "answers": _article_answers(topic="science")},
        {
            "gold_topic": "business",
            "gold_is_slop": True,
            "evidence_level": "excerpt",
            "answers": _article_answers(topic="business", promo=0.95, seo=0.92, substantive=0.10),
        },
    ]
    cls_metrics = evaluate_article_intelligence_suite(examples)
    assert cls_metrics.macro_f1 == pytest.approx(1.0)
    assert cls_metrics.slop_precision >= 0.98
    assert cls_metrics.quality_false_positive_rate == 0.0
    assert cls_metrics.auto_suppress_gate_passed is True

    pairs = [
        {
            "gold_is_duplicate": True,
            "answers": {
                "pair_relationship": _choice_ans("duplicate", {"duplicate": 0.96, "same_event": 0.04}),
                "is_same_event": _noul_ans(0.97),
                "b_adds_new_substantive_info": _noul_ans(0.08),
                "insufficient_evidence": _noul_ans(0.04),
            },
        },
        {
            "gold_is_duplicate": False,
            "answers": {
                "pair_relationship": _choice_ans("same_event", {"same_event": 0.88, "duplicate": 0.12}),
                "is_same_event": _noul_ans(0.95),
                "b_adds_new_substantive_info": _noul_ans(0.75),
                "insufficient_evidence": _noul_ans(0.05),
            },
        },
    ]
    dedup_metrics = evaluate_dedup_suite(pairs)
    assert dedup_metrics.duplicate_precision >= 0.98
    assert dedup_metrics.false_fold_rate == 0.0
    assert dedup_metrics.auto_fold_gate_passed is True

    rank_metrics = evaluate_ranking_suite(
        ranked_ids=["a1", "a2", "a3", "a4"],
        relevant_grades={"a1": 3.0, "a2": 2.0, "a3": 1.0, "a4": 0.0},
        domains_by_id={"a1": "d1.com", "a2": "d2.com", "a3": "d3.com", "a4": "d4.com"},
        duplicate_clusters_by_id={"a1": "c1", "a2": "c2", "a3": "c3", "a4": "c4"},
    )
    assert rank_metrics.ndcg_at_10 == pytest.approx(1.0)
    assert rank_metrics.recall_at_20 == pytest.approx(1.0)
    assert rank_metrics.duplicate_rate == 0.0
    assert rank_metrics.max_domain_share == pytest.approx(0.25)


@pytest.mark.django_db
def test_seven_day_production_equivalent_zero_background_ai_gate() -> None:
    """Simulate 7 consecutive daily 24h runs + reader saves/opens/refreshes and audit zero background AI."""
    src = DiscoverySource.objects.create(
        name="Daily Public Essay Feed",
        feed_url="https://public-essays.example.org/feed.xml",
        site_domain="public-essays.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        is_active=True,
        poll_interval_minutes=1440,
        daily_candidate_budget=20,
    )

    def mock_jev(request: httpx2.Request) -> httpx2.Response:
        body = json.loads(request.content.decode("utf-8"))
        if "pair_relationship" in body.get("questions", {}):
            return httpx2.Response(
                200,
                json={
                    "model": "jev-1.14.0",
                    "usage": {"input_tokens": 800, "output_tokens": 0},
                    "answers": {
                        "pair_relationship": _choice_ans("unrelated", {"unrelated": 0.96, "duplicate": 0.04}),
                        "is_same_event": _noul_ans(0.05),
                        "b_adds_new_substantive_info": _noul_ans(0.85),
                        "insufficient_evidence": _noul_ans(0.05),
                    },
                },
            )
        return httpx2.Response(
            200,
            json={
                "model": "jev-1.14.0",
                "usage": {"input_tokens": 1100, "output_tokens": 0},
                "answers": _article_answers(),
            },
        )

    jev_client = JevDecisionClient(api_key="ts_test_key", transport=httpx2.MockTransport(mock_jev))
    user = UserProfile.objects.create(clerk_user_id="seven_day_u", email="7d@example.com")
    UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=["software-engineering"])

    ledgers: list[DiscoverDailyRunLedger] = []
    start_day = datetime(2026, 12, 9, 5, 0, tzinfo=UTC)
    for day_offset in range(7):
        day_str = (start_day + timedelta(days=day_offset)).strftime("%Y-%m-%d")

        def make_day_fetcher(d: str):
            def _fetch(url: str, etag: str | None, lm: str | None, timeout: float) -> HttpConditionalResponse:
                xml = f"""<?xml version="1.0" encoding="UTF-8"?>
                <rss version="2.0"><channel><title>Daily</title>
                  <item>
                    <title>Systems Engineering Essay for {d}</title>
                    <link>https://public-essays.example.org/post-{d}</link>
                    <description>Technical deep dive published on {d}.</description>
                  </item>
                </channel></rss>"""
                return HttpConditionalResponse(status_code=200, text=xml, etag=f'"{d}"')

            return _fetch

        ledger = run_daily_discover_pipeline(
            run_date=day_str,
            sources=[src],
            fetcher=make_day_fetcher(day_str),
            jev_client=jev_client,
        )
        ledgers.append(ledger)
        # Simulate daily user Discover feed refresh & read open (must NEVER trigger background AI!)
        feed = build_discover_feed(user=user, preferred_lang="zh-Hans", limit_per_section=10)
        assert all(
            card["translated_title"] is None
            for section in feed["sections"]
            for card in section["cards"]
        )

    report = audit_seven_day_ledgers(ledgers, monthly_budget_cap_usd=5.0)
    assert report.days_verified == 7
    assert report.total_items_created == 7
    assert report.total_jev_calls >= 7
    assert report.zero_background_ai_verified is True
    assert report.violations == []
    assert all(count == 0 for count in report.prohibited_call_totals.values())

    # Verify ProviderCallLedger ONLY contains `typesafe_jev` calls (zero Gemini/TTS/STT/Ranking)
    providers = set(ProviderCallLedger.objects.values_list("provider", flat=True))
    assert providers == {"typesafe_jev"}


def test_non_essay_open_thread_filtered_in_backend_layer1_and_jev_layer2() -> None:
    # Layer 1 parity: Open Thread 463, Hidden Open Thread, AMAs, Classifieds, Housekeeping dropped;
    # legitimate essays mentioning "open-source" or "thread" preserved.
    assert is_non_essay_discover_candidate(
        title="Open Thread 463",
        summary="This is the weekly visible open thread. Post about anything you want.",
        canonical_url="https://www.astralcodexten.com/p/open-thread-463",
    )
    assert is_non_essay_discover_candidate(title="Hidden Open Thread 463.5")
    assert is_non_essay_discover_candidate(title="Subscriber AMA Thread")
    assert is_non_essay_discover_candidate(title="Weekly Discussion Thread")
    assert is_non_essay_discover_candidate(title="ACX Classifieds")
    assert is_non_essay_discover_candidate(title="Reading List 12/05/2026")
    assert is_non_essay_discover_candidate(title="datasette-llm 0.3a0")

    assert not is_non_essay_discover_candidate(title="The Open-Source AI Revolution")
    assert not is_non_essay_discover_candidate(title="Pulling the Thread on Subsea Cables")
    assert not is_non_essay_discover_candidate(title="A Classified History of Cold War Satellites")
    assert not is_non_essay_discover_candidate(title="The AMA's Role in Modern Medical Licensing")

    # RSS parser strips placeholder '...' description and drops Open Thread 463 while preserving real ACX essay
    src = DiscoverySource(
        name="Astral Codex Ten",
        site_domain="astralcodexten.com",
        feed_url="https://www.astralcodexten.com/feed",
        default_topics=["science", "psychology"],
        language_hint="en",
    )
    acx_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
      <channel><title>Astral Codex Ten</title>
        <item>
          <title>Open Thread 463</title>
          <link>https://www.astralcodexten.com/p/open-thread-463</link>
          <description><![CDATA[...]]></description>
          <content:encoded><![CDATA[<p>This is the weekly visible open thread. Post about anything you want.</p>]]></content:encoded>
        </item>
        <item>
          <title>Testing The Multiple Stage Fallacy</title>
          <link>https://www.astralcodexten.com/p/testing-the-multiple-stage-fallacy</link>
          <description><![CDATA[...]]></description>
          <content:encoded><![CDATA[<p>An empirical investigation into screening error rates across twelve published cohorts.</p>]]></content:encoded>
        </item>
      </channel>
    </rss>"""
    cands = parse_rss_candidates(acx_xml, src, max_items=10)
    assert len(cands) == 1
    assert cands[0].title == "Testing The Multiple Stage Fallacy"
    assert cands[0].summary.startswith("An empirical investigation")

    # Layer 2 parity: Jev v2 questions include content_format + is_standalone_reading and suppress Open Threads
    qs = build_article_intel_questions(evidence_level="excerpt")
    assert "content_format" in qs
    assert "is_standalone_reading" in qs

    open_thread_answers = _article_answers(promo=0.04, seo=0.04, substantive=0.72, depth_score=0.5)
    open_thread_answers["content_format"] = _choice_ans(
        "community_open_thread_or_ama",
        {"community_open_thread_or_ama": 0.95, "standalone_essay_or_report": 0.05},
    )
    open_thread_answers["is_standalone_reading"] = _noul_ans(0.06)
    triage = evaluate_article_triage(open_thread_answers, evidence_level="excerpt")
    assert triage.triage_action == "suppress_from_discover"
    assert any(r.startswith("non_standalone_format:") for r in triage.reasons)


@pytest.mark.django_db
def test_paywall_overlay_removal_restores_active_supply_and_recall_without_waking_inactive_sources(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Issue #341: Django supply pipeline + SQL recall obey the reversible paywall overlay without mutating lifecycle."""
    from apps.discovery import metadata_policy
    from apps.discovery.service import _active_discover_base_qs

    blocked_domain = "django-overlay.fixture.example"
    open_display_domain = "open-display.fixture.example"

    active_matched = DiscoverySource.objects.create(
        name="Overlay Matched Active",
        site_domain=blocked_domain,
        feed_url=f"https://feeds.{blocked_domain}/rss.xml",
        is_active=True,
        is_withdrawn=False,
    )
    active_by_feed = DiscoverySource.objects.create(
        name="Overlay Feed-Hosted Active",
        site_domain=open_display_domain,
        feed_url=f"https://syndication.{blocked_domain}/feed.xml",
        is_active=True,
        is_withdrawn=False,
    )
    manual_paused = DiscoverySource.objects.create(
        name="Overlay Manual Pause",
        site_domain=blocked_domain,
        feed_url=f"https://{blocked_domain}/manual-paused.xml",
        is_active=False,
        is_withdrawn=False,
    )
    historical_0016 = DiscoverySource.objects.create(
        name="Overlay Historical 0016",
        site_domain=blocked_domain,
        feed_url=f"https://{blocked_domain}/historical-0016.xml",
        discovery_method="curated_directory",
        is_active=False,
        is_withdrawn=False,
    )
    withdrawn = DiscoverySource.objects.create(
        name="Overlay Withdrawn",
        site_domain=blocked_domain,
        feed_url=f"https://{blocked_domain}/withdrawn.xml",
        is_active=False,
        is_withdrawn=True,
    )
    conflict_active = DiscoverySource.objects.create(
        name="Overlay Conflict Active",
        site_domain=blocked_domain,
        feed_url=f"https://{blocked_domain}/conflict.xml",
        is_active=True,
        is_withdrawn=False,
    )
    conflict_paused_alias = DiscoverySource.objects.create(
        name="Overlay Conflict Paused Alias",
        site_domain=blocked_domain,
        feed_url=f"https://{blocked_domain}/conflict.xml/",
        is_active=False,
        is_withdrawn=False,
    )
    all_rows = [
        active_matched,
        active_by_feed,
        manual_paused,
        historical_0016,
        withdrawn,
        conflict_active,
        conflict_paused_alias,
    ]
    inactive_snapshot = {
        s.pk: (s.is_active, s.is_withdrawn, s.updated_at, s.last_polled_at)
        for s in (manual_paused, historical_0016, withdrawn, conflict_paused_alias)
    }

    fetched: list[str] = []

    def fake_fetch(url: str, _etag: str | None, _lm: str | None, _timeout: float) -> HttpConditionalResponse:
        fetched.append(url)
        item_host = open_display_domain if url == active_by_feed.feed_url else blocked_domain
        xml = f"""<?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Fixture</title>
          <item>
            <title>Deep Systems Analysis from {item_host}</title>
            <link>https://{item_host}/essays/restored-piece</link>
            <description>Independent long-form analysis on distributed consensus.</description>
          </item>
        </channel></rss>"""
        return HttpConditionalResponse(status_code=200, text=xml)

    # Pre-existing active item from the feed-hosted source to prove SQL recall also checks source__feed_url.
    preexisting_url = f"https://{open_display_domain}/essays/preexisting"
    preexisting_article = CanonicalArticle.objects.create(
        url_hash="h_preexisting_feed_host",
        canonical_url=preexisting_url,
        source_domain=open_display_domain,
        title="Preexisting Feed-Hosted Essay",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    preexisting_item = CatalogItem.objects.create(
        article=preexisting_article,
        source=active_by_feed,
        url_hash="h_preexisting_feed_host",
        canonical_url=preexisting_url,
        title="Preexisting Feed-Hosted Essay",
        source_name=active_by_feed.name,
        source_domain=open_display_domain,
        triage_action=CatalogItem.TriageAction.PASS,
    )

    # Day 1: synthetic domain IN overlay -> zero origin fetches, policy_hold recorded, durable is_active untouched.
    monkeypatch.setattr(metadata_policy, "current_owner_paywall_domains", lambda: frozenset({blocked_domain}))
    ledger_held = run_daily_discover_pipeline(
        run_date="2026-12-14",
        sources=all_rows,
        fetcher=fake_fetch,
        jev_client=JevDecisionClient(api_key=""),
        run_dedup=False,
    )
    assert fetched == []
    assert ledger_held.sources_eligible == 0
    assert ledger_held.items_created == 0
    assert ledger_held.per_source_metrics[active_matched.name] == {
        "status": "policy_hold",
        "disposition": "policy_hold",
    }
    assert ledger_held.per_source_metrics[active_by_feed.name] == {
        "status": "policy_hold",
        "disposition": "policy_hold",
    }
    assert ledger_held.per_source_metrics[manual_paused.name]["disposition"] == "paused"
    assert ledger_held.per_source_metrics[historical_0016.name]["disposition"] == "paused"
    assert ledger_held.per_source_metrics[withdrawn.name]["disposition"] == "withdrawn"
    assert ledger_held.per_source_metrics[conflict_active.name]["disposition"] == "paused"
    assert not _active_discover_base_qs().filter(pk=preexisting_item.pk).exists()
    for src in (active_matched, active_by_feed):
        src.refresh_from_db()
        assert src.is_active is True
        assert src.last_polled_at is None

    # Day 2: synthetic domain REMOVED from overlay, ZERO lifecycle edits -> both active sources restore automatically.
    monkeypatch.setattr(metadata_policy, "current_owner_paywall_domains", lambda: frozenset())
    ledger_restored = run_daily_discover_pipeline(
        run_date="2026-12-15",
        sources=all_rows,
        fetcher=fake_fetch,
        jev_client=JevDecisionClient(api_key=""),
        run_dedup=False,
    )
    assert fetched == [active_matched.feed_url, active_by_feed.feed_url]
    assert ledger_restored.sources_eligible == 2
    assert ledger_restored.sources_synced == 2
    assert ledger_restored.items_created == 2
    assert _active_discover_base_qs().filter(pk=preexisting_item.pk).exists()
    assert set(
        _active_discover_base_qs()
        .filter(source__in=[active_matched, active_by_feed])
        .values_list("canonical_url", flat=True)
    ) == {
        preexisting_url,
        f"https://{blocked_domain}/essays/restored-piece",
        f"https://{open_display_domain}/essays/restored-piece",
    }
    for pk, before in inactive_snapshot.items():
        row = DiscoverySource.objects.get(pk=pk)
        assert (row.is_active, row.is_withdrawn, row.updated_at, row.last_polled_at) == before
    assert ledger_restored.per_source_metrics[manual_paused.name]["disposition"] == "paused"
    assert ledger_restored.per_source_metrics[historical_0016.name]["disposition"] == "paused"
    assert ledger_restored.per_source_metrics[withdrawn.name]["disposition"] == "withdrawn"
    assert ledger_restored.per_source_metrics[conflict_active.name]["disposition"] == "paused"

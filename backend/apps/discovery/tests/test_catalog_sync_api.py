"""Edge -> PostgreSQL Discover catalog sync contract tests."""

from __future__ import annotations

from datetime import UTC, datetime

import pytest
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.discovery.catalog_seed import CURATED_SOURCES_BY_SLUG
from apps.discovery.catalog_sync_api import router as catalog_sync_router
from apps.discovery.management.commands.sync_discovery_supply import seed_curated_sources
from apps.discovery.models import (
    ArticleDecision,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverDailyRunLedger,
    DiscoverySource,
)
from apps.discovery.service import _active_discover_base_qs
from apps.extraction.security import canonicalize_url
from apps.library.api import ArticleSummarySchema
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db


@pytest.fixture
def catalog_sync_client(monkeypatch, db):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-catalog-worker-secret")
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: None)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_catalog_sync_api")
    test_api.add_router("/discover", catalog_sync_router)
    return TestClient(test_api)


def _payload(canonical_url: str, *, cover: str | None = "https://images.example.com/cover.jpg") -> dict:
    return {
        "run_date": "2026-12-10",
        "sync_key": "test-sync",
        "sources": [
            {
                "slug": "bbc-news-top",
                "name": "BBC News",
                "domain": "bbc.com",
                "feed_url": "https://feeds.bbci.co.uk/news/rss.xml",
                "adapter": "rss",
                "source_category": "traditional_media",
                "topics": ["news"],
                "daily_candidate_budget": 20,
            }
        ],
        "items": [
            {
                "canonical_url": canonical_url,
                "title": "A verified public article",
                "summary": "Public metadata summary.",
                "author_name": "BBC Reporter",
                "source_slug": "bbc-news-top",
                "source_name": "bbc.com",
                "source_domain": "bbc.com",
                "cover_image_url": cover,
                "detected_language": "en",
                "topics": ["news"],
                "reading_time_minutes": 6,
                "word_count": 1350,
                "published_at": "2026-12-10T01:00:00Z",
                "discovered_at": "2026-12-10T01:05:00Z",
                "content_kind": "article",
                "external_guid": "bbc:test",
                "metadata_enrichment_state": "succeeded",
                "quality_weight": 0.93,
                "external_bookmarks": 321,
                "jev_assessed": True,
                "jev_intel_version": "article_intel_v2",
                "jev_content_format": "standalone_essay_or_report",
                "jev_standalone_prob": 0.94,
                "jev_timeliness_type": "evergreen_deep",
                "jev_assessed_at": "2026-12-10T01:06:00Z",
                "jev_composite_score": 0.86,
                "jev_triage_action": "pass",
            }
        ],
    }


def _edge_run_payload(
    generated_at: str,
    *,
    item_count: int = 1,
    jev_input_tokens: int = 1200,
    completion_time_source: str | None = "run_completed_at",
    item_identity_fingerprint: str | None = "test-catalog-identity",
) -> dict:
    payload = {
        "generated_at": generated_at,
        "source_count": 7,
        "synced_sources": 6,
        "skipped_inactive_sources": 1,
        "skipped_inactive_source_slugs": ["inactive-source"],
        "failed_sources": 1,
        "failed_source_slugs": ["failed-source"],
        "item_count": item_count,
        "daily_candidate_count": 42,
        "xworkmind_item_count": 2,
        "podcast_item_count": 3,
        "jev_route_mode": "cloudflare_ai_binding",
        "jev_enriched_count": 5,
        "jev_total_assessed_count": 6,
        "jev_batch_request_count": 2,
        "jev_input_tokens": jev_input_tokens,
        "jev_output_tokens": 180,
        "jev_estimated_cost_usd": 0.000012,
        "jev_last_error": None,
        "zero_background_ai": {
            "translation_calls": 0,
            "summary_calls": 0,
            "tts_calls": 0,
            "stt_calls": 0,
            "embedding_calls": 0,
            "google_ranking_calls": 0,
            "paid_search_calls": 0,
            "paid_x_api_calls": 0,
        },
    }
    if completion_time_source is not None:
        payload["completion_time_source"] = completion_time_source
    if item_identity_fingerprint is not None:
        payload["item_identity_fingerprint"] = item_identity_fingerprint
    return payload


def test_catalog_sync_replicates_edge_daily_run_ledger_with_stale_replay_protection(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/run-ledger-sync"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    payload["run"] = _edge_run_payload("2026-12-10T05:00:00Z", item_count=11, jev_input_tokens=1200)

    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content

    ledger = DiscoverDailyRunLedger.objects.get(run_date="2026-12-10")
    assert ledger.status == "completed"
    assert ledger.sources_eligible == 7
    assert ledger.sources_synced == 6
    assert ledger.sources_skipped_inactive == 1
    assert ledger.sources_failed == 1
    assert ledger.raw_candidates == 42
    assert ledger.items_created == 11
    assert ledger.jev_calls == 2
    assert ledger.jev_input_tokens == 1200
    assert ledger.jev_estimated_cost_usd == pytest.approx(0.000012)
    assert ledger.translation_calls == 0
    assert ledger.summary_calls == 0
    assert ledger.tts_calls == 0
    assert ledger.stt_calls == 0
    assert ledger.embedding_calls == 0
    assert ledger.google_ranking_calls == 0
    assert ledger.paid_search_calls == 0
    assert ledger.paid_x_api_calls == 0
    assert ledger.completed_at == datetime(2026, 12, 10, 5, 0, tzinfo=UTC)
    assert ledger.per_source_metrics["edge_snapshot"]["failed_source_slugs"] == ["failed-source"]
    assert ledger.per_source_metrics["edge_snapshot"]["jev_output_tokens"] == 180
    assert ledger.per_source_metrics["metric_semantics"]["items_created"] == (
        "edge_snapshot_items_materialized_not_net_new"
    )

    newer = _payload(url)
    newer["run"] = _edge_run_payload("2026-12-10T06:00:00Z", item_count=13, jev_input_tokens=1600)
    newer_response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=newer)
    assert newer_response.status_code == 200
    ledger.refresh_from_db()
    assert ledger.items_created == 13
    assert ledger.jev_input_tokens == 1600
    assert ledger.completed_at == datetime(2026, 12, 10, 6, 0, tzinfo=UTC)

    stale = _payload(url)
    stale["run"] = _edge_run_payload("2026-12-10T05:00:00Z", item_count=11, jev_input_tokens=1200)
    stale_response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=stale)
    assert stale_response.status_code == 200
    ledger.refresh_from_db()
    assert ledger.items_created == 13
    assert ledger.jev_input_tokens == 1600
    assert ledger.completed_at == datetime(2026, 12, 10, 6, 0, tzinfo=UTC)


def test_catalog_sync_trusted_legacy_completion_time_corrects_mutable_patch_time(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/legacy-run-time-correction"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    legacy_patch = _payload(url)
    legacy_patch["run"] = _edge_run_payload(
        "2026-12-10T06:30:00Z",
        item_count=11,
        jev_input_tokens=1200,
        completion_time_source=None,
    )
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=legacy_patch)
    assert first.status_code == 200, first.content
    ledger = DiscoverDailyRunLedger.objects.get(run_date="2026-12-10")
    assert ledger.completed_at == datetime(2026, 12, 10, 6, 30, tzinfo=UTC)

    correction = _payload(url)
    correction["run"] = _edge_run_payload(
        "2026-12-10T05:00:00Z",
        item_count=11,
        jev_input_tokens=1200,
        completion_time_source="daily_run_marker",
    )
    corrected = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=correction)
    assert corrected.status_code == 200, corrected.content
    ledger.refresh_from_db()
    assert ledger.completed_at == datetime(2026, 12, 10, 5, 0, tzinfo=UTC)
    assert ledger.per_source_metrics["edge_snapshot"]["completion_time_source"] == "daily_run_marker"

    mutable_replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=legacy_patch)
    assert mutable_replay.status_code == 200, mutable_replay.content
    ledger.refresh_from_db()
    assert ledger.completed_at == datetime(2026, 12, 10, 5, 0, tzinfo=UTC), (
        "mutable legacy serving timestamps must not overwrite a trusted collection completion timestamp"
    )


def test_catalog_sync_older_trusted_run_cannot_erase_newer_different_projection(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/projection-ordering"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    newer_untagged = _payload(url)
    newer_untagged["run"] = _edge_run_payload(
        "2026-12-10T06:30:00Z",
        item_count=13,
        jev_input_tokens=1600,
        completion_time_source=None,
        item_identity_fingerprint="newer-unpublished-projection",
    )
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=newer_untagged)
    assert first.status_code == 200, first.content
    ledger = DiscoverDailyRunLedger.objects.get(run_date="2026-12-10")
    assert ledger.completed_at == datetime(2026, 12, 10, 6, 30, tzinfo=UTC)
    assert ledger.items_created == 13

    older_trusted = _payload(url)
    older_trusted["run"] = _edge_run_payload(
        "2026-12-10T05:00:00Z",
        item_count=11,
        jev_input_tokens=1200,
        completion_time_source="daily_run_marker",
        item_identity_fingerprint="older-serving-projection",
    )
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=older_trusted)
    assert replay.status_code == 200, replay.content
    ledger.refresh_from_db()
    assert ledger.completed_at == datetime(2026, 12, 10, 6, 30, tzinfo=UTC)
    assert ledger.items_created == 13
    assert ledger.jev_input_tokens == 1600



def _complete_jev_answers() -> dict:
    return {
        "content_format": {
            "type": "choice",
            "choice": "standalone_essay_or_report",
            "confidence": 0.91,
            "probabilities": {"standalone_essay_or_report": 0.91, "link_roundup_or_stub": 0.09},
        },
        "is_standalone_reading": {"type": "noul", "noul": 0.94},
        "is_promotional_dominant": {"type": "noul", "noul": 0.03},
        "is_seo_filler_or_repetitive": {"type": "noul", "noul": 0.04},
        "has_substantive_information": {"type": "noul", "noul": 0.93},
        "fits_canonical_topic": {"type": "noul", "noul": 0.89},
        "primary_topic": {
            "type": "choice",
            "choice": "science",
            "confidence": 0.82,
            "probabilities": {"science": 0.82, "technology": 0.18},
        },
        "timeliness_type": {
            "type": "choice",
            "choice": "evergreen_deep",
            "confidence": 0.88,
            "probabilities": {"evergreen_deep": 0.88, "timely_discussion": 0.12},
        },
        "substantive_depth_score": {
            "type": "score",
            "score": 2.6,
            "confidence": 0.84,
            "probabilities": {"0": 0.01, "1": 0.08, "2": 0.55, "3": 0.36},
        },
    }


def test_catalog_sync_persists_complete_edge_jev_article_decision_idempotently(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/jev-decision-replication"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    item = payload["items"][0]
    item["summary"] = "A long enough public metadata summary with concrete substantive context."
    answers = _complete_jev_answers()
    item.update(
        {
            "jev_evidence_level": "excerpt",
            "jev_evidence_hash": "b" * 64,
            "jev_answers": answers,
            "jev_primary_topic": "science",
            "jev_secondary_topics": ["technology"],
            "jev_input_tokens": 1512,
            "jev_output_tokens": 0,
            "jev_estimated_cost_usd": 0.0000635,
            "jev_request_correlation_id": "edge-batch-correlation-1",
            "jev_model_id": "jev-1.14.0",
        }
    )

    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content
    second = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert second.status_code == 200, second.content

    catalog_item = CatalogItem.objects.get(canonical_url=url)
    decisions = ArticleDecision.objects.filter(catalog_item=catalog_item)
    assert decisions.count() == 1
    decision = decisions.get()
    assert decision.question_set_version == "article_intel_v2"
    assert decision.evidence_level == ArticleDecision.EvidenceLevel.EXCERPT
    assert decision.answers_json == answers
    assert decision.content_hash == catalog_item.content_hash
    assert decision.evidence_hash == "b" * 64
    assert decision.composite_score == pytest.approx(0.86)
    assert decision.triage_action == CatalogItem.TriageAction.PASS
    assert decision.primary_topic == "science"
    assert decision.secondary_topics == ["technology"]
    assert decision.content_type == "standalone_essay_or_report"
    assert decision.timeliness_type == "evergreen_deep"
    assert decision.input_tokens == 1512
    assert decision.output_tokens == 0
    assert decision.estimated_cost_usd == pytest.approx(0.0000635)
    assert decision.request_correlation_id == "edge-batch-correlation-1"
    assert decision.model_id == "jev-1.14.0"
    assert decision.status == ArticleDecision.DecisionStatus.COMPLETED



def test_catalog_sync_edge_jev_decision_replay_never_overwrites_manual_review(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/jev-decision-manual-review"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    item = payload["items"][0]
    item.update(
        {
            "jev_evidence_hash": "c" * 64,
            "jev_answers": _complete_jev_answers(),
            "jev_request_correlation_id": "edge-batch-correlation-manual",
        }
    )
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content
    decision = ArticleDecision.objects.get(catalog_item__canonical_url=url)
    incomplete_manual = _complete_jev_answers()
    incomplete_manual.pop("timeliness_type")
    decision.answers_json = incomplete_manual
    decision.manually_overridden = True
    decision.save(update_fields=["answers_json", "manually_overridden"])

    payload["items"][0]["jev_answers"] = _complete_jev_answers()
    payload["items"][0]["jev_answers"]["is_standalone_reading"]["noul"] = 0.01
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert replay.status_code == 200, replay.content
    decision.refresh_from_db()
    assert decision.answers_json["is_standalone_reading"]["noul"] == 0.94
    assert "timeliness_type" not in decision.answers_json
    assert decision.manually_overridden is True


def test_catalog_sync_rejects_incomplete_edge_jev_answer_envelopes(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/jev-decision-incomplete"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    incomplete = _complete_jev_answers()
    incomplete.pop("timeliness_type")
    payload["items"][0].update(
        {
            "jev_evidence_hash": "d" * 64,
            "jev_answers": incomplete,
            "jev_request_correlation_id": "edge-batch-correlation-incomplete",
        }
    )

    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert response.status_code == 200, response.content
    assert ArticleDecision.objects.filter(catalog_item__canonical_url=url).count() == 0


def test_catalog_sync_repairs_incomplete_decision_with_complete_same_evidence_replay(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/jev-decision-repair"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    complete = _complete_jev_answers()
    payload["items"][0].update(
        {
            "jev_evidence_hash": "e" * 64,
            "jev_answers": complete,
            "jev_request_correlation_id": "edge-batch-correlation-repair",
        }
    )
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content
    decision = ArticleDecision.objects.get(catalog_item__canonical_url=url)
    incomplete = dict(complete)
    incomplete.pop("timeliness_type")
    decision.answers_json = incomplete
    decision.save(update_fields=["answers_json"])

    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert replay.status_code == 200, replay.content
    decision.refresh_from_db()
    assert decision.answers_json == complete
    assert decision.request_correlation_id == "edge-batch-correlation-repair"


def test_catalog_sync_requires_worker_secret_and_enforces_batch_bound(catalog_sync_client, monkeypatch):
    unauthenticated = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        json=_payload("https://www.bbc.com/news/articles/sync-test"),
    )
    assert unauthenticated.status_code == 401

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: object())
    ordinary_clerk_user = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        headers={"Authorization": "Bearer ordinary-user-token"},
        json=_payload("https://www.bbc.com/news/articles/sync-test"),
    )
    assert ordinary_clerk_user.status_code == 401, "ordinary Clerk users must not write the shared catalog"

    user_proxied_worker_secret = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        headers={
            "X-Worker-Secret": "test-worker-secret",
            "X-ReaderPod-Api-User-Id": "user_pat_holder",
        },
        json=_payload("https://www.bbc.com/news/articles/sync-test"),
    )
    assert user_proxied_worker_secret.status_code == 401, (
        "the gateway's personal-token forwarding shape must not gain service-only catalog write authority"
    )

    too_large = _payload("https://www.bbc.com/news/articles/sync-test")
    too_large["items"] = too_large["items"] * 101
    response = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
        json=too_large,
    )
    assert response.status_code == 400
    assert response.json()["code"] == "batch_too_large"


def test_catalog_sync_preserves_source_lifecycle_and_exposes_it_to_edge(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/sync-test"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=_payload(url))
    assert response.status_code == 200
    source = DiscoverySource.objects.get(feed_url="https://feeds.bbci.co.uk/news/rss.xml")
    source.is_active = False
    source.is_withdrawn = True
    source.save(update_fields=["is_active", "is_withdrawn", "updated_at"])

    repeat = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=_payload(url))
    assert repeat.status_code == 200
    source.refresh_from_db()
    assert source.is_active is False
    assert source.is_withdrawn is True

    states = catalog_sync_client.get("/discover/catalog/source-states", headers=headers)
    assert states.status_code == 200
    rows = states.json()["sources"]
    row = next(row for row in rows if row["feed_url"] == source.feed_url)
    assert row == {"feed_url": source.feed_url, "is_active": False, "is_withdrawn": True}


def test_catalog_source_directory_projects_postgres_sources_with_author_metadata(catalog_sync_client):
    source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.SUBSTACK,
        name="Example Newsletter",
        feed_url="https://newsletter.example.com/feed",
        site_domain="newsletter.example.com",
        default_topics=["technology"],
        daily_candidate_budget=12,
        is_active=False,
        is_withdrawn=True,
    )
    AuthorProfile.objects.create(
        display_name="Example Writer",
        normalized_name="example writer",
        primary_domain="newsletter.example.com",
        feed_url="https://newsletter.example.com/feed",
    )

    response = catalog_sync_client.get(
        "/discover/catalog/source-directory",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
    )

    assert response.status_code == 200
    row = next(row for row in response.json()["sources"] if row["feed_url"] == source.feed_url)
    assert row["domain"] == "newsletter.example.com"
    assert row["default_author"] == "Example Writer"
    assert row["kind"] == "newsletter"
    assert row["source_category"] == "substack"
    assert row["topics"] == ["technology"]
    assert row["daily_candidate_budget"] == 12
    assert row["is_active"] is False
    assert row["is_withdrawn"] is True


def test_catalog_source_directory_recognizes_custom_substack_without_an_alias_feed(catalog_sync_client):
    profile = AuthorProfile.objects.create(
        display_name="Research Writer", normalized_name="research writer", primary_domain="essays.example"
    )
    AuthorIdentity.objects.create(author=profile, platform="substack", domain="www.essays.example")
    source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS, name="Research",
        site_domain="essays.example", feed_url="https://essays.example/feed",
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
    )
    r = catalog_sync_client.get(
        "/discover/catalog/source-directory", headers={"X-Worker-Secret": "test-catalog-worker-secret"}
    )
    assert r.status_code == 200
    assert r.json()["sources"][0]["source_category"] == "substack"
    source.refresh_from_db()
    assert source.source_category == "independent_blog"


def test_catalog_source_directory_does_not_invent_publisher_default_bylines(catalog_sync_client):
    source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
        name="WIRED",
        feed_url="https://www.wired.com/feed/rss",
        site_domain="wired.com",
    )
    AuthorProfile.objects.create(
        display_name="First Writer",
        normalized_name="first writer",
        primary_domain="wired.com",
    )

    response = catalog_sync_client.get(
        "/discover/catalog/source-directory",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
    )

    assert response.status_code == 200
    row = next(row for row in response.json()["sources"] if row["feed_url"] == source.feed_url)
    assert row["default_author"] is None
    assert row["kind"] == "publisher"


def test_catalog_source_directory_reseeded_publication_does_not_restore_legacy_default_byline(catalog_sync_client):
    roots = CURATED_SOURCES_BY_SLUG["rootsofprogress"]
    author = AuthorProfile.objects.create(
        display_name="Jason Crawford",
        normalized_name="jason crawford",
        primary_domain="rootsofprogress.org",
        feed_url=roots.feed_url,
    )
    AuthorIdentity.objects.create(
        author=author,
        domain="rootsofprogress.org",
        platform="web",
        profile_url="https://rootsofprogress.org/",
        feed_url=roots.feed_url,
    )

    seed_curated_sources([roots])

    response = catalog_sync_client.get(
        "/discover/catalog/source-directory",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
    )

    assert response.status_code == 200
    row = next(row for row in response.json()["sources"] if row["feed_url"] == roots.feed_url)
    assert row["default_author"] is None
    assert row["kind"] == "publisher"
    assert row["source_category"] == "independent_blog"


def test_both_media_projections_exclude_provenance_and_keep_paused_sources(catalog_sync_client):
    from apps.discovery.models import AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD

    def register(key, **attrs):
        return DiscoverySource.objects.create(
            name=key, feed_url=f"https://journal.example/{key}", site_domain="journal.example", **attrs
        )

    editorial = register("editorial", source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED)
    bibliography = register("writer", discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD)
    live = register("feed")
    paused = register("paused", is_active=False)
    removed = register("removed", is_active=False, is_withdrawn=True)
    for route in ("source-directory", "source-states"):
        response = catalog_sync_client.get(
            "/discover/catalog/" + route,
            headers={"X-Worker-Secret": "test-catalog-worker-secret"},
        )
        assert response.status_code == 200
        states = {r["feed_url"]: (r["is_active"], r["is_withdrawn"]) for r in response.json()["sources"]}
        assert editorial.feed_url not in states and bibliography.feed_url not in states
        assert states[live.feed_url] == (True, False)
        assert states[paused.feed_url] == (False, False)
        assert states[removed.feed_url] == (False, True)
    assert DiscoverySource.objects.filter(pk__in=[editorial.pk, bibliography.pk], is_active=True).count() == 2


def test_catalog_source_directory_preserves_hn_algolia_adapter_and_hides_urn_feeds(catalog_sync_client):
    DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.HN_API,
        source_category=DiscoverySource.SourceCategory.TECH_COMMUNITY,
        name="Hacker News Historical Best",
        feed_url="https://hn.algolia.com/api/v1/search?tags=story&hitsPerPage=25",
        site_domain="news.ycombinator.com",
    )
    DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        name="Author Bibliography Provenance",
        feed_url="urn:readerpod:author-bibliography:example",
        site_domain="example.com",
    )

    response = catalog_sync_client.get(
        "/discover/catalog/source-directory",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
    )

    assert response.status_code == 200
    rows = response.json()["sources"]
    hn = next(row for row in rows if row["name"] == "Hacker News Historical Best")
    assert hn["adapter"] == "hn_algolia"
    assert all(not row["feed_url"].startswith("urn:") for row in rows)

    states = catalog_sync_client.get(
        "/discover/catalog/source-states",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
    )
    assert states.status_code == 200
    assert all(not row["feed_url"].startswith("urn:") for row in states.json()["sources"])


def test_catalog_sync_does_not_overwrite_operator_curated_source_metadata(catalog_sync_client):
    source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        name="Operator Curated Name",
        feed_url="https://feeds.bbci.co.uk/news/rss.xml",
        site_domain="bbc.com",
        default_topics=["operator"],
        discovery_method="curated_directory",
        daily_candidate_budget=7,
    )

    response = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
        json=_payload("https://www.bbc.com/news/articles/sync-test"),
    )

    assert response.status_code == 200
    source.refresh_from_db()
    assert source.name == "Operator Curated Name"
    assert source.source_category == DiscoverySource.SourceCategory.INDEPENDENT_BLOG
    assert source.default_topics == ["operator"]
    assert source.daily_candidate_budget == 7
    assert source.discovery_method == "curated_directory"
    assert source.feed_verified_at is not None


def test_catalog_sync_is_idempotent_updates_metadata_and_retains_history(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/sync-test"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=_payload(url))
    assert first.status_code == 200, first.content
    assert first.json()["items_upserted"] == 1

    item = CatalogItem.objects.get(canonical_url=url)
    assert item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert item.rights_basis == "edge_discover_metadata_only"
    assert item.source is not None
    assert item.source.name == "BBC News"
    assert item.source.source_category == DiscoverySource.SourceCategory.TRADITIONAL_MEDIA
    assert item.source.discovery_method == "edge_discover_v2"
    assert item.cover_image_url == "https://images.example.com/cover.jpg"
    assert item.published_at == datetime(2026, 12, 10, 1, 0, tzinfo=UTC)
    assert item.quality_score == pytest.approx(0.86)
    assert item.quality_score_source == "edge_jev_article_intel_v2"
    assert item.triage_action == CatalogItem.TriageAction.PASS
    assert item.ranking_features["timeliness_type"] == "evergreen_deep"
    assert item.ranking_features["jev_assessed_at"] == "2026-12-10T01:06:00+00:00"
    assert item.ranking_features["source_prior"] == pytest.approx(0.93)
    assert item.ranking_features["external_bookmarks"] == 321
    assert item.ranking_features["jev_composite_score"] == pytest.approx(0.86)

    changed = _payload(url, cover="https://images.example.com/completed-cover.jpg")
    changed["items"][0]["title"] = "A verified public article with completed metadata"
    changed["items"][0]["metadata_enrichment_state"] = "succeeded"
    second = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=changed)
    assert second.status_code == 200
    assert CatalogItem.objects.filter(canonical_url=url).count() == 1
    item.refresh_from_db()
    assert item.title == "A verified public article with completed metadata"
    assert item.cover_image_url == "https://images.example.com/completed-cover.jpg"

    regressed = _payload(url, cover=None)
    regressed["items"][0]["summary"] = ""
    regressed["items"][0]["metadata_enrichment_state"] = "queued"
    regressed_response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=regressed)
    assert regressed_response.status_code == 200
    item.refresh_from_db()
    assert item.cover_image_url == "https://images.example.com/completed-cover.jpg"
    assert item.summary == "Public metadata summary."
    assert item.published_at == datetime(2026, 12, 10, 1, 0, tzinfo=UTC), (
        "sparse curator syncs must not erase a previously verified publisher date"
    )
    assert item in list(_active_discover_base_qs()), "metadata_only public catalog items must remain SQL-recallable"

    item.is_dead_link = True
    item.rights_state = CatalogItem.RightsState.WITHDRAWN
    item.save(update_fields=["is_dead_link", "rights_state"])
    withdrawn_response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=regressed)
    assert withdrawn_response.status_code == 200
    item.refresh_from_db()
    assert item.is_dead_link is True
    assert item.rights_state == CatalogItem.RightsState.WITHDRAWN

    empty_next_day = {
        **_payload("https://www.bbc.com/news/articles/other"),
        "run_date": "2026-12-11",
        "items": [],
    }
    third = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=empty_next_day)
    assert third.status_code == 200
    assert CatalogItem.objects.filter(canonical_url=url).exists(), (
        "A successful later refresh must not delete still-valid historical PostgreSQL catalog rows"
    )


def test_catalog_sync_older_projection_replay_does_not_overwrite_newer_same_day_refresh(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/projection-ordering"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    newer = _payload(url)
    newer["projection_version"] = "2026-12-10T05:10:00Z"
    newer["items"][0]["title"] = "Corrected same-day title"
    newer["items"][0]["quality_weight"] = 0.91
    newer["items"][0]["external_bookmarks"] = 1000
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=newer)
    assert first.status_code == 200, first.content
    item = CatalogItem.objects.get(canonical_url=url)
    assert item.title == "Corrected same-day title"
    assert item.ranking_features["edge_projection_version"] == "2026-12-10T05:10:00+00:00"

    older = _payload(url)
    older["projection_version"] = "2026-12-10T05:00:00Z"
    older["items"][0]["title"] = "Outdated pre-refresh title"
    older["items"][0]["quality_weight"] = 0.01
    older["items"][0]["external_bookmarks"] = 1
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=older)
    assert replay.status_code == 200, replay.content

    item.refresh_from_db()
    assert item.title == "Corrected same-day title"
    assert item.ranking_features["edge_projection_version"] == "2026-12-10T05:10:00+00:00"
    assert item.ranking_features["edge_stale_projection_replay_skipped"] is True
    assert item.ranking_features["source_prior"] == pytest.approx(0.91)
    assert item.ranking_features["external_bookmarks"] == 1000


@pytest.mark.parametrize("summary", ["", "A" * 420])
def test_scored_feed_owns_its_evidence_across_delayed_metadata_and_renewal(catalog_sync_client, summary):
    url = "https://www.bbc.com/news/articles/scored-metadata"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    def submit(payload):
        r = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
        assert r.status_code == 200, r.content
        return CatalogItem.objects.get(canonical_url=url)

    fresh = _payload(url)
    fresh["projection_version"] = "2026-12-10T05:10:00Z"
    fresh["items"][0].update(
        title="Verified feed title", summary=summary, jev_intel_version="article_intel_v3",
        jev_evidence_hash="a" * 64, metadata_enrichment_state="queued",
    )
    item = submit(fresh)
    assert item.summary == summary
    for stamp in ["05:00", "05:20"]:
        late = _payload(url, cover="https://images.example.com/updated.jpg")
        late.update(sync_key="metadata:late", projection_version=f"2026-12-10T{stamp}:00Z")
        late["items"][0].update(
            title="Incorrect social page title", summary="Incorrect description",
            jev_intel_version="article_intel_v3", jev_evidence_hash="a" * 64,
            metadata_completed_at="2026-12-10T05:11:00Z", metadata_enriched_at="2026-12-10T05:11:00Z",
        )
        item = submit(late)
        assert item.title == "Verified feed title"
        assert item.summary == summary
        assert item.cover_image_url == "https://images.example.com/updated.jpg"

    late["items"][0].update(jev_evidence_hash="c" * 64, jev_composite_score=0.23)
    item = submit(late)
    assert item.ranking_features["edge_jev_evidence_hash"] == "a" * 64
    assert item.ranking_features["jev_composite_score"] == 0.86

    fresh.update(sync_key="full:2026-12-11", projection_version="2026-12-11T05:00:00Z")
    fresh["items"][0].update(
        title="New edition", summary="", jev_evidence_hash="b" * 64, jev_assessed_at="2026-12-11T05:00:00Z",
    )
    item = submit(fresh)
    assert item.title == "New edition" and item.summary == ""
    assert item.cover_image_url == "https://images.example.com/updated.jpg"


def test_catalog_sync_newer_completed_metadata_wins_across_older_batch_projection(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/enrichment-race-ordering"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    refresh = _payload(url)
    refresh["projection_version"] = "2026-12-10T05:10:00Z"
    refresh["items"][0]["title"] = "Sparse refresh title"
    refresh["items"][0]["metadata_enrichment_state"] = "queued"
    refresh["items"][0]["topics"] = ["fresh-feed-topic"]
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=refresh)
    assert first.status_code == 200, first.content

    completed = _payload(url)
    completed["projection_version"] = "2026-12-10T05:00:00Z"
    completed["items"][0]["title"] = "Completed origin metadata title"
    completed["items"][0]["metadata_enrichment_state"] = "succeeded"
    completed["items"][0]["metadata_enriched_at"] = "2026-12-10T05:09:30Z"
    completed["items"][0]["topics"] = ["stale-feed-topic"]
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=completed)
    assert replay.status_code == 200, replay.content

    item = CatalogItem.objects.get(canonical_url=url)
    assert item.title == "Completed origin metadata title"
    assert item.ranking_features["edge_projection_version"] == "2026-12-10T05:10:00+00:00"
    assert item.ranking_features["edge_metadata_enriched_at"] == "2026-12-10T05:09:30+00:00"
    assert item.topics == ["fresh-feed-topic"]


def test_catalog_sync_failed_enrichment_attempt_does_not_override_feed_title(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/failed-enrichment-ordering"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    refresh = _payload(url)
    refresh["projection_version"] = "2026-12-10T05:10:00Z"
    refresh["items"][0]["title"] = "Corrected feed title"
    refresh["items"][0]["metadata_enrichment_state"] = "queued"
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=refresh)
    assert first.status_code == 200, first.content

    failed = _payload(url)
    failed["projection_version"] = "2026-12-10T05:00:00Z"
    failed["items"][0]["title"] = "Outdated pre-refresh title"
    failed["items"][0]["metadata_enrichment_state"] = "retryable_failed"
    failed["items"][0]["metadata_enriched_at"] = "2026-12-10T05:09:30Z"
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=failed)
    assert replay.status_code == 200, replay.content

    item = CatalogItem.objects.get(canonical_url=url)
    assert item.title == "Corrected feed title"


def test_catalog_sync_real_byline_replaces_publisher_placeholder_and_placeholder_replay_is_ignored(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/byline-correction"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    placeholder = _payload(url)
    placeholder["items"][0]["author_name"] = "BBC News"
    placeholder["items"][0]["source_name"] = "BBC News"
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=placeholder)
    assert first.status_code == 200, first.content
    item = CatalogItem.objects.get(canonical_url=url)
    assert item.authors == [{"name": "BBC News", "slug": "bbc-news"}]

    corrected = _payload(url)
    corrected["items"][0]["author_name"] = "Real Byline"
    corrected["items"][0]["source_name"] = "BBC News"
    second = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=corrected)
    assert second.status_code == 200, second.content
    item.refresh_from_db()
    assert item.authors == [{"name": "Real Byline", "slug": "real-byline"}]

    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=placeholder)
    assert replay.status_code == 200, replay.content
    item.refresh_from_db()
    assert item.authors == [{"name": "Real Byline", "slug": "real-byline"}]


def test_catalog_sync_preserves_podcast_artist_when_it_matches_source_name(catalog_sync_client):
    url = "https://podcasts.apple.com/us/podcast/example-episode/id123"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    artist_payload = _payload(url)
    artist_payload["sources"][0]["adapter"] = "apple_podcasts_episodes"
    artist_payload["sources"][0]["source_category"] = "podcast_episodes"
    artist_payload["items"][0]["author_name"] = "Actual Artist"
    artist_payload["items"][0]["source_name"] = "Actual Artist"
    artist_payload["items"][0]["source_domain"] = "podcasts.apple.com"
    artist_payload["items"][0]["content_kind"] = "podcast_episode"
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=artist_payload)
    assert first.status_code == 200, first.content
    assert CatalogItem.objects.get(canonical_url=url).authors == [
        {"name": "Actual Artist", "slug": "actual-artist"}
    ]

    guest_payload = _payload(url)
    guest_payload["sources"][0]["adapter"] = "apple_podcasts_episodes"
    guest_payload["sources"][0]["source_category"] = "podcast_episodes"
    guest_payload["items"][0]["author_name"] = "Guest Host"
    guest_payload["items"][0]["source_name"] = "Actual Artist"
    guest_payload["items"][0]["source_domain"] = "podcasts.apple.com"
    guest_payload["items"][0]["content_kind"] = "podcast_episode"
    second = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=guest_payload)
    assert second.status_code == 200, second.content

    assert CatalogItem.objects.get(canonical_url=url).authors == [
        {"name": "Actual Artist", "slug": "actual-artist"},
        {"name": "Guest Host", "slug": "guest-host"},
    ]


def test_catalog_sync_replay_preserves_merged_coauthors(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/sync-coauthors"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content

    item = CatalogItem.objects.get(canonical_url=url)
    item.authors = [
        {"name": "BBC Reporter", "slug": "bbc-reporter"},
        {"name": "Shared Writer", "slug": "shared-writer"},
    ]
    item.save(update_fields=["authors"])

    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert replay.status_code == 200, replay.content
    item.refresh_from_db()
    assert item.authors == [
        {"name": "BBC Reporter", "slug": "bbc-reporter"},
        {"name": "Shared Writer", "slug": "shared-writer"},
    ]


def test_catalog_sync_replay_canonicalizes_legacy_unicode_author_slugs(catalog_sync_client):
    url = "https://cn-essays.example/posts/unicode-author"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    payload["items"][0]["author_name"] = "王芳"
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content

    item = CatalogItem.objects.get(canonical_url=url)
    item.authors = [{"name": "王芳", "slug": "unknown"}]
    item.save(update_fields=["authors"])

    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert replay.status_code == 200, replay.content
    item.refresh_from_db()
    assert item.authors == [{"name": "王芳", "slug": "王芳"}]


def test_catalog_sync_stale_replay_does_not_overwrite_newer_enriched_metadata(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/stale-replay-test"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    sparse = _payload(url)
    sparse["items"][0]["title"] = "Sparse feed title"
    sparse["items"][0]["author_name"] = ""
    sparse["items"][0]["metadata_enrichment_state"] = "queued"
    sparse["items"][0]["metadata_enriched_at"] = "2026-12-10T01:10:00Z"
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=sparse)
    assert first.status_code == 200, first.content

    enriched = _payload(url, cover="https://images.example.com/enriched-cover.jpg")
    enriched["items"][0]["title"] = "Recovered original article title"
    enriched["items"][0]["author_name"] = "Real Byline"
    enriched["items"][0]["metadata_enrichment_state"] = "succeeded"
    enriched["items"][0]["metadata_enriched_at"] = "2026-12-10T01:20:00Z"
    second = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=enriched)
    assert second.status_code == 200, second.content

    stale = sparse
    stale["sync_key"] = "full:2026-12-10"
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=stale)
    assert replay.status_code == 200, replay.content

    item = CatalogItem.objects.get(canonical_url=url)
    assert item.title == "Recovered original article title"
    assert item.cover_image_url == "https://images.example.com/enriched-cover.jpg"
    assert item.authors == [{"name": "Real Byline", "slug": "real-byline"}]
    assert item.ranking_features["edge_metadata_enriched_at"] == "2026-12-10T01:20:00+00:00"
    assert item.ranking_features["edge_stale_metadata_replay_skipped"] is True




def test_catalog_sync_recovers_fetch_failed_article_as_metadata_only(catalog_sync_client):
    url = "https://simonwillison.net/2026/Dec/10/donate"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    canonical_url, url_hash = canonicalize_url(url)
    CanonicalArticle.objects.create(
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="simonwillison.net",
        title=canonical_url,
        access_state=CanonicalArticle.AccessState.FETCH_FAILED,
    )
    payload = _payload(url)
    payload["items"][0]["title"] = "PSF Fundraiser campaign for 2026"
    payload["items"][0]["author_name"] = "Simon Willison"

    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)

    assert response.status_code == 200, response.content
    assert response.json()["skipped_items"] == 0
    article = CanonicalArticle.objects.get(url_hash=url_hash, visibility_zone="public")
    assert article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    assert article.title == "PSF Fundraiser campaign for 2026"
    assert CatalogItem.objects.get(url_hash=url_hash).title == "PSF Fundraiser campaign for 2026"


def test_catalog_sync_cover_blocked_metadata_completion_wins_across_older_projection(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/cover-blocked-completion"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}

    fresh_sparse = _payload(url)
    fresh_sparse["projection_version"] = "2026-12-10T02:00:00Z"
    fresh_sparse["items"][0].update(
        {
            "title": "Fresh sparse feed title",
            "topics": ["fresh-feed-topic"],
            "metadata_enrichment_state": "queued",
            "metadata_enriched_at": "2026-12-10T02:00:00Z",
        }
    )
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=fresh_sparse)
    assert first.status_code == 200, first.content

    older_completed = _payload(url)
    older_completed["projection_version"] = "2026-12-10T01:00:00Z"
    older_completed["items"][0].update(
        {
            "title": "Recovered article title despite blocked cover",
            "topics": ["old-feed-topic"],
            "metadata_enrichment_state": "access_restricted",
            "metadata_enriched_at": "2026-12-10T02:05:00Z",
            "metadata_completed_at": "2026-12-10T02:05:00Z",
            "metadata_failure_reason": "cover_http_403",
        }
    )
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=older_completed)

    assert replay.status_code == 200, replay.content
    item = CatalogItem.objects.get(canonical_url=url)
    assert item.title == "Recovered article title despite blocked cover"
    assert item.topics == ["fresh-feed-topic"]
    assert item.ranking_features["edge_metadata_completed_at"] == "2026-12-10T02:05:00+00:00"

def test_catalog_sync_replicates_jev_suppression_for_sql_recall(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/suppressed-sync-test"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    payload["items"][0].update(
        {
            "jev_timeliness_type": "breaking_news",
            "jev_composite_score": 0.18,
            "jev_triage_action": "suppress_from_discover",
        }
    )

    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)

    assert response.status_code == 200, response.content
    item = CatalogItem.objects.get(canonical_url=url)
    assert item.triage_action == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
    assert item.quality_score == pytest.approx(0.18)
    assert item.ranking_features["timeliness_type"] == "breaking_news"
    assert item not in list(_active_discover_base_qs())


def test_catalog_sync_does_not_reactivate_manual_suppression_from_jev_replay(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/manual-suppression-replay"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert first.status_code == 200, first.content

    item = CatalogItem.objects.get(canonical_url=url)
    item.triage_action = CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
    item.save(update_fields=["triage_action"])

    replayed_pass = _payload(url)
    replayed_pass["sync_key"] = "full:2026-12-10:chunk:1-replay"
    replayed_pass["items"][0]["jev_assessed_at"] = "2026-12-10T01:07:00Z"
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=replayed_pass)

    assert replay.status_code == 200, replay.content
    item.refresh_from_db()
    assert item.triage_action == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
    assert item not in list(_active_discover_base_qs())
    assert item.ranking_features["jev_triage_action"] == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
    assert item.ranking_features["jev_replication_reactivation_blocked"] == "pass"


def test_catalog_sync_stale_jev_replay_does_not_overwrite_newer_assessment(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/stale-jev-replay"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    newer_suppressed = _payload(url)
    newer_suppressed["items"][0].update(
        {
            "jev_assessed_at": "2026-12-10T02:00:00Z",
            "jev_composite_score": 0.16,
            "jev_triage_action": "suppress_from_discover",
        }
    )
    first = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=newer_suppressed)
    assert first.status_code == 200, first.content

    stale_pass = _payload(url)
    stale_pass["sync_key"] = "full:2026-12-10:chunk:0-stale"
    stale_pass["items"][0].update(
        {
            "jev_assessed_at": "2026-12-10T01:00:00Z",
            "jev_composite_score": 0.91,
            "jev_triage_action": "pass",
        }
    )
    replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=stale_pass)

    assert replay.status_code == 200, replay.content
    item = CatalogItem.objects.get(canonical_url=url)
    assert item.triage_action == CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
    assert item.quality_score == pytest.approx(0.16)
    assert item.ranking_features["jev_assessed_at"] == "2026-12-10T02:00:00+00:00"
    assert item.ranking_features["edge_stale_jev_replay_skipped"] is True
    assert item not in list(_active_discover_base_qs())


def test_library_article_summary_schema_accepts_metadata_only_state():
    from uuid import uuid4

    summary = ArticleSummarySchema(
        id=uuid4(),
        source_type="web",
        canonical_url="https://www.bbc.com/news/articles/sync-test",
        source_domain="bbc.com",
        title="A verified public article",
        authors=["BBC Reporter"],
        detected_language="en",
        access_state="metadata_only",
        word_count=1200,
        content_version=1,
    )
    assert summary.access_state == "metadata_only"


def test_openapi_schema_exposes_catalog_sync_route():
    from readerpod.api import api

    schema = api.get_openapi_schema()
    assert "/v1/discover/catalog/upsert-batch" in (schema.get("paths") or {})


def test_free_refresh_only_fills_empty_topics_and_preserves_existing_metadata(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/free-refresh"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    path = "/discover/catalog/upsert-batch"
    payload = _payload(url, cover=None)
    payload["sync_key"] = "free-refresh:first"
    payload["items"][0].update(summary="", topics=[], jev_assessed=False)
    assert catalog_sync_client.post(path, headers=headers, json=payload).json()["items_upserted"] == 1
    item = CatalogItem.objects.get()
    assert item.title == payload["items"][0]["title"]
    assert item.ranking_features["edge_sync_key"] == "free-refresh:first"
    original = CatalogItem.objects.values().get()
    article = CanonicalArticle.objects.values().get()
    source = DiscoverySource.objects.values().get()

    replay = _payload(url + "?utm_source=newsletter")
    replay["sync_key"] = "free-refresh:retry"
    replay["items"][0].update(title="Replacement", author_name="Different Author", topics=["science"])
    replay["sources"][0]["name"] = "Changed"
    replay["run"] = _edge_run_payload("2026-12-10T05:00:00Z")
    for topics in (["science"], ["sports"]):
        replay["items"][0]["topics"] = topics
        response = catalog_sync_client.post(path, headers=headers, json=replay)
        assert response.json()["items_upserted"] == 1
        assert CatalogItem.objects.values().get() == {**original, "topics": ["science"]}
        assert CanonicalArticle.objects.values().get() == article
        assert DiscoverySource.objects.values().get() == source
        assert not DiscoverDailyRunLedger.objects.exists()
        assert not ArticleDecision.objects.exists()

    replay["sync_key"] = "regular-sync"
    assert catalog_sync_client.post(path, headers=headers, json=replay).json()["items_upserted"] == 1
    item.refresh_from_db()
    assert item.title == "Replacement"
    assert item.topics == ["sports"]


@pytest.mark.parametrize("blocked", ["withdrawn", "dead", "suppressed", "source"])
def test_free_refresh_skips_unavailable_items(catalog_sync_client, blocked):
    payload = _payload("https://www.bbc.com/news/articles/withdrawn-refresh")
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    path = "/discover/catalog/upsert-batch"
    assert catalog_sync_client.post(path, headers=headers, json=payload).status_code == 200
    CatalogItem.objects.update(
        topics=[], summary="", is_dead_link=blocked == "dead", is_suppressed=blocked == "suppressed",
        rights_state=CatalogItem.RightsState.WITHDRAWN if blocked == "withdrawn" else CatalogItem.RightsState.METADATA_ONLY,
    )
    if blocked == "source":
        DiscoverySource.objects.update(is_withdrawn=True)
    before = CatalogItem.objects.values().get()
    payload["sync_key"] = "free-refresh:retry"
    response = catalog_sync_client.post(path, headers=headers, json=payload)
    assert response.json()["skipped_items"] == 0
    assert response.json()["blocked_items"] == 1
    assert response.json()["items_upserted"] == 0
    assert CatalogItem.objects.values().get() == before


def test_free_refresh_keeps_item_errors_retryable(catalog_sync_client):
    payload = _payload("http://127.0.0.1/private")
    payload["sync_key"] = "free-refresh:bad-url"
    response = catalog_sync_client.post(
        "/discover/catalog/upsert-batch", headers={"X-Worker-Secret": "test-catalog-worker-secret"}, json=payload
    )
    assert response.json()["skipped_items"] == 1
    assert response.json()["blocked_items"] == 0
    assert response.json()["items_upserted"] == 0
    assert not CatalogItem.objects.exists()


_PENDING = "/discover/catalog/author-pending?since=2026-12-10T01:05:00Z"
_AUTH = {"X-Worker-Secret": "test-catalog-worker-secret"}
_BATCH = "/discover/catalog/upsert-batch"


def _unassessed_catalog_payload(url):
    payload = _payload(url, cover=None)
    payload["items"][0] = {
        key: value for key, value in payload["items"][0].items() if not key.startswith("jev_")
    }
    return payload


def test_author_pending_scope_auth_and_limit(catalog_sync_client):
    assert catalog_sync_client.get(_PENDING).status_code == 401
    assert catalog_sync_client.get("/discover/catalog/author-pending", headers=_AUTH).status_code == 422
    payload = _unassessed_catalog_payload("https://www.bbc.com/news/articles/pending")
    payload["items"] = [
        dict(payload["items"][0], canonical_url=f"https://www.bbc.com/news/articles/pending-{i}",
             discovered_at=f"2026-12-10T01:05:{i:02d}Z", title=str(i))
        for i in range(59)
    ]
    assert catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload).json()["items_upserted"] == 59
    assert catalog_sync_client.get(_PENDING, headers=_AUTH).json() == {"items": []}
    rows = CatalogItem.objects
    rows.update(rights_basis="author_feed_or_archive_metadata_only")
    rows.filter(title="58").update(is_dead_link=True)
    rows.filter(title="57").update(is_suppressed=True)
    rows.filter(title="56").update(rights_state=CatalogItem.RightsState.WITHDRAWN)
    rows.filter(title="55").update(ranking_features={"jev_assessed_at": "2026-12-10T01:06:00Z"})
    rows.filter(title="54").update(quality_score_source="jev:v1")
    rows.filter(title="53").update(discovered_at=datetime(2026, 12, 9, tzinfo=UTC))
    CanonicalArticle.objects.filter(title="52").update(visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)
    ArticleDecision.objects.create(catalog_item=rows.get(title="51"), idempotency_key="already-done")
    items = catalog_sync_client.get(_PENDING, headers=_AUTH).json()["items"]
    assert [item["title"] for item in items] == [str(i) for i in range(50, 0, -1)]
    assert set(items[0]) == {
        "canonical_url", "title", "summary", "source_slug", "source_name", "source_domain", "content_kind", "topics",
    }
    assert items[0]["source_slug"] == "author-bibliography"
    DiscoverySource.objects.update(is_withdrawn=True)
    assert catalog_sync_client.get(_PENDING, headers=_AUTH).json() == {"items": []}


@pytest.mark.parametrize("author_work", [True, False])
def test_jev_refresh_is_additive_and_immutable_on_retry(catalog_sync_client, author_work):
    url = "https://www.bbc.com/news/articles/add-assessment"
    seed = _unassessed_catalog_payload(url)
    seed["items"][0].update(summary="", topics=["curated"])
    assert catalog_sync_client.post(_BATCH, headers=_AUTH, json=seed).json()["items_upserted"] == 1
    if author_work:
        CatalogItem.objects.update(rights_basis="author_feed_or_archive_metadata_only")
        assert len(catalog_sync_client.get(_PENDING, headers=_AUTH).json()["items"]) == 1
    before = CatalogItem.objects.values().get()
    source = DiscoverySource.objects.values().get()
    payload = _payload(url)
    payload["sync_key"] = "jev-refresh:1"
    payload["run"] = _edge_run_payload("2026-12-10T05:00:00Z")
    if author_work:
        payload["sources"] = []
    else:
        payload["sources"][0]["name"] = "Overwrite"
    item = payload["items"][0]
    item.update(
        source_slug="author-bibliography" if author_work else item["source_slug"],
        title="Overwrite", author_name="Another Writer", source_name="Other", summary="Overwrite",
        topics=["curated", "science"], jev_primary_topic="science", jev_secondary_topics=["tech"],
        jev_evidence_hash="b" * 64, jev_answers=_complete_jev_answers(),
    )
    assert catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload).json()["items_upserted"] == 1
    after = CatalogItem.objects.values().get()
    assert after["topics"] == ["curated", "science", "tech"]
    assert after["quality_score"] == pytest.approx(0.86)
    assert after["ranking_features"]["jev_intel_version"] == "article_intel_v2"
    for key, value in before.items():
        if key not in {"topics", "quality_score", "quality_score_source", "ranking_features"}:
            assert after[key] == value, key
    assert before["ranking_features"].items() <= after["ranking_features"].items()
    assert DiscoverySource.objects.values().get() == source
    assert not DiscoverDailyRunLedger.objects.exists()
    assert catalog_sync_client.get(_PENDING, headers=_AUTH).json() == {"items": []}
    decision = ArticleDecision.objects.values().get()
    assert decision["primary_topic"] == "science"
    item.update(jev_composite_score=0.01, jev_evidence_hash="a" * 64, topics=["unrelated"])
    assert catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload).json()["items_upserted"] == 1
    assert CatalogItem.objects.values().get() == after
    assert ArticleDecision.objects.values().get() == decision


def test_jev_refresh_new_item_keeps_regular_projection_and_skips_daily_ledger(catalog_sync_client):
    payload = _payload("https://www.bbc.com/news/articles/jev-new")
    payload["sync_key"] = "jev-refresh:new"
    payload["run"] = _edge_run_payload("2026-12-10T05:00:00Z")
    payload["items"][0].update(jev_answers=_complete_jev_answers(), jev_evidence_hash="c" * 64)
    assert catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload).json()["items_upserted"] == 1
    assert CatalogItem.objects.get().ranking_features["edge_sync_key"] == payload["sync_key"]
    assert ArticleDecision.objects.count() == 1
    assert not DiscoverDailyRunLedger.objects.exists()


def test_directory_finds_alternate_feed_without_overwriting_primary_author(catalog_sync_client):
    source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Alternate feed",
        feed_url="https://example.org/essays/rss",
        site_domain="example.org",
    )
    author = AuthorProfile.objects.create(
        display_name="Example Writer", normalized_name="example writer",
        primary_domain="example.org", feed_url="https://example.org/main",
    )
    AuthorIdentity.objects.create(
        author=author, domain="example.org", platform="web",
        profile_url="https://example.org/writer", feed_url=source.feed_url,
    )
    response = catalog_sync_client.get(
        "/discover/catalog/source-directory",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
    )
    row = next(row for row in response.json()["sources"] if row["feed_url"] == source.feed_url)
    assert row["default_author"] == "Example Writer"
    assert row["kind"] == "author"


@pytest.mark.parametrize(
    "change", ["none", "deleted", "manual", "source", "inactive", "withdrawn", "title", "summary", "url"],
)
def test_reading_refresh_requires_live_evidence_and_never_recreates_rows(catalog_sync_client, change):
    url = "https://www.bbc.com/news/articles/reading-refresh"
    seed = _unassessed_catalog_payload(url)
    assert catalog_sync_client.post(_BATCH, headers=_AUTH, json=seed).json()["items_upserted"] == 1
    CatalogItem.objects.update(title="   " + "A" * 512, summary="B" * 512, published_at=None)
    row = CatalogItem.objects.get()
    evidence, = catalog_sync_client.post(
        "/discover/catalog/reading-candidates", headers=_AUTH, json={"lane": "verify", "ids": [str(row.pk)]}
    ).json()["items"]
    payload = _payload(url)
    payload["sync_key"] = "jev-refresh:reading:2026-12-13:0"
    payload["sources"][0]["feed_url"] = "https://www.bbc.com/never-create-this-feed"
    item = payload["items"][0]
    item.update(
        source_slug="catalog-" + evidence["source_id"],
        title=evidence["title"], summary=evidence["summary"],
        jev_primary_topic="science", jev_evidence_hash="b" * 64, jev_answers=_complete_jev_answers(),
    )
    if change == "deleted":
        row.article.delete()
    elif change == "manual":
        ArticleDecision.objects.create(catalog_item=row, idempotency_key="manual", manually_overridden=True)
    elif change == "source":
        CatalogItem.objects.update(source=DiscoverySource.objects.create(
            name="Replacement", feed_url="https://www.bbc.com/replacement", site_domain="bbc.com",
        ))
    elif change == "inactive":
        DiscoverySource.objects.update(is_active=False)
    elif change == "withdrawn":
        DiscoverySource.objects.update(is_withdrawn=True)
    elif change in {"title", "summary"}:
        CatalogItem.objects.update(**{change: "Edited after assessment"})
    elif change == "url":
        item["canonical_url"] += "/"  # Same hash, different evidence.
    before = list(CatalogItem.objects.values())
    sources = DiscoverySource.objects.count()
    response = catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload)
    assert response.status_code == 200
    ack = response.json()
    assert ack["ok"] and ack["skipped_items"] == ack["sources_upserted"] == 0
    assert DiscoverySource.objects.count() == sources
    if change == "none":
        assert ack["items_upserted"] == 1 and ack["blocked_items"] == 0
        assert ArticleDecision.objects.get().primary_topic == "science"
        assert CatalogItem.objects.get().quality_score == pytest.approx(0.86)
    else:
        assert ack["items_upserted"] == 0 and ack["blocked_items"] == 1
        assert list(CatalogItem.objects.values()) == before
        assert not ArticleDecision.objects.filter(manually_overridden=False).exists()
        assert CanonicalArticle.objects.count() == len(before)

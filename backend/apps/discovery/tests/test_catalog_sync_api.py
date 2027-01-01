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


def test_catalog_sync_preserves_unknown_and_observed_word_counts(catalog_sync_client):
    url = "https://www.bbc.com/news/articles/word-count"
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload(url)
    del payload["items"][0]["word_count"]
    del payload["items"][0]["reading_time_minutes"]
    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert response.status_code == 200, response.content
    article = CanonicalArticle.objects.get(canonical_url=url)
    assert article.word_count == 0
    assert CatalogItem.objects.get(article=article).reading_time_minutes == 0

    # A later body observation may fill an unknown count, without making a metadata-only grant full.
    payload["items"][0]["word_count"] = 1125
    payload["items"][0]["reading_time_minutes"] = 6
    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert response.status_code == 200, response.content
    article.refresh_from_db()
    assert (article.word_count, article.access_state) == (1125, CanonicalArticle.AccessState.METADATA_ONLY)

    # A subsequent metadata-only delivery can't erase either observation.
    del payload["items"][0]["reading_time_minutes"]
    del payload["items"][0]["word_count"]
    response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
    assert response.status_code == 200, response.content
    article.refresh_from_db()
    assert article.word_count == 1125
    assert CatalogItem.objects.get(article=article).reading_time_minutes == 6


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


@pytest.mark.parametrize("reviewed", [False, True], ids=["automatic", "review-after-read"])
def test_catalog_sync_repairs_incomplete_decision_with_complete_same_evidence_replay(
    catalog_sync_client, reviewed,
):
    from django.db.models.signals import post_init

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
    decision.composite_score = 0.45
    decision.request_correlation_id = "earlier-incomplete"
    decision.save(update_fields=["answers_json", "composite_score", "request_correlation_id"])

    manual = {**incomplete, "is_standalone_reading": {"type": "noul", "noul": 0.02}}

    def review_after_read(sender, instance, **kwargs):
        # Keep the loaded instance stale while the reviewer saves the same row.
        if reviewed and instance.pk == decision.pk and instance.answers_json == incomplete:
            ArticleDecision.objects.filter(pk=instance.pk).update(
                manually_overridden=True, composite_score=0.12,
                request_correlation_id="manual-review", answers_json=manual,
            )

    post_init.connect(review_after_read, sender=ArticleDecision)
    try:
        for _ in range(2):
            replay = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
            assert replay.status_code == 200, replay.content
            assert replay.json()["skipped_items"] == 0
            saved = ArticleDecision.objects.values().get()
            assert saved["id"] == decision.id and saved["catalog_item_id"] == decision.catalog_item_id
            assert saved["manually_overridden"] is reviewed
            assert saved["answers_json"] == (manual if reviewed else complete)
            assert saved["composite_score"] == pytest.approx(0.12 if reviewed else 0.86)
            assert saved["request_correlation_id"] == ("manual-review" if reviewed else "edge-batch-correlation-repair")
    finally:
        post_init.disconnect(review_after_read, sender=ArticleDecision)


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


def _record_postgres_plan(query, name, record_property):
    import json

    from django.db import connection

    if connection.vendor != "postgresql":
        return
    plan = json.loads(query.explain(format="json", analyze=True))[0]
    node = plan["Plan"]
    record_property(name, {
        "node": node["Node Type"], "index": node.get("Index Name"),
        "rows": node["Actual Rows"], "milliseconds": plan["Execution Time"],
    })


def test_source_acquisition_projection_avoids_unrelated_authors_without_losing_vetoes(catalog_sync_client, record_property):
    from time import perf_counter

    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    root = "/discover/catalog/source-directory"
    domains = ["active.publisher.example", "rolling.publisher.example", "withdrawn.publisher.example"]
    DiscoverySource.objects.bulk_create([
        DiscoverySource(name=f"Synthetic feed {i}", feed_url=f"https://{domain}/Feed", site_domain=domain,
                        is_active=i != 2, is_withdrawn=i == 2, default_topics=["science"])
        for i, domain in enumerate(domains)
    ] + [
        DiscoverySource(name="Synthetic peer case variant", feed_url=f"https://{domains[0]}/feed",
                        site_domain=domains[0], is_active=False),
    ])
    author = AuthorProfile.objects.create(display_name="Synthetic rolling author", normalized_name="synthetic rolling author",
                                          primary_domain=domains[1], feed_url=f"https://{domains[1]}/Feed")
    AuthorIdentity.objects.create(author=author, platform="substack", domain="www." + domains[1])
    noise = AuthorProfile.objects.bulk_create([
        AuthorProfile(display_name=f"Synthetic unrelated author {i}", normalized_name=f"unrelated author {i}",
                      primary_domain=f"unrelated-{i}.example", feed_url=f"https://unrelated-{i}.example/feed")
        for i in range(600)
    ])
    AuthorIdentity.objects.bulk_create([
        AuthorIdentity(author=author, platform="web", domain=author.primary_domain, feed_url=author.feed_url)
        for author in noise
    ])
    with CaptureQueriesContext(connection) as legacy_queries:
        legacy = catalog_sync_client.get(root, headers=_AUTH)
    with CaptureQueriesContext(connection) as scoped_queries:
        scoped = catalog_sync_client.get(root + "?purpose=acquisition", headers=_AUTH)
    assert legacy.status_code == scoped.status_code == 200
    assert scoped.json()["purpose"] == "acquisition"
    keys = ("slug", "name", "domain", "feed_url", "adapter", "source_category", "is_active", "is_withdrawn")
    def exact(rows):
        return [tuple(row[k] for k in keys) for row in rows]
    assert exact(legacy.json()["sources"]) == exact(scoped.json()["sources"])
    assert len(scoped.json()["sources"]) == 4
    rows = {row["feed_url"]: row for row in scoped.json()["sources"]}
    assert rows[f"https://{domains[0]}/Feed"]["is_active"]
    assert not rows[f"https://{domains[0]}/feed"]["is_active"]
    assert rows[f"https://{domains[1]}/Feed"]["source_category"] == "substack"
    assert rows[f"https://{domains[2]}/Feed"]["is_withdrawn"]
    assert all(row["default_author"] is None and not row["topics"] for row in rows.values())
    assert len(scoped_queries) < len(legacy_queries)
    sql = " ".join(q["sql"].lower() for q in scoped_queries)
    assert "discovery_author_profile" not in sql and "substack" in sql
    assert catalog_sync_client.get(root + "?purpose=acquisition").status_code == 401
    # Warm serial loopback service timing; not a production SLO or threshold.
    samples = {"legacy": [], "acquisition": []}
    for i in range(8):
        modes = ("legacy", "acquisition") if i % 2 == 0 else ("acquisition", "legacy")
        for mode in modes:
            started = perf_counter()
            r = catalog_sync_client.get(root if mode == "legacy" else root + "?purpose=acquisition", headers=_AUTH)
            samples[mode].append(round((perf_counter() - started) * 1000, 3))
            assert r.status_code == 200
    for mode, ms in samples.items():
        record_property(f"{mode}_warm_serial_ms", sorted(ms))
    record_property("legacy_and_acquisition_query_counts", [len(legacy_queries), len(scoped_queries)])
    # Compare the existing platform index with the full OR query on actual
    # fixture data; retain planner choices without forcing an index or timing.
    from django.db.models import Q

    aliases = {
        "legacy_aliases": AuthorIdentity.objects.filter(~Q(feed_url="") | Q(platform="substack")),
        "acquisition_aliases": AuthorIdentity.objects.filter(platform="substack"),
    }
    for mode, query in aliases.items():
        _record_postgres_plan(query.values_list("domain", "feed_url"), mode + "_existing_index", record_property)


def test_existing_exact_url_and_domain_indexes_alone_miss_cross_labeled_negative_alias(catalog_sync_client, record_property):

    from apps.discovery.public_metadata import directory_feed_key

    root = "/discover/catalog/source-directory?purpose=acquisition"
    original = "https://shared-feed.example/Issues"
    alias = "https://SHARED-FEED.EXAMPLE:443/Issues/#record"
    left = DiscoverySource.objects.create(name="Synthetic original", feed_url=original,
                                          site_domain="publisher.example")
    right = DiscoverySource.objects.create(name="Synthetic conflicting label", feed_url=alias,
                                           site_domain="other-label.example", is_active=False, is_withdrawn=True)
    assert directory_feed_key(original) == directory_feed_key(alias)
    probes = {
        "raw_feed_url": DiscoverySource.objects.filter(feed_url=original),
        "site_domain": DiscoverySource.objects.filter(site_domain=left.site_domain),
    }
    for lookup, qs in probes.items():
        ids = qs.values_list("pk", flat=True)
        assert list(ids) == [left.pk]
        _record_postgres_plan(ids, lookup + "_existing_pgspec", record_property)
    scoped = catalog_sync_client.get(root, headers=_AUTH)
    assert scoped.status_code == 200 and scoped.json()["purpose"] == "acquisition"
    rows = {row["feed_url"]: row for row in scoped.json()["sources"]}
    assert rows[left.feed_url]["is_active"] and not rows[left.feed_url]["is_withdrawn"]
    assert not rows[right.feed_url]["is_active"] and rows[right.feed_url]["is_withdrawn"]
    # A case-sensitive distinct path is not a duplicate merely because a
    # bounding cohort must include it. Worker retains exact record identity.
    different = DiscoverySource.objects.create(name="Synthetic distinct path", site_domain=left.site_domain,
                                               feed_url="https://shared-feed.example/issues")
    assert directory_feed_key(different.feed_url) != directory_feed_key(original)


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


def test_unsaved_visit_is_not_an_open_save_or_feedback_timestamp(catalog_sync_client, monkeypatch):
    from datetime import timedelta
    from uuid import uuid4

    from django.utils import timezone

    from apps.accounts.models import UserProfile
    from apps.discovery.models import UserSignal
    from apps.discovery.service import completed_window_positions, record_published_reading_event
    from apps.library.models import LibraryItem
    from apps.sync.models import ReadingHistoryEvent, SyncChangeLog
    from apps.sync.service import RecentHistoryChanged, get_sync_snapshot, pull_sync_deltas

    alice = UserProfile.objects.create(clerk_user_id="time-one", email="time-one@example.org")
    bob = UserProfile.objects.create(clerk_user_id="time-two", email="time-two@example.org")
    work = []
    for suffix in ("first", "second"):
        url = f"https://www.bbc.com/news/articles/isolated-reread-{suffix}"
        response = catalog_sync_client.post(_BATCH, headers=_AUTH, json=_payload(url))
        assert response.status_code == 200
        work.append(_active_discover_base_qs().get(canonical_url=url))
    one, two = work
    early = timezone.now().replace(microsecond=0) - timedelta(hours=2)
    middle, late = early + timedelta(minutes=10), early + timedelta(minutes=20)

    def event(item, session_id, when, user=alice, kind="valid_read", duration=15):
        return record_published_reading_event(
            user=user, digest=item.url_hash, event_type=kind, dwell_seconds=duration,
            session_id=session_id, occurred_at=when,
        )

    def snapshot(user=alice, **kwargs):
        return get_sync_snapshot(user=user, entity_type="recent_read", **kwargs)

    # Legacy or ambiguous data never fabricates a true re-read.
    assert event(one, None, None)
    created = UserSignal.objects.get(user=alice, catalog_item=one).created_at
    assert snapshot()["items"] == []
    assert not event(one, uuid4(), None)
    assert not event(one, uuid4(), late, duration=14)
    assert not event(one, uuid4(), timezone.now() + timedelta(hours=1))
    assert not event(one, uuid4(), early.replace(tzinfo=None))
    first, second, third = uuid4(), uuid4(), uuid4()
    assert event(one, first, early)
    assert event(two, second, middle)
    assert event(one, first, early)
    assert len(ReadingHistoryEvent.objects.all()) == 2
    assert [r["id"] for r in snapshot()["items"]] == [str(second), str(first)]
    assert not event(one, first, early, kind="completion")  # No changed-intent replay.
    assert completed_window_positions(alice, one.url_hash) == ""
    page = snapshot(limit=1)

    with pytest.raises(RecentHistoryChanged):
        snapshot(bob, limit=1, page_token=page["next_page_token"])
    assert snapshot(limit=1, page_token=page["next_page_token"])["items"][0]["id"] == str(first)
    assert not event(one, first, late)  # Mutated replay.
    assert not event(two, first, late)
    assert not event(one, first, late, user=bob)
    assert event(one, third, late, kind="completion")
    assert event(one, third, late, kind="completion")
    assert event(one, first, early)
    with pytest.raises(RecentHistoryChanged):
        snapshot(limit=1, page_token=page["next_page_token"])
    fresh = snapshot()
    assert [r["id"] for r in fresh["items"]] == [str(third), str(second)]
    assert fresh["items"][0]["canonical_url"] == one.canonical_url
    assert all(r["library_item_id"] is None for r in fresh["items"])
    assert fresh["items"][0]["occurred_at"] == late.isoformat()
    assert UserSignal.objects.get(user=alice, catalog_item=one, event_type="valid_read").created_at == created
    assert completed_window_positions(alice, one.url_hash) == "0"
    assert not LibraryItem.objects.exists()
    assert snapshot(bob)["items"] == [] and not UserSignal.objects.filter(user=bob).exists()
    delta = pull_sync_deltas(user=alice, cursor=0, device_id="synthetic-ipad", limit=100)
    assert [str(row["entity_id"]) for row in delta["changes"]] == list(map(str, [first, second, third]))
    assert delta["next_cursor"] == fresh["snapshot_cursor"]
    for row in delta["changes"]:
        assert row["payload"]["library_item_id"] is None
        assert "title" not in row["payload"] and "canonical_url" not in row["payload"]
    # A failed private delta leaves no invented session or aggregate event.
    def fail(*args, **kwargs):
        raise RuntimeError("synthetic_failure")
    with monkeypatch.context() as scoped:
        scoped.setattr(SyncChangeLog.objects, "create", fail)
        with pytest.raises(RuntimeError, match="synthetic_failure"):
            event(two, uuid4(), late, kind="completion")
    assert completed_window_positions(alice, two.url_hash) == ""
    assert ReadingHistoryEvent.objects.count() == 3
    one.is_suppressed = True
    one.save(update_fields=["is_suppressed"])
    assert not event(one, uuid4(), late)
    unavailable = snapshot()["items"][0]
    assert unavailable["title"] is None and unavailable["canonical_url"] is None


def test_published_reader_certifies_metadata_without_granting_body_access(catalog_sync_client):
    from apps.accounts.models import UserProfile
    from apps.discovery.models import UserSignal
    from apps.discovery.service import (
        _get_user_recent_signals,
        completed_window_positions,
        record_engagement_event,
        record_published_reading_event,
    )
    from apps.library.models import LibraryItem

    url = "https://www.bbc.com/news/articles/isolated-read-published"
    result = catalog_sync_client.post(_BATCH, headers=_AUTH, json=_payload(url))
    assert result.status_code == 200 and result.json()["items_upserted"] == 1
    target = _active_discover_base_qs().get(canonical_url=url)
    assert target.article.access_state == "metadata_only"
    key = target.url_hash
    assert key == target.article.url_hash
    alice = UserProfile.objects.create(clerk_user_id="meta-alice", email="meta-alice@example.org")
    bob = UserProfile.objects.create(clerk_user_id="meta-bob", email="meta-bob@example.org")

    def published(user, kind="completion"):
        return record_published_reading_event(user=user, digest=key, event_type=kind, dwell_seconds=60)

    assert not record_engagement_event(
        user=alice, catalog_item_id=target.id, event_type="completion", dwell_seconds=60,
    )
    unknown = UserSignal.objects.create(user=alice, catalog_item=target, event_type="completion")
    assert published(alice, "valid_read")
    assert completed_window_positions(alice, key) == ""
    assert unknown.pk not in {s.pk for s in _get_user_recent_signals(alice, alice.discovery_preference)}
    assert published(alice) and published(alice)
    observed_at = unknown.created_at
    unknown.refresh_from_db()
    assert unknown.created_at == observed_at
    assert unknown.published_body_verified and unknown.dwell_seconds == 60
    assert UserSignal.objects.filter(user=alice).count() == 2
    assert completed_window_positions(alice, key) == "0"
    assert completed_window_positions(bob, key) == ""
    assert not LibraryItem.objects.exists()
    target.article.refresh_from_db()
    assert target.article.access_state == "metadata_only"

    bad = UserSignal.objects.create(
        user=bob, catalog_item=target, event_type="completion", is_anomaly_flagged=True,
    )
    assert not published(bob)
    bad.refresh_from_db()
    assert bad.published_body_verified is None and completed_window_positions(bob, key) == ""
    LibraryItem.objects.create(user=alice, article=target.article, read_completed=False, read_revision=2)
    assert not published(alice)
    assert completed_window_positions(alice, key) == ""


@pytest.mark.parametrize("rights", CatalogItem.RightsState.values)
@pytest.mark.parametrize("scope", [DiscoverySource.DisplayScope.METADATA_ONLY,
                                   DiscoverySource.DisplayScope.PUBLIC_FULL_AUTHORIZED])
def test_observation_preserves_independent_authority(catalog_sync_client, rights, scope):
    from django.utils import timezone

    from apps.discovery.reading_candidates import review_inventory_coverage

    path = "/discover/catalog/upsert-batch"
    domain = "research-journal.example.org"
    url = f"https://{domain}/articles/science"
    payload = _unassessed_catalog_payload(url)
    payload["sources"][0].update(name="Journal", domain=domain, feed_url=f"https://{domain}/feed")
    payload["items"][0].update(source_domain=domain, source_name="Journal", topics=[])
    payload["sync_key"] = "full:2026-12-10"

    def replicate(body=payload):
        res = catalog_sync_client.post(path, headers=_AUTH, json=body)
        assert res.status_code == 200 and res.json()["skipped_items"] == 0
        return res.json()

    assert replicate()["items_upserted"] == 1
    row = CatalogItem.objects.get()
    source_id = row.source_id
    assert row.rights_state == "metadata_only"
    assert row.rights_basis == "edge_discover_metadata_only"
    DiscoverySource.objects.filter(pk=source_id).update(display_scope=scope)
    CatalogItem.objects.update(rights_state=rights, rights_basis="independent_grant")
    CanonicalArticle.objects.update(access_state=CanonicalArticle.AccessState.PUBLIC_FULL)
    payload["sync_key"] = "full:2026-12-11"
    assert replicate()["items_upserted"] == 1
    row.refresh_from_db()
    assert (row.rights_state, row.rights_basis) == (rights, "independent_grant")
    assert (row.source.display_scope, row.source_id) == (scope, source_id)
    assert row.article.access_state == "public_full"
    ready = int(rights in {"metadata_only", "public_or_licensed_full"})
    assert review_inventory_coverage(discovered_through=timezone.now()).counts.get("metadata_ready", 0) == ready

    # An operator revokes the old source. Its URL must not resurrect via a
    # second admitted feed, nor can any new feed revise the original grant.
    DiscoverySource.objects.filter(pk=source_id).update(is_withdrawn=True)
    payload["sources"][0]["feed_url"] = f"https://{domain}/second-feed"
    assert replicate()["blocked_items"] == 1
    row.refresh_from_db()
    assert (row.source_id, row.rights_state, row.rights_basis) == (source_id, rights, "independent_grant")
    assert not _active_discover_base_qs().exists()

    # The independent rights authority also narrows the row to a preview.
    # Old, same-source and delayed daily retries must not undo that decision.
    DiscoverySource.objects.filter(pk=source_id).update(is_withdrawn=False)
    CatalogItem.objects.update(rights_state="partial_preview", rights_basis="publisher_restriction")
    payload["sources"][0]["feed_url"] = f"https://{domain}/feed"
    for key in ["full:2026-12-10", "free-refresh:again", "full:2026-12-12"]:
        payload["sync_key"] = key
        assert replicate()["items_upserted"] == 1
        row.refresh_from_db()
        assert (row.rights_state, row.rights_basis) == ("partial_preview", "publisher_restriction")
        assert "metadata_ready" not in review_inventory_coverage(discovered_through=timezone.now()).counts


def test_observation_does_not_promote_existing_article(catalog_sync_client):
    url = "https://research-journal.example.org/articles/public"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        canonical_url=canonical_url, url_hash=url_hash, visibility_zone="public",
        source_domain="research-journal.example.org", title="An independent publication", access_state="public_full",
    )
    data = _unassessed_catalog_payload(url)
    res = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=_AUTH, json=data)
    assert res.status_code == 200 and res.json()["items_upserted"] == 1
    row = CatalogItem.objects.get()
    assert row.rights_state == "metadata_only" and row.article_id == article.id
    assert row.article.access_state == "public_full"


@pytest.mark.parametrize("domain", ["research-journal.example.org", "theatlantic.com", "wired.com"])
def test_publisher_metadata_before_sampling(catalog_sync_client, domain):
    import hashlib
    import json

    from django.utils import timezone

    from apps.discovery.publisher_observations import PublisherScope, observe_publisher_metadata
    from apps.discovery.reading_candidates import review_inventory_coverage

    source = DiscoverySource.objects.create(
        name="Journal", site_domain=domain, feed_url=f"https://{domain}/news.xml",
        feed_verified_at=timezone.now(), daily_candidate_budget=10,
        source_category="traditional_media",
    )
    policy = PublisherScope(
        source_id=source.id, revision=hashlib.sha256(b"pinned").hexdigest(), domain=domain,
        feed_url=source.feed_url, display_scope=source.display_scope,
    )

    def raw(keys, **fields):
        rows = [{"canonical_url": f"https://{domain}/articles/{k}", "title": f"Journal article {k}",
                 "summary": "Public publisher excerpt", "author_name": "", "published_at": "2023-10-01T12:00:00Z",
                 **fields} for k in keys]
        return json.dumps({"scope": policy.model_dump(mode="json"), "items": rows}).encode()

    def receive(body, scope=policy):
        return observe_publisher_metadata(body, authority=lambda s: scope if s.pk == source.pk else None)

    first, middle, last = raw(range(25)), raw(range(25, 50)), raw([50])
    with pytest.raises(ValueError, match="publisher_authority_changed"):
        receive(first, None)
    with pytest.raises(ValueError, match="publisher_authority_changed"):
        receive(first, policy.model_copy(update={"revision": "a"*64}))
    with pytest.raises(ValueError, match="publisher_metadata_unverified"):
        receive(raw(["good", "bad"]).replace(b"articles/bad", b"private/absent"))
    assert not CanonicalArticle.objects.exists() and not CatalogItem.objects.exists()
    assert receive(first).received == 25
    lost = receive(middle)
    assert receive(middle) == lost
    assert receive(last).received == 1
    assert receive(raw(reversed(range(25)))).received == 25
    assert CatalogItem.objects.count() == CanonicalArticle.objects.count() == 51
    assert not _active_discover_base_qs().exists()
    assert not CatalogItem.objects.exclude(
        rights_state="metadata_only", rights_basis="publisher_observation_metadata_only", quality_score=None,
        triage_action="uncertain", source=source, article__access_state="metadata_only",
    ).exists()
    assert not ArticleDecision.objects.exists()
    assert not DiscoverDailyRunLedger.objects.exists()
    assert review_inventory_coverage(discovered_through=timezone.now()).counts == {"triage_hold": 51}

    # Simulate independently adjudicated states. The queue ACK and stale input
    # must never override either a separately accepted grant or a restriction.
    for key, rights in enumerate(("public_or_licensed_full", "partial_preview", "withdrawn")):
        CatalogItem.objects.filter(canonical_url=f"https://{domain}/articles/{key}").update(
            rights_state=rights, rights_basis="manual_authority", triage_action="pass", quality_score=0.9,
        )
    before = list(CatalogItem.objects.order_by("pk").values())
    assert receive(raw(range(25), title="Older title")).received == 25
    assert list(CatalogItem.objects.order_by("pk").values()) == before
    assert review_inventory_coverage(discovered_through=timezone.now()).counts.get("metadata_ready") == 1
    DiscoverySource.objects.filter(pk=source.pk).update(is_withdrawn=True)
    with pytest.raises(ValueError, match="publisher_authority_changed"):
        receive(last)
    assert not _active_discover_base_qs().exists()
    assert review_inventory_coverage(discovered_through=timezone.now()).counts.get("metadata_ready", 0) == 0
    assert DiscoverySource.objects.count() == 1


@pytest.mark.parametrize("domain", ["ft.com", "washingtonpost.com", "wsj.com"])
def test_publisher_metadata_rejects_owner_paywall_domains(domain):
    import hashlib
    import json

    from django.utils import timezone

    from apps.discovery.publisher_observations import PublisherScope, observe_publisher_metadata

    source = DiscoverySource.objects.create(
        name="Held Publisher", site_domain=domain, feed_url=f"https://{domain}/news.xml",
        feed_verified_at=timezone.now(), daily_candidate_budget=10,
        source_category="traditional_media",
    )
    policy = PublisherScope(
        source_id=source.id, revision=hashlib.sha256(b"pinned").hexdigest(), domain=domain,
        feed_url=source.feed_url, display_scope=source.display_scope,
    )
    payload = json.dumps({
        "scope": policy.model_dump(mode="json"),
        "items": [{
            "canonical_url": f"https://{domain}/articles/1",
            "title": "Held publisher observation",
            "summary": "Public publisher excerpt",
            "author_name": "",
            "published_at": "2023-10-01T12:00:00Z",
        }],
    }).encode()
    with pytest.raises(ValueError, match="publisher_authority_changed"):
        observe_publisher_metadata(payload, authority=lambda s: policy if s.pk == source.pk else None)
    assert not CanonicalArticle.objects.exists() and not CatalogItem.objects.exists()


def test_feed_identity_binds_positive_byline_to_exact_path_and_query_only(catalog_sync_client):
    domain = "journal.example.org"
    root = f"https://{domain}/"
    for suffix in ("CasePath", "casepath", "CasePath?edition=A", "CasePath?edition=a"):
        DiscoverySource.objects.create(
            name="Editorial", feed_url=root + suffix, site_domain=domain,
        )
    for name, suffix in [("Writer Jane", "CasePath/"), ("Writer Three", "CasePath?edition=A")]:
        AuthorProfile.objects.create(
            display_name=name, normalized_name=name.lower(), primary_domain=domain, feed_url=root + suffix,
        )

    def projections():
        response = catalog_sync_client.get("/discover/catalog/source-directory", headers=_AUTH)
        assert response.status_code == 200
        result = response.json()["sources"]
        assert len(result) == len({row["slug"] for row in result}) == 4
        return {row["feed_url"].removeprefix(root): row["default_author"] for row in result}

    assert projections() == {
        "CasePath": "Writer Jane", "casepath": None, "CasePath?edition=A": "Writer Three",
        "CasePath?edition=a": None,
    }
    # Competing claims are not a verified byline. A sibling remains independent.
    AuthorProfile.objects.create(
        display_name="Writer Two", normalized_name="writer two", primary_domain=domain, feed_url=root + "CasePath",
    )
    after = projections()
    assert after["CasePath"] is None and after["CasePath?edition=A"] == "Writer Three"


def test_manual_metadata_sync_requires_exact_current_feed_and_never_creates_a_source(catalog_sync_client):
    from apps.discovery.models import DiscoverySource

    host = "news.example.org"
    source = DiscoverySource.objects.create(
        name="Previously verified examples", site_domain=host, feed_url=f"https://{host}/rss",
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
    )

    def send(suffix, feed_url):
        data = _unassessed_catalog_payload(f"https://{host}/reports/{suffix}")
        data.update(sync_key=f"free-refresh:manual:fixture:{suffix}", sources=[])
        data["items"][0].update(manual_feed_url=feed_url, summary="do not promote an unlicensed excerpt")
        return catalog_sync_client.post("/discover/catalog/upsert-batch", headers=_AUTH, json=data)

    missing = send("unknown-feed", "https://other.example.org/rss")
    assert missing.status_code == 200 and missing.json()["blocked_items"] == 1
    assert not CatalogItem.objects.exists() and DiscoverySource.objects.count() == 1
    result = send("captured", source.feed_url)
    assert result.status_code == 200 and result.json()["items_upserted"] == 1
    item = CatalogItem.objects.get()
    assert item.source_id == source.id and item.summary == ""
    assert item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert item.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    source.is_withdrawn = True
    source.save(update_fields=["is_withdrawn"])
    late = send("late-arrival", source.feed_url)
    assert late.status_code == 200 and late.json()["blocked_items"] == 1
    assert CatalogItem.objects.count() == 1


@pytest.mark.parametrize("size", [1, 4, 10])
def test_manual_receipts_account_for_each_allowed_and_excluded_row(catalog_sync_client, size):
    from apps.discovery.models import DiscoverySource

    host = "news.example.org"
    source = DiscoverySource.objects.create(
        name="Receipt fixture", site_domain=host, feed_url=f"https://{host}/rss",
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
    )
    for allowed in sorted({0, 1, size // 2, size}):
        data = _unassessed_catalog_payload(f"https://{host}/reports/{allowed}")
        data.update(sync_key=f"free-refresh:manual:fixture:receipt:{size}:{allowed}", sources=[])
        data["items"] = [
            dict(
                data["items"][0], canonical_url=f"https://{host}/reports/{allowed}/{i}",
                manual_feed_url=source.feed_url if i < allowed else "https://other.example.org/rss",
                external_guid=None,
            )
            for i in range(size)
        ]
        for _ in range(2):
            response = catalog_sync_client.post(_BATCH, headers=_AUTH, json=data)
            assert response.status_code == 200
            receipt = response.json()
            assert receipt["ok"] is True
            assert receipt["run_date"] == data["run_date"]
            assert receipt["sync_key"] == data["sync_key"]
            assert receipt["items_upserted"] == allowed
            assert receipt["blocked_items"] == size - allowed
            assert receipt["skipped_items"] == 0
            assert CatalogItem.objects.filter(canonical_url__startswith=f"https://{host}/reports/{allowed}/").count() == allowed
            data["items"].reverse()


def test_manual_index_chunks_use_exact_active_catalog_source_without_ten_row_ceiling(catalog_sync_client):
    from apps.discovery.models import DiscoverySource

    host = "reuters.com"
    # Fixture identity only: Django never dereferences the public index or article URLs.
    source = DiscoverySource.objects.create(
        name="Synthetic indexed publication", site_domain=host,
        feed_url="https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor=reuters.com&limit=50",
        source_kind=DiscoverySource.SourceKind.CURATED_LIST, daily_candidate_budget=10,
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
    )

    def send(page, urls):
        payload = _unassessed_catalog_payload(urls[0])
        payload.update(sync_key=f"free-refresh:manual:fixture:index:{page}", sources=[])
        payload["items"] = [
            dict(payload["items"][0], canonical_url=url, source_slug="index-reuters", source_domain=host,
                 manual_feed_url=source.feed_url, summary="not retained", external_guid=None)
            for url in urls
        ]
        response = catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload)
        assert response.status_code == 200
        return response.json()

    urls = [f"https://www.{host}/world/synthetic-manual-index-{i}" for i in range(47)]
    assert send(0, urls[:25])["items_upserted"] == 25
    assert send(1, urls[25:46])["items_upserted"] == 21
    assert CatalogItem.objects.filter(source_id=source.pk, summary="").count() == 46
    source.is_withdrawn = True
    source.save(update_fields=["is_withdrawn"])
    assert send(2, urls[46:])["blocked_items"] == 1
    assert CatalogItem.objects.filter(source_id=source.pk).count() == 46


def test_foreground_reading_verify_logs_only_authenticated_bounded_trace(catalog_sync_client, caplog):
    trace = "e6725ba2c7374e83b7644164c8cf6a4c"
    candidate_id = "00000000-0000-4000-8000-000000000001"
    endpoint = "/discover/catalog/reading-candidates"
    verify = {"lane": "verify", "ids": [candidate_id]}
    trace_only = {"X-ReaderPod-Reading-Verify-Trace": trace}
    caplog.clear()
    for headers, body, status in (
        (trace_only, verify, 401),
        ({**_AUTH, "X-ReaderPod-Reading-Verify-Trace": "not-a-trace"}, verify, 200),
        ({**_AUTH, **trace_only}, {"lane": "recent", "limit": 1}, 200),
        ({**_AUTH, **trace_only}, {**verify, "purpose": "metadata"}, 200),
    ):
        assert catalog_sync_client.post(endpoint, headers=headers, json=body).status_code == status
    assert not [r for r in caplog.messages if r.startswith("readerpod_reading_verify")]
    response = catalog_sync_client.post(endpoint, headers={**_AUTH, **trace_only}, json=verify)
    assert response.status_code == 200
    assert response.json() == {"items": [], "next_cursor": "", "scanned": 0}
    assert "X-ReaderPod-Reading-Verify-Trace" not in response.headers
    events = [r for r in caplog.messages if r.startswith("readerpod_reading_verify")]
    assert len(events) == 2
    assert events == [
        f"readerpod_reading_verify trace={trace} stage=django outcome=enter elapsed_ms=0",
        f"readerpod_reading_verify trace={trace} stage=django outcome=reply elapsed_ms="
        f"{events[1].rsplit('=', 1)[-1]}",
    ]
    assert events[1].rsplit("=", 1)[-1].isdecimal()
    assert all(candidate_id not in event for event in events)


def test_hourly_revocation_request_is_retired_without_a_catalog_query(
    catalog_sync_client, django_assert_num_queries,
):
    endpoint = "/discover/catalog/reading-candidates"
    request = {
        "lane": "verify", "purpose": "revocations",
        "ids": ["00000000-0000-4000-8000-000000000001"],
    }
    assert catalog_sync_client.post(endpoint, json=request).status_code == 401
    with django_assert_num_queries(0):
        for _ in range(2):
            result = catalog_sync_client.post(endpoint, headers=_AUTH, json=request)
            assert result.status_code == 410
            assert result.headers["Cache-Control"] == "private, no-store"
            assert result.json()["code"] == "reading_revocations_retired"
            assert "items" not in result.json()
    assert catalog_sync_client.post(endpoint, headers=_AUTH, json={**request, "lane": "archive"}).status_code == 422


@pytest.mark.parametrize("case", ["empty_dispositions", "bound_304", "failed", "unattempted", "truncated_parse", "mixed_old"])
def test_signed_daily_replication_rejects_false_zero_source_aggregation(catalog_sync_client, case):
    receipt = {"feed_ref": "b" * 64, "disposition": "verified_empty_feed", "raw_entries": 0,
               "observed_distinct": 0, "durable_captured_distinct": 0}
    row = {"publisher": "fixture.example.org", "sources": 1, "status": "zero_captured",
           "incomplete_source_observations": 0, "durable_captured_distinct": 0,
           "dispositions": {"verified_empty_feed": 1}, "receipts": [receipt]}
    if case == "empty_dispositions":
        row["dispositions"] = {}
    elif case == "mixed_old":
        del row["receipts"]
    else:
        kind = {"bound_304": "conditional_unchanged", "failed": "unavailable", "unattempted": "not_attempted",
                "truncated_parse": "parsed"}[case]
        row["dispositions"] = {kind: 1}
        receipt.update(disposition=kind, raw_entries=2 if case == "truncated_parse" else None,
                       observed_distinct=1 if case == "truncated_parse" else None)
    data = {"sync_key": "full:2026-12-16:run", "run_date": "2026-12-16", "run": {
        "generated_at": "2026-12-16T05:02:00Z", "completion_time_source": "daily_run_marker",
        "source_capture": {"completion": "items", "outbox_fingerprint": "a" * 64, "publishers": [row]},
    }}
    denied = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=_AUTH, json=data)
    assert denied.status_code == 422
    assert not DiscoverDailyRunLedger.objects.filter(run_date="2026-12-16").exists()


@pytest.mark.parametrize("bounded_index", [False, True])
def test_signed_source_capture_final_only_acknowledges_stored_receipt_and_exact_replay(catalog_sync_client, bounded_index):
    row = {
        "publisher": "proof.example.org", "sources": 1, "status": "zero_captured",
        "incomplete_source_observations": 0, "durable_captured_distinct": 0,
        "dispositions": {"verified_empty_feed": 1},
        "receipts": [{"feed_ref": "d" * 64, "disposition": "verified_empty_feed", "raw_entries": 0,
                      "observed_distinct": 0, "durable_captured_distinct": 0}],
    }
    if bounded_index:
        row.update(status="observation_incomplete", incomplete_source_observations=1, dispositions={"sampled": 1})
        row["receipts"][0].update(
            disposition="sampled", raw_entries=None,
            index_evidence={"parsed": 1, "partial": 0, "malformed": 1, "unavailable": 1},
        )

    def report(char, minute, scope="run", rank="daily_run_marker", day="2026-12-16"):
        import hashlib
        import json

        evidence = {"completion": "items" if bounded_index else "verified_empty", "outbox_fingerprint": char * 64, "publishers": [row]}
        digest = hashlib.sha256(json.dumps([day, evidence], sort_keys=True, separators=(",", ":")).encode()).hexdigest()
        return {
            "sync_key": f"full:{day}:{scope}", "run_date": day,
            "run": {"generated_at": f"2026-12-16T05:{minute:02d}:00Z", "completion_time_source": rank,
                    "item_count": 1 if bounded_index else 0, "item_identity_fingerprint": "d" * 64,
                    "source_capture": evidence, "source_capture_digest": digest},
        }
    endpoint = "/discover/catalog/upsert-batch"
    for invalid in [report("a", 2, "chunk:0"), report("a", 2, day="2026-12-15")]:
        response = catalog_sync_client.post(endpoint, headers=_AUTH, json=invalid)
        assert response.status_code == 400 and "X-ReaderPod-Source-Capture-Final" not in response.headers
    assert not DiscoverDailyRunLedger.objects.exists()

    newest = report("b", 3)
    for _ in range(2):
        response = catalog_sync_client.post(endpoint, headers=_AUTH, json=newest)
        assert response.status_code == 200
        assert response.headers["X-ReaderPod-Source-Capture-Final"] == ("b" * 64 + ":" + newest["run"]["source_capture_digest"])
    for stale in [report("a", 2), report("a", 4, rank="legacy_snapshot_generated_at"), report("a", 3)]:
        response = catalog_sync_client.post(endpoint, headers=_AUTH, json=stale)
        assert response.status_code == 409 and response.json()["code"] == "source_capture_superseded"
        assert "X-ReaderPod-Source-Capture-Final" not in response.headers
        assert response.headers["Cache-Control"] == "private, no-store"
        assert response.headers["X-ReaderPod-Source-Capture-Superseded"] == (
            stale["run"]["source_capture"]["outbox_fingerprint"] + ":" + stale["run"]["source_capture_digest"]
        )
    stored = DiscoverDailyRunLedger.objects.get().per_source_metrics["edge_snapshot"]["source_capture"]
    assert stored["outbox_fingerprint"] == "b" * 64
    assert stored["publishers"][0]["receipts"] == row["receipts"]

    import json
    from io import StringIO

    from django.core.management import call_command

    output = StringIO()
    call_command("read_source_capture_evidence", day=newest["run_date"], publisher=row["publisher"], stdout=output)
    provenance = json.loads(output.getvalue())
    assert provenance["day"] == newest["run_date"]
    assert provenance["completed_at"] == newest["run"]["generated_at"]
    assert provenance["outbox_fingerprint"] + ":" + provenance["settlement_digest"] == (
        "b" * 64 + ":" + newest["run"]["source_capture_digest"]
    )
    assert provenance["settlement_digest"] != provenance["evidence_digest"]
    assert provenance["status"] == "no_exact_enrollment" and provenance["durable_captured_distinct"] is None


@pytest.mark.parametrize("ordering", [
    "legacy_first", "edge_first", "edge_during_legacy", "unsealed_edge_first", "unsealed_edge_after",
])
def test_signed_edge_settlement_retained_after_both_completion_orders(catalog_sync_client, ordering):
    import hashlib
    import json

    from apps.discovery.jev.client import JevDecisionClient
    from apps.discovery.supply import HttpConditionalResponse, run_daily_discover_pipeline

    day = "2026-12-15"
    source = DiscoverySource.objects.create(
        name="Synthetic legacy feed", site_domain="legacy.example.org", feed_url="https://legacy.example.org/rss",
        is_active=True,
    )
    evidence = {"completion": "verified_empty", "outbox_fingerprint": "a" * 64, "publishers": [{
        "publisher": "legacy.example.org", "sources": 1, "status": "zero_captured",
        "incomplete_source_observations": 0, "durable_captured_distinct": 0,
        "dispositions": {"verified_empty_feed": 1}, "receipts": [{
            "feed_ref": "d" * 64, "disposition": "verified_empty_feed", "raw_entries": 0,
            "observed_distinct": 0, "durable_captured_distinct": 0,
        }],
    }]}
    digest = hashlib.sha256(json.dumps([day, evidence], sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    data = {
        "sync_key": f"full:{day}:run", "run_date": day,
        "run": {"generated_at": f"{day}T05:00:00Z", "completion_time_source": "daily_run_marker",
                "source_count": 8, "source_capture": evidence, "source_capture_digest": digest},
    }

    def replicate():
        reply = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=_AUTH, json=data)
        assert reply.status_code == 200
        assert reply.headers["X-ReaderPod-Source-Capture-Final"] == "a" * 64 + ":" + digest

    legacy_fetches = 0

    def fetch(*_args):
        nonlocal legacy_fetches
        legacy_fetches += 1
        if ordering == "edge_during_legacy":
            replicate()
        return HttpConditionalResponse(status_code=304)

    if ordering.startswith("unsealed_edge"):
        old_run = {
            "sync_key": f"full:{day}:run", "run_date": day,
            "run": {"generated_at": f"{day}T06:00:00Z", "completion_time_source": "daily_run_marker",
                    "source_count": 99, "item_count": 1},
        }

        def unsealed(payload):
            reply = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=_AUTH, json=payload)
            assert reply.status_code == 200
            assert "X-ReaderPod-Source-Capture-Final" not in reply.headers

        if ordering == "unsealed_edge_first":
            unsealed(old_run)
            assert DiscoverDailyRunLedger.objects.get(run_date=day).sources_eligible == 99
        replicate()
        unsealed(old_run)
        old_run["run"]["generated_at"] = f"{day}T04:00:00Z"
        unsealed(old_run)
        # Ignoring the unsealed run metrics must not reject legitimate old
        # clients' catalog item upserts on the same endpoint.
        canonical = "https://www.bbc.com/news/articles/synthetic-compat-witness"
        batch = _payload(canonical)
        batch.update(old_run)
        unsealed(batch)
        assert CatalogItem.objects.filter(canonical_url=canonical).exists()
    else:
        if ordering == "edge_first":
            replicate()
        run_daily_discover_pipeline(
            run_date=day, sources=[source], fetcher=fetch, jev_client=JevDecisionClient(api_key=""), force=True,
        )
        if ordering == "legacy_first":
            replicate()
        assert legacy_fetches == (0 if ordering == "edge_first" else 1)
    stored = DiscoverDailyRunLedger.objects.get(run_date=day)
    assert stored.sources_eligible == 8
    assert stored.per_source_metrics["edge_snapshot"]["source_capture"] == evidence
    assert "Synthetic legacy feed" not in stored.per_source_metrics
    replicate()
    assert DiscoverDailyRunLedger.objects.filter(run_date=day).count() == 1


def test_removing_owner_paywall_membership_cannot_write_source_lifecycle(catalog_sync_client, monkeypatch):
    from apps.discovery import metadata_policy

    domain = "policy-toggle.example.org"
    sources = [
        DiscoverySource.objects.create(
            name=f"Fixture {name}", site_domain=domain,
            feed_url=f"https://{domain}/{name}", is_active=active, is_withdrawn=withdrawn,
        )
        for name, active, withdrawn in (
            ("active", True, False), ("manual-pause", False, False),
            ("withdrawn", False, True), ("old-unlabelled", False, False),
        )
    ]
    before = {s.feed_url: (s.is_active, s.is_withdrawn, s.updated_at) for s in sources}
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    for domains, held in ((frozenset({domain}), True), (frozenset(), False)):
        monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", domains)
        assert metadata_policy.discover_owner_paywall_held(domain) is held
        for path in ("/discover/catalog/source-states", "/discover/catalog/source-directory?purpose=acquisition"):
            response = catalog_sync_client.get(path, headers=headers)
            assert response.status_code == 200
            observed = {
                row["feed_url"]: (row["is_active"], row["is_withdrawn"])
                for row in response.json()["sources"] if row["feed_url"] in before
            }
            assert observed == {key: values[:2] for key, values in before.items()}
        assert {
            s.feed_url: (s.is_active, s.is_withdrawn, s.updated_at)
            for s in DiscoverySource.objects.filter(pk__in=[source.pk for source in sources])
        } == before


def test_django_source_disposition_and_manual_sync_restore_only_active_paywall_overlay(
    catalog_sync_client, monkeypatch,
):
    from django.utils import timezone

    from apps.discovery import metadata_policy
    from apps.discovery.author_arrivals import author_feed_directory
    from apps.discovery.models import AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
    from apps.discovery.registry import _author_bibliography_source_key

    domain = "manual-overlay.example.org"
    open_domain = "open-alias.example.org"
    held = frozenset({domain})
    removed = frozenset()

    # 1. Exact precedence parity with Worker sourcePollingDisposition.
    assert metadata_policy.source_polling_disposition(
        site_domain=domain, feed_url=f"https://{domain}/rss", is_active=True, is_withdrawn=False, policy=held,
    ) == "policy_hold"
    assert metadata_policy.source_polling_disposition(
        site_domain=open_domain, feed_url=f"https://feeds.{domain}/rss", is_active=True, is_withdrawn=False, policy=held,
    ) == "policy_hold"
    assert metadata_policy.source_polling_disposition(
        site_domain=domain, feed_url=f"https://{domain}/rss", is_active=True, is_withdrawn=False, policy=removed,
    ) == "active"
    for policy in (held, removed):
        assert metadata_policy.source_polling_disposition(
            site_domain=domain, feed_url=f"https://{domain}/rss", is_active=False, is_withdrawn=False, policy=policy,
        ) == "paused"
        assert metadata_policy.source_polling_disposition(
            site_domain=domain, feed_url=f"https://{domain}/rss", is_active=False, is_withdrawn=True, policy=policy,
        ) == "withdrawn"
        assert metadata_policy.source_polling_disposition(
            site_domain=domain, feed_url=f"https://{domain}/rss", is_active=True, is_withdrawn=True, policy=policy,
        ) == "withdrawn"

    # 2. Manual refresh upsert-batch obeys paywall overlay + canonical alias vetoes + lifecycle flags.
    active_matched = DiscoverySource.objects.create(
        name="Manual Matched", site_domain=domain, feed_url=f"https://feeds.{domain}/rss", is_active=True,
    )
    active_by_feed = DiscoverySource.objects.create(
        name="Manual By Feed", site_domain=open_domain, feed_url=f"https://syndication.{domain}/rss", is_active=True,
    )
    paused = DiscoverySource.objects.create(
        name="Manual Paused", site_domain=domain, feed_url=f"https://{domain}/paused", is_active=False,
    )
    withdrawn = DiscoverySource.objects.create(
        name="Manual Withdrawn", site_domain=domain, feed_url=f"https://{domain}/withdrawn",
        is_active=False, is_withdrawn=True,
    )
    conflict_active = DiscoverySource.objects.create(
        name="Manual Conflict", site_domain=domain, feed_url=f"https://{domain}/conflict", is_active=True,
    )
    DiscoverySource.objects.create(
        name="Manual Conflict Paused Alias", site_domain=domain,
        feed_url=f"https://{domain}/conflict/", is_active=False,
    )

    def manual_batch(sync_suffix: str, source: DiscoverySource, item_domain: str, slug_path: str):
        return catalog_sync_client.post(
            "/discover/catalog/upsert-batch",
            headers=_AUTH,
            json={
                "run_date": "2026-12-16",
                "sync_key": f"free-refresh:manual:{sync_suffix}",
                "sources": [],
                "items": [
                    {
                        "manual_feed_url": source.feed_url,
                        "canonical_url": f"https://{item_domain}/{slug_path}",
                        "title": f"Manual Story {slug_path}",
                        "summary": "",
                        "source_slug": f"slug-{slug_path}",
                        "source_name": source.name,
                        "source_domain": item_domain,
                    }
                ],
            },
        )

    # While excluded: active sources are blocked without mutating is_active.
    monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", held)
    for idx, (src, host) in enumerate(((active_matched, domain), (active_by_feed, open_domain))):
        resp = manual_batch(f"held-{idx}", src, host, f"held-{idx}")
        assert resp.status_code == 200
        assert resp.json()["blocked_items"] == 1
        assert resp.json()["items_upserted"] == 0
        src.refresh_from_db()
        assert src.is_active is True

    # After removal: both active sources automatically succeed; paused, withdrawn, and alias-vetoed stay blocked.
    monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", removed)
    for idx, (src, host) in enumerate(((active_matched, domain), (active_by_feed, open_domain))):
        resp = manual_batch(f"restored-{idx}", src, host, f"restored-{idx}")
        assert resp.status_code == 200
        assert resp.json()["blocked_items"] == 0
        assert resp.json()["items_upserted"] == 1
    for idx, src in enumerate((paused, withdrawn, conflict_active)):
        resp = manual_batch(f"stays-off-{idx}", src, domain, f"stays-off-{idx}")
        assert resp.status_code == 200
        assert resp.json()["blocked_items"] == 1
        assert resp.json()["items_upserted"] == 0

    # 3. Author bibliography feed directory & pending Jev route also restore cleanly on overlay removal.
    author_domain = "author-overlay.example.org"
    active_author = AuthorProfile.objects.create(
        display_name="Active Overlay Writer",
        normalized_name="active overlay writer",
        primary_domain=author_domain,
        feed_url=f"https://{author_domain}/feed.xml",
    )
    active_author_src = DiscoverySource.objects.create(
        name="Active Author Bib",
        site_domain=author_domain,
        feed_url=_author_bibliography_source_key(active_author.feed_url),
        discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
        is_active=True,
    )
    paused_author_domain = "paused-author-overlay.example.org"
    paused_author = AuthorProfile.objects.create(
        display_name="Paused Overlay Writer",
        normalized_name="paused overlay writer",
        primary_domain=paused_author_domain,
        feed_url=f"https://{paused_author_domain}/feed.xml",
    )
    DiscoverySource.objects.create(
        name="Paused Author Bib",
        site_domain=paused_author_domain,
        feed_url=_author_bibliography_source_key(paused_author.feed_url),
        discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
        is_active=False,
    )
    pending_article = CanonicalArticle.objects.create(
        url_hash="h_pending_author_overlay",
        canonical_url=f"https://{author_domain}/essay-1",
        source_domain=author_domain,
        title="Pending Author Essay",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    CatalogItem.objects.create(
        article=pending_article,
        source=active_author_src,
        url_hash="h_pending_author_overlay",
        canonical_url=pending_article.canonical_url,
        title="Pending Author Essay",
        source_name=author_domain,
        source_domain=author_domain,
        rights_basis="author_feed_or_archive_metadata_only",
        rights_state=CatalogItem.RightsState.METADATA_ONLY,
        discovered_at=timezone.now(),
    )

    monkeypatch.setattr(
        metadata_policy,
        "DISCOVER_OWNER_PAYWALL_DOMAINS",
        frozenset({author_domain, paused_author_domain}),
    )
    assert author_feed_directory().feeds == []
    pending_held = catalog_sync_client.get(
        "/discover/catalog/author-pending?since=2020-01-01T00:00:00Z", headers=_AUTH,
    )
    assert pending_held.status_code == 200
    assert pending_held.json()["items"] == []

    monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", removed)
    assert [f.source_domain for f in author_feed_directory().feeds] == [author_domain]
    pending_restored = catalog_sync_client.get(
        "/discover/catalog/author-pending?since=2020-01-01T00:00:00Z", headers=_AUTH,
    )
    assert pending_restored.status_code == 200
    assert [row["canonical_url"] for row in pending_restored.json()["items"]] == [pending_article.canonical_url]
    active_author_src.refresh_from_db()
    assert active_author_src.is_active is True
def test_source_directory_bounds_author_and_substack_lookups_while_keeping_collisions_and_vetoes(
    catalog_sync_client,
):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    DiscoverySource.objects.bulk_create([
        DiscoverySource(name="Upper Author", feed_url="https://upper-author.example/feed", site_domain="upper-author.example"),
        DiscoverySource(name="Colliding Site", feed_url="https://collide.example/feed", site_domain="collide.example"),
        DiscoverySource(name="Custom Sub Feed", feed_url="https://custom-sub.example/rss", site_domain="custom-sub.example"),
    ])
    AuthorProfile.objects.create(
        display_name="Upper Writer",
        normalized_name="upper writer",
        primary_domain="WWW.UPPER-AUTHOR.EXAMPLE",
        feed_url="https://upper-author.example/feed",
    )
    AuthorProfile.objects.create(
        display_name="Writer One",
        normalized_name="writer one",
        primary_domain="collide.example",
        feed_url="https://collide.example/feed",
    )
    AuthorProfile.objects.create(
        display_name="Writer Two",
        normalized_name="writer two",
        primary_domain="collide.example",
        feed_url="https://collide.example/feed",
    )
    alias_owner = AuthorProfile.objects.create(
        display_name="Substack Owner",
        normalized_name="substack owner",
        primary_domain="hosted-only.substack.com",
    )
    AuthorIdentity.objects.create(
        author=alias_owner,
        domain="hosted-only.substack.com",
        platform="substack",
        feed_url="https://www.custom-sub.example/feed",
    )
    noise_authors = AuthorProfile.objects.bulk_create([
        AuthorProfile(
            display_name=f"Noise {i}",
            normalized_name=f"noise {i}",
            primary_domain=f"unrelated-author-{i}.example",
            feed_url=f"https://unrelated-author-{i}.example/feed",
        )
        for i in range(150)
    ])
    AuthorIdentity.objects.bulk_create([
        AuthorIdentity(
            author=author,
            domain=f"hosted-{i}.substack.com",
            platform="substack",
            feed_url=f"https://hosted-{i}.substack.com/feed",
        )
        for i, author in enumerate(noise_authors)
    ])

    with CaptureQueriesContext(connection) as queries:
        response = catalog_sync_client.get("/discover/catalog/source-directory", headers=_AUTH)

    assert response.status_code == 200
    # 1 operating_policy PK read (#301) + 1 DiscoverySource query + 2 bounded IN lookups (#292)
    assert len(queries) <= 4
    author_sql = next(q["sql"] for q in queries if "discovery_author_profile" in q["sql"])
    assert " IN (" in author_sql
    by_domain = {row["domain"]: row for row in response.json()["sources"]}
    assert by_domain["upper-author.example"]["default_author"] == "Upper Writer"
    assert by_domain["upper-author.example"]["kind"] == "author"
    assert by_domain["collide.example"]["default_author"] is None
    assert by_domain["collide.example"]["kind"] == "publisher"
    assert by_domain["custom-sub.example"]["source_category"] == "substack"


def test_signed_in_recent_signals_uses_correlated_exists_not_full_catalog_in_subquery():
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.accounts.models import UserProfile
    from apps.discovery.models import UserPreference, UserSignal
    from apps.discovery.service import _get_user_recent_signals
    from apps.extraction.security import canonicalize_url
    from apps.library.models import CanonicalArticle

    user = UserProfile.objects.create(clerk_user_id="user_exists_check_292", email="exists@example.com")
    pref = UserPreference.objects.create(user=user, personalization_enabled=True, preferred_topics=["science"])
    src = DiscoverySource.objects.create(
        name="Active Feed", feed_url="https://exists-feed.example/rss", site_domain="exists-feed.example",
    )
    active_url, active_hash = canonicalize_url("https://exists-feed.example/active")
    hidden_url, hidden_hash = canonicalize_url("https://exists-feed.example/hidden")
    active_art = CanonicalArticle.objects.create(
        url_hash=active_hash, canonical_url=active_url, source_domain="exists-feed.example", title="Active",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    hidden_art = CanonicalArticle.objects.create(
        url_hash=hidden_hash, canonical_url=hidden_url, source_domain="exists-feed.example", title="Hidden",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC, access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    active_item = CatalogItem.objects.create(
        article=active_art, source=src, url_hash=active_hash, canonical_url=active_url, title="Active",
        source_name="Active Feed", source_domain="exists-feed.example",
        rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
    )
    hidden_item = CatalogItem.objects.create(
        article=hidden_art, source=src, url_hash=hidden_hash, canonical_url=hidden_url, title="Hidden",
        source_name="Active Feed", source_domain="exists-feed.example", is_suppressed=True,
        rights_state=CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
    )
    UserSignal.objects.create(
        user=user, catalog_item=active_item, event_type=UserSignal.EventType.COMPLETION, dwell_seconds=60,
    )
    UserSignal.objects.create(
        user=user, catalog_item=hidden_item, event_type=UserSignal.EventType.COMPLETION, dwell_seconds=60,
    )

    with CaptureQueriesContext(connection) as queries:
        signals = _get_user_recent_signals(user, pref)

    assert len(queries) == 1
    assert [s.catalog_item_id for s in signals] == [active_item.id]
    assert "EXISTS(" in queries[0]["sql"]
    assert '"catalog_item_id" IN (SELECT' not in queries[0]["sql"]


@pytest.mark.parametrize("seed", range(12))
def test_catalog_replay_prefix_keeps_latest_projection_and_independent_audit(catalog_sync_client, seed):
    """#208–219. A retry can carry older metadata but a more recent run, or vice versa."""
    from random import Random

    rng = Random(seed)
    url = f"https://www.bbc.com/news/articles/replay-{seed}"
    revisions = rng.sample(range(10, 59), 5)
    deliveries = list(zip(revisions, reversed(revisions), strict=True))
    deliveries.extend(rng.choices(deliveries, k=3))
    rng.shuffle(deliveries)
    latest_item = latest_run = 0
    for projection, run in deliveries:
        payload = _payload(url)
        payload["projection_version"] = f"2026-12-10T05:{projection}:00Z"
        payload["items"][0].update(
            title=f"Article revision {projection}", external_bookmarks=projection * 11,
            quality_weight=projection / 100,
        )
        payload["run"] = _edge_run_payload(
            f"2026-12-10T06:{run}:00Z", item_count=run, jev_input_tokens=run * 101,
        )
        response = catalog_sync_client.post(
            "/discover/catalog/upsert-batch",
            headers={"X-Worker-Secret": "test-catalog-worker-secret"},
            json=payload,
        )
        assert response.status_code == 200, response.content
        latest_item = max(latest_item, projection)
        latest_run = max(latest_run, run)
        item = CatalogItem.objects.get(canonical_url=url)
        assert item.title == f"Article revision {latest_item}"
        assert item.ranking_features["external_bookmarks"] == latest_item * 11
        assert item.ranking_features["source_prior"] == pytest.approx(latest_item / 100)
        ledger = DiscoverDailyRunLedger.objects.get(run_date=payload["run_date"])
        assert ledger.completed_at == datetime(2026, 12, 10, 6, latest_run, tzinfo=UTC)
        assert ledger.items_created == latest_run
        assert ledger.jev_input_tokens == latest_run * 101
        assert ledger.per_source_metrics["edge_snapshot"]["failed_source_slugs"] == ["failed-source"]


@pytest.mark.parametrize("same_projection", [True, False])
@pytest.mark.parametrize("lag_minutes", [1, 7, 29, 59])
def test_durable_run_times_correct_only_the_matching_legacy_projection(catalog_sync_client, same_projection, lag_minutes):
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    payload = _payload("https://www.bbc.com/news/articles/audit-identity")
    for attempt, trusted in enumerate([False, True, True, False]):
        minute = 0 if trusted else lag_minutes
        identity = "new" if same_projection or not trusted else "other"
        payload["run"] = _edge_run_payload(
            f"2026-12-10T06:{minute:02}:00Z",
            item_count=12 if identity == "new" else 9,
            jev_input_tokens=720 if identity == "new" else 501,
            completion_time_source="daily_run_marker" if trusted else None,
            item_identity_fingerprint=identity,
        )
        response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
        assert response.status_code == 200, response.content
        ledger = DiscoverDailyRunLedger.objects.get(run_date=payload["run_date"])
        expected_minute = 0 if same_projection and attempt else lag_minutes
        assert ledger.completed_at == datetime(2026, 12, 10, 6, expected_minute, tzinfo=UTC)
        assert ledger.items_created == 12
        assert ledger.jev_input_tokens == 720


@pytest.mark.parametrize("missing", list(_complete_jev_answers()))
def test_decision_requires_all_answers_then_replays_exactly_once(catalog_sync_client, missing):
    headers = {"X-Worker-Secret": "test-catalog-worker-secret"}
    url = f"https://www.bbc.com/news/articles/assessment-{missing}"
    payload = _payload(url)
    item = payload["items"][0]
    answers = _complete_jev_answers()
    partial = {key: value for key, value in answers.items() if key != missing}
    item.update(
        jev_evidence_hash="c" * 64, jev_input_tokens=987, jev_output_tokens=23,
        jev_request_correlation_id=f"assessment-{missing}", jev_evidence_level="excerpt",
        jev_model_id="jev-1.14.0", jev_primary_topic="science", jev_secondary_topics=["technology"],
    )
    decision_id = None
    for step, evidence in enumerate([partial, answers, partial, dict(reversed(list(answers.items())))]):
        item["jev_answers"] = evidence
        response = catalog_sync_client.post("/discover/catalog/upsert-batch", headers=headers, json=payload)
        assert response.status_code == 200, response.content
        decisions = ArticleDecision.objects.filter(catalog_item__canonical_url=url)
        if not step:
            assert not decisions.exists()
            continue
        decision = decisions.get()
        assert decision.answers_json == answers
        assert decision.input_tokens == 987 and decision.output_tokens == 23
        assert decision.request_correlation_id == f"assessment-{missing}"
        if decision_id is not None:
            assert decision.pk == decision_id
        decision_id = decision.pk


@pytest.mark.parametrize("invalid", [
    {}, {"jev_evidence_hash": None}, {"jev_evidence_hash": "  "},
    {"jev_evidence_hash": "a" * 63}, {"jev_evidence_hash": "a" * 65},
    {"jev_evidence_hash": "a" * 63 + "g"},
], ids=["missing", "null", "blank", "short", "long", "nonhex"])
def test_complete_answers_need_valid_evidence_before_recording_a_decision(catalog_sync_client, invalid):
    url = "https://www.bbc.com/news/articles/assessment-evidence"
    payload = _payload(url)
    item = payload["items"][0]
    answers = _complete_jev_answers()
    digest = "0123456789abcdef" * 4

    def send(evidence, score, correlation):
        row = {**item, **evidence, "jev_answers": answers, "jev_composite_score": score,
               "jev_request_correlation_id": correlation}
        response = catalog_sync_client.post(_BATCH, headers=_AUTH, json={**payload, "items": [row]})
        assert response.status_code == 200, response.content
        assert response.json()["items_upserted"] == 1 and response.json()["skipped_items"] == 0

    send(invalid, 0.1, "missing-proof")
    assert not ArticleDecision.objects.exists()
    send({"jev_evidence_hash": digest.upper()}, 0.86, "complete-proof")
    original = ArticleDecision.objects.values().get()
    assert original["catalog_item_id"] == CatalogItem.objects.get(canonical_url=url).pk
    assert original["evidence_hash"] == digest and original["answers_json"] == answers
    assert original["request_correlation_id"] == "complete-proof"
    assert original["composite_score"] == pytest.approx(0.86)
    answers["is_standalone_reading"]["noul"] = 0.02
    for evidence in (invalid, {"jev_evidence_hash": digest}, invalid):
        send(evidence, 0.01, "late-replay")
        assert ArticleDecision.objects.values().get() == original


@pytest.mark.parametrize(
    ("url", "source_domain", "feed_url", "should_accept"),
    [
        (
            "https://www.bbc.co.uk/news/articles/alias-refresh",
            "bbc.com",
            "https://feeds.bbci.co.uk/news/rss.xml",
            True,
        ),
        (
            "https://science.nasa.gov/missions/europa-refresh",
            "nasa.gov",
            "https://www.nasa.gov/rss/dyn/breaking_news.rss",
            True,
        ),
        (
            "https://alice.github.io/posts/tenant-spoof",
            "github.io",
            "https://github.io/feed.xml",
            False,
        ),
    ],
)
def test_reading_refresh_honors_verified_host_aliases_and_safe_subdomains(
    catalog_sync_client, url, source_domain, feed_url, should_accept
):
    from apps.discovery.public_metadata import public_host

    source = DiscoverySource.objects.create(
        name="Publisher Source",
        site_domain=source_domain,
        feed_url=feed_url,
        is_active=True,
        is_withdrawn=False,
    )
    canonical, digest = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        url_hash=digest,
        canonical_url=canonical,
        source_domain=source_domain,
        title="Verified Alias Story",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    row = CatalogItem.objects.create(
        source=source,
        article=article,
        url_hash=digest,
        canonical_url=canonical,
        title="Verified Alias Story",
        summary="Public summary text",
        source_name="Publisher Source",
        source_domain=source_domain,
        published_at=None,
    )

    payload = _payload(canonical)
    payload["sync_key"] = "jev-refresh:reading:2026-12-23:0"
    item = payload["items"][0]
    item.update(
        source_slug=f"catalog-{source.pk}",
        source_domain=public_host(canonical),
        title=row.title,
        summary=row.summary,
        jev_primary_topic="science",
        jev_evidence_hash="d" * 64,
        jev_answers=_complete_jev_answers(),
    )

    response = catalog_sync_client.post(_BATCH, headers=_AUTH, json=payload)
    assert response.status_code == 200
    ack = response.json()
    if should_accept:
        assert ack["items_upserted"] == 1 and ack["blocked_items"] == 0
        assert ArticleDecision.objects.filter(catalog_item=row).exists()
    else:
        assert ack["items_upserted"] == 0 and ack["blocked_items"] == 1
        assert not ArticleDecision.objects.filter(catalog_item=row).exists()


def test_upsert_edge_daily_run_ledger_recovers_from_concurrent_create_integrity_error(monkeypatch):
    from datetime import timedelta

    from django.db import IntegrityError
    from django.utils import timezone

    from apps.discovery.catalog_sync_api import (
        DiscoverCatalogSyncRunSchema,
        _upsert_edge_daily_run_ledger,
    )
    from apps.discovery.models import DiscoverDailyRunLedger

    run_date = "2026-12-28"
    first_at = timezone.now()
    second_at = first_at + timedelta(seconds=5)
    # Concurrent worker already committed the run_date row outside this transaction's initial snapshot.
    DiscoverDailyRunLedger(
        run_date=run_date,
        started_at=first_at,
        completed_at=first_at,
        status="completed",
        sources_eligible=188,
        sources_synced=185,
        items_created=8000,
        per_source_metrics={
            "edge_snapshot": {"generated_at": first_at.isoformat(), "item_count": 8000}
        },
    ).save()

    orig_select_for_update = DiscoverDailyRunLedger.objects.select_for_update
    select_calls = {"count": 0}
    create_calls = {"count": 0}

    def select_missing_first():
        select_calls["count"] += 1
        if select_calls["count"] == 1:
            return orig_select_for_update().none()
        return orig_select_for_update()

    def create_raises_integrity_error(**kwargs):
        create_calls["count"] += 1
        raise IntegrityError("duplicate key value violates unique constraint")

    monkeypatch.setattr(DiscoverDailyRunLedger.objects, "select_for_update", select_missing_first)
    monkeypatch.setattr(DiscoverDailyRunLedger.objects, "create", create_raises_integrity_error)
    run = DiscoverCatalogSyncRunSchema(
        generated_at=second_at,
        source_count=188,
        synced_sources=185,
        item_count=8961,
    )
    assert _upsert_edge_daily_run_ledger(run_date, run) is True
    assert select_calls["count"] == 2
    assert create_calls["count"] == 1
    ledger = DiscoverDailyRunLedger.objects.get(run_date=run_date)
    assert ledger.items_created == 8961


def test_upsert_batch_skips_redundant_source_updates_within_verification_window(catalog_sync_client):
    from datetime import timedelta

    from django.db import connection
    from django.test.utils import CaptureQueriesContext
    from django.utils import timezone

    url1 = "https://www.bbc.com/news/articles/chunk-1"
    url2 = "https://www.bbc.com/news/articles/chunk-2"
    first_resp = catalog_sync_client.post(_BATCH, headers=_AUTH, json=_payload(url1))
    assert first_resp.status_code == 200
    src = DiscoverySource.objects.get(feed_url="https://feeds.bbci.co.uk/news/rss.xml")
    first_verified_at = src.feed_verified_at
    assert first_verified_at is not None

    with CaptureQueriesContext(connection) as second_queries:
        second_resp = catalog_sync_client.post(_BATCH, headers=_AUTH, json=_payload(url2))
    assert second_resp.status_code == 200
    src.refresh_from_db()
    assert src.feed_verified_at == first_verified_at
    assert not any(
        'update "discovery_source"' in q["sql"].lower()
        for q in second_queries
    )

    # Stale verification (>15m) or descriptive metadata changes still persist cleanly.
    stale_at = timezone.now() - timedelta(minutes=20)
    DiscoverySource.objects.filter(pk=src.pk).update(feed_verified_at=stale_at)
    third_resp = catalog_sync_client.post(_BATCH, headers=_AUTH, json=_payload(url1))
    assert third_resp.status_code == 200
    src.refresh_from_db()
    assert src.feed_verified_at > stale_at


def test_source_directory_fast_slugify_parity_and_constant_query_count(catalog_sync_client):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext
    from django.utils.text import slugify

    from apps.discovery.catalog_sync_api import (
        DiscoverCatalogSourceDirectoryResponseSchema,
        _fast_slugify,
    )

    for sample in [
        "Pragmatic Engineer - blog.pragmaticengineer.com",
        "Café & Téchnology — le-monde.fr",
        "___Leading_And--Trailing---Dashes___",
        "   ",
        "HN · Algolia (Top)",
    ]:
        assert _fast_slugify(sample) == slugify(sample)

    sources = [
        DiscoverySource(
            name=f"Scale Feed {idx}",
            feed_url=f"https://scale-{idx}.example.org/rss.xml",
            site_domain=f"scale-{idx}.example.org",
            source_kind=DiscoverySource.SourceKind.RSS,
            source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
            is_active=True,
        )
        for idx in range(20)
    ]
    sources.append(
        DiscoverySource(
            name="Substack Writer",
            feed_url="https://writer.substack.com/feed",
            site_domain="writer.example.org",
            source_kind=DiscoverySource.SourceKind.RSS,
            source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
            is_active=True,
        )
    )
    DiscoverySource.objects.bulk_create(sources)

    with CaptureQueriesContext(connection) as acq_queries:
        acq_resp = catalog_sync_client.get(
            "/discover/catalog/source-directory?purpose=acquisition",
            headers=_AUTH,
        )
    assert acq_resp.status_code == 200
    assert len(acq_queries) <= 3
    acq_payload = acq_resp.json()
    DiscoverCatalogSourceDirectoryResponseSchema.model_validate(acq_payload)
    assert acq_payload["purpose"] == "acquisition"
    assert acq_payload["operating_policy"] is None
    by_feed = {row["feed_url"]: row for row in acq_payload["sources"]}
    assert by_feed["https://writer.substack.com/feed"]["source_category"] == "substack"
    assert by_feed["https://scale-0.example.org/rss.xml"]["slug"] == slugify("Scale Feed 0-scale-0.example.org")

    with CaptureQueriesContext(connection) as full_queries:
        full_resp = catalog_sync_client.get(
            "/discover/catalog/source-directory",
            headers=_AUTH,
        )
    assert full_resp.status_code == 200
    assert len(full_queries) <= 5
    full_payload = full_resp.json()
    DiscoverCatalogSourceDirectoryResponseSchema.model_validate(full_payload)
    assert full_payload["purpose"] is None
    assert full_payload["operating_policy"] is not None


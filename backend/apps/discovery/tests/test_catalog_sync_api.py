"""Edge -> PostgreSQL Discover catalog sync contract tests."""

from __future__ import annotations

from datetime import UTC, datetime

import pytest
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.discovery.catalog_sync_api import router as catalog_sync_router
from apps.discovery.models import CatalogItem, DiscoverySource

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
            }
        ],
    }


def test_catalog_sync_requires_worker_or_clerk_auth_and_enforces_batch_bound(catalog_sync_client):
    unauthenticated = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        json=_payload("https://www.bbc.com/news/articles/sync-test"),
    )
    assert unauthenticated.status_code == 401

    too_large = _payload("https://www.bbc.com/news/articles/sync-test")
    too_large["items"] = too_large["items"] * 101
    response = catalog_sync_client.post(
        "/discover/catalog/upsert-batch",
        headers={"X-Worker-Secret": "test-catalog-worker-secret"},
        json=too_large,
    )
    assert response.status_code == 400
    assert response.json()["code"] == "batch_too_large"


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


def test_openapi_schema_exposes_catalog_sync_route():
    from readerpod.api import api

    schema = api.get_openapi_schema()
    assert "/v1/discover/catalog/upsert-batch" in (schema.get("paths") or {})

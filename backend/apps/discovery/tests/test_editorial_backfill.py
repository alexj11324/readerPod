"""Worker-only editorial facet persistence and cursor behavior."""

from uuid import UUID

import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.discovery.catalog_sync_api import router
from apps.discovery.editorial_taxonomy import build_facets
from apps.discovery.models import ArticleDecision, AuthorProfile, CatalogItem
from apps.discovery.registry import upsert_author_articles
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db

PATH = "/discover/catalog/editorial-backfill"
BATCH = "/discover/catalog/upsert-batch"
AUTH = {"X-Worker-Secret": "test-editorial-worker"}


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", AUTH["X-Worker-Secret"])
    api = NinjaAPI(urls_namespace="test_editorial_backfill_api")
    api.add_router("/discover", router)
    return TestClient(api)


def _items(count):
    articles = [
        CanonicalArticle(
            id=UUID(int=i),
            url_hash=f"{i:064x}",
            canonical_url=f"https://news.example/p/{i}",
            title="OpenAI releases a new AI model",
            source_domain="news.example",
        )
        for i in range(1, count + 1)
    ]
    CanonicalArticle.objects.bulk_create(articles)
    CatalogItem.objects.bulk_create(
        [
            CatalogItem(
                id=a.pk,
                article=a,
                url_hash=a.url_hash,
                title=a.title,
                canonical_url=a.canonical_url,
                source_domain=a.source_domain,
                source_name="News",
                summary="Artificial intelligence and machine learning",
                ranking_features={
                    "source_prior": 0.8,
                    "editorial_facets": {"version": "editorial_v2"},
                },
            )
            for a in articles
        ]
    )


def test_backfill_auth_stable_pages_and_idempotence(client):
    _items(251)
    assert client.post(PATH, json={"cursor": ""}).status_code == 401
    assert client.post(PATH, headers=AUTH, json={"cursor": "broken"}).status_code == 400
    with CaptureQueriesContext(connection) as queries:
        response = client.post(PATH, headers=AUTH, json={"cursor": ""})
    assert response.status_code == 200, response.content
    assert len(queries) <= 8
    page = response.json()
    assert page["scanned"] == page["updated"] == 250
    assert page["next_cursor"] == str(UUID(int=250))
    expected = build_facets(
        "OpenAI releases a new AI model", "Artificial intelligence and machine learning"
    )
    assert page["with_subtopics"] == 250 * bool(expected["subtopics"])
    assert page["with_entities"] == 250 * bool(expected["entities"])
    row = CatalogItem.objects.get(pk=UUID(int=1))
    assert row.ranking_features == {"source_prior": 0.8, "editorial_facets": expected}
    assert client.post(PATH, headers=AUTH, json={"cursor": ""}).json()["updated"] == 0
    last = client.post(PATH, headers=AUTH, json={"cursor": page["next_cursor"]}).json()
    assert last["scanned"] == last["updated"] == 1
    assert last["next_cursor"] == ""
    row.delete()
    exact = client.post(PATH, headers=AUTH, json={"cursor": ""}).json()
    assert exact["scanned"] == 250 and exact["next_cursor"] == ""


def test_backfill_ignores_nonpublic_suppressed_and_manual_rows(client):
    _items(7)
    CanonicalArticle.objects.filter(pk=UUID(int=1)).update(
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE
    )
    CatalogItem.objects.filter(pk=UUID(int=2)).update(is_dead_link=True)
    CatalogItem.objects.filter(pk=UUID(int=3)).update(is_suppressed=True)
    CatalogItem.objects.filter(pk=UUID(int=4)).update(
        rights_state=CatalogItem.RightsState.WITHDRAWN
    )
    CatalogItem.objects.filter(pk=UUID(int=5)).update(
        ranking_features={"editorial_facets": {"manual": True}}
    )
    ArticleDecision.objects.create(
        catalog_item_id=UUID(int=6), idempotency_key="manual", manually_overridden=True
    )
    CatalogItem.objects.filter(pk=UUID(int=7)).update(canonical_duplicate_of_id=UUID(int=2))
    before = list(CatalogItem.objects.order_by("pk").values())
    result = client.post(PATH, headers=AUTH, json={"cursor": ""}).json()
    assert result["updated"] == 0
    assert list(CatalogItem.objects.order_by("pk").values()) == before


def test_author_and_media_sync_populate_facets_and_jev_uses_saved_text(client):
    author = AuthorProfile.objects.create(display_name="Ada Writer", normalized_name="ada writer")
    title = "OpenAI releases a new AI model"
    summary = "Artificial intelligence and machine learning"
    expected = build_facets(title, summary)
    saved = upsert_author_articles(
        author, [{"title": title, "summary": summary, "url": "https://writer.example/post"}]
    )
    assert saved[0].catalog_item.ranking_features["editorial_facets"] == expected
    payload = {
        "sync_key": "media:batch",
        "run_date": "2026-12-10",
        "items": [
            {
                "canonical_url": "https://news.example/post",
                "title": title,
                "summary": summary,
                "source_slug": "news",
                "source_name": "News",
                "source_domain": "news.example",
            }
        ],
    }
    assert client.post(BATCH, headers=AUTH, json=payload).json()["items_upserted"] == 1
    row = CatalogItem.objects.get(canonical_url="https://news.example/post")
    assert row.ranking_features["editorial_facets"] == expected
    assert row.ranking_features["edge_sync_key"] == "media:batch"
    CatalogItem.objects.filter(pk=row.pk).update(ranking_features={"untouched": True})
    payload["sync_key"] = "jev-refresh:test"
    payload["items"][0].update(
        title="Do not replace", summary="", jev_assessed=True, jev_composite_score=0.7
    )
    assert client.post(BATCH, headers=AUTH, json=payload).json()["items_upserted"] == 1
    row.refresh_from_db()
    assert row.ranking_features["editorial_facets"] == expected
    assert row.ranking_features["untouched"]
    assert row.ranking_features["jev_composite_score"] == 0.7


def test_author_replay_rebuilds_from_stored_title_and_new_summary():
    author = AuthorProfile.objects.create(display_name="Ada Writer", normalized_name="ada writer")
    entry = {"title": "OpenAI", "url": "https://writer.example/new"}
    row = upsert_author_articles(author, [entry])[0].catalog_item
    assert row.ranking_features["editorial_facets"] == build_facets("OpenAI", "")
    upsert_author_articles(author, [dict(entry, title="Ignored revision", summary="Microsoft")])
    row.refresh_from_db()
    assert row.title == "OpenAI"
    assert row.ranking_features["editorial_facets"] == build_facets("OpenAI", "Microsoft")


@pytest.mark.django_db(transaction=True)
def test_backfill_waits_for_concurrent_metadata_and_preserves_features():
    from concurrent.futures import ThreadPoolExecutor
    from threading import Event

    from django.db import connections, transaction

    from apps.discovery.registry import refresh_editorial_facets

    if connection.vendor != "postgresql":
        pytest.skip("PostgreSQL row-level locking")
    _items(1)
    pk = UUID(int=1)
    locking = Event()

    def mark_lock(execute, sql, params, many, context):
        if "FOR UPDATE" in sql:
            locking.set()
        return execute(sql, params, many, context)

    def refresh():
        try:
            with connection.execute_wrapper(mark_lock):
                return refresh_editorial_facets([pk])
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=1) as pool:
        with transaction.atomic():
            CatalogItem.objects.filter(pk=pk).update(
                title="Microsoft", summary="", ranking_features={"new_score": 0.7}
            )
            result = pool.submit(refresh)
            assert locking.wait(timeout=10)
        assert result.result(timeout=15)["updated"] == 1
    assert CatalogItem.objects.get(pk=pk).ranking_features == {
        "new_score": 0.7,
        "editorial_facets": build_facets("Microsoft", ""),
    }

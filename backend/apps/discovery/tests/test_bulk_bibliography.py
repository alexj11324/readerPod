"""Batch behavior and race coverage for the author bibliography projection."""

from concurrent.futures import ThreadPoolExecutor
from threading import Barrier

import pytest
from django.db import connection, connections
from django.test.utils import CaptureQueriesContext

from apps.discovery.models import (
    ArticleDiscoveryEvidence,
    AuthorArticle,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
)
from apps.discovery.registry import upsert_author_articles
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db


def _author(name):
    return AuthorProfile.objects.create(
        display_name=name, normalized_name=name.lower(), primary_domain="journal.example"
    )


def _works(count):
    return [
        {
            "url": f"https://journal.example/essay/{index}",
            "title": f"Science essay number {index}",
            "evidence_url": f"https://journal.example/feed/{index}",
        }
        for index in range(count)
    ]


def test_cold_and_warm_snapshots_do_not_issue_queries_per_work():
    author = _author("Ada Writer")
    works = _works(20)
    for entries in (works, works[::-1]):
        with CaptureQueriesContext(connection) as queries:
            rows = upsert_author_articles(author, entries, reconcile_snapshot=True)
        assert len(queries) < 30, len(queries)
        assert [row.canonical_url for row in rows] == [entry["url"] for entry in entries]
        assert all(row.catalog_item_id and row.canonical_article_id for row in rows)
    assert DiscoverySource.objects.count() == len(works)
    assert ArticleDiscoveryEvidence.objects.count() == len(works)
    assert AuthorArticle.objects.count() == len(works)


def test_sparse_refresh_preserves_foreign_keys_metadata_and_withdrawal():
    author = _author("Grace Writer")
    first, second = _works(2)
    saved = upsert_author_articles(
        author,
        [
            dict(
                first,
                summary="Original",
                source_name="Journal",
                published_at="2026-01-01T00:00:00Z",
            ),
            second,
        ],
    )
    item = saved[0].catalog_item
    source_id = item.source_id
    CatalogItem.objects.filter(pk=item.pk).update(
        rights_state=CatalogItem.RightsState.WITHDRAWN, is_dead_link=True, topics=["science"]
    )
    result = upsert_author_articles(
        author,
        [
            dict(first, title="Revised title", evidence_url="https://journal.example/new-feed"),
            dict(
                second, summary="New summary", cover_image_url="https://journal.example/cover.jpg"
            ),
        ],
    )
    assert result[0].pk == saved[0].pk
    assert result[0].title == "Revised title"
    assert result[0].summary == "Original"
    assert result[0].published_at == saved[0].published_at
    assert result[0].source_name == "Journal"
    item.refresh_from_db()
    assert item.source_id == source_id
    assert item.topics == ["science"]
    assert item.rights_state == CatalogItem.RightsState.WITHDRAWN and item.is_dead_link
    assert item.discovery_evidence.count() == 2
    assert result[1].catalog_item.summary == "New summary"
    assert result[1].catalog_item.cover_image_url == "https://journal.example/cover.jpg"


@pytest.mark.django_db(transaction=True)
def test_concurrent_reverse_order_coauthor_snapshots_keep_both_bylines():
    if connection.vendor != "postgresql":
        pytest.skip("PostgreSQL row-level locking")
    first, second = _author("First Writer"), _author("Second Writer")
    works = _works(12)
    upsert_author_articles(first, works[:5])
    barrier = Barrier(2)

    def write(author, entries):
        try:
            barrier.wait(timeout=10)
            upsert_author_articles(author, entries, reconcile_snapshot=True)
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(write, first, works), pool.submit(write, second, works[::-1])]
        for job in jobs:
            job.result(timeout=30)
    assert AuthorArticle.objects.count() == len(works) * 2
    assert CatalogItem.objects.count() == CanonicalArticle.objects.count() == len(works)
    assert ArticleDiscoveryEvidence.objects.count() == len(works)
    expected = {first.display_name, second.display_name}
    for item in CatalogItem.objects.select_related("article"):
        assert {entry["name"] for entry in item.authors} == set(item.article.authors) == expected

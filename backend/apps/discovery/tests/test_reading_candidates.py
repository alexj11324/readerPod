"""Provenance, lifecycle and keyset guarantees of the private Worker inventory."""

from datetime import UTC, datetime, timedelta
from uuid import UUID

import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.discovery.catalog_sync_api import router
from apps.discovery.models import (
    ArticleDecision,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
)
from apps.discovery.registry import upsert_author_articles
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db
PATH = "/discover/catalog/reading-candidates"
AUTH = {"X-Worker-Secret": "reading-candidate-test-worker"}
NOW = datetime(2026, 12, 13, 5, tzinfo=UTC)


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", AUTH["X-Worker-Secret"])
    monkeypatch.setattr("apps.discovery.reading_candidates.timezone.now", lambda: NOW)
    api = NinjaAPI(urls_namespace="test_reading_candidates")
    api.add_router("/discover", router)
    return TestClient(api)


def page(client, lane="archive", **kwargs):
    response = client.post(PATH, headers=AUTH, json={"lane": lane, **kwargs})
    assert response.status_code == 200, response.content
    return response.json()


def ids(result):
    return [UUID(i["id"]).int for i in result["items"]]


def make_articles(count, domain="journal.example", *, start=1):
    source = DiscoverySource.objects.create(
        name="Official Journal Feed", site_domain=domain, feed_url=f"https://{domain}/rss/{start}"
    )
    articles, items = [], []
    for index in range(start, start + count):
        url, digest = canonicalize_url(f"https://www.{domain}/article/{index}")
        article = CanonicalArticle(
            id=UUID(int=index + 10_000),
            url_hash=digest,
            canonical_url=url,
            source_domain=domain,
            title=f"Article {index}",
            content_json={"body": "never return private stored text"},
            r2_markdown_key="never-leak",
            access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        )
        articles.append(article)
        items.append(
            CatalogItem(
                id=UUID(int=index),
                source=source,
                article=article,
                url_hash=digest,
                title=article.title,
                canonical_url=url,
                source_domain="www." + domain,
                source_name="Journal",
                summary="Public description",
                authors=[{"name": "Reporter", "slug": "reporter"}],
                topics=["science"],
                discovered_at=NOW,
            )
        )
    CanonicalArticle.objects.bulk_create(articles)
    CatalogItem.objects.bulk_create(items)
    return source


def test_worker_auth_and_openapi(client):
    from readerpod.api import api

    route = api.get_openapi_schema()["paths"]["/v1" + PATH]["post"]
    assert route["operationId"] == "getPublicReadingCandidates"
    assert route["security"]
    for headers in [
        {},
        {"Authorization": "Bearer invalid"},
        {**AUTH, "X-ReaderPod-Api-User-Id": "123"},
    ]:
        assert client.post(PATH, headers=headers, json={"lane": "archive"}).status_code == 401


@pytest.mark.parametrize(
    "bad",
    [
        {"lane": "all"},
        {"lane": "recent", "cursor": str(UUID(int=1))},
        {"limit": True},
        {"limit": 0},
        {"limit": 251},
        {"cursor": "None"},
        {"cursor": "not-a-uuid"},
        {"cursor": "0" * 32},
        {"ids": [str(UUID(int=1))]},
        {"lane": "verify", "ids": []},
        {"lane": "verify", "ids": ["broken"]},
        {"lane": "verify", "ids": [str(UUID(int=1))] * 251},
        {"lane": "verify", "ids": [str(UUID(int=1))], "cursor": str(UUID(int=5))},
        {"exclude_domains": ["journal.example"] * 101},
        {"exclude_domains": ["https://journal.example"]},
        {"exclude_domains": ["user@journal.example"]},
        {"allow_domains": ["journal.example"]},
        {"limited_domains": ["journal.example"]},
        {"lane": "recent", "limited_domains": ["https://journal.example"]},
        {"lane": "recent", "limited_domains": ["journal.example"] * 51},
        {"lane": "verify", "ids": [str(UUID(int=1))], "limited_domains": ["journal.example"]},
    ],
)
def test_malformed_requests_fail_closed(client, bad):
    response = client.post(PATH, headers=AUTH, json={"lane": "archive", **bad})
    assert response.status_code in {400, 422}, response.content


def test_paging_is_stable_bounded_metadata_only_and_read_only(client):
    source = make_articles(251)
    with CaptureQueriesContext(connection) as queries:
        first = page(client, limit=250)
    assert len(queries) <= 4
    assert all(q["sql"].lstrip().startswith("SELECT") for q in queries)
    assert not any("content_json" in q["sql"] or "r2_markdown_key" in q["sql"] for q in queries)
    assert first["scanned"] == 250 and ids(first) == list(range(1, 251))
    assert first["next_cursor"] == str(UUID(int=250))
    row = first["items"][0]
    assert set(row) == {
        "id",
        "canonical_url",
        "title",
        "summary",
        "source_name",
        "source_domain",
        "source_id",
        "author_name",
        "published_at",
        "discovered_at",
        "topics",
        "reading_time_minutes",
        "cover_image_url",
        "detected_language",
        "quality_score",
    }
    assert row["published_at"] is None and row["quality_score"] is None
    assert row["source_id"] == str(source.pk)
    assert row["source_name"] == "Journal" and row["source_domain"] == "journal.example"
    assert row["author_name"] == "Reporter"
    assert row["canonical_url"] == "https://www.journal.example/article/1"
    assert row["topics"] == ["science"]
    CatalogItem.objects.filter(pk=UUID(int=250)).delete()
    last = page(client, limit=250, cursor=first["next_cursor"])
    assert last["next_cursor"] == "" and ids(last) == [251] and last["scanned"] == 1
    exact = page(client, limit=250)
    assert exact["next_cursor"] == "" and exact["scanned"] == 250
    verified = page(client, "verify", ids=[r["id"] for r in exact["items"]])
    assert verified == exact


def test_recent_starts_at_the_newest_discovery_instead_of_continuing_uuid_order(client):
    make_articles(6)
    CatalogItem.objects.all().update(
        rights_basis="author_feed_or_archive_metadata_only",
        published_at=NOW - timedelta(days=2),
        discovered_at=NOW - timedelta(days=1),
    )
    CatalogItem.objects.filter(pk=UUID(int=4)).update(published_at=NOW - timedelta(hours=30))
    CatalogItem.objects.filter(pk=UUID(int=5)).update(discovered_at=NOW - timedelta(hours=1))
    CatalogItem.objects.filter(pk=UUID(int=6)).update(
        discovered_at=NOW, published_at=NOW - timedelta(days=10)
    )

    head = page(client, "recent", limit=3)
    assert ids(head) == [5, 4, 1]
    assert head["scanned"] == 3 and head["next_cursor"] == ""
    assert ids(page(client, "archive")) == [6]

    make_articles(1, start=10)
    CatalogItem.objects.filter(pk=UUID(int=10)).update(
        rights_basis="author_feed_or_archive_metadata_only",
        published_at=NOW - timedelta(days=3),
        discovered_at=NOW,
    )
    assert ids(page(client, "recent", limit=3)) == [10, 5, 4]
    assert ids(page(client, "recent", limit=6)) == [10, 5, 4, 1, 2, 3]


def test_recent_refusal_keeps_one_eligible_link_per_host_before_the_global_limit(client):
    make_articles(6, "large.example")
    make_articles(2, "docs.large.example", start=10)
    make_articles(2, "other.example", start=20)
    CatalogItem.objects.update(
        rights_basis="author_feed_or_archive_metadata_only",
        published_at=NOW - timedelta(hours=1),
    )
    CatalogItem.objects.filter(pk=UUID(int=1)).update(is_suppressed=True)
    CatalogItem.objects.filter(pk=UUID(int=2)).update(source_domain="large.example")
    CatalogItem.objects.filter(pk=UUID(int=5)).update(published_at=NOW)
    assert ids(page(client, "recent", limit=4)) == [5, 2, 3, 4]
    with CaptureQueriesContext(connection) as queries:
        limited = page(client, "recent", limit=4, limited_domains=["www.large.example"])
    assert len(queries) <= 4
    assert ids(limited) == [5, 10, 11, 20]
    assert limited["scanned"] == 4 and not limited["next_cursor"]
    assert ids(page(client, "recent", limited_domains=["large.example", "other.example"])) == [
        5, 10, 11, 20
    ]
    assert ids(page(client, "verify", ids=[str(UUID(int=k)) for k in [2, 3, 4]])) == [2, 3, 4]
    assert ids(page(client, "recent", limit=4)) == [5, 2, 3, 4]


def test_author_arrivals_use_publication_dates_and_keep_provenance(client):
    author = AuthorProfile.objects.create(
        display_name="Ada Writer", normalized_name="ada writer", primary_domain="writer.example"
    )
    entries = [
        {
            "title": name,
            "url": "https://writer.example/" + name,
            "published_at": date.isoformat() if date else None,
        }
        for name, date in [
            ("today", NOW),
            ("boundary", NOW - timedelta(days=7)),
            ("older", NOW - timedelta(days=7, seconds=1)),
            ("undated", None),
            ("future", NOW + timedelta(days=1)),
        ]
    ]
    upsert_author_articles(author, entries)
    make_articles(1, "paper.example")
    CatalogItem.objects.filter(source_domain="www.paper.example").update(published_at=NOW)
    CatalogItem.objects.filter(title="older").update(quality_score=0.75)
    recent = page(client, "recent")["items"]
    assert {row["title"] for row in recent} == {"today", "boundary"}
    assert all(row["author_name"] == author.display_name and row["published_at"] for row in recent)
    assert {row["source_id"] for row in recent} == {
        str(DiscoverySource.objects.get(site_domain="writer.example").pk)
    }
    assert [row["title"] for row in page(client, "priority")["items"]] == ["older"]
    assert [row["title"] for row in page(client)["items"]] == ["undated"]
    CatalogItem.objects.filter(title="undated").update(quality_score=0.84)
    CatalogItem.objects.filter(title="older").update(quality_score=0.7499)
    assert [row["title"] for row in page(client, "priority")["items"]] == ["undated"]
    assert [row["title"] for row in page(client)["items"]] == ["older"]


def test_verification_rechecks_withdrawals_blocklist_and_eligibility(client, monkeypatch):
    source = make_articles(16)
    before = page(client)
    proposed = [i["id"] for i in before["items"]]
    assert len(proposed) == 16
    register = CatalogItem.objects
    register.filter(pk=UUID(int=1)).update(is_dead_link=True)
    register.filter(pk=UUID(int=2)).update(is_suppressed=True)
    register.filter(pk=UUID(int=3)).update(rights_state=CatalogItem.RightsState.WITHDRAWN)
    register.filter(pk=UUID(int=4)).update(canonical_duplicate_of_id=UUID(int=1))
    register.filter(pk=UUID(int=5)).update(
        rights_state=CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL
    )
    register.filter(pk=UUID(int=6)).update(triage_action=CatalogItem.TriageAction.UNCERTAIN)
    register.filter(pk=UUID(int=7)).update(triage_action=CatalogItem.TriageAction.DOWNRANK)
    register.filter(pk=UUID(int=8)).update(
        triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
    )
    register.filter(pk=UUID(int=9)).update(content_kind=CatalogItem.ContentKind.PODCAST_EPISODE)
    register.filter(pk=UUID(int=10)).update(rights_state=CatalogItem.RightsState.ACCESS_RESTRICTED)
    register.filter(pk=UUID(int=11)).update(source=None)
    ArticleDecision.objects.create(
        catalog_item_id=UUID(int=12), idempotency_key="manual", manually_overridden=True
    )
    CanonicalArticle.objects.filter(pk=UUID(int=10013)).update(
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE
    )
    CanonicalArticle.objects.filter(pk=UUID(int=10014)).update(
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL
    )
    CanonicalArticle.objects.filter(pk=UUID(int=10015)).update(
        access_state=CanonicalArticle.AccessState.FETCH_FAILED
    )
    CanonicalArticle.objects.filter(pk=UUID(int=10016)).update(
        access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW
    )
    assert ids(page(client)) == ids(page(client, "verify", ids=proposed)) == [16]
    assert not page(client, "verify", ids=proposed, exclude_domains=["journal.example"])["items"]
    source.is_active = False
    source.save()
    assert not page(client, "verify", ids=proposed)["items"]
    source.is_active = True
    source.is_withdrawn = True
    source.save()
    assert not page(client, "verify", ids=proposed)["items"]
    source.is_withdrawn = False
    source.save()
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "journal.example")
    assert not page(client, "verify", ids=proposed, exclude_domains=["unrelated.example"])["items"]


def test_rejects_substack_and_custom_hosts_but_keeps_independent_sources(client):
    author = AuthorProfile.objects.create(
        display_name="Writer",
        normalized_name="writer",
        primary_domain="old-journal.example",
        next_archive_urls=["https://old-journal.example/api/v1/archive?offset=10"],
    )
    AuthorIdentity.objects.create(
        author=author,
        domain="writer.example",
        platform="substack",
        feed_url="https://www.letters.example/feed",
    )
    for i, domain in enumerate(
        [
            "writer.substack.com",
            "substack.com",
            "writer.example",
            "letters.example",
            "old-journal.example",
            "curated.example",
            "alternate.example",
            "hosted.example",
            "plain.example",
        ],
        1,
    ):
        make_articles(1, domain, start=i)
    DiscoverySource.objects.filter(site_domain="curated.example").update(
        source_category=DiscoverySource.SourceCategory.SUBSTACK,
    )
    DiscoverySource.objects.create(
        name="Alternate",
        feed_url="https://other.example/feed",
        site_domain="alternate.example",
        source_kind=DiscoverySource.SourceKind.SUBSTACK_CURATED,
    )
    DiscoverySource.objects.filter(site_domain="hosted.example").update(
        feed_url="https://hosted.substack.com/feed",
    )
    assert ids(page(client)) == [9]
    assert ids(page(client, "verify", ids=[str(UUID(int=i)) for i in range(1, 10)])) == [9]


def test_host_provenance_and_untrusted_url_rejection_advances_empty_page(client):
    source = make_articles(14)
    malformed = [
        "https://journal.example/preview?token=secret",
        "https://user@journal.example/private",
        "http://journal.example/post",
        "https://journal.example:8080/story",
        "https://journal.example/essay#share",
        "https://journal.example.other.example/post",
        "https://127.0.0.1/story",
        "https://user:pw@journal.example/secret",
        "https://journal.example/path/../story",
        "https://journal.example\\@other.example/post",
    ]
    for i, url in enumerate(malformed, 1):
        CatalogItem.objects.filter(id=UUID(int=i)).update(canonical_url=url)
        CanonicalArticle.objects.filter(id=UUID(int=10_000 + i)).update(canonical_url=url)
    CatalogItem.objects.filter(id=UUID(int=11)).update(source_domain="unrelated.example")
    CanonicalArticle.objects.filter(id=UUID(int=10012)).update(source_domain="unrelated.example")
    CanonicalArticle.objects.filter(id=UUID(int=10013)).update(
        canonical_url="https://www.journal.example/different"
    )
    CatalogItem.objects.filter(id=UUID(int=14)).update(
        cover_image_url="https://images.example/cover?token=secret",
        summary="x" * 1000,
    )
    # The mismatched canonical URL in row 13 is rejected in SQL, before paging.
    first = page(client, limit=12)
    assert first == {"scanned": 12, "next_cursor": str(UUID(int=12)), "items": []}
    last = page(client, cursor=first["next_cursor"])
    assert ids(last) == [14]
    assert last["items"][0]["cover_image_url"] is None
    assert len(last["items"][0]["summary"]) == 420
    source.site_domain = "news.example"
    source.save()
    assert not page(client, "verify", ids=[str(UUID(int=14))])["items"]


def test_source_exclusions_are_additive_and_apply_to_subdomains(client):
    make_articles(1, "retired.example")
    make_articles(1, "blog.retired.example", start=2)
    make_articles(1, "wired.com", start=3)
    make_articles(1, "independent.example", start=4)
    requested = [str(UUID(int=i)) for i in range(1, 5)]
    assert ids(page(client, "verify", ids=requested)) == [1, 2, 4]
    assert ids(page(client, exclude_domains=["WWW.Retired.Example"])) == [4]
    assert ids(page(client, "verify", ids=requested, exclude_domains=["retired.example"])) == [4]

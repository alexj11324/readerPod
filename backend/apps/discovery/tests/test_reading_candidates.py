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
    assert ids(page(client, "recent", limit=4, purpose="metadata",
                    limited_domains=["www.large.example"])) == ids(page(client, "recent", limit=4))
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
    # Public preview metadata survives, but no prior proof can make that
    # preview pass a final authorization check for a full reading.
    assert ids(page(client)) == [16]
    assert not page(client, "verify", ids=proposed)["items"]
    CanonicalArticle.objects.filter(pk=UUID(int=10016)).update(
        access_state=CanonicalArticle.AccessState.METADATA_ONLY
    )
    assert ids(page(client, "verify", ids=proposed)) == [16]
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
    make_articles(1, "wsj.com", start=3)
    make_articles(1, "wired.com", start=4)
    make_articles(1, "independent.example", start=5)
    requested = [str(UUID(int=i)) for i in range(1, 6)]
    assert ids(page(client, "verify", ids=requested)) == [1, 2, 4, 5]
    assert ids(page(client, exclude_domains=["WWW.Retired.Example"])) == [4, 5]
    assert ids(page(client, "verify", ids=requested, exclude_domains=["retired.example"])) == [4, 5]


def test_d_a01_non_author_recent_not_selected_in_any_supplemental_lane(client):
    """Prioritized acquisition != eligibility, including non-author public feeds."""
    make_articles(4)
    CatalogItem.objects.update(published_at=NOW - timedelta(days=2))
    for key, provenance in enumerate(
        [
            "author_feed_or_archive_metadata_only",
            "edge_discover_metadata_only",
            "public_feed",
            "public_feed",
        ],
        start=1,
    ):
        CatalogItem.objects.filter(pk=UUID(int=key)).update(rights_basis=provenance)
    CatalogItem.objects.filter(pk=UUID(int=4)).update(published_at=NOW - timedelta(days=8))
    assert ids(page(client, "verify", ids=[str(UUID(int=k)) for k in range(1, 5)])) == [1, 2, 3, 4]
    assert ids(page(client, "recent")) == [1]
    assert ids(page(client, "priority")) == []
    assert ids(page(client, "archive")) == [4]

    from apps.discovery.reading_candidates import review_inventory_page

    inventory = review_inventory_page(limit=100)
    assert ids(inventory.model_dump(mode="json")) == [1, 2, 3, 4]
    assert inventory.next_cursor == ""


def test_d_a01_inventory_survives_head_pressure_without_serving_or_disclosing_text(client):
    make_articles(152)
    CatalogItem.objects.update(
        rights_basis="author_feed_or_archive_metadata_only",
        published_at=NOW - timedelta(days=2),
        discovered_at=NOW,
    )
    assert ids(page(client, "recent", limit=150)) == list(range(1, 151))
    assert ids(page(client, "recent", limit=150)) == list(range(1, 151))
    assert ids(page(client, "archive")) == []
    assert ids(page(client, "priority")) == []
    assert ids(page(client, "verify", ids=[str(UUID(int=k)) for k in [151, 152]])) == [151, 152]
    from apps.discovery.reading_candidates import review_inventory_page

    with CaptureQueriesContext(connection) as queries:
        first = review_inventory_page(limit=150)
    # One narrow keyset, one bounded authority query, up to three registry lookups.
    assert len(queries) <= 5
    assert "LIMIT 151" in queries[0]["sql"] and " IN " in queries[1]["sql"]
    assert first.scanned == 150 and first.next_cursor == str(UUID(int=150))
    tail = review_inventory_page(cursor=first.next_cursor, limit=150)
    assert ids(tail.model_dump(mode="json")) == [151, 152]
    assert tail.next_cursor == ""
    assert "never" not in first.model_dump_json()
    assert "never" not in tail.model_dump_json()


def test_d_a01_inventory_keeps_authority_and_withdrawal_guards(client):
    from apps.discovery.reading_candidates import review_inventory_page

    make_articles(6)
    CatalogItem.objects.filter(pk=UUID(int=1)).update(source_domain="wrong.example")
    CatalogItem.objects.filter(pk=UUID(int=2)).update(source_domain="wrong.example")
    CatalogItem.objects.filter(pk=UUID(int=3)).update(is_suppressed=True)
    CatalogItem.objects.filter(pk=UUID(int=4)).update(rights_state=CatalogItem.RightsState.WITHDRAWN)
    CatalogItem.objects.filter(pk=UUID(int=5)).update(published_at=NOW + timedelta(days=1))
    invalid = review_inventory_page(limit=2)
    assert invalid.scanned == 2 and not invalid.items
    assert invalid.next_cursor == str(UUID(int=2))
    held = review_inventory_page(limit=2, cursor=invalid.next_cursor)
    assert held.scanned == 2 and not held.items
    assert held.next_cursor == str(UUID(int=4))
    last = review_inventory_page(limit=2, cursor=held.next_cursor)
    assert last.scanned == 2
    assert ids(last.model_dump(mode="json")) == [6] and not last.next_cursor
    assert not review_inventory_page(exclude_domains=["journal.example"]).items
    DiscoverySource.objects.update(is_withdrawn=True)
    assert not review_inventory_page().items
    for bad in [{"limit": 251}, {"limit": 0}, {"cursor": "bad"}]:
        with pytest.raises(ValueError):
            review_inventory_page(**bad)
    assert client.post(PATH, headers=AUTH, json={"lane": "inventory"}).status_code == 422


def test_d_a01_incremental_watermark_archive_and_backdated_arrivals(client):
    from apps.discovery.reading_candidates import review_inventory_page

    make_articles(5, start=2)
    lower = NOW - timedelta(days=1)
    middle = NOW - timedelta(minutes=20)
    CatalogItem.objects.filter(pk=UUID(int=2)).update(
        discovered_at=lower, published_at=NOW - timedelta(days=300)
    )
    CatalogItem.objects.filter(pk__in=[UUID(int=3), UUID(int=4)]).update(
        discovered_at=middle, published_at=NOW - timedelta(days=80)
    )
    CatalogItem.objects.filter(pk=UUID(int=6)).update(
        rights_state=CatalogItem.RightsState.PARTIAL_PREVIEW
    )
    def batch(**kwargs):
        return review_inventory_page(**kwargs).model_dump(mode="json")

    one = batch(discovered_after=lower, discovered_through=middle, limit=1)
    assert ids(one) == [3]
    assert batch(discovered_after=lower, discovered_through=middle, limit=1) == one
    # Arrived during the page walk with an earlier UUID and stale import clock.
    make_articles(1)
    CatalogItem.objects.filter(pk=UUID(int=1)).update(discovered_at=middle)
    two = batch(
        discovered_after=lower, discovered_through=middle, cursor=one["next_cursor"], limit=1
    )
    assert ids(two) == [4] and not two["next_cursor"]
    assert ids(batch(discovered_after=middle, discovered_through=NOW)) == [5]
    assert ids(batch(discovered_through=lower)) == [2]
    assert ids(batch(discovered_through=middle)) == [1, 2, 3, 4]
    for bad in [
        {"discovered_through": NOW + timedelta(seconds=1)},
        {"discovered_after": NOW, "discovered_through": middle},
        {"discovered_after": NOW.replace(tzinfo=None)},
    ]:
        with pytest.raises(ValueError):
            batch(**bad)


def test_d_a04_preview_cannot_reuse_prior_approval(client):
    from apps.discovery.reading_candidates import review_inventory_page

    make_articles(4)
    before = review_inventory_page(limit=4)
    selected = [str(i.id) for i in before.items]
    assert len(selected) == 4
    assert ids(page(client, "verify", ids=selected)) == [1, 2, 3, 4]
    CanonicalArticle.objects.filter(pk=UUID(int=10001)).update(
        access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW
    )
    CatalogItem.objects.filter(pk=UUID(int=2)).update(rights_state=CatalogItem.RightsState.PARTIAL_PREVIEW)
    CatalogItem.objects.filter(pk=UUID(int=3)).update(rights_state=CatalogItem.RightsState.WITHDRAWN)
    assert ids(page(client, "verify", ids=selected)) == [4]
    assert ids(review_inventory_page().model_dump(mode="json")) == [4]


def test_d_a04_accounting_private_age_independent_and_exhaustive(client):
    from collections import Counter

    from apps.discovery.reading_candidates import review_inventory_coverage

    source = make_articles(20)
    source2 = make_articles(1, "withdrawn.example", start=21)
    source2.is_active = False
    source2.save(update_fields=["is_active"])

    def item(i, **kwargs):
        assert CatalogItem.objects.filter(pk=UUID(int=i)).update(**kwargs) == 1

    item(1, is_dead_link=True, is_suppressed=True)
    item(2, is_suppressed=True)
    item(3, content_kind=CatalogItem.ContentKind.PODCAST_EPISODE)
    item(4, canonical_duplicate_of_id=UUID(int=2))
    item(5, rights_state=CatalogItem.RightsState.PARTIAL_PREVIEW)
    item(6, triage_action=CatalogItem.TriageAction.DOWNRANK)
    item(7, triage_action=CatalogItem.TriageAction.UNCERTAIN)
    item(8, triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER)
    item(9, rights_state=CatalogItem.RightsState.WITHDRAWN)
    item(10, source=None)
    item(11, rights_state=CatalogItem.RightsState.TRANSIENT_ERROR)
    item(12, published_at=NOW + timedelta(minutes=1))
    item(13, source_domain="mismatch.example")
    item(14, discovered_at=NOW + timedelta(hours=1))
    item(15, published_at=NOW - timedelta(days=600))
    item(16, rights_state=CatalogItem.RightsState.ACCESS_RESTRICTED)
    item(17, published_at=NOW - timedelta(hours=1))
    CanonicalArticle.objects.filter(pk=UUID(int=10018)).update(visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE)
    CanonicalArticle.objects.filter(pk=UUID(int=10019)).update(access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW)
    ArticleDecision.objects.create(catalog_item_id=UUID(int=20), idempotency_key="manual", manually_overridden=True)

    cursor, counts = "", Counter()
    for i in range(10):
        with CaptureQueriesContext(connection) as queries:
            result = review_inventory_coverage(cursor=cursor, limit=3, discovered_through=NOW)
        assert len(queries) <= 5
        assert all("SELECT" in q["sql"] and "content_json" not in q["sql"] for q in queries)
        assert sum(result.counts.values()) == result.scanned <= 3
        assert all(v >= 0 for v in result.counts.values())
        assert not any(s in result.model_dump_json() for s in ("never", source.site_domain, "Article ", "http"))
        if i == 0:
            assert result.counts.get("metadata_ready", 0) == 0 and result.next_cursor
            assert result == review_inventory_coverage(cursor="", limit=3, discovered_through=NOW)
        counts.update(result.counts)
        if not result.next_cursor:
            break
        assert result.next_cursor > cursor
        cursor = result.next_cursor
    assert not result.next_cursor and sum(counts.values()) == 19
    assert counts == {
        "inactive_source": 2, "dead_or_hidden": 2, "other_kind": 1, "duplicate": 1, "rights_or_access_hold": 5,
        "triage_hold": 3, "not_yet_published": 1, "metadata_ready": 2, "other_editorial_or_provenance_hold": 2,
    }
    page_data = review_inventory_coverage(
        limit=64, discovered_through=NOW, exclude_domains=[source.site_domain]
    )
    assert page_data.counts.get("metadata_ready", 0) == 0
    for kwargs in (dict(limit=65), dict(limit=True), dict(cursor="bad"), dict(discovered_through=NOW + timedelta(minutes=1))):
        with pytest.raises(ValueError):
            review_inventory_coverage(**{"discovered_through": NOW, **kwargs})


def test_d_a06_empty_public_windows_advance_without_projecting_withheld_rows(client):
    from apps.discovery.reading_candidates import review_inventory_coverage, review_inventory_page

    make_articles(130)
    # A private row must not even contribute to public work accounting.
    CanonicalArticle.objects.filter(pk=UUID(int=10001)).update(
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE
    )
    CatalogItem.objects.filter(pk__lte=UUID(int=65)).update(is_suppressed=True)
    CatalogItem.objects.filter(pk__gt=UUID(int=65), pk__lte=UUID(int=129)).update(
        rights_state=CatalogItem.RightsState.WITHDRAWN,
    )
    cursor = ""
    for bound, reason in [(65, "dead_or_hidden"), (129, "rights_or_access_hold")]:
        with CaptureQueriesContext(connection) as queries:
            batch = review_inventory_page(cursor=cursor, limit=64, discovered_through=NOW)
        assert batch.scanned == 64 and not batch.items
        assert batch.next_cursor == str(UUID(int=bound))
        assert len(queries) <= 2
        # No unqualified item body, user, title or URL is sent to the reviewer.
        assert not any(token in batch.model_dump_json() for token in ("Article", "journal.example", "never"))
        counts = review_inventory_coverage(cursor=cursor, limit=64, discovered_through=NOW)
        assert counts.counts == {reason: 64}
        assert counts.next_cursor == batch.next_cursor
        cursor = batch.next_cursor
    tail = review_inventory_page(cursor=cursor, limit=64, discovered_through=NOW)
    assert tail.scanned == 1 and not tail.next_cursor
    assert ids(tail.model_dump(mode="json")) == [130]
    assert ids(page(client, "verify", ids=[str(UUID(int=n)) for n in [1, 2, 66, 130]])) == [130]


def test_discover_metadata_inventory_does_not_inherit_the_extraction_roster(client):
    from apps.discovery.metadata_policy import (
        DISCOVER_OWNER_PAYWALL_DOMAINS,
        discover_owner_paywall_held,
    )
    from apps.discovery.reading_candidates import review_inventory_page

    owner_held = frozenset({"ft.com", "washingtonpost.com", "wsj.com"})
    assert DISCOVER_OWNER_PAYWALL_DOMAINS == owner_held
    for host in owner_held:
        for hostname in (host, f"www.{host}", f"edition.{host}"):
            assert discover_owner_paywall_held(hostname) is True, hostname
    for host in ("newyorker.com", "theatlantic.com", "nytimes.com", "wired.com"):
        for hostname in (host, f"www.{host}"):
            assert discover_owner_paywall_held(hostname) is False, hostname

    domains = sorted(
        {
            "ft.com",
            "washingtonpost.com",
            "wsj.com",
            "nytimes.com",
            "economist.com",
            "bloomberg.com",
            "barrons.com",
            "theathletic.com",
            "theinformation.com",
            "newyorker.com",
            "theatlantic.com",
            "wired.com",
            "hbr.org",
            "stratechery.com",
            "scmp.com",
            "nikkei.com",
            "caixin.com",
        }
    )
    for key, host in enumerate(domains, start=1):
        make_articles(1, host, start=key)
    expected = [key for key, host in enumerate(domains, start=1) if host not in owner_held]
    requested = [str(UUID(int=i)) for i in range(1, len(domains) + 1)]
    assert ids(page(client, "archive", purpose="metadata")) == expected
    assert ids(page(client, "verify", ids=requested, purpose="metadata")) == expected
    assert ids(review_inventory_page().model_dump(mode="json")) == expected
    # Non-owner-held publishers are no longer blocked by shadow KNOWN_PAYWALLED_DOMAINS;
    # owner-held domains (ft.com, washingtonpost.com, wsj.com) remain strictly excluded.
    assert ids(page(client, "verify", ids=requested)) == expected
    assert ids(page(client, "archive")) == expected

    CatalogItem.objects.filter(pk=UUID(int=expected[0])).update(
        rights_state=CatalogItem.RightsState.WITHDRAWN,
    )
    retired = CatalogItem.objects.get(pk=UUID(int=expected[1])).source
    retired.is_active = False
    retired.save(update_fields=["is_active"])
    assert ids(page(client, "verify", ids=requested, purpose="metadata")) == expected[2:]
    assert expected[2] not in ids(
        page(
            client,
            "verify",
            ids=requested,
            purpose="metadata",
            exclude_domains=[domains[expected[2] - 1]],
        )
    )


def test_ordinary_publishers_remain_eligible_when_current_source_is_active(client, monkeypatch):
    from apps.discovery import metadata_policy
    from apps.discovery.service import _active_discover_base_qs

    owners = ["reuters.com", "apnews.com", "bbc.com", "cnn.com", "axios.com", "wired.com", "unrelated.example"]
    for key, domain in enumerate(owners, start=1):
        make_articles(1, domain, start=key)
    assert ids(page(client, "archive", purpose="metadata")) == list(range(1, 8))
    assert list(_active_discover_base_qs().order_by("pk").values_list("pk", flat=True)) == [
        UUID(int=i) for i in range(1, 8)
    ]

    # Exercise the deployed query's single policy boundary with temporary
    # synthetic review input, never by modifying the owner reset artifact.
    policy = metadata_policy.validate_owner_paywall_projection({"version": 1, "domains": ["cnn.com"]})
    monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", policy)
    assert ids(page(client, "archive", purpose="metadata")) == [1, 2, 3, 5, 6, 7]

    source = CatalogItem.objects.get(pk=UUID(int=1)).source
    source.is_active = False
    source.save(update_fields=["is_active"])
    source = CatalogItem.objects.get(pk=UUID(int=2)).source
    source.is_withdrawn = True
    source.save(update_fields=["is_withdrawn"])
    assert ids(page(client, "archive", purpose="metadata")) == [3, 5, 6, 7]


@pytest.mark.parametrize("malformed", [
    None, {}, {"version": True, "domains": []}, {"version": 2, "domains": []},
    {"version": 1, "domains": ["https://some.example"]},
    {"version": 1, "domains": ["some.example", "some.example"]},
    {"version": 1, "domains": ["some.example\n"]},
    {"version": 1, "domains": ["some.example-"]},
    {"version": 1, "domains": [], "alternate_list": []},
])
def test_owner_paywall_projection_is_single_strict_authority(malformed):
    from apps.discovery.metadata_policy import validate_owner_paywall_projection

    with pytest.raises(ValueError, match="Invalid Discover owner paywall"):
        validate_owner_paywall_projection(malformed)


def test_reading_candidates_obey_feed_url_paywall_overlay_and_restore_active_only(client, monkeypatch):
    from apps.discovery import metadata_policy

    blocked_feed_domain = "blocked-feed-host.fixture.example"
    open_domain = "open-reader-display.fixture.example"
    make_articles(1, open_domain, start=101)
    active_item = CatalogItem.objects.select_related("source").get(pk=UUID(int=101))
    active_item.source.feed_url = f"https://feeds.{blocked_feed_domain}/rss.xml"
    active_item.source.save(update_fields=["feed_url"])

    make_articles(1, "paused-display.fixture.example", start=102)
    paused_item = CatalogItem.objects.select_related("source").get(pk=UUID(int=102))
    paused_item.source.feed_url = f"https://feeds.{blocked_feed_domain}/paused.xml"
    paused_item.source.is_active = False
    paused_item.source.save(update_fields=["feed_url", "is_active"])

    requested = [str(UUID(int=101)), str(UUID(int=102))]
    monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", frozenset({blocked_feed_domain}))
    assert ids(page(client, "archive", purpose="metadata")) == []
    assert ids(page(client, "verify", ids=requested, purpose="metadata")) == []
    active_item.source.refresh_from_db()
    assert active_item.source.is_active is True

    monkeypatch.setattr(metadata_policy, "DISCOVER_OWNER_PAYWALL_DOMAINS", frozenset())
    assert ids(page(client, "archive", purpose="metadata")) == [101]
    assert ids(page(client, "verify", ids=requested, purpose="metadata")) == [101]
    paused_item.source.refresh_from_db()
    assert paused_item.source.is_active is False
@pytest.mark.parametrize(("size", "noise"), [(1, 0), (3, 11), (20, 50), (40, 120), (40, 241)])
def test_verify_bounds_substack_lookup_and_preserves_subdomain_vetoes_without_n_plus_1(client, size, noise):
    parent_author = AuthorProfile.objects.create(
        display_name="Parent Writer",
        normalized_name="parent writer",
        primary_domain="custom-parent.example",
    )
    AuthorIdentity.objects.create(
        author=parent_author,
        domain="CUSTOM-PARENT.EXAMPLE",
        platform="substack",
        feed_url="",
    )
    AuthorIdentity.objects.create(
        author=parent_author,
        domain="hosted-alias.substack.com",
        platform="substack",
        feed_url="https://www.custom-feed.example/feed",
    )
    AuthorIdentity.objects.bulk_create([
        AuthorIdentity(
            author=parent_author,
            domain=f"noise-{i}.substack.com",
            platform="substack",
            feed_url=f"https://noise-{i}.substack.com/feed",
            profile_url_hash="",
        )
        for i in range(noise)
    ])
    make_articles(1, "blog.custom-parent.example", start=1)
    make_articles(1, "news.custom-feed.example", start=2)
    make_articles(size, "open-journal.example", start=3)
    requested = [str(UUID(int=i)) for i in range(1, size + 3)]

    with CaptureQueriesContext(connection) as queries:
        result = page(client, "verify", ids=requested)

    assert len(queries) <= 4
    assert ids(result) == list(range(3, size + 3))
    identity_sql = next(q["sql"] for q in queries if "discovery_author_identity" in q["sql"] and "substack" in q["sql"])
    assert ".substack.com/" in identity_sql


def test_public_host_and_publisher_domain_reject_unsafe_and_noncanonical_inputs():
    from apps.discovery.public_metadata import public_host, publisher_domain

    assert publisher_domain("WWW.Example.ORG") == "example.org"
    assert publisher_domain("www.www.example.org") == "www.example.org"
    for bad_domain in ("", "example.org.", "https://example.org", "127.0.0.1", " example.org ", "a..b.org"):
        assert publisher_domain(bad_domain) == ""

    assert public_host("https://www.example.org/essays/one") == "example.org"
    assert public_host("https://example.org/") == "example.org"
    assert public_host("https://example.org/a/.hidden") == "example.org"
    for bad_url in (
        "",
        "http://example.org/essays/one",
        "HTTPS://example.org/essays/one",
        "https://Example.org/essays/one",
        "https://example.org",
        "https://example.org/essays/one/",
        "https://example.org/essays/../secret",
        "https://example.org/essays/.",
        "https://example.org/essays/one?x=1",
        "https://example.org/essays/one#frag",
        "https://example.org:443/essays/one",
        "https://user@example.org/essays/one",
        "https://localhost/essays/one",
        "https://service.internal/essays/one",
        "https://127.0.0.1/essays/one",
    ):
        assert public_host(bad_url) == "", bad_url


@pytest.mark.parametrize("count", [1, 4, 17])
def test_article_and_source_withdrawal_change_only_the_affected_members(client, count):
    """Metadata remains eligible independently of full-text availability and rank."""
    articles = range(1, count + 1)
    for i in articles:
        make_articles(1, f"press{i}.example", start=i)
    indexed = {row.id.int: row for row in CatalogItem.objects.select_related("source")}
    for step in range(4):
        eligible = []
        for i in articles:
            row = indexed[i]
            state = (i + step) % 4
            row.source.is_active = state != 1
            row.source.is_withdrawn = state == 2
            row.source.save(update_fields=["is_active", "is_withdrawn"])
            row.rights_state = (
                CatalogItem.RightsState.WITHDRAWN if state == 3
                else CatalogItem.RightsState.METADATA_ONLY
            )
            row.save(update_fields=["rights_state"])
            if state == 0:
                eligible.append(i)
        assert ids(page(client, "archive", purpose="metadata")) == eligible
        reverse = [str(UUID(int=i)) for i in reversed(articles)]
        assert ids(page(client, "verify", ids=reverse, purpose="metadata")) == eligible


def test_host_aliases_safe_subdomains_and_utf8_percent_encoding_in_reading_candidates(client):
    from apps.discovery.public_metadata import first_party_host_matches, public_host

    assert first_party_host_matches("bbc.co.uk", "bbc.com") is True
    assert first_party_host_matches("news.bbc.co.uk", "bbc.com") is True
    assert first_party_host_matches("edition.cnn.com", "cnn.com") is True
    assert first_party_host_matches("amp.cnn.com", "cnn.com") is True
    assert first_party_host_matches("uk.reuters.com", "reuters.com") is True
    assert first_party_host_matches("ca.reuters.com", "reuters.com") is True
    assert first_party_host_matches("vitalik.eth.limo", "vitalik.ca") is True
    assert first_party_host_matches("science.nasa.gov", "nasa.gov") is True
    assert first_party_host_matches("projects.propublica.org", "propublica.org") is True
    assert first_party_host_matches("markets.businessinsider.com", "businessinsider.com") is True
    assert first_party_host_matches("make-it.cnbc.com", "cnbc.com") is True
    for shared in (
        "substack.com",
        "medium.com",
        "github.io",
        "wordpress.com",
        "blogspot.com",
        "ghost.io",
        "beehiiv.com",
        "notion.site",
        "pages.dev",
        "vercel.app",
        "netlify.app",
        "feedburner.com",
    ):
        assert first_party_host_matches(f"tenant.{shared}", shared) is False, shared

    assert public_host("https://www.science.org/content/article/sj%C3%B6gren") == "science.org"
    assert public_host("https://www.dw.com/en/m%C3%BCller-report/a-123") == "dw.com"
    for bad_pct in (
        "https://www.dw.com/en/bad%GG/a-123",
        "https://www.dw.com/en/bad%2fadmin/a-123",
        "https://www.dw.com/en/bad%5cadmin/a-123",
        "https://www.dw.com/en/bad%00/a-123",
        "https://www.dw.com/en/bad%252f/a-123",
        "https://www.dw.com/en/bad%C3/a-123",
        "https://www.dw.com/%61pi/secret/a-123",
        "https://www.science.org/%6cogin/article",
        "https://www.nytimes.com/subscription",
        "https://www.nytimes.com/subscription/all-access",
        "https://www.nytimes.com/subscriptions",
        "https://www.nytimes.com/register",
        "https://www.nytimes.com/paywall",
        "https://www.nytimes.com/pricing",
        "https://www.nytimes.com/checkout",
        "https://www.nytimes.com/join",
    ):
        assert public_host(bad_pct) == "", bad_pct

    def create_row(index: int, *, url: str, source_site_domain: str, item_domain: str, article_domain: str):
        source = DiscoverySource.objects.create(
            name=f"Source {index}",
            site_domain=source_site_domain,
            feed_url=f"https://{source_site_domain}/rss/{index}",
        )
        canonical, digest = canonicalize_url(url)
        article = CanonicalArticle.objects.create(
            id=UUID(int=20_000 + index),
            url_hash=digest,
            canonical_url=canonical,
            source_domain=article_domain,
            title=f"Story {index}",
            access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        )
        CatalogItem.objects.create(
            id=UUID(int=200 + index),
            source=source,
            article=article,
            url_hash=digest,
            title=article.title,
            canonical_url=canonical,
            source_domain=item_domain,
            source_name=f"Source {index}",
            summary="Public summary",
            discovered_at=NOW,
        )

    # 1: BBC host alias (bbc.co.uk article under bbc.com source)
    create_row(
        1,
        url="https://www.bbc.co.uk/news/articles/c123456",
        source_site_domain="bbc.com",
        item_domain="bbc.com",
        article_domain="bbc.com",
    )
    # 2: Safe first-party subdomain (science.nasa.gov under nasa.gov)
    create_row(
        2,
        url="https://science.nasa.gov/missions/europa-clipper",
        source_site_domain="nasa.gov",
        item_domain="nasa.gov",
        article_domain="nasa.gov",
    )
    # 3: Shared multi-tenant host must be rejected (alice.github.io under github.io)
    create_row(
        3,
        url="https://alice.github.io/posts/hello",
        source_site_domain="github.io",
        item_domain="github.io",
        article_domain="github.io",
    )
    # 4: Valid UTF-8 percent-encoded international slug
    create_row(
        4,
        url="https://www.dw.com/en/m%C3%BCller-report/a-12345",
        source_site_domain="dw.com",
        item_domain="dw.com",
        article_domain="dw.com",
    )

    requested = [str(UUID(int=200 + i)) for i in range(1, 5)]
    assert ids(page(client, "verify", ids=requested)) == [201, 202, 204]
    # Alias-aware exclusion: excluding bbc.com also excludes bbc.co.uk articles
    assert ids(page(client, "verify", ids=requested, exclude_domains=["bbc.com"])) == [202, 204]

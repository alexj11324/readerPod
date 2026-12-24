"""Public author arrivals are attributable, append-only, and safe to replay."""

from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from threading import Barrier, Event
from uuid import uuid4

import pytest
from django.db import connection, connections, transaction
from django.test.utils import CaptureQueriesContext
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.discovery.author_arrivals import AuthorArrivalBatch, append_author_arrivals
from apps.discovery.catalog_sync_api import router
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ArticleDecision,
    ArticleDiscoveryEvidence,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    PublisherProfile,
)
from apps.discovery.registry import _author_bibliography_source_key, upsert_author_articles
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db
FEEDS = "/discover/catalog/author-feeds"
ARRIVALS = "/discover/catalog/author-arrivals"
READINGS = "/discover/catalog/reading-candidates"
AUTH = {"X-Worker-Secret": "test-author-receipt-worker"}
NOW = datetime(2026, 12, 13, 5, tzinfo=UTC)


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", AUTH["X-Worker-Secret"])
    monkeypatch.setattr("apps.discovery.author_arrivals.timezone.now", lambda: NOW)
    api = NinjaAPI(urls_namespace="test_author_arrivals")
    api.add_router("/discover", router)
    return TestClient(api)


def author(domain="writer.example", *, name="Ada Writer", feed=None):
    return AuthorProfile.objects.create(
        display_name=name,
        normalized_name=name.lower(),
        primary_domain=domain,
        feed_url=f"https://{domain}/feed/" if feed is None else feed,
    )


def provenance(profile, *, url=None, domain=None, **attrs):
    return DiscoverySource.objects.create(
        name="Approved bibliography",
        site_domain=domain or profile.primary_domain,
        feed_url=_author_bibliography_source_key(url or profile.feed_url),
        discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
        **attrs,
    )


def item(path="new", **values):
    return {
        "canonical_url": f"https://writer.example/{path}",
        "title": "Current work",
        "summary": "Public excerpt",
        "published_at": NOW.isoformat(),
        "author_name": "Ada Writer",
        **values,
    }


def payload(profile, source, *items, **overrides):
    return {
        "author_id": str(profile.pk),
        "source_id": str(source.pk),
        "feed_url": profile.feed_url,
        "items": list(items) or [item()],
        **overrides,
    }


def feeds(client):
    response = client.get(FEEDS, headers=AUTH)
    assert response.status_code == 200, response.content
    return response.json()["feeds"]


def receive(client, batch):
    response = client.post(ARRIVALS, headers=AUTH, json=batch)
    assert response.status_code == 200, response.content
    return response.json()


def test_worker_only_routes_schema_and_batch_bounds(client):
    from readerpod.api import api

    profile = author()
    body = payload(profile, provenance(profile))
    schema = api.get_openapi_schema()["paths"]
    assert schema["/v1" + FEEDS]["get"]["security"]
    assert schema["/v1" + ARRIVALS]["post"]["security"]
    for headers in [
        {},
        {"Authorization": "Bearer invalid"},
        {**AUTH, "X-ReaderPod-Api-User-Id": "123"},
    ]:
        assert client.get(FEEDS, headers=headers).status_code == 401
        assert client.post(ARRIVALS, headers=headers, json=body).status_code == 401
    for invalid in [
        {"items": []},
        {"items": [item()] * 11},
        {"author_id": "invalid"},
        {"feed_url": "x" * 2049},
        {"credentials": "no"},
        {"allow_spending": True},
        *(
            {"items": [item(**fields)]}
            for fields in [
                {"text": "article"},
                {"body": "raw"},
                {"score": 1},
                {"cookie": "no"},
                {"summary": "s" * 421},
                {"title": "t" * 501},
                {"author_name": "a" * 256},
                {"canonical_url": "u" * 2049},
                {"published_at": 1},
            ]
        ),
    ]:
        assert client.post(ARRIVALS, headers=AUTH, json={**body, **invalid}).status_code == 422
    assert not AuthorArticle.objects.exists()


def test_directory_projects_distinct_primary_and_alias_channels_without_n_plus_one(client):
    profile = author()
    source = provenance(profile)
    AuthorIdentity.objects.create(
        author=profile, domain="www.writer.example", feed_url=profile.feed_url
    )
    alias = "https://www.journal.example/writers/ada/atom.xml"
    AuthorIdentity.objects.create(author=profile, domain="journal.example", feed_url=alias)
    alias_source = provenance(profile, url=alias, domain="journal.example")
    for number in range(32):
        member = author(f"blog{number}.example")
        provenance(member)
    with CaptureQueriesContext(connection) as queries:
        rows = feeds(client)
    assert len(queries) == 4
    assert len(rows) == 34
    assert [row["feed_url"] for row in rows] == sorted(row["feed_url"] for row in rows)
    selected = [row for row in rows if row["author_id"] == str(profile.pk)]
    assert selected == [
        {
            "author_id": str(profile.pk),
            "source_id": str(channel.pk),
            "feed_url": url,
            "source_domain": channel.site_domain,
            "author_name": profile.display_name,
            "requires_byline": byline,
            "is_substack": False,
        }
        for channel, url, byline in [(source, profile.feed_url, False), (alias_source, alias, True)]
    ]
    receipt = payload(
        profile, alias_source, item(canonical_url="https://journal.example/one"), feed_url=alias
    )
    assert receive(client, receipt) == {"accepted": 1, "skipped": 0}
    assert CatalogItem.objects.get().source_id == alias_source.pk


def test_no_partial_projection_when_ambiguity_check_would_truncate(client, monkeypatch):
    provenance(author())
    author("other.example")
    monkeypatch.setattr("apps.discovery.author_arrivals._MAX_DIRECTORY_ROWS", 1)
    assert client.get(FEEDS, headers=AUTH).status_code == 503


def test_directory_rejects_unsupported_unattributed_unsafe_and_blocked_channels(
    client, monkeypatch
):
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "blocked.example")
    author("no-provenance.example")
    for domain, url in [
        ("user.example", "https://user:pass@user.example/feed"),
        ("token.example", "https://token.example/feed?token=secret"),
        ("missing.example", "https://missing.example"),
        ("differ.example", "https://other.example/feed"),
        ("route.example", "https://route.example/private/feed"),
        ("archive.example", "https://archive.example/api/v1/archive"),
        ("admin.example", "https://admin.example/%61dmin/feed"),
        ("link.example", "http://link.example/feed"),
        ("127.0.0.1", "https://127.0.0.1/feed"),
        ("home.local", "https://home.local/feed"),
        ("intranet.internal", "https://intranet.internal/feed"),
        ("news.blocked.example", "https://news.blocked.example/feed"),
        ("x.com", "https://x.com/profile/feed"),
        ("writer.substack.com", "https://writer.substack.com/api/v1/archive"),
    ]:
        profile = author(domain, feed=url)
        source = provenance(profile)
        assert client.post(ARRIVALS, headers=AUTH, json=payload(profile, source)).status_code == 409
    profile = author("profile.example", feed="")
    alias = "https://platform.example/feed"
    AuthorIdentity.objects.create(
        author=profile, domain="platform.example", platform="social", feed_url=alias
    )
    provenance(profile, url=alias, domain="platform.example")
    assert feeds(client) == []


@pytest.mark.parametrize(
    "change",
    [
        "inactive",
        "withdrawn",
        "publisher_withdrawal",
        "polled",
        "conflicted",
        "competing_profile",
        "competing_alias",
        "changed_domain",
        "changed_method",
        "changed_feed",
        "blocked",
        "removed",
    ],
)
def test_receipt_rechecks_live_eligibility(client, monkeypatch, change):
    profile = author()
    source = provenance(profile)
    body = payload(profile, source)
    assert len(feeds(client)) == 1
    if change == "inactive":
        DiscoverySource.objects.update(is_active=False)
    elif change == "withdrawn":
        DiscoverySource.objects.update(is_withdrawn=True)
    elif change == "publisher_withdrawal":
        DiscoverySource.objects.create(
            name="Paper",
            site_domain=profile.primary_domain,
            feed_url="https://writer.example/news",
            is_withdrawn=True,
        )
    elif change == "polled":
        DiscoverySource.objects.create(
            name="Paper",
            site_domain=profile.primary_domain,
            feed_url="http://www.writer.example/Feed",
        )
    elif change == "conflicted":
        AuthorProfile.objects.update(identity_conflict=True)
    elif change == "competing_profile":
        author(name="Bob", feed="https://www.writer.example/feed")
    elif change == "competing_alias":
        second = author("another.example", name="Bob", feed="")
        AuthorIdentity.objects.create(
            author=second, domain="writer.example", feed_url=profile.feed_url
        )
    elif change == "changed_domain":
        DiscoverySource.objects.update(site_domain="unrelated.example")
    elif change == "changed_method":
        DiscoverySource.objects.update(discovery_method="curated_directory")
    elif change == "changed_feed":
        AuthorProfile.objects.update(feed_url="https://writer.example/rss")
    elif change == "blocked":
        monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", profile.primary_domain)
    elif change == "removed":
        source.delete()
    assert not feeds(client)
    response = client.post(ARRIVALS, headers=AUTH, json=body)
    assert response.status_code == 409 and response.json()["code"] == "stale_author_feed"
    assert not AuthorArticle.objects.exists()


def test_post_cannot_rebind_author_source_or_registered_url(client):
    profile = author()
    source = provenance(profile)
    for values in [
        {"author_id": str(uuid4())},
        {"source_id": str(uuid4())},
        {"feed_url": profile.feed_url.rstrip("/")},
        {"feed_url": "https://writer.example/rss"},
        {"feed_url": "https://writer.example/feed?token=h"},
    ]:
        body = payload(profile, source, **values)
        assert client.post(ARRIVALS, headers=AUTH, json=body).status_code == 409
    assert not AuthorArticle.objects.exists()


@pytest.mark.parametrize("signal", ["publisher", "identity", "author", "medium"])
def test_shared_publications_require_an_exact_normalized_byline(client, signal):
    profile = author()
    source = provenance(profile)
    if signal == "publisher":
        PublisherProfile.objects.create(
            domain=profile.primary_domain, display_name="The paper", is_multi_author=True
        )
    elif signal == "identity":
        AuthorIdentity.objects.create(
            author=author("elsewhere.example", feed=""), domain=profile.primary_domain
        )
    elif signal == "medium":
        AuthorIdentity.objects.create(
            author=profile,
            domain=profile.primary_domain,
            platform="medium",
            feed_url=profile.feed_url,
        )
    else:
        author(name="Ben Writer", feed="")
    assert feeds(client)[0]["requires_byline"]
    result = receive(
        client,
        payload(
            profile,
            source,
            item("missing", author_name=""),
            item("other", author_name="Bob"),
            item("partial", author_name="By Ada Writer and Bob"),
            item("allowed", author_name="Ａda  WRITER "),
        ),
    )
    assert result == {"accepted": 1, "skipped": 3}
    assert AuthorArticle.objects.get().canonical_url.endswith("/allowed")


def test_only_recent_real_dated_first_party_items_survive_and_reach_reading_selection(client):
    profile = author()
    source = provenance(profile)
    body = payload(
        profile,
        source,
        item("allowed", author_name=""),
        item("edge", published_at=(NOW - timedelta(days=7)).isoformat()),
        item("old", published_at=(NOW - timedelta(days=7, seconds=1)).isoformat()),
        item("tomorrow", published_at=(NOW + timedelta(seconds=1)).isoformat()),
        item("invalid", published_at="unknown"),
        item("naive", published_at=NOW.replace(tzinfo=None).isoformat()),
        item("other", author_name="Bob"),
        item("no-title", title=" "),
        item("broken", summary="bad\x00"),
        item("allowed/"),
    )
    assert receive(client, body) == {"accepted": 2, "skipped": 8}
    recent = client.post(READINGS, headers=AUTH, json={"lane": "recent"}).json()["items"]
    assert {row["canonical_url"] for row in recent} == {
        item("edge")["canonical_url"],
        item("allowed")["canonical_url"],
    }
    assert {row["source_id"] for row in recent} == {str(source.pk)}
    for urls in [
        [
            "http://writer.example/new",
            "https://other.example/new",
            "https://127.0.0.1/new",
            "https://u:p@writer.example/new",
            "https://writer.example:8443/new",
            "https://writer.example/new?key=1",
            "https://writer.example/new#foo",
            "https://writer.example/private/one",
            profile.feed_url,
            "https://writer.example/",
        ],
        [
            "https://writer.example/a/../index",
            "https://writer.example/%2e%2e/index",
            "https://writer.example/%2Fnews",
            "https://writer.example/%3Fkey",
            "https://writer.example/%252Fadmin",
            "https://writer.example//index",
        ],
    ]:
        result = receive(
            client, payload(profile, source, *(item(canonical_url=url) for url in urls))
        )
        assert result == {"accepted": 0, "skipped": len(urls)}


@pytest.mark.parametrize(
    "host,signal",
    [
        ("writer.substack.com", "host"),
        ("notes.example", "identity"),
        ("news.example", "legacy"),
        ("column.example", "source"),
    ],
)
def test_substack_is_recent_rss_metadata_only_and_never_enters_reading_queue(client, host, signal):
    profile = author(host)
    source = provenance(profile)
    if signal == "identity":
        AuthorIdentity.objects.create(
            author=profile, domain=host, platform="substack", feed_url=profile.feed_url
        )
    if signal == "legacy":
        AuthorProfile.objects.update(next_archive_urls=[f"https://{host}/api/v1/archive?offset=15"])
    if signal == "source":
        DiscoverySource.objects.update(source_category=DiscoverySource.SourceCategory.SUBSTACK)
    (row,) = feeds(client)
    assert row["is_substack"] and row["requires_byline"]
    result = receive(
        client,
        payload(
            profile,
            source,
            item(canonical_url=f"https://www.{host}/p/recent"),
            item(
                canonical_url=f"https://{host}/p/ancient",
                published_at=(NOW - timedelta(days=8)).isoformat(),
            ),
            item(canonical_url=f"https://{host}/p/other", author_name=""),
            item(canonical_url=f"https://{host}/api/v1/archive"),
        ),
    )
    assert result == {"accepted": 1, "skipped": 3}
    work = AuthorArticle.objects.get()
    assert work.acquisition_layer == "substack_rss" and work.content_kind == "newsletter"
    assert work.catalog_item.rights_state == "metadata_only"
    assert (
        work.canonical_article.access_state == "metadata_only"
        and not work.canonical_article.content_json
    )
    assert not client.post(READINGS, headers=AUTH, json={"lane": "recent"}).json()["items"]


def test_receipts_preserve_prior_metadata_manual_decisions_and_bibliography(client):
    profile = author()
    prior, sibling = upsert_author_articles(
        profile,
        [
            {
                "title": name,
                "url": f"https://writer.example/{name}",
                "evidence_url": profile.feed_url,
            }
            for name in ["existing", "sibling"]
        ],
    )
    source = prior.catalog_item.source
    manual = ArticleDecision.objects.create(
        catalog_item=prior.catalog_item, manually_overridden=True, idempotency_key="preserve"
    )
    url, digest = canonicalize_url("https://writer.example/canonical-only")
    CanonicalArticle.objects.create(
        url_hash=digest,
        canonical_url=url,
        source_domain="writer.example",
        title="Other",
        authors=["Jane"],
    )
    prior_data = AuthorArticle.objects.values().get(pk=prior.pk)
    body = payload(
        profile, source, item("existing", title="overwrite"), item("canonical-only"), item("new")
    )
    assert receive(client, body) == {"accepted": 1, "skipped": 2}
    assert receive(client, body) == {"accepted": 0, "skipped": 3}
    assert AuthorArticle.objects.filter(pk=sibling.pk).exists()
    assert ArticleDecision.objects.filter(pk=manual.pk, manually_overridden=True).exists()
    assert AuthorArticle.objects.values().get(pk=prior.pk) == prior_data
    assert not CatalogItem.objects.get(pk=prior.catalog_item_id).summary
    assert CanonicalArticle.objects.get(url_hash=digest).authors == ["Jane"]
    assert AuthorProfile.objects.get(pk=profile.pk).article_count == 3
    assert DiscoverySource.objects.count() == 1
    evidence = ArticleDiscoveryEvidence.objects.get(
        catalog_item__canonical_url=item()["canonical_url"]
    )
    assert evidence.evidence_url == profile.feed_url.rstrip("/") and evidence.source_id == source.pk
    with pytest.raises(ValueError):
        upsert_author_articles(profile, [], append_only=True, reconcile_snapshot=True)


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("same_feed", [True, False])
def test_duplicates_and_two_feeds_racing_for_one_public_link_preserve_winner(client, same_feed):
    if connection.vendor != "postgresql":
        pytest.skip("PostgreSQL row locks")
    first = author()
    left = AuthorArrivalBatch(**payload(first, provenance(first)))
    if same_feed:
        right = left
    else:
        second = author(feed="https://writer.example/second/feed", name="Bob")
        right = AuthorArrivalBatch(**payload(second, provenance(second), item(author_name="Bob")))
    barrier = Barrier(2)

    def submit(batch):
        try:
            barrier.wait(timeout=10)
            return append_author_arrivals(batch).accepted
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=2) as pool:
        jobs = [pool.submit(submit, batch) for batch in (left, right)]
        assert sorted(job.result(timeout=15) for job in jobs) == [0, 1]
    assert (
        AuthorArticle.objects.count()
        == CatalogItem.objects.count()
        == CanonicalArticle.objects.count()
        == 1
    )
    assert ArticleDiscoveryEvidence.objects.count() == 1
    assert len(CanonicalArticle.objects.get().authors) == 1


@pytest.mark.django_db(transaction=True)
def test_receipt_waits_for_concurrent_withdrawal_then_rejects(client):
    if connection.vendor != "postgresql":
        pytest.skip("PostgreSQL row locks")
    profile = author()
    source = provenance(profile)
    body = AuthorArrivalBatch(**payload(profile, source))
    locking = Event()

    def observe(execute, sql, params, many, context):
        if "discovery_source" in sql and "FOR UPDATE" in sql:
            locking.set()
        return execute(sql, params, many, context)

    def submit():
        try:
            with connection.execute_wrapper(observe):
                return append_author_arrivals(body)
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=1) as pool:
        with transaction.atomic():
            DiscoverySource.objects.filter(pk=source.pk).update(is_withdrawn=True)
            pending = pool.submit(submit)
            assert locking.wait(timeout=10)
        assert pending.result(timeout=15) is None
    assert not AuthorArticle.objects.exists()


def test_custom_substack_alias_keeps_rss_restriction_after_ownership_changes(client):
    profile = author("personal.example", feed="")
    feed = "https://notes.example/feed"
    alias = AuthorIdentity.objects.create(
        author=profile, domain="notes.example", platform="web", feed_url=feed
    )
    AuthorProfile.objects.update(
        next_archive_urls=["https://notes.example/api/v1/archive?offset=10"]
    )
    source = provenance(profile, url=feed, domain="notes.example")
    (old,) = upsert_author_articles(
        profile,
        [
            {
                "title": "Old work",
                "url": "https://notes.example/p/old",
                "evidence_url": feed,
            }
        ],
    )
    assert feeds(client)[0]["is_substack"]
    receipt = payload(
        profile, source, item(canonical_url="https://notes.example/p/new"), feed_url=feed
    )
    assert receive(client, receipt) == {"accepted": 1, "skipped": 0}
    assert not client.post(READINGS, headers=AUTH, json={"lane": "archive"}).json()["items"]
    alias.delete()
    AuthorProfile.objects.update(next_archive_urls=[])
    new = CatalogItem.objects.exclude(pk=old.catalog_item_id).get()
    for lane in ("recent", "verify", "archive", "priority"):
        if lane == "archive":
            CatalogItem.objects.filter(pk=new.pk).update(published_at=NOW - timedelta(days=10))
        if lane == "priority":
            CatalogItem.objects.filter(pk=new.pk).update(quality_score=0.9)
        body = {"lane": lane}
        if lane == "verify":
            body["ids"] = [str(new.pk)]
        rows = client.post(READINGS, headers=AUTH, json=body).json()["items"]
        assert str(new.pk) not in {row["id"] for row in rows}


def test_channel_evidence_can_only_tighten_the_author_feed(client):
    profile = author()
    source = provenance(profile)
    batch = payload(
        profile,
        source,
        item(canonical_url="https://writer.example/p/recent"),
        item(canonical_url="https://writer.example/p/other", author_name=""),
        item(canonical_url="https://writer.example/article"),
    )
    batch["is_substack"] = True
    assert receive(client, batch) == {"accepted": 1, "skipped": 2}
    work = AuthorArticle.objects.get()
    assert work.content_kind == "newsletter" and work.acquisition_layer == "substack_rss"
    DiscoverySource.objects.update(source_category=DiscoverySource.SourceCategory.SUBSTACK)
    batch["is_substack"] = False
    assert receive(client, batch)["accepted"] == 0


@pytest.mark.parametrize("domain", ["nytimes.com", "wired.com"])
def test_trusted_former_roster_author_feed_allows_metadata_not_body(client, domain):
    profile = author(domain, feed=f"https://{domain}/rss")
    source = provenance(profile)
    assert [row["source_id"] for row in feeds(client)] == [str(source.pk)]
    url = f"https://{domain}/articles/synthetic-excerpt"
    assert receive(client, payload(profile, source, item(canonical_url=url))) == {
        "accepted": 1, "skipped": 0,
    }
    # Non-owner-held publishers are no longer excluded by shadow KNOWN_PAYWALLED_DOMAINS:
    # newly ingested metadata_only arrivals qualify for both metadata and factual reading checks.
    recent_reading = client.post(READINGS, headers=AUTH, json={"lane": "recent"}).json()["items"]
    assert [row["canonical_url"] for row in recent_reading] == [url]
    rows = client.post(
        READINGS, headers=AUTH, json={"lane": "recent", "purpose": "metadata"},
    ).json()["items"]
    assert [row["canonical_url"] for row in rows] == [url]

    # Once factually classified as paywall_preview / partial_preview, full-body verify fails closed
    # while metadata review remains permitted.
    catalog_item = CatalogItem.objects.get(canonical_url=url)
    CatalogItem.objects.filter(pk=catalog_item.pk).update(
        rights_state=CatalogItem.RightsState.PARTIAL_PREVIEW,
    )
    CanonicalArticle.objects.filter(pk=catalog_item.article_id).update(
        access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW,
    )
    assert (
        client.post(
            READINGS, headers=AUTH, json={"lane": "verify", "ids": [str(catalog_item.pk)]},
        ).json()["items"]
        == []
    )
    metadata_verify = client.post(
        READINGS,
        headers=AUTH,
        json={"lane": "verify", "ids": [str(catalog_item.pk)], "purpose": "metadata"},
    ).json()["items"]
    assert [row["canonical_url"] for row in metadata_verify] == [url]

    # Owner-paywall domains remain excluded at both feed-directory and arrival boundaries.
    owner_profile = author("wsj.com", name="WSJ Writer", feed="https://wsj.com/rss")
    owner_source = provenance(owner_profile)
    assert str(owner_source.pk) not in {row["source_id"] for row in feeds(client)}
    assert (
        client.post(
            ARRIVALS,
            headers=AUTH,
            json=payload(
                owner_profile,
                owner_source,
                item(canonical_url="https://wsj.com/articles/owner-held"),
            ),
        ).status_code
        == 409
    )


def test_target_revalidation_avoids_cursors_and_unrelated_withdrawals_while_enforcing_parent_withdrawal(
    client,
):
    from apps.discovery.author_arrivals import author_feed_directory

    profile = author("sub.writer.example", name="Ada Sub", feed="https://sub.writer.example/feed")
    source = provenance(profile)
    for idx in range(5):
        DiscoverySource.objects.create(
            name=f"Unrelated Withdrawn {idx}",
            site_domain=f"withdrawn-{idx}.example",
            feed_url=f"https://withdrawn-{idx}.example/rss",
            is_withdrawn=True,
        )

    batch = AuthorArrivalBatch(
        **payload(
            profile,
            source,
            item(canonical_url="https://sub.writer.example/essay-1", author_name="Ada Sub"),
        )
    )
    with CaptureQueriesContext(connection) as directory_queries:
        directory = author_feed_directory(batch)
    assert [row.feed_url for row in directory.feeds] == [profile.feed_url]
    assert len(directory_queries) <= 4
    for entry in directory_queries:
        upper_sql = entry["sql"].upper()
        assert "DECLARE " not in upper_sql
        assert "FETCH FORWARD" not in upper_sql

    with CaptureQueriesContext(connection) as arrival_queries:
        result = append_author_arrivals(batch)
    assert result is not None and result.accepted == 1 and result.skipped == 0
    for entry in arrival_queries:
        upper_sql = entry["sql"].upper()
        assert "DECLARE " not in upper_sql
        assert "FETCH FORWARD" not in upper_sql

    # A withdrawn parent domain must still reject subdomain arrivals cleanly.
    DiscoverySource.objects.create(
        name="Withdrawn Parent Domain",
        site_domain="writer.example",
        feed_url="https://writer.example/rss",
        is_withdrawn=True,
    )
    blocked_batch = AuthorArrivalBatch(
        **payload(
            profile,
            source,
            item(canonical_url="https://sub.writer.example/essay-2", author_name="Ada Sub"),
        )
    )
    assert append_author_arrivals(blocked_batch) is None

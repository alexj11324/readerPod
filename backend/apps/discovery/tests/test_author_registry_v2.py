"""Comprehensive tests for Author Registry V2: schema, SSOT isolation, two-layer enrichment, API & Discover hydration."""

from __future__ import annotations

import json
import uuid
from datetime import timedelta
from pathlib import Path

import httpx
import pytest
from django.contrib import admin
from django.db import IntegrityError, transaction
from django.utils import timezone
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.api import router as discovery_router
from apps.discovery.author_api import router as authors_router
from apps.discovery.author_enrichment import (
    FirecrawlCloudAuthorClient,
    enrich_author,
    match_rsshub_radar_route,
)
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ArticleDiscoveryEvidence,
    AuthorArticle,
    AuthorEnrichmentJob,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    EditorialPick,
    PublisherProfile,
)
from apps.discovery.registry import (
    get_author_registry_payload,
    hash_identity_url,
    is_domain_multi_author,
    lookup_author_profile,
    resolve_or_upsert_author,
    resolve_or_upsert_publisher,
    upsert_author_articles,
    upsert_author_identity,
)
from apps.discovery.service import (
    build_discover_feed,
    get_discover_section_page,
    get_related_catalog_items,
    ingest_editorial_seed,
)
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db

REQUIRED_AUTHOR_WIRE_KEYS = frozenset(
    {
        "author_id",
        "domain",
        "display_name",
        "is_personal_site",
        "avatar_url",
        "avatar_source",
        "avatar_license",
        "avatar_attribution",
        "feed_url",
        "bio",
        "same_as",
        "articles",
        "article_count",
        "has_more",
        "next_cursor",
        "content_kinds",
        "source_domains",
        "source",
        "enrichment_layer",
        "enrichment_status",
        "stale_while_revalidate",
        "cached_at",
        "identity_conflict",
    }
)


@pytest.fixture
def author_api_client(monkeypatch, db):
    alice = UserProfile.objects.create(clerk_user_id="author_v2_alice", email="alice@example.com")
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-worker-secret-42")
    monkeypatch.setattr(
        ClerkBearerAuth,
        "authenticate",
        lambda self, request, token: alice if token == "tok-alice" else None,
    )

    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_author_registry_v2_api")
    test_api.add_router("/authors", authors_router)
    test_api.add_router("/discover", discovery_router)
    class SignedProductReads(TestClient):
        def get(self, path, *args, **kwargs):
            if not path.startswith("/authors/cold-start/"):
                kwargs.setdefault("headers", {"Authorization": "Bearer tok-alice"})
            return super().get(path, *args, **kwargs)

    return SignedProductReads(test_api)


# ---------------------------------------------------------------------------
# 1. PostgreSQL / Django Schema, Constraints & Admin Registration
# ---------------------------------------------------------------------------


def test_schema_extensions_and_admin_registration():
    pub = PublisherProfile.objects.create(
        domain="example-journal.org",
        display_name="Example Journal",
        is_multi_author=True,
        rsshub_namespace="example-journal/author",
    )
    assert pub.is_multi_author is True
    assert pub.rsshub_namespace == "example-journal/author"

    author = AuthorProfile.objects.create(
        display_name="Clara Vance",
        normalized_name="clara vance",
        primary_domain="example-journal.org",
    )
    assert author.enrichment_layer == "pending"
    assert author.enrichment_status == "pending"
    assert author.last_enriched_at is None
    assert author.article_count == 0

    for model in (
        AuthorProfile,
        PublisherProfile,
        AuthorIdentity,
        AuthorArticle,
        AuthorEnrichmentJob,
    ):
        assert model in admin.site._registry


def test_author_identity_partial_unique_constraint():
    a1 = AuthorProfile.objects.create(
        display_name="Hannah Wohl",
        normalized_name="hannah wohl",
        primary_domain="multi-paper.example",
    )
    a2 = AuthorProfile.objects.create(
        display_name="Oliver Bullough",
        normalized_name="oliver bullough",
        primary_domain="multi-paper.example",
    )

    # Empty profile_url_hash is exempt from the partial unique constraint
    AuthorIdentity.objects.create(author=a1, domain="multi-paper.example", profile_url_hash="")
    AuthorIdentity.objects.create(author=a2, domain="multi-paper.example", profile_url_hash="")

    url_hash = hash_identity_url("https://multi-paper.example/profile/hannah-wohl")
    AuthorIdentity.objects.create(
        author=a1,
        domain="multi-paper.example",
        profile_slug="hannah-wohl",
        profile_url="https://multi-paper.example/profile/hannah-wohl",
        profile_url_hash=url_hash,
    )

    # Duplicate non-empty (domain, profile_url_hash) MUST be rejected by DB constraint
    with pytest.raises(IntegrityError):
        with transaction.atomic():
            AuthorIdentity.objects.create(
                author=a2,
                domain="multi-paper.example",
                profile_slug="hannah-wohl-dup",
                profile_url="https://multi-paper.example/profile/hannah-wohl",
                profile_url_hash=url_hash,
            )

    # upsert_author_identity idempotently updates the owner and rejects hijacking by another author
    updated_ident, created = upsert_author_identity(
        author=a1,
        domain="multi-paper.example",
        profile_url="https://www.multi-paper.example/profile/hannah-wohl/",
        profile_slug="hannah-wohl",
        rsshub_route="/multipaper/author/hannah-wohl",
        feed_url="https://multi-paper.example/profile/hannah-wohl/rss",
    )
    assert created is False
    assert updated_ident.rsshub_route == "/multipaper/author/hannah-wohl"

    with pytest.raises(ValueError, match="AuthorIdentity conflict"):
        upsert_author_identity(
            author=a2,
            domain="multi-paper.example",
            profile_url="https://multi-paper.example/profile/hannah-wohl",
        )


def test_layer1_multi_author_rss_filters_other_writers_and_rejects_site_logo():
    multi_rss = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>Daily Paper All Articles</title>
        <description>General news and commentary from Daily Paper.</description>
        <image><url>https://daily-paper.example/site-logo.png</url></image>
        <item>
          <title>Hannah Piece 1</title>
          <link>https://daily-paper.example/hannah-1</link>
          <author>Hannah Wohl</author>
        </item>
        <item>
          <title>Oliver Piece 1</title>
          <link>https://daily-paper.example/oliver-1</link>
          <author>Oliver Bullough</author>
        </item>
        <item>
          <title>Oliver Piece 2</title>
          <link>https://daily-paper.example/oliver-2</link>
          <author>Oliver Bullough</author>
        </item>
      </channel>
    </rss>
    """
    article_html = """<!doctype html>
    <html>
      <head>
        <link rel="alternate" type="application/rss+xml" href="/rss.xml" />
        <script type="application/ld+json">
          {
            "@type": "NewsArticle",
            "publisher": {"@type": "NewsMediaOrganization", "name": "Daily Paper"},
            "author": {"@type": "Person", "name": "Oliver Bullough"}
          }
        </script>
      </head>
      <body><h1>Oliver Piece 1</h1></body>
    </html>
    """

    def handler(request: httpx.Request) -> httpx.Response:
        if str(request.url) == "https://daily-paper.example/oliver-1":
            return httpx.Response(200, text=article_html, headers={"Content-Type": "text/html"})
        if str(request.url) == "https://daily-paper.example/rss.xml":
            return httpx.Response(200, text=multi_rss, headers={"Content-Type": "application/rss+xml"})
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    job, payload = enrich_author(
        author_name="Oliver Bullough",
        domain="daily-paper.example",
        article_url="https://daily-paper.example/oliver-1",
        rsshub_base_url="",
        http_client=mock_client,
        firecrawl_client=FirecrawlCloudAuthorClient(api_key="", http_client=mock_client),
    )

    assert payload is not None
    # Strictly only Oliver's articles — ZERO Hannah Wohl leakage!
    assert {a["title"] for a in payload["articles"]} == {"Oliver Piece 1", "Oliver Piece 2"}
    # Site logo from multi-author RSS MUST NEVER be used as Oliver's portrait!
    assert payload["avatar_url"] is None
    assert job.status == AuthorEnrichmentJob.Status.PARTIAL


def test_author_article_unique_constraint_and_catalog_linking():
    src = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED,
        name="Indie Essays",
        feed_url="https://indie-essays.example/feed.xml",
        site_domain="indie-essays.example",
    )
    picks = ingest_editorial_seed(
        src,
        [
            {
                "url": "https://indie-essays.example/posts/deep-craft",
                "title": "Deep Craft in Software",
                "summary": "Why durability beats churn.",
                "authors": ["Elena Rostova"],
                "source_name": "Indie Essays",
                "topics": ["engineering"],
            }
        ],
    )
    catalog_item = picks[0].catalog_item

    a1 = resolve_or_upsert_author(
        display_name="Elena Rostova",
        primary_domain="indie-essays.example",
    ).author
    a2 = resolve_or_upsert_author(
        display_name="Marcus Vance",
        primary_domain="indie-essays.example",
    ).author

    saved = upsert_author_articles(
        a1,
        [
            {
                "title": "Deep Craft in Software",
                "url": "https://indie-essays.example/posts/deep-craft?utm_source=test",
                "summary": "Why durability beats churn.",
                "published_at": "2026-11-20T10:00:00Z",
            },
            {
                "title": "Deep Craft in Software (duplicate tracking param)",
                "url": "https://indie-essays.example/posts/deep-craft?ref=newsletter",
            },
            {
                "title": "SSRF Private Link Must Be Ignored",
                "url": "http://127.0.0.1/internal",
            },
        ],
        acquisition_layer="native_rss",
    )
    assert len(saved) == 1
    assert saved[0].reading_time_minutes == 0
    assert saved[0].catalog_item_id == catalog_item.id
    assert saved[0].canonical_article_id == catalog_item.article_id
    a1.refresh_from_db()
    assert a1.article_count == 1

    # Co-author can reference the same canonical article URL without violating (author, url_hash)
    coauthor_saved = upsert_author_articles(
        a2,
        [{"title": "Deep Craft in Software", "url": "https://indie-essays.example/posts/deep-craft"}],
        acquisition_layer="rsshub",
    )
    assert len(coauthor_saved) == 1
    catalog_item.refresh_from_db()
    assert {a["name"] for a in catalog_item.authors} == {"Elena Rostova", "Marcus Vance"}

    # Duplicate (author, url_hash) at raw DB level raises IntegrityError
    with pytest.raises(IntegrityError):
        AuthorArticle.objects.create(
            author=a1,
            canonical_url=saved[0].canonical_url,
            url_hash=saved[0].url_hash,
            title="Duplicate",
            source_domain="indie-essays.example",
        )


def test_author_bibliography_preserves_distinct_unicode_coauthors():
    a1 = resolve_or_upsert_author(display_name="王芳", primary_domain="cn-essays.example").author
    a2 = resolve_or_upsert_author(display_name="李娜", primary_domain="cn-essays.example").author
    entry = {"title": "共同署名文章", "url": "https://cn-essays.example/posts/shared"}

    upsert_author_articles(a1, [entry])
    upsert_author_articles(a2, [entry])

    item = CatalogItem.objects.get(canonical_url="https://cn-essays.example/posts/shared")
    assert item.authors == [
        {"name": "王芳", "slug": "王芳"},
        {"name": "李娜", "slug": "李娜"},
    ]


def test_author_bibliography_enters_long_term_catalog_and_survives_rotation():
    published = timezone.now() - timedelta(days=800)
    author = resolve_or_upsert_author(
        display_name="Mira Chen",
        primary_domain="letters.example",
        feed_url="https://letters.example/feed.xml",
    ).author

    saved = upsert_author_articles(
        author,
        [
            {
                "title": "An Old Systems Essay",
                "url": "https://letters.example/posts/old-systems-essay",
                "summary": "A durable essay discovered from the author archive.",
                "published_at": published,
                "cover_image_url": "https://letters.example/images/old-systems.jpg",
                "reading_time_minutes": 14,
            }
        ],
        acquisition_layer="native_rss",
    )

    assert len(saved) == 1
    item = CatalogItem.objects.get(url_hash=saved[0].url_hash)
    assert saved[0].catalog_item_id == item.id
    assert saved[0].canonical_article_id == item.article_id
    assert item.reading_time_minutes == 14
    sparse = upsert_author_articles(author, [{"title": item.title, "url": item.canonical_url}])
    assert sparse[0].reading_time_minutes == 14
    assert item.article.word_count == 0
    assert item.article.access_state == "metadata_only"
    assert item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert item.rights_basis == "author_feed_or_archive_metadata_only"
    assert item.quality_score is None
    assert item.published_at == published
    assert item.source is not None
    assert item.source.discovery_method == AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
    assert ArticleDiscoveryEvidence.objects.filter(
        catalog_item=item,
        source=item.source,
        evidence_url="https://letters.example/feed.xml",
    ).exists()

    # The bounded author first-page/cache may rotate, but the long-term catalog row must remain.
    saved[0].delete()
    assert CatalogItem.objects.filter(id=item.id).exists()


def test_author_bibliography_uses_per_entry_feed_evidence_for_mixed_feeds():
    author = resolve_or_upsert_author(
        display_name="Mixed Feed Writer",
        primary_domain="mixed.example",
        feed_url="https://mixed.example/primary-feed.xml",
    ).author

    saved = upsert_author_articles(
        author,
        [
            {
                "title": "Primary Feed Essay",
                "url": "https://mixed.example/posts/primary",
                "evidence_url": "https://mixed.example/primary-feed.xml",
            },
            {
                "title": "Secondary Feed Essay",
                "url": "https://mixed.example/posts/secondary",
                "evidence_url": "https://mixed.example/secondary-feed.xml",
            },
        ],
    )

    assert len(saved) == 2
    evidence_by_title = {
        evidence.catalog_item.title: evidence.evidence_url
        for evidence in ArticleDiscoveryEvidence.objects.filter(catalog_item__url_hash__in=[row.url_hash for row in saved])
    }
    assert evidence_by_title == {
        "Primary Feed Essay": "https://mixed.example/primary-feed.xml",
        "Secondary Feed Essay": "https://mixed.example/secondary-feed.xml",
    }
    assert DiscoverySource.objects.filter(discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD).count() == 2


def test_author_bibliography_preserves_original_curated_source_and_adds_evidence():
    from apps.extraction.security import canonicalize_url

    curated_source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        name="Curated Essay Index",
        feed_url="https://shared.example/feed.xml",
        site_domain="curated.example",
    )
    canonical_url, url_hash = canonicalize_url("https://shared.example/posts/shared-essay")
    article = CanonicalArticle.objects.create(
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        canonical_url=canonical_url,
        source_domain="shared.example",
        title="Shared Essay",
        authors=[],
        detected_language="und",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = CatalogItem.objects.create(
        article=article,
        source=curated_source,
        canonical_url=canonical_url,
        url_hash=url_hash,
        title="Shared Essay",
        authors=[],
        source_name="Curated Essay Index",
        source_domain="shared.example",
        detected_language="und",
        rights_state=CatalogItem.RightsState.METADATA_ONLY,
    )
    author = resolve_or_upsert_author(
        display_name="Shared Writer",
        primary_domain="shared.example",
        feed_url="https://shared.example/feed.xml",
    ).author

    saved = upsert_author_articles(
        author,
        [{"title": "Shared Essay", "url": "https://shared.example/posts/shared-essay"}],
    )

    item.refresh_from_db()
    assert len(saved) == 1
    assert saved[0].catalog_item_id == item.id
    assert item.source_id == curated_source.id
    assert any(a.get("name") == "Shared Writer" for a in item.authors)
    author_source = DiscoverySource.objects.get(discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD)
    assert author_source.id != curated_source.id
    assert ArticleDiscoveryEvidence.objects.filter(
        catalog_item=item,
        source=author_source,
        evidence_url="https://shared.example/feed.xml",
    ).exists()


def test_author_bibliography_sources_do_not_consume_daily_supply_budget():
    from apps.discovery.supply import HttpConditionalResponse, run_daily_discover_pipeline

    author = resolve_or_upsert_author(
        display_name="Budgeted Writer",
        primary_domain="budgeted.example",
        feed_url="https://budgeted.example/feed.xml",
    ).author
    upsert_author_articles(
        author,
        [{"title": "Archive Essay", "url": "https://budgeted.example/posts/archive-essay"}],
    )
    bibliography_source = DiscoverySource.objects.get(
        discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
    )
    normal_source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Normal Daily Supply",
        feed_url="https://daily.example/feed.xml",
        site_domain="daily.example",
    )

    fetch_log: list[str] = []

    def fake_fetcher(url: str, etag: str | None, last_modified: str | None, timeout: float):
        fetch_log.append(url)
        return HttpConditionalResponse(
            status_code=200,
            text="""<?xml version="1.0"?><rss version="2.0"><channel>
            <item><title>Daily Essay</title><link>https://daily.example/posts/one</link></item>
            </channel></rss>""",
        )

    class DisabledJev:
        is_configured = False

    ledger = run_daily_discover_pipeline(
        run_date="2026-12-11",
        fetcher=fake_fetcher,
        jev_client=DisabledJev(),
    )

    assert bibliography_source.feed_url not in fetch_log
    assert normal_source.feed_url in fetch_log
    assert ledger.sources_eligible == 1


def test_author_catalog_backfill_migration_links_preexisting_rows():
    import importlib

    from django.apps import apps as django_apps

    from apps.extraction.security import canonicalize_url

    migration = importlib.import_module("apps.discovery.migrations.0013_backfill_author_catalog")
    author = resolve_or_upsert_author(
        display_name="Legacy Writer",
        primary_domain="legacy.example",
        feed_url="https://legacy.example/feed.xml",
    ).author
    curated_source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Legacy Curated Feed",
        feed_url="https://legacy.example/feed.xml",
        site_domain="legacy.example",
    )
    _, legacy_hash = canonicalize_url("https://legacy.example/posts/preexisting")
    row = AuthorArticle.objects.create(
        author=author,
        canonical_url="https://legacy.example/posts/preexisting",
        url_hash=legacy_hash,
        title="Preexisting Archive Essay",
        source_domain="legacy.example",
        summary="Already approved author bibliography metadata.",
    )
    stale_url = "https://legacy.example/posts/stale-unicode-author"
    _, stale_hash = canonicalize_url(stale_url)
    stale_article = CanonicalArticle.objects.create(
        url_hash=stale_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        canonical_url=stale_url,
        source_domain="legacy.example",
        title="Stale Unicode Author Essay",
        authors=["王芳"],
        detected_language="und",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    stale_item = CatalogItem.objects.create(
        article=stale_article,
        source=curated_source,
        canonical_url=stale_url,
        url_hash=stale_hash,
        title="Stale Unicode Author Essay",
        authors=[{"name": "王芳", "slug": "unknown"}],
        source_name="Legacy Curated Feed",
        source_domain="legacy.example",
        detected_language="und",
    )

    migration.backfill_author_catalog(django_apps, None)

    stale_item.refresh_from_db()
    assert stale_item.authors == [{"name": "王芳", "slug": "王芳"}]
    row.refresh_from_db()
    assert row.catalog_item is not None
    assert row.canonical_article is not None
    assert row.catalog_item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert row.catalog_item.source is not None
    assert row.catalog_item.source.id != curated_source.id
    assert row.catalog_item.source.feed_url.startswith("urn:readerpod:author-bibliography:")
    assert row.catalog_item.source.discovery_method == AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
    assert ArticleDiscoveryEvidence.objects.filter(
        catalog_item=row.catalog_item,
        daily_run_date="author_backfill",
        evidence_url="https://legacy.example/feed.xml",
    ).exists()


def test_author_catalog_backfill_migration_merges_coauthors_in_batches():
    import importlib

    from django.apps import apps as django_apps

    from apps.extraction.security import canonicalize_url

    migration = importlib.import_module("apps.discovery.migrations.0013_backfill_author_catalog")
    assert migration.Migration.atomic is False
    first = resolve_or_upsert_author(
        display_name="First Writer",
        primary_domain="first.example",
        feed_url="https://first.example/feed.xml",
    ).author
    second = resolve_or_upsert_author(
        display_name="Second Writer",
        primary_domain="second.example",
        feed_url="https://second.example/feed.xml",
    ).author
    url = "https://shared.example/posts/coauthored"
    _, url_hash = canonicalize_url(url)
    first_row = AuthorArticle.objects.create(
        author=first,
        canonical_url=url,
        url_hash=url_hash,
        title="Coauthored Essay",
        source_domain="shared.example",
    )
    second_row = AuthorArticle.objects.create(
        author=second,
        canonical_url=url,
        url_hash=url_hash,
        title="Coauthored Essay",
        source_domain="shared.example",
    )

    migration.backfill_author_catalog(django_apps, None)

    first_row.refresh_from_db()
    second_row.refresh_from_db()
    assert first_row.catalog_item_id == second_row.catalog_item_id
    assert first_row.canonical_article_id == second_row.canonical_article_id
    first_row.catalog_item.refresh_from_db()
    first_row.canonical_article.refresh_from_db()
    assert sorted(first_row.catalog_item.authors, key=lambda entry: entry["name"]) == [
        {"name": "First Writer", "slug": "first-writer"},
        {"name": "Second Writer", "slug": "second-writer"},
    ]
    assert sorted(first_row.canonical_article.authors) == ["First Writer", "Second Writer"]
    evidence_sources = list(
        ArticleDiscoveryEvidence.objects.filter(catalog_item=first_row.catalog_item).values_list(
            "evidence_url", flat=True
        )
    )
    assert sorted(evidence_sources) == [
        "https://first.example/feed.xml",
        "https://second.example/feed.xml",
    ]


def test_author_catalog_straggler_migration_restores_interrupted_provenance():
    import importlib

    from django.apps import apps as django_apps

    from apps.extraction.security import canonicalize_url

    migration_0013 = importlib.import_module("apps.discovery.migrations.0013_backfill_author_catalog")
    migration_0015 = importlib.import_module(
        "apps.discovery.migrations.0015_reconcile_author_catalog_provenance"
    )
    author = resolve_or_upsert_author(
        display_name="Interrupted Writer",
        primary_domain="interrupted.example",
        feed_url="https://interrupted.example/feed.xml",
    ).author
    url = "https://interrupted.example/posts/linked-before-evidence"
    _, url_hash = canonicalize_url(url)
    row = AuthorArticle.objects.create(
        author=author,
        canonical_url=url,
        url_hash=url_hash,
        title="Linked Before Evidence",
        source_domain="interrupted.example",
    )

    migration_0013.backfill_author_catalog(django_apps, None)
    row.refresh_from_db()
    ArticleDiscoveryEvidence.objects.filter(catalog_item=row.catalog_item).delete()

    migration_0015.reconcile_author_catalog_provenance(django_apps, None)

    assert ArticleDiscoveryEvidence.objects.filter(
        catalog_item=row.catalog_item,
        daily_run_date="author_backfill",
        evidence_url="https://interrupted.example/feed.xml",
    ).exists()


# ---------------------------------------------------------------------------
# 2. Author Registry SSOT Priority & Strict Cross-Author Isolation
# ---------------------------------------------------------------------------


def test_strict_cross_author_isolation_on_multi_author_domain():
    resolve_or_upsert_publisher(
        domain="civic-daily.example",
        display_name="Civic Daily",
        is_multi_author=True,
    )

    hannah = resolve_or_upsert_author(
        display_name="Hannah Wohl",
        primary_domain="civic-daily.example",
        profile_url="https://civic-daily.example/profile/hannah-wohl",
        profile_slug="hannah-wohl",
        avatar_source_url="https://cdn.civic-daily.example/hannah.jpg",
        avatar_source="json_ld_author_image",
        bio="Sociologist and author.",
        enrichment_layer="rsshub",
        enrichment_status="ready",
        last_enriched_at=timezone.now(),
    ).author
    upsert_author_articles(
        hannah,
        [
            {"title": "Hannah Essay 1", "url": "https://civic-daily.example/2026/hannah-1"},
            {"title": "Hannah Essay 2", "url": "https://civic-daily.example/2026/hannah-2"},
        ],
    )

    # CRITICAL: Querying Oliver Bullough on the SAME domain MUST NEVER return Hannah Wohl!
    assert (
        lookup_author_profile(author_name="Oliver Bullough", domain="civic-daily.example") is None
    )
    assert (
        get_author_registry_payload(("Oliver Bullough", "civic-daily.example")) is None
    )

    # CRITICAL: Bare-domain lookup on a multi-author site MUST return None!
    assert lookup_author_profile(domain="civic-daily.example") is None
    assert is_domain_multi_author("civic-daily.example") is True

    # Now add Oliver Bullough cleanly on the same domain
    oliver = resolve_or_upsert_author(
        display_name="Oliver Bullough",
        primary_domain="civic-daily.example",
        profile_url="https://civic-daily.example/profile/oliver-bullough",
        profile_slug="oliver-bullough",
        avatar_source_url="https://cdn.civic-daily.example/oliver.jpg",
        avatar_source="json_ld_author_image",
        bio="Investigative journalist.",
        enrichment_layer="rsshub",
        enrichment_status="ready",
        last_enriched_at=timezone.now(),
    ).author
    upsert_author_articles(
        oliver,
        [
            {"title": "Oliver Investigation 1", "url": "https://civic-daily.example/2026/oliver-1"},
            {"title": "Oliver Investigation 2", "url": "https://civic-daily.example/2026/oliver-2"},
            {"title": "Oliver Investigation 3", "url": "https://civic-daily.example/2026/oliver-3"},
        ],
    )

    assert oliver.id != hannah.id
    hannah_payload = get_author_registry_payload(("Hannah Wohl", "civic-daily.example"))
    oliver_payload = get_author_registry_payload(("Oliver Bullough", "civic-daily.example"))
    assert hannah_payload is not None and oliver_payload is not None

    assert set(hannah_payload.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert set(oliver_payload.keys()) == REQUIRED_AUTHOR_WIRE_KEYS

    assert hannah_payload["author_id"] == str(hannah.id)
    assert oliver_payload["author_id"] == str(oliver.id)
    assert hannah_payload["is_personal_site"] is False
    assert oliver_payload["is_personal_site"] is False
    assert hannah_payload["avatar_url"] == "https://cdn.civic-daily.example/hannah.jpg"
    assert oliver_payload["avatar_url"] == "https://cdn.civic-daily.example/oliver.jpg"
    assert {a["title"] for a in hannah_payload["articles"]} == {"Hannah Essay 1", "Hannah Essay 2"}
    assert {a["title"] for a in oliver_payload["articles"]} == {
        "Oliver Investigation 1",
        "Oliver Investigation 2",
        "Oliver Investigation 3",
    }
    assert hannah_payload["article_count"] == 2
    assert oliver_payload["article_count"] == 3


def test_lookup_priority_and_personal_site_stale_while_revalidate():
    stale_ts = timezone.now() - timedelta(hours=30)
    res = resolve_or_upsert_author(
        display_name="Ada Lovelace",
        primary_domain="adalovelace.example",
        personal_website="https://adalovelace.example/",
        profile_url="https://adalovelace.example/author/ada",
        profile_slug="ada",
        same_as_urls=["https://github.com/adalovelace"],
        avatar_source_url="https://adalovelace.example/portrait.jpg",
        avatar_source="json_ld_author_image",
        enrichment_layer="native_rss",
        enrichment_status="ready",
        last_enriched_at=stale_ts,
    )
    author = res.author

    # (a) author_id UUID lookup
    assert lookup_author_profile(author_id=author.id) == author
    # (b) AuthorIdentity lookup by profile_url and by profile_slug
    assert (
        lookup_author_profile(
            domain="adalovelace.example",
            profile_url="https://www.adalovelace.example/author/ada/",
        )
        == author
    )
    assert lookup_author_profile(domain="adalovelace.example", profile_slug="ada") == author
    # (c) same_as_urls overlap lookup
    assert (
        lookup_author_profile(same_as_urls=["https://www.github.com/adalovelace/"]) == author
    )
    # (d) exact (normalized_name, primary_domain)
    assert lookup_author_profile(author_name="  Ada  Lovelace ", domain="adalovelace.example") == author

    # Personal site bare-domain lookup succeeds when author_name is empty
    assert lookup_author_profile(domain="adalovelace.example") == author
    # Mismatched author_name on personal site MUST STILL fail closed!
    assert lookup_author_profile(author_name="Charles Babbage", domain="adalovelace.example") is None

    # Stale payload (>=24h) sets stale_while_revalidate=True
    payload = get_author_registry_payload(author.id)
    assert payload is not None
    assert payload["is_personal_site"] is True
    assert payload["stale_while_revalidate"] is True


def test_untrusted_same_as_target_does_not_overwrite_same_named_profile():
    victim = resolve_or_upsert_author(
        display_name="Scott Alexander",
        primary_domain="astralcodexten.com",
        personal_website="https://www.astralcodexten.com/",
    ).author

    result = resolve_or_upsert_author(
        display_name="Scott Alexander",
        primary_domain="slatestarcodex.com",
        personal_website="https://slatestarcodex.com/",
        same_as_urls=["https://slatestarcodex.com/", "https://www.astralcodexten.com/"],
    )

    authors = list(AuthorProfile.objects.filter(normalized_name="scott alexander"))
    assert len(authors) == 2
    assert result.author.id != victim.id
    victim.refresh_from_db()
    assert victim.primary_domain == "astralcodexten.com"
    assert "https://slatestarcodex.com" not in victim.same_as_urls


def test_signal_driven_multi_author_cardinality_flip():
    """Adding a second distinct author to a domain flips is_domain_multi_author without any domain list."""
    resolve_or_upsert_publisher(
        domain="signal-mag.example",
        display_name="Signal Mag",
        is_multi_author=False,
    )
    resolve_or_upsert_author(display_name="Writer One", primary_domain="signal-mag.example")
    assert is_domain_multi_author("signal-mag.example") is False

    resolve_or_upsert_author(display_name="Writer Two", primary_domain="signal-mag.example")
    assert is_domain_multi_author("signal-mag.example") is True
    assert PublisherProfile.objects.get(domain="signal-mag.example").is_multi_author is True
    assert lookup_author_profile(domain="signal-mag.example") is None


# ---------------------------------------------------------------------------
# 3. Two-Layer Enrichment Engine: Layer 1 (RSSHub/Native RSS) -> Layer 2 (Firecrawl Cloud)
# ---------------------------------------------------------------------------


def test_layer1_rsshub_radar_enrichment_skips_firecrawl_when_sufficient():
    radar_rules = {
        "open-press.example": {
            "_name": "Open Press",
            ".": [
                {
                    "title": "Author Feed",
                    "source": ["/profile/:slug"],
                    "target": "/openpress/author/:slug",
                }
            ],
        }
    }
    assert (
        match_rsshub_radar_route(
            radar_rules,
            target_url="https://open-press.example/profile/maya-lin",
            domain="open-press.example",
        )
        == "/openpress/author/maya-lin"
    )

    rsshub_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>Maya Lin - Open Press</title>
        <description>Architecture and civic design essays by Maya Lin.</description>
        <image><url>https://cdn.open-press.example/avatars/maya-lin.jpg</url></image>
        <item>
          <title>Civic Memory in Stone</title>
          <link>https://open-press.example/articles/civic-memory</link>
          <author>Maya Lin</author>
          <description>How public monuments shape collective memory.</description>
          <pubDate>Tue, 01 Dec 2026 10:00:00 GMT</pubDate>
        </item>
        <item>
          <title>Light and Concrete</title>
          <link>https://open-press.example/articles/light-concrete</link>
          <author>Maya Lin</author>
          <description>Designing quiet urban spaces.</description>
          <pubDate>Mon, 23 Nov 2026 10:00:00 GMT</pubDate>
        </item>
        <item>
          <title>Waterlines of Tomorrow</title>
          <link>https://open-press.example/articles/waterlines</link>
          <author>Maya Lin</author>
          <description>Coastal resilience architecture.</description>
          <pubDate>Thu, 12 Nov 2026 10:00:00 GMT</pubDate>
        </item>
        <item>
          <title>Forests and Civic Parks</title>
          <link>https://open-press.example/articles/civic-parks</link>
          <author>Maya Lin</author>
          <description>Rewilding metropolitan squares.</description>
          <pubDate>Tue, 03 Nov 2026 10:00:00 GMT</pubDate>
        </item>
        <item>
          <title>Timber Bridges and Public Commons</title>
          <link>https://open-press.example/articles/timber-bridges</link>
          <author>Maya Lin</author>
          <description>Low-carbon civic infrastructure at scale.</description>
          <pubDate>Mon, 26 Oct 2026 10:00:00 GMT</pubDate>
        </item>
      </channel>
    </rss>
    """

    firecrawl_called = False

    def handler(request: httpx.Request) -> httpx.Response:
        nonlocal firecrawl_called
        url_str = str(request.url)
        if "api.firecrawl.dev" in url_str:
            firecrawl_called = True
            return httpx.Response(500)
        if url_str == "https://rsshub.example/api/radar/rules":
            return httpx.Response(200, json=radar_rules)
        if url_str == "https://rsshub.example/openpress/author/maya-lin":
            return httpx.Response(200, text=rsshub_xml, headers={"Content-Type": "application/rss+xml"})
        if url_str == "https://open-press.example/profile/maya-lin":
            return httpx.Response(
                200,
                text="<html><head><title>Maya Lin</title></head><body><h1>Maya Lin</h1></body></html>",
                headers={"Content-Type": "text/html"},
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc_client = FirecrawlCloudAuthorClient(api_key="fc-should-not-run", http_client=mock_client)

    job, payload = enrich_author(
        author_name="Maya Lin",
        domain="open-press.example",
        profile_url="https://open-press.example/profile/maya-lin",
        rsshub_base_url="https://rsshub.example",
        http_client=mock_client,
        firecrawl_client=fc_client,
    )

    assert firecrawl_called is False
    assert job.status == AuthorEnrichmentJob.Status.COMPLETED
    assert job.layer_used == "rsshub"
    assert job.firecrawl_endpoints_used == []
    assert job.articles_discovered == 5
    assert payload is not None
    assert set(payload.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert payload["avatar_url"] == "https://cdn.open-press.example/avatars/maya-lin.jpg"
    assert payload["article_count"] == 5
    assert len(payload["articles"]) == 5
    assert payload["enrichment_layer"] == "rsshub"
    assert payload["enrichment_status"] == "ready"

    ident = AuthorIdentity.objects.get(author_id=payload["author_id"], domain="open-press.example")
    assert ident.rsshub_route == "/openpress/author/maya-lin"
    assert ident.profile_slug == "maya-lin"


def test_layer1_native_rss_personal_blog_and_multi_author_feed_filtering():
    personal_html = """<!doctype html>
    <html>
      <head>
        <title>Simon Willison</title>
        <link rel="alternate" type="application/atom+xml" href="/atom/everything/" />
        <link rel="me" href="https://github.com/simonw" />
        <script type="application/ld+json">
          {
            "@context": "https://schema.org",
            "@type": "Person",
            "name": "Simon Willison",
            "description": "Creator of Datasette and SQLite tooling.",
            "image": "https://simon-blog.example/portrait.jpg",
            "sameAs": ["https://mastodon.social/@simon"]
          }
        </script>
      </head>
      <body><h1>Simon Willison</h1></body>
    </html>
    """
    personal_atom = """<?xml version="1.0" encoding="utf-8"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Simon Willison's Weblog</title>
      <entry>
        <title>SQLite Datasette Patterns</title>
        <link href="https://simon-blog.example/2026/sqlite-patterns"/>
        <summary>Building fast local-first read indexes.</summary>
        <updated>2026-12-01T08:00:00Z</updated>
      </entry>
      <entry>
        <title>Structured Extraction Without Fragile Scrapers</title>
        <link href="https://simon-blog.example/2026/structured-extraction"/>
        <summary>Why open feeds beat brittle selectors.</summary>
        <updated>2026-11-28T08:00:00Z</updated>
      </entry>
      <entry>
        <title>Evaluating Small Decision Models</title>
        <link href="https://simon-blog.example/2026/small-decision-models"/>
        <summary>Calibrated probabilities in production.</summary>
        <updated>2026-11-20T08:00:00Z</updated>
      </entry>
    </feed>
    """

    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        if url_str == "https://simon-blog.example/":
            return httpx.Response(200, text=personal_html, headers={"Content-Type": "text/html"})
        if url_str == "https://simon-blog.example/atom/everything/":
            return httpx.Response(200, text=personal_atom, headers={"Content-Type": "application/atom+xml"})
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    job, payload = enrich_author(
        author_name="Simon Willison",
        domain="simon-blog.example",
        rsshub_base_url="",
        http_client=mock_client,
        firecrawl_client=FirecrawlCloudAuthorClient(api_key="", http_client=mock_client),
    )

    assert job.status == AuthorEnrichmentJob.Status.COMPLETED
    assert job.layer_used == "native_rss"
    assert job.articles_discovered == 3
    assert payload is not None
    assert payload["is_personal_site"] is True
    assert payload["avatar_url"] == "https://simon-blog.example/portrait.jpg"
    assert payload["feed_url"] == "https://simon-blog.example/atom/everything/"
    assert "https://github.com/simonw" in payload["same_as"]
    assert "https://mastodon.social/@simon" in payload["same_as"]
    assert len(payload["articles"]) == 3


def test_layer1_redirected_feed_resolves_relative_enclosures_against_final_url():
    personal_html = """<!doctype html>
    <html>
      <head>
        <title>Alice Chen</title>
        <link rel="alternate" type="application/rss+xml" href="/feed.xml" />
        <script type="application/ld+json">
          {"@context":"https://schema.org","@type":"Person","name":"Alice Chen","image":"https://writer.example/portrait.jpg"}
        </script>
      </head>
      <body><h1>Alice Chen</h1></body>
    </html>
    """
    entries = []
    for index in range(1, 4):
        entries.append(
            f"""<item><title>Capitalism Essay {index}</title><link>https://writer.example/2026/01/0{index}/capitalism-essay-{index}</link><pubDate>Thu, 0{index} Jan 2026 00:00:00 GMT</pubDate></item>"""
        )
    entries.append(
        """<item><title>Book Talk: Capitalism. A Global History</title><link>https://writer.example/events/book-talk-capitalism</link><pubDate>Mon, 05 Jan 2026 00:00:00 GMT</pubDate><enclosure url="/audio/book-talk-capitalism" type="audio/mpeg"/></item>"""
    )
    redirected_rss = (
        """<?xml version="1.0" encoding="UTF-8"?><rss version="2.0"><channel><title>Alice Chen</title>"""
        + "".join(entries)
        + """</channel></rss>"""
    )

    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        if url_str == "https://writer.example/":
            return httpx.Response(200, text=personal_html, headers={"Content-Type": "text/html"})
        if url_str == "https://writer.example/feed.xml":
            return httpx.Response(302, headers={"Location": "https://cdn-feeds.writer.example/feed.xml"})
        if url_str == "https://cdn-feeds.writer.example/feed.xml":
            return httpx.Response(200, text=redirected_rss, headers={"Content-Type": "application/rss+xml"})
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    job, payload = enrich_author(
        author_name="Alice Chen",
        domain="writer.example",
        rsshub_base_url="",
        http_client=mock_client,
        firecrawl_client=FirecrawlCloudAuthorClient(api_key="", http_client=mock_client),
    )

    assert job.status == AuthorEnrichmentJob.Status.COMPLETED
    assert payload is not None
    recording = next(a for a in payload["articles"] if a["title"].startswith("Book Talk:"))
    assert recording["content_kind"] == "podcast"
    assert recording["audio_url"] == "https://cdn-feeds.writer.example/audio/book-talk-capitalism"


def test_layer2_firecrawl_cloud_fallback_full_pipeline_and_endpoints():
    """When Layer 1 has no RSS/avatar, Layer 2 Firecrawl Cloud runs Search -> Scrape -> Map -> Batch Scrape -> Crawl -> Monitor."""
    recorded_calls: list[tuple[str, str, dict]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        url_str = str(request.url)
        if url_str.startswith("https://api.firecrawl.dev/v2/"):
            assert request.headers.get("Authorization") == "Bearer fc-live-test-key"
            body = json.loads(request.content.decode("utf-8")) if request.content else {}
            path = url_str.replace("https://api.firecrawl.dev/v2", "")
            recorded_calls.append((request.method, path, body))

            if path == "/search":
                assert body.get("limit", 0) <= 10
                return httpx.Response(
                    200,
                    json={
                        "success": True,
                        "data": [
                            {
                                "url": "https://essay-house.example/writers/nadia-cho",
                                "title": "Nadia Cho — Author Profile",
                            },
                            {
                                "url": "https://essay-house.example/2026/grid-batteries",
                                "title": "Grid Batteries Reach Inflection",
                                "description": "Utility storage economics in 2026.",
                                "published_at": "2026-12-02T12:00:00Z",
                            },
                        ],
                    },
                )
            if path == "/scrape":
                assert "markdown" in body["formats"]
                return httpx.Response(
                    200,
                    json={
                        "success": True,
                        "data": {
                            "markdown": (
                                "# Nadia Cho\n\n"
                                "![Nadia Cho portrait](https://cdn.essay-house.example/portraits/nadia-cho.jpg)\n\n"
                                "Energy and infrastructure correspondent.\n\n"
                                "- [High-Voltage Interconnects](https://essay-house.example/2026/hvdc-lines) — "
                                "Why transmission bottlenecks dominate clean energy.\n"
                                "[X](https://x.com/nadiacho)\n"
                            ),
                            "links": [
                                "https://essay-house.example/2026/hvdc-lines",
                                "https://x.com/nadiacho",
                            ],
                            "metadata": {
                                "title": "Nadia Cho",
                                "description": "Energy and infrastructure correspondent.",
                                "ogImage": "https://cdn.essay-house.example/portraits/nadia-cho.jpg",
                            },
                        },
                    },
                )
            if path == "/map":
                return httpx.Response(
                    200,
                    json={
                        "success": True,
                        "links": [
                            "https://essay-house.example/writers/nadia-cho",
                            "https://essay-house.example/writers/nadia-cho/page/2",
                        ],
                    },
                )
            if path == "/batch/scrape":
                return httpx.Response(200, json={"success": True, "id": "batch-job-1"})
            if path == "/batch/scrape/batch-job-1":
                return httpx.Response(
                    200,
                    json={
                        "status": "completed",
                        "data": [
                            {
                                "markdown": (
                                    "- [Geothermal Deep Drilling](https://essay-house.example/2026/geothermal-deep)\n"
                                    "- [Long-Duration Iron-Air Storage](https://essay-house.example/2026/iron-air-storage)\n"
                                    "- [Subsea HVDC Interconnectors](https://essay-house.example/2026/subsea-hvdc)\n"
                                    "- [Grid Batteries Reach Inflection](https://essay-house.example/2026/grid-batteries)\n"
                                ),
                                "links": [
                                    "https://essay-house.example/2026/geothermal-deep",
                                    "https://essay-house.example/2026/iron-air-storage",
                                    "https://essay-house.example/2026/subsea-hvdc",
                                    "https://essay-house.example/2026/grid-batteries",
                                ],
                            }
                        ],
                    },
                )
            if path == "/crawl":
                return httpx.Response(200, json={"success": True, "id": "crawl-job-1"})
            if path == "/crawl/crawl-job-1":
                return httpx.Response(
                    200,
                    json={
                        "status": "completed",
                        "data": [
                            {
                                "markdown": "- [Deep Crawl Essay](https://essay-house.example/2026/deep-crawl)\n",
                                "links": ["https://essay-house.example/2026/deep-crawl"],
                            }
                        ],
                    },
                )
        # Layer 1 site page has no RSS feed and no avatar
        if url_str.startswith("https://essay-house.example/"):
            return httpx.Response(
                200,
                text="""<html><head><script type="application/ld+json">
                  {"@type": "NewsArticle", "publisher": {"@type": "NewsMediaOrganization", "name": "Essay House"}}
                </script></head><body><h1>Article</h1></body></html>""",
                headers={"Content-Type": "text/html"},
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc_client = FirecrawlCloudAuthorClient(
        api_key="fc-live-test-key",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )

    # Also test Firecrawl Cloud Search + Crawl helpers directly
    img_resp = fc_client.search(
        query='"Nadia Cho"',
        domain="essay-house.example",
        tbs="qdr:y",
        categories=["news"],
        scrape_options={"formats": ["markdown"]},
    )
    assert img_resp is not None
    crawl_pages = fc_client.crawl_archive("https://essay-house.example/writers/nadia-cho")
    assert len(crawl_pages) == 1

    recorded_calls.clear()
    job, payload = enrich_author(
        author_name="Nadia Cho",
        domain="essay-house.example",
        article_url="https://essay-house.example/2026/grid-batteries",
        rsshub_base_url="",
        http_client=mock_client,
        firecrawl_client=fc_client,
    )

    assert job.status == AuthorEnrichmentJob.Status.COMPLETED
    assert job.layer_used == "firecrawl"
    assert job.firecrawl_endpoints_used == [
        "search",
        "scrape",
        "map",
        "batch_scrape",
        "monitor",
    ]
    assert job.articles_discovered == 5
    assert payload is not None
    assert payload["avatar_url"] == "https://cdn.essay-house.example/portraits/nadia-cho.jpg"
    assert payload["bio"] == "Energy and infrastructure correspondent."
    assert payload["article_count"] == 5
    assert all(a["acquisition_layer"] == "firecrawl" for a in payload["articles"])

    monitor_meta = fc_client.build_monitor_hook_metadata(
        target_url="https://essay-house.example/writers/nadia-cho",
        author_name="Nadia Cho",
        domain="essay-house.example",
    )
    assert monitor_meta["endpoint"] == "https://api.firecrawl.dev/v2/scrape"
    assert monitor_meta["formats"][0] == "markdown"
    assert monitor_meta["formats"][1]["type"] == "changeTracking"


def test_layer2_fail_closed_when_firecrawl_key_unset():
    """Unset FIRECRAWL_API_KEY MUST fail closed cleanly with partial status and zero Firecrawl calls."""
    firecrawl_called = False

    def handler(request: httpx.Request) -> httpx.Response:
        nonlocal firecrawl_called
        if "firecrawl" in str(request.url):
            firecrawl_called = True
        return httpx.Response(
            200,
            text="<html><head><title>Minimal Page</title></head><body><p>No feed here.</p></body></html>",
            headers={"Content-Type": "text/html"},
        )

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))
    fc_client = FirecrawlCloudAuthorClient(
        api_key="",
        cf_aig_token="",
        cf_aig_firecrawl_provider="",
        http_client=mock_client,
    )
    assert fc_client.is_configured is False
    assert fc_client.routing_mode == "unconfigured"

    job, payload = enrich_author(
        author_name="Quiet Writer",
        domain="quiet-writer.example",
        rsshub_base_url="",
        http_client=mock_client,
        firecrawl_client=fc_client,
    )

    assert firecrawl_called is False
    assert job.status == AuthorEnrichmentJob.Status.PARTIAL
    assert job.firecrawl_endpoints_used == []
    assert "not configured" in job.error_message.lower()
    assert payload is not None
    assert payload["enrichment_status"] == "partial"


def test_layer2_firecrawl_cloudflare_ai_gateway_byok_primary_and_direct_fallback(monkeypatch):
    """Verify CF AI Gateway custom-firecrawl BYOK primary (no Authorization header) + direct fallback."""
    from django.conf import settings as django_settings

    assert hasattr(django_settings, "CF_AIG_FIRECRAWL_PROVIDER")

    seen_requests: list[tuple[str, dict[str, str]]] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen_requests.append((str(request.url), {k.lower(): v for k, v in request.headers.items()}))
        if str(request.url).endswith("/v2/search"):
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": [
                        {
                            "url": "https://byok-journal.example/2026/article-1",
                            "title": "BYOK Gateway Routing",
                        }
                    ],
                },
            )
        if str(request.url).endswith("/v2/scrape"):
            return httpx.Response(
                200,
                json={
                    "success": True,
                    "data": {
                        "markdown": "# Kai Chen\n\nSystems writer.\n",
                        "links": [],
                        "metadata": {
                            "title": "Kai Chen",
                            "description": "Systems writer.",
                            "ogImage": "https://byok-journal.example/kai.jpg",
                        },
                    },
                },
            )
        return httpx.Response(404)

    mock_client = httpx.Client(transport=httpx.MockTransport(handler))

    # 1. BYOK takes priority over direct FIRECRAWL_API_KEY when CF_AIG_TOKEN + CF_AIG_FIRECRAWL_PROVIDER set
    monkeypatch.setenv("CF_AIG_TOKEN", "aig-secret-token")
    monkeypatch.setenv("CF_AIG_FIRECRAWL_PROVIDER", "custom-firecrawl")
    monkeypatch.setenv("CF_AI_GATEWAY_ACCOUNT_ID", "d8f6630c7869111a5139bc5ed4d24ace")
    monkeypatch.setenv("CF_AI_GATEWAY_ID", "readerpod-ai-gateway")
    monkeypatch.setenv("CF_AIG_BYOK_ALIAS", "default")
    monkeypatch.setenv("FIRECRAWL_API_KEY", "fc-direct-should-not-be-used")

    byok_client = FirecrawlCloudAuthorClient(http_client=mock_client)
    assert byok_client.is_configured is True
    assert byok_client.routing_mode == "cf_ai_gateway_byok"
    assert (
        byok_client.base_url
        == "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2"
    )

    search_res = byok_client.search(query='"Kai Chen"', domain="byok-journal.example")
    assert search_res is not None
    scrape_res = byok_client.scrape_author("https://byok-journal.example/authors/kai-chen", author_name="Kai Chen")
    assert scrape_res is not None

    assert len(seen_requests) == 2
    search_url, search_headers = seen_requests[0]
    scrape_url, scrape_headers = seen_requests[1]
    assert (
        search_url
        == "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2/search"
    )
    assert (
        scrape_url
        == "https://gateway.ai.cloudflare.com/v1/d8f6630c7869111a5139bc5ed4d24ace/readerpod-ai-gateway/custom-firecrawl/v2/scrape"
    )
    for hdrs in (search_headers, scrape_headers):
        assert hdrs.get("cf-aig-authorization") == "Bearer aig-secret-token"
        assert hdrs.get("cf-aig-byok-alias") == "default"
        # CRITICAL: MUST OMIT Authorization header so Cloudflare AI Gateway injects BYOK key!
        assert "authorization" not in hdrs

    # 2. Direct FIRECRAWL_API_KEY fallback when CF_AIG_FIRECRAWL_PROVIDER is unset
    seen_requests.clear()
    monkeypatch.delenv("CF_AIG_FIRECRAWL_PROVIDER", raising=False)
    monkeypatch.setenv("FIRECRAWL_API_KEY", "fc-direct-fallback-key")

    direct_client = FirecrawlCloudAuthorClient(http_client=mock_client)
    assert direct_client.is_configured is True
    assert direct_client.routing_mode == "direct_cloud"
    assert direct_client.base_url == "https://api.firecrawl.dev/v2"

    fallback_res = direct_client.search(query='"Kai Chen"', domain="byok-journal.example")
    assert fallback_res is not None
    assert len(seen_requests) == 1
    direct_url, direct_headers = seen_requests[0]
    assert direct_url == "https://api.firecrawl.dev/v2/search"
    assert direct_headers.get("authorization") == "Bearer fc-direct-fallback-key"
    assert "cf-aig-authorization" not in direct_headers

    # 3. Fail-closed when both BYOK and direct FIRECRAWL_API_KEY are unset
    seen_requests.clear()
    monkeypatch.delenv("CF_AIG_TOKEN", raising=False)
    monkeypatch.delenv("FIRECRAWL_API_KEY", raising=False)
    unconfigured_client = FirecrawlCloudAuthorClient(http_client=mock_client)
    assert unconfigured_client.is_configured is False
    assert unconfigured_client.routing_mode == "unconfigured"
    assert unconfigured_client.search(query='"Kai Chen"', domain="byok-journal.example") is None
    assert seen_requests == []


def test_architectural_guards_zero_firecrawl_local_zero_exa_zero_domain_whitelists():
    # Hard runtime guard against Firecrawl Local
    with pytest.raises(ValueError, match="Firecrawl Local prohibited"):
        FirecrawlCloudAuthorClient(api_key="fc-test", base_url="http://localhost:3002/v1")

    with pytest.raises(ValueError, match="Firecrawl Local prohibited"):
        FirecrawlCloudAuthorClient(api_key="fc-test", base_url="https://firecrawl.internal/v1")

    # Static source guard (AGENTS.md D9 + ADR 0020): zero Exa, zero hardcoded newspaper lists
    discovery_dir = Path(__file__).resolve().parent.parent
    for filename in ("author_enrichment.py", "registry.py", "author_api.py"):
        src = (discovery_dir / filename).read_text(encoding="utf-8").lower()
        assert "api.exa.ai" not in src
        assert "exa_api_key" not in src
        assert "firecrawl_local_url" not in src
        for forbidden_domain in (
            "theguardian.com",
            "nytimes.com",
            "newyorker.com",
            "theatlantic.com",
            "washingtonpost.com",
            "wsj.com",
        ):
            assert forbidden_domain not in src, f"Hardcoded publication domain '{forbidden_domain}' found in {filename}"


# ---------------------------------------------------------------------------
# 4. Django Ninja /v1/authors/* API Endpoints
# ---------------------------------------------------------------------------


def test_authors_api_upsert_resolve_get_by_id_and_auth_guards(author_api_client):
    deterministic_id = uuid.uuid4()

    # 1. POST /authors/upsert fails closed without auth or with wrong worker secret
    unauth = author_api_client.post(
        "/authors/upsert",
        json={"display_name": "Hannah Wohl", "domain": "news-hub.example"},
    )
    assert unauth.status_code == 401

    wrong_secret = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "wrong-secret"},
        json={"display_name": "Hannah Wohl", "domain": "news-hub.example"},
    )
    assert wrong_secret.status_code == 401

    # 2. Valid X-Worker-Secret upserts Hannah Wohl with deterministic author_id + articles
    upsert_resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(deterministic_id),
            "display_name": "Hannah Wohl",
            "domain": "news-hub.example",
            "is_personal_site": False,
            "is_multi_author": True,
            "profile_url": "https://news-hub.example/profile/hannah-wohl",
            "profile_slug": "hannah-wohl",
            "bio": "Cultural sociologist.",
            "avatar_url": "https://cdn.readerpod.app/v1/authors/avatar/hannah.webp",
            "avatar_source": "json_ld_author_image",
            "avatar_license": "first_party",
            "feed_url": "https://news-hub.example/profile/hannah-wohl/rss",
            "same_as": [
                "https://www.wikidata.org/wiki/Q123456",
                "https://en.wikipedia.org/wiki/Hannah_Wohl",
                "https://x.com/hannahwohl",
                "https://hannahwohl.example/",
            ],
            "source_feeds": [
                {
                    "source_url": "https://x.com/hannahwohl",
                    "feed_url": "https://rsshub.test/twitter/user/hannahwohl",
                    "rsshub_route": "/twitter/user/hannahwohl",
                    "rsshub_route_source_url": "https://x.com/hannahwohl",
                },
                {
                    "source_url": "https://substack.com/@hannahwohl",
                    "feed_url": "https://hannahwohl.substack.com/feed",
                },
            ],
            "enrichment_layer": "rsshub",
            "enrichment_status": "ready",
            "articles": [
                {
                    "title": "Creative Vision in Art Worlds",
                    "url": "https://news-hub.example/2026/creative-vision",
                    "summary": "How critics shape aesthetic consensus.",
                    "published_at": "2026-12-01T12:00:00Z",
                }
            ],
        },
    )
    assert upsert_resp.status_code == 200
    upserted = upsert_resp.json()
    assert set(upserted.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert upserted["author_id"] == str(deterministic_id)
    assert upserted["is_personal_site"] is False
    assert upserted["article_count"] == 1
    assert upserted["articles"][0]["title"] == "Creative Vision in Art Worlds"
    x_identity = AuthorIdentity.objects.get(author_id=deterministic_id, domain="x.com", platform="x")
    assert x_identity.profile_url == "https://x.com/hannahwohl"
    assert x_identity.profile_slug == "hannahwohl"
    assert AuthorIdentity.objects.filter(author_id=deterministic_id, domain="wikidata.org", platform="wikidata").exists()
    assert AuthorIdentity.objects.filter(author_id=deterministic_id, domain="en.wikipedia.org", platform="wikipedia").exists()
    assert AuthorIdentity.objects.filter(author_id=deterministic_id, domain="hannahwohl.example", platform="web").exists()
    assert x_identity.feed_url == "https://rsshub.test/twitter/user/hannahwohl"
    assert x_identity.rsshub_route == "/twitter/user/hannahwohl"
    substack_identity = AuthorIdentity.objects.get(author_id=deterministic_id, domain="substack.com", platform="substack")
    assert substack_identity.profile_url == "https://substack.com/@hannahwohl"
    assert substack_identity.feed_url == "https://hannahwohl.substack.com/feed"

    # 3. GET /authors/{author_id} (O(1) Registry read, anonymous allowed)
    by_id_resp = author_api_client.get(f"/authors/{deterministic_id}")
    assert by_id_resp.status_code == 200
    assert by_id_resp.json()["author_id"] == str(deterministic_id)
    assert by_id_resp.json()["display_name"] == "Hannah Wohl"

    missing_id_resp = author_api_client.get(f"/authors/{uuid.uuid4()}")
    assert missing_id_resp.status_code == 404

    # 4. GET /authors/resolve works with empty optional query params & strict isolation
    hannah_resolve = author_api_client.get(
        "/authors/resolve?domain=news-hub.example&author=Hannah+Wohl&author_id=&url=&refresh="
    )
    assert hannah_resolve.status_code == 200
    hannah_data = hannah_resolve.json()
    assert set(hannah_data.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert hannah_data["author_id"] == str(deterministic_id)
    assert hannah_data["avatar_url"] == "https://cdn.readerpod.app/v1/authors/avatar/hannah.webp"

    # CRITICAL: Oliver Bullough on the SAME domain MUST NOT get Hannah Wohl's profile or articles!
    oliver_resolve = author_api_client.get(
        "/authors/resolve?domain=news-hub.example&author=Oliver+Bullough&author_id=&url=&refresh="
    )
    assert oliver_resolve.status_code == 200
    oliver_data = oliver_resolve.json()
    assert set(oliver_data.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert oliver_data["author_id"] is None
    assert oliver_data["display_name"] == "Oliver Bullough"
    assert oliver_data["avatar_url"] is None
    assert oliver_data["articles"] == []
    assert oliver_data["article_count"] == 0

    # Validation errors on missing identifiers or bad UUID
    assert author_api_client.get("/authors/resolve").status_code == 400
    assert author_api_client.get("/authors/resolve?author_id=not-a-uuid").status_code == 400


def test_authors_api_worker_snapshot_reconciles_stale_articles_and_identities(author_api_client):
    author_id = uuid.uuid4()
    base_payload = {
        "author_id": str(author_id),
        "display_name": "Sven Beckert",
        "domain": "theatlantic.com",
        "is_personal_site": False,
        "is_multi_author": True,
        "profile_url": "https://www.theatlantic.com/author/sven-beckert/",
        "profile_slug": "sven-beckert",
        "feed_url": "https://rsshub.test/twitter/user/Sven_Beckert",
        "same_as": [
            "https://www.wikidata.org/wiki/Q7651945",
            "https://x.com/Sven_Beckert",
            "https://substack.com/@wrong-author",
        ],
        "enrichment_layer": "edge_sync",
        "enrichment_status": "ready",
        "articles": [
            {
                "title": "Wrong Author Noise",
                "url": "https://reason.example/wrong-author",
                "acquisition_layer": "edge_sync",
            },
            {
                "title": "Empire of Cotton",
                "url": "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/",
                "acquisition_layer": "edge_sync",
            },
        ],
    }
    dirty = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=base_payload,
    )
    assert dirty.status_code == 200
    assert dirty.json()["article_count"] == 2
    assert AuthorArticle.objects.filter(author_id=author_id, title="Wrong Author Noise").exists()
    assert AuthorIdentity.objects.filter(author_id=author_id, profile_url="https://substack.com/@wrong-author").exists()
    assert AuthorProfile.objects.get(id=author_id).feed_url == "https://rsshub.test/twitter/user/Sven_Beckert"

    cleaned_payload = dict(base_payload)
    cleaned_payload.update(
        {
            "feed_url": "https://www.theatlantic.com/author/sven-beckert/rss.xml",
            "same_as": [
                "https://www.wikidata.org/wiki/Q7651945",
                "https://x.com/Sven_Beckert",
            ],
            "articles": [
                {
                    "title": "Empire of Cotton",
                    "url": "https://www.theatlantic.com/business/archive/2014/12/empire-of-cotton/383660/",
                    "acquisition_layer": "edge_sync",
                }
            ],
        }
    )
    cleaned = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=cleaned_payload,
    )
    assert cleaned.status_code == 200
    data = cleaned.json()
    assert data["article_count"] == 1
    assert [article["title"] for article in data["articles"]] == ["Empire of Cotton"]
    assert not AuthorArticle.objects.filter(author_id=author_id, title="Wrong Author Noise").exists()
    assert not AuthorIdentity.objects.filter(author_id=author_id, profile_url="https://substack.com/@wrong-author").exists()

    author = AuthorProfile.objects.get(id=author_id)
    assert author.feed_url == "https://www.theatlantic.com/author/sven-beckert/rss.xml"
    assert author.same_as_urls == [
        "https://www.wikidata.org/wiki/Q7651945",
        "https://x.com/Sven_Beckert",
    ]
    atlantic_identity = AuthorIdentity.objects.get(
        author_id=author_id,
        profile_url="https://theatlantic.com/author/sven-beckert",
    )
    assert atlantic_identity.feed_url == "https://www.theatlantic.com/author/sven-beckert/rss.xml"

    no_feed_payload = dict(cleaned_payload)
    no_feed_payload.update({"feed_url": "", "articles": []})
    emptied = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=no_feed_payload,
    )
    assert emptied.status_code == 200
    assert emptied.json()["article_count"] == 0
    atlantic_identity.refresh_from_db()
    assert atlantic_identity.feed_url == ""
    assert not AuthorArticle.objects.filter(author_id=author_id).exists()


def test_authors_api_snapshot_reconcile_heals_stale_bibliography_catalog_items(author_api_client):
    author_id = uuid.uuid4()
    noise_url = "https://slatestarcodex.example/2018/12"
    work_url = "https://slatestarcodex.example/2018/12/real-essay"
    payload = {
        "author_id": str(author_id),
        "display_name": "Scott Archive",
        "domain": "slatestarcodex.example",
        "is_personal_site": True,
        "enrichment_layer": "edge_sync",
        "enrichment_status": "ready",
        "articles": [
            {"title": "December 2018", "url": noise_url, "acquisition_layer": "wordpress_api"},
            {"title": "A Real Essay", "url": work_url, "acquisition_layer": "wordpress_api"},
        ],
    }
    dirty = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=payload,
    )
    assert dirty.status_code == 200
    assert CatalogItem.objects.filter(canonical_url=noise_url).exists()
    noise_article_id = CatalogItem.objects.get(canonical_url=noise_url).article_id
    work_item_id = CatalogItem.objects.get(canonical_url=work_url).pk

    cleaned_payload = dict(payload)
    cleaned_payload["articles"] = [
        {"title": "A Real Essay", "url": work_url, "acquisition_layer": "wordpress_api"},
    ]
    cleaned = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=cleaned_payload,
    )
    assert cleaned.status_code == 200
    assert cleaned.json()["article_count"] == 1

    # Metadata-only catalog rows created solely by the author-bibliography backfill are
    # reproducible projections of the registry snapshot; superseded noise must not survive.
    assert not CatalogItem.objects.filter(canonical_url=noise_url).exists()
    assert not CanonicalArticle.objects.filter(pk=noise_article_id).exists()
    assert CatalogItem.objects.filter(pk=work_item_id).exists()


def test_authors_api_snapshot_reconcile_preserves_corroborated_catalog_items(author_api_client):
    author_id = uuid.uuid4()
    shared_url = "https://shared.example/essay"
    payload = {
        "author_id": str(author_id),
        "display_name": "Casey Writer",
        "domain": "shared.example",
        "is_personal_site": True,
        "enrichment_layer": "edge_sync",
        "enrichment_status": "ready",
        "articles": [
            {"title": "Shared Essay", "url": shared_url, "acquisition_layer": "wordpress_api"},
        ],
    }
    first = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=payload,
    )
    assert first.status_code == 200
    item = CatalogItem.objects.get(canonical_url=shared_url)

    # Corroborate the same canonical row through an independent daily-feed evidence channel.
    feed_source = DiscoverySource.objects.create(
        feed_url="https://shared.example/feed.xml",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        name="Shared Example Feed",
        site_domain="shared.example",
        discovery_method="daily_feed",
    )
    ArticleDiscoveryEvidence.objects.create(
        catalog_item=item,
        source=feed_source,
        daily_run_date=timezone.now().strftime("%Y-%m-%d"),
        evidence_url="https://shared.example/feed.xml",
    )

    emptied_payload = dict(payload)
    emptied_payload["articles"] = []
    emptied = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json=emptied_payload,
    )
    assert emptied.status_code == 200

    # The snapshot owns its bibliography link, but cannot retract the byline
    # of a work independently corroborated by a daily feed.
    item.refresh_from_db()
    assert item.authors == [{"name": "Casey Writer", "slug": "casey-writer"}]
    assert item.article.authors == ["Casey Writer"]
    assert item.discovery_evidence.filter(source=feed_source).exists()
    assert not AuthorArticle.objects.filter(author_id=author_id).exists()


def test_author_identity_conflict_does_not_block_bibliography_sync(author_api_client):
    owner_id = uuid.uuid4()
    owner = AuthorProfile.objects.create(
        id=owner_id,
        display_name="Hannah Wohl",
        normalized_name="hannah wohl",
        primary_domain="news-hub.example",
    )
    upsert_author_identity(
        author=owner,
        domain="x.com",
        profile_url="https://x.com/hannahwohl",
        profile_slug="hannahwohl",
        platform="x",
    )

    incoming_id = uuid.uuid4()
    resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(incoming_id),
            "display_name": "Hannah Wohl",
            "domain": "other-outlet.example",
            "same_as": ["https://x.com/hannahwohl"],
            "articles": [
                {
                    "title": "Independent Essay",
                    "url": "https://other-outlet.example/independent-essay",
                }
            ],
        },
    )

    assert resp.status_code == 200
    data = resp.json()
    assert data["author_id"] == str(incoming_id)
    assert data["article_count"] == 1
    assert data["identity_conflict"] is True
    assert AuthorArticle.objects.filter(author_id=incoming_id, title="Independent Essay").exists()
    assert AuthorIdentity.objects.get(domain="x.com", profile_slug="hannahwohl").author_id == owner_id


def test_authors_api_enrich_endpoint_with_clerk_auth_and_idempotency(author_api_client, monkeypatch):
    # Requires auth
    unauth = author_api_client.post(
        "/authors/enrich",
        json={"author": "Grace Hopper", "domain": "compiler-notes.example"},
    )
    assert unauth.status_code == 401

    def fake_enrich_author(**kwargs):
        author = resolve_or_upsert_author(
            display_name=kwargs["author_name"] or "Grace Hopper",
            primary_domain=kwargs["domain"] or "compiler-notes.example",
            avatar_source_url="https://compiler-notes.example/grace.jpg",
            avatar_source="json_ld_author_image",
            enrichment_layer="native_rss",
            enrichment_status="ready",
            last_enriched_at=timezone.now(),
        ).author
        upsert_author_articles(
            author,
            [
                {"title": "Compiler Design 1", "url": "https://compiler-notes.example/1"},
                {"title": "Compiler Design 2", "url": "https://compiler-notes.example/2"},
                {"title": "Compiler Design 3", "url": "https://compiler-notes.example/3"},
            ],
            acquisition_layer="native_rss",
        )
        job, _ = AuthorEnrichmentJob.objects.get_or_create(
            idempotency_key=kwargs.get("idempotency_key") or "test-idem-grace",
            defaults={
                "author": author,
                "requested_name": author.display_name,
                "requested_domain": author.primary_domain,
                "status": AuthorEnrichmentJob.Status.COMPLETED,
                "layer_used": "native_rss",
                "articles_discovered": 3,
                "completed_at": timezone.now(),
            },
        )
        return job, get_author_registry_payload(author)

    monkeypatch.setattr("apps.discovery.author_api.enrich_author", fake_enrich_author)

    resp = author_api_client.post(
        "/authors/enrich",
        headers={"Authorization": "Bearer tok-alice"},
        json={
            "author": "Grace Hopper",
            "domain": "compiler-notes.example",
            "idempotency_key": "enrich-grace-2026-12-09",
        },
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "completed"
    assert body["layer_used"] == "native_rss"
    assert body["articles_discovered"] == 3
    assert body["idempotency_key"] == "enrich-grace-2026-12-09"
    assert body["author"]["display_name"] == "Grace Hopper"
    assert body["author"]["avatar_url"] == "https://compiler-notes.example/grace.jpg"
    assert set(body["author"].keys()) == REQUIRED_AUTHOR_WIRE_KEYS

    # GET /authors/resolve?refresh=true triggers enrich_author and returns refreshed 19-key schema
    refreshed = author_api_client.get(
        "/authors/resolve?domain=compiler-notes.example&author=Grace+Hopper&refresh=true"
    )
    assert refreshed.status_code == 200
    refreshed_body = refreshed.json()
    assert set(refreshed_body.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert refreshed_body["display_name"] == "Grace Hopper"
    assert refreshed_body["article_count"] == 3


def test_openapi_schema_exposes_author_registry_v2_routes_and_discover_card_fields():
    from readerpod.api import api

    schema = api.get_openapi_schema()
    paths = schema.get("paths") or {}
    for expected_path in (
        "/v1/authors/resolve",
        "/v1/authors/{author_id}",
        "/v1/authors/{author_id}/articles",
        "/v1/authors/upsert",
        "/v1/authors/enrich",
    ):
        assert expected_path in paths, f"Missing OpenAPI route: {expected_path}"

    components = (schema.get("components") or {}).get("schemas") or {}
    author_schema_props = (components.get("AuthorSchema") or {}).get("properties") or {}
    assert "author_id" in author_schema_props
    assert "avatar_url" in author_schema_props

    card_schema_props = (components.get("DiscoverCardSchema") or {}).get("properties") or {}
    assert "primary_author_id" in card_schema_props
    assert "author_avatar_url" in card_schema_props

    reg_schema_props = (components.get("AuthorRegistryResponseSchema") or {}).get("properties") or {}
    assert REQUIRED_AUTHOR_WIRE_KEYS.issubset(set(reg_schema_props.keys()))


def test_author_cold_start_catalog_candidates_worker_only_and_auditable(author_api_client):
    from apps.extraction.security import canonicalize_url

    longreads = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        name="Longreads",
        feed_url="https://longreads.com/feed/",
        site_domain="longreads.com",
    )
    medium = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.MEDIUM_CURATED,
        source_category=DiscoverySource.SourceCategory.MEDIUM,
        name="Medium Technology",
        feed_url="https://medium.com/feed/tag/technology",
        site_domain="medium.com",
    )
    traditional = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.CURATED_LIST,
        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
        name="Traditional Review",
        feed_url="https://traditional.example/feed.xml",
        site_domain="traditional.example",
    )

    def add_item(url, title, author_names, source, content_kind=CatalogItem.ContentKind.ARTICLE):
        canonical_url, url_hash = canonicalize_url(url)
        article = CanonicalArticle.objects.create(
            url_hash=url_hash,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            canonical_url=canonical_url,
            source_domain=url.split("/")[2],
            title=title,
            authors=[],
            detected_language="en",
            access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        )
        return CatalogItem.objects.create(
            article=article,
            source=source,
            canonical_url=canonical_url,
            url_hash=url_hash,
            title=title,
            authors=[{"name": name, "slug": name.lower().replace(" ", "-")} for name in author_names],
            source_name=source.name,
            source_domain=url.split("/")[2],
            detected_language="en",
            published_at=timezone.now() - timedelta(days=2),
            rights_state=CatalogItem.RightsState.METADATA_ONLY,
            content_kind=content_kind,
        )

    essay_one = add_item(
        "https://essays.example/posts/one",
        "Essay One",
        ["Ada Writer"],
        longreads,
    )
    ArticleDiscoveryEvidence.objects.create(
        catalog_item=essay_one,
        source=traditional,
        daily_run_date="2026-12-10",
        source_rank=1,
        evidence_url="https://traditional.example/reviews/essay-one",
    )
    add_item(
        "https://essays.example/posts/two",
        "Essay Two",
        ["Ada Writer"],
        medium,
    )
    add_item(
        "https://essays.example/posts/org",
        "Organization Post",
        ["Longreads"],
        longreads,
    )
    add_item(
        "https://essays.example/posts/podcast",
        "Podcast Appearance",
        ["Ada Writer"],
        longreads,
        content_kind=CatalogItem.ContentKind.PODCAST_EPISODE,
    )

    unauth = author_api_client.get("/authors/cold-start/catalog-candidates")
    assert unauth.status_code == 401

    resp = author_api_client.get(
        "/authors/cold-start/catalog-candidates",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["candidate_count"] == 1
    candidate = body["candidates"][0]
    assert candidate["author_name"] == "Ada Writer"
    assert candidate["primary_domain"] == "essays.example"
    assert candidate["seed_key"] == "catalog:essays.example:ada-writer"
    assert candidate["distinct_article_count"] == 2
    assert candidate["independent_source_count"] == 3
    assert sorted(candidate["categories"]) == ["independent_blog", "medium", "traditional_media"]
    assert len(candidate["evidence"]) == 2
    assert {row["title"] for row in candidate["evidence"]} == {"Essay One", "Essay Two"}
    assert all(row["canonical_url"].startswith("https://essays.example/") for row in candidate["evidence"])
    assert {row["source_feed_url"] for row in candidate["evidence"]} == {
        "https://longreads.com/feed/",
        "https://medium.com/feed/tag/technology",
    }
    assert body["category_counts"] == {"independent_blog": 1, "medium": 1, "traditional_media": 1}
    assert body["source_category_by_domain"]["longreads.com"] == "independent_blog"
    assert body["source_category_by_domain"]["medium.com"] == "medium"
    assert body["source_category_by_domain"]["traditional.example"] == "traditional_media"

    for index, name in enumerate(["Ben Writer", "Carla Writer", "Dana Writer"], start=1):
        add_item(
            f"https://multi.example/posts/{index}",
            f"Multi Essay {index}",
            [name],
            longreads,
        )
    resp = author_api_client.get(
        "/authors/cold-start/catalog-candidates",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
    )
    assert resp.status_code == 200
    body = resp.json()
    multi_candidates = [row for row in body["candidates"] if row["primary_domain"] == "multi.example"]
    assert len(multi_candidates) == 3
    assert all("traditional_media" in row["categories"] for row in multi_candidates)

    preview = author_api_client.get(
        "/authors/cold-start/catalog-candidates?limit=1",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
    ).json()
    assert len(preview["candidates"]) == 1
    assert preview["candidate_count"] == 4
    assert preview["category_counts"] == {"independent_blog": 4, "medium": 1, "traditional_media": 4}


# ---------------------------------------------------------------------------
# 5. Discover Card Hydration (author_id + avatar_url + primary_author_id + author_avatar_url)
# ---------------------------------------------------------------------------


def test_discover_feed_sections_and_related_hydrate_author_registry_with_strict_isolation(
    author_api_client,
):
    src = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED,
        name="Global Review",
        feed_url="https://global-review.example/feed.xml",
        site_domain="global-review.example",
        default_topics=["policy", "economics"],
    )

    hannah = resolve_or_upsert_author(
        display_name="Hannah Wohl",
        primary_domain="global-review.example",
        avatar_source_url="https://cdn.global-review.example/avatars/hannah.jpg",
        avatar_source="json_ld_author_image",
    ).author
    oliver = resolve_or_upsert_author(
        display_name="Oliver Bullough",
        primary_domain="global-review.example",
        avatar_source_url="https://cdn.global-review.example/avatars/oliver.jpg",
        avatar_source="json_ld_author_image",
    ).author

    now = timezone.now()
    picks = ingest_editorial_seed(
        src,
        [
            {
                "url": "https://global-review.example/2026/hannah-story",
                "title": "Art Market Institutions",
                "summary": "A deep dive into cultural institutions and policy.",
                "authors": ["Hannah Wohl"],
                "source_name": "Global Review",
                "topics": ["policy", "culture"],
                "section_key": EditorialPick.SectionKey.TOP_PICKS,
                "priority": 1,
                "published_at": now,
            },
            {
                "url": "https://global-review.example/2026/oliver-story",
                "title": "Offshore Finance Networks",
                "summary": "Investigating cross-border policy loopholes.",
                "authors": ["Oliver Bullough"],
                "source_name": "Global Review",
                "topics": ["policy", "economics"],
                "section_key": EditorialPick.SectionKey.TOP_PICKS,
                "priority": 2,
                "published_at": now - timedelta(hours=1),
            },
            {
                "url": "https://global-review.example/2026/unenriched-story",
                "title": "Unenriched Writer Report",
                "summary": "A policy essay by an unenriched writer.",
                "authors": ["Unenriched Writer"],
                "source_name": "Global Review",
                "topics": ["policy"],
                "section_key": EditorialPick.SectionKey.TIMELESS_CLASSICS,
                "priority": 1,
                "published_at": now - timedelta(hours=2),
            },
        ],
    )

    # Author hydration uses active current recommendations, not Django's historical editorial shelf.
    feed = build_discover_feed(user=None, now=now, query_topics=["policy"])
    cards_by_title = {
        card["title"]: card
        for section in feed["sections"]
        for card in section["cards"]
    }

    hannah_card = cards_by_title["Art Market Institutions"]
    assert hannah_card["primary_author_id"] == hannah.id
    assert hannah_card["author_avatar_url"] == "https://cdn.global-review.example/avatars/hannah.jpg"
    assert hannah_card["authors"][0]["author_id"] == hannah.id
    assert hannah_card["authors"][0]["avatar_url"] == "https://cdn.global-review.example/avatars/hannah.jpg"

    oliver_card = cards_by_title["Offshore Finance Networks"]
    assert oliver_card["primary_author_id"] == oliver.id
    assert oliver_card["author_avatar_url"] == "https://cdn.global-review.example/avatars/oliver.jpg"
    assert oliver_card["authors"][0]["author_id"] == oliver.id
    assert oliver_card["authors"][0]["avatar_url"] == "https://cdn.global-review.example/avatars/oliver.jpg"

    # 2. HTTP /discover/feed wire JSON
    http_feed = author_api_client.get("/discover/feed?topics=policy")
    assert http_feed.status_code == 200
    http_cards = {
        c["title"]: c
        for s in http_feed.json()["sections"]
        for c in s["cards"]
    }
    assert http_cards["Art Market Institutions"]["primary_author_id"] == str(hannah.id)
    assert (
        http_cards["Art Market Institutions"]["author_avatar_url"]
        == "https://cdn.global-review.example/avatars/hannah.jpg"
    )
    assert http_cards["Offshore Finance Networks"]["primary_author_id"] == str(oliver.id)

    # 3. Section detail pagination & related cards also hydrate authors
    scope = {"section_key": "for_you", "user": None, "now": now, "query_topics": ["policy"]}
    sec_page = get_discover_section_page(**scope)
    assert sec_page["next_cursor"] is not None
    next_page = get_discover_section_page(**scope, cursor=sec_page["next_cursor"])
    sec_by_title = {c["title"]: c for c in sec_page["cards"] + next_page["cards"]}
    assert sec_by_title["Art Market Institutions"]["primary_author_id"] == hannah.id
    assert sec_by_title["Offshore Finance Networks"]["primary_author_id"] == oliver.id

    # An unenriched writer on the SAME domain cannot inherit another person's identity.
    unenriched_card = sec_by_title["Unenriched Writer Report"]
    assert unenriched_card["primary_author_id"] is None
    assert unenriched_card["author_avatar_url"] is None
    assert unenriched_card["authors"][0]["author_id"] is None
    assert unenriched_card["authors"][0]["avatar_url"] is None

    related = get_related_catalog_items(anchor_item=picks[0].catalog_item, user=None, now=now)
    rel_by_title = {c["title"]: c for c in related}
    assert rel_by_title["Offshore Finance Networks"]["primary_author_id"] == oliver.id
    assert (
        rel_by_title["Offshore Finance Networks"]["author_avatar_url"]
        == "https://cdn.global-review.example/avatars/oliver.jpg"
    )


# ---------------------------------------------------------------------------
# 6. First-Page 20 Articles, Cursor Pagination, Content Kinds & Dedup Ledger
# ---------------------------------------------------------------------------


def test_academic_book_chapter_rows_remain_articles_in_kind_filter(author_api_client):
    author = AuthorProfile.objects.create(
        display_name="Chapter Author",
        normalized_name="chapter author",
        primary_domain="academic.example.edu",
        article_count=1,
    )
    canonical_url = "https://academic.example.edu/book/4463/chapter/123456"
    AuthorArticle.objects.create(
        author=author,
        canonical_url=canonical_url,
        url_hash=hash_identity_url(canonical_url),
        title="Capitalism and the Countryside",
        source_domain="academic.example.edu",
        content_kind="article",
    )

    article_resp = author_api_client.get(f"/authors/{author.id}/articles?cursor=0&limit=20&kind=article")
    assert article_resp.status_code == 200
    article_page = article_resp.json()
    assert article_page["articles"][0]["content_kind"] == "article"
    assert article_page["articles"][0]["url"] == canonical_url

    book_resp = author_api_client.get(f"/authors/{author.id}/articles?cursor=0&limit=20&kind=book")
    assert book_resp.status_code == 200
    assert book_resp.json()["articles"] == []


def test_legacy_publisher_book_rows_filter_by_normalized_book_kind(author_api_client):
    author = AuthorProfile.objects.create(
        display_name="Sven Beckert",
        normalized_name="sven beckert",
        primary_domain="aeon.co",
        article_count=1,
    )
    canonical_url = "https://www.penguinrandomhouse.com/books/10461/empire-of-cotton-by-sven-beckert/"
    AuthorArticle.objects.create(
        author=author,
        canonical_url=canonical_url,
        url_hash=hash_identity_url(canonical_url),
        title="Empire of Cotton",
        source_domain="penguinrandomhouse.com",
        content_kind="article",  # legacy pre-classification stored kind
    )

    book_resp = author_api_client.get(f"/authors/{author.id}/articles?cursor=0&limit=20&kind=book")
    assert book_resp.status_code == 200
    book_page = book_resp.json()
    assert book_page["returned_count"] == 1
    assert book_page["articles"][0]["url"] == canonical_url
    assert book_page["articles"][0]["content_kind"] == "book"

    article_resp = author_api_client.get(f"/authors/{author.id}/articles?cursor=0&limit=20&kind=article")
    assert article_resp.status_code == 200
    article_page = article_resp.json()
    assert article_page["returned_count"] == 0
    assert article_page["articles"] == []



@pytest.mark.parametrize("limit", [1, 2, 4, 20])
def test_legacy_work_kind_filters_partition_the_same_bibliography_on_every_page(author_api_client, limit):
    """#140. Before classification, all three kinds were saved as articles."""
    author = AuthorProfile.objects.create(display_name="Ada Writer", normalized_name="ada writer")
    now = timezone.now()
    works: list[tuple[str, str]] = []
    for number in range(3):
        for kind, path in [
            ("book", f"books/1234{number}/field-notes"),
            ("article", f"book/1234{number}/chapter/{number}"),
            ("podcast", f"recordings/{number}"),
        ]:
            url = f"https://press.example/{path}"
            AuthorArticle.objects.create(
                author=author, title=f"Field notes {number}", canonical_url=url,
                source_domain="press.example", url_hash=hash_identity_url(url),
                published_at=now - timedelta(days=len(works)), content_kind="article",
                audio_url=f"https://media.example/{number}.mp3" if kind == "podcast" else "",
            )
            works.append((url, kind))

    for kind in ("all", "article", "book", "podcast"):
        expected = [work for work in works if kind == "all" or work[1] == kind]
        cursor = "0"
        for start in range(0, len(expected), limit):
            page = author_api_client.get(
                f"/authors/{author.id}/articles?kind={kind}&cursor={cursor}&limit={limit}"
            ).json()
            assert [(row["url"], row["content_kind"]) for row in page["articles"]] == expected[start:start + limit]
            assert page["article_count"] == len(works)
            assert set(page["content_kinds"]) == {"article", "book", "podcast"}
            cursor = page["next_cursor"]
            more = start + limit < len(expected)
            assert page["has_more"] is more
            assert (cursor is not None) is more


def test_author_pagination_first_page_20_content_kinds_and_dedup_ledger(author_api_client):
    deterministic_id = uuid.uuid4()
    base_time = timezone.now()

    mixed_articles = []
    # 15 articles on outlet-a.example
    for i in range(15):
        mixed_articles.append(
            {
                "title": f"Outlet A Investigation #{i + 1}",
                "url": f"https://outlet-a.example/2026/inv-{i + 1}",
                "summary": f"Summary {i + 1}",
                "source_domain": "outlet-a.example",
                "source_name": "Outlet A",
                "content_kind": "article",
                "reading_time_minutes": 8,
                "published_at": (base_time - timedelta(days=i)).isoformat(),
            }
        )
    # 7 cross-platform articles on outlet-b.example (pass wrong source_domain to prove URL host wins!)
    for i in range(7):
        mixed_articles.append(
            {
                "title": f"Outlet B Essay #{i + 1}",
                "url": f"https://www.outlet-b.example/essays/piece-{i + 1}",
                "summary": f"Cross-platform essay {i + 1}",
                "source_domain": "outlet-a.example",
                "source_name": "Outlet B",
                "content_kind": "article",
                "reading_time_minutes": 11,
                "published_at": (base_time - timedelta(days=15 + i)).isoformat(),
            }
        )
    # 4 podcast episodes with audio_url
    for i in range(4):
        mixed_articles.append(
            {
                "title": f"Longform Audio Interview #{i + 1}",
                "url": f"https://podcasts.apple.com/us/podcast/show/id999?i={2000 + i}",
                "summary": f"Podcast episode {i + 1}",
                "source_name": "Longform Audio",
                "content_kind": "podcast",
                "audio_url": f"https://cdn.audio.example/ep-{i + 1}.mp3",
                "reading_time_minutes": 48,
                "published_at": (base_time - timedelta(days=22 + i)).isoformat(),
            }
        )
    # 2 X articles
    for i in range(2):
        mixed_articles.append(
            {
                "title": f"X Essay Thread #{i + 1}",
                "url": f"https://x.com/elenareports/status/190000000000000010{i}",
                "source_name": "X",
                "content_kind": "x_article",
                "published_at": (base_time - timedelta(days=26 + i)).isoformat(),
            }
        )

    upsert_resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(deterministic_id),
            "display_name": "Elena Rostova",
            "domain": "outlet-a.example",
            "is_personal_site": False,
            "is_multi_author": True,
            "bio": "Cross-platform investigative journalist.",
            "articles": mixed_articles,
            "fetched_page_urls": [
                "https://www.outlet-a.example/profile/elena-rostova/?utm_source=test",
            ],
            "next_archive_urls": [
                "https://outlet-a.example/profile/elena-rostova",  # Already fetched -> must be evicted!
                "https://outlet-a.example/profile/elena-rostova?page=2&utm_medium=nav",
            ],
        },
    )
    assert upsert_resp.status_code == 200
    first_page = upsert_resp.json()
    assert set(first_page.keys()) == REQUIRED_AUTHOR_WIRE_KEYS
    assert len(first_page["articles"]) == 20
    assert first_page["article_count"] == 28
    assert first_page["has_more"] is True
    assert first_page["next_cursor"] == "20"
    assert first_page["content_kinds"] == ["article", "podcast", "x_article"]
    assert set(first_page["source_domains"]) == {
        "outlet-a.example",
        "outlet-b.example",
        "podcasts.apple.com",
        "x.com",
    }

    # Verify persistent PostgreSQL dedup ledger stripped tracking params and evicted already-fetched URL
    author_obj = AuthorProfile.objects.get(id=deterministic_id)
    assert author_obj.fetched_page_urls == ["https://outlet-a.example/profile/elena-rostova"]
    assert author_obj.next_archive_urls == ["https://outlet-a.example/profile/elena-rostova?page=2"]

    # Verify own source_domain on outlet-b.example items inside first page
    outlet_b_first = [a for a in first_page["articles"] if "outlet-b.example" in a["url"]]
    assert len(outlet_b_first) == 5
    assert all(a["source_domain"] == "outlet-b.example" for a in outlet_b_first)
    assert all(a["source_name"] == "Outlet B" for a in outlet_b_first)

    # Page 2 via GET /authors/{author_id}/articles?cursor=20&limit=20&kind=all
    page2_resp = author_api_client.get(
        f"/authors/{deterministic_id}/articles?cursor=20&limit=20&kind=all"
    )
    assert page2_resp.status_code == 200
    page2 = page2_resp.json()
    assert page2["author_id"] == str(deterministic_id)
    assert page2["article_count"] == 28
    assert page2["returned_count"] == 8
    assert len(page2["articles"]) == 8
    assert page2["cursor"] == "20"
    assert page2["has_more"] is True  # Unseen ?page=2 still pending in next_archive_urls!
    assert page2["next_cursor"] == "28"
    assert page2["served_from_cache"] is True
    assert page2["fetched_new_count"] == 0

    first_urls = {a["url"] for a in first_page["articles"]}
    second_urls = {a["url"] for a in page2["articles"]}
    assert first_urls.isdisjoint(second_urls)

    # Filter kind=podcast returns strictly podcasts with audio_url and has_more=False
    pod_resp = author_api_client.get(
        f"/authors/{deterministic_id}/articles?cursor=0&limit=20&kind=podcast"
    )
    assert pod_resp.status_code == 200
    pod_page = pod_resp.json()
    assert pod_page["returned_count"] == 4
    assert pod_page["article_count"] == 28
    assert pod_page["has_more"] is False
    assert pod_page["next_cursor"] is None
    assert all(a["content_kind"] == "podcast" and a["audio_url"] for a in pod_page["articles"])

    # Filter kind=x_article
    x_resp = author_api_client.get(
        f"/authors/{deterministic_id}/articles?cursor=0&limit=20&kind=x_article"
    )
    assert x_resp.status_code == 200
    x_page = x_resp.json()
    assert x_page["returned_count"] == 2
    assert all(a["source_domain"] == "x.com" and a["content_kind"] == "x_article" for a in x_page["articles"])

    # Mark ?page=2 as fetched in subsequent upsert -> automatically evicted from next_archive_urls!
    sync2 = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(deterministic_id),
            "display_name": "Elena Rostova",
            "domain": "outlet-a.example",
            "fetched_page_urls": ["https://outlet-a.example/profile/elena-rostova?page=2"],
            "next_archive_urls": ["https://outlet-a.example/profile/elena-rostova?page=2"],
        },
    )
    assert sync2.status_code == 200
    author_obj.refresh_from_db()
    assert author_obj.next_archive_urls == []
    assert "https://outlet-a.example/profile/elena-rostova?page=2" in author_obj.fetched_page_urls

    # Now cursor=20 exhausts pagination cleanly (has_more=False, next_cursor=None)
    exhausted = author_api_client.get(
        f"/authors/{deterministic_id}/articles?cursor=20&limit=20&kind=all"
    ).json()
    assert exhausted["has_more"] is False
    assert exhausted["next_cursor"] is None

    # Validation guards (400 / 404)
    assert author_api_client.get(f"/authors/{deterministic_id}/articles?cursor=abc").status_code == 400
    assert author_api_client.get(f"/authors/{deterministic_id}/articles?cursor=-5").status_code == 400
    assert author_api_client.get(f"/authors/{deterministic_id}/articles?kind=bogus").status_code == 400
    assert author_api_client.get(f"/authors/{uuid.uuid4()}/articles").status_code == 404


def test_author_upsert_accepts_edge_worker_nullable_fields(author_api_client):
    edge_id = uuid.uuid4()
    resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(edge_id),
            "display_name": "Null-Safe Author",
            "domain": "nullsafe.example",
            "is_personal_site": True,
            "avatar_url": None,
            "avatar_source_url": None,
            "avatar_r2_key": None,
            "avatar_source": "none",
            "avatar_license": None,
            "avatar_attribution": None,
            "feed_url": None,
            "profile_url": None,
            "rsshub_route": None,
            "bio": None,
            "same_as": [],
            "fetched_page_urls": ["https://nullsafe.example/"],
            "next_archive_urls": [],
            "articles": [
                {
                    "title": "Edge Synced Essay",
                    "url": "https://nullsafe.example/essay-1",
                    "published_at": None,
                    "summary": None,
                    "cover_image_url": None,
                    "reading_time_minutes": None,
                    "source_domain": "nullsafe.example",
                    "source_name": None,
                    "content_kind": "article",
                    "audio_url": None,
                }
            ],
            "enrichment_layer": "native_signals",
            "enrichment_status": "partial",
        },
    )
    assert resp.status_code == 200
    data = resp.json()
    assert data["author_id"] == str(edge_id)
    assert data["article_count"] == 1
    assert data["articles"][0]["source_domain"] == "nullsafe.example"
    assert data["articles"][0]["content_kind"] == "article"


@pytest.mark.django_db
def test_merge_identity_overlap_duplicates_merges_feed_base_evidence():
    from apps.discovery.registry import merge_identity_overlap_duplicates

    stale = AuthorProfile.objects.create(
        display_name="Gwern Branwen",
        normalized_name="gwern branwen",
        primary_domain="gwern.substack.com",
        feed_url="https://gwern.substack.com/feed",
        same_as_urls=[],
        article_count=17,
    )
    AuthorArticle.objects.create(
        author=stale,
        canonical_url="https://gwern.substack.com/p/example",
        url_hash="stalehash1",
        source_domain="gwern.substack.com",
        title="Cross-post",
    )
    winner = AuthorProfile.objects.create(
        display_name="Gwern Branwen",
        normalized_name="gwern branwen",
        primary_domain="gwern.net",
        same_as_urls=["https://gwern.net/index", "https://gwern.substack.com/"],
        article_count=105,
    )
    merged = merge_identity_overlap_duplicates(winner)
    assert merged == [stale.id]
    assert not AuthorProfile.objects.filter(id=stale.id).exists()
    assert AuthorArticle.objects.filter(author=winner, url_hash="stalehash1").exists()
    winner.refresh_from_db()
    assert winner.article_count == 1


@pytest.mark.django_db
def test_merge_identity_overlap_duplicates_never_merges_namesakes():
    from apps.discovery.registry import merge_identity_overlap_duplicates

    namesake = AuthorProfile.objects.create(
        display_name="John Smith",
        normalized_name="john smith",
        primary_domain="johnsmith.example.com",
        feed_url="https://johnsmith.example.com/feed",
        same_as_urls=["https://johnsmith.example.com/"],
    )
    winner = AuthorProfile.objects.create(
        display_name="John Smith",
        normalized_name="john smith",
        primary_domain="smith-writer.substack.com",
        same_as_urls=["https://smith-writer.substack.com/", "https://x.com/johnsmithwriter"],
    )
    merged = merge_identity_overlap_duplicates(winner)
    assert merged == []
    assert AuthorProfile.objects.filter(id=namesake.id).exists()


@pytest.mark.django_db
def test_merge_identity_overlap_duplicates_dedupes_shared_articles():
    from apps.discovery.registry import merge_identity_overlap_duplicates

    stale = AuthorProfile.objects.create(
        display_name="Gwern Branwen",
        normalized_name="gwern branwen",
        primary_domain="gwern.substack.com",
        personal_website="https://gwern.substack.com/",
        same_as_urls=[],
    )
    AuthorArticle.objects.create(
        author=stale, canonical_url="https://gwern.net/dup", url_hash="duphash", title="Dup", source_domain="gwern.net"
    )
    winner = AuthorProfile.objects.create(
        display_name="Gwern Branwen",
        normalized_name="gwern branwen",
        primary_domain="gwern.net",
        same_as_urls=["https://gwern.substack.com/"],
    )
    AuthorArticle.objects.create(
        author=winner, canonical_url="https://gwern.net/dup", url_hash="duphash", title="Dup", source_domain="gwern.net"
    )
    merged = merge_identity_overlap_duplicates(winner)
    assert merged == [stale.id]
    assert AuthorArticle.objects.filter(url_hash="duphash").count() == 1


@pytest.mark.django_db
def test_merge_identity_overlap_duplicates_bulk_reassigns_many_works_in_constant_queries(
    django_assert_num_queries,
):
    from apps.discovery.registry import merge_identity_overlap_duplicates

    winner = AuthorProfile.objects.create(
        display_name="Bulk Merge Author",
        normalized_name="bulk merge author",
        primary_domain="bulk-winner.example",
        same_as_urls=["https://x.com/bulkmergeauthor", "https://bulk-winner.substack.com"],
    )
    winner_identity = AuthorIdentity.objects.create(
        author=winner,
        domain="bulk-winner.example",
        profile_url="https://bulk-winner.example/author",
        profile_url_hash="hash_winner_profile",
    )
    AuthorArticle.objects.create(
        author=winner,
        canonical_url="https://bulk-winner.example/shared-work",
        url_hash="shared_hash",
        title="Shared Work",
        source_domain="bulk-winner.example",
    )

    candidates = []
    for c_idx in range(2):
        stale = AuthorProfile.objects.create(
            display_name="Bulk Merge Author",
            normalized_name="bulk merge author",
            primary_domain=f"stale-{c_idx}.example",
            same_as_urls=["https://x.com/bulkmergeauthor"],
        )
        AuthorIdentity.objects.create(
            author=stale,
            domain="bulk-winner.example",
            profile_url="",
            profile_url_hash="",
        )
        AuthorArticle.objects.create(
            author=stale,
            canonical_url="https://bulk-winner.example/shared-work",
            url_hash="shared_hash",
            title="Shared Work Duplicate",
            source_domain="bulk-winner.example",
        )
        AuthorArticle.objects.create(
            author=stale,
            canonical_url="https://bulk-winner.example/cross-candidate",
            url_hash="cross_candidate_hash",
            title="Cross Candidate Work",
            source_domain="bulk-winner.example",
        )
        for art_idx in range(15):
            AuthorArticle.objects.create(
                author=stale,
                canonical_url=f"https://stale-{c_idx}.example/post-{art_idx}",
                url_hash=f"hash_c{c_idx}_a{art_idx}",
                title=f"Post {c_idx}-{art_idx}",
                source_domain=f"stale-{c_idx}.example",
            )
        candidates.append(stale)

    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    # Set-based merge must not execute per-article EXISTS/SAVE queries; even with 30+ works
    # across two merged candidates, total SQL queries stay strictly bounded.
    with CaptureQueriesContext(connection) as queries:
        merged = merge_identity_overlap_duplicates(winner)

    assert len(queries) <= 40
    assert set(merged) == {c.id for c in candidates}
    assert AuthorProfile.objects.filter(id__in=[c.id for c in candidates]).count() == 0
    assert AuthorIdentity.objects.filter(author=winner).count() == 3
    assert winner_identity.author_id == winner.id
    assert AuthorArticle.objects.filter(author=winner).count() == 32
    winner.refresh_from_db()
    assert winner.article_count == 32


def test_multi_author_host_namesakes_never_merge_without_person_level_evidence():
    """Alex review gate: same name + same multi-author host is NOT the same person.

    Two namesakes sharing a host but carrying different personal pages must both
    survive with their own ids/works; only person-level verifiable evidence
    (matching stable identity / overlapping verified cross-platform links) may merge.
    """
    host = "multiwrtier-outlet.example"
    # Make the host a multi-author domain: two distinct authors already on it.
    resolve_or_upsert_author(display_name="Writer One", primary_domain=host)
    resolve_or_upsert_author(display_name="Writer Two", primary_domain=host)
    assert is_domain_multi_author(host)

    # First namesake: personal page A.
    first = resolve_or_upsert_author(
        display_name="Jordan Smith",
        primary_domain=host,
        personal_website="https://jordan-smith-a.example",
        same_as_urls=["https://x.com/jordansmitha"],
    ).author

    # Second namesake: SAME host, different personal page, no shared identity links.
    second_result = resolve_or_upsert_author(
        display_name="Jordan Smith",
        primary_domain=host,
        personal_website="https://jordan-smith-b.example",
    )

    # They MUST stay two people.
    assert second_result.author.id != first.id
    assert AuthorProfile.objects.filter(normalized_name="jordan smith").count() == 2

    # Each keeps its own works.
    upsert_author_articles(
        first,
        [{"title": "First Essay", "url": f"https://{host}/posts/first-essay"}],
        acquisition_layer="native_rss",
    )
    upsert_author_articles(
        second_result.author,
        [{"title": "Second Essay", "url": f"https://{host}/posts/second-essay"}],
        acquisition_layer="native_rss",
    )
    first.refresh_from_db()
    second_result.author.refresh_from_db()
    assert first.article_count == 1
    assert second_result.author.article_count == 1
    first_urls = {a.canonical_url for a in AuthorArticle.objects.filter(author=first)}
    second_urls = {a.canonical_url for a in AuthorArticle.objects.filter(author=second_result.author)}
    assert first_urls.isdisjoint(second_urls)

    # Positive control: same person re-enriched WITH a matching stable identity merges.
    upsert_author_identity(
        author=first,
        domain=host,
        profile_url=f"https://{host}/authors/jordan-smith-a",
        profile_slug="jordan-smith-a",
    )
    rematch = resolve_or_upsert_author(
        display_name="Jordan Smith",
        primary_domain=host,
        personal_website="https://jordan-smith-a.example",
        profile_url=f"https://{host}/authors/jordan-smith-a",
        profile_slug="jordan-smith-a",
    )
    assert rematch.author.id == first.id
    assert rematch.created is False

    # An already stored cross-platform identity selects the correct namesake.
    third_merge = resolve_or_upsert_author(
        display_name="Jordan Smith",
        primary_domain=host,
        personal_website="https://jordan-smith-a.example",
        same_as_urls=["https://x.com/jordansmitha"],
    )
    assert third_merge.author.id == first.id
    assert AuthorProfile.objects.filter(normalized_name="jordan smith").count() == 2


def test_multi_author_host_conflicting_personal_pages_keep_both_even_with_slug_absent():
    """Conflicting personal pages keep two people even when no slug evidence exists at all."""
    host = "another-multi.example"
    resolve_or_upsert_author(display_name="Alpha Writer", primary_domain=host)
    resolve_or_upsert_author(display_name="Beta Writer", primary_domain=host)

    first = resolve_or_upsert_author(
        display_name="Sam Lee",
        primary_domain=host,
        personal_website="https://sam-lee-one.example",
    ).author
    second = resolve_or_upsert_author(
        display_name="Sam Lee",
        primary_domain=host,
        personal_website="https://sam-lee-two.example",
    ).author
    assert first.id != second.id


def test_cold_start_catalog_candidates_bounded_with_many_irrelevant_rows(author_api_client):
    """Alex review gate: budget before I/O — a limit=1 preview must not scan the whole
    catalog plus every source record. With many irrelevant rows the response still
    shortlists correctly and evidence queries touch only shortlisted urls.
    """
    feed_source = DiscoverySource.objects.create(
        feed_url="https://busy-feed.example/feed.xml",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        name="Busy Feed",
        site_domain="busy-feed.example",
        discovery_method="daily_feed",
    )
    # Many irrelevant rows: generic organization bylines that never become candidates.
    import hashlib as _hl

    def _make_item(url, title, authors):
        article = CanonicalArticle.objects.create(
            url_hash=_hl.sha256(url.encode()).hexdigest()[:64],
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            canonical_url=url,
            source_domain="busy-feed.example",
            title=title,
            authors=[],
            detected_language="und",
            access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        )
        return CatalogItem(
            article=article,
            url_hash=article.url_hash,
            canonical_url=url,
            title=title,
            authors=authors,
            content_kind=CatalogItem.ContentKind.ARTICLE,
            source=feed_source,
            source_name="Busy Feed",
            source_domain="busy-feed.example",
        )

    irrelevant_items = []
    for i in range(300):
        irrelevant_items.append(
            _make_item(
                f"https://busy-feed.example/posts/noise-{i}",
                f"Noise {i}",
                [{"name": "Staff Writer", "slug": "staff-writer"}],
            )
        )
    # A few real person-bylined rows: the actual candidates.
    for i in range(5):
        irrelevant_items.append(
            _make_item(
                f"https://busy-feed.example/posts/real-{i}",
                f"Real {i}",
                [{"name": "Dana Reyes", "slug": "dana-reyes"}],
            )
        )
    CatalogItem.objects.bulk_create(irrelevant_items)

    resp = author_api_client.get(
        "/authors/cold-start/catalog-candidates?limit=1",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
    )
    assert resp.status_code == 200
    data = resp.json()
    assert len(data["candidates"]) <= 1
    names = [c["author_name"] for c in data["candidates"]]
    assert "Staff Writer" not in names
    if data["candidates"]:
        assert data["candidates"][0]["author_name"] == "Dana Reyes"
        assert data["candidates"][0]["distinct_article_count"] == 5

    # Evidence rows belonging ONLY to non-shortlisted urls never affect the response.
    noise_item = CatalogItem.objects.get(canonical_url="https://busy-feed.example/posts/noise-0")
    ArticleDiscoveryEvidence.objects.create(
        catalog_item=noise_item,
        source=feed_source,
        daily_run_date=timezone.now().strftime("%Y-%m-%d"),
        evidence_url="https://busy-feed.example/feed.xml",
    )
    resp2 = author_api_client.get(
        "/authors/cold-start/catalog-candidates?limit=1",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
    )
    assert resp2.status_code == 200
    assert len(resp2.json()["candidates"]) <= 1


@pytest.mark.parametrize("domain", ["writer.substack.com", "newsletter.example"])
def test_substack_refresh_keeps_saved_pages_without_reopening_history(author_api_client, domain):
    author_id = uuid.uuid4()
    base = f"https://{domain}"
    payload = {
        "author_id": str(author_id),
        "domain": domain,
        "display_name": "Lee Writer",
        "feed_url": base + "/feed",
        "platform": "substack" if domain == "newsletter.example" else "web",
    }

    def sync(articles):
        response = author_api_client.post(
            "/authors/upsert",
            headers={"X-Worker-Secret": "test-worker-secret-42"},
            json={**payload, "articles": articles},
        )
        assert response.status_code == 200
        return response.json()

    old = f"https://www.{domain}/p/older-essay"
    latest = base + "/p/new-essay"
    other = "https://other.example/removed"
    sync([{"url": old, "title": "Older Essay"}, {"url": other, "title": "Removed Essay"}])
    AuthorProfile.objects.filter(pk=author_id).update(next_archive_urls=[base + "/archive?page=2"])
    assert sync([{"url": latest, "title": "New Essay"}])["article_count"] == 2
    empty = sync([])
    assert empty["article_count"] == 2
    assert not empty["has_more"] and empty["next_cursor"] is None
    assert CatalogItem.objects.filter(canonical_url=old).exists()
    assert not CatalogItem.objects.filter(canonical_url=other).exists()
    author = AuthorProfile.objects.get(pk=author_id)
    from apps.discovery.registry import get_author_articles_page

    first = get_author_articles_page(author, cursor=0, limit=1)
    last = get_author_articles_page(author, cursor=1, limit=1)
    assert first["next_cursor"] == "1" and last["next_cursor"] is None
    assert {first["articles"][0]["url"], last["articles"][0]["url"]} == {old, latest}
    author.next_archive_urls = ["https://other.example/archive?page=2"]
    assert get_author_articles_page(author, cursor=1, limit=1)["has_more"]


@pytest.mark.parametrize("domain", ["writer.substack.com", "newsletter.example", "legacy.example"])
def test_substack_enrichment_reads_only_current_feed_and_requires_byline(domain):
    from apps.discovery.author_enrichment import fetch_next_author_archive_pages_via_firecrawl

    base = f"https://{domain}"
    seen = []
    if domain == "legacy.example":
        AuthorProfile.objects.create(
            display_name="Lee Writer", normalized_name="lee writer", primary_domain=domain,
            next_archive_urls=[base + "/archive?page=3", base + "/api/v1/archive?offset=20"],
        )
    if domain == "newsletter.example":
        author = AuthorProfile.objects.create(
            display_name="Lee Writer", normalized_name="lee writer", primary_domain=domain
        )
        AuthorIdentity.objects.create(author=author, domain=domain, platform="substack")

    def handler(request):
        seen.append(str(request.url))
        items = "".join(
            f"<item><title>Writing about science {index}</title><link>{base}/p/work-{index}</link>"
            f"{byline}</item>"
            for index, byline in enumerate(
                ["<dc:creator>Lee Writer</dc:creator>", "<dc:creator>Guest Author</dc:creator>", ""]
            )
        )
        return httpx.Response(
            200,
            text='<rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/">'
            f'<channel><title>Essays</title>{items}</channel></rss>',
        )

    with httpx.Client(transport=httpx.MockTransport(handler)) as client:
        job, result = enrich_author(
            author_name="Lee Writer", domain=domain, article_url=base + "/p/old",
            profile_url=base + "/archive", rsshub_base_url="https://rsshub.example",
            force_refresh=True, http_client=client, firecrawl_client=object(),
        )
    assert seen == [base + "/feed"]
    assert not job.firecrawl_endpoints_used
    assert [article["url"] for article in result["articles"]] == [base + "/p/work-0"]

    class PaidClient:
        is_configured = True

    page = fetch_next_author_archive_pages_via_firecrawl(
        [base + "/archive?page=3", base + "/api/v1/archive?offset=20", "https://writer.substack.com/archive?page=2"],
        firecrawl_client=PaidClient(),
    )
    assert not page["used_firecrawl"]


@pytest.mark.parametrize("batch", [1, 2, 5])
@pytest.mark.parametrize("interrupted_at", ["upsert_articles", "apply_catalog_attribution", "upsert_evidence"])
def test_author_backfill_converges_after_interruption_and_late_arrivals(monkeypatch, batch, interrupted_at):
    """An interrupted backfill must resume even after article links were already committed."""
    import importlib

    from django.apps import apps as django_apps

    from apps.extraction.security import canonicalize_url

    backfill = importlib.import_module("apps.discovery.migrations.0013_backfill_author_catalog")
    arrivals = importlib.import_module("apps.discovery.migrations.0014_backfill_author_catalog_stragglers")
    repair = importlib.import_module("apps.discovery.migrations.0015_reconcile_author_catalog_provenance")
    monkeypatch.setattr(backfill, "BACKFILL_BATCH_SIZE", batch)
    writers = [
        resolve_or_upsert_author(
            display_name=name, primary_domain=f"{domain}.example", feed_url=f"https://{domain}.example/feed",
        ).author
        for name, domain in [("Ada Quinn", "ada"), ("林 明", "lin"), ("Ravi Shah", "ravi")]
    ]
    expected = {}

    def arrive(author, indexes):
        for index in indexes:
            url = f"https://journal.example/essays/{index}"
            AuthorArticle.objects.create(
                author=author, canonical_url=url, url_hash=canonicalize_url(url)[1],
                title=f"Collaborative essay {index}", source_domain="journal.example",
            )
            expected.setdefault(url, set()).add(author.display_name)

    def stop(*args, **kwargs):
        raise TimeoutError("simulated interrupted backfill")

    arrive(writers[0], range(7))
    arrive(writers[1], range(0, 7, 2))
    with monkeypatch.context() as patch:
        patch.setattr(backfill, interrupted_at, stop)
        with pytest.raises(TimeoutError, match="simulated"):
            backfill.backfill_author_catalog(django_apps, None)
    arrive(writers[2], range(3, 9))
    arrivals.backfill_author_catalog(django_apps, None)

    prior_snapshot = None
    for _ in range(3):
        repair.reconcile_author_catalog_provenance(django_apps, None)
        snapshot = {}
        for url, names in expected.items():
            catalog = CatalogItem.objects.get(canonical_url=url)
            links = AuthorArticle.objects.filter(canonical_url=url).select_related("canonical_article")
            assert {row.catalog_item_id for row in links} == {catalog.pk}
            assert len({row.canonical_article_id for row in links}) == 1
            assert sorted(links[0].canonical_article.authors) == sorted(names)
            assert sorted(entry["name"] for entry in catalog.authors) == sorted(names)
            evidence = ArticleDiscoveryEvidence.objects.filter(catalog_item=catalog)
            assert sorted(evidence.values_list("evidence_url", flat=True)) == sorted(
                writer.feed_url for writer in writers if writer.display_name in names
            )
            snapshot[url] = (catalog.pk, links[0].canonical_article_id, frozenset(evidence.values_list("pk", flat=True)))
        if prior_snapshot is not None:
            assert snapshot == prior_snapshot
        prior_snapshot = snapshot


def test_upsert_author_registry_retries_transient_deadlock(author_api_client, monkeypatch):
    """Transient DB deadlock/lock OperationalError during /authors/upsert retries and succeeds."""
    from django.db import OperationalError

    from apps.discovery import author_api
    from apps.discovery.registry import AuthorIdentityConflict

    real_apply = author_api._apply_author_snapshot
    calls = {"count": 0}

    def flaky_apply(screened):
        calls["count"] += 1
        if calls["count"] == 1:
            raise OperationalError("Deadlock found when trying to get lock; try restarting transaction")
        if calls["count"] == 2:
            raise OperationalError("canceling statement due to lock timeout")
        return real_apply(screened)

    monkeypatch.setattr(author_api, "_apply_author_snapshot", flaky_apply)
    monkeypatch.setattr(author_api.time, "sleep", lambda _s: None)

    author_id = str(uuid.uuid4())
    resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": author_id,
            "display_name": "Retry Writer",
            "domain": "retry-lock.example",
            "articles": [],
            "same_as": [],
        },
    )
    assert resp.status_code == 200
    assert calls["count"] == 3
    assert AuthorProfile.objects.filter(id=author_id, display_name="Retry Writer").exists()

    # Non-transient identity conflicts must fail closed immediately as 409 without retrying.
    conflict_calls = {"count": 0}

    def conflict_apply(_screened):
        conflict_calls["count"] += 1
        raise AuthorIdentityConflict("conflict")

    monkeypatch.setattr(author_api, "_apply_author_snapshot", conflict_apply)
    conflict_resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(uuid.uuid4()),
            "display_name": "Retry Writer",
            "domain": "retry-lock.example",
            "articles": [],
            "same_as": [],
        },
    )
    assert conflict_resp.status_code == 409
    assert conflict_calls["count"] == 1


def test_reconcile_author_article_snapshot_ignores_non_bibliography_metadata_items(author_api_client):
    """Author snapshot reconciliation must only prune orphaned author_bibliography_backfill items."""
    import hashlib

    domain = "shared-platform.example"
    feed_source = DiscoverySource.objects.create(
        feed_url=f"https://{domain}/feed.xml",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        name="Shared Platform",
        site_domain=domain,
        discovery_method="daily_feed",
    )
    unrelated_urls = []
    for idx in range(25):
        u = f"https://{domain}/posts/unrelated-{idx}"
        unrelated_urls.append(u)
        art = CanonicalArticle.objects.create(
            url_hash=hashlib.sha256(u.encode()).hexdigest()[:64],
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            canonical_url=u,
            source_domain=domain,
            title=f"Unrelated {idx}",
            authors=[],
            detected_language="und",
            access_state=CanonicalArticle.AccessState.METADATA_ONLY,
        )
        CatalogItem.objects.create(
            article=art,
            url_hash=art.url_hash,
            canonical_url=u,
            title=f"Unrelated {idx}",
            authors=[{"name": "Someone Else", "slug": "someone-else"}],
            content_kind=CatalogItem.ContentKind.ARTICLE,
            source=feed_source,
            source_name="Shared Platform",
            source_domain=domain,
        )

    author_id = str(uuid.uuid4())
    kept_url = f"https://{domain}/posts/kept"
    dropped_url = f"https://{domain}/posts/dropped"

    r1 = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": author_id,
            "display_name": "Elena Scope",
            "domain": domain,
            "articles": [
                {"title": "Kept", "url": kept_url, "acquisition_layer": "edge_sync"},
                {"title": "Dropped", "url": dropped_url, "acquisition_layer": "edge_sync"},
            ],
            "same_as": [],
        },
    )
    assert r1.status_code == 200
    assert CatalogItem.objects.filter(
        canonical_url=dropped_url,
        discovery_evidence__source__discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    ).exists()

    # Re-upsert removing dropped_url: only bibliography-backfill item should be cleaned up;
    # unrelated daily_feed METADATA_ONLY items on the same domain must stay untouched.
    r2 = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": author_id,
            "display_name": "Elena Scope",
            "domain": domain,
            "articles": [
                {"title": "Kept", "url": kept_url, "acquisition_layer": "edge_sync"},
            ],
            "same_as": [],
        },
    )
    assert r2.status_code == 200
    assert not CatalogItem.objects.filter(canonical_url=dropped_url).exists()
    assert CatalogItem.objects.filter(canonical_url__in=unrelated_urls).count() == 25


def test_upsert_author_identity_bounds_strings_and_rejects_slug_owner_collision(author_api_client):
    """Oversized profile/domain/slug values truncate cleanly and cross-author URL claim fails closed as 409."""
    from apps.discovery.registry import AuthorIdentityConflict

    owner_a = AuthorProfile.objects.create(
        display_name="Alex First",
        normalized_name="alex first",
        primary_domain="slug-collide.example",
    )
    owner_b = AuthorProfile.objects.create(
        display_name="Alex Second",
        normalized_name="alex second",
        primary_domain="slug-collide.example",
    )

    shared_profile_url = "https://slug-collide.example/writers/alex"
    upsert_author_identity(
        author=owner_a,
        domain="slug-collide.example",
        profile_url=shared_profile_url,
        profile_slug="alex",
        platform="web",
    )
    upsert_author_identity(
        author=owner_b,
        domain="slug-collide.example",
        profile_url="",
        profile_slug="alex",
        platform="web",
    )

    # Another author claiming owner_a's profile_url (even while matching owner_b's slug row)
    # must fail closed with AuthorIdentityConflict -> HTTP 409 instead of IntegrityError.
    with pytest.raises(AuthorIdentityConflict):
        upsert_author_identity(
            author=owner_b,
            domain="slug-collide.example",
            profile_url=shared_profile_url,
            profile_slug="alex",
            platform="web",
        )
    conflict_resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(owner_b.id),
            "display_name": "Alex Second",
            "domain": "slug-collide.example",
            "profile_url": shared_profile_url,
            "profile_slug": "alex",
            "articles": [],
            "same_as": [],
        },
    )
    assert conflict_resp.status_code == 409

    long_path = "a" * 1200
    oversized_resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(uuid.uuid4()),
            "display_name": "Long Url Writer",
            "domain": ("long-" + "x" * 280 + ".example"),
            "profile_url": f"https://long.example/{long_path}",
            "profile_slug": "s" * 300,
            "feed_url": f"https://long.example/feed/{long_path}",
            "articles": [],
            "same_as": [],
        },
    )
    assert oversized_resp.status_code == 200
    persisted = AuthorProfile.objects.get(display_name="Long Url Writer")
    assert len(persisted.primary_domain) <= 255
    assert len(persisted.feed_url or "") <= 1000


@pytest.mark.django_db
def test_author_upsert_accepts_large_payload_and_normalizes_control_chars(author_api_client, client, settings):
    settings.WORKER_SHARED_SECRET = "test-worker-secret-42"
    assert settings.DATA_UPLOAD_MAX_MEMORY_SIZE >= 16 * 1024 * 1024

    # Payload exceeding Django's historical 2.5 MiB DATA_UPLOAD_MAX_MEMORY_SIZE must return 200, not 500.
    author_id = str(uuid.uuid4())
    large_summary = "x" * 1000
    large_articles = [
        {
            "title": f"Long bibliography entry {idx}",
            "url": f"https://large.example/posts/{idx}",
            "summary": large_summary,
            "source_domain": "sub-" + ("d" * 270) + ".example",
            "acquisition_layer": "edge_sync",
        }
        for idx in range(2500)
    ]
    large_payload = {
        "author_id": author_id,
        "display_name": "Ada\x1c\x1fLovelace",
        "domain": "large.example",
        "enrichment_layer": "edge_sync",
        "enrichment_status": "ready",
        "articles": large_articles,
        "same_as": [],
    }
    import json

    raw_body = json.dumps(large_payload)
    assert len(raw_body.encode("utf-8")) > 2_621_440

    large_resp = client.post(
        "/v1/authors/upsert",
        data=raw_body,
        content_type="application/json",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
    )
    assert large_resp.status_code == 200
    assert large_resp.json()["display_name"] == "Ada Lovelace"
    assert large_resp.json()["article_count"] == 2500
    assert AuthorArticle.objects.filter(author_id=author_id).count() == 2500

    empty_control_resp = author_api_client.post(
        "/authors/upsert",
        headers={"X-Worker-Secret": "test-worker-secret-42"},
        json={
            "author_id": str(uuid.uuid4()),
            "display_name": "\x1c\x1d ",
            "domain": "control.example",
            "articles": [],
            "same_as": [],
        },
    )
    assert empty_control_resp.status_code == 400

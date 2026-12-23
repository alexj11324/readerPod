"""Tests for Issue #11 Phase B: Curated 120+ Catalog Directory & Automated Feed Supply Ingestion."""

from __future__ import annotations

from io import StringIO
from unittest.mock import patch

import pytest
from django.core.management import call_command

from apps.discovery.catalog_seed import (
    CURATED_CATEGORIES,
    CURATED_SOURCES,
    CURATED_SOURCES_BY_DOMAIN,
    CURATED_SOURCES_BY_SLUG,
    INDEPENDENT_BLOG_CURATED_SOURCES,
    load_independent_blogs_catalog,
)
from apps.discovery.management.commands.sync_discovery_supply import (
    MAX_FEED_TIMEOUT_SECONDS,
    _normalize_entry_authors,
    seed_curated_sources,
    sync_discovery_supply,
)
from apps.discovery.models import (
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    PublisherProfile,
)
from apps.discovery.registry import normalize_author_name
from apps.extraction.policy import evaluate_extraction_policy
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db

REQUIRED_FLAGSHIP_SLUGS = (
    "aeon",
    "psyche",
    "the-new-yorker",
    "the-atlantic",
    "mit-technology-review",
    "quanta-magazine",
    "noema",
    "stratechery",
    "the-guardian",
    "paul-graham",
    "oliver-burkeman",
    "simon-willison",
    "works-in-progress",
    "asimov-press",
    "farnam-street",
    "astral-codex-ten",
    "marginal-revolution",
    "wait-but-why",
    "interconnected",
    "benedict-evans",
    "pragmatic-engineer",
)

SAMPLE_AEON_RSS = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
  <channel>
    <title>Aeon</title>
    <link>https://aeon.co</link>
    <description>Essays on philosophy and culture</description>
    <item>
      <title>How Deep Reading Shapes Attention</title>
      <link>https://aeon.co/essays/deep-reading-attention?utm_source=rss&amp;utm_medium=feed</link>
      <author>Jane Doe</author>
      <pubDate>Mon, 01 Dec 2026 12:00:00 GMT</pubDate>
      <description>&lt;p&gt;A long-form inquiry into &lt;b&gt;attention&lt;/b&gt; and contemplative reading.&lt;/p&gt;</description>
      <media:thumbnail url="https://aeon.co/images/deep-reading.jpg" />
    </item>
    <item>
      <title>How Deep Reading Shapes Attention (Duplicate Tracking URL)</title>
      <link>https://aeon.co/essays/deep-reading-attention</link>
      <author>Jane Doe</author>
      <pubDate>Mon, 01 Dec 2026 12:00:00 GMT</pubDate>
      <description>Duplicate canonical URL should be deduplicated.</description>
    </item>
    <item>
      <title>External Paywalled Link Should Be Skipped</title>
      <link>https://www.economist.com/articles/paywalled-story-123</link>
      <author>Economist Staff</author>
      <pubDate>Mon, 01 Dec 2026 13:00:00 GMT</pubDate>
      <description>Paywalled publisher link inside an open feed.</description>
    </item>
  </channel>
</rss>
"""

SAMPLE_SIMON_ATOM = """<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom">
  <title>Simon Willison's Weblog</title>
  <link href="https://simonwillison.net/"/>
  <updated>2026-12-02T10:00:00Z</updated>
  <entry>
    <title>Building Local-First AI Tools</title>
    <link href="https://simonwillison.net/2026/Dec/2/local-first-ai/"/>
    <id>tag:simonwillison.net,2026:local-first-ai</id>
    <updated>2026-12-02T10:00:00Z</updated>
    <author><name>Simon Willison</name></author>
    <summary type="html">&lt;p&gt;Practical notes on fast, offline-capable LLM workflows.&lt;/p&gt;</summary>
  </entry>
</feed>
"""


SAMPLE_STRATECHERY_RSS = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Stratechery</title>
    <link>https://stratechery.com</link>
    <item>
      <title>Platforms and AI Distribution</title>
      <link>https://stratechery.com/2026/platforms-ai-distribution/</link>
      <author>Ben Thompson</author>
      <pubDate>Thu, 04 Dec 2026 09:00:00 GMT</pubDate>
      <description>Public feed excerpt for a paywalled analysis article.</description>
    </item>
  </channel>
</rss>
"""

SAMPLE_NYTIMES_RSS = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>The New York Times</title>
    <link>https://www.nytimes.com</link>
    <item>
      <title>The Future of Digital Libraries</title>
      <link>https://www.nytimes.com/2026/12/03/technology/digital-libraries.html</link>
      <author>NYT Reporter</author>
      <pubDate>Wed, 03 Dec 2026 09:00:00 GMT</pubDate>
      <description>Allowlisted publisher entry should pass policy check.</description>
    </item>
  </channel>
</rss>
"""


def test_curated_directory_size_uniqueness_and_schema():
    assert len(CURATED_SOURCES) >= 120

    slugs = [s.slug for s in CURATED_SOURCES]
    domains = [s.domain for s in CURATED_SOURCES]
    feed_urls = [s.feed_url for s in CURATED_SOURCES]

    assert len(slugs) == len(set(slugs)), "Duplicate slugs found in CURATED_SOURCES"
    assert len(domains) == len(set(domains)), "Duplicate domains found in CURATED_SOURCES"
    assert len(feed_urls) == len(set(feed_urls)), "Duplicate feed_urls found in CURATED_SOURCES"

    covered_categories: set[str] = set()
    for src in CURATED_SOURCES:
        assert src.slug == src.slug.strip().lower() and src.slug
        assert src.name.strip()
        assert src.domain == src.domain.strip().lower()
        assert not src.domain.startswith(("http://", "https://", "www."))
        assert src.feed_url.startswith(("http://", "https://"))
        assert src.kind in ("publisher", "author", "newsletter")
        assert src.paywall_tier in ("open", "allowlisted_paywall", "handoff_paywall")
        assert 0.0 < src.quality_weight <= 1.0
        assert src.language
        assert len(src.topics) >= 1
        covered_categories.update(src.topics)

    assert set(CURATED_CATEGORIES).issubset(covered_categories)


def test_required_issue_11_flagship_sources_present():
    missing = [slug for slug in REQUIRED_FLAGSHIP_SLUGS if slug not in CURATED_SOURCES_BY_SLUG]
    assert missing == [], f"Missing required flagship sources: {missing}"


def test_multi_author_regression_sources_are_not_single_person_seeds():
    roots = CURATED_SOURCES_BY_SLUG["rootsofprogress"]
    assert roots.kind == "publisher"
    assert not roots.author_name
    assert roots.source_category == "independent_blog"

    after_babel = CURATED_SOURCES_BY_SLUG["after-babel"]
    assert after_babel.kind == "newsletter"
    assert not after_babel.author_name

    lesswrong = CURATED_SOURCES_BY_SLUG["lesswrong"]
    assert lesswrong.kind == "publisher"
    assert not lesswrong.author_name
    assert lesswrong.source_category == "independent_blog"


def test_reseeding_multi_author_publication_detaches_legacy_default_feed():
    roots = CURATED_SOURCES_BY_SLUG["rootsofprogress"]
    author = AuthorProfile.objects.create(
        display_name="Jason Crawford",
        normalized_name=normalize_author_name("Jason Crawford"),
        primary_domain="rootsofprogress.org",
        feed_url=roots.feed_url,
    )
    identity = AuthorIdentity.objects.create(
        author=author,
        domain="rootsofprogress.org",
        platform="web",
        profile_url="https://rootsofprogress.org/",
        feed_url=roots.feed_url,
    )

    seed_curated_sources([roots])

    author.refresh_from_db()
    identity.refresh_from_db()
    source = DiscoverySource.objects.get(feed_url=roots.feed_url)
    assert author.feed_url == ""
    assert identity.feed_url == ""
    assert source.source_category == DiscoverySource.SourceCategory.INDEPENDENT_BLOG


def test_reseeding_multi_author_publication_detaches_cross_platform_identity_feed():
    after_babel = CURATED_SOURCES_BY_SLUG["after-babel"]
    author = AuthorProfile.objects.create(
        display_name="Jon Haidt",
        normalized_name=normalize_author_name("Jon Haidt"),
        primary_domain="afterbabel.com",
    )
    identity = AuthorIdentity.objects.create(
        author=author,
        domain="substack.com",
        platform="substack",
        profile_url="https://substack.com/@jonathanhaidt",
        feed_url=after_babel.feed_url,
    )

    seed_curated_sources([after_babel])

    identity.refresh_from_db()
    assert identity.feed_url == ""
    assert identity.profile_url == "https://substack.com/@jonathanhaidt"


def test_curated_paywall_tiers_match_extraction_policy():
    for src in CURATED_SOURCES:
        decision = evaluate_extraction_policy(src.domain)
        if decision.decision == "paywall_handoff":
            expected = "handoff_paywall"
        elif decision.decision == "allowlisted_paywall":
            expected = "allowlisted_paywall"
        else:
            expected = "open"
        assert src.paywall_tier == expected, (
            f"{src.slug} ({src.domain}) has paywall_tier={src.paywall_tier}, expected={expected}"
        )

    assert CURATED_SOURCES_BY_DOMAIN["nytimes.com"].paywall_tier == "open"
    assert CURATED_SOURCES_BY_DOMAIN["stratechery.com"].paywall_tier == "open"
    assert CURATED_SOURCES_BY_DOMAIN["newyorker.com"].paywall_tier == "open"
    assert CURATED_SOURCES_BY_DOMAIN["theatlantic.com"].paywall_tier == "open"
    assert CURATED_SOURCES_BY_DOMAIN["aeon.co"].paywall_tier == "open"
    assert CURATED_SOURCES_BY_SLUG["harvard-business-review"].is_active is False


def test_seed_only_command_is_idempotent():
    out_first = StringIO()
    call_command("sync_discovery_supply", "--seed-only", stdout=out_first)

    expected_sources = len(CURATED_SOURCES)
    expected_authors = len({
        normalize_author_name(s.author_name.strip() or s.name)
        for s in CURATED_SOURCES
        if s.author_name.strip() or s.kind == "author"
    })

    assert DiscoverySource.objects.count() == expected_sources
    assert PublisherProfile.objects.count() == expected_sources
    assert AuthorProfile.objects.count() == expected_authors
    assert CatalogItem.objects.count() == 0

    # Verify spot checks on seeded records
    aeon_pub = PublisherProfile.objects.get(domain="aeon.co")
    assert aeon_pub.display_name == "Aeon"
    assert aeon_pub.feed_url == "https://aeon.co/feed.rss"

    pg_author = AuthorProfile.objects.get(primary_domain="paulgraham.com")
    assert pg_author.display_name == "Paul Graham"
    assert pg_author.normalized_name == "paul graham"

    # Run a second time: must remain 100% idempotent with zero duplicates
    out_second = StringIO()
    call_command("sync_discovery_supply", "--seed-only", stdout=out_second)
    assert DiscoverySource.objects.count() == expected_sources
    assert PublisherProfile.objects.count() == expected_sources
    assert AuthorProfile.objects.count() == expected_authors
    assert "created=0" in out_second.getvalue()


def test_seed_only_preserves_runtime_lifecycle_state():
    curated = CURATED_SOURCES_BY_SLUG["aeon"]
    DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Aeon",
        feed_url=curated.feed_url,
        site_domain="aeon.co",
        default_topics=[],
        language_hint="en",
        is_active=False,
        is_withdrawn=True,
        consecutive_failures=7,
    )

    seed_curated_sources(sources=[curated])

    source = DiscoverySource.objects.get(feed_url=curated.feed_url)
    assert source.is_active is False
    assert source.is_withdrawn is True
    assert source.consecutive_failures == 7
    assert source.default_topics == list(curated.topics)
    assert PublisherProfile.objects.get(domain="aeon.co").feed_url == curated.feed_url


def test_seed_only_does_not_overwrite_verified_author_feed():
    curated = CURATED_SOURCES_BY_SLUG["wait-but-why"]
    existing = AuthorProfile.objects.create(
        display_name="Tim Urban",
        normalized_name="tim urban",
        primary_domain="waitbutwhy.com",
        personal_website="https://waitbutwhy.com",
        feed_url="https://waitbutwhy.com/verified-custom-feed.xml",
    )

    seed_curated_sources(sources=[curated])

    existing.refresh_from_db()
    assert existing.feed_url == "https://waitbutwhy.com/verified-custom-feed.xml"


def test_scott_alexander_migration_sources_share_one_author():
    seed_curated_sources(sources=[
        CURATED_SOURCES_BY_SLUG["slate-star-codex"],
        CURATED_SOURCES_BY_SLUG["astral-codex-ten"],
    ])

    authors = list(AuthorProfile.objects.filter(normalized_name="scott alexander"))
    assert len(authors) == 1
    assert "https://slatestarcodex.com" in authors[0].same_as_urls
    assert "https://astralcodexten.com" in authors[0].same_as_urls
    assert authors[0].feed_url == "https://www.astralcodexten.com/feed"
    identity_feeds = set(authors[0].identities.values_list("feed_url", flat=True))
    assert "https://slatestarcodex.com/feed/" in identity_feeds
    assert "https://www.astralcodexten.com/feed" in identity_feeds


def test_scott_migration_seed_does_not_overwrite_unlisted_verified_feed():
    custom_feed = "https://slatestarcodex.com/verified-custom-feed.xml"
    existing = AuthorProfile.objects.create(
        display_name="Scott Alexander",
        normalized_name="scott alexander",
        primary_domain="slatestarcodex.com",
        personal_website="https://slatestarcodex.com/",
        same_as_urls=[],
        feed_url=custom_feed,
    )

    seed_curated_sources(sources=[
        CURATED_SOURCES_BY_SLUG["slate-star-codex"],
        CURATED_SOURCES_BY_SLUG["astral-codex-ten"],
    ])

    existing.refresh_from_db()
    assert existing.feed_url == custom_feed


def test_scott_migration_aliases_attach_to_preexisting_astral_profile_before_slate_seed():
    existing = AuthorProfile.objects.create(
        display_name="Scott Alexander",
        normalized_name="scott alexander",
        primary_domain="astralcodexten.com",
        personal_website="https://www.astralcodexten.com/",
        same_as_urls=[],
    )

    seed_curated_sources(sources=[
        CURATED_SOURCES_BY_SLUG["slate-star-codex"],
        CURATED_SOURCES_BY_SLUG["astral-codex-ten"],
    ])

    authors = list(AuthorProfile.objects.filter(normalized_name="scott alexander"))
    assert len(authors) == 1
    assert authors[0].id == existing.id
    assert authors[0].identity_conflict is False
    assert "https://slatestarcodex.com" in authors[0].same_as_urls
    assert "https://astralcodexten.com" in authors[0].same_as_urls


def test_seed_only_respects_limit():
    out = StringIO()
    call_command("sync_discovery_supply", "--seed-only", "--limit", "5", stdout=out)
    assert DiscoverySource.objects.count() == 5
    assert PublisherProfile.objects.count() == 5


def test_hermetic_feed_ingestion_dedup_policy_and_timeout(monkeypatch):
    # Ordinary metadata admission is independent of this exact admin block.
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "economist.com")
    selected_sources = [
        CURATED_SOURCES_BY_SLUG["aeon"],
        CURATED_SOURCES_BY_SLUG["simon-willison"],
        CURATED_SOURCES_BY_SLUG["stratechery"],
        CURATED_SOURCES_BY_SLUG["the-new-york-times"],
    ]
    feed_map = {
        CURATED_SOURCES_BY_SLUG["aeon"].feed_url: SAMPLE_AEON_RSS,
        CURATED_SOURCES_BY_SLUG["simon-willison"].feed_url: SAMPLE_SIMON_ATOM,
        CURATED_SOURCES_BY_SLUG["the-new-york-times"].feed_url: SAMPLE_NYTIMES_RSS,
        CURATED_SOURCES_BY_SLUG["stratechery"].feed_url: SAMPLE_STRATECHERY_RSS,
    }
    recorded_calls: list[tuple[str, float]] = []

    def fake_fetch(url: str, timeout: float) -> str:
        recorded_calls.append((url, timeout))
        if url not in feed_map:
            raise AssertionError(f"Unexpected live fetch attempt for {url}")
        return feed_map[url]

    # Deliberately pass a large timeout to verify clamping to <= MAX_FEED_TIMEOUT_SECONDS (8.0s)
    summary = sync_discovery_supply(
        sources=selected_sources,
        seed_only=False,
        timeout=30.0,
        http_get=fake_fetch,
    )

    assert {url for url, _ in recorded_calls} == {
        source.feed_url for source in selected_sources
    }
    assert len(recorded_calls) == 4
    assert all(timeout <= MAX_FEED_TIMEOUT_SECONDS for _, timeout in recorded_calls)
    assert summary.sources_seeded == 4
    assert summary.feeds_fetched == 4
    assert summary.feeds_skipped_inactive == 0
    assert summary.feeds_failed == 0
    assert summary.items_ingested == 4
    assert summary.items_created == 4
    assert summary.items_deduplicated == 1
    assert summary.items_skipped_policy == 1
    assert CatalogItem.objects.count() == 4
    assert CanonicalArticle.objects.filter(
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    ).count() == 4

    aeon_item = CatalogItem.objects.get(source_domain="aeon.co")
    assert aeon_item.article.word_count == aeon_item.reading_time_minutes == 0
    assert aeon_item.title == "How Deep Reading Shapes Attention"
    assert "utm_source" not in aeon_item.canonical_url
    assert aeon_item.summary == "A long-form inquiry into attention and contemplative reading."
    assert aeon_item.cover_image_url == "https://aeon.co/images/deep-reading.jpg"
    assert aeon_item.authors == [{"name": "Jane Doe", "slug": "jane-doe"}]
    assert aeon_item.is_timeless_classic is True
    # Discover V2 (2026-12-09): quality_score remains None until Jev assesses it; source prior is preserved separately
    assert aeon_item.quality_score is None
    assert aeon_item.ranking_features["source_prior"] == pytest.approx(0.96)

    simon_item = CatalogItem.objects.get(source_domain="simonwillison.net")
    assert simon_item.title == "Building Local-First AI Tools"
    assert simon_item.authors == [{"name": "Simon Willison", "slug": "simon-willison"}]

    # Re-running ingestion must be idempotent (updates, zero duplicate CatalogItems)
    second_summary = sync_discovery_supply(
        sources=selected_sources,
        seed_only=False,
        http_get=fake_fetch,
    )
    assert second_summary.items_created == 0
    assert second_summary.items_updated == 4
    assert CatalogItem.objects.count() == 4


def test_feed_fetch_failure_is_isolated_and_increments_failures():
    selected_sources = [
        CURATED_SOURCES_BY_SLUG["aeon"],
        CURATED_SOURCES_BY_SLUG["simon-willison"],
    ]

    def flaky_fetch(url: str, timeout: float) -> str:
        if "aeon.co" in url:
            raise RuntimeError("simulated timeout")
        return SAMPLE_SIMON_ATOM

    summary = sync_discovery_supply(
        sources=selected_sources,
        seed_only=False,
        http_get=flaky_fetch,
    )

    assert summary.feeds_failed == 1
    assert summary.feeds_fetched == 1
    assert summary.items_created == 1

    aeon_source = DiscoverySource.objects.get(feed_url=CURATED_SOURCES_BY_SLUG["aeon"].feed_url)
    simon_source = DiscoverySource.objects.get(
        feed_url=CURATED_SOURCES_BY_SLUG["simon-willison"].feed_url
    )
    assert aeon_source.consecutive_failures == 1
    assert aeon_source.last_polled_at is not None
    assert simon_source.consecutive_failures == 0
    assert simon_source.last_polled_at is not None


def test_management_command_live_mode_with_mocked_fetcher():
    out = StringIO()
    with patch(
        "apps.discovery.management.commands.sync_discovery_supply.default_fetch_feed",
        return_value=SAMPLE_AEON_RSS,
    ) as mock_fetch:
        call_command("sync_discovery_supply", "--limit", "1", stdout=out)

    assert mock_fetch.call_count == 1
    assert CatalogItem.objects.count() == 2
    linked = CatalogItem.objects.get(source_domain="economist.com")
    assert linked.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert linked.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    assert "items_ingested=2" in out.getvalue()


def test_owner_paywall_links_are_skipped_without_extraction_blocklist():
    mixed_rss = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Aeon</title>
    <link>https://aeon.co</link>
    <item>
      <title>FT Link Held</title>
      <link>https://markets.ft.com/content/held-1</link>
      <pubDate>Mon, 01 Dec 2026 12:00:00 GMT</pubDate>
    </item>
    <item>
      <title>WaPo Link Held</title>
      <link>https://www.washingtonpost.com/world/2026/held-2</link>
      <pubDate>Mon, 01 Dec 2026 12:05:00 GMT</pubDate>
    </item>
    <item>
      <title>WSJ Link Held</title>
      <link>https://cn.wsj.com/articles/held-3</link>
      <pubDate>Mon, 01 Dec 2026 12:10:00 GMT</pubDate>
    </item>
    <item>
      <title>New Yorker Link Admitted</title>
      <link>https://www.newyorker.com/magazine/2026/admitted-1</link>
      <pubDate>Mon, 01 Dec 2026 12:15:00 GMT</pubDate>
    </item>
    <item>
      <title>Atlantic Link Admitted</title>
      <link>https://www.theatlantic.com/ideas/archive/2026/admitted-2</link>
      <pubDate>Mon, 01 Dec 2026 12:20:00 GMT</pubDate>
    </item>
    <item>
      <title>NYT Link Admitted</title>
      <link>https://www.nytimes.com/2026/12/01/world/admitted-3.html</link>
      <pubDate>Mon, 01 Dec 2026 12:25:00 GMT</pubDate>
    </item>
    <item>
      <title>WIRED Link Admitted</title>
      <link>https://www.wired.com/story/admitted-4</link>
      <pubDate>Mon, 01 Dec 2026 12:30:00 GMT</pubDate>
    </item>
  </channel>
</rss>
"""
    aeon = CURATED_SOURCES_BY_SLUG["aeon"]
    summary = sync_discovery_supply(
        sources=[aeon],
        seed_only=False,
        http_get=lambda _url, _timeout: mixed_rss,
    )
    assert summary.items_skipped_policy == 3
    assert summary.items_created == 4
    admitted = set(CatalogItem.objects.values_list("source_domain", flat=True))
    assert admitted == {"newyorker.com", "theatlantic.com", "nytimes.com", "wired.com"}


def test_dan_luu_validation_block_seeds_and_heals_inactive_state():
    curated = CURATED_SOURCES_BY_SLUG["dan-luu"]
    seed_curated_sources(sources=[curated])

    source = DiscoverySource.objects.get(feed_url=curated.feed_url)
    assert source.is_active is False

    source.is_active = True
    source.save(update_fields=["is_active", "updated_at"])
    seed_curated_sources(sources=[curated])
    source.refresh_from_db()
    assert source.is_active is False


def test_curated_seed_assigns_category_from_publication_model():
    seed_curated_sources(sources=[
        CURATED_SOURCES_BY_SLUG["aeon"],
        CURATED_SOURCES_BY_SLUG["wait-but-why"],
        CURATED_SOURCES_BY_SLUG["after-babel"],
    ])

    assert DiscoverySource.objects.get(feed_url=CURATED_SOURCES_BY_SLUG["aeon"].feed_url).source_category == DiscoverySource.SourceCategory.TRADITIONAL_MEDIA
    assert DiscoverySource.objects.get(feed_url=CURATED_SOURCES_BY_SLUG["wait-but-why"].feed_url).source_category == DiscoverySource.SourceCategory.INDEPENDENT_BLOG
    assert DiscoverySource.objects.get(feed_url=CURATED_SOURCES_BY_SLUG["after-babel"].feed_url).source_category == DiscoverySource.SourceCategory.SUBSTACK


def test_verified_replacement_feed_withdraws_deprecated_transport():
    curated = CURATED_SOURCES_BY_SLUG["asimov-press"]
    deprecated = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Asimov Press",
        site_domain="press.asimov.com",
        feed_url="https://press.asimov.com/feed",
        is_active=True,
    )

    seed_curated_sources(sources=[curated])

    deprecated.refresh_from_db()
    replacement = DiscoverySource.objects.get(feed_url="https://www.asimov.press/feed")
    assert replacement.site_domain == "asimov.press"
    assert replacement.is_active is True
    assert deprecated.is_active is False
    assert deprecated.is_withdrawn is True

    conversation = CURATED_SOURCES_BY_SLUG["the-conversation"]
    us_edition = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="The Conversation",
        site_domain="theconversation.com",
        feed_url="https://theconversation.com/us/articles.atom",
        is_active=True,
    )
    seed_curated_sources(sources=[conversation])
    us_edition.refresh_from_db()
    assert DiscoverySource.objects.get(feed_url="https://theconversation.com/global/articles.atom").is_active is True
    assert us_edition.is_active is False
    assert us_edition.is_withdrawn is True


def test_relive_sync_replaces_stale_compound_authors_with_clean_feed_authors():
    curated = CURATED_SOURCES_BY_SLUG["aeon"]
    seed_curated_sources(sources=[curated])
    source = DiscoverySource.objects.get(feed_url=curated.feed_url)
    _, existing_url_hash = canonicalize_url("https://aeon.co/essays/example")
    article = CanonicalArticle.objects.create(
        url_hash=existing_url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_type="article",
        canonical_url="https://aeon.co/essays/example",
        source_domain="aeon.co",
        title="Example",
        authors=["Written by Samira Shackle and read by Seyan Sarvan"],
    )
    CatalogItem.objects.create(
        article=article,
        source=source,
        url_hash=existing_url_hash,
        canonical_url="https://aeon.co/essays/example",
        title="Example",
        authors=[{"name": "Written by Samira Shackle and read by Seyan Sarvan", "slug": "dirty"}],
        source_name=curated.name,
        source_domain="aeon.co",
    )

    def fetcher(url: str, timeout: float) -> str:
        return """<?xml version='1.0'?><rss version='2.0'><channel><title>Aeon</title><item><title>Example</title><link>https://aeon.co/essays/example</link><author>Written by Samira Shackle and read by Seyan Sarvan. Produced by Nicola Alexandrou.</author></item></channel></rss>"""

    sync_discovery_supply(sources=[curated], http_get=fetcher)

    item = CatalogItem.objects.get(url_hash=existing_url_hash)
    assert item.authors == [{"name": "Samira Shackle", "slug": "samira-shackle"}]


def test_replacement_feed_inherits_operator_pause_from_deprecated_transport():
    curated = CURATED_SOURCES_BY_SLUG["asimov-press"]
    deprecated = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Asimov Press",
        site_domain="press.asimov.com",
        feed_url="https://press.asimov.com/feed",
        is_active=False,
        is_withdrawn=False,
    )

    seed_curated_sources(sources=[curated])

    replacement = DiscoverySource.objects.get(feed_url="https://www.asimov.press/feed")
    deprecated.refresh_from_db()
    assert replacement.is_active is False
    assert deprecated.is_active is False
    assert deprecated.is_withdrawn is True


def test_live_sync_never_fetches_inactive_or_withdrawn_sources():
    curated = CURATED_SOURCES_BY_SLUG["dan-luu"]
    fetched_urls: list[str] = []

    def fetcher(url: str, timeout: float) -> str:
        fetched_urls.append(url)
        return SAMPLE_AEON_RSS

    summary = sync_discovery_supply(sources=[curated], http_get=fetcher)

    assert fetched_urls == []
    assert summary.feeds_fetched == 0
    assert summary.feeds_skipped_inactive == 1
    assert CatalogItem.objects.count() == 0


def test_compound_feed_bylines_are_preserved_as_multiple_authors():
    entry = {"author": "Brian Barrett, Zoë Schiffer, Manisha Krishnan"}

    assert _normalize_entry_authors(entry) == [
        {"name": "Brian Barrett", "slug": "brian-barrett"},
        {"name": "Zoë Schiffer", "slug": "zo-schiffer"},
        {"name": "Manisha Krishnan", "slug": "manisha-krishnan"},
    ]
    assert _normalize_entry_authors({"author": "WSJ Staff"}) == [
        {"name": "WSJ Staff", "slug": "wsj-staff"}
    ]


def test_catalog_byline_cleanup_strips_roles_affiliations_and_narration():
    assert _normalize_entry_authors({"author": "Sebastian Raschka, PhD"}) == [
        {"name": "Sebastian Raschka", "slug": "sebastian-raschka"}
    ]
    assert _normalize_entry_authors({"author": "Chris Ray, Research Associate, University of Colorado Boulder"}) == [
        {"name": "Chris Ray", "slug": "chris-ray"}
    ]
    assert _normalize_entry_authors({"author": "Paresh Dave, WIRED.com"}) == [
        {"name": "Paresh Dave", "slug": "paresh-dave"}
    ]
    assert _normalize_entry_authors({"author": "Beth Daley, Executive Editor and General Manager, The Conversation"}) == [
        {"name": "Beth Daley", "slug": "beth-daley"}
    ]
    assert _normalize_entry_authors({
        "author": "Written by Samira Shackle and read by Seyan Sarvan. Produced by Nicola Alexandrou."
    }) == [
        {"name": "Samira Shackle", "slug": "samira-shackle"}
    ]
    assert _normalize_entry_authors({"author": "Jan van Eijck, Rineke (L.C.) Verbrugge, and Dominik Klein"}) == [
        {"name": "Jan van Eijck", "slug": "jan-van-eijck"},
        {"name": "Rineke Verbrugge", "slug": "rineke-verbrugge"},
        {"name": "Dominik Klein", "slug": "dominik-klein"},
    ]
    assert _normalize_entry_authors({
        "author": "Written by Imogen West-Knights and read by Nikki Patel. Produced by Nicola Alexandrou."
    }) == [
        {"name": "Imogen West-Knights", "slug": "imogen-west-knights"}
    ]
    assert _normalize_entry_authors({"author": "Adam G. Arian, Senior Lecturer Accounting & Finance, Australian Catholic University"}) == [
        {"name": "Adam G. Arian", "slug": "adam-g-arian"}
    ]
    assert _normalize_entry_authors({
        "author": "Written by Imogen West-Knightsand read by Avena Mansergh-Wallace. Produced by Nicola Alexandrou."
    }) == [
        {"name": "Imogen West-Knights", "slug": "imogen-west-knights"}
    ]


def test_seed_inherits_exact_feed_lifecycle_not_personal_extraction_policy():
    major_media = [
        CURATED_SOURCES_BY_DOMAIN[d]
        for d in ("nytimes.com", "newyorker.com", "theatlantic.com", "economist.com", "bloomberg.com", "wired.com")
    ]
    assert all(s.paywall_tier == "open" and s.is_active is True for s in major_media)
    seed_curated_sources(sources=major_media)
    rows = DiscoverySource.objects.filter(feed_url__in=[s.feed_url for s in major_media])
    assert rows.count() == len(major_media)
    assert rows.filter(is_active=True).count() == len(major_media)
    paused = rows.order_by("pk").first()
    rows.filter(pk=paused.pk).update(is_active=False)
    seed_curated_sources(sources=major_media)
    assert list(rows.filter(is_active=False).values_list("pk", flat=True)) == [paused.pk]

    # Dead feed hbr.org/rss/regular seeds as inactive pending verified feed URL.
    hbr = CURATED_SOURCES_BY_SLUG["harvard-business-review"]
    seed_curated_sources(sources=[hbr])
    assert DiscoverySource.objects.get(feed_url=hbr.feed_url).is_active is False


def test_v2_supply_upsert_records_metadata_only_for_major_media_and_blocks_owner_paywall():
    from apps.discovery.supply import RawCandidateItem, _upsert_v2_candidate

    nyt_source = DiscoverySource.objects.create(
        name="The New York Times",
        feed_url="https://rss.nytimes.com/services/xml/rss/nyt/HomePage.xml",
        site_domain="nytimes.com",
        discovery_method="edge_discover_v2",
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
        is_active=True,
    )
    nyt_item, created = _upsert_v2_candidate(
        RawCandidateItem(
            url="https://www.nytimes.com/2026/12/23/world/climate-report.html",
            title="Global Climate Grid Report",
            summary="A detailed empirical report on grid decarbonization.",
            authors=["Staff Reporter"],
            word_count=0,
        ),
        source=nyt_source,
        run_date="2026-12-23",
    )
    assert created is True
    assert nyt_item is not None
    assert nyt_item.rights_state == CatalogItem.RightsState.METADATA_ONLY
    assert nyt_item.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY

    ft_source = DiscoverySource.objects.create(
        name="Financial Times",
        feed_url="https://www.ft.com/rss/home",
        site_domain="ft.com",
        discovery_method="edge_discover_v2",
        display_scope=DiscoverySource.DisplayScope.METADATA_ONLY,
        is_active=True,
    )
    ft_item, ft_created = _upsert_v2_candidate(
        RawCandidateItem(
            url="https://www.ft.com/content/owner-held-story",
            title="FT Markets Report",
            summary="Owner-held editorial paywall exclusion.",
            authors=["FT Staff"],
            word_count=0,
        ),
        source=ft_source,
        run_date="2026-12-23",
    )
    assert ft_item is None
    assert ft_created is False


def test_source_pause_migration_is_idempotent_and_keeps_operator_state():
    from importlib import import_module

    from django.apps import apps
    from django.db import connection

    pause = import_module("apps.discovery.migrations.0016_pause_restricted_discovery").pause_sources
    rows = []
    for idx, (method, domain) in enumerate(
        [
            ("edge_discover_v2", "fortune.com"),
            ("curated_directory", "newyorker.com"),
            ("curated_directory", "aeon.co"),
            ("operator", "fortune.com"),
        ]
    ):
        rows.append(
            DiscoverySource.objects.create(
                name=domain,
                feed_url=f"https://{domain}/test-{idx}",
                site_domain=domain,
                discovery_method=method,
                is_active=True,
                is_withdrawn=idx == 1,
            )
        )
    for _ in range(2):
        pause(apps, type("Editor", (), {"connection": connection}))
    for row in rows:
        row.refresh_from_db()
    assert [row.is_active for row in rows] == [False, False, True, True]
    assert rows[1].is_withdrawn



def test_curated_metadata_feed_does_not_follow_an_unenrolled_redirect():
    import httpx

    from apps.discovery.management.commands.sync_discovery_supply import default_fetch_feed

    requested = "https://enrolled.example/official.xml"
    with patch("apps.discovery.management.commands.sync_discovery_supply.httpx.get") as request:
        request.return_value = httpx.Response(302, request=httpx.Request("GET", requested),
                                              headers={"Location": "https://unrelated.example/other.xml"})
        with pytest.raises(httpx.HTTPStatusError):
            default_fetch_feed(requested)
        assert request.call_count == 1
        assert request.call_args.args == (requested,)
        assert request.call_args.kwargs["follow_redirects"] is False


def test_independent_blogs_registry_integrity_zero_paywall_zero_proxy_and_discover_parity():
    import re
    from urllib.parse import urlsplit

    from apps.discovery.metadata_policy import discover_owner_paywall_held

    catalog = load_independent_blogs_catalog()
    assert catalog["schema_version"] == 1
    assert catalog["validation_provenance"] == "live_rss_validated_2026-12-22"
    validated_at = catalog["validated_at"]
    blogs = catalog["blogs"]
    assert len(blogs) >= 1000

    forbidden_proxy_substrings = (
        "rsshub.bestblogs.dev",
        "rsshub.app",
        "wechat2rss.",
        "rss.qiaomu.ai",
        "fetchrss.com",
        "hnrss.org",
        "rssweball.top",
        "raw.githubusercontent.com",
    )
    forbidden_paywall_cdn_hosts = {"feeds.a.dj.com", "feeds.content.dowjones.io"}
    forbidden_podcast_suffixes = (
        "anchor.fm",
        "audioboom.com",
        "libsyn.com",
        "libsynpro.com",
        "podbean.com",
        "megaphone.fm",
        "simplecast.com",
        "redcircle.com",
        "fireside.fm",
        "art19.com",
        "acast.com",
        "transistor.fm",
        "buzzsprout.com",
        "omnycontent.com",
        "atp.fm",
        "twit.tv",
        "relay.fm",
        "podcasts.files.bbci.co.uk",
        "feeds.npr.org",
        "feeds.wnyc.org",
        "feed.songexploder.net",
    )
    follow_token_re = re.compile(r"feedId\s*:|userId\s*:|follow_challenge", re.I)
    podcast_text_re = re.compile(
        r"\b(?:weekly|daily|monthly|information security|history|science|tech)\s+podcast\b|\bthe podcast['’]s\b|\bhardcore history\b|\bandroid developers backstage\b|\bsong exploder\b",
        re.I,
    )

    seen_slugs: set[str] = set()
    seen_feeds: set[str] = set()
    eligible_entries = []
    for entry in blogs:
        slug = entry["slug"]
        feed_url = entry["feed_url"]
        site_url = entry["site_url"]
        domain = entry["domain"]

        assert slug not in seen_slugs
        seen_slugs.add(slug)
        assert feed_url not in seen_feeds
        seen_feeds.add(feed_url)
        assert feed_url.startswith(("http://", "https://"))
        assert site_url.startswith(("http://", "https://"))
        assert entry["language"] in {"en", "zh-Hans", "zh-Hant", "ja", "ko", "fr", "de", "es", "pt", "ru", "it"}
        assert not follow_token_re.search(entry.get("subtitle") or "")
        assert not podcast_text_re.search(entry["name"])
        assert not podcast_text_re.search(entry.get("subtitle") or "")
        assert not re.match(r"^(?:feeds?2?|rss)\.", domain, re.I), f"Feed subdomain as domain on {slug}: {domain}"
        assert "stub-feed" not in feed_url.lower()
        assert "search records found" not in entry["name"].lower()
        if entry.get("last_published_at"):
            assert entry["last_published_at"] <= validated_at

        # Zero overlap with owner paywall domains & paywall CDN aliases
        assert not discover_owner_paywall_held(domain)
        assert not discover_owner_paywall_held(feed_url)
        assert not discover_owner_paywall_held(site_url)

        feed_host = (urlsplit(feed_url).hostname or "").lower()
        site_host = (urlsplit(site_url).hostname or "").lower()
        assert domain not in forbidden_paywall_cdn_hosts
        assert feed_host not in forbidden_paywall_cdn_hosts
        assert site_host not in forbidden_paywall_cdn_hosts

        # Zero third-party proxy hosts
        for forbidden in forbidden_proxy_substrings:
            assert forbidden not in feed_host, f"Proxy host {feed_host} leaked on {slug}"
            assert forbidden not in site_host, f"Proxy host {site_host} leaked on {slug}"

        # Zero audio-only podcast hosting CDN domains
        for suffix in forbidden_podcast_suffixes:
            assert domain != suffix and not domain.endswith(f".{suffix}")
            assert feed_host != suffix and not feed_host.endswith(f".{suffix}")

        if entry.get("discover_eligible"):
            eligible_entries.append(entry)

    # 1:1 parity between JSON discover_eligible entries and Django CURATED_SOURCES expansion
    assert len(INDEPENDENT_BLOG_CURATED_SOURCES) == len(eligible_entries)
    assert 350 <= len(INDEPENDENT_BLOG_CURATED_SOURCES) <= 400
    assert {s.slug for s in INDEPENDENT_BLOG_CURATED_SOURCES} == {e["slug"] for e in eligible_entries}
    for src in INDEPENDENT_BLOG_CURATED_SOURCES:
        assert src.slug in CURATED_SOURCES_BY_SLUG
        assert src.feed_url.startswith("https://")
        assert src.paywall_tier == "open"
        assert src.source_category == "independent_blog"
        assert src.language in {"en", "zh-Hans"}

    # Seeding admitted independent blogs assigns INDEPENDENT_BLOG category without fabricating AuthorProfile rows
    sample = list(INDEPENDENT_BLOG_CURATED_SOURCES[:3])
    seed_curated_sources(sample)
    assert AuthorProfile.objects.count() == 0
    for src in sample:
        row = DiscoverySource.objects.get(feed_url=src.feed_url)
        assert row.source_category == DiscoverySource.SourceCategory.INDEPENDENT_BLOG
        assert row.language_hint == src.language
        assert row.is_active is True


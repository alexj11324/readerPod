"""Contract and unit tests for GET /v1/discover/catalog/directory-authority."""

from __future__ import annotations

import hashlib
import json
from datetime import timedelta

import pytest
from django.utils import timezone
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.catalog_sync_api import router as catalog_sync_router
from apps.discovery.models import (
    ArticleDecision,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    PublisherProfile,
)
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db

WORKER_SECRET = "test-directory-authority-worker-secret"
AUTH_HEADERS = {"X-Worker-Secret": WORKER_SECRET}


@pytest.fixture
def authority_client(monkeypatch, db):
    monkeypatch.setenv("WORKER_SHARED_SECRET", WORKER_SECRET)
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, request, token: None)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_directory_authority_api")
    test_api.add_router("/discover", catalog_sync_router)
    return TestClient(test_api)


def _create_public_catalog_item(
    *,
    source: DiscoverySource | None,
    url: str,
    title: str,
    source_domain: str,
    published_at,
    discovered_at=None,
    quality_score: float | None = None,
    detected_language: str = "en",
    topics: list[str] | None = None,
    content_kind: str = CatalogItem.ContentKind.ARTICLE,
    is_suppressed: bool = False,
    is_dead_link: bool = False,
    triage_action: str = CatalogItem.TriageAction.PASS,
    rights_state: str = CatalogItem.RightsState.METADATA_ONLY,
) -> CatalogItem:
    url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
    article = CanonicalArticle.objects.create(
        canonical_url=url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        source_domain=source_domain,
        title=title,
        detected_language=detected_language,
        published_at=published_at,
    )
    return CatalogItem.objects.create(
        article=article,
        source=source,
        canonical_url=url,
        url_hash=url_hash,
        title=title,
        source_name=source.name if source else source_domain,
        source_domain=source_domain,
        detected_language=detected_language,
        topics=topics or [],
        published_at=published_at,
        discovered_at=discovered_at or timezone.now(),
        quality_score=quality_score,
        content_kind=content_kind,
        rights_state=rights_state,
        triage_action=triage_action,
        is_suppressed=is_suppressed,
        is_dead_link=is_dead_link,
    )


def test_directory_authority_fail_closed_auth(authority_client, monkeypatch):
    # Missing secret header -> 401
    resp_missing = authority_client.get("/discover/catalog/directory-authority")
    assert resp_missing.status_code == 401

    # Wrong secret -> 401
    resp_wrong = authority_client.get(
        "/discover/catalog/directory-authority",
        headers={"X-Worker-Secret": "wrong-secret"},
    )
    assert resp_wrong.status_code == 401

    # Valid secret carrying forwarded user context -> rejected (service-only endpoint)
    resp_user_proxied = authority_client.get(
        "/discover/catalog/directory-authority",
        headers={
            "X-Worker-Secret": WORKER_SECRET,
            "X-ReaderPod-Api-User-Id": "user_12345",
        },
    )
    assert resp_user_proxied.status_code == 401

    # Missing server-side WORKER_SHARED_SECRET -> fail closed even with header
    monkeypatch.delenv("WORKER_SHARED_SECRET", raising=False)
    resp_unconfigured = authority_client.get(
        "/discover/catalog/directory-authority",
        headers=AUTH_HEADERS,
    )
    assert resp_unconfigured.status_code == 401

    # Restore secret -> 200 empty valid contract
    monkeypatch.setenv("WORKER_SHARED_SECRET", WORKER_SECRET)
    resp_ok = authority_client.get(
        "/discover/catalog/directory-authority",
        headers=AUTH_HEADERS,
    )
    assert resp_ok.status_code == 200
    assert resp_ok.headers.get("Cache-Control") == "private, no-store"
    payload = resp_ok.json()
    assert set(payload.keys()) == {"generated_at", "sources", "writers"}
    assert payload["generated_at"].endswith("Z")
    assert payload["sources"] == []
    assert payload["writers"] == []


def test_directory_authority_aggregates_real_signals_and_enforces_exclusions(authority_client):
    now = timezone.now()

    # Create users with recognizable PII to verify zero PII leakage in response.
    user_a = UserProfile.objects.create(
        clerk_user_id="clerk_secret_user_alpha",
        email="alpha.private@readerpod.test",
    )
    user_b = UserProfile.objects.create(
        clerk_user_id="clerk_secret_user_beta",
        email="beta.private@readerpod.test",
    )
    user_c = UserProfile.objects.create(
        clerk_user_id="clerk_secret_user_gamma",
        email="gamma.private@readerpod.test",
    )

    # 1. High-authority DiscoverySource with PublisherProfile, CatalogItems, ArticleDecision fallback,
    #    ExternalTrendSignals, PlatformEngagementSignal, and >= 2 active FeedSubscriptions.
    top_source = DiscoverySource.objects.create(
        name="Systems Weekly",
        feed_url="https://systems.example.org/feed.xml",
        site_domain="systems.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        default_topics=["software-engineering"],
        language_hint="en",
        is_active=True,
        is_withdrawn=False,
        consecutive_failures=0,
    )
    PublisherProfile.objects.create(
        domain="systems.example.org",
        display_name="Systems Weekly",
        brand_description="Independent essays on distributed systems and storage engines.",
    )

    item_recent_1 = _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/wal-internals",
        title="WAL Internals",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=2),
        quality_score=0.90,
        detected_language="zh-CN",
        topics=["databases", "ai"],
    )
    # Second recent item has NULL CatalogItem.quality_score but a completed ArticleDecision (0.80)
    # and a failed decision (0.10, must be ignored).
    item_recent_2 = _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/consensus-notes",
        title="Consensus Notes",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=5),
        quality_score=None,
        detected_language="zh-Hans",
        topics=["systems"],
    )
    ArticleDecision.objects.create(
        catalog_item=item_recent_2,
        idempotency_key="dec-completed-1",
        content_hash="a" * 64,
        evidence_hash="b" * 64,
        composite_score=0.80,
        status=ArticleDecision.DecisionStatus.COMPLETED,
    )
    ArticleDecision.objects.create(
        catalog_item=item_recent_2,
        idempotency_key="dec-failed-1",
        content_hash="a" * 64,
        evidence_hash="c" * 64,
        composite_score=0.10,
        status=ArticleDecision.DecisionStatus.FAILED,
    )
    # Third item in 30d window (not 7d) with quality_score=0.70 -> avg over 30d = (0.90+0.80+0.70)/3 = 0.80
    item_month = _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/btree-pages",
        title="B-Tree Pages",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=15),
        quality_score=0.70,
        detected_language="en",
        topics=["databases"],
    )
    # Old item (> 30d) must NOT count in 7d, 30d, or 30d avg_quality_score
    _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/old-archive",
        title="Old Archive",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=45),
        quality_score=0.10,
        detected_language="en",
    )
    # Suppressed, dead, triage-suppressed, and withdrawn items MUST be excluded
    suppressed_item = _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/suppressed",
        title="Suppressed",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=1),
        quality_score=0.20,
        is_suppressed=True,
    )
    _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/dead",
        title="Dead Link",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=1),
        quality_score=0.20,
        is_dead_link=True,
    )
    _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/triage-suppressed",
        title="Triage Suppressed",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=1),
        quality_score=0.20,
        triage_action=CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER,
    )
    _create_public_catalog_item(
        source=top_source,
        url="https://systems.example.org/posts/withdrawn",
        title="Withdrawn",
        source_domain="systems.example.org",
        published_at=now - timedelta(days=1),
        quality_score=0.20,
        rights_state=CatalogItem.RightsState.WITHDRAWN,
    )

    # Trend signals: 2 within 30d on active items, 1 stale (>30d), 1 on suppressed item
    ExternalTrendSignal.objects.create(
        catalog_item=item_recent_1,
        provider="hacker_news",
        external_item_id="hn-1",
        external_score=420,
        captured_at=now - timedelta(days=2),
    )
    ExternalTrendSignal.objects.create(
        catalog_item=item_month,
        provider="hacker_news",
        external_item_id="hn-2",
        external_score=180,
        captured_at=now - timedelta(days=14),
    )
    ExternalTrendSignal.objects.create(
        catalog_item=item_recent_1,
        provider="hacker_news",
        external_item_id="hn-stale",
        external_score=300,
        captured_at=now - timedelta(days=40),
    )
    ExternalTrendSignal.objects.create(
        catalog_item=suppressed_item,
        provider="hacker_news",
        external_item_id="hn-suppressed",
        external_score=300,
        captured_at=now - timedelta(days=1),
    )
    PlatformEngagementSignal.objects.create(
        catalog_item=item_recent_1,
        window_bucket=PlatformEngagementSignal.WindowBucket.DAYS_7,
        decayed_score=12.5,
        meets_min_threshold=True,
        computed_at=now - timedelta(days=1),
    )

    # Matching FeedSource with 2 ACTIVE + 1 PAUSED subscriptions -> active_subscribers == 2
    matching_fs = FeedSource.objects.create(
        canonical_feed_url="https://www.systems.example.org/feed.xml/",
        title="Systems Weekly RSS",
        site_url="https://systems.example.org",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=matching_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_b, feed=matching_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_c, feed=matching_fs, status=FeedSubscription.Status.PAUSED)

    # 2. Healthy DiscoverySource with RSSHub transport and only 1 subscriber -> active_subscribers must be None
    rsshub_source = DiscoverySource.objects.create(
        name="GitHub Daily Trending",
        feed_url="rsshub://github/trending/daily/any",
        site_domain="github.com",
        source_kind=DiscoverySource.SourceKind.RSS,
        default_topics=["open-source"],
        language_hint="en",
        is_active=True,
        is_withdrawn=False,
        consecutive_failures=2,  # < 3 is still healthy
    )
    one_sub_fs = FeedSource.objects.create(
        canonical_feed_url="rsshub://github/trending/daily/any",
        title="GitHub Trending",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=one_sub_fs, status=FeedSubscription.Status.ACTIVE)

    # 3. Standalone community FeedSource with >= 2 active subscriptions -> included!
    community_fs = FeedSource.objects.create(
        canonical_feed_url="https://indie.example.net/rss.xml",
        title="Indie Engineering Notes",
        site_url="https://indie.example.net",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=community_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_b, feed=community_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_c, feed=community_fs, status=FeedSubscription.Status.ACTIVE)

    # 4. Excluded sources:
    # 4a. Unhealthy DiscoverySource (consecutive_failures == 3)
    DiscoverySource.objects.create(
        name="Failing Blog",
        feed_url="https://failing.example.org/feed.xml",
        site_domain="failing.example.org",
        is_active=True,
        is_withdrawn=False,
        consecutive_failures=3,
    )
    # 4b. Withdrawn DiscoverySource (even with >= 2 FeedSubscriptions!)
    DiscoverySource.objects.create(
        name="Withdrawn Blog",
        feed_url="https://withdrawn.example.org/feed.xml",
        site_domain="withdrawn.example.org",
        is_active=True,
        is_withdrawn=True,
        consecutive_failures=0,
    )
    withdrawn_fs = FeedSource.objects.create(
        canonical_feed_url="https://withdrawn.example.org/feed.xml",
        title="Withdrawn Blog",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=withdrawn_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_b, feed=withdrawn_fs, status=FeedSubscription.Status.ACTIVE)

    # 4c. Inactive DiscoverySource
    DiscoverySource.objects.create(
        name="Paused Source",
        feed_url="https://paused.example.org/feed.xml",
        site_domain="paused.example.org",
        is_active=False,
        is_withdrawn=False,
        consecutive_failures=0,
    )
    # 4d. Owner-paywalled domain (ft.com from discover_owner_paywall.json) in both DiscoverySource & FeedSource
    DiscoverySource.objects.create(
        name="FT Feed",
        feed_url="https://www.ft.com/rss/home",
        site_domain="ft.com",
        is_active=True,
        is_withdrawn=False,
        consecutive_failures=0,
    )
    paywalled_fs = FeedSource.objects.create(
        canonical_feed_url="https://markets.ft.com/rss/markets",
        title="FT Markets",
        site_url="https://ft.com",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=paywalled_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_b, feed=paywalled_fs, status=FeedSubscription.Status.ACTIVE)

    # 4e. FeedSource with only 1 active subscriber (Zone B private threshold!)
    private_single_fs = FeedSource.objects.create(
        canonical_feed_url="https://single-user.example.org/feed.xml",
        title="Single User Feed",
        site_url="https://single-user.example.org",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=private_single_fs, status=FeedSubscription.Status.ACTIVE)

    # 4f. Unhealthy FeedSource (consecutive_failures >= 3) with >= 2 subscribers
    unhealthy_fs = FeedSource.objects.create(
        canonical_feed_url="https://broken-community.example.org/feed.xml",
        title="Broken Community Feed",
        consecutive_failures=3,
    )
    FeedSubscription.objects.create(user=user_a, feed=unhealthy_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_b, feed=unhealthy_fs, status=FeedSubscription.Status.ACTIVE)

    # 4g. Tokenized private FeedSource URL with >= 2 subscribers
    tokenized_fs = FeedSource.objects.create(
        canonical_feed_url="https://private-mail.example.org/feed.xml?token=supersecret99",
        title="Tokenized Private Feed",
        consecutive_failures=0,
    )
    FeedSubscription.objects.create(user=user_a, feed=tokenized_fs, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=user_b, feed=tokenized_fs, status=FeedSubscription.Status.ACTIVE)

    # 4h. Non-subscribable internal HN_API DiscoverySource
    DiscoverySource.objects.create(
        name="Hacker News API",
        feed_url="https://hacker-news.firebaseio.com/v0/topstories.json",
        site_domain="news.ycombinator.com",
        source_kind=DiscoverySource.SourceKind.HN_API,
        is_active=True,
        is_withdrawn=False,
        consecutive_failures=0,
    )

    resp = authority_client.get("/discover/catalog/directory-authority", headers=AUTH_HEADERS)
    assert resp.status_code == 200, resp.content
    raw_text = json.dumps(resp.json())

    # Zero private user PII anywhere in payload
    for pii_marker in (
        "clerk_secret_user_alpha",
        "clerk_secret_user_beta",
        "clerk_secret_user_gamma",
        "alpha.private@readerpod.test",
        "beta.private@readerpod.test",
        "gamma.private@readerpod.test",
        "supersecret99",
    ):
        assert pii_marker not in raw_text

    sources = resp.json()["sources"]
    returned_urls = [s["feed_url"] for s in sources]
    assert returned_urls == [
        top_source.feed_url,
        community_fs.canonical_feed_url,
        rsshub_source.feed_url,
    ]

    # Verify top_source exact real metrics
    top = sources[0]
    assert top["site_domain"] == "systems.example.org"
    assert top["site_url"] == "https://systems.example.org"
    assert top["title"] == "Systems Weekly"
    assert top["subtitle"] == "Independent essays on distributed systems and storage engines."
    assert top["language"] == "zh-Hans"  # 2 zh-Hans/zh-CN items vs 1 en item
    assert "software-engineering" in top["topics"]
    assert "databases" in top["topics"]
    assert "engineering" in top["categories"]
    assert "ai-tech" in top["categories"]
    assert top["source_kind"] == "feed"
    assert top["transport"] == "direct_rss"
    assert top["avg_quality_score"] == pytest.approx(0.8, abs=1e-4)
    assert top["recent_posts_7d"] == 2
    assert top["recent_posts_30d"] == 3
    assert top["last_published_at"] is not None and top["last_published_at"].endswith("Z")
    assert top["trend_hits_30d"] == 2
    assert top["active_subscribers"] == 2
    assert 0.0 < top["authority_score"] <= 100.0

    # Verify standalone community FeedSource: real subscriber count, zero fabricated quality/posts
    community = sources[1]
    assert community["site_domain"] == "indie.example.net"
    assert community["title"] == "Indie Engineering Notes"
    assert community["subtitle"] == ""
    assert community["transport"] == "direct_rss"
    assert community["avg_quality_score"] is None
    assert community["recent_posts_7d"] == 0
    assert community["recent_posts_30d"] == 0
    assert community["last_published_at"] is None
    assert community["trend_hits_30d"] == 0
    assert community["active_subscribers"] == 3
    assert community["authority_score"] > 0.0

    # Verify RSSHub source: transport == rsshub, 1 subscriber suppressed to None, zero fabricated score
    rsshub = sources[2]
    assert rsshub["transport"] == "rsshub"
    assert rsshub["source_kind"] == "channel"
    assert rsshub["active_subscribers"] is None
    assert rsshub["avg_quality_score"] is None
    assert rsshub["recent_posts_7d"] == 0
    assert rsshub["recent_posts_30d"] == 0
    assert rsshub["last_published_at"] is None
    assert rsshub["trend_hits_30d"] == 0
    assert rsshub["authority_score"] == 0.0

    # Verify ordering: authority_score DESC
    assert top["authority_score"] > community["authority_score"] > rsshub["authority_score"]


def test_directory_authority_writers_aggregation_and_exclusions(authority_client):
    now = timezone.now()

    PublisherProfile.objects.create(
        domain="essays.example.io",
        display_name="Essays Journal",
        brand_description="Long-form independent writing.",
    )

    # 1. Verified author with direct feed_url, real bio, recent high-quality articles
    writer_top = AuthorProfile.objects.create(
        display_name="Ada Lin",
        normalized_name="ada lin",
        bio="Distributed systems researcher and essayist.",
        personal_website="https://adalin.example.io",
        primary_domain="essays.example.io",
        feed_url="https://adalin.example.io/feed.xml",
        identity_conflict=False,
        article_count=18,
        verified_at=now - timedelta(days=5),
    )
    ci_top = _create_public_catalog_item(
        source=None,
        url="https://essays.example.io/ada/modern-storage",
        title="Modern Storage",
        source_domain="essays.example.io",
        published_at=now - timedelta(days=3),
        quality_score=0.92,
        detected_language="en",
        topics=["software-engineering", "databases"],
    )
    AuthorArticle.objects.create(
        author=writer_top,
        canonical_url=ci_top.canonical_url,
        url_hash=ci_top.url_hash,
        title=ci_top.title,
        source_domain="essays.example.io",
        source_name="Essays Journal",
        published_at=ci_top.published_at,
        catalog_item=ci_top,
    )

    # 2. Verified author with empty AuthorProfile.feed_url, resolved via AuthorIdentity.rsshub_route
    writer_rsshub = AuthorProfile.objects.create(
        display_name="Kenji Sato",
        normalized_name="kenji sato",
        bio="",
        primary_domain="zenn.example.jp",
        feed_url="",
        identity_conflict=False,
        article_count=6,
    )
    AuthorIdentity.objects.create(
        author=writer_rsshub,
        domain="zenn.example.jp",
        platform="web",
        profile_url="https://zenn.example.jp/kenji",
        rsshub_route="/zenn/user/kenji",
        feed_url="",
        verified_at=now - timedelta(days=2),
    )
    AuthorArticle.objects.create(
        author=writer_rsshub,
        canonical_url="https://zenn.example.jp/kenji/articles/1",
        url_hash=hashlib.sha256(b"https://zenn.example.jp/kenji/articles/1").hexdigest(),
        title="Async Rust Patterns",
        source_domain="zenn.example.jp",
        source_name="Zenn Notes",
        published_at=None,  # Honest null publish date -> must stay None
    )

    # 3. Excluded authors:
    # 3a. identity_conflict=True
    AuthorProfile.objects.create(
        display_name="Ambiguous Name",
        normalized_name="ambiguous name",
        primary_domain="conflict.example.org",
        feed_url="https://conflict.example.org/rss.xml",
        identity_conflict=True,
        article_count=25,
    )
    # 3b. Missing both AuthorProfile.feed_url and AuthorIdentity feed/rsshub_route
    AuthorProfile.objects.create(
        display_name="No Feed Writer",
        normalized_name="no feed writer",
        primary_domain="nofeed.example.org",
        feed_url="",
        identity_conflict=False,
        article_count=12,
    )
    # 3c. article_count == 0
    AuthorProfile.objects.create(
        display_name="Zero Articles Writer",
        normalized_name="zero articles writer",
        primary_domain="zero.example.org",
        feed_url="https://zero.example.org/rss.xml",
        identity_conflict=False,
        article_count=0,
    )
    # 3d. Owner-paywalled primary_domain (ft.com)
    AuthorProfile.objects.create(
        display_name="FT Columnist",
        normalized_name="ft columnist",
        primary_domain="ft.com",
        feed_url="https://www.ft.com/rss/columnist",
        identity_conflict=False,
        article_count=30,
    )

    resp = authority_client.get("/discover/catalog/directory-authority", headers=AUTH_HEADERS)
    assert resp.status_code == 200, resp.content
    writers = resp.json()["writers"]
    assert [w["name"] for w in writers] == ["Ada Lin", "Kenji Sato"]

    ada = writers[0]
    assert ada["id"] == str(writer_top.id)
    assert ada["domain"] == "essays.example.io"
    assert ada["publication"] == "Essays Journal"
    assert ada["bio"] == "Distributed systems researcher and essayist."
    assert ada["feed_url"] == "https://adalin.example.io/feed.xml"
    assert ada["site_url"] == "https://adalin.example.io"
    assert ada["language"] == "en"
    assert "writers" in ada["categories"]
    assert "engineering" in ada["categories"]
    assert "software-engineering" in ada["topics"]
    assert ada["article_count"] == 18
    assert ada["recent_posts_30d"] == 1
    assert ada["last_published_at"] is not None and ada["last_published_at"].endswith("Z")
    assert 0.0 < ada["authority_score"] <= 100.0

    kenji = writers[1]
    assert kenji["id"] == str(writer_rsshub.id)
    assert kenji["domain"] == "zenn.example.jp"
    assert kenji["publication"] == "Zenn Notes"
    assert kenji["bio"] == ""
    assert kenji["feed_url"] == "rsshub://zenn/user/kenji"
    assert kenji["site_url"] == "https://zenn.example.jp/kenji"
    assert kenji["language"] == ""
    assert kenji["categories"] == ["writers"]
    assert kenji["topics"] == []
    assert kenji["article_count"] == 6
    assert kenji["recent_posts_30d"] == 0
    assert kenji["last_published_at"] is None
    assert ada["authority_score"] > kenji["authority_score"]


def test_directory_authority_zero_fabricated_null_metrics_and_limits(authority_client):
    now = timezone.now()

    for idx in range(3):
        src = DiscoverySource.objects.create(
            name=f"Bare Source {idx}",
            feed_url=f"https://bare{idx}.example.org/feed.xml",
            site_domain=f"bare{idx}.example.org",
            language_hint="fr",
            is_active=True,
            is_withdrawn=False,
            consecutive_failures=0,
        )
        # Give bare2 one recent article without quality_score or published_at
        if idx == 2:
            _create_public_catalog_item(
                source=src,
                url="https://bare2.example.org/no-pubdate",
                title="No Publish Date Post",
                source_domain="bare2.example.org",
                published_at=None,
                discovered_at=now - timedelta(days=1),
                quality_score=None,
                detected_language="fr",
            )

    for idx in range(3):
        AuthorProfile.objects.create(
            display_name=f"Writer {idx}",
            normalized_name=f"writer {idx}",
            primary_domain=f"writer{idx}.example.org",
            feed_url=f"https://writer{idx}.example.org/rss.xml",
            identity_conflict=False,
            article_count=idx + 1,
        )

    # Full response verifies zero fabrication for bare sources
    resp_all = authority_client.get("/discover/catalog/directory-authority", headers=AUTH_HEADERS)
    assert resp_all.status_code == 200
    all_sources = resp_all.json()["sources"]
    assert len(all_sources) == 3

    by_domain = {s["site_domain"]: s for s in all_sources}
    bare0 = by_domain["bare0.example.org"]
    assert bare0["subtitle"] == ""
    assert bare0["avg_quality_score"] is None
    assert bare0["recent_posts_7d"] == 0
    assert bare0["recent_posts_30d"] == 0
    assert bare0["last_published_at"] is None
    assert bare0["trend_hits_30d"] == 0
    assert bare0["active_subscribers"] is None
    assert bare0["authority_score"] == 0.0
    assert bare0["language"] == "fr"

    # bare2 had 1 item with published_at=None & quality_score=None:
    # recent counts reflect real discovered_at fallback, while last_published_at & avg_quality_score remain honest None!
    bare2 = by_domain["bare2.example.org"]
    assert bare2["avg_quality_score"] is None
    assert bare2["last_published_at"] is None
    assert bare2["recent_posts_7d"] == 1
    assert bare2["recent_posts_30d"] == 1
    assert bare2["active_subscribers"] is None

    # Explicit limits cap cleanly
    resp_limited = authority_client.get(
        "/discover/catalog/directory-authority?limit=2&writers_limit=1",
        headers=AUTH_HEADERS,
    )
    assert resp_limited.status_code == 200
    limited = resp_limited.json()
    assert len(limited["sources"]) == 2
    assert len(limited["writers"]) == 1
    assert limited["writers"][0]["name"] == "Writer 2"

    # Out-of-bounds limits clamp safely without erroring
    resp_clamped = authority_client.get(
        "/discover/catalog/directory-authority?limit=9999&writers_limit=9999",
        headers=AUTH_HEADERS,
    )
    assert resp_clamped.status_code == 200
    assert len(resp_clamped.json()["sources"]) == 3
    assert len(resp_clamped.json()["writers"]) == 3


def test_directory_authority_source_kinds_aggregator_trends_and_writer_decision_fallback(
    authority_client,
):
    now = timezone.now()

    # Substack newsletter source
    substack_src = DiscoverySource.objects.create(
        name="Macro Letters",
        feed_url="https://macroletters.substack.com/feed",
        site_domain="macroletters.substack.com",
        source_kind=DiscoverySource.SourceKind.SUBSTACK_CURATED,
        source_category=DiscoverySource.SourceCategory.SUBSTACK,
        default_topics=["economics"],
    )
    # Podcast source
    podcast_src = DiscoverySource.objects.create(
        name="Deep Audio Show",
        feed_url="https://deepaudio.example.org/podcast.xml",
        site_domain="deepaudio.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.PODCAST_EPISODES,
        default_topics=["science"],
    )
    # Dedicated independent blog whose article also trended via HN_API aggregator
    hn_src = DiscoverySource.objects.create(
        name="HN API",
        feed_url="https://hacker-news.firebaseio.com/v0/topstories.json",
        site_domain="news.ycombinator.com",
        source_kind=DiscoverySource.SourceKind.HN_API,
    )
    indie_src = DiscoverySource.objects.create(
        name="Solo Engineer",
        feed_url="https://soloeng.example.dev/rss.xml",
        site_domain="soloeng.example.dev",
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
        default_topics=["engineering"],
    )
    solo_author = AuthorProfile.objects.create(
        display_name="Solo Engineer",
        normalized_name="solo engineer",
        primary_domain="soloeng.example.dev",
        feed_url="https://soloeng.example.dev/rss.xml",
        identity_conflict=False,
        article_count=4,
    )
    # Aggregator item on HN_API attributing trend hit to soloeng.example.dev
    hn_item = _create_public_catalog_item(
        source=hn_src,
        url="https://soloeng.example.dev/posts/zero-copy",
        title="Zero-Copy Networking",
        source_domain="soloeng.example.dev",
        published_at=now - timedelta(days=2),
        quality_score=None,
    )
    ExternalTrendSignal.objects.create(
        catalog_item=hn_item,
        provider="hacker_news",
        external_item_id="hn-agg-1",
        external_score=510,
        captured_at=now - timedelta(days=2),
    )
    # Attach ArticleDecision to hn_item and link AuthorArticle -> writer gets ArticleDecision fallback score!
    ArticleDecision.objects.create(
        catalog_item=hn_item,
        idempotency_key="dec-writer-fallback-1",
        content_hash="d" * 64,
        evidence_hash="e" * 64,
        composite_score=0.95,
        status=ArticleDecision.DecisionStatus.COMPLETED,
    )
    AuthorArticle.objects.create(
        author=solo_author,
        canonical_url=hn_item.canonical_url,
        url_hash=hn_item.url_hash,
        title=hn_item.title,
        source_domain="soloeng.example.dev",
        source_name="Solo Engineer",
        published_at=hn_item.published_at,
        catalog_item=hn_item,
    )

    resp = authority_client.get("/discover/catalog/directory-authority", headers=AUTH_HEADERS)
    assert resp.status_code == 200, resp.content
    body = resp.json()

    sources_by_url = {s["feed_url"]: s for s in body["sources"]}
    assert sources_by_url[substack_src.feed_url]["source_kind"] == "newsletter"
    assert "finance" in sources_by_url[substack_src.feed_url]["categories"]

    assert sources_by_url[podcast_src.feed_url]["source_kind"] == "podcast"
    assert "podcasts" in sources_by_url[podcast_src.feed_url]["categories"]

    assert sources_by_url[indie_src.feed_url]["source_kind"] == "writer"
    assert "writers" in sources_by_url[indie_src.feed_url]["categories"]
    assert sources_by_url[indie_src.feed_url]["trend_hits_30d"] == 1

    assert len(body["writers"]) == 1
    writer = body["writers"][0]
    assert writer["name"] == "Solo Engineer"
    # Quality component from ArticleDecision (0.95 * 40 = 38) + recency + volume + depth > 50
    assert writer["authority_score"] > 50.0


def test_directory_authority_mounted_at_v1_url(client, monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", WORKER_SECRET)
    resp_unauth = client.get("/v1/discover/catalog/directory-authority")
    assert resp_unauth.status_code == 401

    resp_ok = client.get(
        "/v1/discover/catalog/directory-authority",
        HTTP_X_WORKER_SECRET=WORKER_SECRET,
    )
    assert resp_ok.status_code == 200
    payload = resp_ok.json()
    assert set(payload.keys()) == {"generated_at", "sources", "writers"}


def test_directory_authority_uses_indexed_publisher_lookup_and_consolidated_catalog_scans(
    authority_client,
):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.discovery.directory_authority import SOURCE_TOPICS_SAMPLE_LIMIT

    now = timezone.now()

    recent_src = DiscoverySource.objects.create(
        name="Fast Systems",
        feed_url="https://fastsystems.example.org/rss.xml",
        site_domain="fastsystems.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        language_hint="en",
        is_active=True,
        is_withdrawn=False,
    )
    archive_only_src = DiscoverySource.objects.create(
        name="Archive Essays",
        feed_url="https://archiveessays.example.org/rss.xml",
        site_domain="archiveessays.example.org",
        source_kind=DiscoverySource.SourceKind.RSS,
        language_hint="en",
        is_active=True,
        is_withdrawn=False,
    )
    PublisherProfile.objects.create(
        domain="fastsystems.example.org",
        display_name="Fast Systems",
        brand_description="Systems engineering essays.",
    )
    PublisherProfile.objects.create(
        domain="www.archiveessays.example.org",
        display_name="Archive Essays",
        brand_description="Historical Japanese essays.",
    )

    _create_public_catalog_item(
        source=recent_src,
        url="https://fastsystems.example.org/p1",
        title="Query Plans",
        source_domain="fastsystems.example.org",
        published_at=now - timedelta(days=2),
        quality_score=0.92,
        detected_language="en",
        topics=["databases", "engineering"],
    )
    _create_public_catalog_item(
        source=recent_src,
        url="https://fastsystems.example.org/p2",
        title="Empty Topics Post",
        source_domain="fastsystems.example.org",
        published_at=now - timedelta(days=3),
        quality_score=0.88,
        detected_language="en",
        topics=[],
    )
    # Older (>30d) item to verify all-time dominant language fallback without an extra SQL scan.
    _create_public_catalog_item(
        source=archive_only_src,
        url="https://archiveessays.example.org/old",
        title="Old Essay",
        source_domain="archiveessays.example.org",
        published_at=now - timedelta(days=90),
        discovered_at=now - timedelta(days=90),
        quality_score=0.80,
        detected_language="ja",
        topics=["history"],
    )

    with CaptureQueriesContext(connection) as ctx:
        resp = authority_client.get("/discover/catalog/directory-authority", headers=AUTH_HEADERS)

    assert resp.status_code == 200, resp.content
    sources_by_domain = {s["site_domain"]: s for s in resp.json()["sources"]}
    assert sources_by_domain["fastsystems.example.org"]["subtitle"] == "Systems engineering essays."
    assert sources_by_domain["fastsystems.example.org"]["avg_quality_score"] == pytest.approx(0.9)
    assert sources_by_domain["fastsystems.example.org"]["recent_posts_7d"] == 2
    assert sources_by_domain["fastsystems.example.org"]["topics"] == ["databases", "engineering"]
    assert sources_by_domain["archiveessays.example.org"]["subtitle"] == "Historical Japanese essays."
    assert sources_by_domain["archiveessays.example.org"]["language"] == "ja"
    assert sources_by_domain["archiveessays.example.org"]["recent_posts_30d"] == 0

    sql_list = [q["sql"].lower() for q in ctx.captured_queries]
    publisher_queries = [sql for sql in sql_list if "discovery_publisher_profile" in sql]
    assert len(publisher_queries) == 1
    assert "lower(" not in publisher_queries[0], (
        f"PublisherProfile lookup must use indexed domain__in, not LOWER(): {publisher_queries[0]}"
    )

    # All 30d items already have quality_score -> ArticleDecision fallback query must be skipped.
    assert not any("discovery_article_decision" in sql for sql in sql_list)

    # Direct CatalogItem scans consolidated to 1 aggregate + 1 tightly bounded topics sample.
    direct_catalog_queries = [
        sql for sql in sql_list if 'from "discovery_catalog_item"' in sql
    ]
    assert len(direct_catalog_queries) == 2, (
        f"Expected 2 consolidated CatalogItem queries, got {len(direct_catalog_queries)}: {direct_catalog_queries}"
    )
    assert any(f"limit {SOURCE_TOPICS_SAMPLE_LIMIT}" in sql for sql in direct_catalog_queries)


def test_directory_authority_emits_safe_https_icon_and_avatar_urls_and_rejects_unsafe_or_dirty_titles(
    authority_client,
):
    now = timezone.now()
    r2_asset_hex = "a" * 64

    # 1. Source backed by PublisherProfile with R2 icon_r2_key -> emits immutable https://.../v1/publishers/asset/<key>
    r2_source = DiscoverySource.objects.create(
        name="Systems Gazette",
        feed_url="https://sysgazette.example.org/feed.xml",
        site_domain="sysgazette.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    PublisherProfile.objects.create(
        domain="sysgazette.example.org",
        display_name="Systems Gazette",
        icon_r2_key=f"publishers/assets/{r2_asset_hex}.png",
        logo_source_url="https://fallback.example.org/logo.png",
    )

    # 2. Source backed by PublisherProfile with https logo_source_url only
    https_logo_source = DiscoverySource.objects.create(
        name="Design Dispatch",
        feed_url="https://designdispatch.example.org/rss.xml",
        site_domain="designdispatch.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    PublisherProfile.objects.create(
        domain="designdispatch.example.org",
        display_name="Design Dispatch",
        logo_source_url="https://cdn.designdispatch.example.org/mark.png",
    )

    # 3. Source backed by PublisherProfile with unsafe SSRF / non-HTTPS logo_source_url -> icon_url MUST be None
    unsafe_logo_source = DiscoverySource.objects.create(
        name="Unsafe Icon Blog",
        feed_url="https://unsafeicon.example.org/rss.xml",
        site_domain="unsafeicon.example.org",
        is_active=True,
        is_withdrawn=False,
    )
    PublisherProfile.objects.create(
        domain="unsafeicon.example.org",
        display_name="Unsafe Icon Blog",
        logo_source_url="http://127.0.0.1/internal-logo.png",
    )

    # 4. Source with raw URL as name -> falls back to clean site_domain (never raw feed_url!)
    url_named_source = DiscoverySource.objects.create(
        name="https://blog.fivest.one/feed",
        feed_url="https://blog.fivest.one/feed",
        site_domain="blog.fivest.one",
        is_active=True,
        is_withdrawn=False,
    )

    # 5. Writers: safe https avatar_source_url, relative avatar_r2_key, unsafe http://127.0.0.1 avatar, and dirty Unknown author name
    writer_https = AuthorProfile.objects.create(
        display_name="Clara Chen",
        normalized_name="clara chen",
        primary_domain="clarachen.example.org",
        feed_url="https://clarachen.example.org/rss.xml",
        avatar_source_url="https://cdn.clarachen.example.org/avatar.jpg",
        identity_conflict=False,
        article_count=10,
        verified_at=now,
    )
    writer_r2 = AuthorProfile.objects.create(
        display_name="Devon Park",
        normalized_name="devon park",
        primary_domain="devonpark.example.org",
        feed_url="https://devonpark.example.org/atom.xml",
        avatar_r2_key="authors/avatars/devon-park.webp",
        identity_conflict=False,
        article_count=8,
        verified_at=now,
    )
    writer_unsafe = AuthorProfile.objects.create(
        display_name="Unsafe Avatar Writer",
        normalized_name="unsafe avatar writer",
        primary_domain="unsafeavatar.example.org",
        feed_url="https://unsafeavatar.example.org/rss.xml",
        avatar_source_url="http://127.0.0.1:8080/avatar.png",
        identity_conflict=False,
        article_count=5,
    )
    AuthorProfile.objects.create(
        display_name="Unknown author (dirty.example.org)",
        normalized_name="unknown author",
        primary_domain="dirty.example.org",
        feed_url="https://dirty.example.org/rss.xml",
        identity_conflict=False,
        article_count=5,
    )

    resp = authority_client.get("/discover/catalog/directory-authority", headers=AUTH_HEADERS)
    assert resp.status_code == 200, resp.content
    body = resp.json()

    sources_by_url = {s["feed_url"]: s for s in body["sources"]}
    assert (
        sources_by_url[r2_source.feed_url]["icon_url"]
        == f"https://getreaderpod.app/v1/publishers/asset/{r2_asset_hex}.png"
    )
    assert (
        sources_by_url[https_logo_source.feed_url]["icon_url"]
        == "https://cdn.designdispatch.example.org/mark.png"
    )
    assert sources_by_url[unsafe_logo_source.feed_url]["icon_url"] is None
    assert sources_by_url[url_named_source.feed_url]["title"] == "blog.fivest.one"
    assert not sources_by_url[url_named_source.feed_url]["title"].startswith("http")

    writers_by_id = {w["id"]: w for w in body["writers"]}
    assert writers_by_id[str(writer_https.id)]["avatar_url"] == "https://cdn.clarachen.example.org/avatar.jpg"
    assert (
        writers_by_id[str(writer_r2.id)]["avatar_url"]
        == "https://getreaderpod.app/v1/authors/avatar/devon-park.webp"
    )
    assert writers_by_id[str(writer_unsafe.id)]["avatar_url"] is None
    assert not any(w["name"].lower().startswith("unknown author") for w in body["writers"])



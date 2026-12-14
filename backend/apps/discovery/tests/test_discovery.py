from datetime import UTC, datetime, timedelta

import pytest
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.discovery.api import router as discovery_router
from apps.discovery.models import (
    CatalogItem,
    DiscoverySource,
    EditorialPick,
    PlatformEngagementSignal,
    UserPreference,
    UserSignal,
)
from apps.discovery.service import (
    BOT_BURST_MAX_EVENTS,
    ingest_editorial_seed,
    ingest_hn_stories,
    ingest_rss_source,
    record_engagement_event,
)
from apps.library.models import CanonicalArticle, LibraryItem

SAMPLE_RSS_XML = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Paul Graham Essays</title>
    <link>https://paulgraham.com</link>
    <item>
      <title>How to Do Great Work</title>
      <link>https://paulgraham.com/greatwork.html?utm_source=rss</link>
      <author>Paul Graham</author>
      <description><![CDATA[<p>A comprehensive guide to doing great work across fields.</p>]]></description>
    </item>
    <item>
      <title>Blocked Internal Link</title>
      <link>http://127.0.0.1/secret</link>
      <author>Attacker</author>
      <description>Should be rejected by SSRF guard.</description>
    </item>
  </channel>
</rss>
"""


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="disc_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="disc_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def discover_client(monkeypatch, users):
    token_map = {
        "tok-alice": users["alice"],
        "tok-bob": users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)

    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_discovery_api")
    test_api.add_router("/discover", discovery_router)
    return TestClient(test_api)


def _seed_cold_start_catalog():
    editorial_src = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.EDITORIAL_SEED,
        name="ReaderPod Editorial",
        feed_url="https://editorial.readerpod.example/seed.json",
        site_domain="readerpod.example",
        default_topics=["essays", "technology"],
    )
    hn_src = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.HN_API,
        name="Hacker News",
        feed_url="https://hacker-news.firebaseio.com/v0/topstories.json",
        site_domain="news.ycombinator.com",
        default_topics=["technology", "engineering"],
    )

    picks = ingest_editorial_seed(
        editorial_src,
        [
            {
                "url": "https://stratechery.com/2026/ai-aggregation-theory",
                "title": "AI Aggregation Theory",
                "summary": "How foundation models reshape distribution.",
                "authors": ["Ben Thompson"],
                "source_name": "Stratechery",
                "topics": ["ai", "strategy"],
                "section_key": EditorialPick.SectionKey.TOP_PICKS,
                "priority": 1,
                "embedding": [1.0, 0.0, 0.0],
            },
            {
                "url": "https://waitbutwhy.com/2026/deep-systems",
                "title": "Deep Systems Thinking",
                "summary": "First principles for complex engineering.",
                "authors": ["Tim Urban"],
                "source_name": "Wait But Why",
                "topics": ["ai", "systems"],
                "section_key": EditorialPick.SectionKey.TOP_PICKS,
                "priority": 2,
                "embedding": [0.95, 0.05, 0.0],
            },
            {
                "url": "https://paulgraham.com/read.html",
                "title": "The Need to Read",
                "summary": "Why reading deeply sharpens writing and thought.",
                "authors": ["Paul Graham"],
                "source_name": "Paul Graham",
                "topics": ["essays", "reading"],
                "section_key": EditorialPick.SectionKey.TIMELESS_CLASSICS,
                "priority": 1,
                "embedding": [0.0, 1.0, 0.0],
            },
        ],
    )

    hn_signals = ingest_hn_stories(
        hn_src,
        [
            {
                "id": "400001",
                "title": "Cloudflare Containers Architecture Deep Dive",
                "url": "https://blog.cloudflare.com/containers-deep-dive",
                "by": "cf_engineer",
                "score": 512,
                "topics": ["cloudflare", "engineering"],
                "embedding": [0.0, 0.0, 1.0],
            },
            {
                "id": "400002",
                "title": "Postgres Vector Indexing at Scale",
                "url": "https://planetscale.com/blog/pgvector-scale",
                "by": "db_engineer",
                "score": 410,
                "topics": ["databases", "ai"],
                "embedding": [0.85, 0.1, 0.05],
            },
        ],
    )
    return picks, hn_signals


@pytest.fixture
def anon_discover_client():
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_discovery_anon_api")
    test_api.add_router("/discover", discovery_router)
    return TestClient(test_api)


@pytest.mark.django_db
def test_zero_user_cold_start_ingestion_and_anonymous_feed(anon_discover_client):
    assert UserProfile.objects.count() == 0

    rss_source = DiscoverySource.objects.create(
        source_kind=DiscoverySource.SourceKind.RSS,
        name="Paul Graham RSS",
        feed_url="https://paulgraham.com/rss.xml",
        site_domain="paulgraham.com",
        default_topics=["essays"],
    )
    rss_items = ingest_rss_source(rss_source, feed_xml=SAMPLE_RSS_XML)
    assert len(rss_items) == 1
    assert rss_items[0].canonical_url == "https://paulgraham.com/greatwork.html"
    assert rss_items[0].authors == [{"name": "Paul Graham", "slug": "paul-graham"}]

    _seed_cold_start_catalog()

    # Anonymous cold-start feed works with 0 users and NO Authorization header
    resp = anon_discover_client.get("/discover/feed")
    assert resp.status_code == 200
    body = resp.json()
    assert body["personalization_state"] == "cold_start_anonymous"

    section_keys = [s["section_key"] for s in body["sections"]]
    assert "top_picks" in section_keys
    assert "trending" in section_keys
    assert "timeless_classics" in section_keys
    # Personalized sections MUST be omitted for anonymous users
    assert "for_you" not in section_keys
    assert "because_you_read" not in section_keys
    assert "favorite_authors" not in section_keys

    # Verify truthful reason labels: zero fabricated platform_trending with 0 users
    sections_by_key = {s["section_key"]: s for s in body["sections"]}
    for card in sections_by_key["top_picks"]["cards"]:
        assert card["reason"]["reason_type"] == "editorial_pick"
        assert card["reason"]["label"] == "Editorial Pick"
        assert card["reason"]["is_external_signal"] is False

    for card in sections_by_key["trending"]["cards"]:
        assert card["reason"]["reason_type"] == "external_trending"
        assert card["reason"]["label"] == "External Trending · Hacker News"
        assert card["reason"]["is_external_signal"] is True

    for card in sections_by_key["timeless_classics"]["cards"]:
        assert card["reason"]["reason_type"] == "timeless_classic"
        assert card["reason"]["label"] == "Timeless Classic"


@pytest.mark.django_db
def test_zone_a_integrity_blocks_private_articles(users):
    private_article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url="https://private.substack.com/p/secret",
        url_hash="p" * 64,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=users["alice"],
        source_domain="private.substack.com",
        title="Subscriber Secret",
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    with pytest.raises(ValueError, match="Zone A integrity violation"):
        CatalogItem.objects.create(
            article=private_article,
            canonical_url=private_article.canonical_url,
            url_hash=private_article.url_hash,
            title=private_article.title,
            source_name="Private Substack",
            source_domain="private.substack.com",
        )


@pytest.mark.django_db
def test_personalization_because_you_read_and_favorite_authors(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    anchor_item = picks[0].catalog_item  # AI Aggregation Theory by Ben Thompson

    # Add a second article by Ben Thompson to test favorite_authors
    editorial_src = DiscoverySource.objects.first()
    ingest_editorial_seed(
        editorial_src,
        [
            {
                "url": "https://stratechery.com/2026/chips-and-cloud",
                "title": "Chips and Cloud Economics",
                "summary": "Semiconductor supply chains in 2026.",
                "authors": ["Ben Thompson"],
                "source_name": "Stratechery",
                "topics": ["strategy", "hardware"],
                "section_key": EditorialPick.SectionKey.TOP_PICKS,
                "priority": 10,
                "embedding": [0.7, 0.2, 0.1],
            }
        ],
    )

    # New user starts in cold_start_new_user
    resp_new = discover_client.get(
        "/discover/feed", headers={"Authorization": "Bearer tok-alice"}
    )
    assert resp_new.status_code == 200
    assert resp_new.json()["personalization_state"] == "cold_start_new_user"

    # Alice records a valid_read engagement event on anchor_item
    ev = discover_client.post(
        "/discover/events",
        json={
            "catalog_item_id": str(anchor_item.id),
            "event_type": "valid_read",
            "dwell_seconds": 120,
        },
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert ev.status_code == 202
    assert ev.json()["accepted"] is True

    # Feed is now personalized with for_you, because_you_read, and favorite_authors
    resp_pers = discover_client.get(
        "/discover/feed", headers={"Authorization": "Bearer tok-alice"}
    )
    assert resp_pers.status_code == 200
    body = resp_pers.json()
    assert body["personalization_state"] == "personalized"
    sections = {s["section_key"]: s for s in body["sections"]}
    assert "for_you" in sections
    assert "because_you_read" in sections
    assert "favorite_authors" in sections

    byr_card = sections["because_you_read"]["cards"][0]
    assert byr_card["reason"]["reason_type"] == "because_you_read"
    assert byr_card["reason"]["label"] == f"Because you read {anchor_item.title}"
    assert byr_card["reason"]["anchor_article_id"] == str(anchor_item.article_id)

    fav_card = sections["favorite_authors"]["cards"][0]
    assert fav_card["reason"]["reason_type"] == "favorite_author"
    assert fav_card["reason"]["label"] == "From Ben Thompson"


@pytest.mark.django_db
def test_not_interested_feedback_and_personalization_reset(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    alice = users["alice"]
    first_item = picks[0].catalog_item
    second_item = picks[1].catalog_item

    # Alice saves first_item to her Library (reset must NOT touch LibraryItem!)
    LibraryItem.objects.create(user=alice, article=first_item.article, state="queue")

    # Record engagement so Alice is personalized
    record_engagement_event(
        user=alice,
        catalog_item_id=first_item.id,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=90,
    )

    # Missing Idempotency-Key -> 400
    bad_fb = discover_client.post(
        "/discover/feedback",
        json={
            "action": "not_interested",
            "target_type": "article",
            "target_value": str(second_item.id),
        },
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert bad_fb.status_code == 400

    # Dismiss second_item by article id
    fb = discover_client.post(
        "/discover/feedback",
        json={
            "action": "not_interested",
            "target_type": "article",
            "target_value": str(second_item.id),
        },
        headers={
            "Authorization": "Bearer tok-alice",
            "Idempotency-Key": "fb-idem-0001",
        },
    )
    assert fb.status_code == 200
    assert fb.json()["applied"] is True

    # Dismissed item must not appear in any section
    feed = discover_client.get(
        "/discover/feed", headers={"Authorization": "Bearer tok-alice"}
    ).json()
    all_ids = [
        card["catalog_item_id"]
        for section in feed["sections"]
        for card in section["cards"]
    ]
    assert str(second_item.id) not in all_ids

    # Check preferences dismissed_counts
    prefs = discover_client.get(
        "/discover/preferences", headers={"Authorization": "Bearer tok-alice"}
    )
    assert prefs.status_code == 200
    assert prefs.json()["dismissed_counts"]["articles"] == 1

    # Undo dismissal
    undo = discover_client.post(
        "/discover/feedback",
        json={
            "action": "undo_not_interested",
            "target_type": "article",
            "target_value": str(second_item.id),
        },
        headers={
            "Authorization": "Bearer tok-alice",
            "Idempotency-Key": "fb-idem-0002",
        },
    )
    assert undo.status_code == 200
    assert (
        discover_client.get(
            "/discover/preferences", headers={"Authorization": "Bearer tok-alice"}
        ).json()["dismissed_counts"]["articles"]
        == 0
    )

    # Dismiss by source domain, then reset all personalization
    discover_client.post(
        "/discover/feedback",
        json={
            "action": "not_interested",
            "target_type": "source",
            "target_value": "waitbutwhy.com",
        },
        headers={
            "Authorization": "Bearer tok-alice",
            "Idempotency-Key": "fb-idem-0003",
        },
    )

    reset_resp = discover_client.post(
        "/discover/preferences/reset",
        json={"scope": "all"},
        headers={
            "Authorization": "Bearer tok-alice",
            "Idempotency-Key": "reset-idem-0001",
        },
    )
    assert reset_resp.status_code == 200
    r_body = reset_resp.json()
    assert r_body["dismissed_counts"]["sources"] == 0
    assert r_body["last_reset_at"] is not None

    # After reset, Alice returns to cold_start_new_user and her LibraryItem is untouched
    after_reset = discover_client.get(
        "/discover/feed", headers={"Authorization": "Bearer tok-alice"}
    ).json()
    assert after_reset["personalization_state"] == "cold_start_new_user"
    assert LibraryItem.objects.filter(user=alice, article=first_item.article).exists()

    # Toggle personalization off via PATCH /discover/preferences
    patch_resp = discover_client.patch(
        "/discover/preferences",
        json={"personalization_enabled": False, "preferred_topics": ["AI", "Rust"]},
        headers={"Authorization": "Bearer tok-alice"},
    )
    assert patch_resp.status_code == 200
    assert patch_resp.json()["personalization_enabled"] is False
    assert patch_resp.json()["preferred_topics"] == ["ai", "rust"]
    assert (
        discover_client.get(
            "/discover/feed", headers={"Authorization": "Bearer tok-alice"}
        ).json()["personalization_state"]
        == "personalization_disabled"
    )
    assert not hasattr(UserPreference.objects.get(user=alice), "interest_embedding")


@pytest.mark.django_db
def test_trending_dedup_time_decay_threshold_and_bot_burst_filter(discover_client):
    picks, _ = _seed_cold_start_catalog()
    target_item = picks[0].catalog_item
    now = datetime(2026, 12, 7, 12, 0, tzinfo=UTC)

    # Create 5 distinct users and record valid_read events
    test_users = [
        UserProfile.objects.create(clerk_user_id=f"trend_u_{i}", email=f"u{i}@example.com")
        for i in range(5)
    ]

    # Too-short dwell (< 15s) is rejected
    assert (
        record_engagement_event(
            user=test_users[0],
            catalog_item_id=target_item.id,
            event_type=UserSignal.EventType.VALID_READ,
            dwell_seconds=3,
            now=now,
        )
        is False
    )

    # First 4 users -> below threshold (5), so meets_min_threshold must stay False
    for u in test_users[:4]:
        assert (
            record_engagement_event(
                user=u,
                catalog_item_id=target_item.id,
                event_type=UserSignal.EventType.VALID_READ,
                dwell_seconds=60,
                now=now - timedelta(hours=2),
            )
            is True
        )
    # Duplicate event from same user does not inflate unique count
    record_engagement_event(
        user=test_users[0],
        catalog_item_id=target_item.id,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=120,
        now=now,
    )
    sig_24h = PlatformEngagementSignal.objects.get(
        catalog_item=target_item, window_bucket=PlatformEngagementSignal.WindowBucket.HOURS_24
    )
    assert sig_24h.unique_valid_reads == 4
    assert sig_24h.meets_min_threshold is False

    # 5th unique user crosses threshold -> meets_min_threshold becomes True and appears as platform_trending
    record_engagement_event(
        user=test_users[4],
        catalog_item_id=target_item.id,
        event_type=UserSignal.EventType.VALID_READ,
        dwell_seconds=60,
        now=now,
    )
    sig_24h.refresh_from_db()
    assert sig_24h.unique_valid_reads == 5
    assert sig_24h.meets_min_threshold is True
    assert sig_24h.decayed_score > 0.0

    feed = discover_client.get("/discover/feed").json()
    trending_cards = {s["section_key"]: s for s in feed["sections"]}["trending"]["cards"]
    assert trending_cards[0]["catalog_item_id"] == str(target_item.id)
    assert trending_cards[0]["reason"]["reason_type"] == "platform_trending"
    assert trending_cards[0]["reason"]["label"] == "Trending on ReaderPod"

    # Bot burst filter: user submitting >= BOT_BURST_MAX_EVENTS in 60s gets anomaly flagged
    bot_user = UserProfile.objects.create(clerk_user_id="bot_user", email="bot@example.com")
    # Seed dummy recent signals to simulate burst
    for idx in range(BOT_BURST_MAX_EVENTS):
        art = CanonicalArticle.objects.create(
            source_type="web",
            canonical_url=f"https://example.com/bot-item-{idx}",
            url_hash=f"b{idx:063d}",
            source_domain="example.com",
            title=f"Item {idx}",
        )
        ci = CatalogItem.objects.create(
            article=art,
            canonical_url=art.canonical_url,
            url_hash=art.url_hash,
            title=art.title,
            source_name="Example",
            source_domain="example.com",
        )
        UserSignal.objects.create(
            user=bot_user,
            catalog_item=ci,
            event_type=UserSignal.EventType.VALID_READ,
            created_at=now - timedelta(seconds=10),
        )

    assert (
        record_engagement_event(
            user=bot_user,
            catalog_item_id=target_item.id,
            event_type=UserSignal.EventType.SHARE,
            now=now,
        )
        is False
    )


@pytest.mark.django_db
def test_section_detail_pagination_and_404(discover_client):
    _seed_cold_start_catalog()

    page1 = discover_client.get("/discover/sections/top_picks?limit=1")
    assert page1.status_code == 200
    p1 = page1.json()
    assert p1["section_key"] == "top_picks"
    assert len(p1["cards"]) == 1
    assert p1["next_cursor"] is not None

    page2 = discover_client.get(
        f"/discover/sections/top_picks?limit=1&cursor={p1['next_cursor']}"
    )
    assert page2.status_code == 200
    assert len(page2.json()["cards"]) == 1
    assert page2.json()["next_cursor"] is None

    # Unknown section key -> 404
    missing = discover_client.get("/discover/sections/does_not_exist")
    assert missing.status_code == 404

    # Invalid cursor -> 400
    bad_cursor = discover_client.get("/discover/sections/top_picks?cursor=!!!bad!!!")
    assert bad_cursor.status_code == 400


@pytest.mark.django_db
def test_hybrid_refresh_keeps_live_personalization_without_building_discarded_rails(
    discover_client, users, monkeypatch
):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.discovery import service
    from apps.discovery.models import DiscoverRecommendationSnapshot

    picks, _ = _seed_cold_start_catalog()
    alice = users["alice"]
    anchor, saved, dismissed = [p.catalog_item for p in picks]
    LibraryItem.objects.create(user=alice, article=saved.article, state="queue")
    assert record_engagement_event(
        user=alice, catalog_item_id=anchor.id, event_type="valid_read", dwell_seconds=90
    )
    assert service.submit_feedback(
        user=alice,
        action="not_interested",
        target_type="article",
        target_value=str(dismissed.article_id),
    )
    auth = {"Authorization": "Bearer tok-alice"}
    hint = {"X-ReaderPod-Discover-Projection": "personalized"}
    path = "/discover/feed?refresh=1"
    full = discover_client.get(path, headers=auth).json()
    rails = [s for s in full["sections"] if s["section_key"] in ("for_you", "because_you_read")]
    assert len(rails) == 2 and len(full["sections"]) > 2
    assert any(c["is_saved"] for s in rails for c in s["cards"])

    recall = service._sql_bounded_candidate_recall
    calls = []

    def counted(**kwargs):
        calls.append(kwargs["exclude_ids"])
        return recall(**kwargs)

    monkeypatch.setattr(service, "_sql_bounded_candidate_recall", counted)
    with CaptureQueriesContext(connection) as queries:
        projected = discover_client.get(path, headers=auth | hint).json()
    assert projected["personalization_state"] == full["personalization_state"] == "personalized"
    assert projected["dismissed_article_urls"] == [dismissed.canonical_url]
    assert projected["sections"] == rails
    assert calls == [{anchor.id}]
    sql = [q["sql"].lower() for q in queries.captured_queries]
    assert not any("content_json" in q or "discovery_editorial_pick" in q for q in sql)
    assert any('from "library_item"' in q and '"article_id" in (' in q for q in sql)
    assert len([q for q in sql if "discovery_recommendation_snapshot" in q]) == 1
    scopes = DiscoverRecommendationSnapshot.objects.filter(user=alice)
    assert scopes.count() == 2
    assert "top_picks" in scopes.get(snapshot_scope_key=f"user:{alice.id}:limit:10").payload_json["section_keys"]
    assert scopes.get(snapshot_scope_key__endswith=":personalized").payload_json["section_keys"] == [
        "for_you", "because_you_read"
    ]

    service.update_preferences(alice, personalization_enabled=False)
    assert not scopes.filter(is_invalidated=False).exists()
    disabled = discover_client.get(path, headers=auth | hint).json()
    assert disabled["sections"] == []
    assert disabled["personalization_state"] == "personalization_disabled"
    assert disabled["dismissed_article_urls"] == [dismissed.canonical_url]
    assert scopes.filter(is_invalidated=False).count() == 1
    assert scopes.get(is_invalidated=False).snapshot_scope_key.endswith(":personalized")
    assert calls == [{anchor.id}]

    bob = discover_client.get(path, headers={"Authorization": "Bearer tok-bob"} | hint).json()
    assert bob["sections"] == [] and bob["dismissed_article_urls"] == []
    anonymous = discover_client.get(path, headers=hint).json()
    assert "top_picks" in [s["section_key"] for s in anonymous["sections"]]
    invalid = discover_client.get(path, headers={"Authorization": "Bearer bad-token"} | hint)
    assert invalid.status_code == 401

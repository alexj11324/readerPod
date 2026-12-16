from datetime import timedelta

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
    build_discover_feed,
    get_discover_section_page,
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
def test_zero_user_cold_start_ingestion_and_no_anonymous_product_feed(anon_discover_client):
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

    # Supply and ranking still work independently of user count, but cannot
    # create an unsigned product response or user.
    resp = anon_discover_client.get("/discover/feed")
    assert resp.status_code == 401
    body = build_discover_feed(user=None)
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
    assert build_discover_feed(user=users["alice"])["personalization_state"] == "cold_start_new_user"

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
    body = build_discover_feed(user=users["alice"])
    assert body["personalization_state"] == "personalized"
    sections = {s["section_key"]: s for s in body["sections"]}
    assert "for_you" in sections
    assert "because_you_read" in sections
    assert "favorite_authors" in sections

    byr_card = sections["because_you_read"]["cards"][0]
    assert byr_card["reason"]["reason_type"] == "because_you_read"
    assert byr_card["reason"]["label"] == f"Because you read {anchor_item.title}"
    assert byr_card["reason"]["anchor_article_id"] == anchor_item.article_id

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
    feed = build_discover_feed(user=alice)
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
    after_reset = build_discover_feed(user=alice)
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
    assert build_discover_feed(user=alice)["personalization_state"] == "personalization_disabled"
    assert not hasattr(UserPreference.objects.get(user=alice), "interest_embedding")


@pytest.mark.django_db
def test_trending_dedup_time_decay_threshold_and_bot_burst_filter(discover_client):
    from django.utils import timezone

    picks, _ = _seed_cold_start_catalog()
    target_item = picks[0].catalog_item
    # Measure the threshold within the same rolling window as the API call.
    now = timezone.now()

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

    feed = build_discover_feed(user=None)
    trending_cards = {s["section_key"]: s for s in feed["sections"]}["trending"]["cards"]
    assert trending_cards[0]["catalog_item_id"] == target_item.id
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
def test_retired_section_access_has_no_cards_legacy_cursor_or_private_projection(discover_client):
    _seed_cold_start_catalog()
    for path in (
        "/discover/sections/top_picks",
        "/discover/sections/for_you?cursor=pg.1.0123456789abcdef01234567.2",
        "/discover/sections/deep_reads?cursor=edge.1.0123456789abcdef01234567.2",
        "/discover/sections/nonexistent?cursor=!!!bad!!!",
    ):
        protected = {"X-ReaderPod-Discover-Projection": "completed", "X-ReaderPod-Discover-Projection-Version": "3"}
        assert discover_client.get(path, headers=protected).status_code == 401
        signed = discover_client.get(path, headers=protected | {"Authorization": "Bearer tok-alice"})
        assert signed.status_code == 410
        assert signed.json() == {"code": "discover_section_retired", "replacement": "/v1/discover/feed"}
        assert signed["Cache-Control"] == "private, no-store" and "Authorization" in signed["Vary"]
        assert "X-ReaderPod-Discover-Completed-V3" not in signed.headers


@pytest.mark.django_db
@pytest.mark.parametrize("change", ["hide", "complete", "prepend", "withdraw"])
def test_continuation_requires_unchanged_shelf_after_update(discover_client, users, change):
    import base64
    import json

    picks, _ = _seed_cold_start_catalog()
    alice = users["alice"]
    a, b = [pick.catalog_item for pick in picks[:2]]
    headers = {"Authorization": "Bearer tok-alice"}

    def request(cursor=""):
        # Keep mutation coverage for the retained selection rules. The public
        # Section HTTP route is covered separately as retired.
        return get_discover_section_page(section_key="top_picks", user=alice, cursor=cursor, limit=1)

    page = request()
    token = page["next_cursor"]
    assert token.startswith("pg.1.")
    assert request(token)["cards"][0]["canonical_url"] == b.canonical_url
    old = base64.urlsafe_b64encode(json.dumps({"offset": 1}).encode()).decode()
    for stale in (old, "1", "edge.1.0123456789abcdef01234567.1"):
        with pytest.raises(ValueError):
            request(stale)
    if change == "complete":
        LibraryItem.objects.create(user=alice, article=a.article, progress_ratio=1.0)
    elif change == "hide":
        response = discover_client.post(
            "/discover/feedback",
            json={"action": "not_interested", "target_type": "article", "target_value": str(a.id)},
            headers={**headers, "Idempotency-Key": "fixture-discover-cursor-hide"},
        )
        assert response.status_code == 200 and response.json()["applied"]
    elif change == "withdraw":
        DiscoverySource.objects.filter(pk=b.source_id).update(is_withdrawn=True)
    else:
        EditorialPick.objects.filter(id=picks[1].id).update(priority=0)
    for stale in (old, token):
        with pytest.raises(ValueError):
            request(stale)
    fresh = request()["cards"]
    if change == "withdraw":
        assert not fresh
    else:
        assert fresh[0]["canonical_url"] == b.canonical_url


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
    hint = {"X-ReaderPod-Discover-Projection-Version": "3", "X-ReaderPod-Discover-Projection": "personalized"}
    path = "/discover/feed?refresh=1"
    full = service.build_discover_feed(user=alice)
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
        projected = service.build_discover_feed(user=alice, personalized_only=True)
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
    disabled = service.build_discover_feed(user=alice, personalized_only=True)
    assert disabled["sections"] == []
    assert disabled["personalization_state"] == "personalization_disabled"
    assert disabled["dismissed_article_urls"] == [dismissed.canonical_url]
    assert scopes.filter(is_invalidated=False).count() == 1
    assert scopes.get(is_invalidated=False).snapshot_scope_key.endswith(":personalized")
    assert calls == [{anchor.id}]

    bob = service.build_discover_feed(user=users["bob"], personalized_only=True)
    assert bob["sections"] == [] and bob["dismissed_article_urls"] == []
    assert discover_client.get(path, headers=hint).status_code == 401
    assert discover_client.get(path, headers=auth | hint).status_code == 403
    invalid = discover_client.get(path, headers={"Authorization": "Bearer bad-token"} | hint)
    assert invalid.status_code == 401


@pytest.mark.django_db
def test_checked_home_window_has_only_scoped_ordinals_and_no_other_work(discover_client, users, monkeypatch):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    picks, _ = _seed_cold_start_catalog()
    marked, partial, outside = (p.catalog_item for p in picks)
    alice = users["alice"]
    LibraryItem.objects.create(user=alice, article=marked.article, progress_ratio=1.0)
    LibraryItem.objects.create(user=alice, article=partial.article, progress_ratio=0.97, state="archive")
    LibraryItem.objects.create(user=alice, article=outside.article, progress_ratio=1.0)
    monkeypatch.setenv("WORKER_SHARED_SECRET", "scoped-ordinals-only")
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: None)
    path = "/discover/feed"
    receipt = "X-ReaderPod-Discover-Completed-V3"
    field = "X-ReaderPod-Discover-Window"
    headers = {
        "X-Worker-Secret": "scoped-ordinals-only",
        "X-ReaderPod-Api-User-Id": alice.clerk_user_id,
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Projection": "owner-window",
        field: f"{partial.url_hash},{marked.url_hash}",
    }
    auth = {"Authorization": "Bearer tok-alice"}
    with CaptureQueriesContext(connection) as captured:
        result = discover_client.get(path, headers=auth | headers)
    assert result.status_code == 200 and result.json()["sections"] == []
    assert result[receipt] == "1"
    assert result["X-ReaderPod-Discover-Policy"] == "completed-v3"
    assert "X-ReaderPod-Discover-Completed" not in result.headers
    for old in (None, "2"):
        peer = {key: value for key, value in headers.items() if key != "X-ReaderPod-Discover-Projection-Version"}
        if old:
            peer["X-ReaderPod-Discover-Projection-Version"] = old
        denied = discover_client.get(path, headers=auth | peer)
        assert denied.status_code == 503 and not denied.content
        assert receipt not in denied.headers and "X-ReaderPod-Discover-Policy" not in denied.headers
    assert result["Cache-Control"] == "private, no-store" and "Authorization" in result["Vary"]
    sql = [row["sql"].lower() for row in captured.captured_queries]
    assert any("library_item" in sql_statement for sql_statement in sql)
    assert not any("discovery_recommendation_snapshot" in sql_statement for sql_statement in sql)
    assert outside.url_hash not in "".join(sql)
    empty = discover_client.get(path, headers=auth | headers | {field: partial.url_hash})
    assert empty.status_code == 200 and empty[receipt] == "-"
    for candidate in ("", "bad", f"{partial.url_hash},{partial.url_hash}", ",".join(f"{i:064x}" for i in range(97))):
        denied = discover_client.get(path, headers=auth | headers | {field: candidate})
        assert denied.status_code == 400 and receipt not in denied.headers
    for candidate in (headers, headers | {"Authorization": "Bearer invalid-token"}):
        denied = discover_client.get(path, headers=candidate)
        assert denied.status_code == 401 and receipt not in denied.headers
    ordinary = discover_client.get(path, headers=auth)
    assert ordinary.status_code == 403 and receipt not in ordinary.headers


@pytest.mark.django_db
@pytest.mark.parametrize("key", ["top_picks", "for_you"])
def test_internal_selection_cursor_does_not_cross_user_or_filter(users, key):
    _seed_cold_start_catalog()

    def request(scope="alice", topics="ai", lang="en", cursor="0"):
        return get_discover_section_page(
            section_key=key, user=users.get(scope), query_topics=topics.split(","),
            preferred_lang=lang, limit=1, cursor=cursor,
        )

    first = request()
    assert first["cards"]
    cursor = first["next_cursor"]
    assert cursor and str(users["alice"].pk) not in cursor
    same = request(cursor=cursor)
    assert same["cards"][0]["canonical_url"] != first["cards"][0]["canonical_url"]
    assert request(topics="ai,ai", cursor=cursor)["cards"] == same["cards"]
    assert request("bob")["cards"] == first["cards"]
    for variant in (
        {"scope": "bob"}, {"scope": ""}, {"topics": "ai,fiction"},
        {"lang": "zh-Hans"}, {"cursor": cursor.rsplit(".", 1)[0] + ".2"},
    ):
        with pytest.raises(ValueError):
            request(**({"cursor": cursor} | variant))


@pytest.mark.django_db
def test_authoritative_personal_response_carries_no_identity_or_read_receipt(discover_client, users):
    header = "X-ReaderPod-Discover-Policy"
    for path in ("/discover/related",):
        signed = discover_client.get(path, headers={"Authorization": "Bearer tok-alice"})
        assert signed.status_code == 200, (path, signed.status_code)
        assert signed[header] == "completed-v3"
        assert signed["Cache-Control"] == "private, no-store"
        assert "Authorization" in signed["Vary"]
        assert "completed-v3" not in str(signed.json())
        assert "X-ReaderPod-Discover-Completed-V3" not in signed.headers
        guest = discover_client.get(path, headers={header: "completed-v3"})
        assert guest.status_code == 401 and header not in guest.headers
        rejected = discover_client.get(path, headers={"Authorization": "Bearer invalid-token"})
        assert rejected.status_code == 401 and header not in rejected.headers


@pytest.mark.django_db
def test_confirmed_read_before_preview_and_shelf_limits_only(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    alice = users["alice"]
    first, second = [p.catalog_item for p in picks[:2]]
    completed = LibraryItem.objects.create(user=alice, article=first.article, progress_ratio=1.0)
    LibraryItem.objects.create(user=alice, article=second.article, progress_ratio=0.97, state="archive")

    def urls(payload):
        return {c["canonical_url"] for s in payload["sections"] for c in s["cards"]}

    feed = build_discover_feed(user=alice, query_topics=["ai"])
    assert first.canonical_url not in urls(feed)
    assert second.canonical_url in urls(feed)
    detail = get_discover_section_page(section_key="top_picks", user=alice, limit=1)
    assert [c["canonical_url"] for c in detail["cards"]] == [second.canonical_url]
    assert detail["next_cursor"] is None
    completed.progress_ratio = 0
    completed.save(update_fields=["progress_ratio"])
    assert first.canonical_url in urls(build_discover_feed(user=alice,query_topics=["ai"]))


@pytest.mark.django_db
def test_private_refresh_returns_only_the_confirmed_intersection_to_its_projection(discover_client, users, monkeypatch):
    from apps.discovery.models import DiscoverRecommendationSnapshot

    picks, _ = _seed_cold_start_catalog()
    alice = users["alice"]
    marked, unfinished, unrequested = (p.catalog_item for p in picks)
    LibraryItem.objects.create(user=alice, article=marked.article, progress_ratio=1.0)
    LibraryItem.objects.create(user=alice, article=unfinished.article, progress_ratio=0.97)
    LibraryItem.objects.create(user=alice, article=unrequested.article, progress_ratio=1.0)
    UserPreference.objects.create(user=alice, personalization_enabled=False)
    path = "/discover/feed"
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-only")
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: None)
    auth = {"Authorization": "Bearer tok-alice", "X-Worker-Secret":"fixture-only",
            "X-ReaderPod-Api-User-Id":alice.clerk_user_id}
    hint = {"X-ReaderPod-Discover-Projection-Version": "3", "X-ReaderPod-Discover-Projection": "owner-window"}
    window = "X-ReaderPod-Discover-Window"
    receipt = "X-ReaderPod-Discover-Completed-V3"
    candidates = {window: f"{unfinished.url_hash},{marked.url_hash}"}
    result = discover_client.get(path, headers=auth | hint | candidates)
    assert result.status_code == 200 and result[receipt] == "1"
    assert result["X-ReaderPod-Discover-Read-History-Policy"] == "meaningful-v1"
    assert result.json()["sections"] == []
    assert result.json()["personalization_state"] == "personalization_disabled"
    assert result["Cache-Control"] == "private, no-store"
    assert "Authorization" in result["Vary"]
    assert not DiscoverRecommendationSnapshot.objects.exists()
    assert discover_client.get(path, headers=auth).status_code == 403
    assert discover_client.get(path, headers=auth | {"X-ReaderPod-Discover-Projection":"personalized"}).status_code == 403
    assert discover_client.get(path, headers=auth | hint | {window:"bad"}).status_code == 400
    assert discover_client.get(path, headers=auth | hint | {window:",".join(f"{i:064x}" for i in range(97))}).status_code == 400
    assert discover_client.get(path, headers=hint | candidates).status_code == 401
    none = discover_client.get(path, headers=auth | hint | {window:unfinished.url_hash})
    assert none.status_code == 200 and none[receipt] == "-"


@pytest.mark.django_db
def test_explicit_unread_outvotes_personal_read_derived_suppression(discover_client, users):
    from readerpod.api import api

    picks, _ = _seed_cold_start_catalog()
    anchor, target = [p.catalog_item for p in picks[:2]]
    user = users["alice"]
    headers = {"Authorization": "Bearer tok-alice"}
    entry = LibraryItem.objects.create(user=user, article=target.article, progress_ratio=1.0)
    assert record_engagement_event(user=user, catalog_item_id=target.pk, event_type="completion")
    path = "/discover/related?article_id=" + str(anchor.article_id)

    def visible():
        response = discover_client.get(path, headers=headers)
        assert response.status_code == 200
        return target.canonical_url in {c["canonical_url"] for c in response.json()["cards"]}

    assert not visible()
    reset = TestClient(api).patch(
        f"/library/items/{entry.id}", headers=headers, json={"read_action": "mark_unread", "read_revision": 0},
    )
    assert reset.status_code == 200 and reset.json()["is_completed"] is False
    assert visible()
    assert UserSignal.objects.filter(user=user, catalog_item=target, event_type="completion").exists()


@pytest.mark.django_db
def test_related_respects_current_confirmed_read_not_bare_open(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    anchor, target = [p.catalog_item for p in picks[:2]]
    path = "/discover/related?article_id=" + str(anchor.article_id)

    def shown(name):
        response = discover_client.get(path, headers={"Authorization": "Bearer tok-" + name})
        assert response.status_code == 200
        rows = response.json()["cards"]
        assert len(rows) == len({c["canonical_url"] for c in rows})
        return target.canonical_url in {c["canonical_url"] for c in rows}

    assert shown("alice")
    entry = LibraryItem.objects.create(user=users["alice"], article=target.article, progress_ratio=0.97)
    assert shown("alice")
    entry.progress_ratio = 1.0
    entry.save(update_fields=["progress_ratio"])
    assert not shown("alice")
    assert shown("bob")
    entry.progress_ratio = 0.0
    entry.save(update_fields=["progress_ratio"])
    assert shown("alice")


@pytest.mark.django_db
def test_discover_unresolved_review_never_fills_fresh_or_archive_cards(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    anchor, target = [p.catalog_item for p in picks[:2]]
    headers = {"Authorization": "Bearer tok-alice"}

    def results():
        home = build_discover_feed(user=users["alice"],query_topics=["ai"])
        detail = get_discover_section_page(section_key="top_picks", user=users["alice"])
        related = discover_client.get("/discover/related?article_id=" + str(anchor.article_id), headers=headers)
        assert related.status_code == 200

        def shown(cards):
            return target.canonical_url in {row["canonical_url"] for row in cards}
        return [
            shown([c for section in home["sections"] for c in section["cards"]]),
            shown(detail["cards"]),
            shown(related.json()["cards"]),
        ]

    assert results() == [True, True, True]
    source = target.source
    assert source is not None
    source.is_withdrawn = True
    source.save(update_fields=["is_withdrawn"])
    assert results() == [False, False, False]
    source.is_withdrawn = False
    source.is_active = False
    source.save(update_fields=["is_withdrawn", "is_active"])
    assert results() == [False, False, False]
    source.is_active = True
    source.save(update_fields=["is_active"])
    assert results() == [True, True, True]
    initial_rights = target.rights_state
    for rights in (
        target.RightsState.ACCESS_RESTRICTED, target.RightsState.AUTHORIZED_PRIVATE_FULL,
        target.RightsState.TRANSIENT_ERROR, target.RightsState.WITHDRAWN,
    ):
        target.rights_state = rights
        target.save(update_fields=["rights_state"])
        assert results() == [False, False, False]
    target.rights_state = initial_rights
    target.save(update_fields=["rights_state"])
    for action in (target.TriageAction.UNCERTAIN, target.TriageAction.DOWNRANK):
        target.triage_action = action
        target.save(update_fields=["triage_action"])
        assert results() == [False, False, False]
        # Operators can still review the item; it was not deleted or globally suppressed.
        from apps.discovery.registry import editorial_candidates
        assert editorial_candidates().filter(pk=target.pk).exists()
    target.triage_action = target.TriageAction.PASS
    target.save(update_fields=["triage_action"])
    assert results() == [True, True, True]


@pytest.mark.django_db
def test_d_r01_url_ack_is_not_dwell_or_trending(discover_client, users):
    from apps.discovery.service import record_discover_url_signal

    picks, _ = _seed_cold_start_catalog()
    item = picks[0].catalog_item
    for n in range(5):
        user = UserProfile.objects.create(clerk_user_id=f"r01_{n}", email=f"r01_{n}@example.org")
        assert record_discover_url_signal(user=user, item_url=item.canonical_url, signal="open")
    threshold = PlatformEngagementSignal.objects.filter(catalog_item=item, meets_min_threshold=True)
    assert not threshold.exists(), [row.unique_valid_reads for row in threshold]
    assert not UserSignal.objects.filter(catalog_item=item).exists()
    headers = {"Authorization": "Bearer tok-alice"}
    for seconds, accepted in [(None, False), (0, False), (14, False), (15, True)]:
        res = discover_client.post(
            "/discover/events",
            json={"catalog_item_id": str(item.id), "event_type": "valid_read", "dwell_seconds": seconds},
            headers=headers,
        )
        assert res.status_code == 202 and res.json()["accepted"] is accepted
    event = UserSignal.objects.get(user=users["alice"], catalog_item=item)
    assert event.dwell_seconds == 15


@pytest.mark.django_db
def test_d_r01_legacy_dedup_preserves_first_real_read_not_failed_open(users):
    from django.utils import timezone

    picks, _ = _seed_cold_start_catalog()
    item = picks[0].catalog_item
    now = timezone.now()
    stale = now - timedelta(days=2)
    for user in users.values():
        UserSignal.objects.create(
            user=user, catalog_item=item, event_type="valid_read", created_at=stale, dwell_seconds=None
        )
    args = {"user": users["alice"], "catalog_item_id": item.id, "event_type": "valid_read"}
    # A stale delivery cannot move the existing row backwards.
    assert record_engagement_event(**args, dwell_seconds=70, now=stale - timedelta(seconds=1))
    assert UserSignal.objects.get(user=users["alice"], catalog_item=item).dwell_seconds is None
    assert record_engagement_event(**args, dwell_seconds=20, now=now)
    assert record_engagement_event(**args, dwell_seconds=90, now=now + timedelta(hours=1))
    row = UserSignal.objects.get(user=users["alice"], catalog_item=item)
    assert row.dwell_seconds == 20 and row.created_at == now
    other = UserSignal.objects.get(user=users["bob"], catalog_item=item)
    assert other.dwell_seconds is None and other.created_at == stale
    assert list(PlatformEngagementSignal.objects.filter(catalog_item=item)
                .values_list("unique_valid_reads", flat=True)) == [1, 1]


@pytest.mark.django_db
def test_d_r01_actions_do_not_claim_reading_and_reset_suppresses_old_anchors(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    anchor, target, saved = [p.catalog_item for p in picks]
    user = users["alice"]
    headers = {"Authorization": "Bearer tok-alice"}

    def home():
        body = build_discover_feed(user=user)
        return body["personalization_state"], {s["section_key"]: s for s in body["sections"]}

    def related():
        response = discover_client.get("/discover/related?article_id=" + str(anchor.article_id), headers=headers)
        assert response.status_code == 200
        return [c for c in response.json()["cards"] if c["article_id"] == str(target.article_id)]

    UserSignal.objects.create(user=user, catalog_item=target, event_type="valid_read", dwell_seconds=None)
    assert home()[0] == "cold_start_new_user"
    assert len(related()) == 1
    assert not related()[0]["reason"]["label"].startswith("Because you read")
    for kind in ("favorite", "share", "valid_listen", "highlight"):
        assert record_engagement_event(user=user, catalog_item_id=target.pk, event_type=kind, dwell_seconds=50)
        state, rails = home()
        assert state == "personalized" and "for_you" in rails
        assert "because_you_read" not in rails
    assert len(related()) == 1
    assert record_engagement_event(user=user, catalog_item_id=anchor.pk, event_type="valid_read", dwell_seconds=30)
    assert record_engagement_event(user=user, catalog_item_id=saved.pk, event_type="favorite")
    cards = home()[1]["because_you_read"]["cards"]
    assert cards and all(c["reason"]["anchor_article_id"] == anchor.article_id for c in cards)
    assert any(c["article_id"] == target.article_id for c in cards)
    reset = discover_client.post(
        "/discover/preferences/reset", json={"scope": "history"},
        headers={**headers, "Idempotency-Key": "r01-reset-history"},
    )
    assert reset.status_code == 200
    assert "because_you_read" not in home()[1]


@pytest.mark.django_db
def test_d_r01_only_written_completions_are_read_anchors(users):
    picks, _ = _seed_cold_start_catalog()
    anchor, audio = [p.catalog_item for p in picks[:2]]
    audio.content_kind = CatalogItem.ContentKind.PODCAST_EPISODE
    audio.save(update_fields=["content_kind"])
    def related_to_reading():
        return get_discover_section_page(section_key="because_you_read", user=users["alice"])["cards"]

    def completion(item):
        assert record_engagement_event(user=users["alice"], catalog_item_id=item.pk, event_type="completion")
        return related_to_reading()

    assert completion(audio) == []
    cards = completion(anchor)
    assert cards and all(str(c["reason"]["anchor_article_id"]) == str(anchor.article_id) for c in cards)
    anchor.source.is_withdrawn = True
    anchor.source.save(update_fields=["is_withdrawn"])
    assert not related_to_reading()


@pytest.mark.django_db
def test_d_r01_trending_rechecks_existing_aggregate_without_mutation(users):
    from django.utils import timezone

    picks, hn = _seed_cold_start_catalog()
    item = picks[0].catalog_item
    now = timezone.now()
    expired = now - timedelta(days=30)
    readers = [
        UserProfile.objects.create(clerk_user_id=f"trend_r01_{n}", email=f"trend_r01_{n}@example.com")
        for n in range(5)
    ]
    for user in readers:
        UserSignal.objects.create(user=user, catalog_item=item, event_type="valid_read", dwell_seconds=None)
    stale = PlatformEngagementSignal.objects.create(
        catalog_item=item, window_bucket="24h", meets_min_threshold=True,
        unique_valid_reads=5, decayed_score=5.0, computed_at=now,
    )

    def listed():
        res = get_discover_section_page(section_key="trending", user=users["alice"])
        return {str(c["catalog_item_id"]) for c in res["cards"]}

    key = str(item.pk)
    states = [key in listed()]
    UserSignal.objects.filter(catalog_item=item).update(dwell_seconds=25)
    states.append(key in listed())
    UserSignal.objects.filter(catalog_item=item, user=readers[0]).update(created_at=expired)
    states.append(key in listed())
    UserSignal.objects.filter(catalog_item=item).update(created_at=expired)
    stale.computed_at = expired
    stale.save(update_fields=["computed_at"])
    states.append(key in listed())
    for signal in hn:
        signal.captured_at = expired
        signal.save(update_fields=["captured_at"])
    rows = listed()
    assert (states, len(rows)) == ([False, True, False, False], 0)
    stale.refresh_from_db()
    assert stale.computed_at == expired


@pytest.mark.django_db
def test_unsaved_completion_is_shared_private_evidence_not_a_bare_open_or_queue_save(discover_client, users, monkeypatch):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    picks, _ = _seed_cold_start_catalog()
    target, other = [p.catalog_item for p in picks[:2]]
    alice = {"Authorization": "Bearer tok-alice"}
    bob = {"Authorization": "Bearer tok-bob"}
    first = "/discover/feed"
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-read-completion")
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: None)
    card_window = {
        "X-Worker-Secret": "fixture-read-completion",
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Projection": "owner-window",
        "X-ReaderPod-Discover-Window": other.url_hash + "," + target.url_hash,
    }
    receipt = "X-ReaderPod-Discover-Completed-V3"

    def visible(headers):
        actor = users["alice"] if headers == alice else users["bob"]
        payload = build_discover_feed(user=actor,query_topics=["ai"])
        feed = {card["canonical_url"] for shelf in payload["sections"] for card in shelf["cards"]}
        section = get_discover_section_page(section_key="top_picks", user=actor, limit=1)
        top = section["cards"][0]["canonical_url"]
        return target.canonical_url in feed, target.canonical_url == top

    def signal(kind, seconds):
        response = discover_client.post(
            "/discover/events", headers=alice,
            json={"catalog_item_id": str(target.id), "event_type": kind, "dwell_seconds": seconds},
        )
        assert response.status_code == 202
        return response.json()["accepted"]

    def proof(headers):
        actor = users["alice"] if headers == alice else users["bob"]
        with CaptureQueriesContext(connection) as queries:
            res = discover_client.get(first, headers=headers | card_window | {
                "X-ReaderPod-Api-User-Id": actor.clerk_user_id,
            })
        assert res.status_code == 200 and res.json()["sections"] == []
        assert not any("discovery_recommendation_snapshot" in q["sql"].lower() for q in queries.captured_queries)
        return res[receipt]

    assert not signal("valid_read", None)
    assert not signal("valid_read", 14)
    assert signal("valid_read", 15)
    assert visible(alice) == (True, True) and proof(alice) == "-"
    old_next = get_discover_section_page(section_key="top_picks", user=users["alice"], limit=1)["next_cursor"]
    assert old_next
    assert signal("completion", 120) and signal("completion", 120)
    assert not LibraryItem.objects.filter(user=users["alice"]).exists()
    assert proof(alice) == "1" and proof(bob) == "-"
    assert visible(alice) == (False, False)
    assert visible(bob) == (True, True)
    assert discover_client.get(first).status_code == 401
    with pytest.raises(ValueError):
        get_discover_section_page(section_key="top_picks", user=users["alice"], cursor=old_next, limit=1)
    retired = discover_client.get("/discover/sections/top_picks?cursor=" + old_next, headers=alice)
    assert retired.status_code == 410 and receipt not in retired.headers
    personal = discover_client.get(
        "/discover/feed?topics=ai",
        headers=alice | card_window | {"X-ReaderPod-Discover-Projection": "personalized"},
    )
    assert personal.status_code == 403 and receipt not in personal.headers
    assert target.url_hash.encode() not in personal.content
    UserPreference.objects.filter(user=users["alice"]).update(personalization_enabled=False)
    assert visible(alice) == (False, False) and proof(alice) == "1"
    assert visible(bob) == (True, True)


@pytest.mark.django_db
def test_unsaved_completion_excludes_false_evidence_and_honours_explicit_unread(discover_client, users):
    from apps.discovery.service import completed_window_positions

    picks, _ = _seed_cold_start_catalog()
    target, partial, audio = [p.catalog_item for p in picks]
    user = users["alice"]
    audio.content_kind = CatalogItem.ContentKind.PODCAST_EPISODE
    audio.save(update_fields=["content_kind"])
    partial.rights_state = CatalogItem.RightsState.PARTIAL_PREVIEW
    partial.save(update_fields=["rights_state"])
    partial.article.access_state = CanonicalArticle.AccessState.PAYWALL_PREVIEW
    partial.article.save(update_fields=["access_state"])
    window = ",".join([target.url_hash, partial.url_hash, audio.url_hash])
    assert not record_engagement_event(user=user, catalog_item_id=partial.id, event_type="completion")
    UserSignal.objects.create(user=user, catalog_item=partial, event_type="completion")
    assert record_engagement_event(user=user, catalog_item_id=audio.id, event_type="completion")
    marked = UserSignal.objects.create(user=user, catalog_item=target, event_type="completion", is_anomaly_flagged=True)
    assert completed_window_positions(user, window) == ""
    assert not record_engagement_event(user=user, catalog_item_id=target.id, event_type="completion")
    marked.is_anomaly_flagged = False
    marked.save(update_fields=["is_anomaly_flagged"])
    assert completed_window_positions(user, window) == "0"
    entry = LibraryItem.objects.create(user=user, article=target.article, progress_ratio=0.2)
    assert completed_window_positions(user, window) == "0"
    from readerpod.api import api

    reset = TestClient(api).patch(
        f"/library/items/{entry.id}", headers={"Authorization": "Bearer tok-alice"},
        json={"read_action": "mark_unread", "read_revision": 0},
    )
    assert reset.status_code == 200 and reset.json()["is_completed"] is False
    assert completed_window_positions(user, window) == ""
    assert UserSignal.objects.filter(user=user, catalog_item=target, event_type="completion").exists()


@pytest.mark.django_db
def test_published_reading_commands_use_a_bound_public_digest_not_a_display_id(discover_client, users, settings):
    from apps.discovery.service import completed_window_positions

    picks, _ = _seed_cold_start_catalog()
    target, reset, other = [p.catalog_item for p in picks]
    user = users["alice"]
    settings.WORKER_SHARED_SECRET = "offline-fixture-only"
    proof = {
        "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
        "X-ReaderPod-Api-User-Id": user.clerk_user_id,
        "X-ReaderPod-Discover-Projection": "completed",
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Window": target.url_hash,
    }

    def event(kind="completion", dwell=60, headers=None):
        return discover_client.post(
            "/discover/reading-receipts-v1", headers=proof if headers is None else headers,
            json={"event_type": kind, "dwell_seconds": dwell},
        )

    assert event(headers={}).status_code == 401
    assert event(headers={"Authorization": "Bearer tok-alice"}).status_code == 403
    assert event(headers=proof | {"X-ReaderPod-Discover-Projection-Version": "2"}).status_code == 403
    assert event(headers=proof | {"X-ReaderPod-Discover-Projection": "personalized"}).status_code == 403
    for digest in [str(target.id), "", "f" * 64, target.url_hash + "," + other.url_hash]:
        assert event(headers=proof | {"X-ReaderPod-Discover-Window": digest}).json()["accepted"] is False
    for invalid in [14, True, "15", 15.7, 86401]:
        assert event(dwell=invalid).status_code == 422
    assert event("open").status_code == 422
    assert not UserSignal.objects.filter(user=user).exists()

    with pytest.raises(Exception, match="Cannot resolve"):
        discover_client.post(
            "/discover/reading-events", headers=proof, json={"event_type": "completion", "dwell_seconds": 60},
        )
    read = event("valid_read", 15)
    assert read.status_code == 202 and read.json() == {
        "accepted": True, "event_type": "valid_read", "content_source": "published_public_prose_v1",
    }
    assert completed_window_positions(user, target.url_hash) == ""
    for _ in range(2):
        response = event()
        assert response.status_code == 202 and response.json() == {
            "accepted": True, "event_type": "completion", "content_source": "published_public_prose_v1",
        }
        assert response["X-ReaderPod-Discover-Policy"] == "completed-v3"
        assert response["Cache-Control"] == "private, no-store"
        assert completed_window_positions(user, target.url_hash) == "0"
        assert completed_window_positions(users["bob"], target.url_hash) == ""
    assert UserSignal.objects.filter(user=user, catalog_item=target).count() == 2
    assert not LibraryItem.objects.filter(user=user).exists()

    LibraryItem.objects.create(user=user, article=reset.article, read_completed=False, read_revision=2)
    assert not event(headers=proof | {"X-ReaderPod-Discover-Window": reset.url_hash}).json()["accepted"]
    assert not UserSignal.objects.filter(catalog_item=reset).exists()
    # Changing the underlying work or withdrawing it must invalidate an old positive receipt.
    for column, wrong in [
        ("triage_action", "uncertain"), ("is_suppressed", True), ("is_dead_link", True),
        ("content_kind", "podcast_episode"), ("canonical_duplicate_of", other),
        ("rights_state", "partial_preview"), ("url_hash", "c" * 64),
    ]:
        original = getattr(target, column)
        CatalogItem.objects.filter(id=target.id).update(**{column: wrong})
        assert not event().json()["accepted"]
        CatalogItem.objects.filter(id=target.id).update(**{column: original})
        assert event().json()["accepted"]
    CanonicalArticle.objects.filter(pk=target.article_id).update(access_state="metadata_only")
    assert event().json()["accepted"]
    assert completed_window_positions(user, target.url_hash) == "0"
    for state in ["partial_extraction", "paywall_preview", "authorized_full"]:
        CanonicalArticle.objects.filter(pk=target.article_id).update(access_state=state)
        assert not event().json()["accepted"]
    CanonicalArticle.objects.filter(pk=target.article_id).update(access_state="public_full")
    assert event().json()["accepted"]
    DiscoverySource.objects.filter(pk=target.source_id).update(is_withdrawn=True)
    assert not event().json()["accepted"]
    assert UserSignal.objects.filter(user=user, catalog_item=target).count() == 2



@pytest.mark.django_db
def test_viewport_history_is_bound_to_the_mounted_release_before_any_write(users, settings, monkeypatch):
    from apps.discovery.viewport_history_api import ACCOUNT_HISTORY, PROTOCOL
    from apps.discovery.viewport_history_models import DiscoverViewportFact, DiscoverViewportScope
    from readerpod.api import api

    discover_client = TestClient(api)
    artifact = "a" * 64
    settings.WORKER_SHARED_SECRET = "test-only-viewport-release-fixture"
    monkeypatch.setattr("apps.discovery.viewport_history_api.mounted_artifact_id", lambda: artifact)
    alice = users["alice"]
    path = "/discover/catalog/viewport-history"
    auth = {"X-Worker-Secret": settings.WORKER_SHARED_SECRET}
    pin = "X-ReaderPod-Expected-Django-Artifact"
    work = "b" * 32
    payload = {"protocol": PROTOCOL, "scope_digest": ACCOUNT_HISTORY, "subject": alice.clerk_user_id,
               "acknowledged": [], "candidates": [work], "may_initialize": True}
    for headers in (auth, auth | {pin: "c" * 64}):
        denied = discover_client.post(path, json=payload, headers=headers)
        assert denied.status_code == 503 and denied["Cache-Control"] == "private, no-store"
        assert "X-ReaderPod-Django-Artifact" not in denied.headers
        assert not DiscoverViewportScope.objects.filter(reader=alice).exists()
    exact = auth | {pin: artifact}
    initialized = discover_client.post(path, json=payload, headers=exact)
    assert initialized.status_code == 200 and initialized["X-ReaderPod-Django-Artifact"] == artifact
    changed = {**payload, "acknowledged": [work], "may_initialize": False}
    denied = discover_client.post(path, json=changed, headers=auth | {pin: "d" * 64})
    assert denied.status_code == 503 and not DiscoverViewportFact.objects.exists()
    accepted = discover_client.post(path, json=changed, headers=exact)
    assert accepted.status_code == 200 and accepted["X-ReaderPod-Django-Artifact"] == artifact
    assert accepted.json()["seen"] == [work]
    assert DiscoverViewportFact.objects.filter(work_key=work).count() == 1


@pytest.mark.django_db
def test_home_owner_window_reuses_existing_account_state_without_another_pager(discover_client, users, monkeypatch):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.discovery import service
    from apps.discovery.models import DiscoverRecommendationSnapshot

    picks, _ = _seed_cold_start_catalog()
    finished, muted, unread = (pick.catalog_item for pick in picks)
    alice, bob = users["alice"], users["bob"]
    LibraryItem.objects.create(user=alice, article=finished.article, progress_ratio=1.0)
    service.update_preferences(alice, preferred_topics=["AI", "astronomy"])
    service.update_preferences(bob, preferred_topics=["physics"])
    assert service.submit_feedback(
        user=alice, action="not_interested", target_type="article", target_value=str(muted.article_id)
    )
    monkeypatch.setenv("WORKER_SHARED_SECRET", "private-window-test-only")
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: "c" * 64)

    def no_second_pager(**_kwargs):
        pytest.fail("Home window receipt must not invoke backend candidate paging")

    monkeypatch.setattr("apps.discovery.service.build_discover_feed", no_second_pager)
    projection = {
        "X-Worker-Secret": "private-window-test-only",
        "X-ReaderPod-Discover-Projection": "owner-window",
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Window": f"{muted.url_hash},{unread.url_hash},{finished.url_hash}",
        "X-ReaderPod-Expected-Django-Artifact": "c" * 64,
    }

    def call(actor, **headers):
        auth = {
            "Authorization": f"Bearer tok-{actor}",
            "X-ReaderPod-Api-User-Id": users[actor].clerk_user_id,
        }
        return discover_client.get("/discover/feed", headers=projection | auth | headers)

    with CaptureQueriesContext(connection) as queries:
        first = call("alice")
    assert first.status_code == 200
    assert first["X-ReaderPod-Discover-Owner-Window"] == "owner-window-v1"
    assert first["X-ReaderPod-Discover-Completed-V3"] == "2"
    assert first["X-ReaderPod-Discover-Excluded"] == "0"
    assert first["X-ReaderPod-Django-Artifact"] == "c" * 64
    assert first["Cache-Control"] == "private, no-store" and "Authorization" in first["Vary"]
    assert first.json() == {"sections": [], "personalization_state": "personalized", "preferred_topics": ["ai", "astronomy"]}
    assert not any(q["sql"].split(maxsplit=1)[0].lower() in {"insert", "update", "delete"} for q in queries.captured_queries)
    assert not DiscoverRecommendationSnapshot.objects.exists()

    second = call("bob")
    assert second.status_code == 200
    assert second["X-ReaderPod-Discover-Completed-V3"] == second["X-ReaderPod-Discover-Excluded"] == "-"
    assert second.json()["preferred_topics"] == ["physics"]
    assert call("bob", **{"X-ReaderPod-Api-User-Id": alice.clerk_user_id}).status_code == 403
    assert call("alice", **{"X-Worker-Secret": ""}).status_code == 403
    assert call("alice", **{"X-ReaderPod-Expected-Django-Artifact": "d" * 64}).status_code == 503
    assert call("alice", **{"X-ReaderPod-Discover-Window": f"{unread.url_hash},{unread.url_hash}"}).status_code == 400
    assert call("alice", **{"X-ReaderPod-Discover-Window": ""}).status_code == 400
    podcast_only_headers = {key: value for key, value in projection.items() if key != "X-ReaderPod-Discover-Window"}
    podcast_only = discover_client.get("/discover/feed", headers=podcast_only_headers | {
        "Authorization": "Bearer tok-alice", "X-ReaderPod-Api-User-Id": alice.clerk_user_id,
    })
    assert podcast_only.status_code == 200
    assert podcast_only["X-ReaderPod-Discover-Completed-V3"] == podcast_only["X-ReaderPod-Discover-Excluded"] == "-"

    service.update_preferences(alice, personalization_enabled=False)
    disabled = call("alice")
    assert disabled["X-ReaderPod-Discover-Completed-V3"] == "2"
    assert disabled["X-ReaderPod-Discover-Excluded"] == "0"
    assert disabled.json()["preferred_topics"] == []


@pytest.mark.django_db
def test_home_owner_window_meaningful_history_and_explicit_unread_are_owner_scoped(discover_client, users, monkeypatch):
    from django.utils import timezone

    from apps.library.reading import apply_reading_change
    from apps.sync.models import ReadingHistoryEvent

    picks, _ = _seed_cold_start_catalog()
    rows = [pick.catalog_item for pick in picks]
    alice, bob = users["alice"], users["bob"]
    lib = LibraryItem.objects.create(user=alice, article=rows[0].article)
    clock = timezone.now() - timedelta(minutes=10)
    issues = {
        "X-Worker-Secret": "fixture-history-only",
        "X-ReaderPod-Discover-Projection": "owner-window",
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Window": ",".join(row.article.url_hash for row in rows),
    }
    monkeypatch.setenv("WORKER_SHARED_SECRET", "fixture-history-only")
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: None)
    policy = "X-ReaderPod-Discover-Read-History-Policy"
    history = "X-ReaderPod-Discover-Read-History-V1"

    def visit(actor, index, event_type, offset, duration=24, verified=True):
        ReadingHistoryEvent.objects.create(
            user=actor, verified_article=rows[index].article if verified else None,
            event_type=event_type, occurred_at=clock + timedelta(seconds=offset), duration_seconds=duration,
        )

    def home(actor):
        res = discover_client.get("/discover/feed", headers=issues | {
            "Authorization": f"Bearer tok-{actor}",
            "X-ReaderPod-Api-User-Id": users[actor].clerk_user_id,
        })
        assert res.status_code == 200
        assert res[policy] == "meaningful-v1" and res["X-ReaderPod-Discover-Completed-V3"] == "-"
        return res[history]

    visit(alice, 0, "read_session", 1)
    visit(alice, 1, "opened", 1)
    visit(alice, 2, "listened_session", 1)
    visit(alice, 2, "read_session", 1, duration=14)
    visit(alice, 2, "read_session", 1, verified=False)
    visit(bob, 2, "read_session", 1)
    assert home("alice") == "0"
    assert home("bob") == "2"

    at = clock + timedelta(seconds=40)
    fields = apply_reading_change(lib, {"read_action": "mark_unread", "read_revision": 0}, client_ts=at, sync=True)
    lib.save(update_fields=fields)
    assert lib.marked_unread_at == at and lib.marked_unread_revision == 1
    visit(alice, 0, "read_session", 39)
    visit(alice, 0, "read_session", 40)
    assert home("alice") == "-"
    fields = apply_reading_change(lib, {"progress_ratio": 0.7, "read_revision": 1},
                                  client_ts=clock + timedelta(seconds=70), sync=True)
    lib.save(update_fields=fields)
    assert home("alice") == "-"
    visit(alice, 0, "read_session", 41)
    assert home("alice") == "0"
    LibraryItem.objects.filter(pk=lib.pk).update(read_revision=2)  # legacy rollback writer: fence did not advance
    assert home("alice") == "-"
    assert home("bob") == "2"

@pytest.mark.django_db
def test_existing_public_read_receipt_replay_is_owner_only_and_does_not_requery_rights(
    discover_client, users, settings, monkeypatch,
):
    from uuid import uuid4

    from django.utils import timezone

    from apps.sync.models import ReadingHistoryEvent, SyncChangeLog

    picks, _ = _seed_cold_start_catalog()
    target = picks[0].catalog_item
    alice, bob = users["alice"], users["bob"]
    settings.WORKER_SHARED_SECRET = "synthetic-reading-receipt"
    artifact = "a" * 64
    monkeypatch.setattr("readerpod.release_readiness.mounted_artifact_id", lambda: artifact)
    proof = {
        "X-Worker-Secret": settings.WORKER_SHARED_SECRET,
        "X-ReaderPod-Api-User-Id": alice.clerk_user_id,
        "X-ReaderPod-Discover-Projection": "completed",
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Window": target.url_hash,
        "X-ReaderPod-Expected-Django-Artifact": artifact,
    }
    session = uuid4()
    payload = {
        "event_type": "valid_read", "dwell_seconds": 31,
        "session_id": str(session),
        "occurred_at": (timezone.now()-timedelta(seconds=31)).isoformat(),
        "publication_version": "b" * 64,
    }
    route = "/discover/reading-receipts-v1"

    def post(suffix="", data=payload, headers=proof):
        return discover_client.post(route+suffix, headers=headers, json=data)

    assert post(headers=proof | {"X-ReaderPod-Expected-Django-Artifact": "f" * 64}).status_code == 503
    assert post("/lookup").json()["status"] == "missing"
    assert not ReadingHistoryEvent.objects.exists()
    assert post().json() == {
        "accepted": True, "event_type": "valid_read", "content_source": "published_public_prose_v1",
        "session_id": str(session), "publication_version": payload["publication_version"],
    }
    assert ReadingHistoryEvent.objects.get(pk=session).user == alice
    assert SyncChangeLog.objects.filter(user=alice, entity_id=session).count() == 1
    assert not LibraryItem.objects.exists()
    DiscoverySource.objects.filter(pk=target.source_id).update(is_withdrawn=True)
    # Old success remains a private fact after withdrawal; cannot authorize new work.
    assert post("/lookup").json()["status"] == "matched"
    assert post("/lookup", data=payload | {"publication_version": "c" * 64}).json()["status"] == "conflict"
    assert post("/lookup", headers=proof | {"X-ReaderPod-Discover-Window": "d" * 64}).json()["status"] == "conflict"
    bob_headers = proof | {"X-ReaderPod-Api-User-Id": bob.clerk_user_id}
    assert post("/lookup", headers=bob_headers).json()["status"] == "missing"
    assert post(headers=bob_headers).json()["accepted"] is False
    assert post(data=payload | {"session_id": str(uuid4())}).json()["accepted"] is False
    assert post().json()["accepted"] is True
    assert ReadingHistoryEvent.objects.count() == SyncChangeLog.objects.filter(entity_id=session).count() == 1

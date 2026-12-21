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


def _seed_two_ranked_for_you_candidates():
    from django.utils import timezone

    picks, _ = _seed_cold_start_catalog()
    first, second = [pick.catalog_item for pick in picks[:2]]
    CatalogItem.objects.exclude(pk__in=(first.pk, second.pk)).update(is_suppressed=True)
    now = timezone.now()
    CatalogItem.objects.filter(pk=first.pk).update(
        quality_score=0.97, published_at=now, discovered_at=now, topics=["ai", "strategy"],
    )
    CatalogItem.objects.filter(pk=second.pk).update(
        quality_score=0.55, published_at=now - timedelta(days=7), topics=["ai", "strategy"],
    )
    return first, second


@pytest.fixture
def anon_discover_client():
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace="test_discovery_anon_api")
    test_api.add_router("/discover", discovery_router)
    return TestClient(test_api)


@pytest.mark.django_db
@pytest.mark.parametrize("legacy_status", [
    "restricted", "unverified", "verified_commercial", "verified_public_feed",
])
@pytest.mark.parametrize(("active", "withdrawn", "collect"), [
    (True, False, True), (True, True, False), (False, False, False), (False, True, False),
])
def test_rss_collection_follows_source_lifecycle_across_legacy_licenses(
    legacy_status, active, withdrawn, collect,
):
    """#79. The old license column may still be populated by a previous release."""
    from unittest.mock import Mock

    from django.db import connection

    source = DiscoverySource.objects.create(
        name="Public essays", feed_url="https://paulgraham.com/rss.xml",
        site_domain="paulgraham.com", is_active=active, is_withdrawn=withdrawn,
    )
    with connection.cursor() as cursor:
        cursor.execute("UPDATE discovery_source SET license_status = %s WHERE feed_url = %s",
                       [legacy_status, source.feed_url])
        assert cursor.rowcount == 1
    source.refresh_from_db()
    fetch = Mock(return_value=SAMPLE_RSS_XML)
    imported = ingest_rss_source(source, http_get=fetch)
    if collect:
        fetch.assert_called_once_with(source.feed_url)
    else:
        fetch.assert_not_called()
    expected = ["https://paulgraham.com/greatwork.html"] if collect else []
    assert [item.canonical_url for item in imported] == expected
    assert list(CatalogItem.objects.filter(source=source).values_list("canonical_url", flat=True)) == expected
    assert list(CanonicalArticle.objects.values_list("canonical_url", flat=True)) == expected


@pytest.mark.django_db
def test_legacy_editorial_rows_stay_stored_but_no_longer_select_discover(anon_discover_client):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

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

    # Seed ingestion is independent of sign-in; the old editorial table is
    # retained, not read for selection. Only the internal composer may run
    # without a product account.
    CatalogItem.objects.filter(pk=rss_items[0].pk).update(is_timeless_classic=True)
    picks, _ = _seed_cold_start_catalog()
    with CaptureQueriesContext(connection) as queries:
        body = build_discover_feed(user=None)
        for path in ("/discover/feed", "/discover/sections/top_picks", "/discover/sections/timeless_classics"):
            assert anon_discover_client.get(path).status_code == 401
    assert body["personalization_state"] == "cold_start_anonymous"
    sections = body["sections"]
    assert [section["section_key"] for section in sections] == ["trending"]
    assert sections[0]["cards"]
    for card in sections[0]["cards"]:
        assert card["reason"]["reason_type"] == "external_trending"
        assert card["reason"]["label"] == "External Trending · Hacker News"
        assert card["reason"]["is_external_signal"] is True
    assert not any("discovery_editorial_pick" in q["sql"].lower() for q in queries.captured_queries)
    assert EditorialPick.objects.filter(pk__in=[pick.pk for pick in picks], is_active=True).count() == 3
    assert CatalogItem.objects.get(pk=rss_items[0].pk).is_timeless_classic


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

    feed = discover_client.get("/discover/feed", headers={"Authorization": "Bearer tok-alice"}).json()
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
@pytest.mark.parametrize(("kind", "value", "key"), [
    ("author", "Ben Thompson", "ben-thompson"),
    ("source", "Stratechery.COM", "stratechery.com"),
    ("topic", "Writing", "writing"),
])
def test_dismissals_still_filter_cards_during_snapshot_failures_and_recovery(
    discover_client, users, monkeypatch, kind, value, key,
):
    """#814. Best-effort writes must not change the list a reader sees or the Edge receives."""
    from django.db import DatabaseError
    from django.utils import timezone

    from apps.discovery.models import DiscoverRecommendationSnapshot
    from apps.discovery.service import submit_feedback

    target, other = _seed_two_ranked_for_you_candidates()
    CatalogItem.objects.filter(pk=target.pk).update(topics=["ai", "writing"])
    alice = users["alice"]
    when = timezone.now()
    feedback = dict(user=alice, target_type=kind, target_value=value, event_at=when)
    submit_feedback(**feedback, action="not_interested")

    def read(reader, hidden):
        response = discover_client.get(
            "/discover/feed?topics=ai", headers={"Authorization": f"Bearer tok-{reader}"}
        )
        assert response.status_code == 200
        body = response.json()
        assert body[f"dismissed_{kind}s"] == ([key] if hidden else [])
        shown = {c["canonical_url"] for section in body["sections"] for c in section["cards"]}
        assert shown == ({other.canonical_url} if hidden else {target.canonical_url, other.canonical_url})

    def outage(*args, **kwargs):
        raise DatabaseError("snapshot unavailable")

    snapshots = DiscoverRecommendationSnapshot.objects.filter(user=alice, is_invalidated=False)
    with monkeypatch.context() as patch:
        patch.setattr(DiscoverRecommendationSnapshot.objects, "bulk_create", outage)
        read("alice", hidden=True)
        read("bob", hidden=False)
        assert not snapshots.exists()
    read("alice", hidden=True)
    assert snapshots.exists()
    submit_feedback(**feedback, action="undo_not_interested")
    submit_feedback(**feedback, action="not_interested")  # A replay loses the tie to the undo.
    read("alice", hidden=False)


@pytest.mark.django_db
def test_retired_license_and_vector_values_cannot_select_or_hide_current_cards(discover_client, users):
    """#79. Old containers can still write the physical columns during the expand phase."""
    import json

    from django.db import connection

    if connection.vendor != "postgresql":
        pytest.skip("The legacy vector column exists only on PostgreSQL")
    first, second = _seed_two_ranked_for_you_candidates()

    def ranked_urls():
        response = discover_client.get(
            "/discover/sections/for_you?topics=ai", headers={"Authorization": "Bearer tok-alice"}
        )
        assert response.status_code == 200
        return [card["canonical_url"] for card in response.json()["cards"]]

    expected = [first.canonical_url, second.canonical_url]
    assert ranked_urls() == expected
    with connection.cursor() as cursor:
        cursor.execute(
            "UPDATE discovery_user_preference SET interest_embedding = %s::jsonb WHERE user_id = %s",
            [json.dumps([1] + [0] * 767), users["alice"].id],
        )
        assert cursor.rowcount == 1
        for status, sign in [("restricted", -1), ("unverified", 1), ("verified_commercial", -1)]:
            cursor.execute("UPDATE discovery_source SET license_status = %s WHERE id = %s",
                           [status, first.source_id])
            assert cursor.rowcount == 1
            for item, direction in [(first, sign), (second, -sign)]:
                vector = json.dumps([direction] + [0] * 767)
                cursor.execute(
                    "UPDATE discovery_catalog_item SET embedding_vec = %s::vector, "
                    "embedding = %s::jsonb, embedding_model = 'legacy' WHERE id = %s",
                    [vector, vector, item.id],
                )
                assert cursor.rowcount == 1
            assert ranked_urls() == expected
    CatalogItem.objects.filter(pk=first.id).update(rights_state=CatalogItem.RightsState.WITHDRAWN)
    assert ranked_urls() == [second.canonical_url]


@pytest.mark.django_db
def test_section_detail_pagination_and_404(discover_client):
    _seed_two_ranked_for_you_candidates()
    path = "/discover/sections/for_you?limit=1&topics=ai"
    headers = {"Authorization": "Bearer tok-alice"}

    page1 = discover_client.get(path, headers=headers)
    assert page1.status_code == 200
    p1 = page1.json()
    assert p1["section_key"] == "for_you"
    assert len(p1["cards"]) == 1
    assert p1["next_cursor"] is not None

    page2 = discover_client.get(
        path + f"&cursor={p1['next_cursor']}", headers=headers
    )
    assert page2.status_code == 200
    assert len(page2.json()["cards"]) == 1
    assert page2.json()["next_cursor"] is None

    # Retired editorial sections cannot be revived through signed Django pagination.
    for slug in ("does_not_exist", "top_picks", "timeless_classics"):
        missing = discover_client.get("/discover/sections/" + slug, headers=headers)
        assert missing.status_code == 404 and missing.json()["code"] == "section_not_found"

    # Invalid cursor -> 400
    bad_cursor = discover_client.get(path + "&cursor=!!!bad!!!", headers=headers)
    assert bad_cursor.status_code == 400


@pytest.mark.django_db
@pytest.mark.parametrize("change", ["hide", "complete", "prepend", "withdraw"])
def test_continuation_requires_unchanged_shelf_after_update(discover_client, users, change):
    import base64
    import json

    from django.utils import timezone

    a, b = _seed_two_ranked_for_you_candidates()
    alice = users["alice"]
    headers = {"Authorization": "Bearer tok-alice"}

    def request(cursor=""):
        return discover_client.get(
            f"/discover/sections/for_you?limit=1&topics=ai&cursor={cursor}", headers=headers,
        )

    page = request().json()
    assert page["cards"][0]["canonical_url"] == a.canonical_url
    token = page["next_cursor"]
    assert token.startswith("pg.1.")
    assert request(token).json()["cards"][0]["canonical_url"] == b.canonical_url
    old = base64.urlsafe_b64encode(json.dumps({"offset": 1}).encode()).decode()
    for stale in (old, "1", "edge.1.0123456789abcdef01234567.1"):
        assert request(stale).status_code == 400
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
        now = timezone.now()
        CatalogItem.objects.filter(pk=a.pk).update(quality_score=0.22, published_at=now - timedelta(days=60))
        CatalogItem.objects.filter(pk=b.pk).update(quality_score=1, published_at=now)
    for stale in (old, token):
        denied = request(stale)
        assert denied.status_code == 400 and denied.json()["code"] == "invalid_cursor"
        assert "cards" not in denied.json()
    fresh = request().json()["cards"]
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
    full = discover_client.get(path, headers=auth).json()
    rails = [s for s in full["sections"] if s["section_key"] in ("for_you", "because_you_read")]
    assert len(rails) == 2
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
    assert not {"top_picks", "timeless_classics"}.intersection(
        scopes.get(snapshot_scope_key=f"user:{alice.id}:limit:10").payload_json["section_keys"]
    )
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
    anonymous = discover_client.get(path, headers=hint)
    assert anonymous.status_code == 401 and "X-ReaderPod-Discover-Policy" not in anonymous.headers
    invalid = discover_client.get(path, headers={"Authorization": "Bearer bad-token"} | hint)
    assert invalid.status_code == 401


@pytest.mark.django_db
def test_checked_top_window_has_only_scoped_ordinals_and_no_other_work(discover_client, users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    picks, _ = _seed_cold_start_catalog()
    marked, partial, outside = (p.catalog_item for p in picks)
    alice = users["alice"]
    LibraryItem.objects.create(user=alice, article=marked.article, progress_ratio=1.0)
    LibraryItem.objects.create(user=alice, article=partial.article, progress_ratio=0.97, state="archive")
    LibraryItem.objects.create(user=alice, article=outside.article, progress_ratio=1.0)
    path = "/discover/sections/top_picks"
    receipt = "X-ReaderPod-Discover-Completed-V3"
    field = "X-ReaderPod-Discover-Window"
    headers = {"X-ReaderPod-Discover-Projection-Version": "3", "X-ReaderPod-Discover-Projection": "completed", field: f"{partial.url_hash},{marked.url_hash}"}
    auth = {"Authorization": "Bearer tok-alice"}
    with CaptureQueriesContext(connection) as captured:
        result = discover_client.get(path, headers=auth | headers)
    assert result.status_code == 204 and not result.content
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
    assert len(captured.captured_queries) == 1
    assert "library_item" in captured.captured_queries[0]["sql"].lower()
    empty = discover_client.get(path, headers=auth | headers | {field: partial.url_hash})
    assert empty.status_code == 204 and empty[receipt] == "-"
    for candidate in ("", "bad", f"{partial.url_hash},{partial.url_hash}", ",".join(f"{i:064x}" for i in range(97))):
        denied = discover_client.get(path, headers=auth | headers | {field: candidate})
        assert denied.status_code == 400 and receipt not in denied.headers
    for candidate in (headers, headers | {"Authorization": "Bearer invalid-token"}):
        denied = discover_client.get(path, headers=candidate)
        assert denied.status_code == 401 and receipt not in denied.headers
    for slug in ("top_picks", "timeless_classics"):
        ordinary = discover_client.get(f"/discover/sections/{slug}", headers=auth)
        assert ordinary.status_code == 404 and ordinary.json()["code"] == "section_not_found"
        assert receipt not in ordinary.headers


@pytest.mark.django_db
def test_cursor_scope_survives_identical_order_without_crossing_user_or_filter(discover_client, users):
    _seed_cold_start_catalog()

    def request(scope="alice", topics="ai", lang="en", cursor="0"):
        headers = {"Authorization": f"Bearer tok-{scope}"} if scope else {}
        return discover_client.get(
            f"/discover/sections/for_you?limit=1&topics={topics}&preferred_lang={lang}&cursor={cursor}", headers=headers
        )

    first = request()
    assert first.status_code == 200 and first.json()["cards"]
    cursor = first.json()["next_cursor"]
    assert cursor and str(users["alice"].pk) not in cursor
    same = request(cursor=cursor)
    assert same.status_code == 200
    assert same.json()["cards"][0]["canonical_url"] != first.json()["cards"][0]["canonical_url"]
    assert request(topics="ai,ai", cursor=cursor).status_code == 200
    assert request("bob").json()["cards"] == first.json()["cards"]
    changed = [
        request("bob", cursor=cursor),
        request("", cursor=cursor),
        request(topics="ai,fiction", cursor=cursor),
        request(lang="zh-Hans", cursor=cursor),
        request(cursor=cursor.rsplit(".", 1)[0] + ".2"),
    ]
    statuses = [item.status_code for item in changed]
    assert statuses == [400, 401, 400, 400, 400], statuses
    for stale in changed:
        assert "cards" not in stale.json()
        if stale.status_code == 400:
            assert stale.json()["code"] == "invalid_cursor"
        assert "X-ReaderPod-Discover-Policy" not in stale.headers


@pytest.mark.django_db
def test_authoritative_personal_response_carries_no_identity_or_read_receipt(discover_client, users):
    header = "X-ReaderPod-Discover-Policy"
    for path in ("/discover/sections/for_you", "/discover/sections/because_you_read", "/discover/related"):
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
    first, second = _seed_two_ranked_for_you_candidates()
    alice = users["alice"]
    completed = LibraryItem.objects.create(user=alice, article=first.article, progress_ratio=1.0)
    LibraryItem.objects.create(user=alice, article=second.article, progress_ratio=0.97, state="archive")
    path = "/discover/feed?topics=ai"
    auth = {"Authorization": "Bearer tok-alice"}

    def urls(response):
        assert response.status_code == 200
        return {c["canonical_url"] for s in response.json()["sections"] for c in s["cards"]}

    feed = discover_client.get(path, headers=auth)
    assert first.canonical_url not in urls(feed)
    assert second.canonical_url in urls(feed)
    detail = discover_client.get("/discover/sections/for_you?limit=1&topics=ai", headers=auth)
    assert detail.status_code == 200
    assert [c["canonical_url"] for c in detail.json()["cards"]] == [second.canonical_url]
    assert detail.json()["next_cursor"] is None
    completed.progress_ratio = 0
    completed.save(update_fields=["progress_ratio"])
    assert first.canonical_url in urls(discover_client.get(path, headers=auth))


@pytest.mark.django_db
def test_private_refresh_returns_only_the_confirmed_intersection_to_its_projection(discover_client, users):
    from apps.discovery.models import DiscoverRecommendationSnapshot

    picks, _ = _seed_cold_start_catalog()
    alice = users["alice"]
    marked, unfinished, unrequested = (p.catalog_item for p in picks)
    LibraryItem.objects.create(user=alice, article=marked.article, progress_ratio=1.0)
    LibraryItem.objects.create(user=alice, article=unfinished.article, progress_ratio=0.97)
    LibraryItem.objects.create(user=alice, article=unrequested.article, progress_ratio=1.0)
    UserPreference.objects.create(user=alice, personalization_enabled=False)
    path = "/discover/feed"
    auth = {"Authorization": "Bearer tok-alice"}
    hint = {"X-ReaderPod-Discover-Projection-Version": "3", "X-ReaderPod-Discover-Projection": "personalized"}
    window = "X-ReaderPod-Discover-Window"
    receipt = "X-ReaderPod-Discover-Completed-V3"
    candidates = {window: f"{unfinished.url_hash},{marked.url_hash}"}
    internal = discover_client.get(path, headers=auth | hint | candidates)
    assert internal.status_code == 200
    assert internal[receipt] == "1"
    assert internal["X-ReaderPod-Discover-Policy"] == "completed-v3"
    assert "X-ReaderPod-Discover-Completed" not in internal.headers
    projection = {"X-ReaderPod-Discover-Projection": "personalized"}
    # During the additive Django-first phase, the predecessor Worker has no version or
    # window. Its stock response must never be mistaken for a completed-v3 receipt.
    predecessor = discover_client.get(path, headers=auth | projection)
    assert predecessor.status_code == 200
    assert receipt not in predecessor.headers and "X-ReaderPod-Discover-Policy" not in predecessor.headers
    assert predecessor["Cache-Control"] == "private, no-store"
    for old in (projection | candidates, projection | {"X-ReaderPod-Discover-Projection-Version": "2"}):
        denied = discover_client.get(path, headers=auth | old)
        assert denied.status_code == 503 and not denied.content
        assert receipt not in denied.headers and "X-ReaderPod-Discover-Policy" not in denied.headers
    nowindow = discover_client.get(path, headers=auth | hint)
    assert nowindow.status_code == 200 and nowindow["X-ReaderPod-Discover-Policy"] == "completed-v3"
    assert receipt not in nowindow.headers
    empty = discover_client.get(path, headers=auth | hint | {window: unfinished.url_hash})
    assert empty.status_code == 200 and empty[receipt] == "-"
    assert empty["Cache-Control"] == "private, no-store"
    assert "Authorization" in empty["Vary"]
    assert "completed" not in str(empty.json()).lower()
    assert internal["Cache-Control"] == "private, no-store"
    assert "Authorization" in internal["Vary"]
    assert internal.json()["personalization_state"] == "personalization_disabled"
    assert internal.json()["sections"] == []
    assert "completed" not in str(internal.json()).lower()
    assert all(marked.url_hash not in str(s.payload_json) for s in DiscoverRecommendationSnapshot.objects.all())
    for other in (auth, auth | hint, hint | candidates, auth | candidates,
                  auth | hint | {window: "bad"},
                  auth | hint | {window: ",".join(f"{i:064x}" for i in range(97))}):
        response = discover_client.get(path, headers=other)
        assert response.status_code == (200 if "Authorization" in other else 401)
        assert receipt not in response.headers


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
        home = discover_client.get("/discover/feed?topics=ai", headers=headers)
        detail = discover_client.get("/discover/sections/for_you?topics=ai", headers=headers)
        related = discover_client.get("/discover/related?article_id=" + str(anchor.article_id), headers=headers)
        assert home.status_code == detail.status_code == related.status_code == 200

        def shown(cards):
            return target.canonical_url in {row["canonical_url"] for row in cards}
        return [
            shown([c for section in home.json()["sections"] for c in section["cards"]]),
            shown(detail.json()["cards"]),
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
        response = discover_client.get("/discover/feed", headers=headers)
        assert response.status_code == 200
        body = response.json()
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
    assert cards and all(c["reason"]["anchor_article_id"] == str(anchor.article_id) for c in cards)
    assert any(c["article_id"] == str(target.article_id) for c in cards)
    reset = discover_client.post(
        "/discover/preferences/reset", json={"scope": "history"},
        headers={**headers, "Idempotency-Key": "r01-reset-history"},
    )
    assert reset.status_code == 200
    assert "because_you_read" not in home()[1]


@pytest.mark.django_db
def test_d_r01_only_written_completions_are_read_anchors(discover_client, users):
    picks, _ = _seed_cold_start_catalog()
    anchor, audio = [p.catalog_item for p in picks[:2]]
    audio.content_kind = CatalogItem.ContentKind.PODCAST_EPISODE
    audio.save(update_fields=["content_kind"])
    headers = {"Authorization": "Bearer tok-alice"}

    def completion(item):
        assert record_engagement_event(user=users["alice"], catalog_item_id=item.pk, event_type="completion")
        res = discover_client.get("/discover/sections/because_you_read", headers=headers)
        assert res.status_code == 200
        return res.json()["cards"]

    assert completion(audio) == []
    cards = completion(anchor)
    assert cards and all(c["reason"]["anchor_article_id"] == str(anchor.article_id) for c in cards)
    anchor.source.is_withdrawn = True
    anchor.source.save(update_fields=["is_withdrawn"])
    assert not discover_client.get("/discover/sections/because_you_read", headers=headers).json()["cards"]


@pytest.mark.django_db
def test_d_r01_trending_rechecks_existing_aggregate_without_mutation(discover_client):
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
        res = discover_client.get("/discover/sections/trending", headers={"Authorization": "Bearer tok-alice"})
        assert res.status_code == 200
        return {c["catalog_item_id"] for c in res.json()["cards"]}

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
def test_unsaved_completion_is_shared_private_evidence_not_a_bare_open_or_queue_save(discover_client, users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    target, other = _seed_two_ranked_for_you_candidates()
    alice = {"Authorization": "Bearer tok-alice"}
    bob = {"Authorization": "Bearer tok-bob"}
    first = "/discover/sections/for_you?limit=1&topics=ai"
    completed_window_path = "/discover/sections/top_picks"
    card_window = {
        "X-ReaderPod-Discover-Projection-Version": "3",
        "X-ReaderPod-Discover-Projection": "completed",
        "X-ReaderPod-Discover-Window": other.url_hash + "," + target.url_hash,
    }
    receipt = "X-ReaderPod-Discover-Completed-V3"

    def visible(headers):
        response = discover_client.get("/discover/feed?topics=ai", headers=headers)
        assert response.status_code == 200
        feed = {card["canonical_url"] for shelf in response.json()["sections"] for card in shelf["cards"]}
        response = discover_client.get(first, headers=headers)
        assert response.status_code == 200
        cards = response.json()["cards"]
        return target.canonical_url in feed, bool(cards and target.canonical_url == cards[0]["canonical_url"])

    def signal(kind, seconds):
        response = discover_client.post(
            "/discover/events", headers=alice,
            json={"catalog_item_id": str(target.id), "event_type": kind, "dwell_seconds": seconds},
        )
        assert response.status_code == 202
        return response.json()["accepted"]

    def proof(headers):
        with CaptureQueriesContext(connection) as queries:
            res = discover_client.get(completed_window_path, headers=headers | card_window)
        assert res.status_code == 204 and not res.content
        assert len(queries.captured_queries) == 1
        return res[receipt]

    assert visible(alice) == (True, True) and proof(alice) == "-"
    old_next = discover_client.get(first, headers=alice).json()["next_cursor"]
    assert old_next
    assert not signal("valid_read", None)
    assert not signal("valid_read", 14)
    assert signal("valid_read", 15)
    # Personal recall skips candidates it already used as a reading signal.
    # Top Picks uses completion only, so this good read must not mark it read.
    assert proof(alice) == "-" and proof(bob) == "-"
    assert signal("completion", 120) and signal("completion", 120)
    assert not LibraryItem.objects.filter(user=users["alice"]).exists()
    assert proof(alice) == "1" and proof(bob) == "-"
    assert visible(alice) == (False, False)
    assert visible(bob) == (True, True)
    assert discover_client.get(first).status_code == 401
    assert discover_client.get(first + "&cursor=" + old_next, headers=alice).status_code == 400
    personal = discover_client.get(
        "/discover/feed?topics=ai",
        headers=alice | card_window | {"X-ReaderPod-Discover-Projection": "personalized"},
    )
    assert personal.status_code == 200 and personal[receipt] == "1"
    assert receipt not in str(personal.json()) and target.url_hash not in str(personal.json())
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
def test_for_you_bounded_complete_traversal_and_same_cursor_recovery_issue_294(discover_client, users, monkeypatch):
    import hashlib
    from datetime import UTC, datetime, timedelta

    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.discovery.service import SQL_BOUNDED_RECALL_LIMIT

    base_now = datetime(2026, 12, 16, 12, 0, tzinfo=UTC)
    clock = {"now": base_now}
    monkeypatch.setattr("apps.discovery.service.timezone.now", lambda: clock["now"])

    source = DiscoverySource.objects.create(
        name="Issue 294 Journal",
        site_domain="journal-294.example.org",
        feed_url="https://journal-294.example.org/rss",
    )
    total = SQL_BOUNDED_RECALL_LIMIT + 70  # Exceeds Phase 1 recall cap cleanly (220 rows)
    articles = []
    items = []
    for idx in range(total):
        domain = f"pub-{idx % 40}.example.org"
        url = f"https://{domain}/essays/work-{idx}"
        url_hash = hashlib.sha256(url.encode()).hexdigest()
        published_at = (
            base_now - timedelta(days=400 + idx)
            if idx % 4 == 0
            else base_now - timedelta(hours=idx % 36, minutes=idx % 60)
        )
        discovered_at = base_now - timedelta(minutes=idx)
        article = CanonicalArticle(
            url_hash=url_hash,
            canonical_url=url,
            source_domain=domain,
            title=f"Technical study on distributed systems {idx}",
            access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        )
        articles.append(article)
        items.append(
            CatalogItem(
                source=source,
                article=article,
                url_hash=url_hash,
                canonical_url=url,
                title=article.title,
                summary=f"Detailed essay exploring systems architecture {idx}.",
                authors=[{"name": f"Author {idx % 30}", "slug": f"author-{idx % 30}"}],
                source_name=domain,
                source_domain=domain,
                topics=["ai"] if idx % 3 == 0 else ["science"],
                quality_score=0.88 if idx % 3 == 0 else 0.78,
                triage_action=CatalogItem.TriageAction.PASS,
                published_at=published_at,
                discovered_at=discovered_at,
                ranking_features={
                    "timeliness_type": "breaking_news" if idx % 2 == 0 else "evergreen_deep",
                    "source_prior": 0.6,
                },
            )
        )
    CanonicalArticle.objects.bulk_create(articles)
    CatalogItem.objects.bulk_create(items)

    alice_headers = {"Authorization": "Bearer tok-alice"}
    bob_headers = {"Authorization": "Bearer tok-bob"}

    # Complete one item for Alice only; must be excluded for Alice and remain visible for Bob.
    completed_item = items[5]
    LibraryItem.objects.create(user=users["alice"], article=completed_item.article, progress_ratio=1.0)

    seen_urls: set[str] = set()
    cursor: str | None = None
    pages = 0
    saved_retry_cursor: str | None = None
    saved_retry_urls: list[str] | None = None

    while True:
        path = "/discover/sections/for_you?limit=25&topics=ai" + (f"&cursor={cursor}" if cursor else "")
        with CaptureQueriesContext(connection) as queries:
            resp = discover_client.get(path, headers=alice_headers)
        assert resp.status_code == 200, (pages, resp.content)
        # Every page stays strictly bounded in SQL queries (no per-card N+1).
        assert len(queries) <= 20, len(queries)
        data = resp.json()
        page_urls = [c["canonical_url"] for c in data["cards"]]
        if pages == 3:
            saved_retry_cursor = cursor
            saved_retry_urls = page_urls
        for url in page_urls:
            assert url not in seen_urls, f"duplicate url {url}"
            assert url != completed_item.canonical_url, "completed item leaked for Alice"
            seen_urls.add(url)
        pages += 1
        assert pages <= 20
        next_cursor = data["next_cursor"]
        if next_cursor is None:
            break
        assert next_cursor != cursor
        cursor = next_cursor

    # All non-completed items (including historical tail past SQL_BOUNDED_RECALL_LIMIT) must be reached.
    assert len(seen_urls) == total - 1

    # Same-cursor retry remains stable even after wall-clock advances by 15 minutes.
    assert saved_retry_cursor and saved_retry_urls
    clock["now"] = base_now + timedelta(minutes=15)
    retried = discover_client.get(
        f"/discover/sections/for_you?limit=25&topics=ai&cursor={saved_retry_cursor}",
        headers=alice_headers,
    )
    assert retried.status_code == 200
    assert [c["canonical_url"] for c in retried.json()["cards"]] == saved_retry_urls

    # Account isolation: Alice's cursor is rejected for Bob and guest, and Bob still sees Alice's completed item.
    assert (
        discover_client.get(
            f"/discover/sections/for_you?limit=25&topics=ai&cursor={saved_retry_cursor}",
            headers=bob_headers,
        ).status_code
        == 400
    )
    # Guests stop at authentication, before cursor decoding or article lookup.
    with CaptureQueriesContext(connection) as guest_queries:
        guest = discover_client.get(
            f"/discover/sections/for_you?limit=25&topics=ai&cursor={saved_retry_cursor}",
        )
    assert guest.status_code == 401
    assert len(guest_queries) == 0
    bob_seen: set[str] = set()
    bob_cursor: str | None = None
    while True:
        bob_resp = discover_client.get(
            "/discover/sections/for_you?limit=50&topics=ai" + (f"&cursor={bob_cursor}" if bob_cursor else ""),
            headers=bob_headers,
        )
        assert bob_resp.status_code == 200
        bob_data = bob_resp.json()
        bob_seen.update(c["canonical_url"] for c in bob_data["cards"])
        bob_cursor = bob_data["next_cursor"]
        if bob_cursor is None:
            break
    assert completed_item.canonical_url in bob_seen
    assert len(bob_seen) == total

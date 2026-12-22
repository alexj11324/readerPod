import json
from datetime import UTC, datetime, timedelta

import pytest
from django.test import Client
from django.utils import timezone

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.ingestion import service as ingestion_service
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.ingestion.service import (
    MAX_BACKOFF_MINUTES,
    FeedFetchError,
    FetchedFeedResponse,
    compute_backoff_minutes,
    poll_feed_source,
)
from apps.library.models import LibraryItem

SAMPLE_RSS_XML = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Paul Graham Essays</title>
    <link>https://paulgraham.com</link>
    <description>Essays</description>
    <item>
      <title>How to Do Great Work</title>
      <link>https://paulgraham.com/greatwork.html?utm_source=rss</link>
      <author>Paul Graham</author>
      <pubDate>Mon, 07 Dec 2026 10:00:00 GMT</pubDate>
      <description>A long essay about finding and doing great work.</description>
    </item>
    <item>
      <title>Read This Too</title>
      <link>https://paulgraham.com/read.html</link>
      <description>Why reading matters.</description>
    </item>
  </channel>
</rss>
"""

SAMPLE_RSS_XML_WITH_NEW_ENTRY = """<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0">
  <channel>
    <title>Paul Graham Essays</title>
    <link>https://paulgraham.com</link>
    <item>
      <title>How to Do Great Work</title>
      <link>https://paulgraham.com/greatwork.html</link>
      <description>Duplicate entry.</description>
    </item>
    <item>
      <title>Brand New Essay</title>
      <link>https://paulgraham.com/brandnew.html</link>
      <description>Fresh entry for inbox.</description>
    </item>
  </channel>
</rss>
"""


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(clerk_user_id="rss_alice", email="alice@example.com")
    bob = UserProfile.objects.create(clerk_user_id="rss_bob", email="bob@example.com")
    return {"alice": alice, "bob": bob}


@pytest.fixture
def auth_client(monkeypatch, users):
    token_map = {"tok-alice": users["alice"], "tok-bob": users["bob"]}
    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, req, tok: token_map.get(tok))
    return Client()


def _headers(token: str) -> dict[str, str]:
    return {"HTTP_AUTHORIZATION": f"Bearer {token}"}


@pytest.mark.django_db
def test_subscribe_list_and_unsubscribe_preserves_queue_and_archive(auth_client, monkeypatch, users):
    def fake_fetch(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
        return FetchedFeedResponse(
            status_code=200,
            body=SAMPLE_RSS_XML,
            etag='"etag-v1"',
            last_modified="Mon, 07 Dec 2026 10:00:00 GMT",
        )

    monkeypatch.setattr(ingestion_service, "default_feed_fetcher", fake_fetch)

    # Subscribe -> 201 and ingests 2 entries into Alice's Inbox
    resp = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://paulgraham.com/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resp.status_code == 201
    sub = resp.json()
    assert sub["title"] == "Paul Graham Essays"
    assert sub["status"] == "active"
    assert sub["last_error_code"] is None

    alice_items = list(LibraryItem.objects.filter(user=users["alice"]).order_by("article__canonical_url"))
    assert len(alice_items) == 2
    assert all(i.state == LibraryItem.State.INBOX for i in alice_items)
    assert all(i.saved_via == LibraryItem.SavedVia.RSS for i in alice_items)

    # Move one item to Queue and one to Archive
    alice_items[0].state = LibraryItem.State.QUEUE
    alice_items[0].tags = ["must-read"]
    alice_items[0].save(update_fields=["state", "tags"])
    alice_items[1].state = LibraryItem.State.ARCHIVE
    alice_items[1].save(update_fields=["state"])

    # List subscriptions -> Alice sees 1, Bob sees 0
    list_alice = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert list_alice.status_code == 200
    assert len(list_alice.json()["subscriptions"]) == 1

    list_bob = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-bob"))
    assert list_bob.json()["subscriptions"] == []

    # Bob cannot unsubscribe Alice's feed
    bob_del = auth_client.delete(
        f"/v1/feeds/subscriptions/{sub['id']}", **_headers("tok-bob")
    )
    assert bob_del.status_code == 404

    # Alice unsubscribes -> 204, Queue & Archive items are strictly preserved!
    alice_del = auth_client.delete(
        f"/v1/feeds/subscriptions/{sub['id']}", **_headers("tok-alice")
    )
    assert alice_del.status_code == 204
    assert FeedSubscription.objects.filter(user=users["alice"]).count() == 0

    remaining = list(LibraryItem.objects.filter(user=users["alice"]).order_by("article__canonical_url"))
    assert len(remaining) == 2
    assert remaining[0].state == LibraryItem.State.QUEUE
    assert remaining[0].tags == ["must-read"]
    assert remaining[1].state == LibraryItem.State.ARCHIVE


@pytest.mark.django_db
@pytest.mark.parametrize("first,second", [("alice", "bob"), ("bob", "alice")])
@pytest.mark.parametrize(
    "etag,modified",
    [('"v1"', ""), ("", "Mon, 07 Dec 2026 10:00:00 GMT"), ('"v1"', "Mon, 07 Dec 2026 10:00:00 GMT")],
)
def test_later_subscribers_receive_unchanged_feeds_once(auth_client, monkeypatch, users, first, second, etag, modified):
    from apps.extraction.models import ImportJob

    resource = "/v1/feeds/subscriptions"
    url = "https://paulgraham.com/rss.xml"
    calls = []

    def unchanged(url, tag, date):
        calls.append((tag, date))
        if tag or date:
            return FetchedFeedResponse(status_code=304)
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag=etag, last_modified=modified)

    def subscribe(owner):
        reply = auth_client.post(
            resource, data=json.dumps({"feed_url": url}), content_type="application/json", **_headers(f"tok-{owner}")
        )
        assert reply.status_code == 201
        return reply.json()["id"]

    def subscriptions(owner):
        reply = auth_client.get(resource, **_headers(f"tok-{owner}"))
        assert reply.status_code == 200
        return [row["id"] for row in reply.json()["subscriptions"]]

    monkeypatch.setattr(ingestion_service, "default_feed_fetcher", unchanged)
    original = subscribe(first)
    feed = FeedSource.objects.get()
    assert poll_feed_source(feed).status == "not_modified"
    retained = LibraryItem.objects.filter(user=users[first]).order_by("pk").first()
    retained.state = LibraryItem.State.ARCHIVE
    retained.tags = ["personal"]
    retained.save()

    following = subscribe(second)
    assert following != original
    assert subscribe(second) == following
    assert subscriptions(first) == [original]
    assert subscriptions(second) == [following]
    # Spec 011 FR-006 (Phase 1B): Warm feed join makes 0 upstream fetches, preserves
    # ETag/Last-Modified, and immediately backfills Zone A public entries for `second`.
    assert calls == [("", ""), (etag, modified)]
    feed.refresh_from_db()
    assert (feed.etag, feed.last_modified) == (etag, modified)
    saved = LibraryItem.objects.filter(user=users[second])
    assert saved.count() == 2
    assert all(item.state == LibraryItem.State.INBOX and not item.tags for item in saved)
    assert set(saved.values_list("article_id", flat=True)) == set(
        LibraryItem.objects.filter(user=users[first]).values_list("article_id", flat=True)
    )

    # Next shared poll stays conditional (304 Not Modified) and recovers ImportJobs for both users.
    result = poll_feed_source(feed, create_import_jobs=True)
    assert result.status == "not_modified"
    assert result.entries_created == 0
    assert {job["user_id"] for job in result.new_import_jobs} == {str(u.pk) for u in users.values()}
    assert calls[-1] == (etag, modified)

    # Replaying an existing subscription keeps conditional fetching and cannot duplicate items or import jobs.
    assert subscribe(second) == following
    feed.refresh_from_db()
    assert poll_feed_source(feed).status == "not_modified"
    assert calls[-1] == (etag, modified)
    assert LibraryItem.objects.count() == ImportJob.objects.count() == 4

    for owner, expected in [(second, 404), (first, 204), (first, 404)]:
        deleted = auth_client.delete(f"{resource}/{original}", **_headers(f"tok-{owner}"))
        assert deleted.status_code == expected
    assert subscriptions(first) == []
    assert subscriptions(second) == [following]
    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML_WITH_NEW_ENTRY))
    assert set(saved.values_list("article__canonical_url", flat=True)) == {
        "https://paulgraham.com/greatwork.html",
        "https://paulgraham.com/read.html",
        "https://paulgraham.com/brandnew.html",
    }
    assert LibraryItem.objects.filter(user=users[first]).count() == 2
    retained.refresh_from_db()
    assert retained.state == LibraryItem.State.ARCHIVE and retained.tags == ["personal"]


@pytest.mark.django_db(transaction=True)
@pytest.mark.parametrize("owners", [("alice", "bob"), ("alice", "alice")])
def test_simultaneous_first_subscriptions_share_one_source(users, owners):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connection, connections

    from apps.extraction.models import ImportJob

    if connection.vendor != "postgresql":
        pytest.skip("Concurrent feed inserts require PostgreSQL transactions.")
    gate = Barrier(2, timeout=15)

    def first_fetch(*_):
        gate.wait()
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"v1"')

    def follow(owner):
        try:
            return ingestion_service.subscribe_user_to_feed(
                users[owner], "https://paulgraham.com/rss.xml", fetcher=first_fetch
            ).pk
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=2) as pool:
        ids = list(pool.map(follow, owners))
    source = FeedSource.objects.get()
    # Spec 011 FR-006 (Phase 1B): Warm FeedSource retains ETag even when a second reader joins.
    assert source.etag == '"v1"'
    assert len(set(ids)) == FeedSubscription.objects.count() == len(set(owners))
    for name in set(owners):
        assert LibraryItem.objects.filter(user=users[name]).count() == 2
        assert ImportJob.objects.filter(user=users[name]).count() == 2


@pytest.mark.django_db
@pytest.mark.parametrize("failures", [0, 1, 3])
def test_feed_join_requests_one_full_poll_without_shortening_backoff(users, failures):
    now = timezone.now()
    later = now + timedelta(hours=2)
    url = "https://example.org/writer/feed.xml"
    feed = FeedSource.objects.create(
        canonical_feed_url=url, etag='"v2"', last_modified="Mon, 07 Dec 2026 10:00:00 GMT",
        consecutive_failures=failures, next_poll_at=later,
    )
    first = ingestion_service.subscribe_user_to_feed(users["alice"], url, now=now)
    feed.refresh_from_db()
    assert feed.next_poll_at == (later if failures else now)
    assert (feed.etag, feed.last_modified) == ("", "")
    assert feed.consecutive_failures == failures

    replay = ingestion_service.subscribe_user_to_feed(users["alice"], url, now=now + timedelta(seconds=10))
    assert replay.pk == first.pk
    ingestion_service.subscribe_user_to_feed(users["bob"], url, now=now + timedelta(seconds=20))
    feed.refresh_from_db()
    assert feed.next_poll_at == (later if failures else now)
    result = poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML))
    assert result.entries_created == 4


@pytest.mark.django_db
@pytest.mark.parametrize("tag,date", [('"old"', ""), ("", "Mon, 07 Dec 2026 10:00:00 GMT")])
def test_join_mid_poll_keeps_the_full_refresh_due(users, tag, date):
    now = timezone.now()
    url = "https://example.org/author/feed.xml"
    feed = FeedSource.objects.create(canonical_feed_url=url, etag=tag, last_modified=date, next_poll_at=now)
    FeedSubscription.objects.create(user=users["alice"], feed=feed)

    def old_poll(_, etag, modified):
        assert (etag, modified) == (tag, date)
        ingestion_service.subscribe_user_to_feed(users["bob"], url, now=now)
        return FetchedFeedResponse(status_code=304)

    result = poll_feed_source(feed, fetcher=old_poll, now=now)
    feed.refresh_from_db()
    assert feed.next_poll_at == result.next_poll_at == now
    assert (feed.etag, feed.last_modified) == ("", "")
    assert poll_feed_source(
        feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML)
    ).entries_created == 4


@pytest.mark.django_db
def test_subscribe_rejects_ssrf_and_invalid_feed(auth_client, monkeypatch):
    # SSRF private URL -> 422
    r_ssrf = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "http://127.0.0.1/feed.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_ssrf.status_code == 422

    # Invalid HTML / non-feed body -> 422
    monkeypatch.setattr(
        ingestion_service,
        "default_feed_fetcher",
        lambda url, etag="", lm="": FetchedFeedResponse(status_code=200, body="<html>not a feed</html>"),
    )
    r_invalid = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://example.com/not-a-feed"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert r_invalid.status_code == 422


@pytest.mark.django_db
def test_etag_last_modified_incremental_poll_and_dedup(users):
    alice = users["alice"]
    feed = FeedSource.objects.create(
        canonical_feed_url="https://paulgraham.com/rss.xml",
        title="Paul Graham Essays",
        etag='"etag-v1"',
        last_modified="Mon, 07 Dec 2026 10:00:00 GMT",
        poll_interval_minutes=60,
    )
    FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)

    seen_headers: list[tuple[str, str]] = []
    t0 = datetime(2026, 12, 7, 12, 0, tzinfo=UTC)

    # First poll: 304 Not Modified -> sends ETag & Last-Modified, creates 0 items
    def fetch_304(url: str, etag: str, last_modified: str) -> FetchedFeedResponse:
        seen_headers.append((etag, last_modified))
        return FetchedFeedResponse(status_code=304)

    res_304 = poll_feed_source(feed, fetcher=fetch_304, now=t0)
    assert res_304.status == "not_modified"
    assert res_304.entries_created == 0
    assert seen_headers == [('"etag-v1"', "Mon, 07 Dec 2026 10:00:00 GMT")]
    feed.refresh_from_db()
    # Spec 011 FR-005: Free-only direct RSS resolves to 360m (FEED_POLL_FREE_DIRECT_MINUTES).
    assert feed.poll_interval_minutes == 360
    assert feed.next_poll_at == t0 + timedelta(minutes=360)

    # Second poll: 200 OK with 2 entries -> creates 2 Inbox items and updates ETag
    t1 = t0 + timedelta(hours=1)
    res_200 = poll_feed_source(
        feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(
            status_code=200,
            body=SAMPLE_RSS_XML,
            etag='"etag-v2"',
            last_modified="Mon, 07 Dec 2026 13:00:00 GMT",
        ),
        now=t1,
    )
    assert res_200.status == "ok"
    assert res_200.entries_created == 2
    assert res_200.entries_skipped == 0
    feed.refresh_from_db()
    assert feed.etag == '"etag-v2"'

    # Promote first entry to Queue so we verify dedup preserves Queue state
    greatwork = LibraryItem.objects.get(
        user=alice, article__canonical_url="https://paulgraham.com/greatwork.html"
    )
    greatwork.state = LibraryItem.State.QUEUE
    greatwork.note = "Keep this note"
    greatwork.save(update_fields=["state", "note"])

    # Third poll: 1 duplicate entry + 1 new entry -> creates 1, skips 1, preserves Queue item
    t2 = t1 + timedelta(hours=1)
    res_dedup = poll_feed_source(
        feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(
            status_code=200,
            body=SAMPLE_RSS_XML_WITH_NEW_ENTRY,
            etag='"etag-v3"',
        ),
        now=t2,
    )
    assert res_dedup.status == "ok"
    assert res_dedup.entries_created == 1
    assert res_dedup.entries_skipped == 1

    greatwork.refresh_from_db()
    assert greatwork.state == LibraryItem.State.QUEUE
    assert greatwork.note == "Keep this note"
    assert LibraryItem.objects.filter(user=alice).count() == 3


@pytest.mark.django_db
def test_exponential_backoff_and_error_recovery(users):
    alice = users["alice"]
    # Spec 011 FR-005: Pro direct RSS uses 60m base cadence, preserving the exact
    # 60 -> 120 -> 240 -> 480 exponential backoff progression tested below.
    alice.pro_entitlement_active = True
    alice.save(update_fields=["pro_entitlement_active"])
    feed = FeedSource.objects.create(
        canonical_feed_url="https://flaky.example.com/feed.xml",
        title="Flaky Feed",
        poll_interval_minutes=60,
    )
    sub = FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)

    t0 = datetime(2026, 12, 7, 12, 0, tzinfo=UTC)

    # Failure 1 (HTTP 503): backoff = 60 * 2^1 = 120m
    r1 = poll_feed_source(feed, fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=503), now=t0)
    assert r1.status == "error"
    assert r1.error_code == "http_503"
    assert r1.consecutive_failures == 1
    assert r1.next_poll_at == t0 + timedelta(minutes=120)
    sub.refresh_from_db()
    assert sub.status == FeedSubscription.Status.ACTIVE

    # Failure 2 (timeout): backoff = 60 * 2^2 = 240m
    def raise_timeout(u, e, lm):
        raise FeedFetchError("timeout", error_code="timeout")

    r2 = poll_feed_source(feed, fetcher=raise_timeout, now=t0)
    assert r2.status == "error"
    assert r2.error_code == "timeout"
    assert r2.consecutive_failures == 2
    assert r2.next_poll_at == t0 + timedelta(minutes=240)

    # Failure 3 (HTTP 500): backoff = 60 * 2^3 = 480m, subscription marked ERROR
    r3 = poll_feed_source(feed, fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=500), now=t0)
    assert r3.consecutive_failures == 3
    assert r3.next_poll_at == t0 + timedelta(minutes=480)
    sub.refresh_from_db()
    assert sub.status == FeedSubscription.Status.ERROR

    # Cap check: high failure count caps at MAX_BACKOFF_MINUTES (1440m / 24h)
    assert compute_backoff_minutes(60, 10) == MAX_BACKOFF_MINUTES

    # Recovery on 304 Not Modified: resets failures, clears last_error_code, restores ACTIVE
    r_ok = poll_feed_source(feed, fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=304), now=t0)
    assert r_ok.status == "not_modified"
    assert r_ok.consecutive_failures == 0
    feed.refresh_from_db()
    assert feed.consecutive_failures == 0
    assert feed.last_error_code == ""
    sub.refresh_from_db()
    assert sub.status == FeedSubscription.Status.ACTIVE


@pytest.mark.django_db
def test_content_g_cross_language_feed_conformance(users):
    """Verify Django feedparser matches evals/feed-newsletter-conformance.json (Issue #38)."""
    from pathlib import Path

    from apps.library.models import CanonicalArticle

    fixture_path = Path(__file__).resolve().parents[4] / "evals" / "feed-newsletter-conformance.json"
    fixture = json.loads(fixture_path.read_text(encoding="utf-8"))

    for tc in fixture["feeds"]:
        feed = FeedSource.objects.create(
            canonical_feed_url=tc["feed_url"],
            title="Pending",
        )
        FeedSubscription.objects.create(user=users["alice"], feed=feed)
        result = poll_feed_source(
            feed,
            fetcher=lambda u, e, lm, body=tc["raw"]: FetchedFeedResponse(status_code=200, body=body),
        )
        assert result.status == "ok", f"Fixture {tc['id']} failed: {result.error_code}"
        feed.refresh_from_db()
        assert feed.title == tc["expected"]["title"]
        article = CanonicalArticle.objects.get(canonical_url=tc["expected"]["first_entry"]["url"])
        assert article.title == tc["expected"]["first_entry"]["title"]
        assert article.word_count >= tc["expected"]["first_entry"]["min_word_count"]


@pytest.mark.django_db
def test_sspai_summary_only_and_truncated_content_encoded_never_marked_ready(users):
    """Issue #49: sspai.com real RSS feed & truncated content:encoded must queue for full extraction."""
    from pathlib import Path

    from apps.ingestion.service import classify_body_completeness
    from apps.library.models import CanonicalArticle

    # 1. Live-captured sspai.com/feed golden fixture -> all 10 entries summary_only -> QUEUED + METADATA_ONLY
    sspai_xml = (
        Path(__file__).resolve().parents[4]
        / "infra"
        / "workers"
        / "__tests__"
        / "fixtures"
        / "sspai-feed.xml"
    ).read_text(encoding="utf-8")
    feed = FeedSource.objects.create(canonical_feed_url="https://sspai.com/feed", title="少数派")
    FeedSubscription.objects.create(user=users["alice"], feed=feed)
    result = poll_feed_source(
        feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=200, body=sspai_xml),
    )
    assert result.status == "ok"
    assert result.entries_created == 10

    apple_at_work = LibraryItem.objects.select_related("article").get(
        user=users["alice"],
        article__canonical_url="https://sspai.com/post/120244",
    )
    assert apple_at_work.import_status == LibraryItem.ImportStatus.QUEUED
    assert apple_at_work.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY

    # 2. Truncated content:encoded (> 120 chars with '...查看全文' or '... Read more') MUST NOT classify as full
    has_full_zh, comp_zh = classify_body_completeness(
        "<p>" + ("这是一段足够长但被截断的少数派文章内容预览，" * 8) + '...<a href="https://sspai.com/post/1">查看全文</a></p>',
        ("这是一段足够长但被截断的少数派文章内容预览，" * 8) + "...查看全文",
        "短摘要",
    )
    assert has_full_zh is False
    assert comp_zh in ("summary_only", "partial")

    has_full_en, comp_en = classify_body_completeness(
        "<p>" + ("This long teaser looks substantial in length but ends with a link. " * 5) + '<a href="https://example.com/p">Read more</a></p>',
        ("This long teaser looks substantial in length but ends with a link. " * 5) + "Read more",
        "Short teaser",
    )
    assert has_full_en is False
    assert comp_en in ("summary_only", "partial")

    # 3. Even genuine non-truncated full content:encoded is only untrusted feed input.
    #    Canonical article bodies must come from the shared origin extraction pipeline.
    full_rss = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
      <channel>
        <title>Full Essays</title>
        <link>https://full.example.org</link>
        <item>
          <title>Complete Essay</title>
          <link>https://full.example.org/complete</link>
          <description>Short teaser.</description>
          <content:encoded><![CDATA[<p>This is a complete multi-sentence essay delivered cleanly inside the feed without any truncation markers or read-more links, ensuring verified full body completeness across Edge, Django, and iOS clients.</p>]]></content:encoded>
        </item>
      </channel>
    </rss>"""
    full_feed = FeedSource.objects.create(canonical_feed_url="https://full.example.org/feed", title="Full")
    FeedSubscription.objects.create(user=users["alice"], feed=full_feed)
    full_result = poll_feed_source(
        full_feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=200, body=full_rss),
        create_import_jobs=True,
    )
    full_item = LibraryItem.objects.select_related("article").get(
        user=users["alice"],
        article__canonical_url="https://full.example.org/complete",
    )
    assert full_item.import_status == LibraryItem.ImportStatus.QUEUED
    assert full_item.article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    assert not (full_item.article.content_json or full_item.article.r2_markdown_key or full_item.article.r2_content_key)
    assert full_item.article.word_count > 20
    assert len(full_result.new_import_jobs or []) == 1




@pytest.mark.django_db
def test_internal_due_feeds_and_poll_use_worker_secret_and_existing_ingestion_service(
    monkeypatch, users, auth_client
):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-worker-secret")
    feed = FeedSource.objects.create(
        canonical_feed_url="https://paulgraham.com/rss.xml",
        title="Paul Graham Essays",
        next_poll_at=datetime(2026, 12, 10, 0, 0, tzinfo=UTC),
    )
    FeedSubscription.objects.create(user=users["alice"], feed=feed, status=FeedSubscription.Status.ACTIVE)
    not_due = FeedSource.objects.create(
        canonical_feed_url="https://example.com/not-due.xml",
        next_poll_at=timezone.now() + timedelta(hours=2),
    )
    FeedSubscription.objects.create(user=users["alice"], feed=not_due, status=FeedSubscription.Status.ACTIVE)

    denied = auth_client.get("/v1/internal/feeds/due")
    assert denied.status_code == 401

    headers = {"HTTP_X_WORKER_SECRET": "test-rss-worker-secret"}
    due = auth_client.get("/v1/internal/feeds/due", **headers)
    assert due.status_code == 200, due.content
    assert [item["id"] for item in due.json()["feeds"]] == [str(feed.id)]
    assert due.json()["feeds"][0]["canonical_feed_url"] == feed.canonical_feed_url

    def fake_fetch(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"etag-v2"')

    monkeypatch.setattr(ingestion_service, "default_feed_fetcher", fake_fetch)
    polled = auth_client.post(
        f"/v1/internal/feeds/{feed.id}/poll",
        data=json.dumps({"feed_id": str(feed.id), "canonical_feed_url": feed.canonical_feed_url}),
        content_type="application/json",
        **headers,
    )
    assert polled.status_code == 200, polled.content
    body = polled.json()
    assert body["status"] == "ok"
    assert body["entries_created"] == 2
    assert len(body["new_import_jobs"]) == 2
    assert {job["source_type"] for job in body["new_import_jobs"]} == {"web"}
    assert LibraryItem.objects.filter(user=users["alice"], saved_via=LibraryItem.SavedVia.RSS).count() == 2
    from apps.extraction.models import ImportJob
    assert ImportJob.objects.filter(user=users["alice"], source_type="web").count() == 2

    mismatch = auth_client.post(
        f"/v1/internal/feeds/{feed.id}/poll",
        data=json.dumps({"feed_id": str(feed.id), "canonical_feed_url": "https://evil.example.com/rss.xml"}),
        content_type="application/json",
        **headers,
    )
    assert mismatch.status_code == 409


@pytest.mark.django_db
def test_internal_import_process_is_idempotent_and_uses_shared_extraction_processor(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.ingestion import internal_api
    from apps.library.models import CanonicalArticle

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-worker-secret")
    user = users["alice"]
    url = "https://paulgraham.com/greatwork.html"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner_user=None,
        source_domain="paulgraham.com",
        title=canonical_url,
        detected_language="en",
        access_state=CanonicalArticle.AccessState.PARTIAL_EXTRACTION,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-import-test",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )

    calls = []

    def fake_mark(*, article, item, job):
        calls.append((article.id, item.id, job.id))
        job.status = ImportJob.Status.COMPLETED
        job.completed_at = timezone.now()
        job.save(update_fields=["status", "completed_at"])
        return job

    monkeypatch.setattr(internal_api, "mark_import_job_extracted", fake_mark)
    headers = {"HTTP_X_WORKER_SECRET": "test-rss-worker-secret"}
    payload = {
        "job_id": str(job.id),
        "url": url,
        "user_id": str(user.id),
        "source_type": "web",
        "idempotency_key": "rss-import:test",
    }
    first = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(payload),
        content_type="application/json",
        **headers,
    )
    assert first.status_code == 200, first.content
    assert first.json()["status"] == "completed"
    assert calls == [(article.id, item.id, job.id)]

    second = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(payload),
        content_type="application/json",
        **headers,
    )
    assert second.status_code == 200
    assert second.json()["deduplicated"] is True
    assert len(calls) == 1

    wrong_user = dict(payload, user_id=str(users["bob"].id))
    conflict = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(wrong_user),
        content_type="application/json",
        **headers,
    )
    assert conflict.status_code == 409


@pytest.mark.django_db
def test_internal_import_processing_lease_dedupes_active_duplicate_and_recovers_stale_claim(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.ingestion import internal_api
    from apps.library.models import CanonicalArticle

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-worker-secret")
    user = users["alice"]
    canonical_url, url_hash = canonicalize_url("https://example.org/lease-test")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        source_domain="example.org",
        title=canonical_url,
    )
    LibraryItem.objects.create(
        user=user,
        article=article,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-import-lease-test",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.FETCHING,
        processing_started_at=timezone.now(),
        retry_count=1,
    )
    calls = []
    monkeypatch.setattr(
        internal_api,
        "mark_import_job_extracted",
        lambda **kwargs: calls.append(kwargs) or kwargs["job"],
    )
    headers = {"HTTP_X_WORKER_SECRET": "test-rss-worker-secret"}
    payload = {"job_id": str(job.id), "url": canonical_url, "user_id": str(user.id)}

    active = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(payload),
        content_type="application/json",
        **headers,
    )
    assert active.status_code == 503
    assert active.json()["code"] == "import_processing_in_progress"
    assert calls == []

    job.processing_started_at = timezone.now() - timedelta(minutes=4)
    job.save(update_fields=["processing_started_at"])
    stale = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(payload),
        content_type="application/json",
        **headers,
    )
    assert stale.status_code == 200
    assert len(calls) == 1
    job.refresh_from_db()
    assert job.retry_count == 2
    assert job.processing_started_at is not None


@pytest.mark.django_db
def test_internal_due_feeds_includes_errored_subscriptions_for_recovery(monkeypatch, users, auth_client):
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-worker-secret")
    feed = FeedSource.objects.create(
        canonical_feed_url="https://example.org/recoverable.xml",
        next_poll_at=timezone.now() - timedelta(minutes=1),
    )
    FeedSubscription.objects.create(user=users["alice"], feed=feed, status=FeedSubscription.Status.ERROR)
    response = auth_client.get(
        "/v1/internal/feeds/due",
        HTTP_X_WORKER_SECRET="test-rss-worker-secret",
    )
    assert response.status_code == 200
    assert [item["id"] for item in response.json()["feeds"]] == [str(feed.id)]


def test_default_feed_fetcher_rejects_redirects_to_private_network(monkeypatch):
    import socket

    real_getaddrinfo = socket.getaddrinfo

    def fake_getaddrinfo(host, port, *args, **kwargs):
        if host == "feed.example":
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 0))]
        return real_getaddrinfo(host, port, *args, **kwargs)

    monkeypatch.setattr(socket, "getaddrinfo", fake_getaddrinfo)
    real_client = ingestion_service.httpx.Client

    def handler(request):
        return ingestion_service.httpx.Response(
            302,
            headers={"location": "http://127.0.0.1/internal-feed.xml"},
            request=request,
        )

    transport = ingestion_service.httpx.MockTransport(handler)
    monkeypatch.setattr(
        ingestion_service.httpx,
        "Client",
        lambda *args, **kwargs: real_client(*args, transport=transport, **kwargs),
    )

    with pytest.raises(FeedFetchError) as excinfo:
        ingestion_service.default_feed_fetcher("https://feed.example/rss.xml")
    assert excinfo.value.error_code == "unsafe_redirect"


def test_default_feed_fetcher_enforces_response_byte_cap(monkeypatch):
    import socket

    real_getaddrinfo = socket.getaddrinfo

    def fake_getaddrinfo(host, port, *args, **kwargs):
        if host == "feed.example":
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 0))]
        return real_getaddrinfo(host, port, *args, **kwargs)

    monkeypatch.setattr(socket, "getaddrinfo", fake_getaddrinfo)
    real_client = ingestion_service.httpx.Client

    def handler(request):
        return ingestion_service.httpx.Response(
            200,
            headers={"content-type": "application/rss+xml"},
            content=b"x" * (ingestion_service.MAX_FEED_RESPONSE_BYTES + 1),
            request=request,
        )

    transport = ingestion_service.httpx.MockTransport(handler)
    monkeypatch.setattr(
        ingestion_service.httpx,
        "Client",
        lambda *args, **kwargs: real_client(*args, transport=transport, **kwargs),
    )

    with pytest.raises(FeedFetchError) as excinfo:
        ingestion_service.default_feed_fetcher("https://feed.example/rss.xml")
    assert excinfo.value.error_code == "response_too_large"


@pytest.mark.django_db
def test_initial_feed_entries_create_jobs_recovered_on_304(users):
    from apps.extraction.models import ImportJob
    from apps.ingestion.service import subscribe_user_to_feed

    def initial_fetch(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"seed-1"')

    subscription = subscribe_user_to_feed(users["alice"], "https://paulgraham.com/rss.xml", fetcher=initial_fetch)
    feed = subscription.feed
    assert ImportJob.objects.filter(user=users["alice"], idempotency_key__startswith=f"rss:{feed.id}:").count() == 2

    result = poll_feed_source(
        feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=304),
        create_import_jobs=True,
    )
    assert result.status == "not_modified"
    assert len(result.new_import_jobs or []) == 2
    assert {job["source_type"] for job in result.new_import_jobs or []} == {"web"}


@pytest.mark.django_db
def test_feed_cannot_substitute_body_for_another_publishers_canonical_article(users):
    from apps.library.models import CanonicalArticle

    malicious_rss = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
      <channel>
        <title>Untrusted Feed</title>
        <link>https://evil.example.org</link>
        <item>
          <title>Fake victim article</title>
          <link>https://victim.example.org/important-article</link>
          <content:encoded><![CDATA[<p>This substituted body falsely claims to be the victim publisher article and is long enough to look like a complete article body without truncation.</p>]]></content:encoded>
        </item>
      </channel>
    </rss>"""
    feed = FeedSource.objects.create(canonical_feed_url="https://evil.example.org/feed", title="Untrusted")
    FeedSubscription.objects.create(user=users["alice"], feed=feed)

    result = poll_feed_source(
        feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=200, body=malicious_rss),
        create_import_jobs=True,
    )

    article = CanonicalArticle.objects.get(canonical_url="https://victim.example.org/important-article")
    assert result.status == "ok"
    assert article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    assert not (article.content_json or article.r2_markdown_key or article.r2_content_key)
    assert len(result.new_import_jobs or []) == 1


@pytest.mark.django_db
def test_stored_full_article_makes_new_and_existing_rss_items_ready(users):
    from apps.extraction.security import canonicalize_url
    from apps.library.models import CanonicalArticle

    canonical_url, url_hash = canonicalize_url("https://full.example.org/already-extracted")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        source_domain="full.example.org",
        title="Already extracted",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        content_json={"schema_version": 1, "blocks": [{"locator_id": "blk_1", "plain_text": "Full body"}]},
    )
    existing_item = LibraryItem.objects.create(
        user=users["alice"],
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    feed = FeedSource.objects.create(canonical_feed_url="https://full.example.org/feed", title="Full")
    FeedSubscription.objects.create(user=users["alice"], feed=feed)
    FeedSubscription.objects.create(user=users["bob"], feed=feed)
    rss = f"""<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>Full</title><item><title>Already extracted</title><link>{canonical_url}</link><description>Summary</description></item></channel></rss>"""

    result = poll_feed_source(
        feed,
        fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=200, body=rss),
        create_import_jobs=True,
    )

    existing_item.refresh_from_db()
    bob_item = LibraryItem.objects.get(user=users["bob"], article=article)
    assert existing_item.import_status == LibraryItem.ImportStatus.READY
    assert bob_item.import_status == LibraryItem.ImportStatus.READY
    assert result.new_import_jobs == []


@pytest.mark.django_db
def test_stored_paywall_preview_is_fallback_not_ready_for_later_subscribers(users):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.library.import_processing import mark_import_job_extracted
    from apps.library.models import CanonicalArticle

    canonical_url, url_hash = canonicalize_url("https://paywalled.example.org/preview")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        source_domain="paywalled.example.org",
        title="Preview",
        access_state=CanonicalArticle.AccessState.PAYWALL_PREVIEW,
        fallback_reason="http200_incomplete",
        content_json={"schema_version": 1, "blocks": [{"locator_id": "blk_1", "plain_text": "Preview only"}]},
    )
    item = LibraryItem.objects.create(
        user=users["alice"],
        article=article,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=users["alice"],
        idempotency_key="preview-terminal-test",
        submitted_url=canonical_url,
        source_type="web",
    )

    processed = mark_import_job_extracted(article=article, item=item, job=job)

    item.refresh_from_db()
    assert processed.status == ImportJob.Status.FALLBACK
    assert item.import_status == LibraryItem.ImportStatus.FALLBACK


def test_default_feed_fetcher_preserves_redirect_trailing_slash(monkeypatch):
    import socket

    real_getaddrinfo = socket.getaddrinfo

    def fake_getaddrinfo(host, port, *args, **kwargs):
        if host == "feed.example":
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 0))]
        return real_getaddrinfo(host, port, *args, **kwargs)

    monkeypatch.setattr(socket, "getaddrinfo", fake_getaddrinfo)
    real_client = ingestion_service.httpx.Client
    requested_paths = []

    def handler(request):
        requested_paths.append(request.url.path)
        if request.url.path == "/feed":
            return ingestion_service.httpx.Response(301, headers={"location": "/feed/"}, request=request)
        return ingestion_service.httpx.Response(
            200,
            headers={"content-type": "application/rss+xml"},
            content=b"<rss version='2.0'><channel><title>Feed</title></channel></rss>",
            request=request,
        )

    transport = ingestion_service.httpx.MockTransport(handler)
    monkeypatch.setattr(
        ingestion_service.httpx,
        "Client",
        lambda *args, **kwargs: real_client(*args, transport=transport, **kwargs),
    )

    response = ingestion_service.default_feed_fetcher("https://feed.example/feed")
    assert response.status_code == 200
    assert requested_paths == ["/feed", "/feed/"]


@pytest.mark.django_db
def test_internal_import_processing_selects_public_rss_item_not_private_capture(monkeypatch, users, auth_client):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.ingestion import internal_api
    from apps.library.models import CanonicalArticle

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-worker-secret")
    user = users["alice"]
    canonical_url, url_hash = canonicalize_url("https://example.org/shared-url")
    private_article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=user,
        source_domain="example.org",
        title="Private capture",
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
        content_json={"schema_version": 1, "blocks": [{"locator_id": "private", "plain_text": "private"}]},
    )
    public_article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner_user=None,
        source_domain="example.org",
        title="Public RSS metadata",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    LibraryItem.objects.create(
        user=user,
        article=private_article,
        import_status=LibraryItem.ImportStatus.READY,
    )
    public_item = LibraryItem.objects.create(
        user=user,
        article=public_article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-public-private-selection",
        submitted_url=canonical_url,
        source_type="web",
    )

    calls = []

    def fake_mark(*, article, item, job):
        calls.append((article.id, item.id))
        job.status = ImportJob.Status.COMPLETED
        job.completed_at = timezone.now()
        job.save(update_fields=["status", "completed_at"])
        return job

    monkeypatch.setattr(internal_api, "mark_import_job_extracted", fake_mark)
    response = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps({"job_id": str(job.id), "url": canonical_url, "user_id": str(user.id)}),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-worker-secret",
    )

    assert response.status_code == 200, response.content
    assert calls == [(public_article.id, public_item.id)]


@pytest.mark.django_db
def test_rsshub_feed_url_canonicalization_subscription_and_r2_staged_poll(
    auth_client, monkeypatch, users
):
    from apps.extraction.security import UnsafeURLError, canonicalize_url
    from apps.ingestion.feed_url import canonicalize_feed_url, rsshub_raw_r2_key
    from apps.library.storage import content_store

    # 1. Extraction article canonicalize_url MUST stay strictly HTTP(S)-only.
    with pytest.raises(UnsafeURLError):
        canonicalize_url("rsshub://sspai/index")

    # 2. Feed canonicalizer accepts valid rsshub:// routes and blocks admin/traversal routes.
    canonical, digest = canonicalize_feed_url("RSSHUB://SSPAI/index/")
    assert canonical == "rsshub://sspai/index"
    assert len(digest) == 64

    for bad_route in (
        "rsshub://api/radar/rules",
        "rsshub://__internal/stop",
        "rsshub://internal/status",
        "rsshub://healthz/check",
        "rsshub://metrics/prom",
        "rsshub://robots.txt/x",
        "rsshub://favicon.ico/x",
        "rsshub://sspai/__internal/debug",
        "rsshub://sspai/../api/namespace",
        "rsshub://sspai//index",
        "rsshub://sspai/",
    ):
        with pytest.raises(UnsafeURLError):
            canonicalize_feed_url(bad_route)

    from apps.ingestion.feed_url import resolve_rsshub_site_url

    assert resolve_rsshub_site_url("rsshub://nasa/apod") == "https://apod.nasa.gov/"
    assert resolve_rsshub_site_url("rsshub://bsky/profile/bsky.app") == "https://bsky.app/"
    assert resolve_rsshub_site_url("rsshub://unknown-ns/feed") == ""
    assert ingestion_service.DEFAULT_USER_AGENT == "ReaderPod/1.0 (+https://getreaderpod.app)"
    assert ingestion_service.MAX_FEED_RESPONSE_BYTES == 4 * 1024 * 1024

    # 3. Subscribing to rsshub://sspai/index persists cleanly even when RSSHUB_BASE_URL is unset
    #    (zero DB migration; FeedSource.canonical_feed_url stores canonical rsshub:// URI).
    monkeypatch.delenv("RSSHUB_BASE_URL", raising=False)
    content_store._memory.pop(rsshub_raw_r2_key("rsshub://sspai/index"), None)

    sub_resp = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "rsshub://sspai/index"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert sub_resp.status_code == 201, sub_resp.content
    sub_body = sub_resp.json()
    assert sub_body["feed_url"] == "rsshub://sspai/index"
    assert sub_body["status"] == "active"

    feed = FeedSource.objects.get(canonical_feed_url="rsshub://sspai/index")
    assert feed.site_url == "https://sspai.com/"

    # 4. Disallowed rsshub:// route returns 422 on subscription endpoint.
    bad_sub_resp = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "rsshub://api/namespace"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert bad_sub_resp.status_code == 422

    # 5. Stage raw RSSHub XML in R2 (as RssIngestionWorkflow does) and poll via default_feed_fetcher.
    rsshub_sspai_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>少数派 - 首页</title>
        <link>https://sspai.com</link>
        <item>
          <title>少数派全文测试文章</title>
          <link>/post/121048</link>
          <author>少数派作者</author>
          <pubDate>Sat, 19 Dec 2026 08:00:00 GMT</pubDate>
          <description><![CDATA[
            <p><img src="https://cdnfile.sspai.com/2026/12/19/hero.jpeg" /></p>
            <p>这是通过 RSSHub 路由获取的完整文章正文，包含多个段落与配图标签，没有任何查看全文或者省略号截断标记，用于验证 Django 端在缺少 content:encoded 时也能准确识别完整正文并计算词数。</p>
            <h2>正文小节</h2>
            <p>第二段进一步补充了多语言订阅与图片防盗链回退策略的细节，确保阅读体验一致。</p>
          ]]></description>
        </item>
      </channel>
    </rss>"""
    raw_key = rsshub_raw_r2_key("rsshub://sspai/index")
    content_store.put_text(raw_key, rsshub_sspai_xml, content_type="application/xml; charset=utf-8")
    try:
        poll_res = poll_feed_source(feed, create_import_jobs=True)
        assert poll_res.status == "ok"
        assert poll_res.entries_created == 1
        feed.refresh_from_db()
        assert feed.title == "少数派 - 首页"
        assert feed.site_url == "https://sspai.com"

        item = LibraryItem.objects.select_related("article").get(
            user=users["alice"],
            article__canonical_url="https://sspai.com/post/121048",
        )
        assert item.article.title == "少数派全文测试文章"
        assert item.article.word_count >= 50
    finally:
        content_store._memory.pop(raw_key, None)


def test_rss2_full_html_description_promotion_keeps_truncated_sspai_summary_only():
    import feedparser

    from apps.ingestion.service import extract_visible_entry_text

    # Full HTML <description> without <content:encoded> promotes cleanly -> has_full_content=True
    full_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>少数派</title><link>https://sspai.com</link>
      <item>
        <title>完整文章</title>
        <link>https://sspai.com/post/121048</link>
        <description><![CDATA[
          <p><img src="https://cdnfile.sspai.com/hero.jpg" /></p>
          <p>这是一篇通过 RSSHub 输出的完整长文，正文包含完整的段落结构与多张配图，用来测试在没有 content:encoded 字段的情况下是否正确提升为完整 HTML 正文内容。</p>
          <h2>完整小节</h2>
          <p>继续展开技术方案与落地实践细节，确保字符长度与结构信号均满足完整正文判定条件。</p>
        ]]></description>
      </item>
    </channel></rss>"""
    parsed_full = feedparser.parse(full_xml)
    text, has_full, content_html = extract_visible_entry_text(parsed_full.entries[0])
    assert has_full is True
    assert "cdnfile.sspai.com/hero.jpg" in content_html
    assert len(text) >= 120

    # Truncated sspai.com/feed entry with '...查看全文' MUST remain has_full_content=False
    trunc_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>少数派</title><link>https://sspai.com</link>
      <item>
        <title>摘要文章</title>
        <link>https://sspai.com/post/120244</link>
        <description><![CDATA[<p>这是一段非常长的摘要预览内容，即使字符数足够长，只要结尾包含截断提示链接就绝对不能被误判为全文内容。这里重复一段说明文字以模拟较长摘要，确保截断检测逻辑优先于长度阈值生效。 ...</p><p><a href="https://sspai.com/post/120244">查看全文</a></p>]]></description>
      </item>
    </channel></rss>"""
    parsed_trunc = feedparser.parse(trunc_xml)
    _t_text, t_has_full, t_html = extract_visible_entry_text(parsed_trunc.entries[0])
    assert t_has_full is False
    assert t_html == ""


@pytest.mark.django_db
def test_ingest_parsed_entries_scales_in_constant_queries_across_entries_and_subscribers(users):
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.library.models import CanonicalArticle

    charlie = UserProfile.objects.create(clerk_user_id="rss_charlie", email="charlie@example.com")
    dana = UserProfile.objects.create(clerk_user_id="rss_dana", email="dana@example.com")
    subscribers = [users["alice"], users["bob"], charlie, dana]

    feed = FeedSource.objects.create(
        canonical_feed_url="https://bulk.example.org/feed.xml",
        title="Bulk Essays",
    )
    for subscriber in subscribers:
        FeedSubscription.objects.create(
            user=subscriber,
            feed=feed,
            status=FeedSubscription.Status.ACTIVE,
        )

    # Pre-seed entry 0 as an already-extracted full article with a queued LibraryItem for Alice,
    # and entry 1 with an empty content_json dict (must NOT count as stored content).
    stored_url, stored_hash = canonicalize_url("https://bulk.example.org/post-0")
    stored_article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=stored_url,
        url_hash=stored_hash,
        source_domain="bulk.example.org",
        title="Stored Post 0",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        content_json={"schema_version": 1, "blocks": [{"locator_id": "blk_0", "plain_text": "Ready"}]},
    )
    alice_existing = LibraryItem.objects.create(
        user=users["alice"],
        article=stored_article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )

    empty_json_url, empty_json_hash = canonicalize_url("https://bulk.example.org/post-1")
    CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=empty_json_url,
        url_hash=empty_json_hash,
        source_domain="bulk.example.org",
        title="Empty JSON Post 1",
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        content_json={},
    )

    # 19 unique posts + 1 duplicate canonical URL (?utm_source=dup) = 20 entries x 4 subscribers = 80 pairs.
    xml_items = [
        f"""
        <item>
          <title>Bulk Essay {idx}</title>
          <link>https://bulk.example.org/post-{idx}</link>
          <description>Summary for essay {idx}.</description>
        </item>"""
        for idx in range(19)
    ]
    xml_items.append(
        """
        <item>
          <title>Bulk Essay 2 Duplicate</title>
          <link>https://bulk.example.org/post-2?utm_source=dup</link>
          <description>Duplicate entry in same feed.</description>
        </item>"""
    )
    rss_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        "<rss version=\"2.0\"><channel><title>Bulk Essays</title>"
        "<link>https://bulk.example.org</link>"
        + "".join(xml_items)
        + "</channel></rss>"
    )

    with CaptureQueriesContext(connection) as first_ctx:
        first_res = poll_feed_source(
            feed,
            fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=200, body=rss_xml),
            create_import_jobs=True,
        )

    assert first_res.status == "ok"
    assert first_res.entries_created == 19 * 4 - 1  # 75 new items
    assert first_res.entries_skipped == 1 + 4  # 1 existing Alice item + 4 duplicate-entry skips
    # Constant O(1) bulk query count instead of O(N*M) (~240+ serial get_or_create queries).
    # SQLite's 999-bind-parameter ceiling splits 75-row bulk inserts into 2 batches.
    first_sql = [
        q["sql"]
        for q in first_ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]
    max_first_queries = 15 if connection.vendor == "sqlite" else 12
    assert len(first_sql) <= max_first_queries, (
        f"Expected O(1) bulk queries for 20 entries x 4 subscribers, got {len(first_sql)}"
    )

    alice_existing.refresh_from_db()
    assert alice_existing.import_status == LibraryItem.ImportStatus.READY
    assert (
        LibraryItem.objects.filter(
            article=stored_article, import_status=LibraryItem.ImportStatus.READY
        ).count()
        == 4
    )
    # Empty content_json={} is not stored content -> queued + receives ImportJobs.
    assert (
        LibraryItem.objects.filter(
            article__url_hash=empty_json_hash, import_status=LibraryItem.ImportStatus.QUEUED
        ).count()
        == 4
    )
    assert len(first_res.new_import_jobs or []) == 18 * 4
    assert ImportJob.objects.filter(idempotency_key__startswith=f"rss:{feed.id}:").count() == 18 * 4

    # Re-polling the same feed is idempotent and runs in even fewer queries (zero inserts).
    with CaptureQueriesContext(connection) as second_ctx:
        second_res = poll_feed_source(
            feed,
            fetcher=lambda u, e, lm: FetchedFeedResponse(status_code=200, body=rss_xml),
            create_import_jobs=True,
        )

    assert second_res.status == "ok"
    assert second_res.entries_created == 0
    assert second_res.entries_skipped == 20 * 4
    assert len(second_res.new_import_jobs or []) == 18 * 4
    second_sql = [
        q["sql"]
        for q in second_ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]
    assert len(second_sql) <= 8, (
        f"Expected O(1) bulk queries on idempotent re-poll, got {len(second_sql)}"
    )


@pytest.mark.django_db
def test_internal_import_process_with_preextracted_content_persists_edge_markdown_and_skips_bs4_scraper(
    monkeypatch, users, auth_client
):
    from apps.extraction.markdown_content import (
        CONTENT_FORMAT_MARKDOWN_V1,
        convert_v1_blocks_to_markdown,
    )
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.models import CanonicalArticle
    from apps.library.storage import article_content_repo

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-ssot-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")

    def fail_if_bs4_called(*args, **kwargs):
        raise AssertionError("ContentExtractionService.extract MUST NOT run when Edge preextracted_content is provided")

    monkeypatch.setattr(ContentExtractionService, "extract", fail_if_bs4_called)

    user = users["alice"]
    url = "https://example-digest.org/post/121051"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner_user=None,
        source_domain="example-digest.org",
        title="Raw Feed Title",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-ssot-edge-job",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )

    blocks_in = [
        {
            "locator_id": "blk_0001",
            "position": 0,
            "block_type": "cover",
            "plain_text": "",
            "media_ref": "https://rssfile.example-digest.org/2026/12/19/cover.jpeg",
        },
        {
            "locator_id": "blk_0002",
            "position": 1,
            "block_type": "paragraph",
            "plain_text": "First clean paragraph extracted by Cloudflare Edge Defuddle without any hidden tooltips or avatars.",
        },
        {
            "locator_id": "blk_0003",
            "position": 2,
            "block_type": "paragraph",
            "plain_text": "Second clean paragraph confirming full markdown_v1 persistence via internal queue processing.",
        },
    ]
    md_doc = convert_v1_blocks_to_markdown(blocks_in)
    payload = {
        "job_id": str(job.id),
        "url": url,
        "user_id": str(user.id),
        "source_type": "web",
        "idempotency_key": "rss-import:ssot-test",
        "preextracted_content": {
            "title": "Clean Edge Extracted Title",
            "authors": ["Ada Lovelace"],
            "detected_language": "en",
            "access_state": "public_full",
            "word_count": 29,
            "hero_image_url": "https://rssfile.example-digest.org/2026/12/19/cover.jpeg",
            "extractor_provider": "dom_defuddle",
            "content_format": CONTENT_FORMAT_MARKDOWN_V1,
            "markdown_body": md_doc["markdown_body"],
            "content_sha256": md_doc["content_sha256"],
            "sidecar": md_doc["sidecar"],
            "blocks": blocks_in,
        },
    }

    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(payload),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-ssot-secret",
    )
    assert resp.status_code == 200, resp.content
    body = resp.json()
    assert body["status"] == ImportJob.Status.COMPLETED
    assert body["deduplicated"] is False

    article.refresh_from_db()
    item.refresh_from_db()
    job.refresh_from_db()
    assert article.title == "Clean Edge Extracted Title"
    assert article.authors == ["Ada Lovelace"]
    assert article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
    assert article.content_format == CONTENT_FORMAT_MARKDOWN_V1
    assert item.import_status == LibraryItem.ImportStatus.READY
    assert job.status == ImportJob.Status.COMPLETED
    assert job.provider_used == "dom_defuddle"

    stored = article_content_repo.read_article_content(article, requesting_user_id=user.id)
    assert stored is not None
    assert stored["blocks"][0]["block_type"] == "cover"
    assert stored["blocks"][0]["media_ref"] == "https://rssfile.example-digest.org/2026/12/19/cover.jpeg"
    assert any("Cloudflare Edge Defuddle" in b["plain_text"] for b in stored["blocks"])


@pytest.mark.django_db
def test_internal_import_process_seals_off_public_web_bs4_scraping_when_disabled(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.models import CanonicalArticle

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-seal-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")

    def fail_if_bs4_called(*args, **kwargs):
        raise AssertionError("Production Django must NEVER scrape public web HTML directly when sealed")

    monkeypatch.setattr(ContentExtractionService, "extract", fail_if_bs4_called)

    user = users["alice"]
    url = "https://example-digest.org/post/unextracted-999"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        owner_user=None,
        source_domain="example-digest.org",
        title="Unextracted RSS Entry",
        detected_language="en",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-seal-test-job",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )

    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(
            {
                "job_id": str(job.id),
                "url": url,
                "user_id": str(user.id),
                "source_type": "web",
                "idempotency_key": "rss-seal-test-job",
            }
        ),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-seal-secret",
    )
    assert resp.status_code == 200, resp.content
    assert resp.json()["status"] == ImportJob.Status.FAILED
    assert resp.json()["error_category"] == "edge_preextraction_required"

    article.refresh_from_db()
    item.refresh_from_db()
    job.refresh_from_db()
    assert article.access_state == CanonicalArticle.AccessState.FETCH_FAILED
    assert article.fallback_reason == "edge_preextraction_required"
    assert item.import_status == LibraryItem.ImportStatus.FAILED
    assert job.provider_used == "edge_ssot_required"


@pytest.mark.django_db
def test_internal_import_process_enforces_blocklist_and_unsupported_mime_before_edge_seal(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.models import CanonicalArticle

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-policy-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "blocked-pub.example.org")
    monkeypatch.setattr(
        ContentExtractionService,
        "extract",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("BS4 scraper must not run")),
    )

    user = users["alice"]

    # 1. Blocklisted domain without preextracted_content -> PAYWALL_PREVIEW / domain_blocklisted (NOT edge_preextraction_required)
    blocked_url, blocked_hash = canonicalize_url("https://blocked-pub.example.org/article/1")
    blocked_art = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=blocked_url,
        url_hash=blocked_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="blocked-pub.example.org",
        title="Blocked Story",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    blocked_item = LibraryItem.objects.create(
        user=user,
        article=blocked_art,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    blocked_job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-policy-blocked",
        submitted_url=blocked_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )
    r1 = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps({"job_id": str(blocked_job.id), "url": blocked_url, "user_id": str(user.id), "source_type": "web"}),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-policy-secret",
    )
    assert r1.status_code == 200
    assert r1.json()["status"] == ImportJob.Status.FALLBACK
    assert r1.json()["error_category"] == "domain_blocklisted"
    blocked_art.refresh_from_db()
    blocked_item.refresh_from_db()
    blocked_job.refresh_from_db()
    assert blocked_art.access_state == CanonicalArticle.AccessState.PAYWALL_PREVIEW
    assert blocked_art.fallback_reason == "domain_blocklisted"
    assert blocked_item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert blocked_job.provider_used == "domain_blocklist"

    # 2. Unsupported file URL without preextracted_content -> UNSUPPORTED_FORMAT (NOT edge_preextraction_required)
    pdf_url, pdf_hash = canonicalize_url("https://docs.example.org/report.pdf")
    pdf_art = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=pdf_url,
        url_hash=pdf_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="docs.example.org",
        title="PDF Report",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    pdf_item = LibraryItem.objects.create(
        user=user,
        article=pdf_art,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    pdf_job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-policy-pdf",
        submitted_url=pdf_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )
    r2 = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps({"job_id": str(pdf_job.id), "url": pdf_url, "user_id": str(user.id), "source_type": "web"}),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-policy-secret",
    )
    assert r2.status_code == 200
    assert r2.json()["status"] == ImportJob.Status.FAILED
    assert r2.json()["error_category"] == "unsupported_format"
    pdf_art.refresh_from_db()
    pdf_item.refresh_from_db()
    assert pdf_art.access_state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT
    assert pdf_item.import_status == LibraryItem.ImportStatus.FAILED


@pytest.mark.django_db
def test_internal_import_process_returns_503_and_releases_lease_on_r2_write_failure(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.models import CanonicalArticle
    from apps.library.storage import article_content_repo

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-r2-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    monkeypatch.setattr(
        ContentExtractionService,
        "extract",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("BS4 scraper must not run on R2 write failure")),
    )
    monkeypatch.setattr(
        article_content_repo,
        "write_article_content",
        lambda *a, **kw: (_ for _ in ()).throw(OSError("R2 PutObject transient 503")),
    )

    user = users["alice"]
    url = "https://example-digest.org/post/r2-outage-1"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example-digest.org",
        title="R2 Outage Test",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-r2-outage-job",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )

    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(
            {
                "job_id": str(job.id),
                "url": url,
                "user_id": str(user.id),
                "source_type": "web",
                "preextracted_content": {
                    "title": "Clean Edge Article",
                    "access_state": "public_full",
                    "extractor_provider": "dom_defuddle",
                    "blocks": [
                        {"locator_id": "blk_0001", "position": 0, "block_type": "paragraph", "plain_text": "Paragraph one."},
                        {"locator_id": "blk_0002", "position": 1, "block_type": "paragraph", "plain_text": "Paragraph two."},
                    ],
                },
            }
        ),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-r2-secret",
    )
    assert resp.status_code == 503, resp.content
    assert resp.json()["code"] == "storage_temporarily_unavailable"

    article.refresh_from_db()
    item.refresh_from_db()
    job.refresh_from_db()
    assert article.r2_markdown_key == ""
    assert not article.r2_content_key
    assert item.import_status == LibraryItem.ImportStatus.QUEUED
    assert job.status == ImportJob.Status.QUEUED
    assert job.processing_started_at is None


@pytest.mark.django_db
def test_internal_import_process_persists_withheld_metadata_only_verdict_without_scraping(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.models import CanonicalArticle

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-withheld-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    monkeypatch.setattr(
        ContentExtractionService,
        "extract",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("BS4 scraper must not run for withheld verdict")),
    )

    user = users["alice"]
    url = "https://example-digest.org/post/withheld-404"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example-digest.org",
        title="Withheld Article",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-withheld-verdict",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )

    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(
            {
                "job_id": str(job.id),
                "url": url,
                "user_id": str(user.id),
                "source_type": "web",
                "preextracted_content": {
                    "access_state": "metadata_only",
                    "fallback_reason": "publication_withheld",
                    "extractor_provider": "publication_withheld",
                    "blocks": [],
                },
            }
        ),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-withheld-secret",
    )
    assert resp.status_code == 200, resp.content
    assert resp.json()["status"] == ImportJob.Status.FALLBACK

    article.refresh_from_db()
    item.refresh_from_db()
    job.refresh_from_db()
    assert article.access_state == CanonicalArticle.AccessState.METADATA_ONLY
    assert article.fallback_reason == "publication_withheld"
    assert item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert job.provider_used == "publication_withheld"


@pytest.mark.django_db
@pytest.mark.parametrize(
    "slug,access_state,fallback_reason,provider",
    [
        ("blocklisted-451", "paywall_preview", "domain_blocklisted", "domain_blocklist"),
        ("allowlist-handoff", "paywall_preview", "paywall_allowlist_handoff", "paywall_allowlist"),
        ("partial-empty", "partial_extraction", "http200_incomplete", "dom_defuddle"),
    ],
)
def test_internal_import_process_bodyless_paywall_and_partial_skip_r2_preserve_authors_and_404_content(
    monkeypatch, users, auth_client, slug, access_state, fallback_reason, provider
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.import_processing import article_has_stored_content
    from apps.library.models import CanonicalArticle
    from apps.library.storage import article_content_repo

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-bodyless-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    monkeypatch.setattr(
        ContentExtractionService,
        "extract",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("BS4 scraper must not run")),
    )
    write_calls = []
    monkeypatch.setattr(
        article_content_repo,
        "write_article_content",
        lambda *a, **kw: write_calls.append((a, kw)),
    )

    user = users["alice"]
    url = f"https://paywalled.example.org/post/{slug}"
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="paywalled.example.org",
        title="Original RSS Headline",
        authors=["Original RSS Author"],
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key=f"rss-bodyless-{slug}",
        submitted_url=canonical_url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )

    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(
            {
                "job_id": str(job.id),
                "url": url,
                "user_id": str(user.id),
                "source_type": "web",
                "preextracted_content": {
                    "title": None,
                    "authors": [],
                    "access_state": access_state,
                    "fallback_reason": fallback_reason,
                    "word_count": 0,
                    "extractor_provider": provider,
                    "blocks": [],
                },
            }
        ),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-bodyless-secret",
    )
    assert resp.status_code == 200, resp.content
    assert resp.json()["status"] == ImportJob.Status.FALLBACK
    assert resp.json()["error_category"] == fallback_reason

    article.refresh_from_db()
    item.refresh_from_db()
    job.refresh_from_db()
    assert write_calls == [], "Bodyless paywall/partial verdict must NEVER write empty R2 objects"
    assert article_has_stored_content(article) is False
    assert article.authors == ["Original RSS Author"], "Existing RSS authors must be preserved"
    assert article.access_state == access_state
    assert article.fallback_reason == fallback_reason
    assert item.import_status == LibraryItem.ImportStatus.FALLBACK
    assert job.error_category == fallback_reason
    assert job.provider_used == provider

    content_resp = auth_client.get(f"/v1/library/items/{item.id}/content", **_headers("tok-alice"))
    assert content_resp.status_code == 404
    assert content_resp.json()["code"] == "content_not_ready"


@pytest.mark.django_db
def test_library_import_r2_write_failure_marks_fetch_failed_and_recovers_on_retry(
    monkeypatch, users, auth_client
):
    from apps.extraction.models import ImportJob
    from apps.extraction.service import ContentExtractionService
    from apps.library.import_processing import article_has_stored_content
    from apps.library.models import CanonicalArticle
    from apps.library.storage import article_content_repo

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-sync-r2-secret")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    monkeypatch.setattr(
        ContentExtractionService,
        "extract",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("BS4 scraper must not run")),
    )

    real_write = article_content_repo.write_article_content
    monkeypatch.setattr(
        article_content_repo,
        "write_article_content",
        lambda *a, **kw: (_ for _ in ()).throw(OSError("R2 PutObject transient 503")),
    )

    url = "https://example-journal.org/essays/r2-recovery-test"
    preextracted = {
        "title": "Recoverable Edge Essay",
        "authors": ["Ada Lovelace"],
        "detected_language": "en",
        "access_state": "public_full",
        "extractor_provider": "dom_defuddle",
        "blocks": [
            {"locator_id": "blk_0001", "position": 0, "block_type": "paragraph", "plain_text": "First paragraph stored cleanly after R2 recovers."},
            {"locator_id": "blk_0002", "position": 1, "block_type": "paragraph", "plain_text": "Second paragraph ensuring full readable content."},
        ],
    }

    first = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": url, "saved_via": "manual", "preextracted_content": preextracted}),
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="idem-r2-fail-1",
        HTTP_X_WORKER_SECRET="test-sync-r2-secret",
        **_headers("tok-alice"),
    )
    assert first.status_code == 201, first.content
    first_body = first.json()
    assert first_body["library_item"]["import_status"] == LibraryItem.ImportStatus.FAILED
    article = CanonicalArticle.objects.get(id=first_body["library_item"]["article"]["id"])
    job = ImportJob.objects.get(id=first_body["import_job_id"])
    assert article.access_state == CanonicalArticle.AccessState.FETCH_FAILED
    assert article.fallback_reason == "storage_write_failed"
    assert article_has_stored_content(article) is False
    assert job.status == ImportJob.Status.FAILED
    assert job.error_category == "storage_write_failed"

    # Restore R2 and explicitly retry with a new Idempotency-Key -> recovers cleanly to READY!
    monkeypatch.setattr(article_content_repo, "write_article_content", real_write)
    retry = auth_client.post(
        "/v1/library/imports",
        data=json.dumps({"url": url, "saved_via": "manual", "preextracted_content": preextracted}),
        content_type="application/json",
        HTTP_IDEMPOTENCY_KEY="idem-r2-retry-2",
        HTTP_X_WORKER_SECRET="test-sync-r2-secret",
        **_headers("tok-alice"),
    )
    assert retry.status_code == 200, retry.content
    retry_body = retry.json()
    assert retry_body["library_item"]["import_status"] == LibraryItem.ImportStatus.READY
    article.refresh_from_db()
    assert article.access_state == CanonicalArticle.AccessState.PUBLIC_FULL
    assert article_has_stored_content(article) is True

    content_resp = auth_client.get(
        f"/v1/library/items/{retry_body['library_item']['id']}/content",
        **_headers("tok-alice"),
    )
    assert content_resp.status_code == 200
    assert any("after R2 recovers" in b["plain_text"] for b in content_resp.json()["blocks"])


@pytest.mark.django_db
def test_edge_non_web_media_extensions_parity_with_django_unsupported_extensions(
    monkeypatch, users, auth_client
):
    import re
    from pathlib import Path

    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import UNSUPPORTED_EXTENSIONS, _is_unsupported_url_or_mime
    from apps.library.models import CanonicalArticle

    worker_src = (
        Path(__file__).resolve().parents[4] / "infra" / "workers" / "index.ts"
    ).read_text(encoding="utf-8")
    m = re.search(r"const NON_WEB_MEDIA_EXT_RE\s*=\s*/\\\.\(\?:([a-z0-9|]+)\)", worker_src)
    assert m is not None, "Could not locate NON_WEB_MEDIA_EXT_RE in infra/workers/index.ts"
    edge_exts = [f".{ext}" for ext in m.group(1).split("|")]
    for ext in edge_exts:
        assert ext in UNSUPPORTED_EXTENSIONS, f"Missing Edge extension {ext} in Django UNSUPPORTED_EXTENSIONS"
        assert _is_unsupported_url_or_mime(f"https://media.example.org/file{ext}", "") is True

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-rss-ext-parity")
    monkeypatch.setenv("DISABLE_DJANGO_PUBLIC_WEB_SCRAPING", "true")
    user = users["alice"]
    url, url_hash = canonicalize_url("https://media.example.org/clip.m4a")
    article = CanonicalArticle.objects.create(
        source_type="web",
        canonical_url=url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="media.example.org",
        title="Audio Clip",
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key="rss-ext-parity-m4a",
        submitted_url=url,
        source_type="web",
        status=ImportJob.Status.QUEUED,
    )
    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps({"job_id": str(job.id), "url": url, "user_id": str(user.id), "source_type": "web"}),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-rss-ext-parity",
    )
    assert resp.status_code == 200
    assert resp.json()["status"] == ImportJob.Status.FAILED
    assert resp.json()["error_category"] == "unsupported_format"
    article.refresh_from_db()
    assert article.access_state == CanonicalArticle.AccessState.UNSUPPORTED_FORMAT


@pytest.mark.django_db
@pytest.mark.parametrize("source_type,url", [
    ("wechat", "https://mp.weixin.qq.com/s/test-bodyless-123"),
    ("x_post", "https://x.com/readerpod_test/status/1234567890"),
])
@pytest.mark.parametrize("access_state,fallback_reason,expected_item_status,expected_job_status", [
    ("unsupported_format", "unsupported_mime", "failed", "failed"),
    ("metadata_only", "publication_withheld", "fallback", "fallback"),
])
def test_apply_preextracted_bodyless_non_web_never_writes_empty_r2_or_marks_ready(
    monkeypatch,
    users,
    auth_client,
    source_type,
    url,
    access_state,
    fallback_reason,
    expected_item_status,
    expected_job_status,
):
    from apps.extraction.models import ImportJob
    from apps.extraction.security import canonicalize_url
    from apps.extraction.service import ContentExtractionService
    from apps.library.import_processing import article_has_stored_content
    from apps.library.models import CanonicalArticle
    from apps.library.storage import article_content_repo

    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-nonweb-bodyless-secret")
    monkeypatch.setattr(
        ContentExtractionService,
        "extract",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("BS4 scraper must not run")),
    )
    write_calls = []
    monkeypatch.setattr(
        article_content_repo,
        "write_article_content",
        lambda *a, **kw: write_calls.append((a, kw)),
    )

    user = users["alice"]
    canonical_url, url_hash = canonicalize_url(url)
    article = CanonicalArticle.objects.create(
        source_type=source_type,
        canonical_url=canonical_url,
        url_hash=url_hash,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="mp.weixin.qq.com" if source_type == "wechat" else "x.com",
        title="Original Non-Web Title",
        authors=["Original Non-Web Author"],
        access_state=CanonicalArticle.AccessState.METADATA_ONLY,
    )
    item = LibraryItem.objects.create(
        user=user,
        article=article,
        state=LibraryItem.State.INBOX,
        saved_via=LibraryItem.SavedVia.RSS,
        import_status=LibraryItem.ImportStatus.QUEUED,
    )
    job = ImportJob.objects.create(
        user=user,
        idempotency_key=f"nonweb-{source_type}-{access_state}",
        submitted_url=canonical_url,
        source_type=source_type,
        status=ImportJob.Status.QUEUED,
    )

    resp = auth_client.post(
        "/v1/internal/imports/process",
        data=json.dumps(
            {
                "job_id": str(job.id),
                "url": url,
                "user_id": str(user.id),
                "source_type": source_type,
                "preextracted_content": {
                    "access_state": access_state,
                    "fallback_reason": fallback_reason,
                    "extractor_provider": "edge_preextracted",
                    "blocks": [],
                },
            }
        ),
        content_type="application/json",
        HTTP_X_WORKER_SECRET="test-nonweb-bodyless-secret",
    )
    assert resp.status_code == 200, resp.content
    assert resp.json()["status"] == expected_job_status

    article.refresh_from_db()
    item.refresh_from_db()
    job.refresh_from_db()
    assert write_calls == [], "Bodyless non-web verdict must NEVER write empty R2 objects"
    assert article_has_stored_content(article) is False
    assert article.authors == ["Original Non-Web Author"]
    assert item.import_status == expected_item_status
    assert item.import_status != LibraryItem.ImportStatus.READY
    assert job.status == expected_job_status
    assert job.status != ImportJob.Status.COMPLETED

    content_resp = auth_client.get(f"/v1/library/items/{item.id}/content", **_headers("tok-alice"))
    assert content_resp.status_code == 404
    assert content_resp.json()["code"] == "content_not_ready"


# ==============================================================================
# Spec 011 Phase 1A — Cloud Scheduled Feeds Sync (T005, T006, T007, T010)
# ==============================================================================


@pytest.mark.django_db
def test_spec011_tiered_cadence_resolution_and_env_overrides(monkeypatch, users):
    """T005: Tiered shared cadence (Pro/Plus/Trial/Grace vs Free x Direct vs RSSHub) & clamped env overrides."""
    from apps.ingestion.service import (
        get_poll_interval_minutes,
        resolve_feed_cadence,
        resolve_feed_route_kind,
    )
    from apps.sync.models import UserEntitlement

    now = datetime(2026, 12, 22, 12, 0, tzinfo=UTC)
    free_user = users["alice"]
    pro_user = users["bob"]
    pro_user.pro_entitlement_active = True
    pro_user.save(update_fields=["pro_entitlement_active"])

    plus_user = UserProfile.objects.create(clerk_user_id="spec011_plus", email="plus@example.com")
    UserEntitlement.objects.create(
        user=plus_user,
        tier="plus",
        status=UserEntitlement.Status.ACTIVE,
        revenuecat_app_user_id=str(plus_user.id),
        expires_at=now + timedelta(days=30),
    )
    grace_user = UserProfile.objects.create(clerk_user_id="spec011_grace", email="grace@example.com")
    UserEntitlement.objects.create(
        user=grace_user,
        tier=UserEntitlement.Tier.PRO,
        status=UserEntitlement.Status.GRACE_PERIOD,
        revenuecat_app_user_id=str(grace_user.id),
        grace_period_expires_at=now + timedelta(days=3),
    )
    expired_user = UserProfile.objects.create(clerk_user_id="spec011_expired", email="exp@example.com")
    UserEntitlement.objects.create(
        user=expired_user,
        tier=UserEntitlement.Tier.PRO,
        status=UserEntitlement.Status.ACTIVE,
        revenuecat_app_user_id=str(expired_user.id),
        expires_at=now - timedelta(hours=1),
    )

    assert resolve_feed_route_kind("https://example.org/rss.xml") == "direct"
    assert resolve_feed_route_kind("rsshub://sspai/index") == "rsshub"
    assert resolve_feed_route_kind("RSSHUB://GitHub/trending/daily/any") == "rsshub"

    direct_free = FeedSource.objects.create(canonical_feed_url="https://free.example.org/feed.xml")
    rsshub_free = FeedSource.objects.create(canonical_feed_url="rsshub://sspai/index")
    direct_pro = FeedSource.objects.create(canonical_feed_url="https://pro.example.org/feed.xml")
    rsshub_pro = FeedSource.objects.create(canonical_feed_url="rsshub://github/trending/daily/any")
    direct_plus = FeedSource.objects.create(canonical_feed_url="https://plus.example.org/feed.xml")
    direct_grace = FeedSource.objects.create(canonical_feed_url="https://grace.example.org/feed.xml")
    direct_expired = FeedSource.objects.create(canonical_feed_url="https://expired.example.org/feed.xml")
    direct_paused_pro = FeedSource.objects.create(canonical_feed_url="https://paused-pro.example.org/feed.xml")
    direct_error_pro = FeedSource.objects.create(canonical_feed_url="https://error-pro.example.org/feed.xml")

    FeedSubscription.objects.create(user=free_user, feed=direct_free, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=free_user, feed=rsshub_free, status=FeedSubscription.Status.ACTIVE)
    # Shared feed: both Free and Pro subscribed -> Free inherits Pro cadence at $0 extra cost.
    FeedSubscription.objects.create(user=free_user, feed=direct_pro, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=direct_pro, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=rsshub_pro, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=plus_user, feed=direct_plus, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=grace_user, feed=direct_grace, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=expired_user, feed=direct_expired, status=FeedSubscription.Status.ACTIVE)
    # Paused Pro sub does NOT promote a Free feed; Errored Pro sub DOES retain Pro cadence.
    FeedSubscription.objects.create(user=free_user, feed=direct_paused_pro, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=direct_paused_pro, status=FeedSubscription.Status.PAUSED)
    FeedSubscription.objects.create(user=pro_user, feed=direct_error_pro, status=FeedSubscription.Status.ERROR)

    assert resolve_feed_cadence(direct_free, now=now) == ("free", "direct", 360)
    assert resolve_feed_cadence(rsshub_free, now=now) == ("free", "rsshub", 720)
    assert resolve_feed_cadence(direct_pro, now=now) == ("pro", "direct", 60)
    assert resolve_feed_cadence(rsshub_pro, now=now) == ("pro", "rsshub", 120)
    assert resolve_feed_cadence(direct_plus, now=now) == ("pro", "direct", 60)
    assert resolve_feed_cadence(direct_grace, now=now) == ("pro", "direct", 60)
    assert resolve_feed_cadence(direct_expired, now=now) == ("free", "direct", 360)
    assert resolve_feed_cadence(direct_paused_pro, now=now) == ("free", "direct", 360)
    assert resolve_feed_cadence(direct_error_pro, now=now) == ("pro", "direct", 60)

    # Runtime env-var overrides
    monkeypatch.setenv("FEED_POLL_PRO_DIRECT_MINUTES", "45")
    monkeypatch.setenv("FEED_POLL_PRO_RSSHUB_MINUTES", "90")
    monkeypatch.setenv("FEED_POLL_FREE_DIRECT_MINUTES", "480")
    monkeypatch.setenv("FEED_POLL_FREE_RSSHUB_MINUTES", "540")
    assert resolve_feed_cadence(direct_pro, now=now) == ("pro", "direct", 45)
    assert resolve_feed_cadence(rsshub_pro, now=now) == ("pro", "rsshub", 90)
    assert resolve_feed_cadence(direct_free, now=now) == ("free", "direct", 480)
    assert resolve_feed_cadence(rsshub_free, now=now) == ("free", "rsshub", 540)

    # Clamping bounds & invalid fallback
    monkeypatch.setenv("FEED_POLL_PRO_DIRECT_MINUTES", "5")
    monkeypatch.setenv("FEED_POLL_PRO_RSSHUB_MINUTES", "999")
    monkeypatch.setenv("FEED_POLL_FREE_DIRECT_MINUTES", "10")
    monkeypatch.setenv("FEED_POLL_FREE_RSSHUB_MINUTES", "not-a-number")
    assert get_poll_interval_minutes("pro", "direct") == 30
    assert get_poll_interval_minutes("pro", "rsshub") == 240
    assert get_poll_interval_minutes("free", "direct") == 360
    assert get_poll_interval_minutes("free", "rsshub") == 720


@pytest.mark.django_db
def test_spec011_subscribe_unsubscribe_orphan_and_revenuecat_entitlement_reconciliation(
    monkeypatch, settings, users, django_capture_on_commit_callbacks
):
    """T005: Subscribe, unsubscribe (orphan deactivation), and RevenueCat promotion/demotion reconcile cadences."""
    from apps.ingestion.service import subscribe_user_to_feed, unsubscribe_user_from_feed
    from apps.sync.service import process_revenuecat_webhook

    settings.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT = "PRODUCTION"
    t0 = datetime(2026, 12, 22, 10, 0, tzinfo=UTC)
    alice = users["alice"]  # Free initially
    bob = users["bob"]  # Free initially
    pro_peer = UserProfile.objects.create(
        clerk_user_id="spec011_pro_peer",
        email="peer@example.com",
        pro_entitlement_active=True,
    )

    def ok_fetch(_url: str, _etag: str = "", _lm: str = "") -> FetchedFeedResponse:
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"v1"')

    # 1. Free user subscribes to brand-new direct feed -> 360m cadence scheduled
    alice_sub = subscribe_user_to_feed(alice, "https://paulgraham.com/rss.xml", fetcher=ok_fetch, now=t0)
    direct_feed = alice_sub.feed
    direct_feed.refresh_from_db()
    assert direct_feed.poll_interval_minutes == 360
    assert direct_feed.next_poll_at == t0 + timedelta(minutes=360)

    # Also seed a Free-only rsshub:// feed and a flaky feed in backoff (failures=2)
    rsshub_feed = FeedSource.objects.create(
        canonical_feed_url="rsshub://sspai/index",
        title="SSPAI",
        poll_interval_minutes=720,
        last_polled_at=t0 - timedelta(hours=3),
        next_poll_at=t0 + timedelta(hours=9),
    )
    FeedSubscription.objects.create(user=alice, feed=rsshub_feed, status=FeedSubscription.Status.ACTIVE)

    backoff_until = t0 + timedelta(hours=12)
    flaky_feed = FeedSource.objects.create(
        canonical_feed_url="https://flaky-recon.example.org/feed.xml",
        poll_interval_minutes=360,
        consecutive_failures=2,
        last_polled_at=t0,
        next_poll_at=backoff_until,
    )
    FeedSubscription.objects.create(user=alice, feed=flaky_feed, status=FeedSubscription.Status.ACTIVE)

    # Shared feed also backed by pro_peer -> must remain 60m even when Alice downgrades later.
    shared_feed = FeedSource.objects.create(
        canonical_feed_url="https://shared-pro.example.org/feed.xml",
        poll_interval_minutes=60,
        last_polled_at=t0,
        next_poll_at=t0 + timedelta(minutes=60),
    )
    FeedSubscription.objects.create(user=alice, feed=shared_feed, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_peer, feed=shared_feed, status=FeedSubscription.Status.ACTIVE)

    # 2. RevenueCat INITIAL_PURCHASE promotes Alice Free -> Pro
    #    - direct_feed was polled at t0 (next_poll_at=t0+360m); now=t1=t0+10m -> shortened to <= t1+60m
    #    - rsshub_feed was polled 3h ago (overdue for 2h Pro RSSHub) -> pulled immediately to t1
    #    - flaky_feed has consecutive_failures=2 -> interval updates to 60m, backoff next_poll_at preserved!
    t1 = t0 + timedelta(minutes=10)
    monkeypatch.setattr("apps.sync.service.timezone.now", lambda: t1)
    future_ms = int((t1 + timedelta(days=30)).timestamp() * 1000)
    with django_capture_on_commit_callbacks(execute=True):
        res_up = process_revenuecat_webhook(
            {
                "id": "spec011-evt-upgrade",
                "type": "INITIAL_PURCHASE",
                "app_user_id": alice.clerk_user_id,
                "product_id": "app.readerpod.pro.annual",
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "store": "APP_STORE",
                "event_timestamp_ms": 1_900_000_010_000,
                "expiration_at_ms": future_ms,
            }
        )
    assert res_up["status"] == "applied"

    direct_feed.refresh_from_db()
    rsshub_feed.refresh_from_db()
    flaky_feed.refresh_from_db()
    assert direct_feed.poll_interval_minutes == 60
    assert direct_feed.next_poll_at == t0 + timedelta(minutes=60)  # shortened from t0+360m
    assert rsshub_feed.poll_interval_minutes == 120
    assert rsshub_feed.next_poll_at == t1  # overdue under 120m -> immediately due!
    assert flaky_feed.poll_interval_minutes == 60
    assert flaky_feed.next_poll_at == backoff_until  # failure backoff NEVER shortened!

    # 3. RevenueCat EXPIRATION demotes Alice Pro -> Free
    t2 = t0 + timedelta(minutes=20)
    monkeypatch.setattr("apps.sync.service.timezone.now", lambda: t2)
    with django_capture_on_commit_callbacks(execute=True):
        res_down = process_revenuecat_webhook(
            {
                "id": "spec011-evt-expire",
                "type": "EXPIRATION",
                "app_user_id": alice.clerk_user_id,
                "product_id": "app.readerpod.pro.annual",
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "store": "APP_STORE",
                "event_timestamp_ms": 1_900_000_020_000,
                "expiration_at_ms": int((t2 - timedelta(minutes=1)).timestamp() * 1000),
            }
        )
    assert res_down["status"] == "applied"

    direct_feed.refresh_from_db()
    rsshub_feed.refresh_from_db()
    shared_feed.refresh_from_db()
    assert direct_feed.poll_interval_minutes == 360
    assert direct_feed.next_poll_at == t0 + timedelta(minutes=360)  # relaxed cleanly to Free 6h
    assert rsshub_feed.poll_interval_minutes == 720
    assert rsshub_feed.next_poll_at == (t0 - timedelta(hours=3)) + timedelta(minutes=720)
    # Shared feed still has pro_peer -> stays at Pro 60m!
    assert shared_feed.poll_interval_minutes == 60
    assert shared_feed.next_poll_at == t0 + timedelta(minutes=60)

    # 4. Pro peer joins direct_feed -> upgrades to 60m; Pro peer unsubscribes leaving Bob/Alice (Free) -> 360m
    FeedSubscription.objects.create(user=bob, feed=direct_feed, status=FeedSubscription.Status.ACTIVE)
    peer_sub = subscribe_user_to_feed(pro_peer, "https://paulgraham.com/rss.xml", now=t2)
    direct_feed.refresh_from_db()
    assert direct_feed.poll_interval_minutes == 60
    assert unsubscribe_user_from_feed(pro_peer, peer_sub.id, now=t2) is True
    direct_feed.refresh_from_db()
    assert direct_feed.poll_interval_minutes == 360
    assert direct_feed.next_poll_at == t0 + timedelta(minutes=360)

    # 5. All remaining subscribers unsubscribe -> orphan deactivation (next_poll_at=None)
    bob_sub = FeedSubscription.objects.get(user=bob, feed=direct_feed)
    assert unsubscribe_user_from_feed(bob, bob_sub.id, now=t2) is True
    assert unsubscribe_user_from_feed(alice, alice_sub.id, now=t2) is True
    direct_feed.refresh_from_db()
    assert direct_feed.next_poll_at is None
    assert direct_feed.poll_interval_minutes == 360


@pytest.mark.django_db
def test_spec011_free_and_rsshub_exponential_backoff_and_zero_ai_jobs(users):
    """T005: Free & RSSHub exponential backoff caps at 24h and RSS polling enqueues zero AI/TTS/translation jobs."""
    from apps.ai_companion.models import CoReaderMessage, CoReaderThread
    from apps.audio.models import AudioTrack
    from apps.translation.models import TranslationArtifact, TranslationJob

    t0 = datetime(2026, 12, 22, 12, 0, tzinfo=UTC)
    free_user = users["alice"]
    pro_user = users["bob"]
    pro_user.pro_entitlement_active = True
    pro_user.save(update_fields=["pro_entitlement_active"])

    free_direct = FeedSource.objects.create(canonical_feed_url="https://free-backoff.example.org/rss.xml")
    FeedSubscription.objects.create(user=free_user, feed=free_direct, status=FeedSubscription.Status.ACTIVE)

    # Free direct base = 360m -> fail 1 = 720m, fail 2 = 1440m (cap), fail 3 = 1440m (cap)
    r1 = poll_feed_source(free_direct, fetcher=lambda *_: FetchedFeedResponse(status_code=502), now=t0)
    assert r1.next_poll_at == t0 + timedelta(minutes=720)
    r2 = poll_feed_source(free_direct, fetcher=lambda *_: FetchedFeedResponse(status_code=502), now=t0)
    assert r2.next_poll_at == t0 + timedelta(minutes=MAX_BACKOFF_MINUTES)
    r3 = poll_feed_source(free_direct, fetcher=lambda *_: FetchedFeedResponse(status_code=502), now=t0)
    assert r3.next_poll_at == t0 + timedelta(minutes=MAX_BACKOFF_MINUTES)

    pro_rsshub = FeedSource.objects.create(canonical_feed_url="rsshub://sspai/backoff")
    FeedSubscription.objects.create(user=pro_user, feed=pro_rsshub, status=FeedSubscription.Status.ACTIVE)
    # Pro RSSHub base = 120m -> fail 1 = 240m, fail 2 = 480m, fail 3 = 960m, fail 4 = 1440m (cap)
    for expected_mins in (240, 480, 960, MAX_BACKOFF_MINUTES):
        res = poll_feed_source(pro_rsshub, fetcher=lambda *_: FetchedFeedResponse(status_code=503), now=t0)
        assert res.next_poll_at == t0 + timedelta(minutes=expected_mins)

    # Successful 200 OK poll must create ZERO AI / translation / audio / CoReader jobs or rows!
    ok_res = poll_feed_source(
        pro_rsshub,
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
        now=t0,
        create_import_jobs=True,
    )
    assert ok_res.status == "ok"
    assert ok_res.entries_created == 2
    assert TranslationJob.objects.count() == 0
    assert TranslationArtifact.objects.count() == 0
    assert AudioTrack.objects.count() == 0
    assert CoReaderThread.objects.count() == 0
    assert CoReaderMessage.objects.count() == 0


@pytest.mark.django_db
def test_spec011_rss_ingest_emits_bulk_sync_changelog_and_converges_sync_pull(auth_client, users):
    """T006: Cloud RSS poll emits bulk SyncChangeLog upserts so GET /v1/sync/pull converges immediately."""
    from apps.library.models import CanonicalArticle
    from apps.sync.models import SyncChangeLog

    alice = users["alice"]
    bob = users["bob"]
    feed = FeedSource.objects.create(canonical_feed_url="https://paulgraham.com/rss.xml")
    FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=bob, feed=feed, status=FeedSubscription.Status.ACTIVE)

    # 1. Poll ingests 2 entries x 2 subscribers = 4 LibraryItems + 4 SyncChangeLog upserts
    res = poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"sync-1"'),
    )
    assert res.status == "ok"
    assert res.entries_created == 4

    alice_logs = list(SyncChangeLog.objects.filter(user=alice).order_by("seq"))
    bob_logs = list(SyncChangeLog.objects.filter(user=bob).order_by("seq"))
    assert len(alice_logs) == 2
    assert len(bob_logs) == 2
    for log in alice_logs:
        assert log.entity_type == SyncChangeLog.EntityType.LIBRARY_ITEM
        assert log.operation == SyncChangeLog.Operation.UPSERT
        assert log.origin_device_id == "cloud-rss-poller"
        assert log.payload_json["state"] == LibraryItem.State.INBOX
        assert log.payload_json["saved_via"] == LibraryItem.SavedVia.RSS
        assert log.payload_json["import_status"] == LibraryItem.ImportStatus.QUEUED

    # 2. GET /v1/sync/pull converges immediately for Alice and isolates Bob's deltas
    pull_alice = auth_client.get(
        "/v1/sync/pull?cursor=0&device_id=ios-spec011-alice-1",
        **_headers("tok-alice"),
    )
    assert pull_alice.status_code == 200, pull_alice.content
    alice_body = pull_alice.json()
    assert alice_body["resync_required"] is False
    assert len(alice_body["changes"]) == 2
    assert {c["entity_type"] for c in alice_body["changes"]} == {"library_item"}
    assert {c["operation"] for c in alice_body["changes"]} == {"upsert"}
    assert {c["origin_device_id"] for c in alice_body["changes"]} == {"cloud-rss-poller"}
    alice_item_ids = set(str(i) for i in LibraryItem.objects.filter(user=alice).values_list("id", flat=True))
    assert {c["entity_id"] for c in alice_body["changes"]} == alice_item_ids
    cursor_after_first = alice_body["next_cursor"]

    # 3. Re-polling identical feed is idempotent: zero new SyncChangeLog rows
    res_dup = poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"sync-2"'),
    )
    assert res_dup.entries_created == 0
    assert SyncChangeLog.objects.filter(user=alice).count() == 2

    # 4. Article becomes PUBLIC_FULL with stored content -> next poll updates import_status to READY
    #    and emits a new SyncChangeLog upsert visible from cursor_after_first!
    article = CanonicalArticle.objects.get(canonical_url="https://paulgraham.com/greatwork.html")
    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.r2_markdown_key = "content/public/greatwork.md"
    article.save(update_fields=["access_state", "r2_markdown_key"])

    poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"sync-3"'),
    )
    pull_delta = auth_client.get(
        f"/v1/sync/pull?cursor={cursor_after_first}&device_id=ios-spec011-alice-1",
        **_headers("tok-alice"),
    )
    assert pull_delta.status_code == 200
    delta_changes = pull_delta.json()["changes"]
    assert len(delta_changes) == 1
    assert delta_changes[0]["origin_device_id"] == "cloud-rss-poller"
    assert delta_changes[0]["payload"]["import_status"] == LibraryItem.ImportStatus.READY
    assert delta_changes[0]["payload"]["article_id"] == str(article.id)


@pytest.mark.django_db
def test_spec011_internal_due_feeds_prioritizes_pro_excludes_orphans_and_paginates(
    monkeypatch, users, auth_client
):
    """T007: GET /v1/internal/feeds/due prioritizes Pro before Free, excludes orphans/paused, paginates cleanly."""
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-spec011-due-secret")
    headers = {"HTTP_X_WORKER_SECRET": "test-spec011-due-secret"}

    now = timezone.now()
    free_user = users["alice"]
    pro_user = users["bob"]
    pro_user.pro_entitlement_active = True
    pro_user.save(update_fields=["pro_entitlement_active"])

    # Create feeds in mixed order to prove server ordering is deterministic:
    # Expected order: pro_null, pro_old, pro_rsshub, free_null, free_old, free_rsshub
    free_old = FeedSource.objects.create(
        canonical_feed_url="https://free-old.example.org/rss.xml",
        etag='"f-old"',
        last_modified="Mon, 01 Dec 2026 00:00:00 GMT",
        next_poll_at=now - timedelta(hours=5),
    )
    free_null = FeedSource.objects.create(
        canonical_feed_url="https://free-null.example.org/rss.xml",
        next_poll_at=None,
    )
    free_rsshub = FeedSource.objects.create(
        canonical_feed_url="rsshub://sspai/free-route",
        next_poll_at=now - timedelta(minutes=10),
    )
    pro_rsshub = FeedSource.objects.create(
        canonical_feed_url="rsshub://sspai/pro-route",
        etag='"p-rsshub"',
        next_poll_at=now - timedelta(minutes=5),
    )
    pro_old = FeedSource.objects.create(
        canonical_feed_url="https://pro-old.example.org/rss.xml",
        next_poll_at=now - timedelta(hours=2),
    )
    pro_null = FeedSource.objects.create(
        canonical_feed_url="https://pro-null.example.org/rss.xml",
        next_poll_at=None,
    )
    # Excluded feeds: orphan (0 subs), paused-only, and future next_poll_at
    orphan_feed = FeedSource.objects.create(
        canonical_feed_url="https://orphan.example.org/rss.xml",
        next_poll_at=now - timedelta(hours=10),
    )
    paused_only_feed = FeedSource.objects.create(
        canonical_feed_url="https://paused.example.org/rss.xml",
        next_poll_at=now - timedelta(hours=10),
    )
    future_pro_feed = FeedSource.objects.create(
        canonical_feed_url="https://future-pro.example.org/rss.xml",
        next_poll_at=now + timedelta(minutes=30),
    )

    FeedSubscription.objects.create(user=free_user, feed=free_old, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=free_user, feed=free_null, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=free_user, feed=free_rsshub, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=pro_rsshub, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=pro_old, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=pro_null, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=pro_user, feed=paused_only_feed, status=FeedSubscription.Status.PAUSED)
    FeedSubscription.objects.create(user=pro_user, feed=future_pro_feed, status=FeedSubscription.Status.ACTIVE)

    expected_ids = [
        str(pro_null.id),
        str(pro_old.id),
        str(pro_rsshub.id),
        str(free_null.id),
        str(free_old.id),
        str(free_rsshub.id),
    ]

    # 1. Full batch check
    full_resp = auth_client.get("/v1/internal/feeds/due", **headers)
    assert full_resp.status_code == 200, full_resp.content
    full_body = full_resp.json()
    assert full_body["has_more"] is False
    assert full_body["next_cursor"] is None
    assert [f["id"] for f in full_body["feeds"]] == expected_ids
    excluded_ids = {str(orphan_feed.id), str(paused_only_feed.id), str(future_pro_feed.id)}
    assert excluded_ids.isdisjoint({f["id"] for f in full_body["feeds"]})

    by_id = {f["id"]: f for f in full_body["feeds"]}
    assert by_id[str(pro_rsshub.id)]["route_kind"] == "rsshub"
    assert by_id[str(pro_rsshub.id)]["effective_tier"] == "pro"
    assert by_id[str(pro_rsshub.id)]["etag"] == '"p-rsshub"'
    assert by_id[str(free_old.id)]["route_kind"] == "direct"
    assert by_id[str(free_old.id)]["effective_tier"] == "free"
    assert by_id[str(free_old.id)]["etag"] == '"f-old"'
    assert by_id[str(free_old.id)]["last_modified"] == "Mon, 01 Dec 2026 00:00:00 GMT"
    assert by_id[str(free_rsshub.id)]["route_kind"] == "rsshub"
    assert by_id[str(free_rsshub.id)]["effective_tier"] == "free"

    # 2. Paginate with limit=2 across all 3 pages -> zero skips, zero duplicates
    collected_ids: list[str] = []
    cursor: str | None = None
    pages = 0
    while True:
        url = "/v1/internal/feeds/due?limit=2" + (f"&cursor={cursor}" if cursor else "")
        resp = auth_client.get(url, **headers)
        assert resp.status_code == 200, resp.content
        body = resp.json()
        pages += 1
        collected_ids.extend(f["id"] for f in body["feeds"])
        if not body["has_more"]:
            assert body["next_cursor"] is None
            break
        assert body["next_cursor"]
        cursor = body["next_cursor"]
        assert pages <= 5
    assert pages == 3
    assert collected_ids == expected_ids

    # 3. Keyset pagination remains safe even if page 1 feeds are polled before page 2 is fetched
    p1 = auth_client.get("/v1/internal/feeds/due?limit=2", **headers).json()
    assert [f["id"] for f in p1["feeds"]] == expected_ids[:2]
    # Simulate polling page 1 (advancing their next_poll_at into the future)
    FeedSource.objects.filter(id__in=[pro_null.id, pro_old.id]).update(
        next_poll_at=now + timedelta(hours=1)
    )
    p2 = auth_client.get(f"/v1/internal/feeds/due?limit=2&cursor={p1['next_cursor']}", **headers).json()
    assert [f["id"] for f in p2["feeds"]] == expected_ids[2:4]

    # 4. Malformed cursor fails closed with 400; limit > 100 rejected with 422
    bad_cursor = auth_client.get("/v1/internal/feeds/due?cursor=not-valid-base64!!!", **headers)
    assert bad_cursor.status_code == 400
    assert bad_cursor.json()["code"] == "invalid_cursor"

    too_big = auth_client.get("/v1/internal/feeds/due?limit=101", **headers)
    assert too_big.status_code == 422


@pytest.mark.django_db
def test_spec011_internal_due_feeds_default_batch_capped_at_100(monkeypatch, users, auth_client):
    """T007: Default GET /v1/internal/feeds/due batch is bounded to <= 100 with has_more/next_cursor."""
    monkeypatch.setenv("WORKER_SHARED_SECRET", "test-spec011-cap-secret")
    headers = {"HTTP_X_WORKER_SECRET": "test-spec011-cap-secret"}

    now = timezone.now()
    alice = users["alice"]
    feeds = [
        FeedSource(
            canonical_feed_url=f"https://cap-{idx:03d}.example.org/rss.xml",
            next_poll_at=now - timedelta(minutes=200 - idx),
        )
        for idx in range(105)
    ]
    FeedSource.objects.bulk_create(feeds)
    FeedSubscription.objects.bulk_create(
        [
            FeedSubscription(user=alice, feed=f, status=FeedSubscription.Status.ACTIVE)
            for f in feeds
        ]
    )

    page1 = auth_client.get("/v1/internal/feeds/due", **headers)
    assert page1.status_code == 200
    body1 = page1.json()
    assert len(body1["feeds"]) == 100
    assert body1["has_more"] is True
    assert body1["next_cursor"]

    page2 = auth_client.get(f"/v1/internal/feeds/due?cursor={body1['next_cursor']}", **headers)
    assert page2.status_code == 200
    body2 = page2.json()
    assert len(body2["feeds"]) == 5
    assert body2["has_more"] is False
    assert body2["next_cursor"] is None
    assert len({f["id"] for f in body1["feeds"]} | {f["id"] for f in body2["feeds"]}) == 105


@pytest.mark.django_db
def test_spec011_subscriptions_api_additive_health_metadata_and_no_n_plus_1(auth_client, users):
    """T007: GET /v1/feeds/subscriptions returns additive health fields in O(1) SQL queries."""
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    now = datetime(2026, 12, 22, 12, 0, tzinfo=UTC)
    free_user = users["alice"]
    pro_user = users["bob"]
    pro_user.pro_entitlement_active = True
    pro_user.save(update_fields=["pro_entitlement_active"])

    direct_feed = FeedSource.objects.create(
        canonical_feed_url="https://health-direct.example.org/rss.xml",
        title="Direct Health",
        site_url="https://health-direct.example.org/",
        poll_interval_minutes=360,
        last_polled_at=now - timedelta(minutes=30),
        next_poll_at=now + timedelta(minutes=330),
        consecutive_failures=0,
        last_error_code="",
    )
    rsshub_err_feed = FeedSource.objects.create(
        canonical_feed_url="rsshub://sspai/health",
        title="SSPAI Health",
        site_url="https://sspai.com/",
        poll_interval_minutes=120,
        last_polled_at=now - timedelta(minutes=15),
        next_poll_at=now + timedelta(minutes=480),
        consecutive_failures=3,
        last_error_code="http_503",
    )
    FeedSubscription.objects.create(user=free_user, feed=direct_feed, status=FeedSubscription.Status.ACTIVE)
    FeedSubscription.objects.create(user=free_user, feed=rsshub_err_feed, status=FeedSubscription.Status.ERROR)
    # Pro peer also subscribed to rsshub_err_feed -> Free user sees shared poll_cadence_tier="pro", 120m!
    FeedSubscription.objects.create(user=pro_user, feed=rsshub_err_feed, status=FeedSubscription.Status.ERROR)

    # Add 8 more feeds to confirm O(1) query count (zero N+1)
    for idx in range(8):
        extra = FeedSource.objects.create(
            canonical_feed_url=f"https://extra-{idx}.example.org/rss.xml",
            title=f"Extra {idx}",
        )
        FeedSubscription.objects.create(user=free_user, feed=extra, status=FeedSubscription.Status.ACTIVE)

    with CaptureQueriesContext(connection) as ctx:
        resp = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert resp.status_code == 200, resp.content
    assert len(ctx.captured_queries) <= 4, f"Expected O(1) queries, got {len(ctx.captured_queries)}"

    subs_by_url = {row["feed_url"]: row for row in resp.json()["subscriptions"]}
    assert len(subs_by_url) == 10

    direct_row = subs_by_url["https://health-direct.example.org/rss.xml"]
    assert direct_row["title"] == "Direct Health"
    assert direct_row["status"] == "active"
    assert direct_row["last_error_code"] is None
    assert direct_row["feed_source_id"] == str(direct_feed.id)
    assert direct_row["site_url"] == "https://health-direct.example.org/"
    assert direct_row["route_kind"] == "direct"
    assert direct_row["poll_cadence_tier"] == "free"
    assert direct_row["poll_interval_minutes"] == 360
    assert direct_row["last_polled_at"] is not None
    assert direct_row["next_poll_at"] is not None
    assert direct_row["consecutive_failures"] == 0

    rsshub_row = subs_by_url["rsshub://sspai/health"]
    assert rsshub_row["title"] == "SSPAI Health"
    assert rsshub_row["status"] == "error"
    assert rsshub_row["last_error_code"] == "http_503"
    assert rsshub_row["feed_source_id"] == str(rsshub_err_feed.id)
    assert rsshub_row["site_url"] == "https://sspai.com/"
    assert rsshub_row["route_kind"] == "rsshub"
    assert rsshub_row["poll_cadence_tier"] == "pro"
    assert rsshub_row["poll_interval_minutes"] == 120
    assert rsshub_row["consecutive_failures"] == 3


@pytest.mark.django_db
def test_spec011_entitlements_sync_reconciles_feeds_under_verified_membership(client, settings):
    """T005: POST /v1/sync/entitlements/sync reconciles feed cadences cleanly under verified membership."""
    settings.WORKER_SHARED_SECRET = "test-spec011-sync-membership"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    now = timezone.now()
    user = UserProfile.objects.create(clerk_user_id="spec011_verified_user", pro_entitlement_active=False)
    feed = FeedSource.objects.create(
        canonical_feed_url="https://verified-member.example.org/rss.xml",
        poll_interval_minutes=360,
        last_polled_at=now - timedelta(hours=2),
        next_poll_at=now + timedelta(hours=4),
    )
    FeedSubscription.objects.create(user=user, feed=feed, status=FeedSubscription.Status.ACTIVE)

    pro_snapshot = {
        "tier": "pro",
        "status": "active",
        "product_id": "app.readerpod.pro.annual",
        "expires_at": (now + timedelta(days=30)).isoformat(),
        "grace_period_expires_at": None,
    }
    resp = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=user.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(pro_snapshot),
    )
    assert resp.status_code == 200, resp.content
    feed.refresh_from_db()
    assert feed.poll_interval_minutes == 60
    assert feed.next_poll_at <= now + timedelta(seconds=5)
    # Verified membership mode stays non-mutating on UserProfile
    user.refresh_from_db()
    assert user.pro_entitlement_active is False


@pytest.mark.django_db
def test_spec011_concurrent_library_item_conflict_emits_no_phantom_sync_changelog(
    monkeypatch, users
):
    """Finding 1 regression: skipped bulk_create conflict MUST NOT emit a phantom SyncChangeLog."""
    from apps.sync.models import SyncChangeLog

    alice = users["alice"]
    feed = FeedSource.objects.create(canonical_feed_url="https://paulgraham.com/rss.xml")
    FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)

    real_bulk_create = LibraryItem.objects.bulk_create
    race_injected = {"done": False}

    def racing_bulk_create(objs, *args, **kwargs):
        # Simulate a concurrent transaction winning the insert for the first (user, article) pair
        # with a DIFFERENT UUID right before our bulk_create(..., ignore_conflicts=True) executes.
        if not race_injected["done"] and objs:
            race_injected["done"] = True
            first = objs[0]
            LibraryItem.objects.create(
                user_id=first.user_id,
                article_id=first.article_id,
                state=LibraryItem.State.INBOX,
                saved_via=LibraryItem.SavedVia.RSS,
                import_status=LibraryItem.ImportStatus.QUEUED,
            )
        return real_bulk_create(objs, *args, **kwargs)

    monkeypatch.setattr(LibraryItem.objects, "bulk_create", racing_bulk_create)

    res = poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
    )
    assert res.status == "ok"
    assert res.entries_created == 1
    assert res.entries_skipped == 1

    persisted_ids = set(LibraryItem.objects.filter(user=alice).values_list("id", flat=True))
    assert len(persisted_ids) == 2

    logs = list(SyncChangeLog.objects.filter(user=alice))
    assert len(logs) == 1
    assert logs[0].entity_id in persisted_ids, "Phantom SyncChangeLog emitted for skipped conflict!"


@pytest.mark.django_db
def test_spec011_concurrent_article_and_import_job_conflicts_fall_back_to_db_requery(
    monkeypatch, users
):
    """Verify _bulk_create_count_inserted falls back to DB re-query on CanonicalArticle & ImportJob conflicts."""
    from apps.extraction.models import ImportJob
    from apps.library.models import CanonicalArticle

    alice = users["alice"]
    feed = FeedSource.objects.create(canonical_feed_url="https://paulgraham.com/rss.xml")
    FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)

    real_article_bulk = CanonicalArticle.objects.bulk_create
    real_job_bulk = ImportJob.objects.bulk_create
    injected = {"article": False, "job": False}
    winning_ids: dict[str, object] = {}

    def racing_article_bulk(objs, *args, **kwargs):
        if not injected["article"] and objs:
            injected["article"] = True
            first = objs[0]
            winner = CanonicalArticle.objects.create(
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                url_hash=first.url_hash,
                source_type=first.source_type,
                canonical_url=first.canonical_url,
                owner_user=None,
                source_domain=first.source_domain,
                title="Winning Concurrent Article",
                access_state=CanonicalArticle.AccessState.METADATA_ONLY,
            )
            winning_ids["article"] = winner.id
        return real_article_bulk(objs, *args, **kwargs)

    def racing_job_bulk(objs, *args, **kwargs):
        if not injected["job"] and objs:
            injected["job"] = True
            first = objs[0]
            winner = ImportJob.objects.create(
                user_id=first.user_id,
                idempotency_key=first.idempotency_key,
                submitted_url=first.submitted_url,
                source_type=first.source_type,
                status=ImportJob.Status.QUEUED,
            )
            winning_ids["job"] = winner.id
        return real_job_bulk(objs, *args, **kwargs)

    monkeypatch.setattr(CanonicalArticle.objects, "bulk_create", racing_article_bulk)
    monkeypatch.setattr(ImportJob.objects, "bulk_create", racing_job_bulk)

    res = poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
        create_import_jobs=True,
    )
    assert res.status == "ok"
    assert res.entries_created == 2
    assert LibraryItem.objects.filter(user=alice, article_id=winning_ids["article"]).exists()
    assert str(winning_ids["job"]) in {job["job_id"] for job in (res.new_import_jobs or [])}


@pytest.mark.django_db
def test_spec011_repeat_import_status_transitions_emit_every_sync_pull_delta(auth_client, users):
    """Finding 2 regression: queued -> ready -> fallback -> ready emits every delta to /v1/sync/pull."""
    from apps.library.models import CanonicalArticle
    from apps.sync.models import SyncChangeLog

    alice = users["alice"]
    feed = FeedSource.objects.create(canonical_feed_url="https://paulgraham.com/rss.xml")
    FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)

    # 1. Initial ingest: queued
    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML))
    article = CanonicalArticle.objects.get(canonical_url="https://paulgraham.com/greatwork.html")

    def pull_statuses(cursor: int) -> tuple[int, list[str]]:
        r = auth_client.get(
            f"/v1/sync/pull?cursor={cursor}&device_id=ios-spec011-transitions",
            **_headers("tok-alice"),
        )
        assert r.status_code == 200
        body = r.json()
        statuses = [
            c["payload"]["import_status"]
            for c in body["changes"]
            if c["payload"]["article_id"] == str(article.id)
        ]
        return body["next_cursor"], statuses

    cursor, s0 = pull_statuses(0)
    assert s0 == [LibraryItem.ImportStatus.QUEUED]

    # 2. Transition queued -> ready
    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.r2_markdown_key = "content/public/greatwork.md"
    article.save(update_fields=["access_state", "r2_markdown_key"])
    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML))
    cursor, s1 = pull_statuses(cursor)
    assert s1 == [LibraryItem.ImportStatus.READY]

    # 3. Transition ready -> fallback
    article.access_state = CanonicalArticle.AccessState.PAYWALL_PREVIEW
    article.save(update_fields=["access_state"])
    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML))
    cursor, s2 = pull_statuses(cursor)
    assert s2 == [LibraryItem.ImportStatus.FALLBACK]

    # 4. Repeat transition fallback -> ready (must NOT be suppressed by prior ready mutation_id!)
    article.access_state = CanonicalArticle.AccessState.PUBLIC_FULL
    article.save(update_fields=["access_state"])
    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML))
    cursor, s3 = pull_statuses(cursor)
    assert s3 == [LibraryItem.ImportStatus.READY]

    # 5. Unchanged replay emits 0 extra SyncChangeLog rows
    count_before_replay = SyncChangeLog.objects.filter(user=alice).count()
    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML))
    assert SyncChangeLog.objects.filter(user=alice).count() == count_before_replay


@pytest.mark.django_db
def test_spec011_billing_webhook_and_entitlement_sync_isolate_cadence_reconcile_failures(
    monkeypatch, settings, client, auth_client, users, django_capture_on_commit_callbacks
):
    """Finding 3 regression: FeedSource lock/DB errors during cadence reconcile never break billing or sync."""
    from django.db import OperationalError

    from apps.sync.models import EntitlementEvent, UserEntitlement
    from apps.sync.service import process_revenuecat_webhook

    settings.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT = "PRODUCTION"
    settings.WORKER_SHARED_SECRET = "test-spec011-isolation"
    alice = users["alice"]
    feed = FeedSource.objects.create(canonical_feed_url="https://isolated.example.org/rss.xml")
    FeedSubscription.objects.create(user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE)

    def boom(*_args, **_kwargs):
        raise OperationalError("simulated FeedSource lock timeout")

    monkeypatch.setattr(ingestion_service, "reconcile_feed_cadences_for_user", boom)

    # 1. RevenueCat webhook commits billing changes cleanly even if on_commit reconciliation fails
    now = timezone.now()
    with django_capture_on_commit_callbacks(execute=True):
        res = process_revenuecat_webhook(
            {
                "id": "spec011-evt-isolated-1",
                "type": "INITIAL_PURCHASE",
                "app_user_id": alice.clerk_user_id,
                "product_id": "app.readerpod.pro.annual",
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "store": "APP_STORE",
                "event_timestamp_ms": 1_900_000_500_000,
                "expiration_at_ms": int((now + timedelta(days=30)).timestamp() * 1000),
            }
        )
    assert res == {"status": "applied", "event_id": "spec011-evt-isolated-1"}
    alice.refresh_from_db()
    assert alice.pro_entitlement_active is True
    assert UserEntitlement.objects.get(user=alice).tier == UserEntitlement.Tier.PRO
    assert EntitlementEvent.objects.filter(event_id="spec011-evt-isolated-1").exists()

    # 2. Legacy POST /v1/sync/entitlements/sync still returns 200 if reconciliation raises
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = False
    r_legacy = auth_client.post("/v1/sync/entitlements/sync", **_headers("tok-alice"))
    assert r_legacy.status_code == 200, r_legacy.content
    assert r_legacy.json()["pro_entitlement_active"] is True

    # 3. Verified-membership POST /v1/sync/entitlements/sync still returns 200 if reconciliation raises
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    pro_snapshot = {
        "tier": "pro",
        "status": "active",
        "product_id": "app.readerpod.pro.annual",
        "expires_at": (now + timedelta(days=30)).isoformat(),
        "grace_period_expires_at": None,
    }
    r_verified = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=alice.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(pro_snapshot),
    )
    assert r_verified.status_code == 200, r_verified.content
    assert r_verified.json()["pro_entitlement_active"] is True


@pytest.mark.django_db
@pytest.mark.parametrize("status_kind", ["active", "grace_period"])
def test_spec011_entitlements_sync_expired_verified_membership_does_not_promote_feeds(
    client, settings, status_kind
):
    """Finding 4 regression: expired verified membership timestamps MUST NOT promote Free feeds to Pro."""
    settings.WORKER_SHARED_SECRET = "test-spec011-expired-verified"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    now = timezone.now()
    user = UserProfile.objects.create(
        clerk_user_id=f"spec011_exp_verified_{status_kind}",
        pro_entitlement_active=False,
    )
    feed = FeedSource.objects.create(
        canonical_feed_url=f"https://exp-verified-{status_kind}.example.org/rss.xml",
        poll_interval_minutes=60,
        last_polled_at=now - timedelta(minutes=10),
        next_poll_at=now + timedelta(minutes=50),
    )
    FeedSubscription.objects.create(user=user, feed=feed, status=FeedSubscription.Status.ACTIVE)

    expired_snapshot = {
        "tier": "pro",
        "status": status_kind,
        "product_id": "app.readerpod.pro.annual",
        "expires_at": (now - timedelta(hours=1)).isoformat() if status_kind == "active" else None,
        "grace_period_expires_at": (
            (now - timedelta(hours=1)).isoformat() if status_kind == "grace_period" else None
        ),
    }
    resp = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=user.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(expired_snapshot),
    )
    assert resp.status_code == 200, resp.content
    feed.refresh_from_db()
    # Expired verified snapshot must resolve as Free (360m), never Pro (60m)!
    assert feed.poll_interval_minutes == 360
    assert feed.next_poll_at >= now + timedelta(minutes=340)


# ==============================================================================
# Spec 011 Phase 1B — Lock-Safe PG Schema, Warm Backfill & Strong Attribution
# ==============================================================================


@pytest.mark.django_db
def test_spec011_golden_multiauthor_feed_conservation_and_warm_backfill(auth_client, users):
    """Golden Multi-Author Conservation: 10/10 sspai entries (6 distinct authors, CJK/ASCII, covers),
    0 lost authors, 0 duplicates, 0 upstream fetches on warm join, exact newest-first backfill,
    GET /v1/feeds/subscriptions/{id}/articles attribution, and strict Zone C isolation.
    """
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.ingestion.models import FeedSourceArticle
    from apps.ingestion.service import subscribe_user_to_feed
    from apps.library.models import CanonicalArticle
    from apps.sync.models import SyncChangeLog

    alice = users["alice"]
    bob = users["bob"]
    base_time = datetime(2026, 12, 22, 18, 0, tzinfo=UTC)

    # 10 realistic multi-author sspai entries across 6 distinct authors (mixed CJK/ASCII + covers).
    # Intentionally listed in shuffled order inside the RSS XML to prove newest-first ordering
    # comes from `published_at DESC NULLS LAST, discovered_at DESC`, not XML order.
    golden_specs = [
        (0, "https://sspai.com/post/90010", "Apple Intelligence 深度体验与工作流重构", "少数派编辑部", 10),
        (1, "https://sspai.com/post/90001", "Mac mini M4 Pro Desk Setup Guide", "Linus Chen", 1),
        (2, "https://sspai.com/post/90008", "2026 年度效率工具盘点：从 Obsidian 到 Readwise", "水母", 8),
        (3, "https://sspai.com/post/90003", "Building Local-First Sync Engines in Swift 6", "Alex Rivera", 3),
        (4, "https://sspai.com/post/90009", "少数派十周年：内容社区如何穿越周期", "老麦", 9),
        (5, "https://sspai.com/post/90002", "Pocket Casts vs Overcast：播客客户端横评", "张小龙", 2),
        (6, "https://sspai.com/post/90007", "Cloudflare Workers Containers 实战成本优化", "Linus Chen", 7),
        (7, "https://sspai.com/post/90004", "用 Shortcuts 打造全自动信息收集流", "少数派编辑部", 4),
        (8, "https://sspai.com/post/90006", "PostgreSQL 16 Concurrent Indexing Field Notes", "Alex Rivera", 6),
        (9, "https://sspai.com/post/90005", "iPadOS 26 分屏与外接显示器阅读指南", "水母", 5),
    ]
    expected_authors = {"少数派编辑部", "Linus Chen", "水母", "Alex Rivera", "老麦", "张小龙"}
    assert len(expected_authors) == 6

    items_xml: list[str] = []
    for idx, url, title, author, rank in golden_specs:
        pub_dt = base_time - timedelta(hours=11 - rank)  # higher rank = newer published_at
        pub_rfc822 = pub_dt.strftime("%a, %d %b %Y %H:%M:%S GMT")
        cover_url = f"https://cdnfile.sspai.com/2026/12/22/cover-{idx}.jpg"
        items_xml.append(
            f"""
            <item>
              <title>{title}</title>
              <link>{url}?utm_source=rss</link>
              <author>{author}</author>
              <pubDate>{pub_rfc822}</pubDate>
              <enclosure url="{cover_url}" type="image/jpeg" length="102400" />
              <description><![CDATA[<p><img src="{cover_url}" /></p><p>{title} — 精选摘要内容。</p>]]></description>
            </item>"""
        )

    sspai_golden_xml = (
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<rss version="2.0"><channel>'
        "<title>少数派</title>"
        "<link>https://sspai.com</link>"
        + "".join(items_xml)
        + "</channel></rss>"
    )

    feed = FeedSource.objects.create(
        canonical_feed_url="https://sspai.com/feed",
        title="少数派",
    )
    alice_sub = FeedSubscription.objects.create(
        user=alice, feed=feed, status=FeedSubscription.Status.ACTIVE
    )

    etag_v1 = '"sspai-golden-v1"'
    lm_v1 = "Tue, 22 Dec 2026 18:00:00 GMT"
    poll_res = poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(
            status_code=200, body=sspai_golden_xml, etag=etag_v1, last_modified=lm_v1
        ),
        now=base_time,
        create_import_jobs=True,
    )
    assert poll_res.status == "ok"
    assert poll_res.entries_created == 10
    assert poll_res.entries_skipped == 0

    feed.refresh_from_db()
    assert feed.route_kind == FeedSource.RouteKind.DIRECT
    assert feed.effective_tier == FeedSource.EffectiveTier.FREE
    assert feed.etag == etag_v1
    assert feed.last_modified == lm_v1

    # Assert 10/10 FeedSourceArticle links, 10/10 LibraryItems, 10/10 SyncChangeLog deltas, 0 lost authors.
    feed_links = list(FeedSourceArticle.objects.select_related("article").filter(feed=feed))
    assert len(feed_links) == 10
    observed_authors = {
        a["name"]
        for link in feed_links
        for a in (link.article.authors or [])
        if isinstance(a, dict) and a.get("name")
    }
    assert observed_authors == expected_authors

    alice_items = list(LibraryItem.objects.filter(user=alice, saved_via=LibraryItem.SavedVia.RSS))
    assert len(alice_items) == 10
    assert all(item.state == LibraryItem.State.INBOX for item in alice_items)

    alice_logs = list(SyncChangeLog.objects.filter(user=alice).order_by("seq"))
    assert len(alice_logs) == 10
    assert all(log.origin_device_id == "cloud-rss-poller" for log in alice_logs)
    assert all(log.payload_json.get("source_feed_id") == str(feed.id) for log in alice_logs)

    # Idempotent re-poll creates 0 duplicates across all tables.
    dup_res = poll_feed_source(
        feed,
        fetcher=lambda *_: FetchedFeedResponse(
            status_code=200, body=sspai_golden_xml, etag=etag_v1, last_modified=lm_v1
        ),
        now=base_time + timedelta(minutes=5),
    )
    assert dup_res.entries_created == 0
    assert dup_res.entries_skipped == 10
    assert FeedSourceArticle.objects.filter(feed=feed).count() == 10
    assert LibraryItem.objects.filter(user=alice).count() == 10
    assert SyncChangeLog.objects.filter(user=alice).count() == 10

    # Inject a Zone C private/authorized article linked to this FeedSource with the NEWEST timestamp
    # to prove warm backfill and feed-articles API NEVER leak Zone C content across tenants!
    private_article = CanonicalArticle.objects.create(
        visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
        owner_user=alice,
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url="https://sspai.com/post/private-zone-c-secret",
        url_hash="c" * 64,
        source_domain="sspai.com",
        title="Alice Private Authorized Capture",
        authors=[{"name": "Private Author"}],
        published_at=base_time + timedelta(hours=1),
        access_state=CanonicalArticle.AccessState.AUTHORIZED_FULL,
    )
    FeedSourceArticle.objects.create(
        feed=feed,
        article=private_article,
        published_at=private_article.published_at,
    )

    # Subscribe Bob to the warm feed: MUST make 0 upstream fetches and preserve ETag/Last-Modified.
    upstream_calls = 0

    def fail_on_warm_fetch(*_args, **_kwargs):
        nonlocal upstream_calls
        upstream_calls += 1
        raise AssertionError("Warm subscribe MUST make 0 upstream fetches!")

    bob_sub = subscribe_user_to_feed(
        bob,
        "https://sspai.com/feed",
        fetcher=fail_on_warm_fetch,
        now=base_time + timedelta(minutes=10),
    )
    assert upstream_calls == 0

    feed.refresh_from_db()
    assert feed.etag == etag_v1
    assert feed.last_modified == lm_v1

    expected_newest_first_urls = [
        spec[1] for spec in sorted(golden_specs, key=lambda s: s[4], reverse=True)
    ]

    # Bob received 10/10 warm-backfilled LibraryItems + SyncChangeLog deltas in exact newest-first order
    # and ZERO Zone C private articles!
    bob_items = list(LibraryItem.objects.select_related("article").filter(user=bob))
    assert len(bob_items) == 10
    assert all(item.state == LibraryItem.State.INBOX for item in bob_items)
    assert all(item.saved_via == LibraryItem.SavedVia.RSS for item in bob_items)
    assert all(item.article_id != private_article.id for item in bob_items)

    bob_logs = list(SyncChangeLog.objects.filter(user=bob).order_by("seq"))
    assert len(bob_logs) == 10
    assert all(log.origin_device_id == "cloud-rss-poller" for log in bob_logs)
    assert all(log.payload_json.get("source_feed_id") == str(feed.id) for log in bob_logs)
    assert all(log.payload_json.get("saved_at") is not None for log in bob_logs)

    article_url_by_id = {
        str(item.article_id): item.article.canonical_url for item in bob_items
    }
    bob_log_urls = [article_url_by_id[log.payload_json["article_id"]] for log in bob_logs]
    assert bob_log_urls == expected_newest_first_urls

    # GET /v1/sync/pull exposes `source_feed_id` for deterministic iOS feed attribution.
    pull_bob = auth_client.get(
        "/v1/sync/pull?cursor=0&device_id=ios-bob-warm-backfill",
        **_headers("tok-bob"),
    )
    assert pull_bob.status_code == 200, pull_bob.content
    pull_changes = pull_bob.json()["changes"]
    assert len(pull_changes) == 10
    assert [article_url_by_id[c["payload"]["article_id"]] for c in pull_changes] == expected_newest_first_urls
    assert all(c["payload"]["source_feed_id"] == str(feed.id) for c in pull_changes)

    # GET /v1/feeds/subscriptions/{id}/articles returns 10/10 exact public articles in O(1) SQL queries,
    # preserves all 6 distinct authors, excludes Zone C private article, and returns 404 for non-owners.
    with CaptureQueriesContext(connection) as articles_ctx:
        articles_resp = auth_client.get(
            f"/v1/feeds/subscriptions/{bob_sub.id}/articles",
            **_headers("tok-bob"),
        )
    assert articles_resp.status_code == 200, articles_resp.content
    assert len(articles_ctx) <= 4, f"Expected O(1) queries (<=4), got {len(articles_ctx)}"
    for query in articles_ctx:
        assert "content_json" not in query["sql"], f"content_json leaked into SQL: {query['sql']}"

    articles_body = articles_resp.json()
    assert articles_body["subscription_id"] == str(bob_sub.id)
    assert articles_body["feed_source_id"] == str(feed.id)
    assert articles_body["feed_url"] == "https://sspai.com/feed"
    assert len(articles_body["articles"]) == 10
    assert [row["article"]["canonical_url"] for row in articles_body["articles"]] == expected_newest_first_urls
    assert all(row["feed_source_id"] == str(feed.id) for row in articles_body["articles"])
    assert all(row["library_item_id"] is not None for row in articles_body["articles"])
    assert all(row["state"] == LibraryItem.State.INBOX for row in articles_body["articles"])
    api_authors = {
        author
        for row in articles_body["articles"]
        for author in row["article"]["authors"]
    }
    assert api_authors == expected_authors
    assert all(
        row["article"]["id"] != str(private_article.id) for row in articles_body["articles"]
    )

    # Non-owner access fails closed with 404 (never leaks subscription existence).
    wrong_owner = auth_client.get(
        f"/v1/feeds/subscriptions/{bob_sub.id}/articles",
        **_headers("tok-alice"),
    )
    assert wrong_owner.status_code == 404

    # Alice calling her own subscription also sees 10/10 public articles (NEVER her own Zone C private row).
    alice_articles_resp = auth_client.get(
        f"/v1/feeds/subscriptions/{alice_sub.id}/articles",
        **_headers("tok-alice"),
    )
    assert alice_articles_resp.status_code == 200
    assert len(alice_articles_resp.json()["articles"]) == 10
    assert all(
        row["article"]["id"] != str(private_article.id)
        for row in alice_articles_resp.json()["articles"]
    )


@pytest.mark.django_db
def test_spec011_warm_backfill_caps_at_20_respects_nulls_last_and_preserves_existing_queue(users):
    """T012: Warm backfill caps at 20 newest public items (NULLS LAST) without overwriting Queue/Archive."""
    from apps.ingestion.models import FeedSourceArticle
    from apps.ingestion.service import WARM_BACKFILL_MAX_ITEMS, subscribe_user_to_feed
    from apps.library.models import CanonicalArticle
    from apps.sync.models import SyncChangeLog

    now = datetime(2026, 12, 22, 19, 0, tzinfo=UTC)
    bob = users["bob"]
    feed = FeedSource.objects.create(
        canonical_feed_url="https://cap20.example.org/feed.xml",
        title="Cap 20 Feed",
        etag='"etag-cap20"',
        last_polled_at=now - timedelta(minutes=15),
        next_poll_at=now + timedelta(hours=5),
    )

    # Seed 23 dated articles + 2 undated articles (NULLS LAST -> must fall outside top 20).
    articles: list[CanonicalArticle] = []
    links: list[FeedSourceArticle] = []
    for idx in range(25):
        pub_at = None if idx >= 23 else now - timedelta(hours=idx)
        url = f"https://cap20.example.org/post-{idx:02d}"
        art = CanonicalArticle(
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            owner_user=None,
            source_type=CanonicalArticle.SourceType.WEB,
            canonical_url=url,
            url_hash=f"{idx:064x}",
            source_domain="cap20.example.org",
            title=f"Cap20 Post {idx}",
            access_state=CanonicalArticle.AccessState.PUBLIC_FULL if idx == 0 else CanonicalArticle.AccessState.METADATA_ONLY,
            r2_markdown_key="content/public/post-00.md" if idx == 0 else "",
            published_at=pub_at,
        )
        articles.append(art)
    CanonicalArticle.objects.bulk_create(articles)
    for art in articles:
        links.append(FeedSourceArticle(feed=feed, article=art, published_at=art.published_at))
    FeedSourceArticle.objects.bulk_create(links)

    # Bob already saved post-01 manually in QUEUE with a note -> warm backfill must preserve it.
    existing_queue = LibraryItem.objects.create(
        user=bob,
        article=articles[1],
        state=LibraryItem.State.QUEUE,
        saved_via=LibraryItem.SavedVia.MANUAL,
        note="Keep my manual queue note",
    )

    subscribe_user_to_feed(
        bob,
        "https://cap20.example.org/feed.xml",
        fetcher=lambda *_: (_ for _ in ()).throw(AssertionError("Warm join must not fetch")),
        now=now,
    )

    bob_items = list(LibraryItem.objects.filter(user=bob))
    assert len(bob_items) == WARM_BACKFILL_MAX_ITEMS  # 19 newly backfilled + 1 preserved Queue item
    assert SyncChangeLog.objects.filter(user=bob).count() == WARM_BACKFILL_MAX_ITEMS - 1

    existing_queue.refresh_from_db()
    assert existing_queue.state == LibraryItem.State.QUEUE
    assert existing_queue.note == "Keep my manual queue note"

    # Stored article #0 backfilled directly as READY, while metadata-only #2 is QUEUED.
    item0 = LibraryItem.objects.get(user=bob, article=articles[0])
    item2 = LibraryItem.objects.get(user=bob, article=articles[2])
    assert item0.import_status == LibraryItem.ImportStatus.READY
    assert item2.import_status == LibraryItem.ImportStatus.QUEUED

    # Oldest 3 dated (#20..#22) and both undated (#23..#24, NULLS LAST) were NOT backfilled.
    excluded_ids = {articles[i].id for i in range(20, 25)}
    assert excluded_ids.isdisjoint({item.article_id for item in bob_items})


@pytest.mark.django_db
def test_spec011_persisted_route_tier_and_trial_expires_at_projection(
    monkeypatch, settings, client, auth_client, users, django_capture_on_commit_callbacks
):
    """T012: `route_kind`/`effective_tier` stay persisted and `trial_expires_at > now` grants Pro cadence."""
    from apps.ingestion.service import (
        resolve_feed_cadence,
        subscribe_user_to_feed,
        unsubscribe_user_from_feed,
    )
    from apps.sync.service import process_revenuecat_webhook

    settings.REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT = "PRODUCTION"
    settings.WORKER_SHARED_SECRET = "test-spec011-trial-secret"

    now = datetime(2026, 12, 22, 15, 0, tzinfo=UTC)
    trial_user = users["alice"]
    trial_user.trial_expires_at = now + timedelta(days=7)
    trial_user.save(update_fields=["trial_expires_at"])

    sub = subscribe_user_to_feed(
        trial_user,
        "rsshub://sspai/trial-route",
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"t-1"'),
        now=now,
    )
    feed = sub.feed
    feed.refresh_from_db()
    assert feed.route_kind == FeedSource.RouteKind.RSSHUB
    assert feed.effective_tier == FeedSource.EffectiveTier.PRO
    assert feed.poll_interval_minutes == 120
    assert resolve_feed_cadence(feed, now=now) == ("pro", "rsshub", 120)

    # Expired trial reverts cleanly to Free cadence (720m for rsshub).
    trial_user.trial_expires_at = now - timedelta(minutes=1)
    trial_user.save(update_fields=["trial_expires_at"])
    assert resolve_feed_cadence(feed, now=now) == ("free", "rsshub", 720)

    poll_feed_source(feed, fetcher=lambda *_: FetchedFeedResponse(status_code=304), now=now)
    feed.refresh_from_db()
    assert feed.route_kind == FeedSource.RouteKind.RSSHUB
    assert feed.effective_tier == FeedSource.EffectiveTier.FREE
    assert feed.poll_interval_minutes == 720

    # RevenueCat TRIAL webhook projects `trial_expires_at` and upgrades `FeedSource.effective_tier`.
    monkeypatch.setattr("apps.sync.service.timezone.now", lambda: now)
    trial_end = now + timedelta(days=14)
    with django_capture_on_commit_callbacks(execute=True):
        res_trial = process_revenuecat_webhook(
            {
                "id": "spec011-trial-start",
                "type": "INITIAL_PURCHASE",
                "app_user_id": trial_user.clerk_user_id,
                "product_id": "app.readerpod.pro.annual",
                "environment": "PRODUCTION",
                "entitlement_ids": ["pro"],
                "period_type": "TRIAL",
                "store": "APP_STORE",
                "event_timestamp_ms": 1_900_100_000_000,
                "expiration_at_ms": int(trial_end.timestamp() * 1000),
            }
        )
    assert res_trial["status"] == "applied"
    trial_user.refresh_from_db()
    assert trial_user.trial_expires_at == trial_end
    feed.refresh_from_db()
    assert feed.effective_tier == FeedSource.EffectiveTier.PRO
    assert feed.poll_interval_minutes == 120

    # Verified membership entitlement sync projects `trial_expires_at` when provided.
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    bob = users["bob"]
    bob_feed = FeedSource.objects.create(
        canonical_feed_url="https://trial-verified.example.org/rss.xml",
        poll_interval_minutes=360,
        last_polled_at=now - timedelta(hours=2),
        next_poll_at=now + timedelta(hours=4),
    )
    FeedSubscription.objects.create(user=bob, feed=bob_feed, status=FeedSubscription.Status.ACTIVE)
    verified_trial_end = timezone.now() + timedelta(days=5)
    snapshot = {
        "tier": "free",
        "status": "expired",
        "product_id": None,
        "expires_at": None,
        "grace_period_expires_at": None,
        "trial_expires_at": verified_trial_end.isoformat(),
    }
    sync_resp = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=bob.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(snapshot),
    )
    assert sync_resp.status_code == 200, sync_resp.content
    bob.refresh_from_db()
    bob_feed.refresh_from_db()
    assert bob.trial_expires_at == verified_trial_end
    assert bob_feed.effective_tier == FeedSource.EffectiveTier.PRO
    assert bob_feed.poll_interval_minutes == 60

    # Unsubscribing the last subscriber deactivates orphan and resets effective_tier to "free".
    assert unsubscribe_user_from_feed(trial_user, sub.id, now=now) is True
    feed.refresh_from_db()
    assert feed.effective_tier == FeedSource.EffectiveTier.FREE
    assert feed.route_kind == FeedSource.RouteKind.RSSHUB
    assert feed.next_poll_at is None


@pytest.mark.django_db
def test_spec011_postgres_explain_scheduler_and_article_indexes(db):
    """T012: Postgres 16 EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) verifies `idx_feed_source_due_tier_poll`
    and `idx_feed_source_article_recent` are valid, ready, and chosen by the planner.
    """
    from django.db import connection

    from apps.ingestion.models import FeedSourceArticle
    from apps.library.models import CanonicalArticle

    if connection.vendor != "postgresql":
        pytest.skip(f"PostgreSQL EXPLAIN gate requires postgresql (active: {connection.vendor})")

    def _collect_plan_nodes_and_indexes(node: dict) -> tuple[set[str], set[str]]:
        node_types: set[str] = set()
        index_names: set[str] = set()
        if isinstance(node.get("Node Type"), str):
            node_types.add(node["Node Type"])
        if isinstance(node.get("Index Name"), str):
            index_names.add(node["Index Name"])
        for child in node.get("Plans", []) or []:
            if isinstance(child, dict):
                child_types, child_indexes = _collect_plan_nodes_and_indexes(child)
                node_types.update(child_types)
                index_names.update(child_indexes)
        return node_types, index_names

    # 1. Verify both concurrent indexes exist and are indisvalid=true AND indisready=true.
    with connection.cursor() as cursor:
        for index_name in ("idx_feed_source_due_tier_poll", "idx_feed_source_article_recent"):
            cursor.execute(
                "SELECT idx.indisvalid, idx.indisready "
                "FROM pg_class cls "
                "JOIN pg_namespace ns ON ns.oid = cls.relnamespace "
                "JOIN pg_index idx ON idx.indexrelid = cls.oid "
                "WHERE ns.nspname = current_schema() AND cls.relname = %s",
                [index_name],
            )
            row = cursor.fetchone()
            assert row is not None, f"Expected Postgres index {index_name} to exist"
            assert row[0] is True and row[1] is True, (
                f"Expected {index_name} to be valid & ready, got indisvalid={row[0]}, indisready={row[1]}"
            )

    # 2. Seed enough rows across multiple heap pages so the cost-based planner evaluates selectivity.
    now = datetime(2026, 12, 22, 20, 0, tzinfo=UTC)
    feeds: list[FeedSource] = []
    for idx in range(420):
        is_pro_due = idx < 15
        feeds.append(
            FeedSource(
                canonical_feed_url=f"https://pg-explain-{idx:04d}.example.org/rss.xml",
                title=f"Explain Feed {idx}",
                route_kind=FeedSource.RouteKind.DIRECT,
                effective_tier=(
                    FeedSource.EffectiveTier.PRO if is_pro_due else FeedSource.EffectiveTier.FREE
                ),
                next_poll_at=(
                    now - timedelta(minutes=30 - idx)
                    if is_pro_due
                    else now + timedelta(hours=3 + (idx % 6))
                ),
            )
        )
    FeedSource.objects.bulk_create(feeds)

    target_feed = feeds[0]
    noise_feeds = feeds[1:25]
    articles: list[CanonicalArticle] = []
    for idx in range(450):
        url = f"https://pg-explain-art.example.org/post-{idx:04d}"
        articles.append(
            CanonicalArticle(
                visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
                owner_user=None,
                source_type=CanonicalArticle.SourceType.WEB,
                canonical_url=url,
                url_hash=f"a{idx:063x}",
                source_domain="pg-explain-art.example.org",
                title=f"Explain Article {idx}",
                published_at=now - timedelta(minutes=idx),
                access_state=CanonicalArticle.AccessState.METADATA_ONLY,
            )
        )
    CanonicalArticle.objects.bulk_create(articles)

    links: list[FeedSourceArticle] = []
    for idx, art in enumerate(articles):
        owner_feed = target_feed if idx < 180 else noise_feeds[idx % len(noise_feeds)]
        links.append(
            FeedSourceArticle(
                feed=owner_feed,
                article=art,
                published_at=art.published_at,
            )
        )
    FeedSourceArticle.objects.bulk_create(links)

    with connection.cursor() as cursor:
        cursor.execute("ANALYZE ingestion_feed_source")
        cursor.execute("ANALYZE ingestion_feed_source_article")

        # 3. Verify `idx_feed_source_due_tier_poll` is chosen for due Pro feeds scan.
        cursor.execute(
            "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) "
            "SELECT id, canonical_feed_url FROM ingestion_feed_source "
            "WHERE effective_tier = %s AND next_poll_at <= %s "
            "ORDER BY next_poll_at ASC, created_at ASC LIMIT 20",
            [FeedSource.EffectiveTier.PRO, now],
        )
        due_plan_raw = cursor.fetchone()[0]
        due_plan = json.loads(due_plan_raw) if isinstance(due_plan_raw, str) else due_plan_raw
        due_nodes, due_indexes = _collect_plan_nodes_and_indexes(due_plan[0]["Plan"])
        assert "idx_feed_source_due_tier_poll" in due_indexes, (
            f"Expected idx_feed_source_due_tier_poll in plan, got nodes={due_nodes}, indexes={due_indexes}\n"
            f"{json.dumps(due_plan, indent=2)}"
        )
        assert "Sort" not in due_nodes, (
            f"Expected zero-sort index scan on idx_feed_source_due_tier_poll, got nodes={due_nodes}"
        )

        # 4. Verify `idx_feed_source_article_recent` is chosen for warm-backfill / feed-articles query.
        cursor.execute(
            "EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) "
            "SELECT article_id, published_at, discovered_at FROM ingestion_feed_source_article "
            "WHERE feed_id = %s "
            "ORDER BY published_at DESC NULLS LAST, discovered_at DESC LIMIT 20",
            [str(target_feed.id)],
        )
        art_plan_raw = cursor.fetchone()[0]
        art_plan = json.loads(art_plan_raw) if isinstance(art_plan_raw, str) else art_plan_raw
        art_nodes, art_indexes = _collect_plan_nodes_and_indexes(art_plan[0]["Plan"])
        assert "idx_feed_source_article_recent" in art_indexes, (
            f"Expected idx_feed_source_article_recent in plan, got nodes={art_nodes}, indexes={art_indexes}\n"
            f"{json.dumps(art_plan, indent=2)}"
        )
        assert "Sort" not in art_nodes, (
            f"Expected zero-sort index scan on idx_feed_source_article_recent, got nodes={art_nodes}"
        )


@pytest.mark.django_db
def test_spec011_legacy_pre_phase1b_warm_feed_self_heals_on_new_subscriber(auth_client, users):
    """Blind-review Finding 1: pre-Phase-1B warm FeedSource (last_polled_at != None, etag set,
    0 FeedSourceArticle rows) must coalesce one unconditional poll to self-heal FeedSourceArticle
    (preserving failure backoff), after which subsequent subscribers get 0-fetch warm backfill.
    """
    from apps.ingestion.models import FeedSourceArticle
    from apps.ingestion.service import subscribe_user_to_feed

    now = datetime(2026, 12, 22, 20, 0, tzinfo=UTC)
    alice = users["alice"]
    bob = users["bob"]
    charlie = UserProfile.objects.create(clerk_user_id="spec011_legacy_charlie", email="c@example.com")

    # 1. Healthy pre-Phase-1B warm feed with 0 FeedSourceArticle rows.
    legacy_feed = FeedSource.objects.create(
        canonical_feed_url="https://legacy-warm.example.org/rss.xml",
        title="Legacy Warm Feed",
        etag='"legacy-etag-v1"',
        last_modified="Tue, 22 Dec 2026 10:00:00 GMT",
        last_polled_at=now - timedelta(minutes=30),
        next_poll_at=now + timedelta(hours=5),
        consecutive_failures=0,
    )
    assert FeedSourceArticle.objects.filter(feed=legacy_feed).count() == 0

    # Alice joins -> 0 FeedSourceArticle links exist -> clears etag/last_modified & schedules due now.
    subscribe_user_to_feed(
        alice,
        legacy_feed.canonical_feed_url,
        fetcher=lambda *_: (_ for _ in ()).throw(AssertionError("Known source must not fetch inline")),
        now=now,
    )
    legacy_feed.refresh_from_db()
    assert legacy_feed.etag == ""
    assert legacy_feed.last_modified == ""
    assert legacy_feed.next_poll_at == now

    # Next shared poll executes unconditionally and self-heals FeedSourceArticle!
    seen_headers: list[tuple[str, str]] = []

    def self_heal_fetch(_url: str, etag: str, lm: str) -> FetchedFeedResponse:
        seen_headers.append((etag, lm))
        return FetchedFeedResponse(
            status_code=200,
            body=SAMPLE_RSS_XML,
            etag='"healed-etag-v2"',
            last_modified="Tue, 22 Dec 2026 20:00:00 GMT",
        )

    poll_res = poll_feed_source(legacy_feed, fetcher=self_heal_fetch, now=now)
    assert poll_res.status == "ok"
    assert poll_res.entries_created == 2
    assert seen_headers == [("", "")]
    assert FeedSourceArticle.objects.filter(feed=legacy_feed).count() == 2
    assert LibraryItem.objects.filter(user=alice).count() == 2

    # Bob joins after self-heal -> warm backfill satisfies with 0 upstream fetches & preserves etag!
    bob_sub = subscribe_user_to_feed(
        bob,
        legacy_feed.canonical_feed_url,
        fetcher=lambda *_: (_ for _ in ()).throw(AssertionError("Healed warm join must not fetch")),
        now=now + timedelta(minutes=5),
    )
    legacy_feed.refresh_from_db()
    assert legacy_feed.etag == '"healed-etag-v2"'
    assert legacy_feed.last_modified == "Tue, 22 Dec 2026 20:00:00 GMT"
    assert LibraryItem.objects.filter(user=bob).count() == 2
    articles_resp = auth_client.get(
        f"/v1/feeds/subscriptions/{bob_sub.id}/articles",
        **_headers("tok-bob"),
    )
    assert articles_resp.status_code == 200
    assert len(articles_resp.json()["articles"]) == 2

    # Charlie already owns all 2 articles in Queue before subscribing: has_warm_links=True
    # (even though inserted_count==0), so etag/last_modified MUST still be preserved!
    for link in FeedSourceArticle.objects.filter(feed=legacy_feed):
        LibraryItem.objects.create(
            user=charlie,
            article_id=link.article_id,
            state=LibraryItem.State.QUEUE,
            saved_via=LibraryItem.SavedVia.MANUAL,
        )
    subscribe_user_to_feed(
        charlie,
        legacy_feed.canonical_feed_url,
        fetcher=lambda *_: (_ for _ in ()).throw(AssertionError("Warm join must not fetch")),
        now=now + timedelta(minutes=10),
    )
    legacy_feed.refresh_from_db()
    assert legacy_feed.etag == '"healed-etag-v2"'
    assert legacy_feed.last_modified == "Tue, 22 Dec 2026 20:00:00 GMT"

    # 2. Legacy warm feed currently in failure backoff: clears etag/last_modified but preserves backoff!
    backoff_until = now + timedelta(hours=12)
    flaky_legacy = FeedSource.objects.create(
        canonical_feed_url="https://legacy-flaky.example.org/rss.xml",
        etag='"stale-flaky"',
        last_modified="Mon, 21 Dec 2026 00:00:00 GMT",
        last_polled_at=now - timedelta(hours=1),
        consecutive_failures=2,
        next_poll_at=backoff_until,
    )
    subscribe_user_to_feed(alice, flaky_legacy.canonical_feed_url, now=now)
    flaky_legacy.refresh_from_db()
    assert flaky_legacy.etag == ""
    assert flaky_legacy.last_modified == ""
    assert flaky_legacy.next_poll_at == backoff_until


@pytest.mark.django_db
def test_spec011_verified_membership_trial_revocation_clears_projection_and_isolates_save_errors(
    monkeypatch, settings, client, users
):
    """Blind-review Finding 2: explicit `"trial_expires_at": null` clears stale projected trial so
    subsequent polls & `/v1/internal/feeds/due` stay Free; omitted key preserves webhook-projected
    trial; transient UserProfile.save errors never break `POST /v1/sync/entitlements/sync`.
    """
    from django.db import OperationalError

    settings.WORKER_SHARED_SECRET = "test-spec011-trial-revoke"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    now = timezone.now()

    bob = users["bob"]
    bob.pro_entitlement_active = False
    bob.trial_expires_at = now + timedelta(days=7)
    bob.save(update_fields=["pro_entitlement_active", "trial_expires_at"])

    bob_feed = FeedSource.objects.create(
        canonical_feed_url="https://trial-revoke.example.org/rss.xml",
        effective_tier=FeedSource.EffectiveTier.PRO,
        poll_interval_minutes=60,
        last_polled_at=now - timedelta(minutes=10),
        next_poll_at=now - timedelta(minutes=1),
    )
    FeedSubscription.objects.create(user=bob, feed=bob_feed, status=FeedSubscription.Status.ACTIVE)

    # 1. Explicit `"trial_expires_at": null` clears UserProfile.trial_expires_at and demotes feed.
    revoked_snapshot = {
        "tier": "free",
        "status": "expired",
        "product_id": None,
        "expires_at": None,
        "grace_period_expires_at": None,
        "trial_expires_at": None,
    }
    resp = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=bob.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(revoked_snapshot),
    )
    assert resp.status_code == 200, resp.content
    bob.refresh_from_db()
    bob_feed.refresh_from_db()
    assert bob.trial_expires_at is None
    assert bob_feed.effective_tier == FeedSource.EffectiveTier.FREE
    assert bob_feed.poll_interval_minutes == 360

    # Subsequent poll_feed_source() and GET /v1/internal/feeds/due MUST stay Free (never re-promote!).
    bob_feed.next_poll_at = now - timedelta(minutes=5)
    bob_feed.save(update_fields=["next_poll_at"])
    due_resp = client.get(
        "/v1/internal/feeds/due",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
    )
    assert due_resp.status_code == 200
    due_by_id = {row["id"]: row for row in due_resp.json()["feeds"]}
    assert due_by_id[str(bob_feed.id)]["effective_tier"] == "free"

    poll_feed_source(bob_feed, fetcher=lambda *_: FetchedFeedResponse(status_code=304), now=now)
    bob_feed.refresh_from_db()
    assert bob_feed.effective_tier == FeedSource.EffectiveTier.FREE
    assert bob_feed.poll_interval_minutes == 360

    # 2. Legacy gateway omitting `"trial_expires_at"` preserves webhook-projected trial_expires_at.
    alice = users["alice"]
    webhook_trial_end = now + timedelta(days=10)
    alice.trial_expires_at = webhook_trial_end
    alice.save(update_fields=["trial_expires_at"])
    legacy_snapshot = {
        "tier": "free",
        "status": "expired",
        "product_id": None,
        "expires_at": None,
        "grace_period_expires_at": None,
    }
    resp_legacy = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=alice.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(legacy_snapshot),
    )
    assert resp_legacy.status_code == 200, resp_legacy.content
    alice.refresh_from_db()
    assert alice.trial_expires_at == webhook_trial_end

    # 3. Transient UserProfile.save error during trial projection is isolated: endpoint still returns 200
    #    and cadence reconciliation still executes!
    bob.trial_expires_at = now + timedelta(days=5)
    bob.save(update_fields=["trial_expires_at"])
    bob_feed.effective_tier = FeedSource.EffectiveTier.PRO
    bob_feed.poll_interval_minutes = 60
    bob_feed.save(update_fields=["effective_tier", "poll_interval_minutes"])

    def failing_user_save(self, *args, **kwargs):
        raise OperationalError("simulated UserProfile row lock timeout")

    monkeypatch.setattr(UserProfile, "save", failing_user_save)
    resp_isolated = client.post(
        "/v1/sync/entitlements/sync",
        HTTP_X_WORKER_SECRET=settings.WORKER_SHARED_SECRET,
        HTTP_X_READERPOD_API_USER_ID=bob.clerk_user_id,
        HTTP_X_READERPOD_MEMBERSHIP=json.dumps(revoked_snapshot),
    )
    assert resp_isolated.status_code == 200, resp_isolated.content
    bob_feed.refresh_from_db()
    assert bob_feed.effective_tier == FeedSource.EffectiveTier.FREE
    assert bob_feed.poll_interval_minutes == 360


@pytest.mark.django_db
def test_spec011_warm_backfill_concurrent_conflict_emits_no_phantom_changelog_or_import_job(
    monkeypatch, users
):
    """Blind-review Nit 3: concurrent LibraryItem insert race during warm backfill emits neither
    phantom SyncChangeLog nor orphan ImportJob for skipped conflict rows.
    """
    from apps.extraction.models import ImportJob
    from apps.ingestion.service import subscribe_user_to_feed
    from apps.sync.models import SyncChangeLog

    now = datetime(2026, 12, 22, 21, 0, tzinfo=UTC)
    alice = users["alice"]
    bob = users["bob"]

    # Seed a warm feed with 2 entries via Alice.
    subscribe_user_to_feed(
        alice,
        "https://paulgraham.com/rss.xml",
        fetcher=lambda *_: FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML, etag='"warm-c"'),
        now=now,
    )

    real_bulk_create = LibraryItem.objects.bulk_create
    race_injected = {"done": False}

    def racing_bulk_create(objs, *args, **kwargs):
        if not race_injected["done"] and objs:
            race_injected["done"] = True
            first = objs[0]
            LibraryItem.objects.create(
                user_id=first.user_id,
                article_id=first.article_id,
                state=LibraryItem.State.INBOX,
                saved_via=LibraryItem.SavedVia.RSS,
                import_status=LibraryItem.ImportStatus.QUEUED,
            )
        return real_bulk_create(objs, *args, **kwargs)

    monkeypatch.setattr(LibraryItem.objects, "bulk_create", racing_bulk_create)

    subscribe_user_to_feed(
        bob,
        "https://paulgraham.com/rss.xml",
        fetcher=lambda *_: (_ for _ in ()).throw(AssertionError("Warm join must not fetch")),
        now=now + timedelta(minutes=5),
    )

    bob_item_ids = set(LibraryItem.objects.filter(user=bob).values_list("id", flat=True))
    assert len(bob_item_ids) == 2

    bob_logs = list(SyncChangeLog.objects.filter(user=bob))
    assert len(bob_logs) == 1
    assert bob_logs[0].entity_id in bob_item_ids, "Phantom SyncChangeLog emitted during warm backfill!"

    bob_jobs = list(ImportJob.objects.filter(user=bob))
    assert len(bob_jobs) == 1, "Orphan ImportJob emitted for skipped conflict row during warm backfill!"


def _seed_user_feed_subscriptions(
    user: UserProfile,
    count: int,
    *,
    prefix: str = "cap",
    error_count: int = 0,
    paused_count: int = 0,
) -> list[FeedSubscription]:
    """Bulk-seed FeedSource + FeedSubscription rows for tier cap tests."""
    sources = [
        FeedSource(
            canonical_feed_url=f"https://{prefix}-{idx}.example.org/rss.xml",
            title=f"{prefix.title()} Feed {idx}",
            last_polled_at=timezone.now(),
        )
        for idx in range(count + paused_count)
    ]
    FeedSource.objects.bulk_create(sources)

    subs: list[FeedSubscription] = []
    for idx, src in enumerate(sources):
        if idx < error_count:
            status = FeedSubscription.Status.ERROR
        elif idx < count:
            status = FeedSubscription.Status.ACTIVE
        else:
            status = FeedSubscription.Status.PAUSED
        subs.append(FeedSubscription(user=user, feed=src, status=status))
    FeedSubscription.objects.bulk_create(subs)
    return subs


@pytest.mark.django_db
def test_rss_subscription_cap_default_limits_and_env_overrides(monkeypatch):
    from apps.ingestion.service import (
        DEFAULT_FEED_SUBSCRIPTION_LIMIT_FREE,
        DEFAULT_FEED_SUBSCRIPTION_LIMIT_PLUS,
        DEFAULT_FEED_SUBSCRIPTION_LIMIT_PRO,
        get_feed_subscription_limit,
    )

    for env_key in (
        "FEED_SUBSCRIPTION_LIMIT_FREE",
        "FEED_SUBSCRIPTION_LIMIT_PLUS",
        "FEED_SUBSCRIPTION_LIMIT_PRO",
    ):
        monkeypatch.delenv(env_key, raising=False)

    assert DEFAULT_FEED_SUBSCRIPTION_LIMIT_FREE == 50
    assert DEFAULT_FEED_SUBSCRIPTION_LIMIT_PLUS == 500
    assert DEFAULT_FEED_SUBSCRIPTION_LIMIT_PRO == 2000
    assert get_feed_subscription_limit("free") == 50
    assert get_feed_subscription_limit("plus") == 500
    assert get_feed_subscription_limit("pro") == 2000
    assert get_feed_subscription_limit("trial") == 2000

    # Runtime env overrides work cleanly and invalid/non-positive values fall back safely.
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_FREE", "7")
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_PLUS", "3")
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_PRO", "11")
    assert get_feed_subscription_limit("free") == 7
    assert get_feed_subscription_limit("plus") == 3
    assert get_feed_subscription_limit("pro") == 11
    assert get_feed_subscription_limit("trial") == 11

    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_FREE", "0")
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_PLUS", "-5")
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_PRO", "not-a-number")
    assert get_feed_subscription_limit("free") == 50
    assert get_feed_subscription_limit("plus") == 500
    assert get_feed_subscription_limit("pro") == 2000


@pytest.mark.django_db
def test_free_user_rss_subscription_cap_50_idempotent_resubscribe_and_unsubscribe(
    auth_client, monkeypatch, users
):
    alice = users["alice"]
    seeded = _seed_user_feed_subscriptions(
        alice,
        50,
        prefix="free-cap",
        error_count=1,
        paused_count=1,
    )
    active_sub = seeded[1]
    error_sub = seeded[0]
    paused_sub = seeded[-1]

    upstream_fetches = 0

    def fake_fetch(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
        nonlocal upstream_fetches
        upstream_fetches += 1
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML)

    monkeypatch.setattr(ingestion_service, "default_feed_fetcher", fake_fetch)

    # GET /v1/feeds/subscriptions exposes additive subscription_limit=50 cleanly.
    list_resp = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert list_resp.status_code == 200
    assert list_resp.json()["subscription_limit"] == 50
    assert len(list_resp.json()["subscriptions"]) == 51  # 49 active + 1 error + 1 paused

    # 51st active subscription fails closed with HTTP 402 and makes 0 upstream fetches.
    blocked = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://brand-new-51st.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert blocked.status_code == 402
    assert blocked.json() == {
        "code": "FEED_SUBSCRIPTION_LIMIT_REACHED",
        "message": "RSS subscription limit reached for free tier (50/50).",
        "tier": "free",
        "current_count": 50,
        "limit": 50,
    }
    assert upstream_fetches == 0
    assert not FeedSource.objects.filter(
        canonical_feed_url="https://brand-new-51st.example.org/rss.xml"
    ).exists()

    # Re-activating a paused subscription while at cap is also blocked with 402.
    paused_blocked = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": paused_sub.feed.canonical_feed_url}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert paused_blocked.status_code == 402
    assert paused_blocked.json()["code"] == "FEED_SUBSCRIPTION_LIMIT_REACHED"
    paused_sub.refresh_from_db()
    assert paused_sub.status == FeedSubscription.Status.PAUSED

    # Re-subscribing to already-active and already-error feeds remains strictly idempotent!
    for existing in (active_sub, error_sub):
        resub = auth_client.post(
            "/v1/feeds/subscriptions",
            data=json.dumps({"feed_url": existing.feed.canonical_feed_url}),
            content_type="application/json",
            **_headers("tok-alice"),
        )
        assert resub.status_code == 201
        assert resub.json()["id"] == str(existing.id)

    # Unsubscribing from 1 active feed frees a slot, allowing the 51st feed to succeed.
    del_resp = auth_client.delete(
        f"/v1/feeds/subscriptions/{active_sub.id}", **_headers("tok-alice")
    )
    assert del_resp.status_code == 204

    allowed = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://brand-new-51st.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert allowed.status_code == 201
    assert allowed.json()["feed_url"] == "https://brand-new-51st.example.org/rss.xml"
    assert upstream_fetches == 1
    assert (
        FeedSubscription.objects.filter(
            user=alice,
            status__in=(FeedSubscription.Status.ACTIVE, FeedSubscription.Status.ERROR),
        ).count()
        == 50
    )

    # Unsubscribing another feed allows reactivating the paused subscription cleanly.
    del_err = auth_client.delete(
        f"/v1/feeds/subscriptions/{error_sub.id}", **_headers("tok-alice")
    )
    assert del_err.status_code == 204
    reactivated = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": paused_sub.feed.canonical_feed_url}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert reactivated.status_code == 201
    assert reactivated.json()["id"] == str(paused_sub.id)
    assert reactivated.json()["status"] == "active"
    paused_sub.refresh_from_db()
    assert paused_sub.status == FeedSubscription.Status.ACTIVE


@pytest.mark.django_db
def test_plus_user_allowed_past_50_and_capped_via_env_and_edge_header(
    auth_client, client, monkeypatch, settings, users
):
    from apps.sync.models import UserEntitlement

    now = timezone.now()
    alice = users["alice"]
    bob = users["bob"]
    UserEntitlement.objects.create(
        user=alice,
        tier="plus",
        status=UserEntitlement.Status.ACTIVE,
        revenuecat_app_user_id="rc_plus_alice",
        expires_at=now + timedelta(days=30),
    )

    monkeypatch.setattr(
        ingestion_service,
        "default_feed_fetcher",
        lambda url, etag="", lm="": FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
    )

    # Default Plus limit is 500; user with 50 feeds can cleanly subscribe to a 51st.
    _seed_user_feed_subscriptions(alice, 50, prefix="plus-past-50")
    list_alice = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert list_alice.status_code == 200
    assert list_alice.json()["subscription_limit"] == 500

    sub_51 = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://plus-51st.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert sub_51.status_code == 201

    # With FEED_SUBSCRIPTION_LIMIT_PLUS=3, Plus user (resolved via verified Edge header too)
    # is allowed up to 3 and blocked on 4th with HTTP 402.
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_PLUS", "3")
    settings.WORKER_SHARED_SECRET = "test-plus-cap-secret"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    plus_headers = {
        "HTTP_X_WORKER_SECRET": settings.WORKER_SHARED_SECRET,
        "HTTP_X_READERPOD_API_USER_ID": bob.clerk_user_id,
        "HTTP_X_READERPOD_MEMBERSHIP": json.dumps(
            {
                "tier": "plus",
                "status": "active",
                "product_id": "app.readerpod.plus.annual",
                "expires_at": (now + timedelta(days=30)).isoformat(),
                "grace_period_expires_at": None,
            }
        ),
    }

    list_bob = client.get("/v1/feeds/subscriptions", **plus_headers)
    assert list_bob.status_code == 200
    assert list_bob.json()["subscription_limit"] == 3

    for idx in range(3):
        resp = client.post(
            "/v1/feeds/subscriptions",
            data=json.dumps({"feed_url": f"https://plus-edge-{idx}.example.org/rss.xml"}),
            content_type="application/json",
            **plus_headers,
        )
        assert resp.status_code == 201

    blocked_4th = client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://plus-edge-3.example.org/rss.xml"}),
        content_type="application/json",
        **plus_headers,
    )
    assert blocked_4th.status_code == 402
    assert blocked_4th.json() == {
        "code": "FEED_SUBSCRIPTION_LIMIT_REACHED",
        "message": "RSS subscription limit reached for plus tier (3/3).",
        "tier": "plus",
        "current_count": 3,
        "limit": 3,
    }


@pytest.mark.django_db
def test_pro_and_active_trial_users_allowed_up_to_2000_and_expired_trial_reverts_to_free(
    auth_client, monkeypatch, users
):
    now = timezone.now()
    pro_user = users["alice"]
    pro_user.pro_entitlement_active = True
    pro_user.save(update_fields=["pro_entitlement_active"])

    trial_user = users["bob"]
    trial_user.pro_entitlement_active = False
    trial_user.trial_expires_at = now + timedelta(days=7)
    trial_user.save(update_fields=["pro_entitlement_active", "trial_expires_at"])

    monkeypatch.setattr(
        ingestion_service,
        "default_feed_fetcher",
        lambda url, etag="", lm="": FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
    )

    # Default limit for both Pro and active Trial is 2,000.
    assert auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice")).json()["subscription_limit"] == 2000
    assert auth_client.get("/v1/feeds/subscriptions", **_headers("tok-bob")).json()["subscription_limit"] == 2000

    # Active Trial user with 50 feeds can subscribe past 50.
    _seed_user_feed_subscriptions(trial_user, 50, prefix="trial-past-50")
    trial_51 = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://trial-51st.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-bob"),
    )
    assert trial_51.status_code == 201

    # Enforced cap via FEED_SUBSCRIPTION_LIMIT_PRO for both Pro and Trial.
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_PRO", "2")
    _seed_user_feed_subscriptions(pro_user, 2, prefix="pro-env-cap")
    pro_blocked = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://pro-3rd.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert pro_blocked.status_code == 402
    assert pro_blocked.json()["code"] == "FEED_SUBSCRIPTION_LIMIT_REACHED"
    assert pro_blocked.json()["tier"] == "pro"
    assert pro_blocked.json()["current_count"] == 2
    assert pro_blocked.json()["limit"] == 2

    trial_blocked = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://trial-52nd.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-bob"),
    )
    assert trial_blocked.status_code == 402
    assert trial_blocked.json()["code"] == "FEED_SUBSCRIPTION_LIMIT_REACHED"
    assert trial_blocked.json()["tier"] == "trial"
    assert trial_blocked.json()["current_count"] == 51
    assert trial_blocked.json()["limit"] == 2

    # Once trial expires, user reverts cleanly to free (50).
    monkeypatch.delenv("FEED_SUBSCRIPTION_LIMIT_PRO", raising=False)
    trial_user.trial_expires_at = now - timedelta(minutes=1)
    trial_user.save(update_fields=["trial_expires_at"])
    expired_list = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-bob"))
    assert expired_list.status_code == 200
    assert expired_list.json()["subscription_limit"] == 50


@pytest.mark.django_db
def test_downgraded_user_keeps_existing_feeds_readable_while_new_additions_blocked(
    auth_client, monkeypatch, users
):
    alice = users["alice"]
    # Previously paid user amassed 55 feeds, then downgraded to Free.
    seeded = _seed_user_feed_subscriptions(alice, 55, prefix="downgraded")
    alice.pro_entitlement_active = False
    alice.trial_expires_at = None
    alice.save(update_fields=["pro_entitlement_active", "trial_expires_at"])

    monkeypatch.setattr(
        ingestion_service,
        "default_feed_fetcher",
        lambda url, etag="", lm="": FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
    )

    # All 55 existing feeds remain readable via GET /v1/feeds/subscriptions.
    list_resp = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert list_resp.status_code == 200
    body = list_resp.json()
    assert len(body["subscriptions"]) == 55
    assert body["subscription_limit"] == 50

    # Re-subscribing to any of the 55 existing feeds remains idempotent (never blocked!).
    resub = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": seeded[0].feed.canonical_feed_url}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert resub.status_code == 201
    assert resub.json()["id"] == str(seeded[0].id)

    # Adding a new 56th feed fails closed with HTTP 402.
    blocked = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://downgraded-new-56th.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert blocked.status_code == 402
    assert blocked.json() == {
        "code": "FEED_SUBSCRIPTION_LIMIT_REACHED",
        "message": "RSS subscription limit reached for free tier (55/50).",
        "tier": "free",
        "current_count": 55,
        "limit": 50,
    }


@pytest.mark.django_db(transaction=True)
def test_concurrent_subscriptions_at_cap_never_exceed_limit(monkeypatch, users):
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connection, connections

    from apps.ingestion.service import FeedSubscriptionLimitExceeded, subscribe_user_to_feed

    if connection.vendor != "postgresql":
        pytest.skip("Concurrent subscription cap locking requires PostgreSQL transactions.")

    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_FREE", "2")
    alice = users["alice"]
    _seed_user_feed_subscriptions(alice, 1, prefix="race-existing")
    gate = Barrier(2, timeout=15)

    def racing_fetch(*_):
        gate.wait()
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML)

    def attempt(url: str) -> str:
        try:
            subscribe_user_to_feed(alice, url, fetcher=racing_fetch)
            return "ok"
        except FeedSubscriptionLimitExceeded:
            return "limit"
        finally:
            connections.close_all()

    urls = [
        "https://race-candidate-a.example.org/rss.xml",
        "https://race-candidate-b.example.org/rss.xml",
    ]
    with ThreadPoolExecutor(max_workers=2) as pool:
        outcomes = sorted(pool.map(attempt, urls))

    assert outcomes == ["limit", "ok"]
    assert FeedSubscription.objects.filter(user=alice).count() == 2


@pytest.mark.django_db
def test_atomic_cap_recheck_blocks_mid_fetch_race_and_edge_header_overrides_stale_pro(
    client, monkeypatch, settings, users
):
    from apps.ingestion.service import FeedSubscriptionLimitExceeded, subscribe_user_to_feed

    now = timezone.now()
    alice = users["alice"]
    monkeypatch.setenv("FEED_SUBSCRIPTION_LIMIT_FREE", "2")
    _seed_user_feed_subscriptions(alice, 1, prefix="toctou-base")

    # Simulate a second request taking the final slot while the first request is fetching upstream.
    def interleaving_fetch(url: str, etag: str = "", last_modified: str = "") -> FetchedFeedResponse:
        other = FeedSource.objects.create(
            canonical_feed_url="https://toctou-winner.example.org/rss.xml",
            title="Winner Feed",
        )
        FeedSubscription.objects.create(
            user=alice, feed=other, status=FeedSubscription.Status.ACTIVE
        )
        return FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML)

    with pytest.raises(FeedSubscriptionLimitExceeded) as exc_info:
        subscribe_user_to_feed(
            alice,
            "https://toctou-loser.example.org/rss.xml",
            fetcher=interleaving_fetch,
            now=now,
        )
    assert exc_info.value.tier == "free"
    assert exc_info.value.current_count == 2
    assert exc_info.value.limit == 2
    assert not FeedSource.objects.filter(
        canonical_feed_url="https://toctou-loser.example.org/rss.xml"
    ).exists()

    # Verified Edge header saying free/expired overrides stale DB pro_entitlement_active=True
    # and stale trial_expires_at, and active verified trial unlocks Pro limit (2000).
    monkeypatch.delenv("FEED_SUBSCRIPTION_LIMIT_FREE", raising=False)
    settings.WORKER_SHARED_SECRET = "test-edge-override-cap"
    settings.REVENUECAT_DJANGO_MEMBERSHIP_ENABLED = True
    bob = users["bob"]
    bob.pro_entitlement_active = True
    bob.trial_expires_at = now + timedelta(days=5)
    bob.save(update_fields=["pro_entitlement_active", "trial_expires_at"])

    revoked_headers = {
        "HTTP_X_WORKER_SECRET": settings.WORKER_SHARED_SECRET,
        "HTTP_X_READERPOD_API_USER_ID": bob.clerk_user_id,
        "HTTP_X_READERPOD_MEMBERSHIP": json.dumps(
            {
                "tier": "free",
                "status": "expired",
                "product_id": None,
                "expires_at": None,
                "grace_period_expires_at": None,
                "trial_expires_at": None,
            }
        ),
    }
    revoked_list = client.get("/v1/feeds/subscriptions", **revoked_headers)
    assert revoked_list.status_code == 200
    assert revoked_list.json()["subscription_limit"] == 50

    verified_trial_headers = {
        "HTTP_X_WORKER_SECRET": settings.WORKER_SHARED_SECRET,
        "HTTP_X_READERPOD_API_USER_ID": bob.clerk_user_id,
        "HTTP_X_READERPOD_MEMBERSHIP": json.dumps(
            {
                "tier": "free",
                "status": "expired",
                "product_id": None,
                "expires_at": None,
                "grace_period_expires_at": None,
                "trial_expires_at": (now + timedelta(days=7)).isoformat(),
            }
        ),
    }
    trial_list = client.get("/v1/feeds/subscriptions", **verified_trial_headers)
    assert trial_list.status_code == 200
    assert trial_list.json()["subscription_limit"] == 2000


@pytest.mark.django_db
def test_stale_pro_flag_does_not_bypass_expired_or_revoked_user_entitlement(
    auth_client, monkeypatch, users
):
    """Blind-review Finding 2: stale UserProfile.pro_entitlement_active=True MUST NOT bypass
    an expired or revoked UserEntitlement row when X-ReaderPod-Membership is absent.
    """
    from apps.sync.models import UserEntitlement

    now = timezone.now()
    alice = users["alice"]
    alice.pro_entitlement_active = True
    alice.trial_expires_at = None
    alice.save(update_fields=["pro_entitlement_active", "trial_expires_at"])

    ent = UserEntitlement.objects.create(
        user=alice,
        tier=UserEntitlement.Tier.PRO,
        status=UserEntitlement.Status.ACTIVE,
        revenuecat_app_user_id="rc_stale_pro_alice",
        expires_at=now - timedelta(minutes=5),  # expired before webhook arrived
    )
    _seed_user_feed_subscriptions(alice, 50, prefix="stale-pro-expired")

    monkeypatch.setattr(
        ingestion_service,
        "default_feed_fetcher",
        lambda url, etag="", lm="": FetchedFeedResponse(status_code=200, body=SAMPLE_RSS_XML),
    )

    # Expired active-status UserEntitlement -> resolves to free (limit 50), 51st blocked 402.
    list_expired = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert list_expired.status_code == 200
    assert list_expired.json()["subscription_limit"] == 50

    blocked_expired = auth_client.post(
        "/v1/feeds/subscriptions",
        data=json.dumps({"feed_url": "https://stale-pro-51st.example.org/rss.xml"}),
        content_type="application/json",
        **_headers("tok-alice"),
    )
    assert blocked_expired.status_code == 402
    assert blocked_expired.json()["code"] == "FEED_SUBSCRIPTION_LIMIT_REACHED"
    assert blocked_expired.json()["tier"] == "free"
    assert blocked_expired.json()["limit"] == 50

    # Revoked UserEntitlement with stale pro_entitlement_active=True also stays free (limit 50).
    ent.status = UserEntitlement.Status.REVOKED
    ent.expires_at = now + timedelta(days=30)
    ent.save(update_fields=["status", "expires_at"])
    list_revoked = auth_client.get("/v1/feeds/subscriptions", **_headers("tok-alice"))
    assert list_revoked.status_code == 200
    assert list_revoked.json()["subscription_limit"] == 50


@pytest.mark.django_db
def test_reactivating_paused_never_polled_feed_schedules_next_poll_at(users):
    """Blind-review Nit: reactivating a paused subscription on a never-polled orphaned feed
    (`last_polled_at=None, next_poll_at=None`) must schedule `next_poll_at=now`.
    """
    from apps.ingestion.service import subscribe_user_to_feed

    now = datetime(2026, 12, 22, 22, 0, tzinfo=UTC)
    alice = users["alice"]
    feed = FeedSource.objects.create(
        canonical_feed_url="rsshub://sspai/never-polled-paused",
        title="Deferred RSSHub Feed",
        route_kind=FeedSource.RouteKind.RSSHUB,
        last_polled_at=None,
        next_poll_at=None,
        consecutive_failures=0,
    )
    paused_sub = FeedSubscription.objects.create(
        user=alice,
        feed=feed,
        status=FeedSubscription.Status.PAUSED,
    )

    reactivated = subscribe_user_to_feed(alice, feed.canonical_feed_url, now=now)
    assert reactivated.id == paused_sub.id
    assert reactivated.status == FeedSubscription.Status.ACTIVE

    feed.refresh_from_db()
    assert feed.next_poll_at == now


@pytest.mark.django_db
def test_unsubscribe_locks_user_profile_before_feed_source_and_subscription(users):
    """Blind-review Finding 1: verify unsubscribe_user_from_feed strictly obeys
    UserProfile -> FeedSource -> FeedSubscription lock order and reconciles orphaned feed.
    """
    from django.db import connection
    from django.test.utils import CaptureQueriesContext

    from apps.ingestion.service import unsubscribe_user_from_feed

    now = datetime(2026, 12, 22, 22, 5, tzinfo=UTC)
    alice = users["alice"]
    feed = FeedSource.objects.create(
        canonical_feed_url="https://lock-order.example.org/rss.xml",
        title="Lock Order Feed",
        next_poll_at=now + timedelta(hours=1),
    )
    sub = FeedSubscription.objects.create(
        user=alice,
        feed=feed,
        status=FeedSubscription.Status.PAUSED,
    )

    with CaptureQueriesContext(connection) as ctx:
        deleted = unsubscribe_user_from_feed(alice, sub.id, now=now)
    assert deleted is True

    sqls = [q["sql"] for q in ctx.captured_queries]
    user_idx = next(i for i, s in enumerate(sqls) if '"accounts_user"' in s)
    source_idx = next(i for i, s in enumerate(sqls) if '"ingestion_feed_source"' in s)
    delete_idx = next(
        i for i, s in enumerate(sqls) if s.lstrip().upper().startswith("DELETE FROM")
    )
    assert user_idx < source_idx < delete_idx, (
        f"Expected UserProfile ({user_idx}) -> FeedSource ({source_idx}) -> DELETE ({delete_idx})"
    )
    feed.refresh_from_db()
    assert feed.next_poll_at is None

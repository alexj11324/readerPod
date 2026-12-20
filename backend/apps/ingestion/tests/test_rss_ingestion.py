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
    assert calls == [("", ""), (etag, modified)]  # Known sources join the next shared refresh.
    feed.refresh_from_db()
    result = poll_feed_source(feed, create_import_jobs=True)
    assert result.entries_created == 2
    assert {job["user_id"] for job in result.new_import_jobs} == {str(u.pk) for u in users.values()}
    assert calls[-1] == ("", "")
    saved = LibraryItem.objects.filter(user=users[second])
    assert saved.count() == 2
    assert all(item.state == LibraryItem.State.INBOX and not item.tags for item in saved)
    assert set(saved.values_list("article_id", flat=True)) == set(
        LibraryItem.objects.filter(user=users[first]).values_list("article_id", flat=True)
    )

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
    assert source.etag == ("" if len(set(owners)) > 1 else '"v1"')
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
    assert feed.next_poll_at == t0 + timedelta(minutes=60)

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

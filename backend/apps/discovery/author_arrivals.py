"""Worker-only RSS directory and append-only public bibliography receipts."""

from __future__ import annotations

import operator
import re
from collections import defaultdict
from datetime import datetime, timedelta
from functools import reduce
from urllib.parse import unquote, urlsplit
from uuid import UUID

from django.db import IntegrityError, transaction
from django.db.models import Q
from django.utils import timezone
from ninja import Schema
from ninja.errors import HttpError
from pydantic import ConfigDict, Field

from apps.discovery import metadata_policy
from apps.discovery.models import (
    AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
    AuthorIdentity,
    AuthorProfile,
    DiscoverySource,
    PublisherProfile,
)
from apps.discovery.public_metadata import feed_identity_key, public_host, publisher_domain
from apps.discovery.registry import (
    SUBSTACK_RSS_LAYER,
    _author_bibliography_source_key,
    is_substack_host,
    normalize_author_name,
    normalize_domain,
    substack_archive_domains,
    substack_identity_domains,
    upsert_author_articles,
)
from apps.extraction.security import (
    detect_source_type,
    get_extraction_blocklist_domains,
)
from apps.library.models import CanonicalArticle

_MAX_DIRECTORY_ROWS = 25_000
_RESTRICTED_PATH_PARTS = frozenset(
    {
        ".",
        "..",
        "account",
        "admin",
        "api",
        "archive",
        "login",
        "preview",
        "private",
        "sign-in",
        "signin",
        "subscribe",
        "unlock",
    }
)


class AuthorFeed(Schema):
    author_id: UUID
    source_id: UUID
    feed_url: str
    source_domain: str
    author_name: str
    is_substack: bool
    requires_byline: bool


class AuthorFeedDirectory(Schema):
    feeds: list[AuthorFeed]


class AuthorArrival(Schema):
    model_config = ConfigDict(extra="forbid")

    canonical_url: str = Field(max_length=2048)
    title: str = Field(max_length=500)
    summary: str = Field(default="", max_length=420)
    author_name: str = Field(default="", max_length=255)
    published_at: str = Field(max_length=48)


class AuthorArrivalBatch(Schema):
    model_config = ConfigDict(extra="forbid")

    author_id: UUID
    source_id: UUID
    feed_url: str = Field(max_length=2048)
    items: list[AuthorArrival] = Field(min_length=1, max_length=10)
    is_substack: bool = Field(default=False, strict=True)


class AuthorArrivalResult(Schema):
    accepted: int
    skipped: int


def _bounded(query, *, use_cursor: bool = True):
    # Truncating the directory could silently discard a second owner's claim.
    # Avoid server-side cursors on scoped lookups (hundreds of author-arrival
    # receipts/run would otherwise add thousands of FETCH FORWARD round-trips).
    bounded = query[: _MAX_DIRECTORY_ROWS + 1]
    rows = bounded.iterator(chunk_size=2000) if use_cursor else list(bounded)
    for index, row in enumerate(rows):
        if index == _MAX_DIRECTORY_ROWS:
            raise HttpError(503, "Author feed directory capacity exceeded.")
        yield row


def _public_path_host(url: str) -> str:
    host = public_host(url.removesuffix("/"))
    if not host or host.endswith((".localhost", ".lan", ".home.arpa")):
        return ""
    if detect_source_type(url) != CanonicalArticle.SourceType.WEB:
        return ""
    path = urlsplit(url).path
    decoded = unquote(path)
    if (
        not path.strip("/")
        or "//" in path
        or decoded.count("/") != path.count("/")
        or any(ch in decoded for ch in ("%", "?", "#", "\\"))
        or any(ord(ch) < 32 for ch in decoded)
        or not _RESTRICTED_PATH_PARTS.isdisjoint(decoded.lower().split("/"))
    ):
        return ""
    return host


def _site_scope(domain: str, field: str) -> Q:
    # Include competing claims, including records with a mismatched stored domain.
    return (
        Q(**{field + "__iexact": domain})
        | Q(**{field + "__iexact": "www." + domain})
        | Q(feed_url__iregex=rf"^https?://(?:www\.)?{re.escape(domain)}(?::\d+)?/")
    )


def author_feed_directory(target: AuthorArrivalBatch | None = None) -> AuthorFeedDirectory:
    """Project existing channels only, with a fixed number of registry queries.

    Receipt revalidation uses exactly the same rules scoped to the target site.
    """
    profiles = AuthorProfile.objects.only(
        "id",
        "display_name",
        "primary_domain",
        "personal_website",
        "feed_url",
        "identity_conflict",
        "next_archive_urls",
    )
    identities = AuthorIdentity.objects.all()
    publishers = PublisherProfile.objects.filter(is_multi_author=True)
    sources = DiscoverySource.objects.only(
        "id",
        "feed_url",
        "site_domain",
        "is_active",
        "is_withdrawn",
        "discovery_method",
        "source_kind",
        "source_category",
    )
    use_cursor = target is None
    withdrawn_scope = None
    if target:
        host = _public_path_host(target.feed_url)
        if not host:
            return AuthorFeedDirectory(feeds=[])
        labels = host.split(".")
        suffixes = [".".join(labels[i:]) for i in range(len(labels))]
        withdrawn_scope = reduce(
            operator.or_,
            (_site_scope(suffix, "site_domain") for suffix in suffixes),
        )
        profiles = profiles.filter(_site_scope(host, "primary_domain") | Q(pk=target.author_id))
        identities = identities.filter(_site_scope(host, "domain"))
        publishers = publishers.filter(Q(domain__iexact=host) | Q(domain__iexact="www." + host))

    claims: dict[str, set[UUID]] = defaultdict(set)
    owners: dict[str, set[UUID]] = defaultdict(set)
    entrances: dict[str, UUID] = {}
    rolling: set[str] = set()
    shared: set[str] = set()

    def remember(author_id: UUID, domain: str, url: str, platform: str) -> None:
        host = publisher_domain(domain)
        if host:
            owners[host].add(author_id)
        if platform == "medium":
            shared.add(host)
        if not url:
            return
        key = feed_identity_key(url)
        if key:
            claims[key].add(author_id)
        if host and platform in {"web", "medium", "substack"} and _public_path_host(url) == host:
            entrances[url] = author_id

    authors = {}
    for author in _bounded(profiles, use_cursor=use_cursor):
        authors[author.pk] = author
        remember(author.pk, author.primary_domain, author.feed_url, "web")
        if isinstance(author.next_archive_urls, list):
            rolling.update(
                substack_archive_domains(
                    url for url in author.next_archive_urls if isinstance(url, str)
                )
            )
    for author_id, domain, url, platform in _bounded(
        identities.values_list("author_id", "domain", "feed_url", "platform"),
        use_cursor=use_cursor,
    ):
        remember(author_id, domain, url, platform)
        if platform == "substack":
            rolling.update(substack_identity_domains([(domain, url)]))

    if not entrances:
        return AuthorFeedDirectory(feeds=[])
    shared.update(
        normalize_domain(d)
        for d in _bounded(publishers.values_list("domain", flat=True), use_cursor=use_cursor)
    )
    shared.update(host for host, ids in owners.items() if len(ids) > 1)
    keys = {url: _author_bibliography_source_key(url) for url in entrances}
    if target:
        assert withdrawn_scope is not None
        sources = sources.filter(
            Q(feed_url__in=keys.values())
            | _site_scope(host, "site_domain")
            | (Q(is_withdrawn=True) & withdrawn_scope)
        )
    else:
        sources = sources.filter(
            Q(feed_url__in=keys.values())
            | Q(feed_url__istartswith="http")
            | Q(is_withdrawn=True)
            | Q(source_category=DiscoverySource.SourceCategory.SUBSTACK)
            | Q(source_kind=DiscoverySource.SourceKind.SUBSTACK_CURATED)
        )
    polled: set[str] = set()
    withdrawn: set[str] = set()
    active: dict[str, DiscoverySource] = {}
    for source in _bounded(sources, use_cursor=use_cursor):
        host = publisher_domain(source.site_domain)
        key = feed_identity_key(source.feed_url)
        if key:
            polled.add(key)
            if source.is_withdrawn and host:
                withdrawn.add(host)
        if (
            source.source_category == DiscoverySource.SourceCategory.SUBSTACK
            or source.source_kind == DiscoverySource.SourceKind.SUBSTACK_CURATED
        ):
            rolling.add(host)
        if source.source_category in {
            DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
            DiscoverySource.SourceCategory.MEDIUM,
        }:
            shared.add(host)
        if (
            source.discovery_method == AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD
            and source.is_active
            and not source.is_withdrawn
            and source.source_category
            not in {
                DiscoverySource.SourceCategory.X_ARTICLES,
                DiscoverySource.SourceCategory.PODCAST_EPISODES,
            }
            and source.source_kind
            in {
                DiscoverySource.SourceKind.RSS,
                DiscoverySource.SourceKind.MEDIUM_CURATED,
                DiscoverySource.SourceKind.SUBSTACK_CURATED,
            }
        ):
            active[source.feed_url] = source

    excluded = metadata_policy.DISCOVER_OWNER_PAYWALL_DOMAINS | get_extraction_blocklist_domains(withdrawn)
    feeds = []
    for url in sorted(entrances):
        key = feed_identity_key(url)
        host = normalize_domain(url)
        labels = host.split(".")
        author = authors.get(entrances[url])
        source = active.get(keys[url])
        if (
            not author
            or author.identity_conflict
            or not author.display_name.strip()
            or len(claims[key]) != 1
            or key in polled
            or not source
            or publisher_domain(source.site_domain) != host
            or any(".".join(labels[i:]) in excluded for i in range(len(labels)))
        ):
            continue
        is_substack = is_substack_host(host) or host in rolling
        if is_substack and urlsplit(url).path.rstrip("/") != "/feed":
            continue
        personal = host in {
            publisher_domain(author.primary_domain),
            normalize_domain(author.personal_website),
        }
        feeds.append(
            AuthorFeed(
                author_id=author.pk,
                source_id=source.pk,
                feed_url=url,
                source_domain=host,
                author_name=author.display_name.strip(),
                is_substack=is_substack,
                requires_byline=(
                    is_substack
                    or host in shared
                    or not personal
                    or host == "medium.com"
                    or host.endswith(".medium.com")
                ),
            )
        )
        polled.add(key)
    return AuthorFeedDirectory(feeds=feeds)


def _metadata(item: AuthorArrival, feed: AuthorFeed, now: datetime) -> dict | None:
    byline = normalize_author_name(item.author_name)
    if (byline or feed.requires_byline) and byline != normalize_author_name(feed.author_name):
        return None
    try:
        published = datetime.fromisoformat(item.published_at)
    except ValueError:
        return None
    if timezone.is_naive(published) or not now - timedelta(days=7) <= published <= now:
        return None
    url = item.canonical_url
    if (
        not item.title.strip()
        or "\x00" in item.title + item.summary
        or _public_path_host(url) != feed.source_domain
        or feed_identity_key(url) == feed_identity_key(feed.feed_url)
        or (feed.is_substack and not re.fullmatch(r"/p/[^/]+/?", urlsplit(url).path))
    ):
        return None
    return {
        "canonical_url": url,
        "title": item.title.strip(),
        "summary": item.summary.strip(),
        "published_at": published,
        "source_name": feed.source_domain,
        "evidence_url": feed.feed_url,
        "content_kind": "newsletter" if feed.is_substack else "article",
    }


@transaction.atomic
def append_author_arrivals(batch: AuthorArrivalBatch) -> AuthorArrivalResult | None:
    # Serialize duplicate receipts, registry refreshes and source withdrawals.
    if not _public_path_host(batch.feed_url):
        return None
    author = (
        AuthorProfile.objects.select_for_update()
        .only("display_name", "primary_domain", "feed_url", "article_count")
        .filter(pk=batch.author_id)
        .first()
    )
    if not author:
        return None
    list(
        _bounded(
            AuthorIdentity.objects.select_for_update()
            .filter(author=author)
            .order_by("pk")
            .values_list("id", flat=True),
            use_cursor=False,
        )
    )
    if (
        not DiscoverySource.objects.select_for_update()
        .filter(
            pk=batch.source_id,
            feed_url=_author_bibliography_source_key(batch.feed_url),
            discovery_method=AUTHOR_BIBLIOGRAPHY_DISCOVERY_METHOD,
            is_active=True,
            is_withdrawn=False,
        )
        .exists()
    ):
        return None
    feed = next(
        (
            row
            for row in author_feed_directory(batch).feeds
            if row.author_id == author.pk
            and row.source_id == batch.source_id
            and row.feed_url == batch.feed_url
        ),
        None,
    )
    if not feed:
        return None
    # A positive channel signal can only tighten the trusted directory.
    if batch.is_substack:
        if urlsplit(feed.feed_url).path.rstrip("/") != "/feed":
            return None
        feed = feed.model_copy(update={"is_substack": True, "requires_byline": True})
    now = timezone.now()
    entries = [row for item in batch.items if (row := _metadata(item, feed, now))]
    accepted = 0
    if entries:
        # Another feed can insert this public link concurrently. The registry's
        # atomic savepoint rolls back the entire attempt before the recheck.
        for attempt in range(2):
            try:
                accepted = len(
                    upsert_author_articles(
                        author,
                        entries,
                        acquisition_layer=SUBSTACK_RSS_LAYER if feed.is_substack else "native_rss",
                        append_only=True,
                    )
                )
                break
            except IntegrityError as exc:
                if attempt or getattr(exc.__cause__, "sqlstate", "") != "23505":
                    raise
    return AuthorArrivalResult(accepted=accepted, skipped=len(batch.items) - accepted)

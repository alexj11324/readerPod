"""Separate the publication supplying a snapshot from the writer it can prove."""

from __future__ import annotations

import re
from typing import TYPE_CHECKING
from urllib.parse import unquote, urlsplit

from django.db.models import Q

from apps.discovery.models import AuthorArticle, AuthorIdentity, AuthorProfile, PublisherProfile
from apps.discovery.registry import (
    AuthorIdentityConflict,
    hash_identity_url,
    is_substack_host,
    normalize_author_name,
    normalize_domain,
)
from apps.extraction.security import assert_safe_public_url, canonicalize_url

if TYPE_CHECKING:
    from apps.discovery.author_api import AuthorArticleUpsertSchema, AuthorUpsertRequestSchema

_PUBLICATION_PATHS = {"", "feed", "feed.xml", "rss", "rss.xml", "atom", "atom.xml", "index.xml"}


def _publication_domain(url: str | None) -> str:
    host = normalize_domain(url)
    if not host or not url:
        return ""
    path = urlsplit(url.strip()).path.strip("/").lower()
    return host if path in _PUBLICATION_PATHS else ""


def _shared_publications(payload: AuthorUpsertRequestSchema, domain: str) -> set[str]:
    """Include legacy roots already claimed by a different person, even on a nominal personal site."""
    roots = {
        _publication_domain(url)
        for url in (
            payload.profile_url,
            payload.personal_website,
            *payload.same_as,
            *(row.source_url for row in payload.source_feeds),
        )
    }
    roots.discard("")
    declares_root = domain in roots
    for feed in [payload.feed_url, *(row.feed_url for row in payload.source_feeds)]:
        if feed_domain := _publication_domain(feed):
            roots.add(feed_domain)
    if not roots:
        return set()

    sites = roots | {"www." + host for host in roots}
    other_profiles = AuthorProfile.objects.filter(primary_domain__in=sites).exclude(
        pk=payload.author_id
    )
    other_identities = AuthorIdentity.objects.filter(domain__in=sites).exclude(
        author_id=payload.author_id
    )
    publications = PublisherProfile.objects.filter(domain__in=sites, is_multi_author=True)
    shared = {
        normalize_domain(host)
        for host in other_profiles.values_list("primary_domain", flat=True).union(
            other_identities.values_list("domain", flat=True),
            publications.values_list("domain", flat=True),
        )
    }
    if domain in roots and (
        payload.is_multi_author
        or payload.is_personal_site is False
        or (
            declares_root
            and (
                payload.is_personal_site is not True
                or is_substack_host(domain)
                or (payload.platform or "").lower() == "substack"
            )
        )
    ):
        shared.add(domain)
    return shared


def _named_column(url: str | None, domain: str, name: str) -> bool:
    """Accept unsigned entries from the named writer’s own column, including later pages."""
    if not url or not domain or normalize_domain(url) != domain:
        return False
    try:
        path = urlsplit(url).path
    except ValueError:
        return False
    match = re.search(
        r"/(?:authors?|contributors?|writers?|people|profiles?|by|staff|team|columnists?)/([^/]+)(?:/|$)",
        path,
        re.I,
    )
    if not match:
        return False
    slug = unquote(match[1]).replace("-", " ").replace("_", " ")
    return bool(name) and normalize_author_name(slug) == name


def _verified_works(
    payload: AuthorUpsertRequestSchema,
    domain: str,
    shared: set[str],
    known: AuthorProfile | None,
    aliases: list[str],
    profile: str | None,
) -> list[AuthorArticleUpsertSchema]:
    """Validate identity once and admit each independently evidenced work in input order."""
    name = normalize_author_name(payload.display_name)
    personal_sources = set()
    sources = [*aliases, *(feed.source_url for feed in payload.source_feeds)]
    if shared and known and sources:
        personal_sources = set(
            AuthorIdentity.objects.filter(
                author=known,
                profile_url_hash__in=[
                    hash_identity_url(url) for url in sources if not _publication_domain(url)
                ],
            )
            .exclude(profile_url_hash="")
            .values_list("profile_url_hash", flat=True)
        )
    if profile and domain in shared:
        # A dedicated author page can substantiate its own evidence,
        # never an unsigned item attributed only to the site-wide feed.
        if normalize_domain(profile) != domain or _publication_domain(profile):
            raise AuthorIdentityConflict
        try:
            personal_sources.add(hash_identity_url(assert_safe_public_url(profile)))
        except ValueError as exc:
            raise AuthorIdentityConflict from exc
    hosts = shared | {"www." + host for host in shared}
    namesake = bool(hosts) and (
        AuthorProfile.objects.filter(
            Q(primary_domain__in=hosts) | Q(identities__domain__in=hosts),
            normalized_name=name,
        )
        .exclude(pk=payload.author_id)
        .exists()
    )
    if domain in shared and not personal_sources and (not payload.articles or namesake):
        raise AuthorIdentityConflict

    accepted: set[int] = set()
    pending: dict[int, str] = {}
    for index, work in enumerate(payload.articles):
        # A contrary explicit credit outweighs both a feed default and a previously seen URL.
        bylines = {normalize_author_name(value) for value in work.byline_authors or []} - {""}
        if bylines and name not in bylines:
            continue
        if not bylines and work.author_name and normalize_author_name(work.author_name) != name:
            continue
        on_shared_site = domain in shared or (
            shared and (
                normalize_domain(work.url) in shared
                or _publication_domain(work.evidence_url) in shared
            )
        )
        if not on_shared_site or (bylines and not namesake):
            accepted.add(index)
        elif personal_sources and hash_identity_url(work.evidence_url) in personal_sources:
            accepted.add(index)
        elif not namesake and _named_column(work.evidence_url, domain, name):
            accepted.add(index)
        elif known:
            # A feed-wide author_name does not prove a new credit. Check existing
            # links in one query so a mixed batch cannot trigger per-work lookups.
            try:
                pending[index] = canonicalize_url(assert_safe_public_url(work.url))[1]
            except ValueError:
                continue

    if pending:
        prior = set(
            AuthorArticle.objects.filter(author=known, url_hash__in=set(pending.values()))
            .values_list("url_hash", flat=True)
        )
        accepted.update(i for i, key in pending.items() if key in prior)

    if payload.articles and not accepted:
        raise AuthorIdentityConflict
    return [work for i, work in enumerate(payload.articles) if i in accepted]


def screen_author_snapshot(payload: AuthorUpsertRequestSchema) -> AuthorUpsertRequestSchema:
    """Check the incoming owner before profile resolution, same-as merging or stale-row cleanup."""
    domain = normalize_domain(payload.domain or payload.personal_website or payload.profile_url)
    known = None
    if payload.author_id:
        known = (
            AuthorProfile.objects.select_for_update()
            .only("normalized_name")
            .filter(pk=payload.author_id)
            .first()
        )
        if known and known.normalized_name != normalize_author_name(payload.display_name):
            raise AuthorIdentityConflict

    shared = _shared_publications(payload, domain)

    def shared_url(url: str | None) -> bool:
        return _publication_domain(url) in shared

    profile = None if shared_url(payload.profile_url) else payload.profile_url
    aliases = [url for url in payload.same_as if not shared_url(url)]
    articles = _verified_works(payload, domain, shared, known, aliases, profile)
    updates = {}
    if payload.bibliography_incomplete or len(articles) != len(payload.articles):
        updates = {
            "articles": articles,
            "enrichment_status": "partial",
            "bibliography_incomplete": True,
        }
    if not shared:
        return payload.model_copy(update=updates) if updates else payload

    return payload.model_copy(
        update={
            **updates,
            "domain": domain,
            "is_personal_site": False if domain in shared else payload.is_personal_site,
            "profile_url": profile,
            "profile_slug": payload.profile_slug if profile else "",
            "personal_website": None
            if shared_url(payload.personal_website)
            else payload.personal_website,
            "same_as": aliases,
            "source_feeds": [row for row in payload.source_feeds if not shared_url(row.source_url)],
        }
    )

"""Separate the publication supplying a snapshot from the writer it can prove."""

from __future__ import annotations

from typing import TYPE_CHECKING
from urllib.parse import urlsplit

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
    from apps.discovery.author_api import AuthorUpsertRequestSchema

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


def _verify_works(
    payload: AuthorUpsertRequestSchema,
    domain: str,
    shared: set[str],
    known: AuthorProfile | None,
    aliases: list[str],
    profile: str | None,
) -> None:
    """Account for shared works, including those on secondary publications."""
    works = payload.articles
    if domain not in shared:
        works = [
            work
            for work in works
            if normalize_domain(work.url) in shared
            or _publication_domain(work.evidence_url) in shared
        ]
        if not works:
            return
    name = normalize_author_name(payload.display_name)
    personal_sources = set()
    sources = [*aliases, *(feed.source_url for feed in payload.source_feeds)]
    if known and sources:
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
    if not personal_sources and (
        not works
        or AuthorProfile.objects.filter(
            Q(primary_domain__in=hosts) | Q(identities__domain__in=hosts),
            normalized_name=name,
        )
        .exclude(pk=payload.author_id)
        .exists()
    ):
        raise AuthorIdentityConflict

    unsigned = set()
    for work in works:
        # author_name can be a feed-wide fallback. Only explicit bylines
        # independently identify a new work on a shared publication.
        bylines = {normalize_author_name(value) for value in work.byline_authors or []} - {""}
        if bylines:
            if name not in bylines:
                raise AuthorIdentityConflict
            continue
        if work.author_name and normalize_author_name(work.author_name) != name:
            raise AuthorIdentityConflict
        if personal_sources and hash_identity_url(work.evidence_url) in personal_sources:
            continue
        if not known:
            raise AuthorIdentityConflict
        try:
            unsigned.add(canonicalize_url(assert_safe_public_url(work.url))[1])
        except ValueError as exc:
            raise AuthorIdentityConflict from exc
    if unsigned and AuthorArticle.objects.filter(
        author=known, url_hash__in=unsigned
    ).count() != len(unsigned):
        raise AuthorIdentityConflict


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
    if not shared:
        return payload

    def shared_url(url: str | None) -> bool:
        return _publication_domain(url) in shared

    profile = None if shared_url(payload.profile_url) else payload.profile_url
    aliases = [url for url in payload.same_as if not shared_url(url)]
    _verify_works(payload, domain, shared, known, aliases, profile)

    return payload.model_copy(
        update={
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

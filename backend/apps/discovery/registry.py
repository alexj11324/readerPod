"""Author & Publisher Registry entity resolution and disambiguation helpers."""

from __future__ import annotations

import re
import unicodedata
from collections.abc import Iterable
from dataclasses import dataclass
from datetime import datetime
from urllib.parse import urlsplit, urlunsplit
from uuid import UUID

from django.db import transaction

from apps.discovery.models import AuthorProfile, PublisherProfile

_WHITESPACE_RE = re.compile(r"\s+")


def normalize_author_name(name: str) -> str:
    """Normalize an author display name for deterministic matching."""
    normalized = unicodedata.normalize("NFKC", name or "").strip().lower()
    return _WHITESPACE_RE.sub(" ", normalized)


def normalize_domain(domain_or_url: str | None) -> str:
    """Extract and normalize a lowercase host without scheme, port, path, or leading www."""
    raw = (domain_or_url or "").strip()
    if not raw:
        return ""
    candidate = raw if "://" in raw else f"https://{raw}"
    parsed = urlsplit(candidate)
    host = (parsed.hostname or "").strip().lower().rstrip(".")
    if host.startswith("www."):
        host = host[4:]
    return host


def normalize_identity_url(url: str | None) -> str:
    """Canonicalize a same_as identity URL for reliable overlap detection."""
    raw = (url or "").strip()
    if not raw:
        return ""
    parsed = urlsplit(raw)
    if not parsed.scheme or not parsed.netloc:
        return raw.rstrip("/")
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if host.startswith("www."):
        host = host[4:]
    port = parsed.port
    default_port = (scheme == "http" and port == 80) or (scheme == "https" and port == 443)
    netloc = host if (port is None or default_port) else f"{host}:{port}"
    path = parsed.path.rstrip("/")
    return urlunsplit((scheme, netloc, path, parsed.query, ""))


def _dedupe_urls(urls: Iterable[str] | None) -> list[str]:
    result: list[str] = []
    seen: set[str] = set()
    for raw in urls or ():
        norm = normalize_identity_url(raw)
        if norm and norm not in seen:
            seen.add(norm)
            result.append(norm)
    return result


def _merge_url_lists(existing: list[str] | None, incoming: list[str]) -> list[str]:
    return _dedupe_urls([*(existing or []), *incoming])


def _merge_social_handles(
    existing: dict[str, str] | None, incoming: dict[str, str] | None
) -> dict[str, str]:
    merged: dict[str, str] = {}
    for source in (existing or {}, incoming or {}):
        for key, value in source.items():
            clean_key = str(key).strip().lower()
            clean_val = str(value).strip()
            if clean_key and clean_val:
                merged[clean_key] = clean_val
    return merged


@dataclass(frozen=True)
class AuthorResolutionResult:
    """Outcome of resolving or upserting an AuthorProfile."""

    author: AuthorProfile
    created: bool
    matched_by: str
    identity_conflict: bool = False
    conflicting_author_ids: tuple[UUID, ...] = ()


def _find_by_same_as_urls(normalized_same_as: list[str]) -> AuthorProfile | None:
    if not normalized_same_as:
        return None
    target_set = set(normalized_same_as)
    # Portable across PostgreSQL and SQLite test backends
    for candidate in AuthorProfile.objects.exclude(same_as_urls=[]).order_by("created_at"):
        existing_set = {normalize_identity_url(u) for u in (candidate.same_as_urls or []) if u}
        if target_set & existing_set:
            return candidate
    return None


def _apply_author_updates(
    author: AuthorProfile,
    *,
    display_name: str,
    primary_domain: str,
    personal_website: str,
    same_as_urls: list[str],
    social_handles: dict[str, str] | None,
    bio: str,
    avatar_source_url: str,
    avatar_r2_key: str,
    avatar_source: str,
    avatar_license: str,
    avatar_attribution: str,
    avatar_cache_allowed: bool | None,
    feed_url: str,
    verified_at: datetime | None,
    mark_conflict: bool | None = None,
) -> AuthorProfile:
    changed = False

    if display_name and not author.display_name:
        author.display_name = display_name
        changed = True
    if primary_domain and not author.primary_domain:
        author.primary_domain = primary_domain
        changed = True
    if personal_website and not author.personal_website:
        author.personal_website = personal_website
        changed = True
    if bio and not author.bio:
        author.bio = bio
        changed = True

    merged_same_as = _merge_url_lists(author.same_as_urls, same_as_urls)
    if merged_same_as != (author.same_as_urls or []):
        author.same_as_urls = merged_same_as
        changed = True

    merged_handles = _merge_social_handles(author.social_handles, social_handles)
    if merged_handles != (author.social_handles or {}):
        author.social_handles = merged_handles
        changed = True

    for field_name, incoming_value in (
        ("avatar_source_url", avatar_source_url),
        ("avatar_r2_key", avatar_r2_key),
        ("avatar_source", avatar_source),
        ("avatar_license", avatar_license),
        ("avatar_attribution", avatar_attribution),
        ("feed_url", feed_url),
    ):
        if incoming_value and getattr(author, field_name) != incoming_value:
            setattr(author, field_name, incoming_value)
            changed = True

    if avatar_cache_allowed is not None and author.avatar_cache_allowed != avatar_cache_allowed:
        author.avatar_cache_allowed = avatar_cache_allowed
        changed = True

    if verified_at is not None and author.verified_at != verified_at:
        author.verified_at = verified_at
        changed = True

    if mark_conflict is True and not author.identity_conflict:
        author.identity_conflict = True
        changed = True

    if changed:
        author.save()
    return author


@transaction.atomic
def resolve_or_upsert_author(
    *,
    display_name: str,
    primary_domain: str = "",
    personal_website: str = "",
    same_as_urls: Iterable[str] | None = None,
    social_handles: dict[str, str] | None = None,
    bio: str = "",
    avatar_source_url: str = "",
    avatar_r2_key: str = "",
    avatar_source: str = "",
    avatar_license: str = "",
    avatar_attribution: str = "",
    avatar_cache_allowed: bool | None = None,
    feed_url: str = "",
    verified_at: datetime | None = None,
) -> AuthorResolutionResult:
    """Resolve or upsert an AuthorProfile with deterministic disambiguation.

    Resolution priority:
      1. ``same_as_urls`` overlap (cross-domain verified identity link)
      2. ``(normalized_name, primary_domain)`` match
      3. ``normalized_name`` fallback (only when unambiguous)

    If two distinct non-empty domains share the same ``normalized_name`` without
    overlapping ``same_as_urls``, a separate ``AuthorProfile`` is created and
    ``identity_conflict`` is flagged on both records and in the returned result.
    """
    clean_display_name = (display_name or "").strip()
    if not clean_display_name:
        raise ValueError("display_name must not be empty")

    norm_name = normalize_author_name(clean_display_name)
    norm_domain = normalize_domain(primary_domain or personal_website)
    norm_same_as = _dedupe_urls(same_as_urls)
    clean_handles = _merge_social_handles(None, social_handles)

    update_kwargs = {
        "display_name": clean_display_name,
        "primary_domain": norm_domain,
        "personal_website": (personal_website or "").strip(),
        "same_as_urls": norm_same_as,
        "social_handles": clean_handles,
        "bio": (bio or "").strip(),
        "avatar_source_url": (avatar_source_url or "").strip(),
        "avatar_r2_key": (avatar_r2_key or "").strip(),
        "avatar_source": (avatar_source or "").strip(),
        "avatar_license": (avatar_license or "").strip(),
        "avatar_attribution": (avatar_attribution or "").strip(),
        "avatar_cache_allowed": avatar_cache_allowed,
        "feed_url": (feed_url or "").strip(),
        "verified_at": verified_at,
    }

    # 1. Strongest signal: overlapping same_as_urls
    same_as_match = _find_by_same_as_urls(norm_same_as)
    if same_as_match is not None:
        updated = _apply_author_updates(same_as_match, **update_kwargs)
        other_ids = tuple(
            AuthorProfile.objects.filter(normalized_name=updated.normalized_name)
            .exclude(id=updated.id)
            .values_list("id", flat=True)
        )
        return AuthorResolutionResult(
            author=updated,
            created=False,
            matched_by="same_as_url",
            identity_conflict=updated.identity_conflict,
            conflicting_author_ids=other_ids if updated.identity_conflict else (),
        )

    same_name_qs = list(
        AuthorProfile.objects.filter(normalized_name=norm_name).order_by("created_at")
    )

    # 2. Match by primary_domain (+ normalized_name)
    if norm_domain:
        for candidate in same_name_qs:
            if candidate.primary_domain == norm_domain:
                updated = _apply_author_updates(candidate, **update_kwargs)
                conflicting_ids = tuple(
                    other.id
                    for other in same_name_qs
                    if other.id != updated.id
                    and other.primary_domain
                    and other.primary_domain != norm_domain
                )
                return AuthorResolutionResult(
                    author=updated,
                    created=False,
                    matched_by="primary_domain",
                    identity_conflict=updated.identity_conflict or bool(conflicting_ids),
                    conflicting_author_ids=conflicting_ids,
                )

        # Check for identity conflict: same normalized_name on a different non-empty domain
        conflicting = [
            candidate
            for candidate in same_name_qs
            if candidate.primary_domain and candidate.primary_domain != norm_domain
        ]
        if conflicting:
            conflicting_ids = tuple(c.id for c in conflicting)
            AuthorProfile.objects.filter(id__in=conflicting_ids).update(identity_conflict=True)
            created_author = AuthorProfile.objects.create(
                display_name=clean_display_name,
                normalized_name=norm_name,
                bio=update_kwargs["bio"],
                personal_website=update_kwargs["personal_website"],
                primary_domain=norm_domain,
                same_as_urls=norm_same_as,
                social_handles=clean_handles,
                avatar_source_url=update_kwargs["avatar_source_url"],
                avatar_r2_key=update_kwargs["avatar_r2_key"],
                avatar_source=update_kwargs["avatar_source"],
                avatar_license=update_kwargs["avatar_license"],
                avatar_attribution=update_kwargs["avatar_attribution"],
                avatar_cache_allowed=bool(avatar_cache_allowed)
                if avatar_cache_allowed is not None
                else False,
                feed_url=update_kwargs["feed_url"],
                identity_conflict=True,
                verified_at=verified_at,
            )
            return AuthorResolutionResult(
                author=created_author,
                created=True,
                matched_by="created_conflict",
                identity_conflict=True,
                conflicting_author_ids=conflicting_ids,
            )

    # 3. Fallback to normalized_name when unambiguous
    if len(same_name_qs) == 1:
        updated = _apply_author_updates(same_name_qs[0], **update_kwargs)
        return AuthorResolutionResult(
            author=updated,
            created=False,
            matched_by="normalized_name",
            identity_conflict=updated.identity_conflict,
        )

    if len(same_name_qs) > 1:
        # Multiple profiles already exist for this normalized_name and we have no
        # primary_domain or same_as_urls to disambiguate them.
        conflicting_ids = tuple(c.id for c in same_name_qs)
        AuthorProfile.objects.filter(id__in=conflicting_ids).update(identity_conflict=True)
        blank_domain_match = next((c for c in same_name_qs if not c.primary_domain), None)
        if blank_domain_match is not None:
            updated = _apply_author_updates(
                blank_domain_match, mark_conflict=True, **update_kwargs
            )
            return AuthorResolutionResult(
                author=updated,
                created=False,
                matched_by="normalized_name",
                identity_conflict=True,
                conflicting_author_ids=tuple(c.id for c in same_name_qs if c.id != updated.id),
            )
        created_author = AuthorProfile.objects.create(
            display_name=clean_display_name,
            normalized_name=norm_name,
            bio=update_kwargs["bio"],
            personal_website=update_kwargs["personal_website"],
            primary_domain=norm_domain,
            same_as_urls=norm_same_as,
            social_handles=clean_handles,
            avatar_source_url=update_kwargs["avatar_source_url"],
            avatar_r2_key=update_kwargs["avatar_r2_key"],
            avatar_source=update_kwargs["avatar_source"],
            avatar_license=update_kwargs["avatar_license"],
            avatar_attribution=update_kwargs["avatar_attribution"],
            avatar_cache_allowed=bool(avatar_cache_allowed)
            if avatar_cache_allowed is not None
            else False,
            feed_url=update_kwargs["feed_url"],
            identity_conflict=True,
            verified_at=verified_at,
        )
        return AuthorResolutionResult(
            author=created_author,
            created=True,
            matched_by="created_conflict",
            identity_conflict=True,
            conflicting_author_ids=conflicting_ids,
        )

    # No existing profile found -> create fresh
    created_author = AuthorProfile.objects.create(
        display_name=clean_display_name,
        normalized_name=norm_name,
        bio=update_kwargs["bio"],
        personal_website=update_kwargs["personal_website"],
        primary_domain=norm_domain,
        same_as_urls=norm_same_as,
        social_handles=clean_handles,
        avatar_source_url=update_kwargs["avatar_source_url"],
        avatar_r2_key=update_kwargs["avatar_r2_key"],
        avatar_source=update_kwargs["avatar_source"],
        avatar_license=update_kwargs["avatar_license"],
        avatar_attribution=update_kwargs["avatar_attribution"],
        avatar_cache_allowed=bool(avatar_cache_allowed)
        if avatar_cache_allowed is not None
        else False,
        feed_url=update_kwargs["feed_url"],
        identity_conflict=False,
        verified_at=verified_at,
    )
    return AuthorResolutionResult(
        author=created_author,
        created=True,
        matched_by="created",
        identity_conflict=False,
    )


@transaction.atomic
def resolve_or_upsert_publisher(
    *,
    domain: str,
    display_name: str,
    logo_source_url: str = "",
    logo_r2_key: str = "",
    logo_source: str = "",
    logo_cache_allowed: bool | None = None,
    feed_url: str = "",
    verified_at: datetime | None = None,
) -> tuple[PublisherProfile, bool]:
    """Resolve or upsert a PublisherProfile keyed by normalized domain."""
    norm_domain = normalize_domain(domain)
    if not norm_domain:
        raise ValueError("domain must not be empty")
    clean_display_name = (display_name or "").strip() or norm_domain

    existing = PublisherProfile.objects.filter(domain=norm_domain).first()
    if existing is None:
        publisher = PublisherProfile.objects.create(
            domain=norm_domain,
            display_name=clean_display_name,
            logo_source_url=(logo_source_url or "").strip(),
            logo_r2_key=(logo_r2_key or "").strip(),
            logo_source=(logo_source or "").strip(),
            logo_cache_allowed=bool(logo_cache_allowed)
            if logo_cache_allowed is not None
            else False,
            feed_url=(feed_url or "").strip(),
            verified_at=verified_at,
        )
        return publisher, True

    changed = False
    if clean_display_name and existing.display_name != clean_display_name:
        existing.display_name = clean_display_name
        changed = True
    for field_name, incoming_value in (
        ("logo_source_url", (logo_source_url or "").strip()),
        ("logo_r2_key", (logo_r2_key or "").strip()),
        ("logo_source", (logo_source or "").strip()),
        ("feed_url", (feed_url or "").strip()),
    ):
        if incoming_value and getattr(existing, field_name) != incoming_value:
            setattr(existing, field_name, incoming_value)
            changed = True
    if logo_cache_allowed is not None and existing.logo_cache_allowed != logo_cache_allowed:
        existing.logo_cache_allowed = logo_cache_allowed
        changed = True
    if verified_at is not None and existing.verified_at != verified_at:
        existing.verified_at = verified_at
        changed = True

    if changed:
        existing.save()
    return existing, False

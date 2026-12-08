from datetime import UTC, datetime

import pytest
from django.db import IntegrityError

from apps.discovery.models import AuthorProfile, PublisherProfile
from apps.discovery.registry import (
    normalize_author_name,
    normalize_domain,
    normalize_identity_url,
    resolve_or_upsert_author,
    resolve_or_upsert_publisher,
)

pytestmark = pytest.mark.django_db


def test_normalization_helpers():
    assert normalize_author_name("  Paul   Graham \t ") == "paul graham"
    assert normalize_domain("https://www.Stratechery.com/about/") == "stratechery.com"
    assert normalize_domain("WWW.PAULGRAHAM.COM") == "paulgraham.com"
    assert normalize_domain("") == ""
    assert (
        normalize_identity_url("https://www.Twitter.com/paulg/")
        == "https://twitter.com/paulg"
    )
    assert (
        normalize_identity_url("https://example.com:443/author#bio")
        == "https://example.com/author"
    )


def test_author_profile_defaults_and_fields():
    author = AuthorProfile.objects.create(
        display_name="Paul Graham",
        normalized_name="paul graham",
        primary_domain="paulgraham.com",
    )
    assert author.id is not None
    assert author.bio == ""
    assert author.personal_website == ""
    assert author.same_as_urls == []
    assert author.social_handles == {}
    assert author.avatar_source_url == ""
    assert author.avatar_r2_key == ""
    assert author.avatar_source == ""
    assert author.avatar_license == ""
    assert author.avatar_attribution == ""
    assert author.avatar_cache_allowed is False
    assert author.feed_url == ""
    assert author.identity_conflict is False
    assert author.verified_at is None
    assert author.created_at is not None
    assert author.updated_at is not None
    assert str(author) == "Paul Graham (paulgraham.com)"


def test_publisher_profile_defaults_and_unique_domain():
    pub = PublisherProfile.objects.create(
        domain="stratechery.com",
        display_name="Stratechery",
    )
    assert pub.id is not None
    assert pub.logo_source_url == ""
    assert pub.logo_r2_key == ""
    assert pub.logo_source == ""
    assert pub.logo_cache_allowed is False
    assert pub.feed_url == ""
    assert pub.verified_at is None
    assert pub.created_at is not None
    assert pub.updated_at is not None
    assert str(pub) == "Stratechery (stratechery.com)"

    with pytest.raises(IntegrityError):
        PublisherProfile.objects.create(
            domain="stratechery.com",
            display_name="Stratechery Duplicate",
        )


def test_resolve_or_upsert_author_rejects_blank_name():
    with pytest.raises(ValueError, match="display_name"):
        resolve_or_upsert_author(display_name="   ")


def test_resolve_or_upsert_author_creates_and_matches_by_primary_domain():
    verified_ts = datetime(2026, 12, 1, 12, 0, tzinfo=UTC)
    first = resolve_or_upsert_author(
        display_name="Ben Thompson",
        personal_website="https://www.stratechery.com/",
        bio="Tech strategy analyst",
        social_handles={"Twitter": "@benthompson"},
    )
    assert first.created is True
    assert first.matched_by == "created"
    assert first.identity_conflict is False
    assert first.author.normalized_name == "ben thompson"
    assert first.author.primary_domain == "stratechery.com"
    assert first.author.social_handles == {"twitter": "@benthompson"}

    second = resolve_or_upsert_author(
        display_name="  Ben   Thompson ",
        primary_domain="WWW.STRATECHERY.COM",
        avatar_source_url="https://stratechery.com/avatar.jpg",
        avatar_r2_key="avatars/ben-thompson.webp",
        avatar_source="schema_org_person",
        avatar_license="publisher_provided",
        avatar_attribution="Stratechery",
        avatar_cache_allowed=True,
        feed_url="https://stratechery.com/feed/",
        verified_at=verified_ts,
    )
    assert second.created is False
    assert second.matched_by == "primary_domain"
    assert second.identity_conflict is False
    assert second.author.id == first.author.id
    assert second.author.bio == "Tech strategy analyst"
    assert second.author.avatar_r2_key == "avatars/ben-thompson.webp"
    assert second.author.avatar_cache_allowed is True
    assert second.author.feed_url == "https://stratechery.com/feed/"
    assert second.author.verified_at == verified_ts
    assert AuthorProfile.objects.count() == 1


def test_resolve_or_upsert_author_matches_same_as_across_distinct_domains():
    first = resolve_or_upsert_author(
        display_name="Paul Graham",
        primary_domain="paulgraham.com",
        same_as_urls=["https://twitter.com/paulg/"],
        social_handles={"twitter": "@paulg"},
    )
    assert first.created is True

    # Different publication domain, but overlapping same_as_urls proves same identity
    second = resolve_or_upsert_author(
        display_name="Paul Graham",
        primary_domain="ycombinator.com",
        same_as_urls=["https://www.twitter.com/paulg", "https://x.com/paulg"],
        social_handles={"x": "@paulg"},
        feed_url="http://www.aaronsw.com/2002/feeds/pgessays.rss",
    )
    assert second.created is False
    assert second.matched_by == "same_as_url"
    assert second.identity_conflict is False
    assert second.author.id == first.author.id
    assert second.author.primary_domain == "paulgraham.com"
    assert second.author.same_as_urls == [
        "https://twitter.com/paulg",
        "https://x.com/paulg",
    ]
    assert second.author.social_handles == {"twitter": "@paulg", "x": "@paulg"}
    assert AuthorProfile.objects.count() == 1


def test_resolve_or_upsert_author_flags_identity_conflict_across_domains():
    first = resolve_or_upsert_author(
        display_name="John Smith",
        primary_domain="johnsmith.dev",
        same_as_urls=["https://github.com/johnsmith-dev"],
    )
    assert first.created is True
    assert first.identity_conflict is False

    # Same normalized_name, distinct domain, no overlapping same_as_urls -> conflict!
    second = resolve_or_upsert_author(
        display_name="John  Smith",
        primary_domain="johnsmith.co.uk",
        same_as_urls=["https://linkedin.com/in/johnsmith-uk"],
    )
    assert second.created is True
    assert second.matched_by == "created_conflict"
    assert second.identity_conflict is True
    assert second.conflicting_author_ids == (first.author.id,)
    assert second.author.id != first.author.id
    assert second.author.identity_conflict is True

    first.author.refresh_from_db()
    assert first.author.identity_conflict is True
    assert AuthorProfile.objects.count() == 2

    # Subsequent update with explicit domain resolves to the matching profile
    third = resolve_or_upsert_author(
        display_name="John Smith",
        primary_domain="johnsmith.co.uk",
        bio="UK journalist",
    )
    assert third.created is False
    assert third.matched_by == "primary_domain"
    assert third.author.id == second.author.id
    assert third.author.bio == "UK journalist"
    assert third.identity_conflict is True
    assert third.conflicting_author_ids == (first.author.id,)


def test_resolve_or_upsert_author_multi_author_domain_no_conflict():
    alice = resolve_or_upsert_author(
        display_name="Alice Chen",
        primary_domain="nytimes.com",
    )
    bob = resolve_or_upsert_author(
        display_name="Bob Lee",
        primary_domain="nytimes.com",
    )
    assert alice.created is True
    assert bob.created is True
    assert alice.author.id != bob.author.id
    assert alice.identity_conflict is False
    assert bob.identity_conflict is False


def test_resolve_or_upsert_author_normalized_name_fallback_and_ambiguity():
    # Create without domain, then enrich with domain via normalized_name fallback
    initial = resolve_or_upsert_author(display_name="Jane Doe")
    assert initial.created is True
    assert initial.author.primary_domain == ""

    enriched = resolve_or_upsert_author(
        display_name="jane doe",
        primary_domain="janedoe.io",
    )
    assert enriched.created is False
    assert enriched.matched_by == "normalized_name"
    assert enriched.identity_conflict is False
    assert enriched.author.id == initial.author.id
    assert enriched.author.primary_domain == "janedoe.io"

    # Lookup without domain still resolves unambiguously when only one profile exists
    again = resolve_or_upsert_author(display_name="Jane Doe", bio="Essayist")
    assert again.created is False
    assert again.matched_by == "normalized_name"
    assert again.author.id == initial.author.id
    assert again.author.bio == "Essayist"

    # Introduce a second distinct domain for Jane Doe -> conflict
    conflict = resolve_or_upsert_author(
        display_name="Jane Doe",
        primary_domain="janedoe.org",
    )
    assert conflict.identity_conflict is True

    # Now a domain-less lookup is ambiguous and must flag conflict instead of guessing
    ambiguous = resolve_or_upsert_author(display_name="Jane Doe")
    assert ambiguous.identity_conflict is True
    assert set(ambiguous.conflicting_author_ids) == {initial.author.id, conflict.author.id}


def test_resolve_or_upsert_publisher():
    pub, created = resolve_or_upsert_publisher(
        domain="https://www.TheVerge.com/tech",
        display_name="The Verge",
        logo_source="brandfetch",
        logo_source_url="https://cdn.example.com/verge.png",
        logo_cache_allowed=True,
        feed_url="https://www.theverge.com/rss/index.xml",
    )
    assert created is True
    assert pub.domain == "theverge.com"
    assert pub.display_name == "The Verge"
    assert pub.logo_cache_allowed is True

    updated, created_again = resolve_or_upsert_publisher(
        domain="theverge.com",
        display_name="The Verge",
        logo_r2_key="logos/theverge.webp",
    )
    assert created_again is False
    assert updated.id == pub.id
    assert updated.logo_r2_key == "logos/theverge.webp"
    assert updated.logo_source == "brandfetch"
    assert PublisherProfile.objects.count() == 1

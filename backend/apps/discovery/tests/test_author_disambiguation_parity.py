"""Issue #12 regression tests: cross-site author identity parity & namesake fail-closed isolation."""

import pytest

from apps.discovery.author_api import _is_probable_natural_person_byline
from apps.discovery.models import AuthorProfile, PublisherProfile
from apps.discovery.registry import (
    is_domain_multi_author,
    lookup_author_profile,
    merge_identity_overlap_duplicates,
    resolve_or_upsert_author,
)

pytestmark = pytest.mark.django_db


def test_cross_site_unification_normalizes_twitter_to_x_and_matches_wikidata_variants():
    first = resolve_or_upsert_author(
        display_name="Paul Graham",
        primary_domain="paulgraham.com",
        same_as_urls=["https://twitter.com/PaulG?lang=en"],
    )
    second = resolve_or_upsert_author(
        display_name="Paul Graham",
        primary_domain="ycombinator.com",
        same_as_urls=["https://x.com/paulg"],
    )
    assert second.created is False
    assert second.matched_by == "same_as_url"
    assert second.author.id == first.author.id

    # Moved site + compatible fuller-name variant + lowercase Wikidata QID
    old_blog = resolve_or_upsert_author(
        display_name="Scott Alexander",
        primary_domain="slatestarcodex.com",
        same_as_urls=["https://www.wikidata.org/wiki/Q66370958", "https://slatestarcodex.com/"],
    )
    new_blog = resolve_or_upsert_author(
        display_name="Scott Alexander Siskind",
        primary_domain="astralcodexten.com",
        same_as_urls=["https://wikidata.org/wiki/q66370958", "https://astralcodexten.com/"],
    )
    assert new_blog.created is False
    assert new_blog.matched_by == "same_as_url"
    assert new_blog.author.id == old_blog.author.id

    # Accent-folded variant with identical strong Wikidata QID
    marti_plain = resolve_or_upsert_author(
        display_name="Jose Marti",
        primary_domain="marti-archive.example",
        same_as_urls=["https://www.wikidata.org/wiki/Q103285"],
    )
    marti_accented = resolve_or_upsert_author(
        display_name="José Martí",
        primary_domain="cuban-letters.example",
        same_as_urls=["https://www.wikidata.org/wiki/Q103285"],
    )
    assert marti_accented.author.id == marti_plain.author.id


def test_shared_hosting_apex_domains_are_multi_author_on_cold_db_and_never_merge_namesakes():
    for shared_host in ("medium.com", "substack.com", "x.com", "bsky.app", "linkedin.com"):
        assert is_domain_multi_author(shared_host) is True

    first = resolve_or_upsert_author(
        display_name="Alex Chen",
        primary_domain="medium.com",
        profile_slug="alex-chen-ml",
        personal_website="https://alex-ml.example",
        same_as_urls=["https://medium.com/@alex-chen-ml"],
    )
    second = resolve_or_upsert_author(
        display_name="Alex Chen",
        primary_domain="medium.com",
        profile_slug="alex-chen-chef",
        personal_website="https://alex-chef.example",
        same_as_urls=["https://medium.com/@alex-chen-chef"],
    )
    assert second.created is True
    assert second.author.id != first.author.id
    assert second.identity_conflict is True
    assert AuthorProfile.objects.filter(normalized_name="alex chen").count() == 2


def test_weak_shared_platform_or_publisher_urls_never_merge_namesakes():
    PublisherProfile.objects.create(
        domain="civic-review.example",
        display_name="Civic Review",
        is_multi_author=True,
    )
    for weak_url in (
        "https://medium.com/",
        "https://substack.com",
        "https://x.com/share",
        "https://github.com/explore",
        "https://civic-review.example/",
    ):
        AuthorProfile.objects.filter(normalized_name="jordan lee").delete()
        a = resolve_or_upsert_author(
            display_name="Jordan Lee",
            primary_domain="alpha.example",
            same_as_urls=[weak_url],
        )
        b = resolve_or_upsert_author(
            display_name="Jordan Lee",
            primary_domain="beta.example",
            same_as_urls=[weak_url],
        )
        assert b.author.id != a.author.id, f"{weak_url} must never merge namesakes"
        assert b.identity_conflict is True
        assert merge_identity_overlap_duplicates(b.author) == []


def test_conflicting_wikidata_qids_or_substack_uids_never_merge_on_any_path():
    # Step 5 blank-domain fallback must respect Wikidata QID conflicts
    blank_domain_author = resolve_or_upsert_author(
        display_name="David Brooks",
        same_as_urls=["https://www.wikidata.org/wiki/Q111111"],
    )
    other_david = resolve_or_upsert_author(
        display_name="David Brooks",
        primary_domain="other-brooks.example",
        same_as_urls=["https://www.wikidata.org/wiki/Q222222"],
    )
    assert other_david.created is True
    assert other_david.author.id != blank_domain_author.author.id
    assert other_david.identity_conflict is True

    # Shared weaker URL cannot override conflicting Wikidata QIDs in resolve or merge_identity_overlap_duplicates
    AuthorProfile.objects.filter(normalized_name="sam taylor").delete()
    sam_a = resolve_or_upsert_author(
        display_name="Sam Taylor",
        primary_domain="alpha-sam.example",
        same_as_urls=["https://www.wikidata.org/wiki/Q333333", "https://x.com/sam_shared"],
    )
    sam_b = resolve_or_upsert_author(
        display_name="Sam Taylor",
        primary_domain="beta-sam.example",
        same_as_urls=["https://www.wikidata.org/wiki/Q444444", "https://x.com/sam_shared"],
    )
    assert sam_b.author.id != sam_a.author.id
    assert merge_identity_overlap_duplicates(sam_b.author) == []

    # Disjoint immutable Substack user IDs never merge
    chris_a = resolve_or_upsert_author(
        display_name="Chris Patel",
        primary_domain="alpha.substack.com",
        same_as_urls=["https://substack.com/profile/10001"],
    )
    chris_b = resolve_or_upsert_author(
        display_name="Chris Patel",
        primary_domain="alpha.substack.com",
        same_as_urls=["https://substack.com/profile/20002"],
    )
    assert chris_b.author.id != chris_a.author.id
    assert lookup_author_profile(same_as_urls=["https://substack.com/profile/10001"]) == chris_a.author
    assert lookup_author_profile(same_as_urls=["https://substack.com/profile/20002"]) == chris_b.author


def test_natural_person_byline_filter_rejects_publications_without_hardcoded_newspapers():
    assert _is_probable_natural_person_byline("Editorial Board", source_name="Daily Paper", source_domain="dailypaper.example") is False
    assert _is_probable_natural_person_byline("Daily Paper", source_name="Daily Paper", source_domain="dailypaper.example") is False
    assert _is_probable_natural_person_byline("Longreads", source_name="Other", source_domain="longreads.com") is False
    assert _is_probable_natural_person_byline("Sven Beckert", source_name="Daily Paper", source_domain="dailypaper.example") is True
    assert _is_probable_natural_person_byline("Troy Hunt", source_name="Troy Hunt Blog", source_domain="troyhunt.com") is True

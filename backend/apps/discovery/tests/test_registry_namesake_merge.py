"""Sync must preserve namesakes and their works on shared publishing hosts."""

import pytest

from apps.discovery.models import AuthorArticle, AuthorIdentity, AuthorProfile, PublisherProfile
from apps.discovery.registry import merge_identity_overlap_duplicates

pytestmark = pytest.mark.django_db


def _author(domain, **fields):
    return AuthorProfile.objects.create(
        display_name="Jordan Lee", normalized_name="jordan lee", primary_domain=domain, **fields
    )


def test_distinct_profiles_keep_their_own_works_and_identities():
    other = _author("medium.com", same_as_urls=["https://medium.com/@other"])
    identity = AuthorIdentity.objects.create(
        author=other, domain="medium.com", profile_slug="other"
    )
    work = AuthorArticle.objects.create(
        author=other,
        canonical_url="https://medium.com/@other/story",
        source_domain="medium.com",
        title="Story",
        url_hash="story",
    )
    winner = _author("medium.com", same_as_urls=["https://medium.com/@winner"])
    assert merge_identity_overlap_duplicates(winner) == []
    identity.refresh_from_db()
    work.refresh_from_db()
    assert identity.author_id == work.author_id == other.pk


@pytest.mark.parametrize("claim", ["/@winner", "/?author=winner"])
def test_profile_claim_cannot_absorb_an_empty_seed(claim):
    _author("site.example")
    winner = _author("writer.example", same_as_urls=["https://site.example" + claim])
    assert merge_identity_overlap_duplicates(winner) == []


@pytest.mark.parametrize(
    "signal", ["publisher", "namesake", "identity", "personal", "feed", "same_as"]
)
def test_site_root_requires_empty_seed_and_single_writer(signal):
    other = _author(
        "site.example",
        **{
            "personal": {"personal_website": "https://site.example/@other"},
            "feed": {"feed_url": "https://site.example/@other/rss"},
            "same_as": {"same_as_urls": ["https://site.example/@other"]},
        }.get(signal, {}),
    )
    if signal == "publisher":
        PublisherProfile.objects.create(domain="site.example", is_multi_author=True)
    if signal == "identity":
        AuthorIdentity.objects.create(author=other, domain="site.example", profile_slug="other")
    winner = _author(
        "site.example" if signal == "namesake" else "writer.example",
        same_as_urls=["https://site.example/"],
    )
    assert merge_identity_overlap_duplicates(winner) == []


def test_single_writer_site_root_can_absorb_an_empty_seed():
    seed = _author("site.example")
    winner = _author("writer.example", same_as_urls=["https://site.example/"])
    assert merge_identity_overlap_duplicates(winner) == [seed.pk]


def test_exact_profile_overlap_still_merges_on_shared_host():
    seed = _author("medium.com", same_as_urls=["https://medium.com/@writer/"])
    winner = _author("medium.com", same_as_urls=["https://medium.com/@writer"])
    assert merge_identity_overlap_duplicates(winner) == [seed.pk]


def test_domain_identity_cannot_override_rejected_namesake():
    from apps.discovery.registry import resolve_or_upsert_author

    PublisherProfile.objects.create(domain="medium.com", is_multi_author=True)
    other = _author("medium.com")
    AuthorIdentity.objects.create(author=other, domain="medium.com", profile_slug="other")
    result = resolve_or_upsert_author(
        display_name="Jordan Lee",
        primary_domain="medium.com",
        profile_slug="writer",
        profile_url="https://medium.com/@writer",
    )
    assert result.author.id != other.id


def test_identity_failure_rolls_back_author_creation(monkeypatch):
    from apps.discovery import registry

    def fail(**kwargs):
        raise RuntimeError("identity failed")

    monkeypatch.setattr(registry, "upsert_author_identity", fail)
    with pytest.raises(RuntimeError, match="identity failed"):
        registry.resolve_or_upsert_author(
            display_name="Jordan Lee", primary_domain="medium.com", profile_slug="writer"
        )
    assert not AuthorProfile.objects.filter(normalized_name="jordan lee").exists()

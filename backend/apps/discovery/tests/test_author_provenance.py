"""Publication-level provenance must never authorize another person's bibliography."""

from datetime import timedelta
from uuid import uuid4

import pytest
from django.utils import timezone
from ninja import NinjaAPI
from ninja.testing import TestClient

from apps.accounts.models import UserProfile
from apps.discovery.author_api import router
from apps.discovery.models import (
    ArticleDecision,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    PublisherProfile,
)
from apps.discovery.registry import (
    SUBSTACK_RSS_LAYER,
    normalize_author_name,
    upsert_author_articles,
    upsert_author_identity,
)
from apps.library.models import CanonicalArticle, LibraryItem

pytestmark = pytest.mark.django_db
AUTH = {"X-Worker-Secret": "test-author-provenance"}
PATH = "/authors/upsert"
DOMAIN = "periodical.example"


@pytest.fixture
def client(monkeypatch):
    monkeypatch.setenv("WORKER_SHARED_SECRET", AUTH["X-Worker-Secret"])
    api = NinjaAPI(urls_namespace="test_author_provenance")
    api.add_router("/authors", router)
    return TestClient(api)


def writer(domain=DOMAIN, name="Earlier Writer"):
    return AuthorProfile.objects.create(
        display_name=name,
        normalized_name=normalize_author_name(name),
        primary_domain=domain,
        bio="Keep my biography",
    )


def work(index, domain=DOMAIN, **data):
    return {"title": f"Published work {index}", "url": f"https://{domain}/p/work-{index}", **data}


def snapshot(domain=DOMAIN, *, name="Later Writer", count=12, **data):
    base = f"https://{domain}"
    return {
        "author_id": str(uuid4()),
        "display_name": name,
        "domain": domain,
        "is_personal_site": False,
        "profile_url": base + "/",
        "feed_url": base + "/feed",
        "source_feeds": [{"source_url": base, "feed_url": base + "/feed"}],
        "enrichment_layer": "native_signals",
        "enrichment_status": "partial",
        "articles": [work(i, domain) for i in range(count)],
        **data,
    }


def assert_refused(client, request):
    response = client.post(PATH, headers=AUTH, json=request)
    assert response.status_code == 409, response.content
    body = response.json()
    assert body["code"] == "author_identity_unverified"
    assert request["domain"] not in body["message"]
    assert request["display_name"] not in body["message"]


@pytest.mark.parametrize(
    "domain,count,personal",
    [(DOMAIN, 12, False), (DOMAIN, 12, True), ("letters.substack.com", 0, False)],
)
def test_occupied_homepage_refusal_is_repeatable_and_side_effect_free(
    client, domain, count, personal
):
    owner = writer(domain)
    owner.same_as_urls = [f"https://{domain}"]
    owner.save()
    identity, _ = upsert_author_identity(
        author=owner,
        domain=domain,
        profile_url=f"https://www.{domain}/",
        feed_url=f"https://{domain}/feed",
    )
    existing = upsert_author_articles(owner, [work(i, domain) for i in range(max(1, count))])
    manual = ArticleDecision.objects.create(
        catalog_item=existing[0].catalog_item, manually_overridden=True, idempotency_key="manual"
    )
    saved = LibraryItem.objects.create(
        user=UserProfile.objects.create(clerk_user_id="reader"),
        article=existing[0].canonical_article,
    )
    body = snapshot(
        domain,
        count=count,
        is_personal_site=personal,
        same_as=[f"https://www.{domain}/"],
        platform="substack" if not count else "web",
        bio="Other biography",
    )
    before = {
        model: list(model.objects.order_by("pk").values())
        for model in (
            AuthorProfile,
            AuthorIdentity,
            PublisherProfile,
            AuthorArticle,
            CatalogItem,
            CanonicalArticle,
            DiscoverySource,
        )
    }
    for _ in range(2):
        assert_refused(client, body)
    for model, data in before.items():
        assert list(model.objects.order_by("pk").values()) == data
    assert AuthorIdentity.objects.get(pk=identity.pk).author_id == owner.pk
    assert ArticleDecision.objects.filter(pk=manual.pk, manually_overridden=True).exists()
    assert LibraryItem.objects.filter(pk=saved.pk).exists()


@pytest.mark.parametrize("root", ["/", "/feed", "/rss.xml", "/atom.xml", "/feed/?format=rss"])
def test_byline_proves_individual_works_without_claiming_the_publication(client, root):
    url = f"https://www.{DOMAIN}" + root
    PublisherProfile.objects.create(
        domain=DOMAIN, display_name="Shared paper", is_multi_author=True
    )
    for number, name in enumerate(("Ada Writer", "Ben Writer")):
        request = snapshot(
            name=name,
            profile_url=url,
            personal_website=url,
            same_as=[url],
            articles=[work(number, byline_authors=["Coauthor", name.upper()])],
        )
        for _ in range(2):
            response = client.post(PATH, headers=AUTH, json=request)
            assert response.status_code == 200, response.content
            assert response.json()["author_id"] == request["author_id"]
            assert response.json()["article_count"] == 1
        profile = AuthorProfile.objects.get(pk=request["author_id"])
        assert not profile.personal_website and not profile.same_as_urls
        assert profile.feed_url == request["feed_url"]
        assert profile.articles.get().canonical_url == work(number)["url"]
    assert AuthorProfile.objects.count() == 2
    assert not AuthorIdentity.objects.exclude(profile_url_hash="").exists()
    assert not AuthorIdentity.objects.exclude(profile_slug="").exists()
    assert AuthorIdentity.objects.filter(feed_url=f"https://{DOMAIN}/feed").count() == 2


def test_feed_alone_and_guessing_the_requested_name_do_not_prove_authorship(client):
    first = writer()
    upsert_author_identity(author=first, domain=DOMAIN, profile_url=f"https://{DOMAIN}/feed")
    for data in [
        {"profile_url": None, "source_feeds": []},
        {"profile_url": f"https://{DOMAIN}/feed/"},
        {"profile_url": None, "same_as": [f"https://www.{DOMAIN}"]},
    ]:
        assert_refused(client, snapshot(**data))
    for invalid in [
        work(1, author_name="Later Writer"),
        work(1, author_name="Later Writer", byline_authors=["Earlier Writer"]),
        work(1, byline_authors=["By Later Writer and another contributor"]),
        work(1),
    ]:
        assert_refused(client, snapshot(articles=[invalid]))
    assert not AuthorArticle.objects.exists()
    assert not AuthorProfile.objects.exclude(pk=first.pk).exists()


def test_shared_name_or_reused_personal_profile_cannot_change_an_existing_owner(client):
    owner = writer()
    address = f"https://{DOMAIN}/writers/earlier"
    upsert_author_identity(author=owner, domain=DOMAIN, profile_url=address)
    assert_refused(
        client,
        snapshot(name=owner.display_name, articles=[work(1, byline_authors=[owner.display_name])]),
    )
    assert_refused(client, snapshot(author_id=str(owner.pk)))
    assert_refused(
        client, snapshot(profile_url=address, source_feeds=[], feed_url=None, bio="Wrong owner")
    )
    assert not PublisherProfile.objects.exists()
    assert AuthorProfile.objects.count() == 1
    assert AuthorIdentity.objects.get().author_id == owner.pk
    assert AuthorProfile.objects.get(pk=owner.pk).bio == "Keep my biography"


def test_existing_independent_profile_keeps_author_writeback_without_shared_url_ownership(client):
    first = writer()
    occupied, _ = upsert_author_identity(
        author=first, domain=DOMAIN, profile_url=f"https://{DOMAIN}/"
    )
    other = writer(name="Later Writer")
    address = f"https://{DOMAIN}/writers/later"
    upsert_author_identity(author=other, domain=DOMAIN, profile_url=address)
    request = snapshot(
        author_id=str(other.pk),
        same_as=[f"https://{DOMAIN}/", address],
        articles=[work("proven", evidence_url=address)],
    )
    response = client.post(PATH, headers=AUTH, json=request)
    assert response.status_code == 200, response.content
    other.refresh_from_db()
    assert other.articles.get().title == "Published work proven"
    assert other.same_as_urls == [address]
    assert AuthorIdentity.objects.get(pk=occupied.pk).author_id == first.pk
    assert_refused(
        client, {**request, "articles": [work("unknown", evidence_url=request["feed_url"])]}
    )
    assert other.articles.get().title == "Published work proven"


def test_explicit_author_path_stays_separate_from_a_shared_feed_reference(client):
    owner = writer()
    upsert_author_identity(author=owner, domain=DOMAIN, profile_url=f"https://{DOMAIN}")
    address = f"https://{DOMAIN}/writers/later"
    request = snapshot(
        profile_url=address,
        same_as=[f"https://{DOMAIN}"],
        articles=[work("valid", evidence_url=address)],
    )
    response = client.post(PATH, headers=AUTH, json=request)
    assert response.status_code == 200, response.content
    assert response.json()["author_id"] == request["author_id"]
    assert AuthorIdentity.objects.get(author_id=request["author_id"]).profile_url == address
    assert AuthorIdentity.objects.get(author=owner).profile_url == f"https://{DOMAIN}"
    assert not owner.articles.exists()


@pytest.mark.parametrize("layer", ["native_rss", SUBSTACK_RSS_LAYER])
def test_authoritative_snapshots_preserve_append_only_links_and_still_remove_owned_stale_rows(
    client, layer
):
    profile = writer()
    base = f"https://{DOMAIN}"
    (stale,) = upsert_author_articles(profile, [work("stale")])
    (new,) = upsert_author_articles(
        profile,
        [work("arrival", evidence_url=base + "/feed")],
        acquisition_layer=layer,
        append_only=True,
    )
    source = new.catalog_item.source
    DiscoverySource.objects.filter(pk=source.pk).update(is_withdrawn=True, is_active=False)
    prior = AuthorArticle.objects.values().get(pk=new.pk)
    saved = LibraryItem.objects.create(
        user=UserProfile.objects.create(clerk_user_id="reader"), article=new.canonical_article
    )
    body = snapshot(
        name=profile.display_name,
        author_id=str(profile.pk),
        profile_url=base + "/writer/earlier",
        source_feeds=[],
        feed_url=None,
        articles=[work("arrival", title="Older title"), work("kept")],
    )
    assert client.post(PATH, headers=AUTH, json=body).status_code == 200
    assert not AuthorArticle.objects.filter(pk=stale.pk).exists()
    assert not CatalogItem.objects.filter(pk=stale.catalog_item_id).exists()
    assert AuthorArticle.objects.values().get(pk=new.pk) == prior
    body["articles"] = []
    response = client.post(PATH, headers=AUTH, json=body)
    assert response.status_code == 200 and response.json()["article_count"] == 1
    assert AuthorArticle.objects.filter(pk=new.pk).exists()
    assert LibraryItem.objects.filter(pk=saved.pk).exists()
    assert CatalogItem.objects.filter(pk=new.catalog_item_id).exists()
    assert DiscoverySource.objects.filter(pk=source.pk, is_withdrawn=True, is_active=False).exists()


def test_generation_time_protects_legacy_native_rss_without_disabling_normal_reconciliation(client):
    profile = writer()
    (arrival,) = upsert_author_articles(profile, [work("legacy")], acquisition_layer="native_rss")
    body = snapshot(
        name=profile.display_name,
        author_id=str(profile.pk),
        profile_url=None,
        source_feeds=[],
        feed_url=None,
        articles=[],
        cached_at=(arrival.created_at - timedelta(seconds=1)).isoformat(),
    )
    assert client.post(PATH, headers=AUTH, json=body).status_code == 200
    assert AuthorArticle.objects.filter(pk=arrival.pk).exists()
    body["cached_at"] = timezone.now().isoformat()
    assert client.post(PATH, headers=AUTH, json=body).status_code == 200
    assert not AuthorArticle.objects.filter(pk=arrival.pk).exists()


@pytest.mark.parametrize("claim", ["profile_url", "same_as", "source_feeds"])
def test_existing_bibliography_cannot_be_pruned_by_a_conflicting_snapshot(client, claim):
    claimant = writer()
    old_address = f"https://{DOMAIN}/writers/earlier"
    upsert_author_identity(author=claimant, domain=DOMAIN, profile_url=old_address)
    original = upsert_author_articles(claimant, [work("keep")])[0]
    foreign = writer(name="Other Writer")
    address = f"https://{DOMAIN}/writers/other"
    upsert_author_identity(author=foreign, domain=DOMAIN, profile_url=address)
    claims = {
        "profile_url": {"profile_url": address},
        "same_as": {"same_as": [address]},
        "source_feeds": {"source_feeds": [{"source_url": address, "feed_url": address + "/feed"}]},
    }
    request = snapshot(
        name=claimant.display_name,
        author_id=str(claimant.pk),
        profile_url=old_address,
        source_feeds=[],
        feed_url=None,
        count=0,
        bio="Replaces prior metadata",
    )
    before = list(AuthorIdentity.objects.order_by("pk").values())
    assert_refused(client, {**request, **claims[claim]})
    claimant.refresh_from_db()
    assert claimant.bio == "Keep my biography"
    assert list(AuthorIdentity.objects.order_by("pk").values()) == before
    assert claimant.articles.get().pk == original.pk
    assert CatalogItem.objects.filter(pk=original.catalog_item_id).exists()


def test_shared_byline_must_match_even_when_primary_profile_is_present(client):
    address = f"https://{DOMAIN}/writers/later"
    for article in (
        work("unknown", evidence_url=f"https://{DOMAIN}/feed"),
        work("unknown", evidence_url=address, byline_authors=["Earlier Writer"]),
    ):
        assert_refused(client, snapshot(profile_url=address, articles=[article]))
    assert not AuthorProfile.objects.exists()


def test_legacy_alias_cannot_replace_a_different_writer(client):
    owner = writer()
    address = "https://cross-site.example/profile"
    owner.same_as_urls = [address]
    owner.save()
    upsert_author_identity(author=owner, domain="cross-site.example", profile_url=address)
    before = AuthorProfile.objects.get(pk=owner.pk)
    body = snapshot(
        profile_url=f"https://{DOMAIN}/writers/later",
        feed_url=None,
        source_feeds=[],
        same_as=[address],
        articles=[work("legitimate")],
    )
    assert_refused(client, {**body, "articles": [work("unsupported", evidence_url=address)]})
    result = client.post(PATH, headers=AUTH, json=body)
    assert result.status_code == 200, result.content
    assert result.json()["identity_conflict"] is True
    assert result.json()["author_id"] == body["author_id"]
    assert not AuthorProfile.objects.get(pk=body["author_id"]).same_as_urls
    owner.refresh_from_db()
    assert (owner.display_name, owner.bio, owner.updated_at) == (
        before.display_name,
        before.bio,
        before.updated_at,
    )
    assert not owner.articles.exists()


@pytest.mark.django_db(transaction=True)
def test_concurrent_claims_of_one_profile_have_one_owner():
    from concurrent.futures import ThreadPoolExecutor
    from threading import Barrier

    from django.db import connections

    from apps.discovery.registry import AuthorIdentityConflict

    candidates = [writer(), writer(name="Next Writer")]
    gate = Barrier(2, timeout=10)

    def claim(candidate):
        try:
            gate.wait()
            identity, _ = upsert_author_identity(
                author=candidate, domain=DOMAIN, profile_url=f"https://{DOMAIN}/writers/direct"
            )
            return identity.author_id
        except AuthorIdentityConflict:
            return None
        finally:
            connections.close_all()

    with ThreadPoolExecutor(max_workers=2) as pool:
        claims = list(pool.map(claim, candidates))
    assert claims.count(None) == 1
    assert AuthorIdentity.objects.get().author_id in claims


def test_personal_site_cannot_import_an_unsigned_shared_secondary_feed(client):
    owner = writer()
    upsert_author_identity(author=owner, domain=DOMAIN, profile_url=f"https://{DOMAIN}/")
    primary = "other.example"
    body = snapshot(
        primary,
        is_personal_site=True,
        source_feeds=[
            {
                "source_url": f"https://{DOMAIN}/writers/earlier",
                "feed_url": f"https://{DOMAIN}/feed",
            }
        ],
        articles=[work("unknown")],
    )
    assert_refused(client, body)
    assert AuthorProfile.objects.count() == 1


def test_registered_source_with_independent_personal_evidence_can_prove_a_shared_work(client):
    owner = writer()
    address = f"https://{DOMAIN}/writers/earlier"
    upsert_author_identity(author=owner, domain=DOMAIN, profile_url=address)
    request = snapshot(
        name=owner.display_name,
        author_id=str(owner.pk),
        source_feeds=[{"source_url": address, "feed_url": f"https://{DOMAIN}/feed"}],
        articles=[work("proven", evidence_url=address)],
    )
    response = client.post(PATH, headers=AUTH, json=request)
    assert response.status_code == 200, response.content
    assert owner.articles.get().title == "Published work proven"


def test_namesake_registered_on_a_secondary_site_is_not_a_new_identity(client):
    owner = writer(domain="other.example")
    upsert_author_identity(
        author=owner, domain=DOMAIN, profile_url=f"https://{DOMAIN}/writers/earlier"
    )
    assert_refused(
        client,
        snapshot(name=owner.display_name, articles=[work(1, byline_authors=[owner.display_name])]),
    )
    assert AuthorProfile.objects.count() == 1
    assert not owner.articles.exists()


@pytest.mark.parametrize("seed", range(6))
def test_shared_publication_only_credits_proven_works_under_replay(client, seed):
    """#190, #200, #420. Neither publication ownership nor a namesake proves a byline."""
    from random import Random

    rng = Random(seed)
    PublisherProfile.objects.create(domain=DOMAIN, display_name="Shared paper", is_multi_author=True)
    name = "Ada Writer"
    rows = []
    expected = set()
    for index in range(rng.randint(6, 20)):
        names = ["Ada Other", "Different Writer"]
        if index == 0 or (index > 1 and rng.choice([True, False])):
            names.insert(rng.randrange(3), name.upper())
            expected.add(work(index)["url"])
        rows.append(work(index, byline_authors=names))
    rows.extend([
        work("guess", author_name=name),
        work("other", author_name=name, byline_authors=["Different Writer"]),
        work("ambiguous", byline_authors=["By Ada Writer and another contributor"]),
        work("unknown"),
    ])
    old = work("old", byline_authors=[name])
    payload = snapshot(name=name, articles=[old], enrichment_status="ready")
    assert client.post(PATH, headers=AUTH, json=payload).status_code == 200
    expected.add(old["url"])
    for _ in range(3):
        rng.shuffle(rows)
        response = client.post(PATH, headers=AUTH, json={**payload, "articles": rows})
        assert response.status_code == 200, response.content
        assert response.json()["article_count"] == len(expected)
        assert response.json()["enrichment_status"] == "partial"
        profile = AuthorProfile.objects.get(pk=payload["author_id"])
        assert sorted(profile.articles.values_list("canonical_url", flat=True)) == sorted(expected)
        assert not profile.personal_website
        assert not profile.same_as_urls


@pytest.mark.parametrize("personal", [False, True], ids=["shared", "personal"])
@pytest.mark.parametrize("position", [0, 1, 2])
def test_mixed_feed_credits_survive_primary_byline_and_replay_order(client, personal, position):
    """#717. The feed's first author is only one of the explicit credits."""
    name, guest = "Ada Writer", "Grace Guest"

    def signed(index, *credits, **fields):
        return work(index, author_name=credits[0], byline_authors=list(credits), **fields)

    earlier = signed("earlier", name)
    retained = signed("retained", name)
    payload = snapshot(
        name=name, is_personal_site=personal, is_multi_author=not personal,
        enrichment_status="ready", articles=[earlier, retained, signed("revised", name)],
    )
    initial = client.post(PATH, headers=AUTH, json=payload)
    assert initial.status_code == 200, initial.content
    assert initial.json()["is_personal_site"] is personal

    credits = [guest, "Robin Reporter"]
    credits.insert(position, name)
    joint = signed("joint", *credits)
    revised = signed("revised", *credits, title="Corrected joint essay")
    solo = signed("solo", name)
    unsigned = work("unsigned", evidence_url=payload["feed_url"])
    rows = [
        signed("guest", guest), signed("retained", guest, title="Unrelated report"),
        joint, unsigned, signed("revised", guest, title="Incorrect revision"), solo, revised,
    ]
    accepted = [earlier, retained, joint, solo, revised]
    if personal:
        accepted.append(unsigned)
    expected = sorted((row["url"], row["title"]) for row in accepted)
    for batch in (rows, rows[::-1], rows):
        response = client.post(PATH, headers=AUTH, json={**payload, "articles": batch})
        assert response.status_code == 200, response.content
        body = response.json()
        assert body["is_personal_site"] is personal
        assert body["enrichment_status"] == "partial"
        assert body["article_count"] == len(expected)
        assert sorted((row["url"], row["title"]) for row in body["articles"]) == expected
        saved = AuthorArticle.objects.filter(author_id=payload["author_id"])
        assert sorted(saved.values_list("canonical_url", "title")) == expected


@pytest.mark.parametrize("seed", range(5))
def test_unsigned_shared_works_require_existing_credit_or_author_page(client, seed):
    from random import Random

    rng = Random(seed)
    PublisherProfile.objects.create(domain=DOMAIN, display_name="Shared paper", is_multi_author=True)
    name = "Ada Writer"
    address = f"https://{DOMAIN}/writers/ada-{seed}"
    indices = rng.sample(range(10000), rng.randint(2, 8))
    initial = [work(i, byline_authors=[name]) for i in indices]
    payload = snapshot(name=name, profile_url=address, articles=initial)
    response = client.post(PATH, headers=AUTH, json=payload)
    assert response.status_code == 200, response.content

    # A shared feed alone cannot prove a new credit. The already credited rows may be unsigned.
    replay = [work(i) for i in reversed(indices)]
    new = work(10000 + seed, evidence_url=payload["feed_url"])
    response = client.post(PATH, headers=AUTH, json={**payload, "articles": [*replay, new]})
    assert response.status_code == 200, response.content
    profile = AuthorProfile.objects.get(pk=payload["author_id"])
    assert profile.articles.count() == len(initial)

    # Correcting the evidence must allow the next update, including the previously rejected URL.
    new["evidence_url"] = address
    replay.insert(rng.randrange(len(replay) + 1), new)
    response = client.post(PATH, headers=AUTH, json={**payload, "articles": replay})
    assert response.status_code == 200, response.content
    assert sorted(profile.articles.values_list("canonical_url", flat=True)) == sorted(
        row["url"] for row in replay
    )


@pytest.mark.parametrize("pages", [
    [(1,), (2,), (2,), (3,)],
    [(3, 2), (1, 2), (3,), (1, 2, 3)],
    [(2,), (4, 1), (2, 3), (1, 4)],
])
def test_partial_bibliography_extends_previous_pages_without_pruning(client, pages):
    name = "Ada Writer"
    payload = snapshot(name=name, bibliography_incomplete=True)
    expected: set[str] = set()
    for page in pages:
        payload["articles"] = [work(i, byline_authors=[name]) for i in page]
        expected.update(row["url"] for row in payload["articles"])
        response = client.post(PATH, headers=AUTH, json=payload)
        assert response.status_code == 200, response.content
        assert response.json()["article_count"] == len(expected)
        assert sorted(row["url"] for row in response.json()["articles"]) == sorted(expected)


def test_namesake_on_same_publication_requires_author_specific_evidence_per_work(client):
    owner = writer(name="Ada Writer")
    upsert_author_identity(author=owner, domain=DOMAIN, profile_url=f"https://{DOMAIN}/writers/first")
    address = f"https://{DOMAIN}/writers/second"
    payload = snapshot(
        name=owner.display_name,
        profile_url=address,
        articles=[
            work("ambiguous", byline_authors=[owner.display_name]),
            work("proven", byline_authors=[owner.display_name], evidence_url=address),
        ],
    )
    response = client.post(PATH, headers=AUTH, json=payload)
    assert response.status_code == 200, response.content
    assert not owner.articles.exists()
    assert AuthorArticle.objects.get(author_id=payload["author_id"]).canonical_url == work("proven")["url"]


@pytest.mark.parametrize("section", ["authors", "writers", "by"])
def test_column_without_repeated_byline_survives_guest_entries(client, section):
    column = f"https://{DOMAIN}/{section}/ada-writer/feed?page=4"
    payload = snapshot(
        name="Ada Writer",
        articles=[
            work("unsigned", evidence_url=column),
            work("guest", evidence_url=column, byline_authors=["Other Writer"]),
            work("coauthored", byline_authors=["Other Writer", "Ada Writer"]),
            work("elsewhere", evidence_url=column.replace(DOMAIN, "other.example")),
            work("similar", evidence_url=column.replace("ada-writer", "ada-writer-jr")),
        ],
    )
    response = client.post(PATH, headers=AUTH, json=payload)
    assert response.status_code == 200, response.content
    assert set(AuthorArticle.objects.values_list("canonical_url", flat=True)) == {
        work("unsigned")["url"], work("coauthored")["url"]
    }

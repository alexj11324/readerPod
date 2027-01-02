"""Held independent PostgreSQL test; genuine DB veto and synthetic approved witness."""

import hashlib
from dataclasses import replace
from datetime import timedelta

import pytest
from django.db import connection
from django.utils import timezone

from apps.discovery.models import ArticleDecision, CatalogItem, DiscoverySource
from apps.library.models import CanonicalArticle

from .catalog_copy_fixture_policy import BodyWitness, Result, check_catalog_copy


def h(x):
    return hashlib.sha256(x.encode()).hexdigest()


@pytest.fixture
def rows():
    assert connection.vendor == "postgresql", "real PostgreSQL is required (not SQLite)"
    source = DiscoverySource.objects.create(
        name="Synthetic Publisher",
        feed_url="https://journal.invalid/feed",
        site_domain="journal.invalid",
        display_scope="public_full_authorized",
        feed_verified_at=timezone.now(),
    )
    article = CanonicalArticle.objects.create(
        canonical_url="https://journal.invalid/original",
        url_hash=h("url"),
        source_domain="journal.invalid",
        title="Synthetic canonical",
        content_sha256=h("actual authorized bytes"),
    )
    item = CatalogItem.objects.create(
        article=article,
        source=source,
        canonical_url=article.canonical_url,
        url_hash=article.url_hash,
        title=article.title,
        source_name=source.name,
        source_domain=source.site_domain,
        rights_state="public_or_licensed_full",
        rights_basis="synthetic independently approved witness",
        content_hash=article.url_hash,
    )
    witness = BodyWitness(
        str(item.pk),
        str(article.pk),
        str(source.pk),
        source.site_domain,
        article.canonical_url,
        h(source.feed_url),
        source.feed_verified_at,
        article.content_version,
        article.content_sha256,
    )
    return source, article, item, witness


@pytest.mark.django_db
@pytest.mark.parametrize(
    "mutation",
    [
        "pause",
        "withdraw",
        "feed_repoint",
        "scope_downgrade",
        "preview",
        "suppressed",
        "wrong_version",
        "wrong_hash",
        "source_removed",
        "manual",
        "future",
        "wrong_canonical",
        "url_hash_as_body",
        "source_reclassified",
    ],
)
def test_current_row_veto_without_object_mutation(rows, mutation):
    src, a, item, w = rows
    assert check_catalog_copy(a, owner_id=None, proof=w) == Result.CATALOG_PROVEN
    assert check_catalog_copy(a, owner_id=None) == Result.HOLD
    src_updates = {
        "pause": {"is_active": False},
        "withdraw": {"is_withdrawn": True},
        "source_reclassified": {"site_domain": "different.invalid"},
        "feed_repoint": {"feed_url": "https://journal.invalid/new"},
        "scope_downgrade": {"display_scope": "metadata_only"},
    }
    row_updates = {
        "suppressed": {"is_suppressed": True},
        "source_removed": {"source": None},
        "future": {"published_at": timezone.now() + timedelta(hours=1)},
        "wrong_canonical": {"canonical_url": "https://journal.invalid/other"},
    }
    a_updates = {
        "preview": {"access_state": "paywall_preview"},
        "wrong_version": {"content_version": 2},
        "wrong_hash": {"content_sha256": h("different bytes")},
    }
    if mutation in src_updates:
        DiscoverySource.objects.filter(pk=src.pk).update(**src_updates[mutation])
    if mutation in row_updates:
        CatalogItem.objects.filter(pk=item.pk).update(**row_updates[mutation])
    if mutation in a_updates:
        CanonicalArticle.objects.filter(pk=a.pk).update(**a_updates[mutation])
    if mutation == "manual":
        ArticleDecision.objects.create(
            catalog_item=item,
            idempotency_key="synthetic-manual",
            content_hash=h("metadata"),
            evidence_hash=h("manual"),
            manually_overridden=True,
        )
    if mutation == "url_hash_as_body":
        w = replace(w, body_sha256=a.url_hash)
    assert check_catalog_copy(a, owner_id=None, proof=w) == Result.HOLD
    assert CatalogItem.objects.filter(pk=item.pk).exists()


@pytest.mark.django_db
def test_no_generic_authority_implied_by_missing_catalog(rows):
    _, a, item, w = rows
    item.delete()
    assert check_catalog_copy(a, owner_id=None, proof=w) == Result.NO_CATALOG_AUTHORITY
    assert CanonicalArticle.objects.filter(pk=a.pk).exists()

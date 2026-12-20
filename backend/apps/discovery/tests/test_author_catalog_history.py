"""Replay a partial bibliography backfill and compare it to the source records."""

from importlib import import_module
from itertools import permutations
from unicodedata import normalize
from unittest.mock import patch

import pytest
from django.apps import apps
from django.db import connection
from django.test.utils import CaptureQueriesContext

from apps.discovery.models import ArticleDiscoveryEvidence, AuthorArticle, CatalogItem
from apps.discovery.registry import resolve_or_upsert_author, upsert_author_articles
from apps.discovery.slugs import author_slug, author_slug_aliases, legacy_author_slug
from apps.extraction.security import canonicalize_url
from apps.library.models import CanonicalArticle

BACKFILL = import_module("apps.discovery.migrations.0013_backfill_author_catalog")
REPAIR = import_module("apps.discovery.migrations.0015_reconcile_author_catalog_provenance")
NAMES = ("王芳", "李娜", "Zoë García")


@pytest.mark.parametrize(
    "name", [*NAMES, "İpek Şen", "Jean–Luc Roux", "Ａｄａ Ｌｅｅ", "हिन्दी लेखक"]
)
def test_unicode_author_slug_and_legacy_dismissal_aliases(name):
    expected = author_slug(name)
    assert expected != "unknown"
    for form in ("NFC", "NFD", "NFKC", "NFKD"):
        spelling = "  " + normalize(form, name) + "  "
        assert author_slug(spelling) == BACKFILL.author_slug(spelling) == expected
        assert author_slug(expected) == expected
        aliases = author_slug_aliases(spelling)
        assert expected in aliases
        assert "unknown" not in aliases
        old = legacy_author_slug(spelling)
        if old != "unknown":
            assert old in aliases


def _author(i):
    return resolve_or_upsert_author(
        display_name=NAMES[i],
        primary_domain=f"writer-{i}.example",
        feed_url=f"https://writer-{i}.example/feed",
    ).author


@pytest.mark.django_db
@pytest.mark.parametrize("order", list(permutations(range(3))))
def test_coauthor_order_and_replays_preserve_per_work_evidence(order):
    writers = [_author(i) for i in range(3)]
    entries = [
        {"url": f"https://joint.example/essays/{i}", "title": f"Field report number {i}"}
        for i in range(4)
    ]
    for wave in (order, order[::-1], order):
        for author in wave:
            rows = [
                {**entry, "evidence_url": f"https://writer-{author}.example/section-{i}/feed"}
                for i, entry in enumerate(entries)
                if i in (author, 3)
            ]
            upsert_author_articles(writers[author], rows)
        for i, entry in enumerate(entries):
            item = CatalogItem.objects.get(canonical_url=entry["url"])
            owners = [i] if i < 3 else [0, 1, 2]
            assert sorted((a["name"], a["slug"]) for a in item.authors) == sorted(
                (NAMES[j], author_slug(NAMES[j])) for j in owners
            )
            evidence = ArticleDiscoveryEvidence.objects.filter(catalog_item=item)
            assert sorted(evidence.values_list("evidence_url", flat=True)) == sorted(
                f"https://writer-{j}.example/section-{i}/feed" for j in owners
            )
            assert AuthorArticle.objects.filter(catalog_item=item).count() == len(owners)


@pytest.mark.django_db
@pytest.mark.parametrize("batch", [1, 2, 4])
@pytest.mark.parametrize("reverse", [False, True])
def test_interrupted_backfill_restores_exactly_the_missing_sources(monkeypatch, batch, reverse):
    monkeypatch.setattr(BACKFILL, "BACKFILL_BATCH_SIZE", batch)
    writers = [_author(i) for i in range(3)]
    rows = []
    expected = {}
    for n in range(5):
        url, key = canonicalize_url(f"https://publisher.example/essays/shared-{n}")
        expected[url] = writers[: 1 + n % 3]
        for author in expected[url]:
            rows.append(
                AuthorArticle(
                    author=author,
                    canonical_url=url,
                    url_hash=key,
                    title=f"Shared report {n}",
                    source_domain="publisher.example",
                )
            )
    AuthorArticle.objects.bulk_create(rows[::-1] if reverse else rows)
    # Model loss of a worker after links commit, before the evidence write.
    with patch.object(BACKFILL, "upsert_evidence", side_effect=TimeoutError):
        with CaptureQueriesContext(connection) as queries, pytest.raises(TimeoutError):
            BACKFILL.backfill_author_catalog(apps, None)
    if connection.features.has_select_for_update:
        locked = [q["sql"] for q in queries if "FOR UPDATE" in q["sql"]]
        for table in (CatalogItem._meta.db_table, CanonicalArticle._meta.db_table):
            assert sum(table in sql for sql in locked) >= (len(expected) + batch - 1) // batch
    assert not AuthorArticle.objects.filter(catalog_item=None).exists()
    assert not ArticleDiscoveryEvidence.objects.exists()
    links = list(
        AuthorArticle.objects.order_by("id").values_list(
            "id", "catalog_item_id", "canonical_article_id"
        )
    )

    for _ in range(2):
        REPAIR.reconcile_author_catalog_provenance(apps, None)
        assert (
            list(
                AuthorArticle.objects.order_by("id").values_list(
                    "id", "catalog_item_id", "canonical_article_id"
                )
            )
            == links
        )
        for url, owners in expected.items():
            item = CatalogItem.objects.get(canonical_url=url)
            names = sorted(author.display_name for author in owners)
            assert sorted(a["name"] for a in item.authors) == names
            evidence = ArticleDiscoveryEvidence.objects.filter(catalog_item=item)
            assert sorted(evidence.values_list("evidence_url", flat=True)) == sorted(
                author.feed_url for author in owners
            )
            publications = AuthorArticle.objects.filter(catalog_item=item)
            assert publications.values("canonical_article_id").distinct().count() == 1
            assert sorted(publications.first().canonical_article.authors) == names

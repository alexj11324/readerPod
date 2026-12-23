"""Tests for audited, idempotent explicit-slug Discover source enrollment CLI."""

from __future__ import annotations

import json
import re
from io import StringIO
from pathlib import Path

import pytest
from django.core.management import call_command
from django.core.management.base import CommandError

from apps.discovery import metadata_policy
from apps.discovery.management.commands.enroll_discover_sources import (
    ENROLLABLE_DISCOVER_SOURCES,
    ENROLLMENT_POLICY_VERSION,
)
from apps.discovery.models import DiscoverRecommendationSnapshot, DiscoverySource

pytestmark = pytest.mark.django_db

NINE_INDEX_SLUGS = (
    "index-reuters",
    "index-ap",
    "index-barrons",
    "index-cnn",
    "index-foreign-policy",
    "index-politico",
    "index-caixin-global",
    "index-la-times",
    "index-globe-mail",
)


def _run_cli(*args: str) -> dict:
    out = StringIO()
    call_command("enroll_discover_sources", *args, stdout=out)
    return json.loads(out.getvalue())


def test_dry_run_previews_without_database_mutations():
    report = _run_cli(
        "--slugs",
        ",".join([*NINE_INDEX_SLUGS, "the-economist", "nature"]),
        "--dry-run",
    )
    assert report["mode"] == "dry_run"
    assert report["audit_snapshot_id"] is None
    assert report["counts"] == {
        "created": 0,
        "would_create": 11,
        "already_active": 0,
        "refused_inactive": 0,
        "refused_withdrawn": 0,
    }
    assert DiscoverySource.objects.count() == 0
    assert (
        DiscoverRecommendationSnapshot.objects.filter(
            policy_version=ENROLLMENT_POLICY_VERSION
        ).count()
        == 0
    )


def test_apply_enrolls_explicit_slugs_idempotently_with_audit_record():
    with pytest.raises(CommandError, match="invalid_actor"):
        _run_cli("--slugs", "index-reuters", "--apply", "--change-id", "CHG-2026-12-23-01")

    with pytest.raises(CommandError, match="invalid_change_id"):
        _run_cli("--slugs", "index-reuters", "--apply", "--actor", "ops:alex")

    first = _run_cli(
        "--slugs",
        ",".join([*NINE_INDEX_SLUGS, "the-economist", "nature"]),
        "--apply",
        "--actor",
        "ops:alex",
        "--change-id",
        "CHG-2026-12-23-ENROLL-01",
    )
    assert first["mode"] == "apply"
    assert first["counts"]["created"] == 11
    assert first["counts"]["already_active"] == 0
    assert first["audit_snapshot_id"] is not None
    assert DiscoverySource.objects.count() == 11

    reuters = DiscoverySource.objects.get(
        feed_url=ENROLLABLE_DISCOVER_SOURCES["index-reuters"].feed_url
    )
    assert reuters.is_active is True
    assert reuters.is_withdrawn is False
    assert reuters.source_kind == DiscoverySource.SourceKind.CURATED_LIST
    assert reuters.source_category == DiscoverySource.SourceCategory.CROSS_MEDIA_CURATED
    assert reuters.discovery_method == "curated_directory"
    assert reuters.feed_verified_at is not None

    economist = DiscoverySource.objects.get(
        feed_url=ENROLLABLE_DISCOVER_SOURCES["the-economist"].feed_url
    )
    assert economist.is_active is True
    assert economist.is_withdrawn is False
    assert economist.source_kind == DiscoverySource.SourceKind.RSS
    assert economist.source_category == DiscoverySource.SourceCategory.TRADITIONAL_MEDIA
    assert economist.feed_verified_at is not None

    audit = DiscoverRecommendationSnapshot.objects.get(pk=first["audit_snapshot_id"])
    assert audit.user is None
    assert audit.policy_version == ENROLLMENT_POLICY_VERSION
    assert audit.payload_json["actor"] == "ops:alex"
    assert audit.payload_json["change_id"] == "CHG-2026-12-23-ENROLL-01"

    # Re-applying the exact same slugs is strictly idempotent
    second = _run_cli(
        "--slugs",
        ",".join([*NINE_INDEX_SLUGS, "the-economist", "nature"]),
        "--apply",
        "--actor",
        "ops:alex",
        "--change-id",
        "CHG-2026-12-23-ENROLL-02",
    )
    assert second["counts"]["created"] == 0
    assert second["counts"]["already_active"] == 11
    assert DiscoverySource.objects.count() == 11


@pytest.mark.parametrize(
    "blocked_slug",
    [
        "ft-technology",
        "washington-post-business",
        "wsj-technology",
        "wsj-world",
        "wsj-markets",
    ],
)
def test_refuses_owner_paywall_held_domains_before_any_write(blocked_slug):
    with pytest.raises(CommandError, match="owner_paywall_held"):
        _run_cli(
            "--slugs",
            f"index-reuters,{blocked_slug}",
            "--apply",
            "--actor",
            "ops:alex",
            "--change-id",
            "CHG-2026-12-23-REFUSE-01",
        )
    assert DiscoverySource.objects.count() == 0


def test_refuses_dynamic_owner_paywall_blocklist_inactive_registry_and_unknown_slug(monkeypatch):
    monkeypatch.setattr(
        metadata_policy,
        "DISCOVER_OWNER_PAYWALL_DOMAINS",
        frozenset({"reuters.com"}),
    )
    with pytest.raises(CommandError, match="owner_paywall_held"):
        _run_cli("--slugs", "index-reuters", "--dry-run")

    monkeypatch.setattr(
        metadata_policy,
        "DISCOVER_OWNER_PAYWALL_DOMAINS",
        frozenset({"ft.com", "washingtonpost.com", "wsj.com"}),
    )
    monkeypatch.setenv("EXTRACTION_DOMAIN_BLOCKLIST", "economist.com")
    with pytest.raises(CommandError, match="extraction_blocklisted"):
        _run_cli("--slugs", "the-economist", "--dry-run")

    with pytest.raises(CommandError, match="source_inactive_in_registry"):
        _run_cli("--slugs", "venturebeat", "--dry-run")

    with pytest.raises(CommandError, match="unknown_slug"):
        _run_cli("--slugs", "nonexistent-slug", "--dry-run")

    assert DiscoverySource.objects.count() == 0


def test_strictly_refuses_to_mutate_existing_inactive_or_withdrawn_rows():
    fortune_def = ENROLLABLE_DISCOVER_SOURCES["fortune"]
    nature_def = ENROLLABLE_DISCOVER_SOURCES["nature"]
    ars_def = ENROLLABLE_DISCOVER_SOURCES["ars-technica"]

    paused_row = DiscoverySource.objects.create(
        name="Paused Fortune",
        feed_url=fortune_def.feed_url.rstrip("/"),  # Trailing-slash variant still matches
        site_domain=fortune_def.site_domain,
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
        is_active=False,
        is_withdrawn=False,
        discovery_method="edge_discover_v2",
    )
    withdrawn_row = DiscoverySource.objects.create(
        name="Withdrawn Nature",
        feed_url=nature_def.feed_url,
        site_domain=nature_def.site_domain,
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
        is_active=True,
        is_withdrawn=True,
        discovery_method="edge_discover_v2",
    )
    paused_updated_before = paused_row.updated_at
    withdrawn_updated_before = withdrawn_row.updated_at

    dry = _run_cli("--slugs", "fortune,nature,ars-technica", "--dry-run")
    assert dry["counts"]["refused_inactive"] == 1
    assert dry["counts"]["refused_withdrawn"] == 1
    assert dry["counts"]["would_create"] == 1

    applied = _run_cli(
        "--slugs",
        "fortune,nature,ars-technica",
        "--apply",
        "--actor",
        "ops:alex",
        "--change-id",
        "CHG-2026-12-23-SAFE-01",
    )
    assert applied["counts"]["refused_inactive"] == 1
    assert applied["counts"]["refused_withdrawn"] == 1
    assert applied["counts"]["created"] == 1

    paused_row.refresh_from_db()
    withdrawn_row.refresh_from_db()
    assert paused_row.is_active is False
    assert paused_row.is_withdrawn is False
    assert paused_row.updated_at == paused_updated_before
    assert withdrawn_row.is_active is True
    assert withdrawn_row.is_withdrawn is True
    assert withdrawn_row.updated_at == withdrawn_updated_before

    created_ars = DiscoverySource.objects.get(feed_url=ars_def.feed_url)
    assert created_ars.is_active is True
    assert created_ars.is_withdrawn is False


def test_registry_parity_with_worker_publisher_feeds_and_publication_indexes():
    repo_root = Path(__file__).resolve().parents[4]
    pub_feeds_src = (repo_root / "infra/workers/publisher-feeds.ts").read_text(encoding="utf-8")
    pub_index_src = (repo_root / "infra/workers/publication-index.ts").read_text(encoding="utf-8")

    worker_feeds = {}
    for match in re.finditer(
        r'publisher\(\s*"([^"]+)"\s*,\s*"[^"]+"\s*,\s*"([^"]+)"\s*,\s*"([^"]+)"',
        pub_feeds_src,
    ):
        slug, domain, feed_url = match.groups()
        worker_feeds[slug] = (domain, feed_url)

    worker_indexes = {}
    for match in re.finditer(
        r'indexed\(\s*"([^"]+)"\s*,\s*"[^"]+"\s*,\s*"([^"]+)"\s*,\s*"[^"]+"(?:\s*,\s*(\w+))?\s*\)',
        pub_index_src,
    ):
        raw_slug, domain, primary = match.groups()
        feed_url = (
            f"https://www.bing.com/news/search?q=site%3A{domain}&format=rss"
            if primary == "bing"
            else f"https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor={domain}&limit=50"
        )
        worker_indexes[f"index-{raw_slug}"] = (domain, feed_url)

    expected = {**worker_feeds, **worker_indexes}
    actual = {
        slug: (entry.site_domain, entry.feed_url)
        for slug, entry in ENROLLABLE_DISCOVER_SOURCES.items()
    }
    assert actual == expected

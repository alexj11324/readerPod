"""Deterministic seeded property-based regression tests for Discover feed refresh perf (#697).

Permanently locks out:
- Redundant `DiscoverRecommendationSnapshot` writes on repeated refreshes within TTL.
- Stale snapshot cache serving outdated `dismissed_article_urls` after `submit_feedback` invalidation.
- Multiple `UserDiscoveryFeedback` table scans per `build_discover_feed` request.
- Any `CanonicalArticle.content_json` fetch during Discover feed refreshes.
"""

from __future__ import annotations

import hashlib
import random
from datetime import timedelta

import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery import service as discovery_service
from apps.discovery.models import (
    CatalogItem,
    DiscoverRecommendationSnapshot,
    DiscoverySource,
    UserDiscoveryFeedback,
    UserPreference,
)
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db

SEED = 20261219


def _non_savepoint_sql(ctx: CaptureQueriesContext) -> list[str]:
    return [
        q["sql"]
        for q in ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]


def test_discover_feed_snapshot_cache_invalidation_and_single_feedback_scan_properties():
    """Over randomized dismissal sequences: cache skips redundant writes and invalidates immediately."""
    rng = random.Random(SEED)
    now = timezone.now().replace(microsecond=0)

    user = UserProfile.objects.create(
        clerk_user_id="prop_discover_refresh_user",
        email="prop.discover.refresh@example.org",
    )
    UserPreference.objects.create(
        user=user,
        personalization_enabled=True,
        preferred_topics=["ai", "engineering"],
    )
    src = DiscoverySource.objects.create(
        name="Prop Discover Source",
        feed_url="https://prop-discover.example.org/rss.xml",
        site_domain="prop-discover.example.org",
    )

    items: list[CatalogItem] = []
    for idx in range(12):
        url = f"https://prop-discover.example.org/essays/{idx}"
        url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
        article = CanonicalArticle.objects.create(
            canonical_url=url,
            url_hash=url_hash,
            visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
            access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
            source_domain="prop-discover.example.org",
            title=f"Discover Essay {idx}",
            word_count=1200,
            published_at=now - timedelta(hours=idx + 1),
            content_json={
                "schema_version": 1,
                "blocks": [{"locator_id": "b1", "plain_text": "Large body " * 128}],
            },
        )
        items.append(
            CatalogItem.objects.create(
                article=article,
                source=src,
                canonical_url=url,
                url_hash=url_hash,
                title=article.title,
                source_name=src.name,
                source_domain=article.source_domain,
                topics=["ai", "engineering"],
                published_at=article.published_at,
                discovered_at=now - timedelta(hours=idx + 1),
                quality_score=0.9 - idx * 0.02,
            )
        )

    dismissed_urls: set[str] = set()
    candidates = list(items)
    rng.shuffle(candidates)

    for step_idx in range(6):
        # First call after state change: persists snapshot once, scans feedback once, 0 content_json.
        with CaptureQueriesContext(connection) as cold_ctx:
            cold_feed = discovery_service.build_discover_feed(
                user=user, limit_per_section=5, now=now
            )

        cold_sql = [sql.lower() for sql in _non_savepoint_sql(cold_ctx)]
        assert not any("content_json" in sql for sql in cold_sql)
        assert sum(1 for sql in cold_sql if "discovery_user_feedback" in sql) == 1
        assert sum(1 for sql in cold_sql if "discovery_recommendation_snapshot" in sql) == 1
        assert set(cold_feed["dismissed_article_urls"]) == dismissed_urls

        # Second identical call within TTL: zero snapshot writes, still single feedback scan.
        with CaptureQueriesContext(connection) as warm_ctx:
            warm_feed = discovery_service.build_discover_feed(
                user=user, limit_per_section=5, now=now
            )

        warm_sql = [sql.lower() for sql in _non_savepoint_sql(warm_ctx)]
        assert not any("content_json" in sql for sql in warm_sql)
        assert sum(1 for sql in warm_sql if "discovery_user_feedback" in sql) == 1
        assert sum(1 for sql in warm_sql if "discovery_recommendation_snapshot" in sql) == 0
        assert set(warm_feed["dismissed_article_urls"]) == dismissed_urls

        # Dismiss a randomized new item -> invalidates both DB snapshot and in-process cache.
        target_item = candidates[step_idx]
        discovery_service.submit_feedback(
            user=user,
            action="not_interested",
            target_type=UserDiscoveryFeedback.TargetType.ARTICLE,
            target_value=str(target_item.id),
        )
        dismissed_urls.add(target_item.canonical_url)
        assert DiscoverRecommendationSnapshot.objects.filter(
            user=user, is_invalidated=False
        ).count() == 0

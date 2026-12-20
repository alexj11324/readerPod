"""Deterministic seeded property-based regression tests for Zone A directory authority (#693, #697).

Permanently locks out:
- Exposure of unhealthy (`consecutive_failures >= 3`), withdrawn (`is_withdrawn=True`),
  inactive (`is_active=False`), unsafe/SSRF, or non-subscribable sources (including alias groups).
- Exposure of `identity_conflict=True` authors or authors whose feed is blocked.
- Out-of-bounds `authority_score` (must stay strictly in `[0.0, 100.0]`) or `avg_quality_score`
  (must stay strictly in `[0.0, 1.0]` when non-null).
- Anonymous subscriber threshold leaks (`active_subscribers` must ALWAYS be `None` when `< 2`).
- Any user PII (emails, Clerk IDs, user UUIDs, private feed query tokens) leaking into Zone A JSON.
- Non-monotonic ordering (`authority_score DESC, recent_posts_7d DESC, recent_posts_30d DESC`).
- Regression of `#697` SQL optimizations (indexed PublisherProfile lookup without `LOWER()`,
  consolidated CatalogItem scans, bounded O(1) total SQL count, zero `content_json` fetch).
"""

from __future__ import annotations

import hashlib
import math
import random
from datetime import timedelta

import pytest
from django.db import connection
from django.test import Client
from django.test.utils import CaptureQueriesContext
from django.utils import timezone

from apps.accounts.models import UserProfile
from apps.discovery.directory_authority import (
    MAX_HEALTHY_CONSECUTIVE_FAILURES,
    MIN_ANONYMOUS_SUBSCRIBERS,
    SOURCE_TOPICS_SAMPLE_LIMIT,
    _canonical_feed_key,
)
from apps.discovery.models import (
    ArticleDecision,
    AuthorArticle,
    AuthorIdentity,
    AuthorProfile,
    CatalogItem,
    DiscoverySource,
    ExternalTrendSignal,
    PlatformEngagementSignal,
    PublisherProfile,
)
from apps.ingestion.models import FeedSource, FeedSubscription
from apps.library.models import CanonicalArticle

pytestmark = pytest.mark.django_db

SEED = 20261219
WORKER_SECRET = "prop-directory-authority-secret"
AUTH_KWARGS = {"HTTP_X_WORKER_SECRET": WORKER_SECRET}

TOPIC_POOL = (
    "ai",
    "databases",
    "engineering",
    "science",
    "finance",
    "design",
    "news",
    "culture",
    "podcasts",
)
LANG_POOL = ("en", "zh-CN", "zh-TW", "ja", "ko", "fr", "de", "")


def _non_savepoint_sql(ctx: CaptureQueriesContext) -> list[str]:
    return [
        q["sql"]
        for q in ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]


@pytest.fixture
def authority_client(monkeypatch, db) -> Client:
    monkeypatch.setenv("WORKER_SHARED_SECRET", WORKER_SECRET)
    return Client()


def _reset_tables() -> None:
    ExternalTrendSignal.objects.all().delete()
    PlatformEngagementSignal.objects.all().delete()
    ArticleDecision.objects.all().delete()
    AuthorArticle.objects.all().delete()
    AuthorIdentity.objects.all().delete()
    AuthorProfile.objects.all().delete()
    CatalogItem.objects.all().delete()
    DiscoverySource.objects.all().delete()
    PublisherProfile.objects.all().delete()
    FeedSubscription.objects.all().delete()
    FeedSource.objects.all().delete()
    CanonicalArticle.objects.all().delete()
    UserProfile.objects.all().delete()


def _create_catalog_item(
    *,
    source: DiscoverySource,
    url: str,
    domain: str,
    title: str,
    published_at,
    discovered_at,
    quality_score: float | None,
    detected_language: str,
    topics: list[str],
    visibility_zone: str = CanonicalArticle.VisibilityZone.PUBLIC,
    owner_user: UserProfile | None = None,
    is_suppressed: bool = False,
    is_dead_link: bool = False,
    triage_action: str = CatalogItem.TriageAction.PASS,
    rights_state: str = CatalogItem.RightsState.METADATA_ONLY,
) -> CatalogItem:
    url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
    article = CanonicalArticle.objects.create(
        canonical_url=url,
        url_hash=url_hash,
        visibility_zone=visibility_zone,
        owner_user=owner_user,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
        source_domain=domain,
        title=title,
        detected_language=detected_language or "en",
        published_at=published_at,
        content_json={
            "schema_version": 1,
            "blocks": [{"locator_id": "b1", "plain_text": "Large body " * 64}],
        },
    )
    return CatalogItem.objects.create(
        article=article,
        source=source,
        canonical_url=url,
        url_hash=url_hash,
        title=title,
        source_name=source.name,
        source_domain=domain,
        detected_language=detected_language,
        topics=topics,
        published_at=published_at,
        discovered_at=discovered_at,
        quality_score=quality_score,
        rights_state=rights_state,
        triage_action=triage_action,
        is_suppressed=is_suppressed,
        is_dead_link=is_dead_link,
    )


def test_directory_authority_invariants_across_randomized_datasets_properties(authority_client):
    """Fuzz DiscoverySource, CatalogItem, PublisherProfile, AuthorProfile, and FeedSubscriptions."""
    rng = random.Random(SEED)
    now = timezone.now().replace(microsecond=0)

    for trial_id in range(6):
        _reset_tables()

        # 1. Seed users with distinct PII markers that MUST NEVER appear in serialized JSON.
        users = [
            UserProfile.objects.create(
                clerk_user_id=f"clerk_pii_trial{trial_id}_u{u_idx}",
                email=f"secret.pii.t{trial_id}.u{u_idx}@private.readerpod.test",
            )
            for u_idx in range(6)
        ]
        pii_tokens: list[str] = []
        for u in users:
            pii_tokens.extend([u.clerk_user_id, u.email, str(u.id)])

        blocked_feed_keys: set[str] = set()
        expected_active_subs_by_key: dict[str, int] = {}
        disallowed_source_keys: set[str] = set()
        conflict_author_ids: set[str] = set()
        zero_article_author_ids: set[str] = set()
        blocked_author_ids: set[str] = set()

        # 2. Seed randomized DiscoverySources (including failing, withdrawn, inactive, and aliases).
        num_sources = rng.randint(12, 22)
        created_sources: list[tuple[DiscoverySource, str, str]] = []

        for s_idx in range(num_sources):
            domain = f"pub-t{trial_id}-s{s_idx}.example.org"
            feed_url = (
                f"rsshub://sspai/t{trial_id}-s{s_idx}"
                if rng.random() < 0.15
                else f"https://{domain}/feed.xml"
            )
            feed_key = _canonical_feed_key(feed_url)

            consecutive_failures = rng.randint(0, 10)
            is_active = rng.random() < 0.78
            is_withdrawn = rng.random() < 0.18
            source_kind = rng.choice(
                [
                    DiscoverySource.SourceKind.RSS,
                    DiscoverySource.SourceKind.RSS,
                    DiscoverySource.SourceKind.RSS,
                    DiscoverySource.SourceKind.SUBSTACK_CURATED,
                    DiscoverySource.SourceKind.HN_API,
                    DiscoverySource.SourceKind.EDITORIAL_SEED,
                ]
            )
            src = DiscoverySource.objects.create(
                name=f"Source T{trial_id} #{s_idx}",
                feed_url=feed_url,
                site_domain=domain,
                source_kind=source_kind,
                source_category=DiscoverySource.SourceCategory.INDEPENDENT_BLOG,
                default_topics=rng.sample(TOPIC_POOL, k=rng.randint(0, 3)),
                language_hint=rng.choice(LANG_POOL),
                is_active=is_active,
                is_withdrawn=is_withdrawn,
                consecutive_failures=consecutive_failures,
            )
            created_sources.append((src, feed_key, domain))

            is_non_subscribable = source_kind in {
                DiscoverySource.SourceKind.HN_API,
                DiscoverySource.SourceKind.EDITORIAL_SEED,
                DiscoverySource.SourceKind.PODCAST_CHART,
                DiscoverySource.SourceKind.X_RANKING_FEED,
            }
            if is_non_subscribable:
                disallowed_source_keys.add(feed_key)
            elif (
                consecutive_failures >= MAX_HEALTHY_CONSECUTIVE_FAILURES
                or is_withdrawn
                or not is_active
            ):
                blocked_feed_keys.add(feed_key)

            # Seed matching PublisherProfile (randomly with or without www. prefix, plus safe/unsafe icon URLs).
            if rng.random() < 0.65 and not feed_url.startswith("rsshub://"):
                stored_dom = f"www.{domain}" if rng.random() < 0.4 else domain
                logo_choice = rng.choice(
                    [
                        "",
                        f"https://cdn.{domain}/icon.png",
                        "http://127.0.0.1/ssrf.png",
                        "http://insecure.example.org/icon.png",
                        "javascript:alert(1)",
                    ]
                )
                PublisherProfile.objects.create(
                    domain=stored_dom,
                    display_name=f"Publisher T{trial_id} #{s_idx}",
                    brand_description=f"Editorial essays from {domain}.",
                    is_multi_author=rng.random() < 0.5,
                    logo_source_url=logo_choice,
                )

            # Seed randomized CatalogItems (0..4 per source) with null/valid/out-of-range scores.
            for item_idx in range(rng.randint(0, 4)):
                age_days = rng.choice([0, 2, 5, 12, 25, 45, 75])
                pub_at = None if rng.random() < 0.15 else now - timedelta(days=age_days)
                disc_at = now - timedelta(days=age_days)
                q_score = rng.choice([None, None, 0.0, 0.35, 0.72, 0.95, 1.0, -0.2, 1.4])
                ci = _create_catalog_item(
                    source=src,
                    url=f"https://{domain}/p/{trial_id}-{s_idx}-{item_idx}",
                    domain=domain,
                    title=f"Item {s_idx}-{item_idx}",
                    published_at=pub_at,
                    discovered_at=disc_at,
                    quality_score=q_score,
                    detected_language=rng.choice(LANG_POOL),
                    topics=rng.sample(TOPIC_POOL, k=rng.randint(0, 2)),
                    is_suppressed=rng.random() < 0.12,
                    is_dead_link=rng.random() < 0.1,
                    triage_action=(
                        CatalogItem.TriageAction.SUPPRESS_FROM_DISCOVER
                        if rng.random() < 0.1
                        else CatalogItem.TriageAction.PASS
                    ),
                    rights_state=rng.choice(
                        [
                            CatalogItem.RightsState.METADATA_ONLY,
                            CatalogItem.RightsState.METADATA_ONLY,
                            CatalogItem.RightsState.PUBLIC_OR_LICENSED_FULL,
                            CatalogItem.RightsState.WITHDRAWN,
                            CatalogItem.RightsState.AUTHORIZED_PRIVATE_FULL,
                        ]
                    ),
                )
                if q_score is None and rng.random() < 0.6:
                    ArticleDecision.objects.create(
                        catalog_item=ci,
                        idempotency_key=f"dec-{trial_id}-{s_idx}-{item_idx}",
                        content_hash="a" * 64,
                        evidence_hash="b" * 64,
                        composite_score=rng.choice([0.2, 0.85, 1.25]),
                        status=rng.choice(
                            [
                                ArticleDecision.DecisionStatus.COMPLETED,
                                ArticleDecision.DecisionStatus.FAILED,
                            ]
                        ),
                    )
                if rng.random() < 0.2:
                    ExternalTrendSignal.objects.create(
                        catalog_item=ci,
                        provider="hacker_news",
                        external_item_id=f"hn-{trial_id}-{s_idx}-{item_idx}",
                        external_score=rng.randint(50, 900),
                        captured_at=now - timedelta(days=rng.randint(0, 25)),
                    )

            # Attach FeedSource + 0..5 FeedSubscriptions (mixing ACTIVE / PAUSED / ERROR).
            if not is_non_subscribable and rng.random() < 0.7:
                fs_failures = rng.randint(0, 6)
                fs = FeedSource.objects.create(
                    canonical_feed_url=feed_url,
                    title=f"FeedSource {s_idx}",
                    site_url=f"https://{domain}",
                    consecutive_failures=fs_failures,
                )
                sub_total = rng.randint(0, 5)
                active_cnt = 0
                for sub_user in rng.sample(users, k=sub_total):
                    status = rng.choice(
                        [
                            FeedSubscription.Status.ACTIVE,
                            FeedSubscription.Status.ACTIVE,
                            FeedSubscription.Status.PAUSED,
                            FeedSubscription.Status.ERROR,
                        ]
                    )
                    FeedSubscription.objects.create(user=sub_user, feed=fs, status=status)
                    if status == FeedSubscription.Status.ACTIVE:
                        active_cnt += 1
                if fs_failures < MAX_HEALTHY_CONSECUTIVE_FAILURES:
                    expected_active_subs_by_key[feed_key] = active_cnt

        # 3. Always inject an alias-conflict pair (one healthy http, one withdrawn https) -> MUST fail closed!
        alias_domain = f"alias-blocked-t{trial_id}.example.org"
        DiscoverySource.objects.create(
            name="Alias Healthy",
            feed_url=f"http://{alias_domain}/rss.xml",
            site_domain=alias_domain,
            is_active=True,
            is_withdrawn=False,
            consecutive_failures=0,
        )
        DiscoverySource.objects.create(
            name="Alias Withdrawn",
            feed_url=f"https://www.{alias_domain}/rss.xml",
            site_domain=alias_domain,
            is_active=True,
            is_withdrawn=True,
            consecutive_failures=0,
        )
        blocked_feed_keys.add(_canonical_feed_key(f"https://{alias_domain}/rss.xml"))

        # 4. Always inject unsafe SSRF DiscoverySources -> MUST NEVER be exposed!
        for bad_idx, bad_feed in enumerate(
            (
                f"http://127.0.0.1/t{trial_id}-0.xml",
                f"http://[::1]/t{trial_id}-1.xml",
                f"http://169.254.169.254/t{trial_id}-2.xml",
            )
        ):
            DiscoverySource.objects.create(
                name=f"Unsafe SSRF {bad_idx}",
                feed_url=bad_feed,
                site_domain="internal.invalid",
                is_active=True,
                is_withdrawn=False,
                consecutive_failures=0,
            )
            disallowed_source_keys.add(_canonical_feed_key(bad_feed))

        # 5. Seed community-only FeedSources (including <2 subs, failing, and private-token URLs).
        for c_idx in range(4):
            secret_tok = f"secret_tok_t{trial_id}_{c_idx}"
            has_private_token = c_idx == 0
            c_url = (
                f"https://comm-t{trial_id}-{c_idx}.example.org/feed.xml?token={secret_tok}"
                if has_private_token
                else f"https://comm-t{trial_id}-{c_idx}.example.org/feed.xml"
            )
            if has_private_token:
                pii_tokens.append(secret_tok)
                disallowed_source_keys.add(_canonical_feed_key(c_url))

            fs_fail = rng.choice([0, 0, 2, 3, 5])
            fs = FeedSource.objects.create(
                canonical_feed_url=c_url,
                title=f"Community Feed {c_idx}",
                site_url=f"https://comm-t{trial_id}-{c_idx}.example.org",
                consecutive_failures=fs_fail,
            )
            active_cnt = rng.randint(0, 5)
            for sub_user in rng.sample(users, k=active_cnt):
                FeedSubscription.objects.create(
                    user=sub_user,
                    feed=fs,
                    status=FeedSubscription.Status.ACTIVE,
                )
            c_key = _canonical_feed_key(c_url)
            if fs_fail >= MAX_HEALTHY_CONSECUTIVE_FAILURES or active_cnt < MIN_ANONYMOUS_SUBSCRIBERS:
                disallowed_source_keys.add(c_key)
            elif not has_private_token:
                expected_active_subs_by_key[c_key] = active_cnt

        # 6. Seed randomized AuthorProfiles (mixing identity_conflict, article_count=0, blocked feeds).
        blocked_feed_sample = next(iter(blocked_feed_keys), None)
        for a_idx in range(rng.randint(6, 12)):
            a_dom = f"writer-t{trial_id}-{a_idx}.example.org"
            use_blocked_feed = (a_idx == 0 and blocked_feed_sample is not None)
            a_feed = f"https://{alias_domain}/rss.xml" if use_blocked_feed else f"https://{a_dom}/feed.xml"
            identity_conflict = rng.random() < 0.35
            article_count = rng.choice([0, 1, 3, 12, 30])

            avatar_choice = rng.choice(
                [
                    "",
                    f"https://cdn.{a_dom}/avatar.jpg",
                    "http://127.0.0.1/avatar.jpg",
                    "http://insecure.example.org/avatar.jpg",
                    "javascript:alert(1)",
                ]
            )
            author = AuthorProfile.objects.create(
                display_name=f"Writer T{trial_id} #{a_idx}",
                normalized_name=f"writer t{trial_id} #{a_idx}",
                primary_domain=a_dom,
                feed_url=a_feed,
                avatar_source_url=avatar_choice,
                identity_conflict=identity_conflict,
                article_count=article_count,
                verified_at=now - timedelta(days=5) if rng.random() < 0.5 else None,
            )
            if identity_conflict:
                conflict_author_ids.add(str(author.id))
            if article_count == 0:
                zero_article_author_ids.add(str(author.id))
            if use_blocked_feed:
                blocked_author_ids.add(str(author.id))

            if article_count > 0:
                for aa_idx in range(rng.randint(1, 3)):
                    aa_url = f"https://{a_dom}/essays/{aa_idx}"
                    AuthorArticle.objects.create(
                        author=author,
                        canonical_url=aa_url,
                        url_hash=hashlib.sha256(aa_url.encode("utf-8")).hexdigest(),
                        title=f"Essay {aa_idx}",
                        source_domain=a_dom,
                        source_name=author.display_name,
                        published_at=now - timedelta(days=rng.choice([1, 7, 20, 60])),
                    )
            if rng.random() < 0.3:
                AuthorIdentity.objects.create(
                    author=author,
                    domain=a_dom,
                    platform="web",
                    feed_url=a_feed,
                    verified_at=now - timedelta(days=1),
                )

        # --- Invoke mounted GET /v1/discover/catalog/directory-authority under SQL capture ---
        with CaptureQueriesContext(connection) as ctx:
            resp = authority_client.get(
                "/v1/discover/catalog/directory-authority?limit=500&writers_limit=200",
                **AUTH_KWARGS,
            )

        assert resp.status_code == 200, resp.content
        raw_json = resp.content.decode("utf-8")
        body = resp.json()
        sources = body["sources"]
        writers = body["writers"]

        # Invariant A: Zero PII or private query tokens anywhere in serialized JSON.
        for token in pii_tokens:
            assert token not in raw_json, f"PII/secret token leaked into Zone A JSON: {token}"

        # Invariant B: Excluded / failing / withdrawn / inactive / SSRF sources NEVER appear.
        returned_source_keys: list[str] = []
        for s in sources:
            s_key = _canonical_feed_key(s["feed_url"])
            returned_source_keys.append(s_key)
            assert s_key not in blocked_feed_keys, (
                f"Blocked/failing/withdrawn/inactive source exposed: {s['feed_url']}"
            )
            assert s_key not in disallowed_source_keys, (
                f"Disallowed/SSRF/private-token source exposed: {s['feed_url']}"
            )

            # Score bounds strictly within [0.0, 100.0] and avg_quality_score in [0.0, 1.0].
            score = s["authority_score"]
            assert isinstance(score, (int, float)) and math.isfinite(score)
            assert 0.0 <= score <= 100.0, f"authority_score out of bounds: {score}"
            if s["avg_quality_score"] is not None:
                assert 0.0 <= s["avg_quality_score"] <= 1.0
            assert not s["title"].lower().startswith(("http://", "https://", "unknown author"))
            if s["icon_url"] is not None:
                assert s["icon_url"].startswith("https://"), f"Non-HTTPS source icon_url leaked: {s['icon_url']}"
                assert "127.0.0.1" not in s["icon_url"] and "javascript:" not in s["icon_url"].lower()

            # active_subscribers MUST be None whenever < 2, and exact count when >= 2.
            subs_val = s["active_subscribers"]
            if subs_val is not None:
                assert isinstance(subs_val, int) and subs_val >= MIN_ANONYMOUS_SUBSCRIBERS
                assert subs_val == expected_active_subs_by_key.get(s_key)
            else:
                assert expected_active_subs_by_key.get(s_key, 0) < MIN_ANONYMOUS_SUBSCRIBERS

        # Zero duplicate canonical feed keys.
        assert len(returned_source_keys) == len(set(returned_source_keys))

        # Invariant C: Strictly monotonic source ordering (`authority_score DESC, recent_posts_7d DESC`).
        source_sort_keys = [
            (
                -s["authority_score"],
                -s["recent_posts_7d"],
                -s["recent_posts_30d"],
                s["site_domain"],
                s["feed_url"],
            )
            for s in sources
        ]
        assert source_sort_keys == sorted(source_sort_keys), (
            f"sources[] ordering violated monotonicity in trial={trial_id}"
        )
        for prev, curr in zip(sources, sources[1:], strict=False):
            assert (prev["authority_score"], prev["recent_posts_7d"]) >= (
                curr["authority_score"],
                curr["recent_posts_7d"],
            )

        # Invariant D: Excluded writers (identity_conflict=True, article_count=0, blocked feed) NEVER appear.
        returned_writer_ids: list[str] = []
        for w in writers:
            returned_writer_ids.append(w["id"])
            assert w["id"] not in conflict_author_ids, f"identity_conflict author leaked: {w}"
            assert w["id"] not in zero_article_author_ids, f"article_count=0 author leaked: {w}"
            assert w["id"] not in blocked_author_ids, f"Blocked-feed author leaked: {w}"
            assert _canonical_feed_key(w["feed_url"]) not in blocked_feed_keys
            assert isinstance(w["authority_score"], (int, float)) and math.isfinite(w["authority_score"])
            assert 0.0 <= w["authority_score"] <= 100.0
            assert not w["name"].lower().startswith(("http://", "https://", "unknown author"))
            if w["avatar_url"] is not None:
                assert w["avatar_url"].startswith("https://"), f"Non-HTTPS writer avatar_url leaked: {w['avatar_url']}"
                assert "127.0.0.1" not in w["avatar_url"] and "javascript:" not in w["avatar_url"].lower()

        assert len(returned_writer_ids) == len(set(returned_writer_ids))
        writer_sort_keys = [
            (
                -w["authority_score"],
                -w["recent_posts_30d"],
                -w["article_count"],
                w["name"].casefold(),
                w["id"],
            )
            for w in writers
        ]
        assert writer_sort_keys == sorted(writer_sort_keys)

        # Invariant E: #697 SQL efficiency guards (O(1) queries, indexed PublisherProfile, bounded CatalogItem scans).
        sql_list = [sql.lower() for sql in _non_savepoint_sql(ctx)]
        assert len(sql_list) <= 18, f"Expected O(1) SQL count <= 18, got {len(sql_list)}"
        assert not any("content_json" in sql for sql in sql_list)

        publisher_queries = [sql for sql in sql_list if "discovery_publisher_profile" in sql]
        assert len(publisher_queries) <= 1
        for p_sql in publisher_queries:
            assert "lower(" not in p_sql, f"PublisherProfile query regressed to LOWER(): {p_sql}"

        # Top-level CatalogItem scans stay consolidated to <= 2 (aggregate + bounded LIMIT 2000 topics);
        # ArticleDecision fallback subquery (when unscored 30d items exist) is bounded to <= 1.
        top_level_catalog_queries = [
            sql
            for sql in sql_list
            if 'from "discovery_catalog_item"' in sql
            and 'from "discovery_article_decision"' not in sql
        ]
        assert len(top_level_catalog_queries) <= 2, (
            f"Expected <= 2 consolidated CatalogItem queries, got {len(top_level_catalog_queries)}"
        )
        if len(top_level_catalog_queries) == 2:
            assert any(
                f"limit {SOURCE_TOPICS_SAMPLE_LIMIT}" in sql for sql in top_level_catalog_queries
            )
        article_decision_queries = [
            sql for sql in sql_list if 'from "discovery_article_decision"' in sql
        ]
        assert len(article_decision_queries) <= 2

        # Invariant F: Determinism on repeated identical request.
        resp_repeat = authority_client.get(
            "/v1/discover/catalog/directory-authority?limit=500&writers_limit=200",
            **AUTH_KWARGS,
        )
        assert resp_repeat.status_code == 200
        assert resp_repeat.json()["sources"] == sources
        assert resp_repeat.json()["writers"] == writers

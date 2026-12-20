"""Deterministic seeded property-based regression tests for library refresh & pagination (#697).

Permanently locks out:
- Cursor pagination gaps, duplicates, or ordering drift across randomized datasets, states,
  page sizes, and sort modes (`manual`, `date_added`, `length`, `publish_date`).
- SQL vs Python-filtered sort tie-breaker divergence on identical timestamps/orders.
- Unbounded SQL query fan-out (enforces O(1) SQL queries per page regardless of N).
- O(N) `CanonicalArticle.content_json` body transfer on list and detail endpoints.
"""

from __future__ import annotations

import base64
import hashlib
import json
import random
from datetime import UTC, datetime, timedelta
from urllib.parse import urlencode

import pytest
from django.db import connection
from django.test import Client
from django.test.utils import CaptureQueriesContext

from apps.accounts.auth import ClerkBearerAuth
from apps.accounts.models import UserProfile
from apps.library.api import READING_WPM
from apps.library.models import CanonicalArticle, LibraryItem

SEED = 20261219
STATES = (LibraryItem.State.QUEUE, LibraryItem.State.INBOX, LibraryItem.State.ARCHIVE)
SORT_MODES = ("manual", "date_added", "length", "publish_date")
TAG_POOL = ("systems", "ai", "longform", "design", "finance", "science")


def _non_savepoint_sql(ctx: CaptureQueriesContext) -> list[str]:
    return [
        q["sql"]
        for q in ctx.captured_queries
        if not q["sql"].lstrip().upper().startswith(("SAVEPOINT", "RELEASE SAVEPOINT"))
    ]


def _make_large_content_json(seed_idx: int) -> dict:
    # ~6 KB JSON body payload per article to ensure any accidental fetch is obvious.
    paragraph = f"Payload body text segment {seed_idx} " + ("longform prose content " * 40)
    return {
        "schema_version": 1,
        "blocks": [
            {
                "locator_id": f"blk_{seed_idx}_{blk_idx}",
                "block_type": "paragraph",
                "plain_text": paragraph,
            }
            for blk_idx in range(6)
        ],
    }


def _estimated_minutes(article: CanonicalArticle) -> float:
    if article.duration_seconds is not None:
        return article.duration_seconds / 60.0
    return article.word_count / float(READING_WPM)


def _reference_sort_key(item: LibraryItem, sort_mode: str) -> tuple:
    if sort_mode == "manual":
        return (not item.is_pinned, item.queue_order, -item.saved_at.timestamp(), item.id)
    if sort_mode == "date_added":
        return (not item.is_pinned, -item.saved_at.timestamp(), item.id)
    if sort_mode == "length":
        return (
            not item.is_pinned,
            _estimated_minutes(item.article),
            -item.saved_at.timestamp(),
            item.id,
        )
    if sort_mode == "publish_date":
        return (
            not item.is_pinned,
            item.article.published_at is None,
            -(item.article.published_at.timestamp()) if item.article.published_at else 0.0,
            -item.saved_at.timestamp(),
            item.id,
        )
    raise AssertionError(f"Unsupported sort_mode: {sort_mode}")


@pytest.fixture
def users(db):
    alice = UserProfile.objects.create(
        clerk_user_id="prop_lib_alice",
        email="prop.alice@example.com",
    )
    bob = UserProfile.objects.create(
        clerk_user_id="prop_lib_bob",
        email="prop.bob@example.com",
    )
    return {"alice": alice, "bob": bob}


@pytest.fixture
def auth_client(monkeypatch, users):
    token_map = {
        "tok-alice": users["alice"],
        "tok-bob": users["bob"],
    }

    def fake_authenticate(self, request, token: str):
        return token_map.get(token)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", fake_authenticate)
    return Client()


def _headers(token: str) -> dict[str, str]:
    return {"HTTP_AUTHORIZATION": f"Bearer {token}"}


def _seed_randomized_library(
    *,
    rng: random.Random,
    trial_id: int,
    item_count: int,
    alice: UserProfile,
    bob: UserProfile,
) -> list[LibraryItem]:
    """Create `item_count` randomized LibraryItems for Alice (plus Bob decoy rows)."""
    LibraryItem.objects.all().delete()
    CanonicalArticle.objects.all().delete()

    base_now = datetime(2026, 12, 19, 18, 0, 0, tzinfo=UTC)
    # Deliberately reuse a small pool of timestamps & queue orders so ties are heavily exercised.
    saved_at_pool = [base_now - timedelta(minutes=step * 7) for step in range(max(3, item_count // 3 + 1))]
    queue_order_pool = [float(step * 100) for step in range(max(3, item_count // 3 + 1))]
    published_pool: list[datetime | None] = [None] + [
        base_now - timedelta(days=days) for days in (1, 2, 5, 14, 30, 90)
    ]

    articles: list[CanonicalArticle] = []
    alice_items: list[LibraryItem] = []
    target_saved_at: list[datetime] = []

    for idx in range(item_count):
        url = f"https://prop-lib-{trial_id}.example.org/articles/{idx}"
        url_hash = hashlib.sha256(url.encode("utf-8")).hexdigest()
        is_private = rng.random() < 0.2
        use_duration = rng.random() < 0.3
        duration_seconds = rng.choice([0, 45, 180, 600, 1800]) if use_duration else None
        article = CanonicalArticle(
            source_type="podcast" if use_duration else rng.choice(["web", "x_post", "youtube"]),
            canonical_url=url,
            url_hash=url_hash,
            visibility_zone=(
                CanonicalArticle.VisibilityZone.PRIVATE
                if is_private
                else CanonicalArticle.VisibilityZone.PUBLIC
            ),
            owner_user=alice if is_private else None,
            source_domain=f"prop-lib-{trial_id}.example.org",
            title=f"Trial {trial_id} Essay {idx}",
            authors=[f"Writer {idx % 5}"],
            published_at=rng.choice(published_pool),
            word_count=rng.choice([0, 120, 450, 900, 1800, 3600]),
            duration_seconds=duration_seconds,
            content_json=_make_large_content_json(idx),
        )
        articles.append(article)

        tags = ["common", *sorted(rng.sample(TAG_POOL, k=rng.randint(0, 3)))]
        progress_ratio = rng.choice([0.0, 0.0, 0.35, 0.75, 1.0])
        item = LibraryItem(
            user=alice,
            article=article,
            state=rng.choice(STATES),
            queue_order=rng.choice(queue_order_pool),
            is_pinned=rng.random() < 0.25,
            is_favorite=rng.random() < 0.3,
            tags=tags,
            note=f"note-trial-{trial_id}-item-{idx}",
            progress_ratio=progress_ratio,
            read_completed=True if progress_ratio == 1.0 else (False if rng.random() < 0.5 else None),
        )
        alice_items.append(item)
        target_saved_at.append(rng.choice(saved_at_pool))

    # Add decoy private & public articles for Bob to prove cross-user isolation holds on every page.
    bob_articles: list[CanonicalArticle] = []
    bob_items: list[LibraryItem] = []
    for decoy_idx in range(3):
        decoy_url = f"https://bob-decoy-{trial_id}.example.org/p/{decoy_idx}"
        decoy_hash = hashlib.sha256(decoy_url.encode("utf-8")).hexdigest()
        decoy_article = CanonicalArticle(
            source_type="web",
            canonical_url=decoy_url,
            url_hash=decoy_hash,
            visibility_zone=CanonicalArticle.VisibilityZone.PRIVATE,
            owner_user=bob,
            source_domain=f"bob-decoy-{trial_id}.example.org",
            title=f"Bob Private {decoy_idx}",
            word_count=600,
            content_json=_make_large_content_json(900 + decoy_idx),
        )
        bob_articles.append(decoy_article)
        bob_items.append(
            LibraryItem(
                user=bob,
                article=decoy_article,
                state=rng.choice(STATES),
                queue_order=1.0,
                is_pinned=True,
                tags=["common"],
            )
        )

    CanonicalArticle.objects.bulk_create(articles + bob_articles)
    LibraryItem.objects.bulk_create(alice_items + bob_items)

    # Set explicit randomized saved_at values (auto_now_add overwrites on bulk_create).
    for item, ts in zip(alice_items, target_saved_at, strict=True):
        item.saved_at = ts
    if alice_items:
        LibraryItem.objects.bulk_update(alice_items, ["saved_at"])

    # Re-fetch Alice's items with articles attached so timestamps match DB precision exactly.
    return list(LibraryItem.objects.select_related("article").filter(user=alice))


def _walk_paginated_library(
    auth_client: Client,
    *,
    params: dict[str, object],
    expect_sql_limit: bool,
) -> list[str]:
    """Walk all cursor pages and enforce O(1) SQL count and zero content_json fetches per page."""
    collected_ids: list[str] = []
    seen_cursors: set[str] = set()
    cursor: str | None = None
    limit = int(params["limit"])  # type: ignore[arg-type]

    while True:
        query_params = dict(params)
        if cursor is not None:
            query_params["cursor"] = cursor
        url = f"/v1/library/items?{urlencode(query_params)}"

        with CaptureQueriesContext(connection) as ctx:
            resp = auth_client.get(url, **_headers("tok-alice"))

        assert resp.status_code == 200, f"GET {url} failed: {resp.status_code} {resp.content!r}"
        queries = _non_savepoint_sql(ctx)
        assert len(queries) == 1, (
            f"Expected O(1) (1 SQL query) for {url}, got {len(queries)}: {queries}"
        )
        sql_lower = queries[0].lower()
        assert "content_json" not in sql_lower, (
            f"article.content_json must NEVER be selected in list SQL ({url}): {sql_lower}"
        )
        if expect_sql_limit:
            assert "limit" in sql_lower, f"Expected SQL LIMIT pushdown for {url}: {sql_lower}"

        payload = resp.json()
        page_ids = [row["id"] for row in payload["items"]]
        assert len(page_ids) <= limit
        if cursor is not None:
            # Never emit a trailing empty page after a non-null next_cursor.
            assert len(page_ids) > 0, f"Wasted empty trailing page at cursor={cursor} for {url}"

        collected_ids.extend(page_ids)
        next_cursor = payload["next_cursor"]
        if next_cursor is None:
            break
        assert next_cursor not in seen_cursors, f"Cursor loop detected: {next_cursor}"
        seen_cursors.add(next_cursor)
        cursor = next_cursor

    return collected_ids


@pytest.mark.django_db
def test_library_cursor_pagination_completeness_sql_bounds_and_deferred_body_properties(
    auth_client, users
):
    """Randomized datasets (0..45 items) x page sizes (1..20) x sort modes x state filters."""
    rng = random.Random(SEED)
    alice, bob = users["alice"], users["bob"]

    # Always include boundary sizes (0, 1, 2, 45) plus randomized sizes across 0..45.
    dataset_sizes = [0, 1, 2, 45] + [rng.randint(3, 44) for _ in range(8)]

    for trial_id, size in enumerate(dataset_sizes):
        alice_items = _seed_randomized_library(
            rng=rng,
            trial_id=trial_id,
            item_count=size,
            alice=alice,
            bob=bob,
        )

        # Sample randomized page sizes across 1..20 (always covering 1 and large/boundary sizes).
        page_sizes = sorted({1, rng.randint(2, 7), rng.randint(8, 20)})
        state_filter: str | None = rng.choice([None, *STATES])

        for sort_mode in SORT_MODES:
            limit = rng.choice(page_sizes)
            params: dict[str, object] = {"sort": sort_mode, "limit": limit}
            matching = list(alice_items)
            if state_filter is not None and rng.random() < 0.65:
                params["state"] = state_filter
                matching = [it for it in matching if it.state == state_filter]

            expected_ids = [
                str(it.id)
                for it in sorted(matching, key=lambda it: _reference_sort_key(it, sort_mode))
            ]
            collected_ids = _walk_paginated_library(
                auth_client,
                params=params,
                expect_sql_limit=True,
            )

            assert len(collected_ids) == len(set(collected_ids)), (
                f"Duplicate IDs in trial={trial_id} sort={sort_mode} limit={limit}"
            )
            assert collected_ids == expected_ids, (
                f"Pagination mismatch in trial={trial_id} size={size} sort={sort_mode} "
                f"limit={limit} params={params}"
            )

        # Single-item detail endpoint must also execute 1 SQL query and never fetch content_json.
        if alice_items:
            sample_item = rng.choice(alice_items)
            with CaptureQueriesContext(connection) as detail_ctx:
                detail_resp = auth_client.get(
                    f"/v1/library/items/{sample_item.id}",
                    **_headers("tok-alice"),
                )
            assert detail_resp.status_code == 200
            detail_queries = _non_savepoint_sql(detail_ctx)
            assert len(detail_queries) == 1
            assert "content_json" not in detail_queries[0].lower()


@pytest.mark.django_db
def test_library_sql_vs_python_filter_sort_equivalence_under_ties_properties(auth_client, users):
    """Python-filtered pagination (`tag`, `max_minutes`, `q`) matches SQL sort order even on ties."""
    rng = random.Random(SEED + 1)
    alice, bob = users["alice"], users["bob"]

    for trial_id in range(4):
        alice_items = _seed_randomized_library(
            rng=rng,
            trial_id=100 + trial_id,
            item_count=rng.randint(15, 35),
            alice=alice,
            bob=bob,
        )
        limit = rng.randint(1, 12)

        for sort_mode in SORT_MODES:
            # Every Alice item carries tag "common": SQL path and Python-tag path must yield identical IDs.
            sql_ids = _walk_paginated_library(
                auth_client,
                params={"sort": sort_mode, "limit": limit},
                expect_sql_limit=True,
            )
            py_tag_ids = _walk_paginated_library(
                auth_client,
                params={"sort": sort_mode, "limit": limit, "tag": "common"},
                expect_sql_limit=False,
            )
            assert py_tag_ids == sql_ids, (
                f"SQL vs Python tag-filter order diverged on ties (trial={trial_id}, sort={sort_mode})"
            )

        # Also validate randomized max_minutes filter completeness & zero content_json fetches.
        max_min = rng.choice([2, 5, 10, 20])
        expected_short = [
            str(it.id)
            for it in sorted(
                (it for it in alice_items if _estimated_minutes(it.article) <= float(max_min)),
                key=lambda it: _reference_sort_key(it, "length"),
            )
        ]
        got_short = _walk_paginated_library(
            auth_client,
            params={"sort": "length", "limit": limit, "max_minutes": max_min},
            expect_sql_limit=False,
        )
        assert got_short == expected_short


@pytest.mark.django_db
def test_library_rejects_malformed_cursors_and_unsupported_sorts_properties(auth_client, users):
    """Invalid cursors fail closed with 400 + 0 DB queries; unknown sorts fail closed with 422."""
    rng = random.Random(SEED + 2)
    malformed_cursors = [
        "not-valid-base64!!!",
        base64.urlsafe_b64encode(b"not-json").decode("ascii"),
        base64.urlsafe_b64encode(json.dumps({"o": -1}).encode()).decode("ascii"),
        base64.urlsafe_b64encode(json.dumps({"o": -99999}).encode()).decode("ascii"),
        base64.urlsafe_b64encode(json.dumps({"o": "abc"}).encode()).decode("ascii"),
        base64.urlsafe_b64encode(json.dumps({"offset": 5}).encode()).decode("ascii"),
    ]
    for _ in range(10):
        noise = "".join(rng.choices("abcdefghijklmnopqrstuvwxyz0123456789-_!@#", k=rng.randint(3, 24)))
        malformed_cursors.append(noise)

    for bad_cursor in malformed_cursors:
        with CaptureQueriesContext(connection) as ctx:
            resp = auth_client.get(
                f"/v1/library/items?{urlencode({'cursor': bad_cursor})}",
                **_headers("tok-alice"),
            )
        assert resp.status_code == 400, f"Malformed cursor {bad_cursor!r} returned {resp.status_code}"
        assert resp.json()["code"] == "invalid_cursor"
        assert _non_savepoint_sql(ctx) == []

    for bad_sort in ("newest", "oldest", "random", "id; DROP TABLE library_item"):
        resp = auth_client.get(
            f"/v1/library/items?{urlencode({'sort': bad_sort})}",
            **_headers("tok-alice"),
        )
        assert resp.status_code == 422

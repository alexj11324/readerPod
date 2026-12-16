from dataclasses import replace
from datetime import UTC, datetime, timedelta
from uuid import uuid4

import pytest
from django.db import connection
from django.test.utils import CaptureQueriesContext

from apps.accounts.models import UserProfile
from apps.discovery.exposure_quota import publisher_key
from apps.discovery.exposure_scan import Placement, WindowWork, apply_window_work, load_window_work
from apps.discovery.models import DiscoverRecommendationSnapshot

pytestmark = pytest.mark.django_db
NOW = datetime(2026, 12, 16, 3, 0, tzinfo=UTC)
DAY = NOW.date().isoformat()
SCOPE = "a" * 64


def work(n, lower, through, positives=(), issued=()):
    return WindowWork(
        revision=n, operation=f"{n:064x}", current_count=470, start=0, examined_through=through,
        checked=tuple(range(lower, through)),
        denied=tuple(p for p in range(lower, through) if p not in positives),
        approved=tuple(Placement(p, publisher_key(f"source-{p}.example.org")) for p in positives),
        issued=issued,
    )


def test_sparse_progress_keeps_unissued_carry_and_looks_past_325_without_full_snapshot_read():
    owner = UserProfile.objects.create(clerk_user_id="work-alice")
    lease = uuid4()
    first = apply_window_work(owner, lease, SCOPE, DAY, work(0, 0, 96, tuple(range(12))), now=NOW)
    assert first["examined_through"] == 96
    assert first["issued"] == []
    assert [p[0] for p in first["carry"]] == list(range(12))
    assert first["remaining"] == 470 - 84
    for revision in (1, 2):
        lower = revision * 96
        with CaptureQueriesContext(connection) as queries:
            step = apply_window_work(owner, lease, SCOPE, DAY, work(revision, lower, lower + 96), now=NOW)
        assert step["examined_through"] == lower + 96
        assert step["issued"] == [] and [p[0] for p in step["carry"]] == list(range(12))
        select = next(q["sql"] for q in queries.captured_queries if "FOR UPDATE" in q["sql"])
        assert f"-> 'b{revision}'" in select and "-> 'b0'" not in select
    positive = tuple(range(325, 365))
    issued = positive[:37]
    done = apply_window_work(owner, lease, SCOPE, DAY, work(3, 288, 384, positive, issued), now=NOW)
    assert done["examined_through"] == 384
    assert done["issued"] == list(issued)
    assert set(range(12)) <= {p[0] for p in done["carry"]}
    assert set(positive[37:]) <= {p[0] for p in done["carry"]}
    state = DiscoverRecommendationSnapshot.objects.get(user=owner)
    assert int(state.payload_json["b0"]["issued"], 16) == 0
    assert int(state.payload_json["b0"]["denied"], 16).bit_count() == 84
    assert int(state.payload_json["b3"]["issued"], 16).bit_count() == 37


def test_manual_step_exact_replay_no_stale_reuse_or_cross_owner_day():
    a = UserProfile.objects.create(clerk_user_id="scan-a")
    b = UserProfile.objects.create(clerk_user_id="scan-b")
    lease = uuid4()
    initial = work(0, 0, 96, (0, 1))
    seven = apply_window_work(a, lease, SCOPE, DAY, initial, now=NOW)
    assert seven and load_window_work(a, lease, SCOPE, DAY, 1, now=NOW) == seven
    assert not load_window_work(a, lease, "b" * 64, DAY, 1, now=NOW)
    assert not load_window_work(b, lease, SCOPE, DAY, 1, now=NOW)
    next_step = work(1, 96, 192, (96,))
    assert apply_window_work(b, lease, SCOPE, DAY, next_step, now=NOW) is None
    assert apply_window_work(a, lease, SCOPE, DAY, initial, now=NOW) == seven
    assert apply_window_work(a, lease, SCOPE, DAY, replace(initial, issued=(0,)), now=NOW) is None
    assert apply_window_work(a, lease, SCOPE, DAY, replace(next_step, examined_through=193), now=NOW) is None
    assert apply_window_work(a, lease, SCOPE, DAY, next_step, now=NOW)["examined_through"] == 192
    assert not load_window_work(a, lease, SCOPE, DAY, 1, now=NOW)
    assert not load_window_work(a, lease, SCOPE, DAY, 2, now=NOW + timedelta(minutes=16))
    assert not load_window_work(a, lease, SCOPE, DAY, 2, now=NOW + timedelta(days=1))
    assert not apply_window_work(a, lease, SCOPE, DAY, initial, now=NOW + timedelta(minutes=16))
    assert DiscoverRecommendationSnapshot.objects.count() == 1


def test_reclaim_skips_exact_consumed_masks_reaches_deferred_and_ends_zero_yield_pass():
    account = UserProfile.objects.create(clerk_user_id="scan-owner-reclaim")
    lease = uuid4()

    def advance(revision, lo, hi, positives, issued=(), reclaim_start=None):
        step = work(revision, lo, hi, positives, issued)
        step = replace(step, current_count=144, examined_through=144 if reclaim_start is not None else hi,
                       reclaim_start=reclaim_start)
        return apply_window_work(account, lease, SCOPE, DAY, step, now=NOW)

    first = advance(0, 0, 96, (0, 5, 42))
    assert first["examined_through"] == 96
    forward = advance(1, 96, 144, (101, 130), issued=(101,))
    assert forward["examined_through"] == 144 and not forward["finished"]
    assert forward["remaining"] == 4
    reclaim = forward["reclaim"]
    assert reclaim["start"] == 0
    mask = int(reclaim["settled"], 16)
    assert {p for p in range(reclaim["end"]) if not mask & (1 << p)} == {0, 5, 42}
    stale = replace(work(2, 0, 0), current_count=144, examined_through=144, reclaim_start=1)
    assert apply_window_work(account, lease, SCOPE, DAY, stale, now=NOW) is None

    receipt = forward
    count = 0
    while receipt["reclaim"]:
        # The planner already knows the same-scope consumed mask. The Worker
        # probes the unconsumed slots only; no new model or database ranker.
        r = receipt["reclaim"]
        current_mask = int(r["settled"], 16)
        checked = tuple(p for p in range(r["start"],r["end"]) if not (current_mask & (1 << (p % 96))))
        assert 101 not in checked
        step = WindowWork(
            revision=receipt["revision"], operation=f"{receipt['revision']:064x}", current_count=144,
            start=0, examined_through=144, checked=checked, denied=(),
            approved=tuple(Placement(p,publisher_key(f"source-{p}.example.org")) for p in checked),
            issued=(), reclaim_start=r["start"],
        )
        receipt = apply_window_work(account, lease, SCOPE, DAY, step, now=NOW)
        count += 1
        assert count < 7
    assert receipt["finished"] and receipt["remaining"] == 4
    assert {row[0] for row in receipt["carry"]} == {0, 5, 42, 130}


def test_preference_mutation_invalidates_unissued_owner_work_not_a_restart():
    from apps.discovery.service import update_preferences

    owner = UserProfile.objects.create(clerk_user_id="scan-pref-owner")
    existing = uuid4()
    first = work(0, 0, 96, (4, 5, 6))
    assert apply_window_work(owner, existing, SCOPE, DAY, first, now=NOW)
    update_preferences(owner, preferred_topics=["climate"])
    assert not load_window_work(owner, existing, SCOPE, DAY, 1, now=NOW)
    next_step = work(1, 96, 192, (97,))
    assert not apply_window_work(owner, existing, SCOPE, DAY, next_step, now=NOW)
    assert not apply_window_work(owner, existing, SCOPE, DAY, first, now=NOW)
    restart = uuid4()
    assert apply_window_work(owner, restart, SCOPE, DAY, first, now=NOW)

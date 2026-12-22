"""Tests for hot-updatable, durably auditable Discover operating policies (Issue #301)."""

from __future__ import annotations

import json
from io import StringIO
from pathlib import Path
from uuid import uuid4

import pytest
from django.core.management import call_command
from django.core.management.base import CommandError
from django.test import Client

from apps.discovery.metadata_policy import (
    DISCOVER_OWNER_PAYWALL_DOMAINS,
    discover_owner_paywall_held,
)
from apps.discovery.models import DiscoverRecommendationSnapshot, DiscoverySource
from apps.discovery.operating_policy import (
    DEFAULT_INDEPENDENT_DAILY_CAP,
    DEFAULT_NORMAL_PUBLISHER_CEILING_PCT,
    DEFAULT_TOP_PUBLISHER_CEILING_PCT,
    DEFAULT_TOP_PUBLISHERS,
    OPERATING_POLICY_CURRENT_KEY,
    OPERATING_POLICY_R2_KEY,
    OPERATING_POLICY_VERSION_TAG,
    RANKING_ENGINE_CURRENT,
    OperatingPolicyConflictError,
    OperatingPolicyUnavailable,
    OperatingPolicyValidationError,
    apply_discover_source_update,
    apply_operating_policy_update,
    default_operating_policy,
    evaluate_publisher_exposure_tier,
    list_operating_policy_audit,
    list_operating_policy_revisions,
    operating_policy_scope,
    read_operating_policy,
    rollback_operating_policy,
    select_recommendations_with_policy,
)
from apps.library.storage import content_store

pytestmark = pytest.mark.django_db

WORKER_SECRET = "fixture-discover-operating-policy-secret"
AUTH_HEADERS = {"X-Worker-Secret": WORKER_SECRET}


@pytest.fixture
def api_client(settings):
    settings.WORKER_SHARED_SECRET = WORKER_SECRET
    return Client()


def _create_source(
    *,
    name: str = "Fixture Science",
    domain: str = "science.fixture.example",
    feed_url: str = "https://science.fixture.example/feed.xml",
    is_active: bool = True,
    is_withdrawn: bool = False,
) -> DiscoverySource:
    return DiscoverySource.objects.create(
        name=name,
        site_domain=domain,
        feed_url=feed_url,
        source_kind=DiscoverySource.SourceKind.RSS,
        source_category=DiscoverySource.SourceCategory.TRADITIONAL_MEDIA,
        is_active=is_active,
        is_withdrawn=is_withdrawn,
        discovery_method="curated_directory",
    )


def test_compiled_defaults_when_no_runtime_override_exists(api_client):
    policy = read_operating_policy()
    assert policy.revision == 0
    assert policy.digest == "8b05d100608cb0a1aa3e541bcfe8fb973e2f58e6d9626a2048d65835e0a2b65d"
    assert policy.publisher_tiers.top_publishers == DEFAULT_TOP_PUBLISHERS
    assert policy.publisher_tiers.ordinary_publishers == ()
    assert policy.concentration_limits.top_publisher_ceiling_pct == DEFAULT_TOP_PUBLISHER_CEILING_PCT
    assert policy.concentration_limits.normal_publisher_ceiling_pct == DEFAULT_NORMAL_PUBLISHER_CEILING_PCT
    assert policy.concentration_limits.independent_daily_cap == DEFAULT_INDEPENDENT_DAILY_CAP
    assert policy.source_overrides == ()

    resp = api_client.get("/v1/discover/catalog/operating-policy", headers=AUTH_HEADERS)
    assert resp.status_code == 200
    assert resp.headers["Cache-Control"] == "private, no-store"
    assert resp.headers["X-ReaderPod-Operating-Policy-Revision"] == "0"
    assert resp.headers["X-ReaderPod-Operating-Policy-Digest"] == policy.digest
    body = resp.json()
    assert body["revision"] == 0
    assert body["publisher_tiers"]["top_publishers"] == ["reuters.com"]
    assert body["concentration_limits"] == {
        "top_publisher_ceiling_pct": 10,
        "normal_publisher_ceiling_pct": 5,
        "independent_daily_cap": 2,
    }
    assert body["propagation_ttl_seconds"] == 60


def test_hot_update_publisher_tiers_and_caps_takes_effect_immediately_with_audit(
    api_client, django_capture_on_commit_callbacks
):
    cmd1 = uuid4()
    with django_capture_on_commit_callbacks(execute=True) as callbacks:
        resp = api_client.post(
            "/v1/discover/catalog/operating-policy",
            data=json.dumps(
                {
                    "expected_revision": 0,
                    "command_id": str(cmd1),
                    "actor": "ops:alice",
                    "reason": "Promote apnews.com to top tier and raise independent daily cap to 3",
                    "publisher_tiers": {
                        "top_publishers": ["apnews.com", "reuters.com"],
                        "ordinary_publishers": ["aeon.co"],
                    },
                    "concentration_limits": {
                        "top_publisher_ceiling_pct": 12,
                        "normal_publisher_ceiling_pct": 6,
                        "independent_daily_cap": 3,
                    },
                }
            ),
            content_type="application/json",
            headers={**AUTH_HEADERS, "X-Request-Id": "req-hot-policy-1"},
        )
    assert len(callbacks) == 1
    assert resp.status_code == 200, resp.content
    data = resp.json()
    assert data["policy"]["revision"] == 1
    assert data["policy"]["publisher_tiers"] == {
        "top_publishers": ["apnews.com", "reuters.com"],
        "ordinary_publishers": ["aeon.co"],
    }
    assert data["policy"]["concentration_limits"] == {
        "top_publisher_ceiling_pct": 12,
        "normal_publisher_ceiling_pct": 6,
        "independent_daily_cap": 3,
    }
    assert data["audit"]["outcome"] == "accepted"
    assert data["audit"]["actor"] == "ops:alice"
    assert data["audit"]["target"] == "discover_operating_policy"
    assert data["audit"]["correlation_id"] == "req-hot-policy-1"
    assert data["audit"]["before"]["revision"] == 0
    assert data["audit"]["after"]["revision"] == 1

    # Immediate live read in Django + source-directory projection without restart.
    live = read_operating_policy()
    assert live.revision == 1
    assert evaluate_publisher_exposure_tier("https://apnews.com/article/story-1") == ("apnews.com", 12, False)
    assert evaluate_publisher_exposure_tier("https://aeon.co/essays/story-2") == ("aeon.co", 6, False)
    assert evaluate_publisher_exposure_tier("https://indie.example/post-1") == ("indie.example", 6, True)

    # Verify ceiling math honors updated 12% top / 6% normal ceilings dynamically.
    candidates = [
        *({"canonical_url": f"https://apnews.com/story/{i}"} for i in range(10)),
        *({"canonical_url": f"https://pub{i}.example/story/1"} for i in range(44)),
    ]
    selected = select_recommendations_with_policy(candidates)
    assert len(selected) == 50
    assert sum("apnews.com" in c["canonical_url"] for c in selected) == 6  # floor(50 * 12 / 100) == 6

    # R2 read-only projection matches PostgreSQL authority after commit.
    projected_raw = content_store.get_text(OPERATING_POLICY_R2_KEY)
    assert projected_raw is not None
    projected = json.loads(projected_raw)
    assert projected["revision"] == 1
    assert projected["digest"] == live.digest

    # source-directory piggybacks the exact live operating policy snapshot.
    dir_resp = api_client.get("/v1/discover/catalog/source-directory", headers=AUTH_HEADERS)
    assert dir_resp.status_code == 200
    assert dir_resp.json()["operating_policy"]["revision"] == 1
    assert dir_resp.json()["operating_policy"]["digest"] == live.digest

    # Idempotent replay with same command_id returns same revision without creating a new row.
    replay = api_client.post(
        "/v1/discover/catalog/operating-policy",
        data=json.dumps(
            {
                "expected_revision": 0,
                "command_id": str(cmd1),
                "actor": "ops:alice",
                "reason": "Promote apnews.com to top tier and raise independent daily cap to 3",
                "publisher_tiers": {
                    "top_publishers": ["apnews.com", "reuters.com"],
                    "ordinary_publishers": ["aeon.co"],
                },
                "concentration_limits": {
                    "top_publisher_ceiling_pct": 12,
                    "normal_publisher_ceiling_pct": 6,
                    "independent_daily_cap": 3,
                },
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert replay.status_code == 200
    assert replay.json()["policy"]["revision"] == 1
    assert len(list_operating_policy_revisions()) == 1


def test_source_pause_endpoint_override_and_full_rollback(api_client):
    src = _create_source(
        name="Alpha Journal",
        domain="alpha.fixture.example",
        feed_url="https://alpha.fixture.example/rss.xml",
        is_active=True,
    )

    # Rev 1: pause source + change feed endpoint.
    resp1 = api_client.post(
        "/v1/discover/catalog/operating-policy/sources",
        data=json.dumps(
            {
                "expected_revision": 0,
                "command_id": str(uuid4()),
                "actor": "ops:bob",
                "reason": "Pause Alpha Journal during feed migration to v2 endpoint",
                "source_id": str(src.id),
                "is_active": False,
                "feed_url": "https://feeds.alpha.fixture.example/v2/atom.xml",
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert resp1.status_code == 200, resp1.content
    body1 = resp1.json()
    assert body1["policy"]["revision"] == 1
    assert body1["source"]["is_active"] is False
    assert body1["source"]["feed_url"] == "https://feeds.alpha.fixture.example/v2/atom.xml"
    assert body1["audit"]["action"] == "update_source"
    assert body1["audit"]["target"] == f"discovery_source:{src.id}"
    assert body1["audit"]["before"]["source"]["is_active"] is True
    assert body1["audit"]["before"]["source"]["feed_url"] == "https://alpha.fixture.example/rss.xml"
    assert body1["audit"]["after"]["source"]["is_active"] is False
    assert body1["audit"]["after"]["source"]["feed_url"] == "https://feeds.alpha.fixture.example/v2/atom.xml"

    src.refresh_from_db()
    assert src.is_active is False
    assert src.feed_url == "https://feeds.alpha.fixture.example/v2/atom.xml"
    assert src.site_domain == "feeds.alpha.fixture.example"

    # source-states immediately reflects the paused state and new endpoint.
    states_resp = api_client.get("/v1/discover/catalog/source-states", headers=AUTH_HEADERS)
    assert states_resp.status_code == 200
    assert states_resp.json()["sources"] == [
        {
            "feed_url": "https://feeds.alpha.fixture.example/v2/atom.xml",
            "is_active": False,
            "is_withdrawn": False,
        }
    ]

    # Rev 2: re-enable source on the migrated v2 endpoint.
    resp2 = api_client.post(
        "/v1/discover/catalog/operating-policy/sources",
        data=json.dumps(
            {
                "expected_revision": 1,
                "command_id": str(uuid4()),
                "actor": "ops:bob",
                "reason": "Re-enable Alpha Journal on verified v2 Atom endpoint",
                "source_id": str(src.id),
                "is_active": True,
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert resp2.status_code == 200
    src.refresh_from_db()
    assert src.is_active is True
    assert src.feed_url == "https://feeds.alpha.fixture.example/v2/atom.xml"

    # Rev 3: rollback to rev 1 (paused + v2 endpoint) — creates monotonic rev 3 without erasing history.
    rb1 = api_client.post(
        "/v1/discover/catalog/operating-policy/rollback",
        data=json.dumps(
            {
                "expected_revision": 2,
                "target_revision": 1,
                "command_id": str(uuid4()),
                "actor": "ops:bob",
                "reason": "Pause again while checking malformed v2 entries",
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert rb1.status_code == 200, rb1.content
    assert rb1.json()["policy"]["revision"] == 3
    assert rb1.json()["audit"]["action"] == "rollback_policy"
    assert rb1.json()["audit"]["source_revision"] == 1
    assert rb1.json()["audit"]["resulting_revision"] == 3
    src.refresh_from_db()
    assert src.is_active is False
    assert src.feed_url == "https://feeds.alpha.fixture.example/v2/atom.xml"

    # Rev 4: rollback to rev 0 (compiled defaults + original baseline source state).
    rb0 = api_client.post(
        "/v1/discover/catalog/operating-policy/rollback",
        data=json.dumps(
            {
                "expected_revision": 3,
                "target_revision": 0,
                "command_id": str(uuid4()),
                "actor": "ops:bob",
                "reason": "Restore baseline source endpoint and compiled defaults",
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert rb0.status_code == 200, rb0.content
    assert rb0.json()["policy"]["revision"] == 4
    assert rb0.json()["policy"]["digest"] == default_operating_policy().digest
    src.refresh_from_db()
    assert src.is_active is True
    assert src.feed_url == "https://alpha.fixture.example/rss.xml"
    assert src.site_domain == "alpha.fixture.example"

    # All 4 immutable revisions remain intact for audit & replay.
    revisions = list_operating_policy_revisions()
    assert [row["revision"] for row in revisions] == [4, 3, 2, 1]


def test_unauthorized_callers_rejected_and_durably_audited_without_leaking_secrets(api_client):
    # 1. Missing X-Worker-Secret on POST mutation
    r1 = api_client.post(
        "/v1/discover/catalog/operating-policy",
        data=json.dumps({"expected_revision": 0, "actor": "attacker", "reason": "unauth"}),
        content_type="application/json",
        headers={"X-Request-Id": "req-unauth-1"},
    )
    assert r1.status_code == 401

    # 2. Wrong X-Worker-Secret
    r2 = api_client.post(
        "/v1/discover/catalog/operating-policy/sources",
        data=json.dumps({"expected_revision": 0}),
        content_type="application/json",
        headers={"X-Worker-Secret": "wrong-super-secret-value-999", "X-Request-Id": "req-unauth-2"},
    )
    assert r2.status_code == 401

    # 3. Valid X-Worker-Secret BUT carrying user-proxied X-ReaderPod-Api-User-Id (must be rejected!)
    r3 = api_client.post(
        "/v1/discover/catalog/operating-policy/rollback",
        data=json.dumps({"expected_revision": 1, "target_revision": 0}),
        content_type="application/json",
        headers={
            **AUTH_HEADERS,
            "X-ReaderPod-Api-User-Id": "user_proxied_123",
            "X-Request-Id": "req-unauth-3",
        },
    )
    assert r3.status_code == 401

    # Policy state remains completely untouched at revision 0.
    assert read_operating_policy().revision == 0

    # All 3 unauthorized attempts are durably audited as rejected with ZERO secret leakage.
    audit_resp = api_client.get(
        "/v1/discover/catalog/operating-policy/audit?outcome=rejected", headers=AUTH_HEADERS
    )
    assert audit_resp.status_code == 200
    entries = audit_resp.json()["entries"]
    assert len(entries) == 3
    serialized = json.dumps(entries)
    assert "wrong-super-secret-value-999" not in serialized
    assert WORKER_SECRET not in serialized
    assert all(e["outcome"] == "rejected" and e["rejection_code"] == "unauthorized_caller" for e in entries)
    actors = {e["actor"] for e in entries}
    assert actors == {"unauthenticated", "unauthorized_user_proxy"}


@pytest.mark.parametrize(
    "payload,expected_status,expected_code",
    [
        # Paywall fields are explicitly rejected & out of scope
        (
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Try editing paywall list",
                "paywall_domains": ["ft.com", "wsj.com"],
            },
            422,
            "paywall_policy_out_of_scope",
        ),
        # Normal ceiling > top ceiling
        (
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Invalid reversed ceilings",
                "concentration_limits": {
                    "top_publisher_ceiling_pct": 5,
                    "normal_publisher_ceiling_pct": 10,
                    "independent_daily_cap": 2,
                },
            },
            422,
            "invalid_policy_schema",
        ),
        # Independent cap out of range
        (
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Invalid zero cap",
                "concentration_limits": {
                    "top_publisher_ceiling_pct": 10,
                    "normal_publisher_ceiling_pct": 5,
                    "independent_daily_cap": 0,
                },
            },
            422,
            "invalid_policy_schema",
        ),
        # Overlapping top and ordinary publishers
        (
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Overlapping tiers",
                "publisher_tiers": {
                    "top_publishers": ["reuters.com"],
                    "ordinary_publishers": ["reuters.com"],
                },
            },
            422,
            "invalid_policy_schema",
        ),
        # Non-canonical alias in top_publishers
        (
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Alias instead of canonical domain",
                "publisher_tiers": {
                    "top_publishers": ["uk.reuters.com"],
                    "ordinary_publishers": [],
                },
            },
            422,
            "invalid_policy_schema",
        ),
        # Secret-like string in audit reason
        (
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Using Bearer SuperSecretTokenValue123456",
                "concentration_limits": {
                    "top_publisher_ceiling_pct": 10,
                    "normal_publisher_ceiling_pct": 5,
                    "independent_daily_cap": 2,
                },
            },
            422,
            "secret_redaction_violation",
        ),
        # Stale expected_revision conflict
        (
            {
                "expected_revision": 7,
                "actor": "ops:alice",
                "reason": "Stale revision write",
                "concentration_limits": {
                    "top_publisher_ceiling_pct": 12,
                    "normal_publisher_ceiling_pct": 6,
                    "independent_daily_cap": 2,
                },
            },
            409,
            "revision_conflict",
        ),
    ],
)
def test_malformed_and_conflicting_mutations_rejected_and_durably_audited(
    api_client, payload, expected_status, expected_code
):
    resp = api_client.post(
        "/v1/discover/catalog/operating-policy",
        data=json.dumps(payload),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert resp.status_code == expected_status, resp.content
    assert resp.json()["code"] == expected_code
    assert read_operating_policy().revision == 0

    audit_entries = list_operating_policy_audit(outcome="rejected")
    assert len(audit_entries) == 1
    entry = audit_entries[0]
    assert entry["outcome"] == "rejected"
    assert entry["rejection_code"] == expected_code
    assert entry["after"] is None
    assert "SuperSecretTokenValue123456" not in json.dumps(entry)


def test_source_safety_withdrawn_and_paywall_separation_invariants(api_client):
    paywall_file = Path(__file__).resolve().parents[1] / "discover_owner_paywall.json"
    paywall_before = paywall_file.read_text(encoding="utf-8")

    active_src = _create_source(
        name="Open Feed",
        domain="open.fixture.example",
        feed_url="https://open.fixture.example/rss.xml",
        is_active=True,
        is_withdrawn=False,
    )
    withdrawn_src = _create_source(
        name="Withdrawn Feed",
        domain="withdrawn.fixture.example",
        feed_url="https://withdrawn.fixture.example/rss.xml",
        is_active=False,
        is_withdrawn=True,
    )

    # 1. Cannot reactivate a withdrawn source via operating policy.
    r_withdrawn = api_client.post(
        "/v1/discover/catalog/operating-policy/sources",
        data=json.dumps(
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Attempt reactivating withdrawn source",
                "source_id": str(withdrawn_src.id),
                "is_active": True,
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert r_withdrawn.status_code == 422
    assert r_withdrawn.json()["code"] == "source_withdrawn"
    withdrawn_src.refresh_from_db()
    assert withdrawn_src.is_active is False and withdrawn_src.is_withdrawn is True

    # 2. Cannot redirect feed_url to owner-paywall-held domains (ft.com, washingtonpost.com, wsj.com).
    for paywall_feed_url in (
        "https://www.ft.com/rss/home",
        "https://feeds.washingtonpost.com/rss/business",
        "https://www.wsj.com/xml/rss/3_7085.xml",
    ):
        r_paywall = api_client.post(
            "/v1/discover/catalog/operating-policy/sources",
            data=json.dumps(
                {
                    "expected_revision": 0,
                    "actor": "ops:alice",
                    "reason": "Attempt redirecting source to paywall-held host",
                    "source_id": str(active_src.id),
                    "feed_url": paywall_feed_url,
                }
            ),
            content_type="application/json",
            headers=AUTH_HEADERS,
        )
        assert r_paywall.status_code == 422, paywall_feed_url
        assert r_paywall.json()["code"] == "paywall_domain_held", paywall_feed_url

    # 3. Cannot redirect feed_url to unsafe credentialed or private SSRF URL; audit strips credentials!
    r_unsafe = api_client.post(
        "/v1/discover/catalog/operating-policy/sources",
        data=json.dumps(
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Attempt credentialed endpoint override",
                "source_id": str(active_src.id),
                "feed_url": "https://ops:superpass123@open.fixture.example/feed?api_key=leakme",
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert r_unsafe.status_code == 422
    assert r_unsafe.json()["code"] == "unsafe_feed_url"

    r_ssrf = api_client.post(
        "/v1/discover/catalog/operating-policy/sources",
        data=json.dumps(
            {
                "expected_revision": 0,
                "actor": "ops:alice",
                "reason": "Attempt loopback SSRF feed endpoint",
                "source_id": str(active_src.id),
                "feed_url": "https://127.0.0.1/feed.xml",
            }
        ),
        content_type="application/json",
        headers=AUTH_HEADERS,
    )
    assert r_ssrf.status_code == 422
    assert r_ssrf.json()["code"] == "unsafe_feed_url"

    # All 6 rejections durably audited with zero credential/query leakage.
    rejected = list_operating_policy_audit(outcome="rejected")
    assert len(rejected) == 6
    dumped = json.dumps(rejected)
    assert "superpass123" not in dumped
    assert "leakme" not in dumped

    # #341 separation invariant: paywall overlay file & runtime hold completely unchanged!
    assert paywall_file.read_text(encoding="utf-8") == paywall_before
    assert DISCOVER_OWNER_PAYWALL_DOMAINS == frozenset({"ft.com", "washingtonpost.com", "wsj.com"})
    for held_url in (
        "https://www.ft.com/content/123",
        "https://markets.ft.com/data",
        "https://www.washingtonpost.com/politics/2026/story",
        "https://feeds.washingtonpost.com/rss/business",
        "https://www.wsj.com/articles/story",
        "https://cn.wsj.com/articles/story",
    ):
        assert discover_owner_paywall_held(held_url) is True, held_url
    for non_held_url in (
        "https://www.newyorker.com/magazine/story",
        "https://www.theatlantic.com/ideas/story",
        "https://www.nytimes.com/2026/12/22/world/story.html",
        "https://www.wired.com/story/example",
    ):
        assert discover_owner_paywall_held(non_held_url) is False, non_held_url


def test_corrupt_stored_policy_fails_closed_without_falling_back_to_defaults(api_client):
    policy, _ = apply_operating_policy_update(
        expected_revision=0,
        command_id=uuid4(),
        actor="ops:alice",
        reason="Initial valid runtime override",
        concentration_limits={
            "top_publisher_ceiling_pct": 12,
            "normal_publisher_ceiling_pct": 6,
            "independent_daily_cap": 3,
        },
    )
    assert policy.revision == 1

    # Tamper with stored payload without updating its digest -> MUST FAIL CLOSED!
    row = DiscoverRecommendationSnapshot.objects.get(
        snapshot_scope_key=OPERATING_POLICY_CURRENT_KEY,
        policy_version=OPERATING_POLICY_VERSION_TAG,
        ranking_engine=RANKING_ENGINE_CURRENT,
    )
    tampered = dict(row.payload_json)
    tampered["concentration_limits"] = {
        "top_publisher_ceiling_pct": 50,
        "normal_publisher_ceiling_pct": 50,
        "independent_daily_cap": 10,
    }
    row.payload_json = tampered
    row.save(update_fields=["payload_json"])

    with pytest.raises(OperatingPolicyUnavailable):
        read_operating_policy()

    resp = api_client.get("/v1/discover/catalog/operating-policy", headers=AUTH_HEADERS)
    assert resp.status_code == 503
    assert resp.json()["code"] == "discover_operating_policy_unavailable"

    dir_resp = api_client.get("/v1/discover/catalog/source-directory", headers=AUTH_HEADERS)
    assert dir_resp.status_code == 503
    assert dir_resp.json()["code"] == "discover_operating_policy_unavailable"


def test_command_id_conflict_and_operation_scope_consistency():
    cmd = uuid4()
    p1, _ = apply_operating_policy_update(
        expected_revision=0,
        command_id=cmd,
        actor="ops:alice",
        reason="First command",
        concentration_limits={
            "top_publisher_ceiling_pct": 15,
            "normal_publisher_ceiling_pct": 5,
            "independent_daily_cap": 2,
        },
    )
    with pytest.raises(OperatingPolicyConflictError) as exc_info:
        apply_operating_policy_update(
            expected_revision=1,
            command_id=cmd,
            actor="ops:alice",
            reason="Different payload with reused command_id",
            concentration_limits={
                "top_publisher_ceiling_pct": 20,
                "normal_publisher_ceiling_pct": 5,
                "independent_daily_cap": 2,
            },
        )
    assert exc_info.value.code == "command_id_conflict"

    # Operation-scoped read remains frozen even if a new revision commits mid-operation.
    with operating_policy_scope() as scoped:
        assert scoped is not None and scoped.revision == p1.revision == 1
        apply_operating_policy_update(
            expected_revision=1,
            command_id=uuid4(),
            actor="ops:alice",
            reason="Concurrent revision during active operation",
            concentration_limits={
                "top_publisher_ceiling_pct": 20,
                "normal_publisher_ceiling_pct": 8,
                "independent_daily_cap": 4,
            },
        )
        assert evaluate_publisher_exposure_tier("https://reuters.com/world/a") == ("reuters.com", 15, False)
    # Outside the operation scope, the new revision is active immediately.
    assert evaluate_publisher_exposure_tier("https://reuters.com/world/a") == ("reuters.com", 20, False)


def test_management_command_lifecycle_update_source_rollback_and_audit():
    src = _create_source(
        name="CLI Feed",
        domain="cli.fixture.example",
        feed_url="https://cli.fixture.example/feed.xml",
        is_active=True,
    )

    out = StringIO()
    call_command("discover_operating_policy", "show", stdout=out)
    assert json.loads(out.getvalue())["revision"] == 0

    out = StringIO()
    call_command(
        "discover_operating_policy",
        "update",
        "--expected-revision=0",
        "--actor=ops:cli",
        "--reason=Raise Reuters ceiling to 12 pct via CLI",
        "--top-publishers=reuters.com,apnews.com",
        "--top-ceiling-pct=12",
        stdout=out,
    )
    assert json.loads(out.getvalue())["policy"]["revision"] == 1

    out = StringIO()
    call_command(
        "discover_operating_policy",
        "update-source",
        "--expected-revision=1",
        "--actor=ops:cli",
        "--reason=Pause CLI feed for maintenance",
        f"--source-id={src.id}",
        "--active=false",
        stdout=out,
    )
    assert json.loads(out.getvalue())["source"]["is_active"] is False
    src.refresh_from_db()
    assert src.is_active is False

    out = StringIO()
    call_command(
        "discover_operating_policy",
        "rollback",
        "--expected-revision=2",
        "--target-revision=0",
        "--actor=ops:cli",
        "--reason=Rollback CLI test changes",
        stdout=out,
    )
    assert json.loads(out.getvalue())["policy"]["revision"] == 3
    src.refresh_from_db()
    assert src.is_active is True

    with pytest.raises(CommandError, match="revision_conflict"):
        call_command(
            "discover_operating_policy",
            "update",
            "--expected-revision=0",
            "--actor=ops:cli",
            "--reason=Stale CLI update",
            "--independent-daily-cap=3",
        )

    out = StringIO()
    call_command("discover_operating_policy", "audit", "--limit=10", stdout=out)
    entries = json.loads(out.getvalue())["entries"]
    assert len(entries) == 4
    assert entries[0]["outcome"] == "rejected"
    assert entries[0]["rejection_code"] == "revision_conflict"
    assert sum(1 for item in entries if item["outcome"] == "accepted") == 3


def test_direct_update_source_and_clear_override_restores_source_baseline():
    src = _create_source(
        name="Clearable Feed",
        domain="clearable.fixture.example",
        feed_url="https://clearable.fixture.example/rss.xml",
        is_active=True,
    )
    policy1, snap1, _ = apply_discover_source_update(
        expected_revision=0,
        command_id=uuid4(),
        actor="ops:alice",
        reason="Pause feed via source endpoint",
        source_id=src.id,
        is_active=False,
    )
    assert policy1.revision == 1 and snap1["is_active"] is False

    # Explicitly clearing source_overrides via update_policy restores DiscoverySource baseline.
    policy2, _ = apply_operating_policy_update(
        expected_revision=1,
        command_id=uuid4(),
        actor="ops:alice",
        reason="Clear temporary source overrides",
        source_overrides=[],
    )
    assert policy2.revision == 2
    src.refresh_from_db()
    assert src.is_active is True

    # Invalid rollback target fails cleanly and is audited.
    with pytest.raises(OperatingPolicyValidationError) as exc_info:
        rollback_operating_policy(
            target_revision=99,
            expected_revision=2,
            command_id=uuid4(),
            actor="ops:alice",
            reason="Invalid rollback target",
        )
    assert exc_info.value.code == "invalid_target_revision"

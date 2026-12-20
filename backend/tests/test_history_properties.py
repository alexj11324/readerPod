from itertools import product
from random import Random

import pytest
from django.conf import settings

from apps.discovery.metadata_policy import discover_owner_paywall_held
from apps.sync.service import process_revenuecat_webhook
from readerpod.settings import parse_database_url


def test_paywall_applies_only_at_domain_boundaries():
    """#440. Exercise the same host classes as the Worker."""
    rng = Random(440)
    for _ in range(100):
        domain = f"news{rng.randrange(10**8)}.example"
        for prefix, suffix, held in [
            ("", "", True),
            ("a.b.", ".", True),
            ("other", "", False),
            ("", ".other", False),
        ]:
            url = f"https://{prefix}{domain.upper()}{suffix}:443/path?q={domain}"
            assert discover_owner_paywall_held(url, {domain}) is held


@pytest.mark.parametrize("store", ["SANDBOX", "PRODUCTION", "unknown"])
def test_wrong_store_is_ignored_before_any_database_access(store, monkeypatch):
    """#609. pytest-django disallows database access here, including event deduplication."""
    monkeypatch.setattr(settings, "REVENUECAT_DJANGO_PURCHASE_ENVIRONMENT", store)
    for environment, kind in product(
        ["SANDBOX", "PRODUCTION", None, "", "production", "unknown"],
        ["INITIAL_PURCHASE", "EXPIRATION", "RENEWAL", "TRANSFER"],
    ):
        if store == environment and store in {"PRODUCTION", "SANDBOX"}:
            continue
        event = dict(
            id=f"{kind}-{environment}",
            environment=environment,
            type=kind,
            event_timestamp_ms=123456,
            app_user_id="example",
        )
        assert process_revenuecat_webhook(event) == {
            "status": "ignored_environment",
            "event_id": event["id"],
        }


def test_postgres_options_survive_query_order():
    """#73. An explicit certificate verification mode must survive URL parsing."""
    rng = Random(73)
    for _ in range(64):
        mode = rng.choice(["require", "verify-full", "verify-ca"])
        options = [
            f"sslmode={mode}",
            f"connect_timeout={rng.randint(1, 90)}",
            "application_name=tests",
        ]
        rng.shuffle(options)
        parsed = parse_database_url("postgres://user@db.example/db?" + "&".join(options))
        assert parsed["OPTIONS"]["sslmode"] == mode
        assert parsed["OPTIONS"]["application_name"] == "tests"


def test_request_correlation_round_trip_at_every_length():
    """#422. Only opaque IDs are echoed at the Worker/Django boundary."""
    from readerpod.middleware import extract_safe_request_id

    rng = Random(422)
    for length in range(1, 80):
        value = "r" + "".join(rng.choices("abcXYZ_012-", k=length - 1))
        assert extract_safe_request_id(value) == (value if 8 <= length <= 64 else "")
        for invalid in ["eyJ" + value, value + "@example.com", value + "/path", value + "?id"]:
            assert not extract_safe_request_id(invalid)

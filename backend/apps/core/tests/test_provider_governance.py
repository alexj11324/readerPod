from datetime import datetime, timezone

import pytest

from apps.core.provider_governance import (
    PROVIDER_POLICIES,
    BillingTier,
    ConcurrencyLimitExceededError,
    PaidFallbackNotApprovedError,
    SharedConcurrencyPool,
    assert_billing_allowed,
    build_scoped_cache_key,
)


def test_promo_expiration_automatically_downgrades_to_paid_and_blocks_without_approval() -> None:
    # Before 2027-01-01 08:00 UTC -> time_limited_free allowed
    before_expiry = datetime(2026, 12, 15, 0, 0, 0, tzinfo=timezone.utc)
    policy = assert_billing_allowed("fish_audio:s3-pro-free", now=before_expiry)
    assert policy.effective_tier(now=before_expiry) == BillingTier.TIME_LIMITED_FREE

    # After 2027-01-01 08:00 UTC -> automatically downgrades to PAID and blocks unless approved
    after_expiry = datetime(2027, 1, 2, 0, 0, 0, tzinfo=timezone.utc)
    assert policy.effective_tier(now=after_expiry) == BillingTier.PAID
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("fish_audio:s3-pro-free", allow_paid_fallback=False, now=after_expiry)


def test_unknown_billing_and_unapproved_paid_models_fail_closed() -> None:
    # MiMo V2.6 is marked UNKNOWN until account-verified -> ALWAYS fail-closed
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("xiaomi_mimo:mimo-v2.6-tts", allow_paid_fallback=True)

    # Fish transcribe-2-pro direct is PAID -> blocked unless allow_paid_fallback=True within budget
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed("fish_audio:transcribe-2-pro", allow_paid_fallback=False)

    # Approved within budget passes
    policy = assert_billing_allowed(
        "fish_audio:transcribe-2-pro",
        allow_paid_fallback=True,
        estimated_cost_usd=0.05,
        budget_cap_usd=0.10,
    )
    assert policy.model_id == "transcribe-2-pro"

    # Over budget fails closed
    with pytest.raises(PaidFallbackNotApprovedError):
        assert_billing_allowed(
            "fish_audio:transcribe-2-pro",
            allow_paid_fallback=True,
            estimated_cost_usd=0.25,
            budget_cap_usd=0.10,
        )


def test_shared_concurrency_pool_reserves_interactive_tts_slots_against_background_stt() -> None:
    pool = SharedConcurrencyPool(max_slots=5, reserved_interactive_slots=2)
    assert pool.max_background_slots == 3

    # 3 background STT tasks saturate background quota, leaving 2 slots for interactive TTS
    with pool.acquire(interactive=False, timeout=0.05):
        with pool.acquire(interactive=False, timeout=0.05):
            with pool.acquire(interactive=False, timeout=0.05):
                # 4th background STT task is blocked
                with pytest.raises(ConcurrencyLimitExceededError):
                    with pool.acquire(interactive=False, timeout=0.05):
                        pass
                # Interactive TTS STILL succeeds immediately on reserved slots!
                with pool.acquire(interactive=True, timeout=0.05):
                    with pool.acquire(interactive=True, timeout=0.05):
                        assert True


def test_privacy_scoped_cache_keys_isolate_zone_c_users() -> None:
    pub_a = build_scoped_cache_key(
        namespace="tts",
        content_id="art-1",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="public",
        owner_user_id="user-1",
    )
    pub_b = build_scoped_cache_key(
        namespace="tts",
        content_id="art-1",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="public",
        owner_user_id="user-2",
    )
    assert pub_a == pub_b  # Zone A public may safely share cache

    priv_a = build_scoped_cache_key(
        namespace="tts",
        content_id="art-private",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="private",
        owner_user_id="user-1",
    )
    priv_b = build_scoped_cache_key(
        namespace="tts",
        content_id="art-private",
        content_version=1,
        language="en",
        model_or_voice="edge_en_aria",
        visibility_zone="private",
        owner_user_id="user-2",
    )
    assert priv_a != priv_b  # Zone C private NEVER leaks across users
    assert "zone_c:user:user-1" in priv_a
    assert "zone_c:user:user-2" in priv_b


def test_all_registered_policies_have_verified_metadata() -> None:
    for key, policy in PROVIDER_POLICIES.items():
        assert policy.verified_at == "2026-12-07", f"{key} missing verified_at"
        assert policy.source_url.startswith("https://"), f"{key} missing source_url"

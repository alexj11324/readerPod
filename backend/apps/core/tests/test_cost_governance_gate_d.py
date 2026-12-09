"""Gate D Negative-Example Cost Governance, Atomic Admission & Fail-Closed Proof Suite (Issue #32).

Proves that EVERY prohibited/unsafe cost condition FAILS CLOSED before any outbound call:
1. Unregistered / unknown SKU
2. Missing unit price (`unit_price_microusd=None`)
3. Expired promotional free tier (auto-downgrades to paid/unknown and blocks without approval)
4. Over-quota / over-budget (per-action, per-user daily/monthly, global daily/monthly, per-provider)
5. Concurrent oversell (multi-threaded race against tight cap — zero double-spend!)
6. Free-to-paid silent escalation (`allow_paid_fallback=False`)
7. Cache-hit double billing (authorized cache hit bills 0 micro-USD; duplicate reconcile is idempotent)
8. Cancel/error refund vs unknown-actual conservative retention + gross/credit-offset/net accounting
9. Kill-switch (global, provider, SKU, and env var `READERPOD_COST_KILL_SWITCH=true`)
10. Retry storm & oversized input/output/audio/timeout caps
11. Direct gateway bypass (`routed_via_gateway=False` or non-CF-AIG URL)
12. Folio (`backend/apps/ai_companion/service.py`) wired admission proof (0 spy calls on reject!)
13. Discover #11 background AI spy injection & implicit trigger rejection
14. Zone C private cache leakage (missing `owner_user_id` fails closed!)
15. Reproducible `unit_economics_report.py` dry-run verification (zero fabricated live bills!)
"""

from __future__ import annotations

import json
import threading
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

import pytest

from apps.ai_companion.service import (
    CloudflareAIGatewayLLMProvider,
    CoReaderGatewayTimeoutError,
    LLMRequestContext,
)
from apps.core.ai_gateway import CloudflareAIGatewayClient
from apps.core.provider_governance import (
    DEFAULT_REGISTRY_PATH,
    DISCOVER_DAILY_CANDIDATE_MAX,
    DISCOVER_DAILY_CANDIDATE_MIN,
    SKU_REGISTRY,
    ApprovalStatus,
    BillingTier,
    BillingUnit,
    BudgetAdmissionController,
    BudgetAdmissionError,
    BudgetLimits,
    BudgetRejectionReason,
    CommercialStatus,
    PaidFallbackNotApprovedError,
    SkuPricingSpec,
    assert_discover_candidate_budget,
    assert_discover_provider_allowed,
    assert_explicit_user_trigger_for_ai,
    build_scoped_cache_key,
    is_cloudflare_gateway_url,
)

PRE_PROMO = datetime(2026, 12, 15, 0, 0, 0, tzinfo=timezone.utc)
POST_PROMO = datetime(2027, 1, 2, 0, 0, 0, tzinfo=timezone.utc)


def test_pricing_registry_json_schema_completeness_and_valid_enums() -> None:
    raw = json.loads(Path(DEFAULT_REGISTRY_PATH).read_text(encoding="utf-8"))
    assert raw["currency"] == "USD"
    assert raw["live_billing_status"] == "unknown_requires_readonly_billing_token"
    assert raw["discover_contract"]["daily_candidate_min"] == 420
    assert raw["discover_contract"]["daily_candidate_max"] == 700
    assert raw["discover_contract"]["zero_background_ai"] is True

    valid_units = {u.value for u in BillingUnit}
    valid_approvals = {a.value for a in ApprovalStatus}
    required_fields = {
        "sku_id",
        "provider",
        "capability",
        "billing_unit",
        "currency",
        "unit_price_microusd",
        "official_pricing_url",
        "verified_at",
        "account_or_zone",
        "free_tier_quota",
        "credit_offset_microusd",
        "promo_expires_at",
        "approval_status",
        "commercial_terms_verified",
    }

    for key, entry in raw["skus"].items():
        missing = required_fields - set(entry.keys())
        assert not missing, f"SKU {key} missing required fields: {missing}"
        assert entry["sku_id"] == key
        assert entry["currency"] == "USD"
        assert entry["billing_unit"] in valid_units
        assert entry["approval_status"] in valid_approvals
        assert entry["official_pricing_url"].startswith("https://")
        assert isinstance(entry["commercial_terms_verified"], bool)
        if entry["unit_price_microusd"] is not None:
            assert isinstance(entry["unit_price_microusd"], int)
            assert entry["unit_price_microusd"] >= 0


def test_unregistered_sku_and_missing_price_fail_closed() -> None:
    ctl = BudgetAdmissionController()

    # 1. Unregistered SKU -> UNKNOWN_SKU
    with pytest.raises(BudgetAdmissionError) as exc_unknown:
        ctl.reserve_budget(
            sku_id="openai:gpt-5-unregistered",
            action="folio:qa",
            user_id="user-1",
            estimated_units=1000,
            allow_paid_fallback=True,
        )
    assert exc_unknown.value.reason == BudgetRejectionReason.UNKNOWN_SKU

    # 2. Missing price on registered unapproved SKU (xiaomi_mimo:mimo-v2.6-tts) -> fail closed
    with pytest.raises(BudgetAdmissionError) as exc_unapproved:
        ctl.reserve_budget(
            sku_id="xiaomi_mimo:mimo-v2.6-tts",
            action="tts:synthesize",
            user_id="user-1",
            estimated_units=1000,
            allow_paid_fallback=True,
        )
    assert exc_unapproved.value.reason == BudgetRejectionReason.UNAPPROVED_SKU

    # 3. Missing price on disabled_by_default SKU (exa:search) -> fail closed even with allow_paid_fallback=True
    with pytest.raises(BudgetAdmissionError) as exc_missing_price:
        ctl.reserve_budget(
            sku_id="exa:search",
            action="discover:search",
            user_id="user-1",
            estimated_units=1,
            allow_paid_fallback=True,
        )
    assert exc_missing_price.value.reason == BudgetRejectionReason.MISSING_PRICE

    # 4. Missing price on PlanetScale Postgres SKU -> fail closed
    with pytest.raises(BudgetAdmissionError) as exc_pg:
        ctl.reserve_budget(
            sku_id="planetscale:postgres_storage",
            action="db:storage",
            user_id="system",
            estimated_units=10,
            allow_paid_fallback=True,
        )
    assert exc_pg.value.reason == BudgetRejectionReason.UNAPPROVED_SKU


def test_expired_promo_fails_closed_without_approval_and_when_post_promo_price_missing() -> None:
    ctl = BudgetAdmissionController()

    # Before promo expiry -> free $0 admitted
    res = ctl.reserve_budget(
        sku_id="vercel_ai_gateway:fish-audio/s3-pro",
        action="tts:stream",
        user_id="user-1",
        estimated_units=5000,
        allow_paid_fallback=False,
        trigger="user_tap_tts",
        now=PRE_PROMO,
    )
    assert res.reserved_gross_microusd == 0
    ctl.reconcile_reservation(res.reservation_id, actual_units=5000, succeeded=True, now=PRE_PROMO)

    # After 2027-01-01 08:00 UTC -> automatically downgrades to PAID and FAILS CLOSED if allow_paid_fallback=False
    with pytest.raises(BudgetAdmissionError) as exc_expired:
        ctl.reserve_budget(
            sku_id="vercel_ai_gateway:fish-audio/s3-pro",
            action="tts:stream",
            user_id="user-1",
            estimated_units=5000,
            allow_paid_fallback=False,
            trigger="user_tap_tts",
            now=POST_PROMO,
        )
    assert exc_expired.value.reason == BudgetRejectionReason.PROMO_EXPIRED

    # Promo SKU whose post-promo price is unknown MUST fail closed even when allow_paid_fallback=True
    custom_registry = dict(SKU_REGISTRY)
    custom_registry["promo:unknown_after"] = SkuPricingSpec(
        sku_id="promo:unknown_after",
        provider="promo_vendor",
        model_id="promo-model",
        capability="tts",
        billing_tier=BillingTier.TIME_LIMITED_FREE,
        billing_unit=BillingUnit.CHAR,
        unit_scale=1_000_000,
        currency="USD",
        unit_price_microusd=0,
        post_promo_unit_price_microusd=None,
        official_pricing_url="https://example.com/pricing",
        verified_at="2026-12-09",
        account_or_zone="test",
        free_tier_quota=None,
        credit_offset_microusd=0,
        promo_expires_at=datetime(2027, 1, 1, 8, 0, 0, tzinfo=timezone.utc),
        approval_status=ApprovalStatus.APPROVED_FREE_FIRST,
        commercial_terms_verified=True,
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        gateway_required=False,
        quota_note="unknown post promo rate",
        max_concurrency=2,
        timeout_seconds=10.0,
        max_retries=1,
        max_input_units=50_000,
        max_output_units=None,
        max_audio_seconds=3600,
        legacy_policy_modality="tts",
        include_in_provider_policies=False,
    )
    ctl_custom = BudgetAdmissionController(registry=custom_registry)
    with pytest.raises(BudgetAdmissionError) as exc_unknown_post:
        ctl_custom.reserve_budget(
            sku_id="promo:unknown_after",
            action="tts:stream",
            user_id="user-1",
            estimated_units=1000,
            allow_paid_fallback=True,
            trigger="user_tap_tts",
            now=POST_PROMO,
        )
    assert exc_unknown_post.value.reason == BudgetRejectionReason.PROMO_EXPIRED


def test_over_quota_and_free_to_paid_escalation_fail_closed() -> None:
    # Free-to-paid silent escalation blocked
    ctl = BudgetAdmissionController()
    for paid_sku in (
        "firecrawl:cloud",
        "fish_audio:transcribe-2-pro",
        "google_vertex_ai:gemini-3.8-flash",
        "typesafe:jev-1.14.0",
    ):
        with pytest.raises(BudgetAdmissionError) as exc:
            ctl.reserve_budget(
                sku_id=paid_sku,
                action="test:escalation",
                user_id="user-1",
                estimated_units=1,
                allow_paid_fallback=False,
                now=PRE_PROMO,
            )
        assert exc.value.reason == BudgetRejectionReason.PAID_FALLBACK_DISALLOWED

    # Per-action, per-user daily, per-user monthly, global daily, global monthly, provider monthly caps
    scenarios = [
        (
            BudgetLimits(per_action_microusd=500),
            BudgetRejectionReason.ACTION_BUDGET_EXCEEDED,
        ),
        (
            BudgetLimits(per_user_daily_microusd=500),
            BudgetRejectionReason.USER_DAILY_BUDGET_EXCEEDED,
        ),
        (
            BudgetLimits(per_user_monthly_microusd=500),
            BudgetRejectionReason.USER_MONTHLY_BUDGET_EXCEEDED,
        ),
        (
            BudgetLimits(global_daily_microusd=500),
            BudgetRejectionReason.GLOBAL_DAILY_BUDGET_EXCEEDED,
        ),
        (
            BudgetLimits(global_monthly_microusd=500),
            BudgetRejectionReason.GLOBAL_MONTHLY_BUDGET_EXCEEDED,
        ),
        (
            BudgetLimits(per_provider_monthly_microusd=500),
            BudgetRejectionReason.PROVIDER_MONTHLY_BUDGET_EXCEEDED,
        ),
    ]
    for limits, expected_reason in scenarios:
        scoped = BudgetAdmissionController(default_limits=limits)
        with pytest.raises(BudgetAdmissionError) as exc:
            scoped.reserve_budget(
                sku_id="firecrawl:cloud",  # 1 credit = 1,000 micro-USD > 500 cap
                action="extract:fallback",
                user_id="user-1",
                estimated_units=1,
                allow_paid_fallback=True,
                now=PRE_PROMO,
            )
        assert exc.value.reason == expected_reason
        assert exc.value.http_status == 429


def test_concurrent_oversell_prevented_atomically_under_thread_contention() -> None:
    """16 threads race for a 3,000 micro-USD budget where each call costs 1,000 micro-USD.

    EXACTLY 3 reservations MUST succeed and 13 MUST fail closed — zero oversell/double-spend!
    """
    ctl = BudgetAdmissionController(
        default_limits=BudgetLimits(
            global_monthly_microusd=3_000,
            per_provider_monthly_microusd=3_000,
        )
    )
    barrier = threading.Barrier(16)
    succeeded_ids: list[str] = []
    rejected_reasons: list[BudgetRejectionReason] = []
    result_lock = threading.Lock()

    def worker(idx: int) -> None:
        barrier.wait()
        try:
            res = ctl.reserve_budget(
                sku_id="firecrawl:cloud",
                action="extract:concurrent",
                user_id=f"user-{idx}",
                estimated_units=1,  # 1,000 micro-USD each
                allow_paid_fallback=True,
                now=PRE_PROMO,
            )
            with result_lock:
                succeeded_ids.append(res.reservation_id)
        except BudgetAdmissionError as exc:
            with result_lock:
                rejected_reasons.append(exc.reason)

    with ThreadPoolExecutor(max_workers=16) as pool:
        futures = [pool.submit(worker, i) for i in range(16)]
        for fut in futures:
            fut.result()

    assert len(succeeded_ids) == 3
    assert len(rejected_reasons) == 13
    assert all(r == BudgetRejectionReason.GLOBAL_MONTHLY_BUDGET_EXCEEDED for r in rejected_reasons)
    summary = ctl.get_spend_summary()
    assert summary.total_committed_gross_microusd == 3_000
    assert summary.active_reservation_count == 3


def test_cache_hit_zero_bill_idempotent_reconcile_refund_unknown_retention_and_credit_offset() -> None:
    ctl = BudgetAdmissionController(
        default_limits=BudgetLimits(
            credit_offset_pool_microusd=1_500,
        )
    )

    # 1. Cache hit -> 0 micro-USD reserved & settled immediately (never double-bills)
    hit = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:article",
        user_id="user-1",
        estimated_units=10_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        cache_hit=True,
        now=PRE_PROMO,
    )
    assert hit.reserved_gross_microusd == 0
    assert hit.cache_hit is True
    # Reconciling a cache-hit reservation is idempotent and stays 0
    r_hit = ctl.reconcile_reservation(hit.reservation_id, actual_units=10_000, succeeded=True)
    assert r_hit.outcome == "cache_hit_zero_bill"
    assert r_hit.gross_microusd == 0

    # 2. Cancelled / failed call -> 100% idempotent refund
    res_cancel = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:article",
        user_id="user-1",
        estimated_units=10_000,  # 1,500 micro-USD
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        now=PRE_PROMO,
    )
    assert res_cancel.reserved_gross_microusd == 1_500
    rec1 = ctl.reconcile_reservation(res_cancel.reservation_id, succeeded=False, cancelled=True)
    rec2 = ctl.reconcile_reservation(res_cancel.reservation_id, succeeded=True, actual_units=10_000)
    assert rec1.outcome == "refunded"
    assert rec1.gross_microusd == 0
    assert rec2.audit_id == rec1.audit_id  # strictly idempotent!

    # 3. Completed call with unknown actuals -> retains conservative estimate (never silently $0)
    res_unknown = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:article",
        user_id="user-1",
        estimated_units=10_000,  # 1,500 micro-USD, covered by 1,500 credit offset pool
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        now=PRE_PROMO,
    )
    rec_unk = ctl.reconcile_reservation(res_unknown.reservation_id, succeeded=True)
    assert rec_unk.outcome == "retained_unknown_actual"
    assert rec_unk.is_estimated is True
    assert rec_unk.gross_microusd == 1_500
    assert rec_unk.credit_offset_microusd == 1_500
    assert rec_unk.net_microusd == 0

    # 4. Next call after credit pool exhausted -> net spend rises accurately (gross = credit + net)
    res_net = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:article",
        user_id="user-1",
        estimated_units=10_000,  # 1,500 micro-USD
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        now=PRE_PROMO,
    )
    rec_net = ctl.reconcile_reservation(res_net.reservation_id, actual_units=8_000, succeeded=True)
    assert rec_net.outcome == "reconciled"
    assert rec_net.is_estimated is False
    assert rec_net.gross_microusd == 1_200
    assert rec_net.credit_offset_microusd == 0
    assert rec_net.net_microusd == 1_200

    summary = ctl.get_spend_summary()
    assert summary.gross_settled_microusd == 2_700
    assert summary.credit_offset_settled_microusd == 1_500
    assert summary.net_settled_microusd == 1_200
    assert summary.active_reservation_count == 0
    assert len(ctl.get_audit_trail()) >= 6


def test_kill_switch_retry_storm_resource_caps_and_gateway_bypass_fail_closed(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    ctl = BudgetAdmissionController()

    # 1. Direct gateway bypass blocked for gateway-required SKUs
    assert is_cloudflare_gateway_url("https://gateway.ai.cloudflare.com/v1/acc/gw/compat") is True
    assert is_cloudflare_gateway_url("https://api.openai.com/v1/chat/completions") is False
    with pytest.raises(BudgetAdmissionError) as exc_gw:
        ctl.reserve_budget(
            sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
            action="folio:qa",
            user_id="user-1",
            estimated_units=500,
            allow_paid_fallback=True,
            routed_via_gateway=False,
            trigger="user_tap_folio",
        )
    assert exc_gw.value.reason == BudgetRejectionReason.GATEWAY_BYPASS_DETECTED

    with pytest.raises(BudgetAdmissionError) as exc_gw_url:
        ctl.reserve_budget(
            sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
            action="folio:qa",
            user_id="user-1",
            estimated_units=500,
            allow_paid_fallback=True,
            routed_via_gateway=True,
            gateway_url="https://api.openai.com/v1/chat/completions",
            trigger="user_tap_folio",
        )
    assert exc_gw_url.value.reason == BudgetRejectionReason.GATEWAY_BYPASS_DETECTED

    # 2. Retry storm blocked (`retry_count > max_retries`)
    with pytest.raises(BudgetAdmissionError) as exc_retry:
        ctl.reserve_budget(
            sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
            action="folio:qa",
            user_id="user-1",
            estimated_units=500,
            allow_paid_fallback=True,
            retry_count=5,
            trigger="user_tap_folio",
        )
    assert exc_retry.value.reason == BudgetRejectionReason.RETRY_LIMIT_EXCEEDED

    # 3. Oversized input / output / audio / timeout blocked
    with pytest.raises(BudgetAdmissionError) as exc_in:
        ctl.reserve_budget(
            sku_id="typesafe:jev-1.14.0",
            action="discover:rank",
            estimated_units=100_000,  # > 64,000 cap
            allow_paid_fallback=True,
        )
    assert exc_in.value.reason == BudgetRejectionReason.INPUT_LIMIT_EXCEEDED

    with pytest.raises(BudgetAdmissionError) as exc_out:
        ctl.reserve_budget(
            sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
            action="folio:qa",
            estimated_units=500,
            output_units=50_000,  # > 16,384 cap
            allow_paid_fallback=True,
            trigger="user_tap_folio",
        )
    assert exc_out.value.reason == BudgetRejectionReason.OUTPUT_LIMIT_EXCEEDED

    with pytest.raises(BudgetAdmissionError) as exc_audio:
        ctl.reserve_budget(
            sku_id="fish_audio:transcribe-2-pro",
            action="stt:transcribe",
            estimated_units=3600,
            audio_seconds=20_000,  # > 7,200 cap
            allow_paid_fallback=True,
            trigger="user_tap_stt",
        )
    assert exc_audio.value.reason == BudgetRejectionReason.AUDIO_LIMIT_EXCEEDED

    with pytest.raises(BudgetAdmissionError) as exc_to:
        ctl.reserve_budget(
            sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
            action="folio:qa",
            estimated_units=500,
            timeout_seconds=120.0,  # > 45s cap
            allow_paid_fallback=True,
            trigger="user_tap_folio",
        )
    assert exc_to.value.reason == BudgetRejectionReason.TIMEOUT_LIMIT_EXCEEDED

    # 4. Kill-switch (SKU-scoped and global env var)
    ctl.set_kill_switch("typesafe:jev-1.14.0", active=True)
    with pytest.raises(BudgetAdmissionError) as exc_ks:
        ctl.reserve_budget(
            sku_id="typesafe:jev-1.14.0",
            action="discover:rank",
            estimated_units=1000,
            allow_paid_fallback=True,
        )
    assert exc_ks.value.reason == BudgetRejectionReason.KILL_SWITCH_ACTIVE
    ctl.set_kill_switch("typesafe:jev-1.14.0", active=False)

    monkeypatch.setenv("READERPOD_COST_KILL_SWITCH", "true")
    with pytest.raises(BudgetAdmissionError) as exc_env_ks:
        ctl.reserve_budget(
            sku_id="direct_http:beautifulsoup",
            action="extract:http",
            estimated_units=1,
        )
    assert exc_env_ks.value.reason == BudgetRejectionReason.KILL_SWITCH_ACTIVE


def test_discover_zero_background_ai_and_implicit_trigger_guards_block_spies() -> None:
    ctl = BudgetAdmissionController()

    # Daily candidate budget 420-700
    assert_discover_candidate_budget(DISCOVER_DAILY_CANDIDATE_MIN)
    assert_discover_candidate_budget(DISCOVER_DAILY_CANDIDATE_MAX)
    with pytest.raises(BudgetAdmissionError) as exc_cand:
        assert_discover_candidate_budget(701)
    assert exc_cand.value.reason == BudgetRejectionReason.DISCOVER_POLICY_VIOLATION

    # Discover context blocks ALL background translation/summary/TTS/STT/embedding/paid-search
    for forbidden in (
        "google_vertex_ai:gemini-3.8-flash",
        "google_vertex_ai:gemini-3.8-flash-batch",
        "cloudflare_ai_gateway:gemini-2.5-flash",
        "edge_tts:neural",
        "vercel_ai_gateway:fish-audio/s3-pro",
        "vercel_ai_gateway:fish-audio/transcribe-2-pro",
        "firecrawl:cloud",
        "exa:search",
        "apify:actor",
        "google_vertex_ai:gemini-embedding-001",
    ):
        with pytest.raises(PaidFallbackNotApprovedError):
            assert_discover_provider_allowed(forbidden)
        with pytest.raises(BudgetAdmissionError) as exc_disc:
            ctl.reserve_budget(
                sku_id=forbidden,
                action="discover:background",
                user_id="system",
                estimated_units=10,
                allow_paid_fallback=True,
                context="discover",
            )
        assert exc_disc.value.reason == BudgetRejectionReason.DISCOVER_POLICY_VIOLATION

    # Implicit user actions (save/open/scroll/refresh/sync/cron/queue_prewarm) trigger 0 AI calls
    for implicit in ("save", "open", "scroll", "refresh", "sync", "cron", "queue_prewarm"):
        with pytest.raises(BudgetAdmissionError) as exc_imp:
            assert_explicit_user_trigger_for_ai(implicit, capability="translation")
        assert exc_imp.value.reason == BudgetRejectionReason.IMPLICIT_AI_TRIGGER_FORBIDDEN

        with pytest.raises(BudgetAdmissionError) as exc_res_imp:
            ctl.reserve_budget(
                sku_id="google_vertex_ai:gemini-3.8-flash",
                action="reader:implicit",
                user_id="user-1",
                estimated_units=1000,
                allow_paid_fallback=True,
                trigger=implicit,
            )
        assert exc_res_imp.value.reason == BudgetRejectionReason.IMPLICIT_AI_TRIGGER_FORBIDDEN


def test_zone_c_private_cache_key_fails_closed_without_owner_user_id() -> None:
    with pytest.raises(ValueError, match="owner_user_id"):
        build_scoped_cache_key(
            namespace="tts",
            content_id="private-art-1",
            content_version=1,
            language="en",
            model_or_voice="edge_en_aria",
            visibility_zone="private",
            owner_user_id=None,
        )
    with pytest.raises(ValueError, match="owner_user_id"):
        build_scoped_cache_key(
            namespace="translation",
            content_id="private-art-1",
            content_version=1,
            language="zh-Hans",
            model_or_voice="gemini-3.8-flash",
            visibility_zone="private",
            owner_user_id="   ",
        )


def test_folio_provider_enforces_budget_admission_gateway_check_and_refunds_on_timeout() -> None:
    """Proves backend/apps/ai_companion/service.py is wired to Gate D SSOT (previously ungated)."""
    spy_calls = 0

    class SpyOpenAIClient:
        def __init__(self, *, should_timeout: bool = False) -> None:
            self._should_timeout = should_timeout
            self.chat = SimpleNamespace(completions=SimpleNamespace(create=self._create))

        def _create(self, **kwargs):
            nonlocal spy_calls
            spy_calls += 1
            if self._should_timeout:
                raise TimeoutError("simulated upstream timeout")
            return SimpleNamespace(
                choices=[
                    SimpleNamespace(
                        message=SimpleNamespace(
                            content=json.dumps(
                                {
                                    "answer_sections": [
                                        {
                                            "evidence_kind": "in_article",
                                            "body_markdown": "Grounded answer [1].",
                                            "citation_indices": [1],
                                            "external_ref_indices": [],
                                        }
                                    ],
                                    "citations": [
                                        {
                                            "citation_index": 1,
                                            "locator_id": "blk_v1_0000_1111aaaa",
                                            "quoted_snippet": "Grounded text",
                                        }
                                    ],
                                    "external_sources": [],
                                }
                            )
                        )
                    )
                ],
                usage=SimpleNamespace(prompt_tokens=2000, completion_tokens=500),
            )

    ctx = LLMRequestContext(
        article_title="Gate D Article",
        action_kind="qa",
        prompt="Summarize key cost controls.",
        response_language="en",
        allow_external_context=False,
        is_private_article=True,
        selected_locator_ids=[],
        selected_quote="",
        context_blocks=[("blk_v1_0000_1111aaaa", "Grounded text about cost governance.")],
        user_id="user-gate-d",
    )

    # 1. allow_paid_fallback=False blocks BEFORE LLM call (0 spy calls)
    ctl = BudgetAdmissionController()
    blocked_provider = CloudflareAIGatewayLLMProvider(
        client=SpyOpenAIClient(),
        allow_paid_fallback=False,
        budget_admission=ctl,
    )
    with pytest.raises(PaidFallbackNotApprovedError):
        blocked_provider.generate(ctx)
    assert spy_calls == 0

    # 2. Unregistered model fails closed BEFORE LLM call (0 spy calls)
    unknown_provider = CloudflareAIGatewayLLMProvider(
        client=SpyOpenAIClient(),
        model="unregistered/expensive-model-v9",
        allow_paid_fallback=True,
        budget_admission=ctl,
    )
    with pytest.raises(BudgetAdmissionError) as exc_unk:
        unknown_provider.generate(ctx)
    assert exc_unk.value.reason == BudgetRejectionReason.UNKNOWN_SKU
    assert spy_calls == 0

    # 3. Exhausted budget cap fails closed BEFORE LLM call (0 spy calls)
    tight_ctl = BudgetAdmissionController(
        default_limits=BudgetLimits(per_user_daily_microusd=1)
    )
    over_budget_provider = CloudflareAIGatewayLLMProvider(
        client=SpyOpenAIClient(),
        allow_paid_fallback=True,
        budget_admission=tight_ctl,
    )
    with pytest.raises(BudgetAdmissionError) as exc_cap:
        over_budget_provider.generate(ctx)
    assert exc_cap.value.reason == BudgetRejectionReason.USER_DAILY_BUDGET_EXCEEDED
    assert spy_calls == 0

    # 4. Direct non-Cloudflare gateway URL fails closed BEFORE network call
    bypass_gw = CloudflareAIGatewayClient(
        compat_url="https://api.openai.com/v1",
        provider_api_key="fake-key",
        allow_in_tests=True,
    )
    bypass_provider = CloudflareAIGatewayLLMProvider(
        gateway_client=bypass_gw,
        allow_paid_fallback=True,
        budget_admission=ctl,
    )
    with pytest.raises(BudgetAdmissionError) as exc_bypass:
        bypass_provider.generate(ctx)
    assert exc_bypass.value.reason == BudgetRejectionReason.GATEWAY_BYPASS_DETECTED

    # 5. Timeout triggers idempotent 100% budget refund
    refund_ctl = BudgetAdmissionController()
    timeout_provider = CloudflareAIGatewayLLMProvider(
        client=SpyOpenAIClient(should_timeout=True),
        allow_paid_fallback=True,
        budget_admission=refund_ctl,
    )
    with pytest.raises(CoReaderGatewayTimeoutError):
        timeout_provider.generate(ctx)
    assert refund_ctl.get_spend_summary().gross_settled_microusd == 0
    assert refund_ctl.get_spend_summary().active_reservation_count == 0
    assert refund_ctl.get_audit_trail()[-1].outcome == "refunded"

    # 6. Successful call reconciles exact registry micro-USD (2000 input @ $0.15/M = 300 + 500 output @ $0.60/M = 300 -> 600 microUSD)
    ok_ctl = BudgetAdmissionController()
    ok_provider = CloudflareAIGatewayLLMProvider(
        client=SpyOpenAIClient(should_timeout=False),
        allow_paid_fallback=True,
        budget_admission=ok_ctl,
    )
    gen = ok_provider.generate(ctx)
    assert ok_ctl.get_spend_summary().gross_settled_microusd == 600
    assert str(gen.estimated_cost_usd) == "0.000600"
    assert ok_ctl.get_audit_trail()[-1].outcome == "reconciled"


def test_unit_economics_dry_run_report_is_deterministic_and_never_fabricates_live_billing() -> None:
    from scripts.unit_economics_report import build_unit_economics_report

    report = build_unit_economics_report()
    assert report["mode"] == "estimated_dry_run"
    assert report["live_bill_status"] == "unknown_requires_readonly_billing_token"
    assert report["currency"] == "USD"
    assert report["discover_daily"]["background_translation_summary_tts_stt_prewarm"]["microusd"] == 0
    assert report["discover_daily"]["jev_700_candidates_per_day_worst_case"]["monthly_30d"]["microusd"] < 5_000_000
    assert report["infrastructure_and_ci"]["planetscale_postgres"]["estimated_cost"]["microusd"] is None
    assert report["tts"]["xiaomi_mimo_v26_tts"]["microusd"] is None
    assert report["dry_run_admission_ledger_summary"]["active_reservations"] == 0


def test_default_budget_limits_and_folio_singleton_enforce_non_none_safety_caps(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Proves neither BudgetAdmissionController nor production _active_llm_provider runs with None caps."""
    from apps.ai_companion.service import _active_llm_provider, default_folio_budget_limits

    defaults = BudgetLimits.default_fail_closed()
    assert defaults.per_action_microusd is not None and defaults.per_action_microusd > 0
    assert defaults.per_user_daily_microusd is not None and defaults.per_user_daily_microusd > 0
    assert defaults.per_user_monthly_microusd is not None and defaults.per_user_monthly_microusd > 0
    assert defaults.global_daily_microusd is not None and defaults.global_daily_microusd > 0
    assert defaults.global_monthly_microusd is not None and defaults.global_monthly_microusd > 0
    assert defaults.per_provider_monthly_microusd is not None and defaults.per_provider_monthly_microusd > 0

    assert isinstance(_active_llm_provider, CloudflareAIGatewayLLMProvider)
    assert _active_llm_provider._budget_cap_usd is not None and _active_llm_provider._budget_cap_usd > 0
    assert _active_llm_provider._budget_limits is not None
    assert _active_llm_provider._budget_limits.per_user_daily_microusd is not None
    assert _active_llm_provider._budget_limits.per_provider_monthly_microusd is not None

    # Env overrides apply cleanly
    monkeypatch.setenv("READERPOD_FOLIO_DAILY_CAP_MICROUSD", "123456")
    monkeypatch.setenv("READERPOD_PROVIDER_MONTHLY_CAP_MICROUSD", "987654")
    overridden = default_folio_budget_limits()
    assert overridden.per_user_daily_microusd == 123_456
    assert overridden.per_provider_monthly_microusd == 987_654


def test_bounded_o1_reservation_and_audit_ring_buffer_never_leaks_memory() -> None:
    """Proves settled reservations and audit records evict cleanly under bounded caps."""
    ctl = BudgetAdmissionController(
        default_limits=BudgetLimits(
            per_action_microusd=100_000,
            per_user_daily_microusd=10_000_000,
            per_user_monthly_microusd=10_000_000,
            global_daily_microusd=10_000_000,
            global_monthly_microusd=10_000_000,
            per_provider_monthly_microusd=10_000_000,
        ),
        max_audit_records=50,
        max_settled_cache=30,
        max_bucket_entries=32,
    )
    for idx in range(200):
        res = ctl.reserve_budget(
            sku_id="firecrawl:cloud",
            action="extract:bounded_stress",
            user_id=f"user-{idx % 40}",
            estimated_units=1,  # 1,000 microUSD
            allow_paid_fallback=True,
            idempotency_key=f"idem-{idx}",
            now=PRE_PROMO,
        )
        ctl.reconcile_reservation(res.reservation_id, actual_units=1, succeeded=True, now=PRE_PROMO)

    summary = ctl.get_spend_summary()
    assert summary.gross_settled_microusd == 200_000
    assert summary.gross_reserved_inflight_microusd == 0
    assert summary.active_reservation_count == 0
    assert len(ctl._active_reservations) == 0
    assert len(ctl._settled_reservations) == 30
    assert len(ctl._by_idempotency_key) == 30
    assert len(ctl.get_audit_trail()) == 50
    assert len(ctl._settled_user_day) <= 32


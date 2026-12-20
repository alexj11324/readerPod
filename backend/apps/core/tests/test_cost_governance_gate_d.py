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


def test_concurrency_cap_enforced_atomically_and_released_on_success_cancel_and_error() -> None:
    """12 threads race on a SKU with max_concurrency=3: exactly 3 admit, 9 fail closed with 429, and all 3 slots release cleanly."""
    ctl = BudgetAdmissionController(
        default_limits=BudgetLimits(
            per_action_microusd=100_000,
            per_user_daily_microusd=10_000_000,
            per_user_monthly_microusd=10_000_000,
            global_daily_microusd=10_000_000,
            global_monthly_microusd=10_000_000,
            per_provider_monthly_microusd=10_000_000,
            max_concurrency=3,
        )
    )
    barrier = threading.Barrier(12)
    admitted: list[str] = []
    rejected: list[tuple[BudgetRejectionReason, int]] = []
    lock = threading.Lock()

    def worker(idx: int) -> None:
        barrier.wait()
        try:
            res = ctl.reserve_budget(
                sku_id="firecrawl:cloud",
                action="extract:conc_test",
                user_id=f"user-{idx}",
                estimated_units=1,
                allow_paid_fallback=True,
                now=PRE_PROMO,
            )
            with lock:
                admitted.append(res.reservation_id)
        except BudgetAdmissionError as exc:
            with lock:
                rejected.append((exc.reason, exc.http_status))

    with ThreadPoolExecutor(max_workers=12) as pool:
        for fut in [pool.submit(worker, i) for i in range(12)]:
            fut.result()

    assert len(admitted) == 3
    assert len(rejected) == 9
    assert all(r == BudgetRejectionReason.CONCURRENCY_LIMIT_EXCEEDED and s == 429 for r, s in rejected)
    assert ctl.get_active_concurrency("firecrawl:cloud") == 3
    assert ctl.get_spend_summary().gross_reserved_inflight_microusd == 3_000

    # Release via all 3 terminal outcomes: success, cancelled refund, failed refund
    ctl.reconcile_reservation(admitted[0], actual_units=1, succeeded=True, now=PRE_PROMO)
    ctl.reconcile_reservation(admitted[1], succeeded=False, cancelled=True, now=PRE_PROMO)
    ctl.reconcile_reservation(admitted[2], succeeded=False, now=PRE_PROMO)

    assert ctl.get_active_concurrency("firecrawl:cloud") == 0
    assert ctl.get_active_concurrency() == 0
    summary = ctl.get_spend_summary()
    assert summary.gross_settled_microusd == 1_000
    assert summary.gross_reserved_inflight_microusd == 0

    # Slots are fully freed -> next call succeeds immediately
    followup = ctl.reserve_budget(
        sku_id="firecrawl:cloud",
        action="extract:conc_followup",
        user_id="user-next",
        estimated_units=1,
        allow_paid_fallback=True,
        now=PRE_PROMO,
    )
    ctl.reconcile_reservation(followup.reservation_id, actual_units=1, succeeded=True, now=PRE_PROMO)
    assert ctl.get_spend_summary().gross_settled_microusd == 2_000


def test_retry_after_refund_remeters_cleanly_while_replay_after_success_never_double_bills() -> None:
    """Proves idempotency_key re-admits after refund (no free retry bypass), deduplicates after success, and survives LRU eviction."""
    ctl = BudgetAdmissionController(max_settled_cache=3)

    # 1. Attempt 1 reserves -> upstream 429/error -> refunded (0 microUSD)
    r1 = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:retry_test",
        user_id="user-retry",
        estimated_units=10_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        idempotency_key="idem-retry-1",
        now=PRE_PROMO,
    )
    # Concurrent in-flight duplicate with same idempotency_key reuses active reservation (no double-reserve)
    r1_dup = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:retry_test",
        user_id="user-retry",
        estimated_units=10_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        idempotency_key="idem-retry-1",
        now=PRE_PROMO,
    )
    assert r1_dup.reservation_id == r1.reservation_id
    assert ctl.get_active_concurrency("google_vertex_ai:gemini-3.8-flash") == 1

    rec1 = ctl.reconcile_reservation(r1.reservation_id, succeeded=False, cancelled=True, now=PRE_PROMO)
    assert rec1.outcome == "refunded"
    assert ctl.get_spend_summary().gross_settled_microusd == 0

    # 2. Attempt 2 retries with SAME idempotency_key -> MUST get a fresh reservation (respects kill-switch & budget!)
    ctl.set_kill_switch("global", active=True)
    with pytest.raises(BudgetAdmissionError) as exc_ks:
        ctl.reserve_budget(
            sku_id="google_vertex_ai:gemini-3.8-flash",
            action="translate:retry_test",
            user_id="user-retry",
            estimated_units=10_000,
            allow_paid_fallback=True,
            trigger="user_tap_translate",
            retry_count=1,
            idempotency_key="idem-retry-1",
            now=PRE_PROMO,
        )
    assert exc_ks.value.reason == BudgetRejectionReason.KILL_SWITCH_ACTIVE
    ctl.set_kill_switch("global", active=False)

    r2 = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:retry_test",
        user_id="user-retry",
        estimated_units=10_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        retry_count=1,
        idempotency_key="idem-retry-1",
        now=PRE_PROMO,
    )
    assert r2.reservation_id != r1.reservation_id
    rec2 = ctl.reconcile_reservation(r2.reservation_id, actual_units=8_000, succeeded=True, now=PRE_PROMO)
    assert rec2.outcome == "reconciled"
    assert rec2.gross_microusd == 1_200
    assert ctl.get_spend_summary().gross_settled_microusd == 1_200

    # 3. Attempt 3 replays SAME idempotency_key AFTER success -> idempotent replay, ZERO double-charge!
    r3 = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:retry_test",
        user_id="user-retry",
        estimated_units=10_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        idempotency_key="idem-retry-1",
        now=PRE_PROMO,
    )
    assert r3.reservation_id == r2.reservation_id
    rec3 = ctl.reconcile_reservation(r3.reservation_id, actual_units=8_000, succeeded=True, now=PRE_PROMO)
    assert rec3.audit_id == rec2.audit_id
    assert ctl.get_spend_summary().gross_settled_microusd == 1_200

    # 4. Evict r2 from settled LRU via non-idempotent traffic; re-using idem-retry-1 never crashes reconcile with KeyError
    for i in range(5):
        other = ctl.reserve_budget(
            sku_id="firecrawl:cloud",
            action=f"extract:evict-{i}",
            user_id="other",
            estimated_units=1,
            allow_paid_fallback=True,
            now=PRE_PROMO,
        )
        ctl.reconcile_reservation(other.reservation_id, actual_units=1, succeeded=True, now=PRE_PROMO)

    r4 = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:after_evict",
        user_id="user-retry",
        estimated_units=1_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        idempotency_key="idem-retry-1",
        now=PRE_PROMO,
    )
    assert r4.reservation_id != r2.reservation_id
    rec4 = ctl.reconcile_reservation(r4.reservation_id, actual_units=1_000, succeeded=True, now=PRE_PROMO)
    assert rec4.outcome == "reconciled"


def test_reconcile_validation_error_does_not_destroy_active_reservation() -> None:
    """Invalid reconcile inputs raise ValueError WITHOUT leaking or popping the active reservation."""
    ctl = BudgetAdmissionController()
    res = ctl.reserve_budget(
        sku_id="firecrawl:cloud",
        action="extract:validate",
        user_id="user-1",
        estimated_units=1,
        allow_paid_fallback=True,
        now=PRE_PROMO,
    )
    with pytest.raises(ValueError, match="actual_gross_microusd"):
        ctl.reconcile_reservation(res.reservation_id, actual_gross_microusd=-5, succeeded=True)
    with pytest.raises(ValueError, match="actual_units"):
        ctl.reconcile_reservation(res.reservation_id, actual_units=-1, succeeded=True)

    # Reservation is still intact and settles cleanly on corrected call
    assert ctl.get_active_concurrency("firecrawl:cloud") == 1
    assert ctl.get_spend_summary().active_reservation_count == 1
    rec = ctl.reconcile_reservation(res.reservation_id, actual_units=1, succeeded=True)
    assert rec.outcome == "reconciled"
    assert rec.gross_microusd == 1_000
    assert ctl.get_active_concurrency("firecrawl:cloud") == 0


def test_cache_hit_allowed_under_kill_switch_and_zero_cost_free_tier_exempt_from_paid_overshoot(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    ctl = BudgetAdmissionController(
        default_limits=BudgetLimits(
            per_action_microusd=10_000,
            per_user_daily_microusd=1_000,
        )
    )
    # Paid call reserves 800 microUSD, actual settles at 1,500 (> 1,000 daily cap)
    r_paid = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:overshoot",
        user_id="user-free-fallback",
        estimated_units=5_000,
        allow_paid_fallback=True,
        trigger="user_tap_translate",
        now=PRE_PROMO,
    )
    ctl.reconcile_reservation(r_paid.reservation_id, actual_gross_microusd=1_500, succeeded=True, now=PRE_PROMO)

    # Next paid call is blocked by USER_DAILY_BUDGET_EXCEEDED
    with pytest.raises(BudgetAdmissionError) as exc_paid:
        ctl.reserve_budget(
            sku_id="google_vertex_ai:gemini-3.8-flash",
            action="translate:blocked",
            user_id="user-free-fallback",
            estimated_units=1_000,
            allow_paid_fallback=True,
            trigger="user_tap_translate",
            now=PRE_PROMO,
        )
    assert exc_paid.value.reason == BudgetRejectionReason.USER_DAILY_BUDGET_EXCEEDED

    # $0 free-first SKU (edge_tts:neural) still succeeds without false rejection
    r_free = ctl.reserve_budget(
        sku_id="edge_tts:neural",
        action="tts:free_fallback",
        user_id="user-free-fallback",
        estimated_units=2_000,
        trigger="user_tap_tts",
        now=PRE_PROMO,
    )
    assert r_free.reserved_gross_microusd == 0
    ctl.reconcile_reservation(r_free.reservation_id, actual_units=2_000, succeeded=True, now=PRE_PROMO)

    # Under kill-switch, outbound call rejects (503), while authorized $0 cache_hit=True succeeds with 0 cost
    monkeypatch.setenv("READERPOD_COST_KILL_SWITCH", "true")
    with pytest.raises(BudgetAdmissionError) as exc_ks:
        ctl.reserve_budget(
            sku_id="google_vertex_ai:gemini-3.8-flash",
            action="translate:miss",
            user_id="user-free-fallback",
            estimated_units=1_000,
            allow_paid_fallback=True,
            trigger="user_tap_translate",
            cache_hit=False,
            now=PRE_PROMO,
        )
    assert exc_ks.value.reason == BudgetRejectionReason.KILL_SWITCH_ACTIVE

    r_hit = ctl.reserve_budget(
        sku_id="google_vertex_ai:gemini-3.8-flash",
        action="translate:hit",
        user_id="user-free-fallback",
        estimated_units=1_000,
        allow_paid_fallback=False,
        trigger="user_tap_translate",
        cache_hit=True,
        now=PRE_PROMO,
    )
    assert r_hit.cache_hit is True
    assert r_hit.reserved_gross_microusd == 0


@pytest.mark.django_db
def test_folio_api_budget_429_zero_orphans_retry_after_timeout_and_parse_error_reconcile(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Proves Folio API returns valid HTTP 429 (not 500) on budget reject, leaves 0 orphans, retries after timeout, and never leaks reservations."""
    import uuid

    from ninja import NinjaAPI
    from ninja.testing import TestClient

    from apps.accounts.auth import ClerkBearerAuth
    from apps.accounts.models import UserProfile
    from apps.ai_companion.api import router as co_reader_router
    from apps.ai_companion.models import CoReaderMessage, CoReaderUsageLedger
    from apps.ai_companion.service import LLMGenerationResult, set_llm_provider
    from apps.extraction.locators import build_content_blocks
    from apps.library.models import CanonicalArticle, LibraryItem
    from apps.library.storage import build_r2_content_key, content_store

    alice = UserProfile.objects.create(clerk_user_id=f"gd_alice_{uuid.uuid4().hex[:6]}", email="gd@example.com")
    blocks = build_content_blocks([{"block_type": "paragraph", "plain_text": "Cost metering prevents double spend."}])
    article = CanonicalArticle.objects.create(
        source_type=CanonicalArticle.SourceType.WEB,
        canonical_url=f"https://example.com/gd-{uuid.uuid4().hex[:8]}",
        url_hash=uuid.uuid4().hex,
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        source_domain="example.com",
        title="Metering Article",
        detected_language="en",
        content_version=1,
    )
    r2_key = build_r2_content_key(article_id=article.id, content_version=1, visibility_zone="public")
    content_store.put_json(
        r2_key,
        {"schema_version": 1, "article_id": str(article.id), "content_version": 1, "blocks": [b.to_dict() for b in blocks]},
    )
    article.r2_content_key = r2_key
    article.save(update_fields=["r2_content_key"])
    item = LibraryItem.objects.create(user=alice, article=article)

    monkeypatch.setattr(ClerkBearerAuth, "authenticate", lambda self, req, tok: alice if tok == "tok-gd" else None)
    test_api = NinjaAPI(auth=ClerkBearerAuth(), urls_namespace=f"gd_folio_{uuid.uuid4().hex[:8]}")
    test_api.add_router("", co_reader_router)
    client = TestClient(test_api)

    thread_id = client.post(
        "/co-reader/threads",
        json={"library_item_id": str(item.id), "allow_external_context": False},
        headers={"Authorization": "Bearer tok-gd", "Idempotency-Key": "gd-thread-0001"},
    ).json()["thread"]["id"]

    # 1. Tight budget cap -> HTTP 429 code="budget_exceeded" (NOT 500 Pydantic ValidationError), 0 orphaned messages, 0 ledger rows
    tight_ctl = BudgetAdmissionController(default_limits=BudgetLimits(per_user_daily_microusd=1))
    spy_client = SimpleNamespace(chat=SimpleNamespace(completions=SimpleNamespace(create=lambda **kw: (_ for _ in ()).throw(AssertionError("must not call LLM")))))
    try:
        set_llm_provider(CloudflareAIGatewayLLMProvider(client=spy_client, allow_paid_fallback=True, budget_admission=tight_ctl))
        resp_429 = client.post(
            f"/co-reader/threads/{thread_id}/messages",
            json={"action_kind": "qa", "prompt": "What does it say?", "response_language": "en"},
            headers={"Authorization": "Bearer tok-gd", "Idempotency-Key": "gd-msg-budget-429"},
        )
        assert resp_429.status_code == 429
        assert resp_429.json()["code"] == "budget_exceeded"
        assert CoReaderMessage.objects.filter(thread_id=thread_id).count() == 0
        assert CoReaderUsageLedger.objects.filter(user=alice).count() == 0

        # 2. Post-response malformed completion (empty choices -> IndexError) MUST reconcile reservation (0 active leaks)
        parse_err_ctl = BudgetAdmissionController()
        bad_client = SimpleNamespace(
            chat=SimpleNamespace(
                completions=SimpleNamespace(create=lambda **kw: SimpleNamespace(choices=[], usage=None))
            )
        )
        bad_provider = CloudflareAIGatewayLLMProvider(
            client=bad_client, allow_paid_fallback=True, budget_admission=parse_err_ctl
        )
        with pytest.raises(IndexError):
            bad_provider.generate(
                LLMRequestContext(
                    article_title="Metering Article",
                    action_kind="qa",
                    prompt="Explain",
                    response_language="en",
                    allow_external_context=False,
                    is_private_article=False,
                    selected_locator_ids=[],
                    selected_quote="",
                    context_blocks=[(blocks[0].locator_id, blocks[0].plain_text)],
                    user_id=str(alice.id),
                )
            )
        assert parse_err_ctl.get_spend_summary().active_reservation_count == 0
        assert parse_err_ctl.get_active_concurrency() == 0

        # 3. Retry after timeout with SAME idempotency_key succeeds without duplicating user message
        attempt_counter = {"n": 0}

        class FlakyTimeoutThenOkProvider:
            def generate(self, ctx: LLMRequestContext) -> LLMGenerationResult:
                attempt_counter["n"] += 1
                if attempt_counter["n"] == 1:
                    raise CoReaderGatewayTimeoutError("transient timeout")
                return LLMGenerationResult(
                    answer_sections=[
                        {
                            "evidence_kind": "in_article",
                            "body_markdown": "Cost metering prevents double spend [1].",
                            "citation_indices": [1],
                            "external_ref_indices": [],
                        }
                    ],
                    citations=[
                        {
                            "citation_index": 1,
                            "locator_id": blocks[0].locator_id,
                            "quoted_snippet": "Cost metering prevents double spend",
                        }
                    ],
                    external_sources=[],
                    prompt_tokens=100,
                    completion_tokens=40,
                )

        set_llm_provider(FlakyTimeoutThenOkProvider())
        r_fail = client.post(
            f"/co-reader/threads/{thread_id}/messages",
            json={"action_kind": "qa", "prompt": "Retry me", "response_language": "en"},
            headers={"Authorization": "Bearer tok-gd", "Idempotency-Key": "gd-retry-same-key"},
        )
        assert r_fail.status_code == 504
        assert CoReaderUsageLedger.objects.filter(user=alice).count() == 0

        r_ok = client.post(
            f"/co-reader/threads/{thread_id}/messages",
            json={"action_kind": "qa", "prompt": "Retry me", "response_language": "en"},
            headers={"Authorization": "Bearer tok-gd", "Idempotency-Key": "gd-retry-same-key"},
        )
        assert r_ok.status_code == 200
        assert r_ok.json()["assistant_message"]["status"] == "completed"
        # Replaying after completion returns cached completed pair with 0 extra LLM calls & 0 extra quota rows
        r_replay = client.post(
            f"/co-reader/threads/{thread_id}/messages",
            json={"action_kind": "qa", "prompt": "Retry me", "response_language": "en"},
            headers={"Authorization": "Bearer tok-gd", "Idempotency-Key": "gd-retry-same-key"},
        )
        assert r_replay.status_code == 200
        assert attempt_counter["n"] == 2
        assert CoReaderMessage.objects.filter(thread_id=thread_id, role=CoReaderMessage.Role.USER).count() == 1
        assert CoReaderUsageLedger.objects.filter(user=alice).count() == 1
    finally:
        set_llm_provider(CloudflareAIGatewayLLMProvider())


def test_jev_client_concurrent_monthly_cap_prevents_oversell_and_honors_kill_switch(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """8 threads race against a tight Jev monthly budget permitting only 2 calls: exactly 2 execute, 6 fail closed."""
    from apps.discovery.jev.client import JevDecisionClient
    from apps.discovery.models import ProviderCallLedger

    created_ledgers: list[float] = []
    ledger_lock = threading.Lock()
    upstream_calls = 0

    class SlowFakeSdk:
        def system_one(self, *, state, questions, model):
            nonlocal upstream_calls
            with ledger_lock:
                upstream_calls += 1
            return SimpleNamespace(
                model=model,
                usage=SimpleNamespace(input_tokens=0, output_tokens=0),  # Tests conservative floor too!
                answers={},
            )

    def fake_ledger_create(**kwargs):
        with ledger_lock:
            created_ledgers.append(float(kwargs.get("estimated_cost_usd", 0.0)))
        return SimpleNamespace(**kwargs)

    monkeypatch.setattr(ProviderCallLedger.objects, "create", fake_ledger_create)

    # Each call projects 100,000 tokens = $0.0042; budget cap $0.0085 allows at most 2 calls!
    client = JevDecisionClient(
        api_key="ts_conc_key",
        shared_monthly_budget_usd=0.0085,
        max_concurrency=8,
        sdk_client=SlowFakeSdk(),
    )
    monkeypatch.setattr(client, "get_monthly_spend_usd", lambda **kw: sum(created_ledgers))

    barrier = threading.Barrier(8)
    outcomes: list[tuple[bool, str | None]] = []

    def worker(_idx: int) -> None:
        barrier.wait()
        res = client.evaluate_state(
            state={"title": "Concurrent Jev test"},
            questions={},
            task_kind="article_intelligence",
            projected_input_tokens=100_000,
        )
        with ledger_lock:
            outcomes.append((res.ok, res.unavailable_reason))

    with ThreadPoolExecutor(max_workers=8) as pool:
        for fut in [pool.submit(worker, i) for i in range(8)]:
            fut.result()

    assert upstream_calls == 2
    assert sum(1 for ok, _ in outcomes if ok) == 2
    assert sum(1 for ok, reason in outcomes if not ok and reason == "budget_exceeded") == 6
    assert client._inflight_spend_usd == {}  # All inflight reservations cleanly released
    assert all(cost > 0 for cost in created_ledgers)  # Conservative floor applied when usage=0

    # Kill-switch blocks with 0 upstream calls
    monkeypatch.setenv("READERPOD_COST_KILL_SWITCH", "true")
    ks_res = client.evaluate_state(
        state={"title": "Kill switch test"},
        questions={},
        task_kind="article_intelligence",
        projected_input_tokens=1_000,
    )
    assert ks_res.ok is False
    assert ks_res.unavailable_reason == "kill_switch_active"
    assert upstream_calls == 2


@pytest.mark.django_db
def test_translation_cache_hit_succeeds_under_exhausted_quota_and_gateway_honors_kill_switch(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Exhausted translation quota still serves cached Discover cards (0 quota deducted) while rejecting misses."""
    import uuid

    from apps.accounts.models import UserProfile
    from apps.discovery.models import CatalogItem
    from apps.library.models import CanonicalArticle
    from apps.translation.models import DiscoverCardTranslation, TranslationQuotaLedger
    from apps.translation.service import (
        DEFAULT_MONTHLY_TOKEN_QUOTA,
        OpenAIGatewayTranslationClient,
        QuotaExceededError,
        _current_period_key,
        translate_discover_cards,
    )

    user = UserProfile.objects.create(clerk_user_id=f"tr_gd_{uuid.uuid4().hex[:6]}", email="tr@example.com")
    TranslationQuotaLedger.objects.create(
        user=user,
        period_key=_current_period_key(),
        input_tokens=DEFAULT_MONTHLY_TOKEN_QUOTA,
        output_tokens=100,
    )

    cached_article = CanonicalArticle.objects.create(
        url_hash=uuid.uuid4().hex,
        canonical_url=f"https://example.com/tr-cached-{uuid.uuid4().hex[:6]}",
        source_domain="example.com",
        title="Cached Essay",
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    cached_card = CatalogItem.objects.create(
        article=cached_article,
        url_hash=cached_article.url_hash,
        canonical_url=cached_article.canonical_url,
        title="Cached Essay",
        summary="Summary text",
        source_name="Example",
        source_domain="example.com",
        detected_language="en",
    )
    DiscoverCardTranslation.objects.create(
        catalog_item=cached_card,
        content_version=1,
        target_lang="zh-Hans",
        source_lang="en",
        translated_title="已缓存文章",
        translated_summary="已缓存摘要",
        disclosure_label="Translated from English",
    )

    uncached_article = CanonicalArticle.objects.create(
        url_hash=uuid.uuid4().hex,
        canonical_url=f"https://example.com/tr-miss-{uuid.uuid4().hex[:6]}",
        source_domain="example.com",
        title="Uncached Essay",
        detected_language="en",
        visibility_zone=CanonicalArticle.VisibilityZone.PUBLIC,
        access_state=CanonicalArticle.AccessState.PUBLIC_FULL,
    )
    uncached_card = CatalogItem.objects.create(
        article=uncached_article,
        url_hash=uncached_article.url_hash,
        canonical_url=uncached_article.canonical_url,
        title="Uncached Essay",
        summary="Fresh summary",
        source_name="Example",
        source_domain="example.com",
        detected_language="en",
    )

    provider_calls = 0

    class SpyTranslationClient:
        def translate_card(self, **kwargs):
            nonlocal provider_calls
            provider_calls += 1
            raise AssertionError("Provider must not be called on cache hit or exhausted quota")

    # 1. Cached card succeeds with cache_hit=True even though quota is 100% exhausted!
    hit_resp = translate_discover_cards(
        user=user,
        catalog_item_ids=[cached_card.id],
        target_lang="zh-Hans",
        client=SpyTranslationClient(),
    )
    assert hit_resp["items"][0]["cache_hit"] is True
    assert hit_resp["items"][0]["translated_title"] == "已缓存文章"
    assert provider_calls == 0

    # 2. Uncached card fails cleanly with QuotaExceededError BEFORE calling provider
    with pytest.raises(QuotaExceededError):
        translate_discover_cards(
            user=user,
            catalog_item_ids=[uncached_card.id],
            target_lang="zh-Hans",
            client=SpyTranslationClient(),
        )
    assert provider_calls == 0

    # 3. OpenAIGatewayTranslationClient under READERPOD_COST_KILL_SWITCH makes 0 gateway calls
    monkeypatch.setenv("READERPOD_COST_KILL_SWITCH", "true")
    gw_called = 0

    class SpyGateway:
        def is_vertex_configured(self) -> bool:
            return True

        def is_configured(self) -> bool:
            return True

        def vertex_generate_json(self, **kwargs):
            nonlocal gw_called
            gw_called += 1
            return None

        def chat_json(self, **kwargs):
            nonlocal gw_called
            gw_called += 1
            return None

    tr_client = OpenAIGatewayTranslationClient(gateway_client=SpyGateway(), allow_paid_fallback=True)
    assert tr_client._request_json_translation(system_prompt="sys", user_prompt="hi") is None
    assert gw_called == 0


def test_tts_4xx_does_not_retry_storm_and_stt_enforces_budget_cap_usd(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Proves UnifiedTTSService does not retry non-retryable 400 errors and FishAudioSTTService enforces budget_cap_usd."""
    import httpx

    from apps.audio.tts_providers import FishAudioSTTService, UnifiedTTSService

    monkeypatch.setenv("CF_ACCOUNT_ID", "acc-test")
    monkeypatch.setenv("CF_AIG_GATEWAY_ID", "gw-test")
    monkeypatch.setenv("CF_AIG_TOKEN", "tok-test")

    attempts = 0

    def fake_400_post(url: str, **kwargs):
        nonlocal attempts
        attempts += 1
        req = httpx.Request("POST", url)
        return httpx.Response(400, request=req, text="bad request")

    monkeypatch.setattr(httpx, "post", fake_400_post)

    tts = UnifiedTTSService()
    with pytest.raises(httpx.HTTPStatusError):
        tts._post_with_bounded_backoff(
            "https://gateway.ai.cloudflare.com/v1/acc-test/gw-test/custom-fish-audio/v1/tts",
            headers={},
            json_payload={"text": "hello"},
            max_retries=2,
        )
    assert attempts == 1  # Zero retry amplification on 400!

    # FishAudioSTTService direct paid fallback enforces budget_cap_usd using audio byte-length cost estimate
    stt = FishAudioSTTService()
    big_audio = b"\x00" * (16_000 * 1800)  # ~1800s (~30 min) -> ~$0.03 at $0.06/hr promo rate
    attempts = 0
    with pytest.raises(PaidFallbackNotApprovedError):
        stt.transcribe_bytes(
            big_audio,
            allow_paid_fallback=True,
            budget_cap_usd=0.005,
            use_direct_fish_fallback=True,
        )
    assert attempts == 0


@pytest.mark.parametrize("seed", range(12))
def test_reservation_histories_charge_once_and_release_only_the_completed_slot(seed):
    import random

    rng = random.Random(seed)
    controller = BudgetAdmissionController()
    sku = "google_vertex_ai:gemini-3.8-flash"

    def reserve(job):
        return controller.reserve_budget(
            sku_id=sku, action="translate:history", user_id="history-owner", estimated_units=10_000,
            allow_paid_fallback=True, trigger="user_tap_translate", idempotency_key=f"request-{job}",
            now=PRE_PROMO,
        )

    jobs = list(range(3))
    active = {job: reserve(job) for job in jobs}
    spend = 0
    rng.shuffle(jobs)
    for job in jobs:
        for _ in range(rng.randrange(1, 4)):
            current = active[job]
            assert reserve(job).reservation_id == current.reservation_id
            assert controller.get_active_concurrency(sku) == len(active)
            result = controller.reconcile_reservation(
                current.reservation_id, succeeded=False, cancelled=True, now=PRE_PROMO,
            )
            assert result.outcome == "refunded"
            assert controller.get_active_concurrency(sku) == len(active) - 1
            assert controller.get_spend_summary().gross_settled_microusd == spend
            active[job] = reserve(job)
            assert current.reservation_id != active[job].reservation_id
        units = rng.randrange(1, 11) * 1000
        original = active.pop(job)
        paid = controller.reconcile_reservation(
            original.reservation_id, actual_units=units, succeeded=True, now=PRE_PROMO,
        )
        spend += units * 15 // 100
        for _ in range(rng.randrange(1, 6)):
            replay = reserve(job)
            assert replay.reservation_id == original.reservation_id
            duplicate = controller.reconcile_reservation(
                replay.reservation_id, actual_units=units, succeeded=True, now=PRE_PROMO,
            )
            assert duplicate.audit_id == paid.audit_id
            assert controller.get_spend_summary().gross_settled_microusd == spend
            assert controller.get_active_concurrency(sku) == len(active)

#!/usr/bin/env python3
"""Reproducible Gate D Unit Economics & Operational Budget Dry-Run Report (Issue #32).

Reads exact integer micro-USD unit prices strictly from the SSOT registry
(`backend/apps/core/provider_pricing_registry.json` via `apps.core.provider_governance`)
and executes a deterministic offline/mock workload (ZERO live paid API calls).

Explicit honesty invariants:
- Every figure is labeled `mode: "estimated_dry_run"`.
- Live cloud/provider invoices are NEVER fabricated and are explicitly marked
  `live_bill_status: "unknown_requires_readonly_billing_token"`.
- Production dollar caps are NOT invented without explicit owner approval
  (except the already-approved Issue #11 Discover Jev $5.00/mo initial cap).
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from apps.core.provider_governance import (  # noqa: E402
    CURRENCY_USD,
    DISCOVER_DAILY_CANDIDATE_MAX,
    DISCOVER_DAILY_CANDIDATE_MIN,
    DISCOVER_SOLE_DEFAULT_PAID_SKU,
    SKU_REGISTRY,
    BudgetAdmissionController,
    BudgetLimits,
    microusd_to_usd_decimal,
)

PRE_PROMO_DATE = datetime(2026, 12, 9, 12, 0, 0, tzinfo=timezone.utc)
POST_PROMO_DATE = datetime(2027, 1, 2, 12, 0, 0, tzinfo=timezone.utc)

# Deterministic 20-article word-count corpus (representative English long-form essays & news)
ARTICLE_WORD_COUNT_SAMPLES: tuple[int, ...] = (
    800,
    950,
    1100,
    1250,
    1400,
    1550,
    1700,
    1900,
    2100,
    2300,
    2500,
    2800,
    3100,
    3400,
    3800,
    4200,
    4600,
    5000,
    5500,
    6000,
)

# Deterministic 20-turn Folio context sample: (prompt_tokens, completion_tokens)
FOLIO_TURN_TOKEN_SAMPLES: tuple[tuple[int, int], ...] = (
    (1200, 260),
    (1500, 300),
    (1800, 320),
    (2100, 360),
    (2400, 400),
    (2800, 420),
    (3200, 460),
    (3600, 500),
    (4000, 520),
    (4500, 560),
    (5000, 600),
    (5600, 640),
    (6200, 700),
    (7000, 760),
    (7800, 820),
    (8600, 900),
    (9600, 1000),
    (11000, 1120),
    (12500, 1260),
    (14000, 1400),
)


def _money(microusd: int | None) -> dict[str, Any]:
    if microusd is None:
        return {"microusd": None, "usd": None, "status": "unknown_unit_price"}
    return {
        "microusd": int(microusd),
        "usd": str(microusd_to_usd_decimal(int(microusd))),
    }


def _percentile(sorted_values: list[int], pct: float) -> int:
    if not sorted_values:
        return 0
    idx = min(len(sorted_values) - 1, max(0, math.ceil(len(sorted_values) * pct) - 1))
    return sorted_values[idx]


def _summary_stats(values: list[int]) -> dict[str, Any]:
    ordered = sorted(values)
    n = len(ordered)
    mean_val = round(sum(ordered) / n) if n else 0
    return {
        "sample_count": n,
        "min": _money(ordered[0] if n else 0),
        "p50": _money(_percentile(ordered, 0.50)),
        "p95": _money(_percentile(ordered, 0.95)),
        "worst_case": _money(ordered[-1] if n else 0),
        "mean": _money(mean_val),
    }


def _require_sku_cost(sku_id: str, units: int, *, now: datetime = PRE_PROMO_DATE) -> int:
    spec = SKU_REGISTRY[sku_id]
    cost = spec.estimate_cost_microusd(units, now=now)
    if cost is None:
        raise RuntimeError(f"Expected known unit price for dry-run SKU '{sku_id}'")
    return cost


def build_unit_economics_report() -> dict[str, Any]:
    """Run deterministic offline dry-run workload through BudgetAdmissionController and emit report."""
    admission = BudgetAdmissionController(
        default_limits=BudgetLimits(
            credit_offset_pool_microusd=0,  # Gross cost reported conservatively; credit balance is unknown live
        )
    )

    # 1. Per-article extraction / scraping unit economics
    direct_res = admission.reserve_budget(
        sku_id="direct_http:beautifulsoup",
        action="dryrun:extract_direct",
        user_id="dryrun",
        estimated_units=1,
        now=PRE_PROMO_DATE,
    )
    admission.reconcile_reservation(direct_res.reservation_id, actual_units=1, succeeded=True, now=PRE_PROMO_DATE)

    # Firecrawl Local: $0 API fee + ~6s * 1 GiB container memory = 6 GiB-s
    firecrawl_local_container_microusd = _require_sku_cost("cloudflare:container_memory", 6)
    # CF Browser Run: bounded 15s (0.25 min -> 1 min conservative billing quantum, or 500 microUSD fractional)
    browser_run_per_min_microusd = _require_sku_cost("cloudflare:browser_run", 1)
    # Opt-in Firecrawl Cloud: 1 credit/page (markdown+links) vs 5 credits/page (legacy JSON extract)
    firecrawl_cloud_1credit = _require_sku_cost("firecrawl:cloud", 1)
    firecrawl_cloud_5credit = _require_sku_cost("firecrawl:cloud", 5)

    extraction = {
        "direct_http_readability_defuddle": {
            "sku_id": "direct_http:beautifulsoup",
            "per_article": _money(0),
        },
        "firecrawl_local_container": {
            "sku_id": "firecrawl:local",
            "api_fee": _money(0),
            "estimated_container_compute_6_gb_s": _money(firecrawl_local_container_microusd),
            "note": "Self-hosted container is NOT zero-cost; CF Container GiB-s metered separately.",
        },
        "cloudflare_browser_run_fallback": {
            "sku_id": "cloudflare:browser_run",
            "per_browser_minute": _money(browser_run_per_min_microusd),
            "bounded_15s_prorated_estimate": _money(browser_run_per_min_microusd // 4),
        },
        "firecrawl_cloud_opt_in_markdown_1_credit": {
            "sku_id": "firecrawl:cloud",
            "per_article": _money(firecrawl_cloud_1credit),
            "approval_status": SKU_REGISTRY["firecrawl:cloud"].approval_status.value,
        },
        "firecrawl_cloud_legacy_json_5_credits": {
            "sku_id": "firecrawl:cloud",
            "per_article": _money(firecrawl_cloud_5credit),
            "note": "Eliminated by ADR-0020 80% cost reduction (markdown+links uses 1 credit).",
        },
    }

    # 2. Per-article full translation (en -> zh-Hans, explicit user-triggered only)
    # Assumption: ~1.35 input tokens/word + 350 prompt overhead; zh-Hans output ~1.15x input text tokens
    translation_miss_samples: list[int] = []
    for idx, words in enumerate(ARTICLE_WORD_COUNT_SAMPLES):
        in_tokens = int(round(words * 1.35)) + 350
        out_tokens = int(round(words * 1.15)) + 120
        in_cost = _require_sku_cost("google_vertex_ai:gemini-3.8-flash", in_tokens)
        out_cost = _require_sku_cost("google_vertex_ai:gemini-3.8-flash:output", out_tokens)
        total = in_cost + out_cost
        res = admission.reserve_budget(
            sku_id="google_vertex_ai:gemini-3.8-flash",
            action="dryrun:translate_article",
            user_id="dryrun",
            estimated_units=in_tokens,
            estimated_gross_microusd=total,
            allow_paid_fallback=True,
            routed_via_gateway=True,
            trigger="user_tap_translate",
            idempotency_key=f"tr-sample-{idx}",
            now=PRE_PROMO_DATE,
        )
        admission.reconcile_reservation(
            res.reservation_id,
            actual_units=in_tokens,
            actual_gross_microusd=total,
            succeeded=True,
            now=PRE_PROMO_DATE,
        )
        translation_miss_samples.append(total)

    translation_p50 = _percentile(sorted(translation_miss_samples), 0.50)
    translation_worst = max(translation_miss_samples)
    translation = {
        "sku_input": "google_vertex_ai:gemini-3.8-flash",
        "sku_output": "google_vertex_ai:gemini-3.8-flash:output",
        "cache_hit": _money(0),
        "cache_miss_distribution": _summary_stats(translation_miss_samples),
        "retry_amplification_on_p50": {
            "1x_no_retry": _money(translation_p50),
            "2x_one_retry": _money(translation_p50 * 2),
            "3x_max_retry_cap": _money(translation_p50 * 3),
        },
        "cache_hit_rate_sensitivity_per_1000_reads": {
            f"{int(rate * 100)}pct_hit": _money(round(1000 * (1.0 - rate) * translation_p50))
            for rate in (0.0, 0.5, 0.8, 0.95)
        },
        "credit_note": (
            "Gross Vertex cost shown above. Live Google Cloud credit offset balance is "
            "unknown_requires_readonly_billing_token; net cash exposure equals gross once credits expire."
        ),
    }

    # 3. Per-hour TTS (~150 words/min * 60 min * 6 chars/word = 54,000 UTF-8 chars/audio hour)
    chars_per_audio_hour = 54_000
    tts = {
        "assumed_chars_per_audio_hour": chars_per_audio_hour,
        "cache_hit_per_hour": _money(0),
        "edge_tts_neural_per_hour": _money(_require_sku_cost("edge_tts:neural", chars_per_audio_hour)),
        "vercel_fish_s3_pro_pre_promo_expiry_2026_12_09": _money(
            _require_sku_cost("vercel_ai_gateway:fish-audio/s3-pro", chars_per_audio_hour, now=PRE_PROMO_DATE)
        ),
        "vercel_fish_s3_pro_post_promo_expiry_2027_01_02": _money(
            _require_sku_cost("vercel_ai_gateway:fish-audio/s3-pro", chars_per_audio_hour, now=POST_PROMO_DATE)
        ),
        "fish_s3_pro_free_pre_promo_expiry_2026_12_09": _money(
            _require_sku_cost("fish_audio:s3-pro-free", chars_per_audio_hour, now=PRE_PROMO_DATE)
        ),
        "fish_s3_pro_free_post_promo_expiry_2027_01_02": _money(
            _require_sku_cost("fish_audio:s3-pro-free", chars_per_audio_hour, now=POST_PROMO_DATE)
        ),
        "xiaomi_mimo_v26_tts": _money(None),
        "promo_expiry_timestamp_utc": "2027-01-01T08:00:00Z",
    }

    # 4. Per-hour STT (Transcript-First waterfall)
    stt = {
        "native_rss_or_caption_passthrough_per_hour": _money(0),
        "authorized_cache_hit_per_hour": _money(0),
        "vercel_fish_transcribe_2_pro_pre_promo_2026_12_09": _money(
            _require_sku_cost("vercel_ai_gateway:fish-audio/transcribe-2-pro", 3600, now=PRE_PROMO_DATE)
        ),
        "vercel_fish_transcribe_2_pro_post_promo_2027_01_02": _money(
            _require_sku_cost("vercel_ai_gateway:fish-audio/transcribe-2-pro", 3600, now=POST_PROMO_DATE)
        ),
        "fish_direct_transcribe_2_pro_promo_2026_12_09": _money(
            _require_sku_cost("fish_audio:transcribe-2-pro", 3600, now=PRE_PROMO_DATE)
        ),
        "fish_direct_transcribe_2_pro_post_promo_2027_01_02": _money(
            _require_sku_cost("fish_audio:transcribe-2-pro", 3600, now=POST_PROMO_DATE)
        ),
        "cloudflare_workers_ai_whisper_turbo_per_hour": _money(
            _require_sku_cost("cloudflare_workers_ai:whisper-large-v3-turbo", 60, now=PRE_PROMO_DATE)
        ),
    }

    # 5. Per-Folio Q&A / Summary turn
    folio_samples: list[int] = []
    for idx, (in_tok, out_tok) in enumerate(FOLIO_TURN_TOKEN_SAMPLES):
        in_cost = _require_sku_cost("cloudflare_ai_gateway:gemini-2.5-flash", in_tok)
        out_cost = _require_sku_cost("cloudflare_ai_gateway:gemini-2.5-flash:output", out_tok)
        total = in_cost + out_cost
        res = admission.reserve_budget(
            sku_id="cloudflare_ai_gateway:gemini-2.5-flash",
            action="dryrun:folio_qa",
            user_id="dryrun",
            estimated_units=in_tok,
            estimated_gross_microusd=total,
            allow_paid_fallback=True,
            routed_via_gateway=True,
            trigger="user_tap_folio",
            idempotency_key=f"folio-sample-{idx}",
            now=PRE_PROMO_DATE,
        )
        admission.reconcile_reservation(
            res.reservation_id,
            actual_units=in_tok,
            actual_gross_microusd=total,
            succeeded=True,
            now=PRE_PROMO_DATE,
        )
        folio_samples.append(total)

    folio_p50 = _percentile(sorted(folio_samples), 0.50)
    folio_worst = max(folio_samples)
    folio = {
        "sku_input": "cloudflare_ai_gateway:gemini-2.5-flash",
        "sku_output": "cloudflare_ai_gateway:gemini-2.5-flash:output",
        "summary_cache_hit": _money(0),
        "cache_miss_distribution": _summary_stats(folio_samples),
        "hedged_stream_amplification_on_p50": {
            "1x_primary_wins_under_2500ms": _money(folio_p50),
            "2x_first_hedge_launched": _money(folio_p50 * 2),
            "3x_max_hedge_cap": _money(folio_p50 * 3),
        },
    }

    # 6. Per-daily Discover V2 run (Issue #11: 420-700 daily candidates; Jev sole default paid model; 0 background AI)
    # Per ADR-0011: ~2,600 input tokens per candidate (10-item batched System One prompt + criteria) -> ~1.09M–1.82M tok/day
    jev_tokens_per_candidate = 2_600
    jev_420_day = _require_sku_cost(DISCOVER_SOLE_DEFAULT_PAID_SKU, DISCOVER_DAILY_CANDIDATE_MIN * jev_tokens_per_candidate)
    jev_560_day = _require_sku_cost(DISCOVER_SOLE_DEFAULT_PAID_SKU, 560 * jev_tokens_per_candidate)
    jev_700_day = _require_sku_cost(DISCOVER_SOLE_DEFAULT_PAID_SKU, DISCOVER_DAILY_CANDIDATE_MAX * jev_tokens_per_candidate)

    discover_res = admission.reserve_budget(
        sku_id=DISCOVER_SOLE_DEFAULT_PAID_SKU,
        action="dryrun:discover_daily_jev",
        user_id="system",
        estimated_units=56_000,  # single batched call within 64k limit
        estimated_gross_microusd=jev_560_day,
        allow_paid_fallback=True,
        routed_via_gateway=True,
        context="discover",
        now=PRE_PROMO_DATE,
    )
    admission.reconcile_reservation(
        discover_res.reservation_id,
        actual_units=56_000,
        actual_gross_microusd=jev_560_day,
        succeeded=True,
        now=PRE_PROMO_DATE,
    )

    discover_daily = {
        "cadence_hours": 24,
        "daily_candidate_budget_range": [DISCOVER_DAILY_CANDIDATE_MIN, DISCOVER_DAILY_CANDIDATE_MAX],
        "sole_default_paid_sku": DISCOVER_SOLE_DEFAULT_PAID_SKU,
        "approved_initial_monthly_cap_usd": "5.000000",
        "assumed_jev_input_tokens_per_candidate": jev_tokens_per_candidate,
        "rss_and_public_feeds_ingestion": _money(0),
        "background_translation_summary_tts_stt_prewarm": _money(0),
        "jev_420_candidates_per_day": {
            "daily": _money(jev_420_day),
            "monthly_30d": _money(jev_420_day * 30),
        },
        "jev_560_candidates_per_day_p50": {
            "daily": _money(jev_560_day),
            "monthly_30d": _money(jev_560_day * 30),
        },
        "jev_700_candidates_per_day_worst_case": {
            "daily": _money(jev_700_day),
            "monthly_30d": _money(jev_700_day * 30),
        },
    }

    # 7. Infrastructure, Storage, DB, Telemetry & CI metered separately (illustrative monthly dry-run volume)
    infrastructure_and_ci = {
        "cloudflare_r2": {
            "class_a_per_100k_writes": _money(_require_sku_cost("cloudflare:r2_class_a", 100_000)),
            "class_b_per_1m_reads": _money(_require_sku_cost("cloudflare:r2_class_b", 1_000_000)),
            "storage_per_10_gb_month": _money(_require_sku_cost("cloudflare:r2_storage", 10)),
            "egress_fee": _money(0),
            "free_tier_note": "1M Class A, 10M Class B, and 10 GB-month free/month before overage.",
        },
        "cloudflare_containers": {
            "rsshub_sleep_after_seconds": 15,
            "cost_per_100k_gb_s": _money(_require_sku_cost("cloudflare:container_memory", 100_000)),
            "always_on_1gb_30d_anti_pattern_cost": _money(
                _require_sku_cost("cloudflare:container_memory", 30 * 24 * 3600)
            ),
            "on_demand_10pct_duty_1gb_30d_cost": _money(
                _require_sku_cost("cloudflare:container_memory", int(30 * 24 * 3600 * 0.10))
            ),
        },
        "cloudflare_workers_and_queues": {
            "workers_per_1m_overage_requests": _money(_require_sku_cost("cloudflare:workers_requests", 1_000_000)),
            "workers_per_1m_overage_cpu_ms": _money(_require_sku_cost("cloudflare:workers_cpu", 1_000_000)),
            "queues_per_1m_overage_ops": _money(_require_sku_cost("cloudflare:queues_ops", 1_000_000)),
        },
        "planetscale_postgres": {
            "sku_id": "planetscale:postgres_storage",
            "estimated_cost": _money(None),
            "live_bill_status": "unknown_requires_readonly_billing_token",
        },
        "posthog_telemetry": {
            "within_1m_monthly_free_events": _money(0),
            "overage_status": "unknown_unapproved_above_1m_events",
        },
        "github_actions_ci": {
            "ubuntu_10min_pr_run": _money(_require_sku_cost("github_actions:ubuntu_runner", 10)),
            "macos_26_25min_ios_pr_run": _money(_require_sku_cost("github_actions:macos_runner", 25)),
            "docs_only_pr_fast_skip_1min_ubuntu": _money(_require_sku_cost("github_actions:ubuntu_runner", 1)),
            "synthetic_canary_30d_ubuntu_1min_every_30m": _money(
                _require_sku_cost("github_actions:ubuntu_runner", 48 * 30)
            ),
        },
    }

    # 8. Illustrative Per-DAU / Per-Pro-User Dry-Run Monthly Envelopes (explicitly dry-run, NOT production caps!)
    # Free DAU: 0 background AI, 0.5 explicit translations/mo (80% cache hit), 2 Folio turns/mo, free Edge TTS
    free_dau_monthly_microusd = round(0.5 * 0.2 * translation_p50) + (2 * folio_p50)
    # Pro User (pre-promo TTS/STT $0): 15 explicit translations/mo (50% cache hit), 40 Folio turns/mo, 4h TTS, 1h STT
    pro_user_pre_promo_microusd = round(15 * 0.5 * translation_p50) + (40 * folio_p50)
    # Pro User worst-case post-promo exposure if paid TTS/STT enabled (4h Fish TTS + 1h Fish STT + 15 miss translations + 40 worst Folio)
    post_promo_tts_hr = _require_sku_cost("vercel_ai_gateway:fish-audio/s3-pro", chars_per_audio_hour, now=POST_PROMO_DATE)
    post_promo_stt_hr = _require_sku_cost("vercel_ai_gateway:fish-audio/transcribe-2-pro", 3600, now=POST_PROMO_DATE)
    pro_user_post_promo_worst_microusd = (
        (15 * translation_worst) + (40 * folio_worst) + (4 * post_promo_tts_hr) + post_promo_stt_hr
    )

    per_user_dry_run = {
        "note": "Illustrative dry-run estimates only — NOT approved production dollar caps.",
        "free_dau_monthly_ai_gross": _money(free_dau_monthly_microusd),
        "pro_user_monthly_ai_gross_pre_promo_2026_12_09": _money(pro_user_pre_promo_microusd),
        "pro_user_monthly_worst_case_post_promo_2027_01_02": _money(pro_user_post_promo_worst_microusd),
    }

    spend_summary = admission.get_spend_summary()
    return {
        "report_version": "1.0",
        "mode": "estimated_dry_run",
        "currency": CURRENCY_USD,
        "live_bill_status": "unknown_requires_readonly_billing_token",
        "production_caps_policy": "unapproved_production_dollar_caps_not_set_without_owner_signoff",
        "pricing_registry_verified_at": "2026-12-09",
        "extraction": extraction,
        "translation": translation,
        "tts": tts,
        "stt": stt,
        "folio": folio,
        "discover_daily": discover_daily,
        "infrastructure_and_ci": infrastructure_and_ci,
        "per_user_dry_run": per_user_dry_run,
        "unknown_live_billing_items": [
            "cloudflare_account_live_invoice_and_startup_credit_balance",
            "gcp_vertex_ai_live_credit_balance_and_cached_token_rate",
            "planetscale_postgres_live_plan_and_credit_offset",
            "firecrawl_cloud_remaining_credit_balance",
            "xiaomi_mimo_v26_tts_pricing_and_commercial_terms",
            "google_ai_studio_gemini_decision_1_pricing",
            "posthog_live_monthly_event_volume",
        ],
        "dry_run_admission_ledger_summary": {
            "gross_settled": _money(spend_summary.gross_settled_microusd),
            "credit_offset_settled": _money(spend_summary.credit_offset_settled_microusd),
            "net_settled": _money(spend_summary.net_settled_microusd),
            "active_reservations": spend_summary.active_reservation_count,
            "audit_records": spend_summary.audit_record_count,
        },
    }


def _print_human_summary(report: dict[str, Any]) -> None:
    print("========================================================================")
    print("ReaderPod Gate D — Unit Economics Dry-Run Report (Deterministic / Mock)")
    print("========================================================================")
    print(f"Mode:             {report['mode']}")
    print(f"Live Bill Status: {report['live_bill_status']}")
    print(f"Currency:         {report['currency']} (exact integer micro-USD)")
    print(f"Registry Date:    {report['pricing_registry_verified_at']}")
    print()

    tr = report["translation"]
    print(
        f"[Translation en->zh-Hans] cache_hit=$0.000000 | "
        f"miss p50=${tr['cache_miss_distribution']['p50']['usd']} "
        f"({tr['cache_miss_distribution']['p50']['microusd']} uUSD) | "
        f"p95=${tr['cache_miss_distribution']['p95']['usd']} | "
        f"worst=${tr['cache_miss_distribution']['worst_case']['usd']}"
    )
    fo = report["folio"]
    print(
        f"[Folio Q&A / Summary]     cache_hit=$0.000000 | "
        f"miss p50=${fo['cache_miss_distribution']['p50']['usd']} "
        f"({fo['cache_miss_distribution']['p50']['microusd']} uUSD) | "
        f"p95=${fo['cache_miss_distribution']['p95']['usd']} | "
        f"worst=${fo['cache_miss_distribution']['worst_case']['usd']}"
    )
    tts = report["tts"]
    print(
        f"[TTS per audio hour]      Edge=$0.000000 | "
        f"Fish/Vercel pre-2027=${tts['vercel_fish_s3_pro_pre_promo_expiry_2026_12_09']['usd']} | "
        f"post-2027=${tts['vercel_fish_s3_pro_post_promo_expiry_2027_01_02']['usd']} | "
        f"MiMo V2.6=unknown"
    )
    stt = report["stt"]
    print(
        f"[STT per audio hour]      Transcript-First=$0.000000 | "
        f"Vercel Fish pre-2027=${stt['vercel_fish_transcribe_2_pro_pre_promo_2026_12_09']['usd']} | "
        f"Fish direct=${stt['fish_direct_transcribe_2_pro_promo_2026_12_09']['usd']} | "
        f"post-2027=${stt['fish_direct_transcribe_2_pro_post_promo_2027_01_02']['usd']}"
    )
    disc = report["discover_daily"]
    print(
        f"[Discover V2 Daily #11]   Background AI=$0.000000 | "
        f"Jev 420/d=${disc['jev_420_candidates_per_day']['monthly_30d']['usd']}/mo | "
        f"560/d=${disc['jev_560_candidates_per_day_p50']['monthly_30d']['usd']}/mo | "
        f"700/d=${disc['jev_700_candidates_per_day_worst_case']['monthly_30d']['usd']}/mo "
        f"(cap=${disc['approved_initial_monthly_cap_usd']}/mo)"
    )
    ci = report["infrastructure_and_ci"]["github_actions_ci"]
    print(
        f"[GitHub Actions CI]       ubuntu 10m=${ci['ubuntu_10min_pr_run']['usd']} | "
        f"macos-26 25m=${ci['macos_26_25min_ios_pr_run']['usd']} | "
        f"docs-only fast-skip=${ci['docs_only_pr_fast_skip_1min_ubuntu']['usd']}"
    )
    print(
        f"[PlanetScale Postgres]    live_bill_status={report['infrastructure_and_ci']['planetscale_postgres']['live_bill_status']}"
    )
    print(
        f"[Ledger Check]            active_reservations={report['dry_run_admission_ledger_summary']['active_reservations']} | "
        f"audit_records={report['dry_run_admission_ledger_summary']['audit_records']} | "
        f"gross_settled=${report['dry_run_admission_ledger_summary']['gross_settled']['usd']}"
    )
    print("========================================================================")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run reproducible Gate D unit economics dry-run report (zero live paid calls)."
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit full machine-readable JSON report to stdout.",
    )
    args = parser.parse_args()
    report = build_unit_economics_report()
    if args.json:
        print(json.dumps(report, indent=2, sort_keys=True))
    else:
        _print_human_summary(report)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

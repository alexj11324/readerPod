"""Unified AI/Media Provider Capability, Cost Governance, Budget Admission & Cache-Key SSOT.

Single Source of Truth backed by `backend/apps/core/provider_pricing_registry.json` (ADR 0006, Issue #32).

Shared across:
- Issue #5 (TTS Multi-Provider & Cost Governance)
- Issue #6 (Voice Catalog & Preview Caching)
- Issue #7 (Transcript-First STT Governance)
- Issue #8 (Full-Article Translation Free-First Routing)
- Issue #9 (Content Acquisition Fallback Chain)
- Issue #11 / #14 (Discover V2 Free-First & Zero-Background-AI Hard Contract)
- Issue #32 (Gate D Full-Callsite Cost Governance, Atomic Budget Admission & Audit Trail)

Non-negotiable invariants:
1. Five explicit billing tiers: `zero_unit_cost`, `time_limited_free`, `credit_covered`, `paid`, `unknown`.
2. Promotional / time-limited free models MUST declare `promo_expires_at` and NEVER be hardcoded as permanently free.
3. Fail-closed billing & budget admission: unregistered SKU, missing price, expired promo without approval,
   unapproved SKU, kill-switch active, gateway bypass, retry/size cap breach, or over-budget/concurrent oversell
   MUST fail closed before any outbound call.
4. Exact integer micro-USD (`1 USD = 1_000_000 microusd`) accounting separating gross spend, credit offset,
   and net spend, with immutable audit trail records and idempotent reconciliation/refunds.
5. Shared account concurrency pool (e.g., Fish Audio 5 shared slots across TTS + STT) with priority
   so background long-form STT never starves interactive reader TTS.
6. Deterministic Zone-scoped cache keys so Zone B/C private content NEVER leaks across users.
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import threading
import time
import uuid
from collections import OrderedDict, deque
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from decimal import Decimal
from enum import StrEnum
from pathlib import Path
from typing import Any, Iterator, Literal
from urllib.parse import urlsplit

MICROUSD_PER_USD = 1_000_000
CURRENCY_USD = "USD"
DEFAULT_REGISTRY_PATH = Path(__file__).resolve().with_name("provider_pricing_registry.json")


class BillingTier(StrEnum):
    ZERO_UNIT_COST = "zero_unit_cost"
    TIME_LIMITED_FREE = "time_limited_free"
    CREDIT_COVERED = "credit_covered"
    PAID = "paid"
    UNKNOWN = "unknown"


class BillingUnit(StrEnum):
    TOKEN_INPUT = "token_input"
    TOKEN_OUTPUT = "token_output"
    TOKEN_CACHED = "token_cached"
    CHAR = "char"
    SECOND = "second"
    MINUTE = "minute"
    REQUEST = "request"
    CREDIT = "credit"
    CPU_MS = "cpu_ms"
    GB_S = "gb_s"
    R2_CLASS_A = "r2_class_a"
    R2_CLASS_B = "r2_class_b"
    STORAGE_GB_MONTH = "storage_gb_month"


class ApprovalStatus(StrEnum):
    APPROVED_FREE_FIRST = "approved_free_first"
    APPROVED_CAPPED_PAID = "approved_capped_paid"
    DISABLED_BY_DEFAULT = "disabled_by_default"
    UNAPPROVED = "unapproved"


class CommercialStatus(StrEnum):
    VERIFIED_COMMERCIAL = "verified_commercial"
    PROTOTYPE_ONLY = "prototype_only"
    UNVERIFIED = "unverified"


class TranscriptAvailabilityState(StrEnum):
    EXISTS = "exists"
    NOT_PRESENT = "not_present"
    UNVERIFIED = "unverified"
    UNAVAILABLE = "unavailable"
    PROVIDER_TEMPORARY_FAILURE = "provider_temporary_failure"


class BudgetRejectionReason(StrEnum):
    UNKNOWN_SKU = "unknown_sku"
    MISSING_PRICE = "missing_price"
    PROMO_EXPIRED = "promo_expired"
    UNAPPROVED_SKU = "unapproved_sku"
    PAID_FALLBACK_DISALLOWED = "paid_fallback_disallowed"
    COMMERCIAL_TERMS_UNVERIFIED = "commercial_terms_unverified"
    KILL_SWITCH_ACTIVE = "kill_switch_active"
    GATEWAY_BYPASS_DETECTED = "gateway_bypass_detected"
    ACTION_BUDGET_EXCEEDED = "action_budget_exceeded"
    USER_DAILY_BUDGET_EXCEEDED = "user_daily_budget_exceeded"
    USER_MONTHLY_BUDGET_EXCEEDED = "user_monthly_budget_exceeded"
    GLOBAL_DAILY_BUDGET_EXCEEDED = "global_daily_budget_exceeded"
    GLOBAL_MONTHLY_BUDGET_EXCEEDED = "global_monthly_budget_exceeded"
    PROVIDER_MONTHLY_BUDGET_EXCEEDED = "provider_monthly_budget_exceeded"
    INPUT_LIMIT_EXCEEDED = "input_limit_exceeded"
    OUTPUT_LIMIT_EXCEEDED = "output_limit_exceeded"
    AUDIO_LIMIT_EXCEEDED = "audio_limit_exceeded"
    RETRY_LIMIT_EXCEEDED = "retry_limit_exceeded"
    TIMEOUT_LIMIT_EXCEEDED = "timeout_limit_exceeded"
    DISCOVER_POLICY_VIOLATION = "discover_policy_violation"
    IMPLICIT_AI_TRIGGER_FORBIDDEN = "implicit_ai_trigger_forbidden"
    INVALID_ESTIMATE = "invalid_estimate"
    CONCURRENCY_LIMIT_EXCEEDED = "concurrency_limit_exceeded"


class PaidFallbackNotApprovedError(RuntimeError):
    """Raised when a model requires paid execution or has unknown billing/expired promo without approval."""


class BudgetAdmissionError(PaidFallbackNotApprovedError):
    """Structured fail-closed rejection raised by the Single Budget Admission Contract."""

    def __init__(
        self,
        message: str,
        *,
        reason: BudgetRejectionReason,
        sku_id: str,
        http_status: int = 403,
        trace_id: str = "",
    ) -> None:
        super().__init__(message)
        self.reason = reason
        self.sku_id = sku_id
        self.http_status = http_status
        self.trace_id = trace_id


class ConcurrencyLimitExceededError(RuntimeError):
    """Raised when a shared provider concurrency pool cannot grant a slot within timeout."""


def _parse_iso_utc(value: str | None) -> datetime | None:
    if not value:
        return None
    normalized = value.strip()
    if normalized.endswith("Z"):
        normalized = normalized[:-1] + "+00:00"
    parsed = datetime.fromisoformat(normalized)
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def usd_to_microusd(amount_usd: float | Decimal | int) -> int:
    """Convert USD amount to conservative ceiling integer micro-USD."""
    if isinstance(amount_usd, bool):
        raise ValueError("Boolean is not a valid USD amount.")
    if isinstance(amount_usd, float) and (math.isnan(amount_usd) or math.isinf(amount_usd)):
        raise ValueError("USD amount must be finite.")
    dec = Decimal(str(amount_usd))
    if dec < 0:
        raise ValueError("USD amount must be non-negative.")
    scaled = dec * Decimal(MICROUSD_PER_USD)
    return int(math.ceil(scaled))


def microusd_to_usd_decimal(microusd: int) -> Decimal:
    """Convert exact integer micro-USD to 6-decimal-place Decimal USD."""
    return (Decimal(int(microusd)) / Decimal(MICROUSD_PER_USD)).quantize(Decimal("0.000001"))


@dataclass(frozen=True)
class FreeTierQuota:
    limit: int | None
    unit: BillingUnit
    reset_period: str
    note: str = ""


@dataclass(frozen=True)
class SkuPricingSpec:
    sku_id: str
    provider: str
    model_id: str
    capability: str
    billing_tier: BillingTier
    billing_unit: BillingUnit
    unit_scale: int
    currency: str
    unit_price_microusd: int | None
    post_promo_unit_price_microusd: int | None
    official_pricing_url: str
    verified_at: str
    account_or_zone: str
    free_tier_quota: FreeTierQuota | None
    credit_offset_microusd: int | None
    promo_expires_at: datetime | None
    approval_status: ApprovalStatus
    commercial_terms_verified: bool
    commercial_status: CommercialStatus
    gateway_required: bool
    quota_note: str
    max_concurrency: int
    timeout_seconds: float
    max_retries: int
    max_input_units: int | None
    max_output_units: int | None
    max_audio_seconds: int | None
    legacy_policy_modality: str
    include_in_provider_policies: bool = True

    def is_promo_expired(self, now: datetime | None = None) -> bool:
        if self.promo_expires_at is None:
            return False
        ref = now or datetime.now(timezone.utc)
        if ref.tzinfo is None:
            ref = ref.replace(tzinfo=timezone.utc)
        return ref >= self.promo_expires_at

    def effective_unit_price_microusd(self, now: datetime | None = None) -> int | None:
        """Return effective integer micro-USD per `unit_scale` units at `now`, or None if unknown."""
        if self.billing_tier == BillingTier.TIME_LIMITED_FREE:
            if self.promo_expires_at is None:
                return None
            if self.is_promo_expired(now=now):
                return self.post_promo_unit_price_microusd
            return self.unit_price_microusd
        if self.promo_expires_at is not None and self.is_promo_expired(now=now):
            return self.post_promo_unit_price_microusd
        return self.unit_price_microusd

    def effective_tier(self, now: datetime | None = None) -> BillingTier:
        """Downgrade expired time-limited free promos automatically to PAID (or UNKNOWN if price unset)."""
        if self.billing_tier != BillingTier.TIME_LIMITED_FREE:
            if self.billing_tier in {BillingTier.PAID, BillingTier.CREDIT_COVERED} and (
                self.effective_unit_price_microusd(now=now) is None
            ):
                return BillingTier.UNKNOWN
            return self.billing_tier
        if self.promo_expires_at is None:
            return BillingTier.UNKNOWN
        if self.is_promo_expired(now=now):
            return (
                BillingTier.PAID
                if self.post_promo_unit_price_microusd is not None
                else BillingTier.UNKNOWN
            )
        return BillingTier.TIME_LIMITED_FREE

    def estimate_cost_microusd(self, units: int, *, now: datetime | None = None) -> int | None:
        """Conservatively compute ceiling integer micro-USD for `units`, or None when price unknown."""
        if isinstance(units, bool) or not isinstance(units, int) or units < 0:
            raise ValueError("units must be a non-negative integer.")
        price = self.effective_unit_price_microusd(now=now)
        if price is None:
            return None
        if units == 0 or price == 0:
            return 0
        scale = max(1, self.unit_scale)
        return (units * price + scale - 1) // scale


@dataclass(frozen=True)
class ProviderModelPolicy:
    provider: str
    model_id: str
    modality: str  # "tts" | "stt" | "translation" | "extraction" | "decision"
    billing_tier: BillingTier
    billing_unit: str
    unit_price: float | None
    currency: str
    quota_note: str
    promo_expires_at: datetime | None
    source_url: str
    verified_at: str  # YYYY-MM-DD
    commercial_status: CommercialStatus
    max_concurrency: int = 5
    timeout_seconds: float = 30.0
    max_retries: int = 2
    approval_status: ApprovalStatus = ApprovalStatus.APPROVED_FREE_FIRST
    unit_price_microusd: int | None = None
    post_promo_unit_price_microusd: int | None = None
    unit_scale: int = 1
    gateway_required: bool = False

    def effective_tier(self, now: datetime | None = None) -> BillingTier:
        """Downgrade expired time-limited free promos automatically to PAID (or UNKNOWN if price unset)."""
        if self.billing_tier != BillingTier.TIME_LIMITED_FREE:
            return self.billing_tier
        if self.promo_expires_at is None:
            return BillingTier.UNKNOWN
        ref = now or datetime.now(timezone.utc)
        if ref.tzinfo is None:
            ref = ref.replace(tzinfo=timezone.utc)
        if ref >= self.promo_expires_at:
            post_price = (
                self.post_promo_unit_price_microusd
                if self.post_promo_unit_price_microusd is not None
                else self.unit_price
            )
            return BillingTier.PAID if post_price is not None else BillingTier.UNKNOWN
        return BillingTier.TIME_LIMITED_FREE


def _load_registry_payload(path: Path = DEFAULT_REGISTRY_PATH) -> dict[str, Any]:
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict) or not isinstance(raw.get("skus"), dict):
        raise RuntimeError(f"Invalid provider pricing registry schema at {path}")
    return raw


def load_pricing_registry(path: Path = DEFAULT_REGISTRY_PATH) -> dict[str, SkuPricingSpec]:
    """Load and validate the machine-readable provider pricing, quota & promo-expiry SSOT registry."""
    payload = _load_registry_payload(path)
    out: dict[str, SkuPricingSpec] = {}
    for key, entry in payload["skus"].items():
        if entry.get("sku_id") != key:
            raise RuntimeError(f"Registry key '{key}' does not match sku_id '{entry.get('sku_id')}'")
        if entry.get("currency") != CURRENCY_USD:
            raise RuntimeError(f"SKU '{key}' currency must be USD, got '{entry.get('currency')}'")
        raw_quota = entry.get("free_tier_quota")
        free_quota = (
            FreeTierQuota(
                limit=raw_quota.get("limit"),
                unit=BillingUnit(raw_quota["unit"]),
                reset_period=str(raw_quota.get("reset_period", "unknown")),
                note=str(raw_quota.get("note", "")),
            )
            if isinstance(raw_quota, dict)
            else None
        )
        limits = entry.get("limits") or {}
        spec = SkuPricingSpec(
            sku_id=str(entry["sku_id"]),
            provider=str(entry["provider"]),
            model_id=str(entry["model_id"]),
            capability=str(entry["capability"]),
            billing_tier=BillingTier(entry["billing_tier"]),
            billing_unit=BillingUnit(entry["billing_unit"]),
            unit_scale=max(1, int(entry.get("unit_scale", 1))),
            currency=str(entry["currency"]),
            unit_price_microusd=(
                int(entry["unit_price_microusd"])
                if entry.get("unit_price_microusd") is not None
                else None
            ),
            post_promo_unit_price_microusd=(
                int(entry["post_promo_unit_price_microusd"])
                if entry.get("post_promo_unit_price_microusd") is not None
                else None
            ),
            official_pricing_url=str(entry["official_pricing_url"]),
            verified_at=str(entry["verified_at"]),
            account_or_zone=str(entry["account_or_zone"]),
            free_tier_quota=free_quota,
            credit_offset_microusd=(
                int(entry["credit_offset_microusd"])
                if entry.get("credit_offset_microusd") is not None
                else None
            ),
            promo_expires_at=_parse_iso_utc(entry.get("promo_expires_at")),
            approval_status=ApprovalStatus(entry["approval_status"]),
            commercial_terms_verified=bool(entry["commercial_terms_verified"]),
            commercial_status=CommercialStatus(entry["commercial_status"]),
            gateway_required=bool(entry.get("gateway_required", False)),
            quota_note=str(entry.get("quota_note", "")),
            max_concurrency=int(limits.get("max_concurrency", 5)),
            timeout_seconds=float(limits.get("timeout_seconds", 30.0)),
            max_retries=int(limits.get("max_retries", 2)),
            max_input_units=(
                int(limits["max_input_units"])
                if limits.get("max_input_units") is not None
                else None
            ),
            max_output_units=(
                int(limits["max_output_units"])
                if limits.get("max_output_units") is not None
                else None
            ),
            max_audio_seconds=(
                int(limits["max_audio_seconds"])
                if limits.get("max_audio_seconds") is not None
                else None
            ),
            legacy_policy_modality=str(entry.get("legacy_policy_modality", entry["capability"])),
            include_in_provider_policies=bool(entry.get("include_in_provider_policies", False)),
        )
        out[key] = spec
    return out


def _spec_to_policy(spec: SkuPricingSpec) -> ProviderModelPolicy:
    # Preserve backward-compatible `unit_price` float (using post-promo price for TIME_LIMITED_FREE
    # so `effective_tier()` accurately distinguishes known post-promo PAID vs UNKNOWN).
    ref_microusd = (
        spec.post_promo_unit_price_microusd
        if spec.billing_tier == BillingTier.TIME_LIMITED_FREE
        else spec.unit_price_microusd
    )
    unit_price = (ref_microusd / MICROUSD_PER_USD) if ref_microusd is not None else None
    return ProviderModelPolicy(
        provider=spec.provider,
        model_id=spec.model_id,
        modality=spec.legacy_policy_modality,
        billing_tier=spec.billing_tier,
        billing_unit=spec.billing_unit.value,
        unit_price=unit_price,
        currency=spec.currency,
        quota_note=spec.quota_note,
        promo_expires_at=spec.promo_expires_at,
        source_url=spec.official_pricing_url,
        verified_at=spec.verified_at,
        commercial_status=spec.commercial_status,
        max_concurrency=spec.max_concurrency,
        timeout_seconds=spec.timeout_seconds,
        max_retries=spec.max_retries,
        approval_status=spec.approval_status,
        unit_price_microusd=spec.unit_price_microusd,
        post_promo_unit_price_microusd=spec.post_promo_unit_price_microusd,
        unit_scale=spec.unit_scale,
        gateway_required=spec.gateway_required,
    )


_REGISTRY_RAW = _load_registry_payload()
SKU_REGISTRY: dict[str, SkuPricingSpec] = load_pricing_registry()
PROVIDER_POLICIES: dict[str, ProviderModelPolicy] = {
    key: _spec_to_policy(spec)
    for key, spec in SKU_REGISTRY.items()
    if spec.include_in_provider_policies
}

DISCOVER_CONTRACT: dict[str, Any] = dict(_REGISTRY_RAW.get("discover_contract") or {})
DISCOVER_DAILY_CANDIDATE_MIN: int = int(DISCOVER_CONTRACT.get("daily_candidate_min", 420))
DISCOVER_DAILY_CANDIDATE_MAX: int = int(DISCOVER_CONTRACT.get("daily_candidate_max", 700))
DISCOVER_SOLE_DEFAULT_PAID_SKU: str = str(
    DISCOVER_CONTRACT.get("sole_default_paid_sku", "typesafe:jev-1.14.0")
)
DISCOVER_ALLOWED_POLICY_KEYS: frozenset[str] = frozenset(
    DISCOVER_CONTRACT.get(
        "allowed_skus",
        (
            "direct_http:beautifulsoup",
            "fxtwitter:public",
            "firecrawl:local",
            "cloudflare:browser_run",
            "typesafe:jev-1.14.0",
        ),
    )
)
IMPLICIT_ZERO_AI_TRIGGERS: frozenset[str] = frozenset(
    DISCOVER_CONTRACT.get(
        "implicit_zero_ai_triggers",
        ("save", "open", "scroll", "refresh", "sync", "cron", "queue_prewarm"),
    )
)
EXPLICIT_USER_AI_TRIGGERS: frozenset[str] = frozenset(
    {
        "user_tap_translate",
        "user_tap_folio",
        "user_tap_summary",
        "user_tap_tts",
        "user_tap_stt",
        "user_request_entity_resolve",
        "user_explicit_request",
    }
)


def is_cloudflare_gateway_url(url: str) -> bool:
    """Verify an outbound AI/media endpoint routes through Cloudflare AI Gateway or CF AI Binding."""
    cleaned = (url or "").strip()
    if not cleaned:
        return False
    if cleaned.startswith("cf-ai-binding://"):
        return True
    parsed = urlsplit(cleaned)
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https":
        return False
    if host == "gateway.ai.cloudflare.com":
        return True
    return host == "api.cloudflare.com" and "/ai/run" in parsed.path


def assert_discover_candidate_budget(candidate_count: int) -> None:
    """Enforce Discover V2 #11 daily candidate ceiling (420–700 daily raw candidates)."""
    if candidate_count < 0 or candidate_count > DISCOVER_DAILY_CANDIDATE_MAX:
        raise BudgetAdmissionError(
            f"Discover daily candidate count {candidate_count} exceeds #11 ceiling "
            f"({DISCOVER_DAILY_CANDIDATE_MIN}-{DISCOVER_DAILY_CANDIDATE_MAX}).",
            reason=BudgetRejectionReason.DISCOVER_POLICY_VIOLATION,
            sku_id=DISCOVER_SOLE_DEFAULT_PAID_SKU,
            http_status=403,
        )


def assert_explicit_user_trigger_for_ai(trigger: str, *, capability: str) -> None:
    """Enforce #11: save/open/scroll/refresh/sync/cron/queue_prewarm MUST trigger 0 generative AI calls."""
    normalized = (trigger or "").strip().lower()
    if normalized in IMPLICIT_ZERO_AI_TRIGGERS or normalized not in EXPLICIT_USER_AI_TRIGGERS:
        raise BudgetAdmissionError(
            f"Implicit or unapproved trigger '{trigger}' is forbidden for AI capability '{capability}' "
            "(Issue #11 zero-background-AI contract).",
            reason=BudgetRejectionReason.IMPLICIT_AI_TRIGGER_FORBIDDEN,
            sku_id=f"trigger:{capability}",
            http_status=403,
        )


def assert_discover_provider_allowed(
    policy_key: str,
    *,
    estimated_cost_usd: float = 0.0,
    budget_cap_usd: float | None = 5.0,
    allow_jev_paid: bool = True,
    allow_cf_browser_run: bool = False,
    now: datetime | None = None,
) -> ProviderModelPolicy:
    """Strict Discover V2 provider gate (2026-12-09 Issues #1/#5/#7/#8/#9/#11/#14).

    Prohibits Discover background jobs from invoking translation, summary, TTS, STT, embedding,
    Google Ranking API, Firecrawl Cloud, Exa, Apify, or paid X APIs.
    """
    if policy_key not in DISCOVER_ALLOWED_POLICY_KEYS:
        raise BudgetAdmissionError(
            f"Provider '{policy_key}' is prohibited in Discover V2 background pipelines "
            "(zero background translation/summary/TTS/STT/embedding/paid-search policy).",
            reason=BudgetRejectionReason.DISCOVER_POLICY_VIOLATION,
            sku_id=policy_key,
            http_status=403,
        )
    allow_paid = (policy_key == DISCOVER_SOLE_DEFAULT_PAID_SKU and allow_jev_paid) or (
        policy_key == "cloudflare:browser_run" and allow_cf_browser_run
    )
    return assert_billing_allowed(
        policy_key,
        allow_paid_fallback=allow_paid,
        estimated_cost_usd=estimated_cost_usd,
        budget_cap_usd=budget_cap_usd,
        now=now,
    )


def assert_billing_allowed(
    policy_key: str,
    *,
    allow_paid_fallback: bool = False,
    estimated_cost_usd: float = 0.0,
    budget_cap_usd: float | None = None,
    require_commercial_verified: bool = False,
    now: datetime | None = None,
) -> ProviderModelPolicy:
    """Fail-closed billing & commercial eligibility gate shared across TTS/STT/Translation/Folio/Extraction."""
    if os.environ.get("READERPOD_COST_KILL_SWITCH", "").strip().lower() == "true":
        raise BudgetAdmissionError(
            f"Cost governance kill-switch active for '{policy_key}'.",
            reason=BudgetRejectionReason.KILL_SWITCH_ACTIVE,
            sku_id=policy_key,
            http_status=503,
        )
    policy = PROVIDER_POLICIES.get(policy_key)
    spec = SKU_REGISTRY.get(policy_key)
    if policy is None and spec is None:
        raise BudgetAdmissionError(
            f"Unknown provider policy '{policy_key}' (fail-closed).",
            reason=BudgetRejectionReason.UNKNOWN_SKU,
            sku_id=policy_key,
            http_status=403,
        )
    if policy is None and spec is not None:
        policy = _spec_to_policy(spec)

    assert policy is not None

    if require_commercial_verified and policy.commercial_status != CommercialStatus.VERIFIED_COMMERCIAL:
        raise BudgetAdmissionError(
            f"Policy '{policy_key}' has commercial_status={policy.commercial_status.value}; "
            "commercial production use requires verification.",
            reason=BudgetRejectionReason.COMMERCIAL_TERMS_UNVERIFIED,
            sku_id=policy_key,
            http_status=403,
        )

    if spec is not None and spec.approval_status == ApprovalStatus.UNAPPROVED:
        raise BudgetAdmissionError(
            f"Policy '{policy_key}' has approval_status=unapproved (fail-closed).",
            reason=BudgetRejectionReason.UNAPPROVED_SKU,
            sku_id=policy_key,
            http_status=403,
        )

    tier = policy.effective_tier(now=now)
    if tier in {BillingTier.ZERO_UNIT_COST, BillingTier.TIME_LIMITED_FREE}:
        return policy

    if tier == BillingTier.UNKNOWN:
        reason = (
            BudgetRejectionReason.PROMO_EXPIRED
            if policy.billing_tier == BillingTier.TIME_LIMITED_FREE
            else BudgetRejectionReason.MISSING_PRICE
        )
        raise BudgetAdmissionError(
            f"Policy '{policy_key}' has UNKNOWN billing status or expired promo without verified pricing (fail-closed).",
            reason=reason,
            sku_id=policy_key,
            http_status=403,
        )

    if not allow_paid_fallback:
        reason = (
            BudgetRejectionReason.PROMO_EXPIRED
            if policy.billing_tier == BillingTier.TIME_LIMITED_FREE
            else BudgetRejectionReason.PAID_FALLBACK_DISALLOWED
        )
        raise BudgetAdmissionError(
            f"Policy '{policy_key}' requires paid/credit tier ({tier.value}), but allow_paid_fallback=False.",
            reason=reason,
            sku_id=policy_key,
            http_status=403,
        )

    if isinstance(estimated_cost_usd, float) and (
        math.isnan(estimated_cost_usd) or math.isinf(estimated_cost_usd) or estimated_cost_usd < 0
    ):
        raise BudgetAdmissionError(
            f"Invalid estimated_cost_usd={estimated_cost_usd!r} for '{policy_key}' (fail-closed).",
            reason=BudgetRejectionReason.INVALID_ESTIMATE,
            sku_id=policy_key,
            http_status=400,
        )

    if budget_cap_usd is not None and estimated_cost_usd > budget_cap_usd:
        raise BudgetAdmissionError(
            f"Estimated cost ${estimated_cost_usd:.4f} exceeds approved budget cap ${budget_cap_usd:.4f} for '{policy_key}'.",
            reason=BudgetRejectionReason.ACTION_BUDGET_EXCEEDED,
            sku_id=policy_key,
            http_status=429,
        )

    return policy


# ---------------------------------------------------------------------------
# Single Budget Admission Contract (Atomic Reserve + Idempotent Reconcile)
# ---------------------------------------------------------------------------


def _env_positive_int(name: str, default: int) -> int:
    raw = os.environ.get(name, "").strip()
    if raw:
        try:
            parsed = int(raw)
            if parsed >= 0:
                return parsed
        except ValueError:
            pass
    return default


# Conservative in-process engineering safety ceilings (micro-USD).
# Explicitly documented as fail-closed runaway-spend circuit breakers — NOT approved finance/production
# pricing caps (owner approval required before setting finance caps). All env-overridable.
DEFAULT_FAIL_CLOSED_ACTION_CAP_MICROUSD = 250_000        # $0.25 / single action
DEFAULT_FAIL_CLOSED_USER_DAILY_CAP_MICROUSD = 1_000_000  # $1.00 / user / UTC day
DEFAULT_FAIL_CLOSED_USER_MONTHLY_CAP_MICROUSD = 5_000_000  # $5.00 / user / UTC month
DEFAULT_FAIL_CLOSED_GLOBAL_DAILY_CAP_MICROUSD = 5_000_000  # $5.00 / worker / UTC day
DEFAULT_FAIL_CLOSED_GLOBAL_MONTHLY_CAP_MICROUSD = 25_000_000  # $25.00 / worker / UTC month
DEFAULT_FAIL_CLOSED_PROVIDER_MONTHLY_CAP_MICROUSD = 10_000_000  # $10.00 / provider / UTC month


@dataclass(frozen=True)
class BudgetLimits:
    """Explicit integer micro-USD budget & resource caps enforced atomically before outbound calls."""

    per_action_microusd: int | None = None
    per_user_daily_microusd: int | None = None
    per_user_monthly_microusd: int | None = None
    global_daily_microusd: int | None = None
    global_monthly_microusd: int | None = None
    per_provider_monthly_microusd: int | None = None
    max_input_units: int | None = None
    max_output_units: int | None = None
    max_audio_seconds: int | None = None
    max_retries: int | None = None
    max_timeout_seconds: float | None = None
    max_concurrency: int | None = None
    credit_offset_pool_microusd: int = 0

    @classmethod
    def default_fail_closed(cls) -> BudgetLimits:
        """Return conservative, non-None env-overridable fail-closed safety ceilings.

        Guarantees no caller accidentally operates with unlimited (`None`) caps by default.
        """
        return cls(
            per_action_microusd=_env_positive_int(
                "READERPOD_ACTION_BUDGET_CAP_MICROUSD",
                DEFAULT_FAIL_CLOSED_ACTION_CAP_MICROUSD,
            ),
            per_user_daily_microusd=_env_positive_int(
                "READERPOD_USER_DAILY_CAP_MICROUSD",
                DEFAULT_FAIL_CLOSED_USER_DAILY_CAP_MICROUSD,
            ),
            per_user_monthly_microusd=_env_positive_int(
                "READERPOD_USER_MONTHLY_CAP_MICROUSD",
                DEFAULT_FAIL_CLOSED_USER_MONTHLY_CAP_MICROUSD,
            ),
            global_daily_microusd=_env_positive_int(
                "READERPOD_GLOBAL_DAILY_CAP_MICROUSD",
                DEFAULT_FAIL_CLOSED_GLOBAL_DAILY_CAP_MICROUSD,
            ),
            global_monthly_microusd=_env_positive_int(
                "READERPOD_GLOBAL_MONTHLY_CAP_MICROUSD",
                DEFAULT_FAIL_CLOSED_GLOBAL_MONTHLY_CAP_MICROUSD,
            ),
            per_provider_monthly_microusd=_env_positive_int(
                "READERPOD_PROVIDER_MONTHLY_CAP_MICROUSD",
                DEFAULT_FAIL_CLOSED_PROVIDER_MONTHLY_CAP_MICROUSD,
            ),
            credit_offset_pool_microusd=0,
        )


@dataclass(frozen=True)
class BudgetReservation:
    reservation_id: str
    trace_id: str
    idempotency_key: str | None
    sku_id: str
    provider: str
    action: str
    user_id: str
    day_bucket: str
    month_bucket: str
    reserved_units: int
    reserved_gross_microusd: int
    reserved_credit_offset_microusd: int
    reserved_net_microusd: int
    cache_hit: bool
    created_at: datetime


AuditOutcome = Literal[
    "reserved",
    "reconciled",
    "refunded",
    "retained_unknown_actual",
    "cache_hit_zero_bill",
    "rejected",
]


@dataclass(frozen=True)
class BudgetAuditRecord:
    audit_id: str
    reservation_id: str
    trace_id: str
    sku_id: str
    provider: str
    action: str
    user_id: str
    outcome: AuditOutcome
    gross_microusd: int
    credit_offset_microusd: int
    net_microusd: int
    estimated_gross_microusd: int
    actual_units: int | None
    is_estimated: bool
    reason: str
    recorded_at: datetime


@dataclass(frozen=True)
class BudgetSpendSummary:
    currency: str
    gross_settled_microusd: int
    credit_offset_settled_microusd: int
    net_settled_microusd: int
    gross_reserved_inflight_microusd: int
    credit_offset_reserved_inflight_microusd: int
    net_reserved_inflight_microusd: int
    total_committed_gross_microusd: int
    total_committed_net_microusd: int
    active_reservation_count: int
    audit_record_count: int


DEFAULT_MAX_AUDIT_RECORDS = 2_000
DEFAULT_MAX_SETTLED_CACHE = 2_000
DEFAULT_MAX_BUCKET_ENTRIES = 1_024


class BudgetAdmissionController:
    """Thread-safe Single Budget Admission Contract enforcing fail-closed reservation & reconciliation.

    All monetary figures use exact integer micro-USD (`1 USD = 1_000_000 microusd`).
    Guarantees:
    - O(1) active inflight accounting + bounded LRU settled/idempotency caches + bounded ring-buffer
      audit trail (`deque(maxlen=max_audit_records)`) so long-lived Gunicorn workers never leak memory.
    - Non-`None` fail-closed safety ceilings (`BudgetLimits.default_fail_closed()`) whenever no explicit
      `default_limits` are supplied.
    - Atomic check-and-reserve under `threading.RLock` preventing concurrent oversell / double-spend.
    - Multi-worker production note: this in-process controller guards per-worker concurrency & burst
      spend in O(1); multi-worker / multi-container production deployments layer shared persistent
      ledgers (PlanetScale Postgres `ProviderCallLedger` / `CoReaderUsageLedger` and R2 monthly ledgers)
      so caps remain authoritative across container restarts and worker replicas.
    """

    def __init__(
        self,
        *,
        registry: dict[str, SkuPricingSpec] | None = None,
        default_limits: BudgetLimits | None = None,
        max_audit_records: int = DEFAULT_MAX_AUDIT_RECORDS,
        max_settled_cache: int = DEFAULT_MAX_SETTLED_CACHE,
        max_bucket_entries: int = DEFAULT_MAX_BUCKET_ENTRIES,
    ) -> None:
        self._registry = dict(registry) if registry is not None else dict(SKU_REGISTRY)
        self._default_limits = (
            default_limits if default_limits is not None else BudgetLimits.default_fail_closed()
        )
        self._max_audit_records = max(1, int(max_audit_records))
        self._max_settled_cache = max(1, int(max_settled_cache))
        self._max_bucket_entries = max(16, int(max_bucket_entries))

        self._lock = threading.RLock()
        self._kill_switches: set[str] = set()

        # Bounded reservation & audit stores:
        # - `_active_reservations` holds ONLY inflight un-reconciled reservations.
        # - `_settled_reservations` and `_by_idempotency_key` are bounded LRU OrderedDicts.
        # - `_audit_trail` is a bounded ring buffer (`deque(maxlen=...)`).
        self._active_reservations: dict[str, BudgetReservation] = {}
        self._settled_reservations: OrderedDict[str, BudgetAuditRecord] = OrderedDict()
        self._by_idempotency_key: OrderedDict[str, BudgetReservation] = OrderedDict()
        self._audit_trail: deque[BudgetAuditRecord] = deque(maxlen=self._max_audit_records)

        # O(1) inflight counters keyed by scope (decremented & pruned immediately on reconcile)
        self._inflight_sku_concurrency: dict[str, int] = {}
        self._inflight_user_day: dict[tuple[str, str], int] = {}
        self._inflight_user_month: dict[tuple[str, str], int] = {}
        self._inflight_global_day: dict[str, int] = {}
        self._inflight_global_month: dict[str, int] = {}
        self._inflight_provider_month: dict[tuple[str, str], int] = {}
        self._inflight_gross_total: int = 0
        self._inflight_credit_offset_total: int = 0
        self._inflight_net_total: int = 0

        # Settled spend maps keyed by scope (bounded LRU eviction of oldest windows)
        self._settled_user_day: OrderedDict[tuple[str, str], int] = OrderedDict()
        self._settled_user_month: OrderedDict[tuple[str, str], int] = OrderedDict()
        self._settled_global_day: OrderedDict[str, int] = OrderedDict()
        self._settled_global_month: OrderedDict[str, int] = OrderedDict()
        self._settled_provider_month: OrderedDict[tuple[str, str], int] = OrderedDict()

        self._gross_settled_total: int = 0
        self._credit_offset_settled_total: int = 0
        self._net_settled_total: int = 0

    def reset(self) -> None:
        """Reset all in-memory ledgers and kill-switches (intended for isolated unit tests)."""
        with self._lock:
            self._kill_switches.clear()
            self._active_reservations.clear()
            self._settled_reservations.clear()
            self._by_idempotency_key.clear()
            self._audit_trail.clear()
            self._inflight_sku_concurrency.clear()
            self._inflight_user_day.clear()
            self._inflight_user_month.clear()
            self._inflight_global_day.clear()
            self._inflight_global_month.clear()
            self._inflight_provider_month.clear()
            self._inflight_gross_total = 0
            self._inflight_credit_offset_total = 0
            self._inflight_net_total = 0
            self._settled_user_day.clear()
            self._settled_user_month.clear()
            self._settled_global_day.clear()
            self._settled_global_month.clear()
            self._settled_provider_month.clear()
            self._gross_settled_total = 0
            self._credit_offset_settled_total = 0
            self._net_settled_total = 0

    def set_kill_switch(self, scope: str = "global", *, active: bool = True) -> None:
        """Activate or deactivate an emergency cost kill-switch (`global`, provider name, or `sku_id`)."""
        normalized = scope.strip()
        with self._lock:
            if active:
                self._kill_switches.add(normalized)
            else:
                self._kill_switches.discard(normalized)

    def _is_kill_switch_active(self, sku_id: str, provider: str) -> bool:
        if os.environ.get("READERPOD_COST_KILL_SWITCH", "").strip().lower() == "true":
            return True
        return (
            "global" in self._kill_switches
            or sku_id in self._kill_switches
            or provider in self._kill_switches
        )

    def _put_lru(self, cache: OrderedDict[Any, Any], key: Any, value: Any, max_size: int) -> None:
        if key in cache:
            cache.move_to_end(key)
        cache[key] = value
        while len(cache) > max_size:
            cache.popitem(last=False)

    def _add_inflight(self, r: BudgetReservation) -> None:
        self._inflight_sku_concurrency[r.sku_id] = self._inflight_sku_concurrency.get(r.sku_id, 0) + 1
        if r.reserved_gross_microusd > 0:
            ud = (r.user_id, r.day_bucket)
            um = (r.user_id, r.month_bucket)
            pm = (r.provider, r.month_bucket)
            self._inflight_user_day[ud] = self._inflight_user_day.get(ud, 0) + r.reserved_gross_microusd
            self._inflight_user_month[um] = self._inflight_user_month.get(um, 0) + r.reserved_gross_microusd
            self._inflight_global_day[r.day_bucket] = (
                self._inflight_global_day.get(r.day_bucket, 0) + r.reserved_gross_microusd
            )
            self._inflight_global_month[r.month_bucket] = (
                self._inflight_global_month.get(r.month_bucket, 0) + r.reserved_gross_microusd
            )
            self._inflight_provider_month[pm] = (
                self._inflight_provider_month.get(pm, 0) + r.reserved_gross_microusd
            )
        self._inflight_gross_total += r.reserved_gross_microusd
        self._inflight_credit_offset_total += r.reserved_credit_offset_microusd
        self._inflight_net_total += r.reserved_net_microusd

    def _release_inflight(self, r: BudgetReservation) -> None:
        rem_conc = self._inflight_sku_concurrency.get(r.sku_id, 0) - 1
        if rem_conc <= 0:
            self._inflight_sku_concurrency.pop(r.sku_id, None)
        else:
            self._inflight_sku_concurrency[r.sku_id] = rem_conc
        if r.reserved_gross_microusd > 0:
            for mapping, key in (
                (self._inflight_user_day, (r.user_id, r.day_bucket)),
                (self._inflight_user_month, (r.user_id, r.month_bucket)),
                (self._inflight_global_day, r.day_bucket),
                (self._inflight_global_month, r.month_bucket),
                (self._inflight_provider_month, (r.provider, r.month_bucket)),
            ):
                remaining = mapping.get(key, 0) - r.reserved_gross_microusd
                if remaining <= 0:
                    mapping.pop(key, None)
                else:
                    mapping[key] = remaining
        self._inflight_gross_total = max(0, self._inflight_gross_total - r.reserved_gross_microusd)
        self._inflight_credit_offset_total = max(
            0, self._inflight_credit_offset_total - r.reserved_credit_offset_microusd
        )
        self._inflight_net_total = max(0, self._inflight_net_total - r.reserved_net_microusd)

    def _add_settled_bucket(self, mapping: OrderedDict[Any, int], key: Any, delta: int) -> None:
        new_val = mapping.get(key, 0) + delta
        self._put_lru(mapping, key, new_val, self._max_bucket_entries)

    def _append_audit(
        self,
        *,
        reservation_id: str,
        trace_id: str,
        sku_id: str,
        provider: str,
        action: str,
        user_id: str,
        outcome: AuditOutcome,
        gross_microusd: int,
        credit_offset_microusd: int,
        net_microusd: int,
        estimated_gross_microusd: int,
        actual_units: int | None,
        is_estimated: bool,
        reason: str,
        now: datetime,
    ) -> BudgetAuditRecord:
        record = BudgetAuditRecord(
            audit_id=f"aud_{uuid.uuid4().hex[:16]}",
            reservation_id=reservation_id,
            trace_id=trace_id,
            sku_id=sku_id,
            provider=provider,
            action=action,
            user_id=user_id,
            outcome=outcome,
            gross_microusd=gross_microusd,
            credit_offset_microusd=credit_offset_microusd,
            net_microusd=net_microusd,
            estimated_gross_microusd=estimated_gross_microusd,
            actual_units=actual_units,
            is_estimated=is_estimated,
            reason=reason,
            recorded_at=now,
        )
        self._audit_trail.append(record)
        return record

    def _reject(
        self,
        *,
        message: str,
        reason: BudgetRejectionReason,
        sku_id: str,
        provider: str,
        action: str,
        user_id: str,
        trace_id: str,
        http_status: int,
        now: datetime,
    ) -> None:
        self._append_audit(
            reservation_id="rejected",
            trace_id=trace_id,
            sku_id=sku_id,
            provider=provider,
            action=action,
            user_id=user_id,
            outcome="rejected",
            gross_microusd=0,
            credit_offset_microusd=0,
            net_microusd=0,
            estimated_gross_microusd=0,
            actual_units=None,
            is_estimated=True,
            reason=reason.value,
            now=now,
        )
        raise BudgetAdmissionError(
            message,
            reason=reason,
            sku_id=sku_id,
            http_status=http_status,
            trace_id=trace_id,
        )

    def _active_sums(
        self,
        *,
        user_id: str,
        provider: str,
        day_bucket: str,
        month_bucket: str,
    ) -> tuple[int, int, int, int, int, int]:
        """O(1) lookup of inflight reserved micro-USD sums across all scopes + credit offset."""
        return (
            self._inflight_user_day.get((user_id, day_bucket), 0),
            self._inflight_user_month.get((user_id, month_bucket), 0),
            self._inflight_global_day.get(day_bucket, 0),
            self._inflight_global_month.get(month_bucket, 0),
            self._inflight_provider_month.get((provider, month_bucket), 0),
            self._inflight_credit_offset_total,
        )

    def reserve_budget(
        self,
        *,
        sku_id: str,
        action: str,
        user_id: str = "system",
        estimated_units: int = 1,
        estimated_gross_microusd: int | None = None,
        allow_paid_fallback: bool = False,
        require_commercial_verified: bool = False,
        routed_via_gateway: bool = True,
        gateway_url: str | None = None,
        context: Literal["reader", "discover", "ops", "sync"] = "reader",
        allow_cf_browser_run: bool = False,
        trigger: str | None = None,
        input_units: int | None = None,
        output_units: int | None = None,
        audio_seconds: int | None = None,
        retry_count: int = 0,
        timeout_seconds: float | None = None,
        cache_hit: bool = False,
        limits: BudgetLimits | None = None,
        idempotency_key: str | None = None,
        trace_id: str | None = None,
        now: datetime | None = None,
    ) -> BudgetReservation:
        """Atomically admit and conservatively reserve budget BEFORE calling any external provider."""
        ref_now = now or datetime.now(timezone.utc)
        if ref_now.tzinfo is None:
            ref_now = ref_now.replace(tzinfo=timezone.utc)
        req_trace = trace_id or f"trc_{uuid.uuid4().hex[:16]}"
        eff_limits = limits or self._default_limits
        day_bucket = ref_now.strftime("%Y-%m-%d")
        month_bucket = ref_now.strftime("%Y-%m")

        with self._lock:
            # Idempotent reuse for identical caller idempotency_key:
            # - In-flight duplicate -> return existing active reservation (no double-reserve).
            # - Already completed/cache-hit -> return settled reservation (no double-charge).
            # - Previously refunded (retry after 429/timeout/error) or evicted from settled LRU ->
            #   drop stale entry and re-run full admission for a fresh metered reservation.
            if idempotency_key:
                idem_scope = f"{user_id}|{sku_id}|{idempotency_key}"
                existing_res = self._by_idempotency_key.get(idem_scope)
                if existing_res is not None:
                    if existing_res.reservation_id in self._active_reservations:
                        self._by_idempotency_key.move_to_end(idem_scope)
                        return existing_res
                    existing_settled = self._settled_reservations.get(existing_res.reservation_id)
                    if existing_settled is not None and existing_settled.outcome != "refunded":
                        self._by_idempotency_key.move_to_end(idem_scope)
                        self._settled_reservations.move_to_end(existing_res.reservation_id)
                        return existing_res
                    self._by_idempotency_key.pop(idem_scope, None)

            # 1. Registry lookup (fail-closed on unregistered SKU)
            spec = self._registry.get(sku_id)
            if spec is None:
                self._reject(
                    message=f"Unregistered SKU '{sku_id}' rejected (fail-closed).",
                    reason=BudgetRejectionReason.UNKNOWN_SKU,
                    sku_id=sku_id,
                    provider="unknown",
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )
            assert spec is not None

            # 2. Cache hit short-circuit: authorized cache hits incur 0 provider spend & 0 outbound calls
            if cache_hit:
                res_id = f"res_{uuid.uuid4().hex[:16]}"
                reservation = BudgetReservation(
                    reservation_id=res_id,
                    trace_id=req_trace,
                    idempotency_key=idempotency_key,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    day_bucket=day_bucket,
                    month_bucket=month_bucket,
                    reserved_units=0,
                    reserved_gross_microusd=0,
                    reserved_credit_offset_microusd=0,
                    reserved_net_microusd=0,
                    cache_hit=True,
                    created_at=ref_now,
                )
                audit = self._append_audit(
                    reservation_id=res_id,
                    trace_id=req_trace,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    outcome="cache_hit_zero_bill",
                    gross_microusd=0,
                    credit_offset_microusd=0,
                    net_microusd=0,
                    estimated_gross_microusd=0,
                    actual_units=0,
                    is_estimated=False,
                    reason="authorized_cache_hit",
                    now=ref_now,
                )
                self._put_lru(self._settled_reservations, res_id, audit, self._max_settled_cache)
                if idempotency_key:
                    self._put_lru(
                        self._by_idempotency_key,
                        f"{user_id}|{sku_id}|{idempotency_key}",
                        reservation,
                        self._max_settled_cache,
                    )
                return reservation

            # 3. Kill-switch check (global, provider, or SKU) for outbound calls
            if self._is_kill_switch_active(sku_id, spec.provider):
                self._reject(
                    message=f"Cost governance kill-switch active for '{sku_id}' (provider={spec.provider}).",
                    reason=BudgetRejectionReason.KILL_SWITCH_ACTIVE,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=503,
                    now=ref_now,
                )

            # 4. Discover #11 zero-background-AI contract & implicit trigger check
            if context == "discover" and sku_id not in DISCOVER_ALLOWED_POLICY_KEYS:
                self._reject(
                    message=(
                        f"SKU '{sku_id}' is forbidden in Discover V2 background pipelines "
                        "(Issue #11 zero-background-AI contract)."
                    ),
                    reason=BudgetRejectionReason.DISCOVER_POLICY_VIOLATION,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )
            if (
                context == "discover"
                and sku_id == "cloudflare:browser_run"
                and not allow_cf_browser_run
            ):
                self._reject(
                    message="cloudflare:browser_run requires explicit opt-in in Discover V2.",
                    reason=BudgetRejectionReason.DISCOVER_POLICY_VIOLATION,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )
            if trigger is not None and spec.capability in {
                "translation",
                "folio",
                "tts",
                "stt",
                "embedding",
            }:
                norm_trigger = trigger.strip().lower()
                if norm_trigger in IMPLICIT_ZERO_AI_TRIGGERS or norm_trigger not in EXPLICIT_USER_AI_TRIGGERS:
                    self._reject(
                        message=(
                            f"Implicit trigger '{trigger}' is prohibited for AI capability "
                            f"'{spec.capability}' (sku={sku_id})."
                        ),
                        reason=BudgetRejectionReason.IMPLICIT_AI_TRIGGER_FORBIDDEN,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=403,
                        now=ref_now,
                    )

            # 5. Gateway bypass guard
            if spec.gateway_required:
                if not routed_via_gateway or (
                    gateway_url is not None and not is_cloudflare_gateway_url(gateway_url)
                ):
                    self._reject(
                        message=(
                            f"Direct gateway bypass blocked for '{sku_id}': must route via "
                            "Cloudflare AI Gateway."
                        ),
                        reason=BudgetRejectionReason.GATEWAY_BYPASS_DETECTED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=403,
                        now=ref_now,
                    )

            # 6. Resource / retry / timeout caps (anti-retry-storm & runaway payload guard)
            max_retries = (
                eff_limits.max_retries if eff_limits.max_retries is not None else spec.max_retries
            )
            if retry_count < 0 or retry_count > max_retries:
                self._reject(
                    message=f"Retry count {retry_count} exceeds max_retries={max_retries} for '{sku_id}'.",
                    reason=BudgetRejectionReason.RETRY_LIMIT_EXCEEDED,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=429,
                    now=ref_now,
                )

            max_timeout = (
                eff_limits.max_timeout_seconds
                if eff_limits.max_timeout_seconds is not None
                else spec.timeout_seconds
            )
            if timeout_seconds is not None and (timeout_seconds <= 0 or timeout_seconds > max_timeout):
                self._reject(
                    message=(
                        f"Timeout {timeout_seconds}s exceeds max_timeout_seconds={max_timeout}s "
                        f"for '{sku_id}'."
                    ),
                    reason=BudgetRejectionReason.TIMEOUT_LIMIT_EXCEEDED,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=400,
                    now=ref_now,
                )

            max_input = (
                eff_limits.max_input_units
                if eff_limits.max_input_units is not None
                else spec.max_input_units
            )
            eff_input_units = input_units if input_units is not None else estimated_units
            if max_input is not None and eff_input_units > max_input:
                self._reject(
                    message=f"Input units {eff_input_units} exceed max_input_units={max_input} for '{sku_id}'.",
                    reason=BudgetRejectionReason.INPUT_LIMIT_EXCEEDED,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=400,
                    now=ref_now,
                )

            max_output = (
                eff_limits.max_output_units
                if eff_limits.max_output_units is not None
                else spec.max_output_units
            )
            if output_units is not None and max_output is not None and output_units > max_output:
                self._reject(
                    message=f"Output units {output_units} exceed max_output_units={max_output} for '{sku_id}'.",
                    reason=BudgetRejectionReason.OUTPUT_LIMIT_EXCEEDED,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=400,
                    now=ref_now,
                )

            max_audio = (
                eff_limits.max_audio_seconds
                if eff_limits.max_audio_seconds is not None
                else spec.max_audio_seconds
            )
            if audio_seconds is not None and max_audio is not None and audio_seconds > max_audio:
                self._reject(
                    message=f"Audio duration {audio_seconds}s exceeds max_audio_seconds={max_audio}s for '{sku_id}'.",
                    reason=BudgetRejectionReason.AUDIO_LIMIT_EXCEEDED,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=400,
                    now=ref_now,
                )

            # 7. Approval status, commercial terms, promo expiry & pricing presence
            if spec.approval_status == ApprovalStatus.UNAPPROVED:
                self._reject(
                    message=f"SKU '{sku_id}' has approval_status=unapproved (fail-closed).",
                    reason=BudgetRejectionReason.UNAPPROVED_SKU,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )

            if require_commercial_verified and not spec.commercial_terms_verified:
                self._reject(
                    message=f"SKU '{sku_id}' commercial terms are not verified (fail-closed).",
                    reason=BudgetRejectionReason.COMMERCIAL_TERMS_UNVERIFIED,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )

            tier = spec.effective_tier(now=ref_now)
            if tier == BillingTier.UNKNOWN:
                reason = (
                    BudgetRejectionReason.PROMO_EXPIRED
                    if spec.billing_tier == BillingTier.TIME_LIMITED_FREE
                    else BudgetRejectionReason.MISSING_PRICE
                )
                self._reject(
                    message=f"SKU '{sku_id}' has unknown pricing or expired promo without post-promo rate.",
                    reason=reason,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )

            if tier in {BillingTier.PAID, BillingTier.CREDIT_COVERED} and not allow_paid_fallback:
                reason = (
                    BudgetRejectionReason.PROMO_EXPIRED
                    if spec.billing_tier == BillingTier.TIME_LIMITED_FREE
                    else BudgetRejectionReason.PAID_FALLBACK_DISALLOWED
                )
                self._reject(
                    message=f"SKU '{sku_id}' requires paid/credit tier ({tier.value}) with allow_paid_fallback=False.",
                    reason=reason,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )

            # 8. Conservative micro-USD cost calculation (fail-closed on invalid/uncalculable estimate)
            if isinstance(estimated_units, bool) or not isinstance(estimated_units, int) or estimated_units < 0:
                self._reject(
                    message=f"Invalid estimated_units={estimated_units!r} for '{sku_id}'.",
                    reason=BudgetRejectionReason.INVALID_ESTIMATE,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=400,
                    now=ref_now,
                )

            computed_microusd = spec.estimate_cost_microusd(estimated_units, now=ref_now)
            if computed_microusd is None:
                self._reject(
                    message=f"Unit price missing for SKU '{sku_id}' at {ref_now.isoformat()} (fail-closed).",
                    reason=BudgetRejectionReason.MISSING_PRICE,
                    sku_id=sku_id,
                    provider=spec.provider,
                    action=action,
                    user_id=user_id,
                    trace_id=req_trace,
                    http_status=403,
                    now=ref_now,
                )
            assert computed_microusd is not None

            if estimated_gross_microusd is not None:
                if (
                    isinstance(estimated_gross_microusd, bool)
                    or not isinstance(estimated_gross_microusd, int)
                    or estimated_gross_microusd < 0
                ):
                    self._reject(
                        message=f"Invalid estimated_gross_microusd={estimated_gross_microusd!r}.",
                        reason=BudgetRejectionReason.INVALID_ESTIMATE,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=400,
                        now=ref_now,
                    )
                reserved_gross = max(computed_microusd, estimated_gross_microusd)
            else:
                reserved_gross = computed_microusd

            # 9. Atomic multi-scope budget enforcement (settled + active inflight + this reservation)
            u_day_inf, u_mo_inf, g_day_inf, g_mo_inf, p_mo_inf, credit_inf = self._active_sums(
                user_id=user_id,
                provider=spec.provider,
                day_bucket=day_bucket,
                month_bucket=month_bucket,
            )

            if reserved_gross > 0:
                if (
                    eff_limits.per_action_microusd is not None
                    and reserved_gross > eff_limits.per_action_microusd
                ):
                    self._reject(
                        message=(
                            f"Reserved cost {reserved_gross} microUSD exceeds per-action cap "
                            f"{eff_limits.per_action_microusd} microUSD for '{sku_id}'."
                        ),
                        reason=BudgetRejectionReason.ACTION_BUDGET_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

                u_day_total = self._settled_user_day.get((user_id, day_bucket), 0) + u_day_inf + reserved_gross
                if (
                    eff_limits.per_user_daily_microusd is not None
                    and u_day_total > eff_limits.per_user_daily_microusd
                ):
                    self._reject(
                        message=(
                            f"User daily committed spend {u_day_total} microUSD exceeds cap "
                            f"{eff_limits.per_user_daily_microusd} microUSD."
                        ),
                        reason=BudgetRejectionReason.USER_DAILY_BUDGET_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

                u_mo_total = self._settled_user_month.get((user_id, month_bucket), 0) + u_mo_inf + reserved_gross
                if (
                    eff_limits.per_user_monthly_microusd is not None
                    and u_mo_total > eff_limits.per_user_monthly_microusd
                ):
                    self._reject(
                        message=(
                            f"User monthly committed spend {u_mo_total} microUSD exceeds cap "
                            f"{eff_limits.per_user_monthly_microusd} microUSD."
                        ),
                        reason=BudgetRejectionReason.USER_MONTHLY_BUDGET_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

                g_day_total = self._settled_global_day.get(day_bucket, 0) + g_day_inf + reserved_gross
                if (
                    eff_limits.global_daily_microusd is not None
                    and g_day_total > eff_limits.global_daily_microusd
                ):
                    self._reject(
                        message=(
                            f"Global daily committed spend {g_day_total} microUSD exceeds cap "
                            f"{eff_limits.global_daily_microusd} microUSD."
                        ),
                        reason=BudgetRejectionReason.GLOBAL_DAILY_BUDGET_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

                g_mo_total = self._settled_global_month.get(month_bucket, 0) + g_mo_inf + reserved_gross
                if (
                    eff_limits.global_monthly_microusd is not None
                    and g_mo_total > eff_limits.global_monthly_microusd
                ):
                    self._reject(
                        message=(
                            f"Global monthly committed spend {g_mo_total} microUSD exceeds cap "
                            f"{eff_limits.global_monthly_microusd} microUSD."
                        ),
                        reason=BudgetRejectionReason.GLOBAL_MONTHLY_BUDGET_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

                p_mo_total = (
                    self._settled_provider_month.get((spec.provider, month_bucket), 0)
                    + p_mo_inf
                    + reserved_gross
                )
                if (
                    eff_limits.per_provider_monthly_microusd is not None
                    and p_mo_total > eff_limits.per_provider_monthly_microusd
                ):
                    self._reject(
                        message=(
                            f"Provider '{spec.provider}' monthly committed spend {p_mo_total} microUSD "
                            f"exceeds cap {eff_limits.per_provider_monthly_microusd} microUSD."
                        ),
                        reason=BudgetRejectionReason.PROVIDER_MONTHLY_BUDGET_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

            # 9b. Atomic per-SKU concurrency cap (released in reconcile_reservation on success/error/cancel)
            eff_max_concurrency = (
                eff_limits.max_concurrency
                if eff_limits.max_concurrency is not None
                else spec.max_concurrency
            )
            if eff_max_concurrency is not None:
                active_for_sku = self._inflight_sku_concurrency.get(sku_id, 0)
                if eff_max_concurrency <= 0 or active_for_sku >= eff_max_concurrency:
                    self._reject(
                        message=(
                            f"Active concurrency {active_for_sku} reached max_concurrency="
                            f"{eff_max_concurrency} for '{sku_id}'."
                        ),
                        reason=BudgetRejectionReason.CONCURRENCY_LIMIT_EXCEEDED,
                        sku_id=sku_id,
                        provider=spec.provider,
                        action=action,
                        user_id=user_id,
                        trace_id=req_trace,
                        http_status=429,
                        now=ref_now,
                    )

            # 10. Separate gross cost vs credit offset vs net spend
            credit_offset = 0
            if tier == BillingTier.CREDIT_COVERED and eff_limits.credit_offset_pool_microusd > 0:
                remaining_credit = max(
                    0,
                    eff_limits.credit_offset_pool_microusd
                    - self._credit_offset_settled_total
                    - credit_inf,
                )
                credit_offset = min(reserved_gross, remaining_credit)
            net_microusd = reserved_gross - credit_offset

            res_id = f"res_{uuid.uuid4().hex[:16]}"
            reservation = BudgetReservation(
                reservation_id=res_id,
                trace_id=req_trace,
                idempotency_key=idempotency_key,
                sku_id=sku_id,
                provider=spec.provider,
                action=action,
                user_id=user_id,
                day_bucket=day_bucket,
                month_bucket=month_bucket,
                reserved_units=estimated_units,
                reserved_gross_microusd=reserved_gross,
                reserved_credit_offset_microusd=credit_offset,
                reserved_net_microusd=net_microusd,
                cache_hit=False,
                created_at=ref_now,
            )
            self._active_reservations[res_id] = reservation
            self._add_inflight(reservation)
            if idempotency_key:
                self._put_lru(
                    self._by_idempotency_key,
                    f"{user_id}|{sku_id}|{idempotency_key}",
                    reservation,
                    self._max_settled_cache,
                )

            self._append_audit(
                reservation_id=res_id,
                trace_id=req_trace,
                sku_id=sku_id,
                provider=spec.provider,
                action=action,
                user_id=user_id,
                outcome="reserved",
                gross_microusd=reserved_gross,
                credit_offset_microusd=credit_offset,
                net_microusd=net_microusd,
                estimated_gross_microusd=reserved_gross,
                actual_units=None,
                is_estimated=True,
                reason="admitted_and_reserved",
                now=ref_now,
            )
            return reservation

    def reconcile_reservation(
        self,
        reservation_id: str,
        *,
        actual_units: int | None = None,
        actual_gross_microusd: int | None = None,
        succeeded: bool = True,
        cancelled: bool = False,
        cache_hit: bool = False,
        reason: str = "",
        now: datetime | None = None,
    ) -> BudgetAuditRecord:
        """Idempotently settle a prior reservation after call completion, cancel, or failure."""
        ref_now = now or datetime.now(timezone.utc)
        if ref_now.tzinfo is None:
            ref_now = ref_now.replace(tzinfo=timezone.utc)

        with self._lock:
            # Strictly idempotent: repeated reconcile calls hit bounded settled LRU without double-mutating
            existing_settled = self._settled_reservations.get(reservation_id)
            if existing_settled is not None:
                self._settled_reservations.move_to_end(reservation_id)
                return existing_settled

            r = self._active_reservations.get(reservation_id)
            if r is None:
                raise KeyError(f"Unknown budget reservation '{reservation_id}'.")

            spec = self._registry.get(r.sku_id)

            # Validate inputs BEFORE popping active reservation or releasing inflight counters.
            outcome: AuditOutcome
            is_estimated = False
            settled_gross: int
            eff_reason = reason

            if cache_hit:
                outcome = "cache_hit_zero_bill"
                settled_gross = 0
                eff_reason = eff_reason or "cache_hit_zero_bill"
            elif cancelled or (
                not succeeded and actual_units is None and actual_gross_microusd is None
            ):
                outcome = "refunded"
                settled_gross = 0
                eff_reason = eff_reason or ("cancelled_refund" if cancelled else "failed_refund")
            elif actual_gross_microusd is not None:
                if (
                    isinstance(actual_gross_microusd, bool)
                    or not isinstance(actual_gross_microusd, int)
                    or actual_gross_microusd < 0
                ):
                    raise ValueError("actual_gross_microusd must be a non-negative integer.")
                outcome = "reconciled"
                settled_gross = actual_gross_microusd
                eff_reason = eff_reason or "reconciled_actual_microusd"
            elif actual_units is not None:
                if isinstance(actual_units, bool) or not isinstance(actual_units, int) or actual_units < 0:
                    raise ValueError("actual_units must be a non-negative integer.")
                computed = spec.estimate_cost_microusd(actual_units, now=r.created_at) if spec is not None else None
                if computed is None:
                    outcome = "retained_unknown_actual"
                    settled_gross = r.reserved_gross_microusd
                    is_estimated = True
                    eff_reason = eff_reason or "retained_conservative_estimate_missing_price"
                else:
                    outcome = "reconciled"
                    settled_gross = computed
                    eff_reason = eff_reason or "reconciled_actual_units"
            else:
                # Actual usage unknown on completed call -> retain conservative estimate (fail-safe!)
                outcome = "retained_unknown_actual"
                settled_gross = r.reserved_gross_microusd
                is_estimated = True
                eff_reason = eff_reason or "retained_conservative_estimate_unknown_actual"

            # Commit state transition atomically only after validation succeeded
            self._active_reservations.pop(reservation_id, None)
            self._release_inflight(r)

            settled_credit = min(settled_gross, r.reserved_credit_offset_microusd)
            settled_net = settled_gross - settled_credit

            if settled_gross > 0:
                self._add_settled_bucket(self._settled_user_day, (r.user_id, r.day_bucket), settled_gross)
                self._add_settled_bucket(self._settled_user_month, (r.user_id, r.month_bucket), settled_gross)
                self._add_settled_bucket(self._settled_global_day, r.day_bucket, settled_gross)
                self._add_settled_bucket(self._settled_global_month, r.month_bucket, settled_gross)
                self._add_settled_bucket(
                    self._settled_provider_month, (r.provider, r.month_bucket), settled_gross
                )
                self._gross_settled_total += settled_gross
                self._credit_offset_settled_total += settled_credit
                self._net_settled_total += settled_net

            record = self._append_audit(
                reservation_id=r.reservation_id,
                trace_id=r.trace_id,
                sku_id=r.sku_id,
                provider=r.provider,
                action=r.action,
                user_id=r.user_id,
                outcome=outcome,
                gross_microusd=settled_gross,
                credit_offset_microusd=settled_credit,
                net_microusd=settled_net,
                estimated_gross_microusd=r.reserved_gross_microusd,
                actual_units=actual_units,
                is_estimated=is_estimated,
                reason=eff_reason,
                now=ref_now,
            )
            self._put_lru(
                self._settled_reservations,
                reservation_id,
                record,
                self._max_settled_cache,
            )
            return record

    def get_active_concurrency(self, sku_id: str | None = None) -> int:
        """Return active in-flight reservation count for a specific SKU or across all SKUs."""
        with self._lock:
            if sku_id is not None:
                return self._inflight_sku_concurrency.get(sku_id, 0)
            return len(self._active_reservations)

    def get_spend_summary(self) -> BudgetSpendSummary:
        with self._lock:
            return BudgetSpendSummary(
                currency=CURRENCY_USD,
                gross_settled_microusd=self._gross_settled_total,
                credit_offset_settled_microusd=self._credit_offset_settled_total,
                net_settled_microusd=self._net_settled_total,
                gross_reserved_inflight_microusd=self._inflight_gross_total,
                credit_offset_reserved_inflight_microusd=self._inflight_credit_offset_total,
                net_reserved_inflight_microusd=self._inflight_net_total,
                total_committed_gross_microusd=self._gross_settled_total + self._inflight_gross_total,
                total_committed_net_microusd=self._net_settled_total + self._inflight_net_total,
                active_reservation_count=len(self._active_reservations),
                audit_record_count=len(self._audit_trail),
            )

    def get_audit_trail(self) -> tuple[BudgetAuditRecord, ...]:
        """Return an immutable snapshot of all budget admission and reconciliation audit records."""
        with self._lock:
            return tuple(self._audit_trail)


BudgetAdmission = BudgetAdmissionController
DEFAULT_BUDGET_ADMISSION = BudgetAdmissionController()


def reserve_budget(**kwargs: Any) -> BudgetReservation:
    """Reserve budget against the process-wide Single Budget Admission SSOT controller."""
    return DEFAULT_BUDGET_ADMISSION.reserve_budget(**kwargs)


def reconcile_reservation(reservation_id: str, **kwargs: Any) -> BudgetAuditRecord:
    """Reconcile a reservation against the process-wide Single Budget Admission SSOT controller."""
    return DEFAULT_BUDGET_ADMISSION.reconcile_reservation(reservation_id, **kwargs)


class SharedConcurrencyPool:
    """Process-local priority-aware concurrency governor (e.g., Fish Audio 5 shared slots across TTS+STT).

    Reserves interactive slots so background long-form STT cannot starve interactive TTS playback.
    """

    def __init__(self, max_slots: int = 5, reserved_interactive_slots: int = 2) -> None:
        self.max_slots = max(1, max_slots)
        self.reserved_interactive_slots = min(reserved_interactive_slots, max(0, self.max_slots - 1))
        self._lock = threading.Condition()
        self._active_total = 0
        self._active_background = 0

    @property
    def max_background_slots(self) -> int:
        return max(1, self.max_slots - self.reserved_interactive_slots)

    @contextmanager
    def acquire(self, *, interactive: bool = True, timeout: float = 5.0) -> Iterator[None]:
        deadline = time.monotonic() + timeout
        with self._lock:
            while True:
                can_acquire = (
                    self._active_total < self.max_slots
                    if interactive
                    else (
                        self._active_total < self.max_slots
                        and self._active_background < self.max_background_slots
                    )
                )
                if can_acquire:
                    self._active_total += 1
                    if not interactive:
                        self._active_background += 1
                    break
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise ConcurrencyLimitExceededError(
                        f"Shared concurrency pool exhausted (total={self._active_total}/{self.max_slots}, interactive={interactive})."
                    )
                self._lock.wait(timeout=remaining)
        try:
            yield
        finally:
            with self._lock:
                self._active_total = max(0, self._active_total - 1)
                if not interactive:
                    self._active_background = max(0, self._active_background - 1)
                self._lock.notify_all()


# Shared Fish Audio account pool (5 concurrent slots across TTS + STT; 2 reserved for interactive TTS)
FISH_SHARED_CONCURRENCY_POOL = SharedConcurrencyPool(max_slots=5, reserved_interactive_slots=2)


def build_scoped_cache_key(
    *,
    namespace: str,
    content_id: str,
    content_version: int,
    language: str,
    model_or_voice: str,
    visibility_zone: str,
    owner_user_id: str | None = None,
) -> str:
    """Build a deterministic, privacy-zone-isolated cache key for TTS, STT, or Translation objects.

    Zone A (`public`) may share cache across users; Zone B/C (`private`) ALWAYS requires a non-empty
    `owner_user_id` (fail-closed) to prevent cross-user leakage of private/paywalled content.
    """
    if visibility_zone == "public":
        scope = "zone_a:public"
    else:
        owner = (owner_user_id or "").strip()
        if not owner:
            raise ValueError(
                "Zone B/C private cache key requires a non-empty owner_user_id (fail-closed)."
            )
        scope = f"zone_c:user:{owner}"
    raw = f"{namespace}|{scope}|{content_id}|v{content_version}|{language}|{model_or_voice}"
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]
    return f"{namespace}/{scope}/{digest}"

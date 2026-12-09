"""Unified AI/Media Provider Capability, Cost Governance, Concurrency & Cache-Key Registry.

Shared across:
- Issue #5 (TTS Multi-Provider & Cost Governance)
- Issue #6 (Voice Catalog & Preview Caching)
- Issue #7 (Transcript-First STT Governance)
- Issue #8 (Full-Article Translation Free-First Routing)
- Issue #9 (Content Acquisition Fallback Chain)

Non-negotiable invariants:
1. Five explicit billing tiers: `zero_unit_cost`, `time_limited_free`, `credit_covered`, `paid`, `unknown`.
2. Promotional / time-limited free models MUST declare `promo_expires_at` and NEVER be hardcoded as permanently free.
3. Fail-closed billing guard: `unknown` or expired-promo or `paid` models NEVER auto-execute unless
   `allow_paid_fallback=True` AND `estimated_cost_usd <= remaining_budget_usd`.
4. Shared account concurrency pool (e.g., Fish Audio 5 shared slots across TTS + STT) with priority
   so background long-form STT never starves interactive reader TTS.
5. Deterministic Zone-scoped cache keys so Zone C private content NEVER leaks across users.
"""

from __future__ import annotations

import hashlib
import threading
import time
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from enum import StrEnum
from typing import Iterator


class BillingTier(StrEnum):
    ZERO_UNIT_COST = "zero_unit_cost"
    TIME_LIMITED_FREE = "time_limited_free"
    CREDIT_COVERED = "credit_covered"
    PAID = "paid"
    UNKNOWN = "unknown"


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


@dataclass(frozen=True)
class ProviderModelPolicy:
    provider: str
    model_id: str
    modality: str  # "tts" | "stt" | "translation" | "extraction"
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

    def effective_tier(self, now: datetime | None = None) -> BillingTier:
        """Downgrade expired time-limited free promos automatically to PAID (or UNKNOWN if price unset)."""
        if self.billing_tier != BillingTier.TIME_LIMITED_FREE:
            return self.billing_tier
        if self.promo_expires_at is None:
            return BillingTier.UNKNOWN
        ref = now or datetime.now(timezone.utc)
        if ref >= self.promo_expires_at:
            return BillingTier.PAID if self.unit_price is not None else BillingTier.UNKNOWN
        return BillingTier.TIME_LIMITED_FREE


class PaidFallbackNotApprovedError(RuntimeError):
    """Raised when a model requires paid execution or has unknown billing/expired promo without approval."""


class ConcurrencyLimitExceededError(RuntimeError):
    """Raised when a shared provider concurrency pool cannot grant a slot within timeout."""


# Official verified policy snapshot (2026-12-07; dynamically re-checked against promo_expires_at)
PROVIDER_POLICIES: dict[str, ProviderModelPolicy] = {
    "edge_tts:neural": ProviderModelPolicy(
        provider="edge_tts",
        model_id="edge-neural",
        modality="tts",
        billing_tier=BillingTier.ZERO_UNIT_COST,
        billing_unit="1m_chars",
        unit_price=0.0,
        currency="USD",
        quota_note="Microsoft Edge neural voices; fair-use rate limits apply",
        promo_expires_at=None,
        source_url="https://github.com/rany2/edge-tts",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.UNVERIFIED,
        max_concurrency=8,
        timeout_seconds=25.0,
    ),
    "vercel_ai_gateway:fish-audio/s3-pro": ProviderModelPolicy(
        provider="vercel_ai_gateway",
        model_id="fish-audio/s3-pro",
        modality="tts",
        billing_tier=BillingTier.TIME_LIMITED_FREE,
        billing_unit="1m_bytes",
        unit_price=15.0,
        currency="USD",
        quota_note=(
            "Routes via Cloudflare AI Gateway BYOK -> custom-vercel-ai-gateway (/v4/ai/speech-model) "
            "at $0 promo unit cost until 2027-01-01 08:00 UTC as same-voice fallback for native Fish "
            "HTTP streaming (zero cross-voice fallback to Edge TTS)"
        ),
        promo_expires_at=datetime(2027, 1, 1, 8, 0, 0, tzinfo=timezone.utc),
        source_url="https://vercel.com/ai-gateway",
        verified_at="2026-12-09",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=10,
        timeout_seconds=45.0,
    ),
    "fish_audio:s3-pro-free": ProviderModelPolicy(
        provider="fish_audio",
        model_id="s3-pro-free",
        modality="tts",
        billing_tier=BillingTier.TIME_LIMITED_FREE,
        billing_unit="1m_bytes",
        unit_price=15.0,
        currency="USD",
        quota_note="Fish official free/prototype model; 5 shared concurrent slots across TTS+STT on PAYG",
        promo_expires_at=datetime(2027, 1, 1, 8, 0, 0, tzinfo=timezone.utc),
        source_url="https://docs.fish.audio/developer-guide/models-pricing/pricing-and-rate-limits",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.PROTOTYPE_ONLY,
        max_concurrency=5,
        timeout_seconds=30.0,
    ),
    "xiaomi_mimo:mimo-v2.6-tts": ProviderModelPolicy(
        provider="xiaomi_mimo",
        model_id="mimo-v2.6-tts",
        modality="tts",
        billing_tier=BillingTier.UNKNOWN,
        billing_unit="1m_tokens",
        unit_price=None,
        currency="USD",
        quota_note="MiMo-V2.5-TTS retired Oct 2026; V2.6 SKU pricing/commercial terms require account verification",
        promo_expires_at=None,
        source_url="https://mimo.mi.com/docs/en-US/quick-start/usage-guide/audio/speech-synthesis",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.UNVERIFIED,
        max_concurrency=5,
        timeout_seconds=30.0,
    ),
    "vercel_ai_gateway:fish-audio/transcribe-2-pro": ProviderModelPolicy(
        provider="vercel_ai_gateway",
        model_id="fish-audio/transcribe-2-pro",
        modality="stt",
        billing_tier=BillingTier.TIME_LIMITED_FREE,
        billing_unit="audio_hour",
        unit_price=0.0,
        currency="USD",
        quota_note=(
            "Routes via Cloudflare AI Gateway BYOK -> custom-vercel-ai-gateway at $0 unit cost during "
            "Fish/Vercel promo window (until 2027-01-01 08:00 UTC); direct fish_audio:transcribe-2-pro as paid fallback"
        ),
        promo_expires_at=datetime(2027, 1, 1, 8, 0, 0, tzinfo=timezone.utc),
        source_url="https://vercel.com/ai-gateway",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=10,
        timeout_seconds=120.0,
    ),
    "fish_audio:transcribe-2-pro": ProviderModelPolicy(
        provider="fish_audio",
        model_id="transcribe-2-pro",
        modality="stt",
        billing_tier=BillingTier.PAID,
        billing_unit="audio_hour",
        unit_price=0.06,  # Direct Fish promo $0.06/hr until 2027-01-01 08:00 UTC, $0.16/hr standard
        currency="USD",
        quota_note="Fish direct promo $0.06/hr until 2027-01-01 08:00 UTC ($0.16/hr after); shares 5 slots with TTS",
        promo_expires_at=datetime(2027, 1, 1, 8, 0, 0, tzinfo=timezone.utc),
        source_url="https://docs.fish.audio/developer-guide/models-pricing/pricing-and-rate-limits",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=5,
        timeout_seconds=120.0,
    ),
    "cloudflare_workers_ai:whisper-large-v3-turbo": ProviderModelPolicy(
        provider="cloudflare_workers_ai",
        model_id="@cf/openai/whisper-large-v3-turbo",
        modality="stt",
        billing_tier=BillingTier.CREDIT_COVERED,
        billing_unit="audio_minute",
        unit_price=0.0005,
        currency="USD",
        quota_note="Cloudflare Workers AI daily free neurons + PAYG",
        promo_expires_at=None,
        source_url="https://developers.cloudflare.com/workers-ai/models/whisper-large-v3-turbo/",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=10,
        timeout_seconds=60.0,
    ),
    "google_vertex_ai:gemini-3.8-flash": ProviderModelPolicy(
        provider="google_vertex_ai",
        model_id="gemini-3.8-flash",
        modality="translation",
        billing_tier=BillingTier.CREDIT_COVERED,
        billing_unit="1m_tokens",
        unit_price=0.15,
        currency="USD",
        quota_note=(
            "Vertex AI Standard API via Cloudflare AI Gateway BYOK (Google credits, project "
            "crucial-robot-487704-q4); explicit user-triggered Reader translation only"
        ),
        promo_expires_at=None,
        source_url="https://ai.google.dev/gemini-api/docs/pricing",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=10,
        timeout_seconds=45.0,
    ),
    "google_vertex_ai:gemini-3.8-flash-batch": ProviderModelPolicy(
        provider="google_vertex_ai",
        model_id="gemini-3.8-flash-batch",
        modality="translation",
        billing_tier=BillingTier.CREDIT_COVERED,
        billing_unit="1m_tokens",
        unit_price=0.075,
        currency="USD",
        quota_note=(
            "DISABLED for Discover background translation (2026-12-09 Issues #8/#11/#14). "
            "Retained only for historical compatibility; must never run in Discover background pipelines."
        ),
        promo_expires_at=None,
        source_url="https://ai.google.dev/gemini-api/docs/pricing",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=10,
        timeout_seconds=120.0,
    ),
    "cloudflare_ai_gateway:gemini-2.5-flash": ProviderModelPolicy(
        provider="cloudflare_ai_gateway",
        model_id="google-ai-studio/gemini-2.5-flash",
        modality="translation",
        billing_tier=BillingTier.CREDIT_COVERED,
        billing_unit="1m_tokens",
        unit_price=0.15,
        currency="USD",
        quota_note="Routed via Cloudflare AI Gateway BYOK / Unified Billing",
        promo_expires_at=None,
        source_url="https://developers.cloudflare.com/ai-gateway/",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=10,
        timeout_seconds=45.0,
    ),
    "direct_http:beautifulsoup": ProviderModelPolicy(
        provider="direct_http",
        model_id="beautifulsoup-semantic",
        modality="extraction",
        billing_tier=BillingTier.ZERO_UNIT_COST,
        billing_unit="request",
        unit_price=0.0,
        currency="USD",
        quota_note="First-choice zero-cost direct HTTP + semantic HTML extraction",
        promo_expires_at=None,
        source_url="https://github.com/alexj11324/readerPod",
        verified_at="2026-12-07",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=16,
        timeout_seconds=15.0,
    ),
    "firecrawl:cloud": ProviderModelPolicy(
        provider="firecrawl",
        model_id="firecrawl-v1-scrape",
        modality="extraction",
        billing_tier=BillingTier.CREDIT_COVERED,
        billing_unit="credit",
        unit_price=0.001,
        currency="USD",
        quota_note="Disabled by default in Discover V2 (2026-12-09); requires explicit paid opt-in outside Discover",
        promo_expires_at=None,
        source_url="https://docs.firecrawl.dev/",
        verified_at="2026-12-09",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=5,
        timeout_seconds=30.0,
    ),
    "firecrawl:local": ProviderModelPolicy(
        provider="firecrawl_local",
        model_id="firecrawl-local-container",
        modality="extraction",
        billing_tier=BillingTier.ZERO_UNIT_COST,
        billing_unit="request",
        unit_price=0.0,
        currency="USD",
        quota_note=(
            "On-demand Firecrawl Local Linux Container ($0 API fee; CF Container CPU/mem/sleep billed separately; "
            "AGPL-3.0 compliance & live container spike pending verification; cloud api.firecrawl.dev strictly prohibited)"
        ),
        promo_expires_at=None,
        source_url="https://github.com/firecrawl/firecrawl",
        verified_at="2026-12-09",
        commercial_status=CommercialStatus.UNVERIFIED,
        max_concurrency=4,
        timeout_seconds=20.0,
    ),
    "cloudflare:browser_run": ProviderModelPolicy(
        provider="cloudflare_browser_run",
        model_id="cf-browser-run",
        modality="extraction",
        billing_tier=BillingTier.CREDIT_COVERED,
        billing_unit="browser_minute",
        unit_price=0.002,
        currency="USD",
        quota_note="Bounded dynamic rendering fallback for permitted JS-heavy pages only when free HTTP/Firecrawl Local fail",
        promo_expires_at=None,
        source_url="https://developers.cloudflare.com/browser-run/",
        verified_at="2026-12-09",
        commercial_status=CommercialStatus.VERIFIED_COMMERCIAL,
        max_concurrency=4,
        timeout_seconds=15.0,
    ),
    "fxtwitter:public": ProviderModelPolicy(
        provider="fxtwitter",
        model_id="api.fxtwitter.com",
        modality="extraction",
        billing_tier=BillingTier.ZERO_UNIT_COST,
        billing_unit="request",
        unit_price=0.0,
        currency="USD",
        quota_note="Free community JSON API for X Posts & X Long Articles (reuses LiveWebArticleExtractor contract; no auto paid fallback)",
        promo_expires_at=None,
        source_url="https://github.com/FixTweet/FxTwitter",
        verified_at="2026-12-09",
        commercial_status=CommercialStatus.UNVERIFIED,
        max_concurrency=6,
        timeout_seconds=12.0,
    ),
    "typesafe:jev-1.14.0": ProviderModelPolicy(
        provider="typesafe",
        model_id="jev-1.14.0",
        modality="decision",
        billing_tier=BillingTier.PAID,
        billing_unit="1m_input_tokens",
        unit_price=0.042,
        currency="USD",
        quota_note=(
            "Sole default paid third-party API for Discover V2 (Issue #11, 2026-12-09): routed via "
            "Cloudflare AI Gateway BYOK (`readerpod-ai-gateway/typesafe`), $0.042/Mtok input, "
            "$0 output, 64k per-request / 32k per-question default context; initial hard cap $5.00/mo"
        ),
        promo_expires_at=None,
        source_url="https://docs.typesafe.ai/models",
        verified_at="2026-12-09",
        commercial_status=CommercialStatus.UNVERIFIED,
        max_concurrency=8,
        timeout_seconds=15.0,
    ),
}

DISCOVER_ALLOWED_POLICY_KEYS: frozenset[str] = frozenset(
    {
        "direct_http:beautifulsoup",
        "fxtwitter:public",
        "firecrawl:local",
        "cloudflare:browser_run",
        "typesafe:jev-1.14.0",
    }
)


def assert_discover_provider_allowed(
    policy_key: str,
    *,
    estimated_cost_usd: float = 0.0,
    budget_cap_usd: float | None = 5.0,
    allow_jev_paid: bool = True,
    allow_cf_browser_run: bool = False,
) -> ProviderModelPolicy:
    """Strict Discover V2 provider gate (2026-12-09 Issues #1/#5/#7/#8/#9/#11/#14).

    Prohibits Discover background jobs from invoking translation, summary, TTS, STT, embedding,
    Google Ranking API, Firecrawl Cloud, Exa, Apify, or paid X APIs.
    """
    if policy_key not in DISCOVER_ALLOWED_POLICY_KEYS:
        raise PaidFallbackNotApprovedError(
            f"Provider '{policy_key}' is prohibited in Discover V2 background pipelines "
            "(zero background translation/summary/TTS/STT/embedding/paid-search policy)."
        )
    allow_paid = (policy_key == "typesafe:jev-1.14.0" and allow_jev_paid) or (
        policy_key == "cloudflare:browser_run" and allow_cf_browser_run
    )
    return assert_billing_allowed(
        policy_key,
        allow_paid_fallback=allow_paid,
        estimated_cost_usd=estimated_cost_usd,
        budget_cap_usd=budget_cap_usd,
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
    """Fail-closed billing & commercial eligibility gate shared across TTS/STT/Translation/Extraction."""
    policy = PROVIDER_POLICIES.get(policy_key)
    if policy is None:
        raise PaidFallbackNotApprovedError(f"Unknown provider policy '{policy_key}' (fail-closed).")

    if require_commercial_verified and policy.commercial_status != CommercialStatus.VERIFIED_COMMERCIAL:
        raise PaidFallbackNotApprovedError(
            f"Policy '{policy_key}' has commercial_status={policy.commercial_status.value}; commercial production use requires verification."
        )

    tier = policy.effective_tier(now=now)
    if tier in {BillingTier.ZERO_UNIT_COST, BillingTier.TIME_LIMITED_FREE}:
        return policy

    if tier == BillingTier.UNKNOWN:
        raise PaidFallbackNotApprovedError(
            f"Policy '{policy_key}' has UNKNOWN billing status or expired promo without verified pricing (fail-closed)."
        )

    if not allow_paid_fallback:
        raise PaidFallbackNotApprovedError(
            f"Policy '{policy_key}' requires paid/credit tier ({tier.value}), but allow_paid_fallback=False."
        )

    if budget_cap_usd is not None and estimated_cost_usd > budget_cap_usd:
        raise PaidFallbackNotApprovedError(
            f"Estimated cost ${estimated_cost_usd:.4f} exceeds approved budget cap ${budget_cap_usd:.4f} for '{policy_key}'."
        )

    return policy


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

    Zone A (`public`) may share cache across users; Zone B/C (`private`) ALWAYS binds `owner_user_id`
    to prevent cross-user leakage of private/paywalled content.
    """
    scope = "zone_a:public" if visibility_zone == "public" else f"zone_c:user:{owner_user_id or 'anonymous'}"
    raw = f"{namespace}|{scope}|{content_id}|v{content_version}|{language}|{model_or_voice}"
    digest = hashlib.sha256(raw.encode("utf-8")).hexdigest()[:32]
    return f"{namespace}/{scope}/{digest}"

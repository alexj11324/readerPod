# ADR 0006: Unified AI/Media Provider Cost Governance, Free-First Routing & Privacy-Scoped Caching

- **Status**: Accepted (Candidates tracked explicitly; unverified SKUs remain fail-closed)
- **Date**: 2026-12-07
- **Related Issues**: #1, #2, #5, #6, #7, #8, #9

## Context

ReaderPod integrates multiple external AI and media capabilities across TTS (#5), Voice Catalog (#6), STT (#7), Full-Article Translation (#8), and Content Acquisition (#9). Without a single governance contract:
- Time-limited promotional free models (e.g., Fish `s3-pro-free`, Fish `transcribe-2-pro` promo) risk silently incurring charges after expiration.
- Fish Audio's shared 5-slot PAYG concurrency across TTS + STT can allow long-form podcast transcription to starve interactive reader playback.
- Private/paywalled content (Zone C) could leak across users if object cache keys omit privacy scope.

## Decision

1. **Single Governance Registry (`backend/apps/core/provider_governance.py`)**:
   - Every external model/provider is registered with one of 5 explicit `BillingTier` values: `zero_unit_cost`, `time_limited_free` (with mandatory `promo_expires_at`), `credit_covered`, `paid`, or `unknown`.
   - `assert_billing_allowed(...)` enforces **fail-closed** gating: unknown pricing, expired promos, or paid tiers never auto-execute unless explicitly approved (`allow_paid_fallback=True`) within an explicit `budget_cap_usd`.
2. **Unified Cloudflare AI Gateway Routing**:
   - All third-party AI/TTS/STT credentials (`custom-fish-audio`, `custom-xiaomi-mimo`, LLMs) are stored in Cloudflare Secrets Store (BYOK) and invoked exclusively through `readerpod-ai-gateway` using least-privilege `cf-aig-authorization`.
3. **Shared Account Concurrency & Priority Scheduling**:
   - `FISH_SHARED_CONCURRENCY_POOL` enforces Fish Audio's 5 shared slots across TTS and STT, reserving 2 slots for interactive reader TTS so background STT cannot starve live playback.
4. **Transcript-First & Free-First Fallback Chains**:
   - **Content Extraction (#9)**: Direct HTTP + semantic HTML parser (`zero_unit_cost`) first; Firecrawl Cloud on-demand only when direct extraction fails and budget allows.
   - **Transcripts (#7, #9)**: Authorized cache → creator RSS transcript / platform captions → public publisher transcript → free/approved STT (`transcribe-2-pro` via Cloudflare AI Gateway). Zero STT calls when native transcripts exist.
   - **TTS (#5, #6)**: Per-language default voices persisted per user, static voice previews cached rather than re-synthesized per tap, and same-document narrator continuity preserved on transient errors.
5. **Privacy-Scoped Deterministic Cache Keys**:
   - `build_scoped_cache_key(...)` binds `content_version + language + model/voice + visibility_zone (+ owner_user_id for Zone C)`, guaranteeing zero cross-user leakage.

## Consequences

- Unverified SKUs (e.g., Xiaomi MiMo V2.6 pricing/commercial terms) remain explicitly marked `BillingTier.UNKNOWN` / `CommercialStatus.UNVERIFIED` until account-verified, preventing accidental surprise charges.
- All 5 P0 issues share one testable governance contract instead of duplicating retry/rate-limit/budget logic.

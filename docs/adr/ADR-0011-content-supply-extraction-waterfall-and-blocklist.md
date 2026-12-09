# ADR-0011: Content Supply, Extraction Waterfall, and Paywall Allowlist Policy (Issue #11 Phase A)

- **Status**: Accepted (Phase A Baseline + Paywall Allowlist Policy; Unverified Paid Providers Fail-Closed)
- **Date**: 2026-12-08
- **Related Issue**: `#11`
- **Related Spec**: `#1`, `specs/001-article-import-and-library/spec.md`, `specs/002-discover-and-cold-start/spec.md`
- **Extends**: `docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md`, `docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md`
- **Owners**: Backend / Content Extraction & Discovery Engineering

## Context

ReaderPod's Matter-first experience depends on a reliable, cost-disciplined, and legally compliant content supply pipeline spanning discovery search, article extraction, semantic indexing/ranking, and analytics. Rather than attempting generic scraping of known paywalled publishers (or relying solely on a small reactive blocklist), ReaderPod enforces an explicit **Paywall Allowlist Policy** across both the Cloudflare Edge Worker (`infra/workers/extract.ts`) and the Django extraction service (`backend/apps/extraction/policy.py`), while retaining an explicit admin domain blocklist override (`EXTRACTION_DOMAIN_BLOCKLIST`) for immediate hard-blocking.

Issue #11 Phase A establishes the canonical technology stack, multi-tier search and extraction waterfalls, the Paywall Allowlist Policy and admin blocklist override, compliance boundaries, and fail-closed credit verification gates before broader rollout.

## Constitution & Constraint Check

- **Matter-first & Native iOS/iPadOS Scope**: Yes. All backend contracts serve the native Swift iOS/iPadOS client (`SwiftUI` + selective `UIKit`/`WebKit`/`TextKit`) with deterministic `ContentBlock` payloads and native Safari handoff for blocklisted/paywalled domains.
- **Cloudflare-First / Zero-AWS Policy**: Yes. Uses Cloudflare Containers + Workers entrypoint, R2, Cron Triggers, Queues, Workflows, and PlanetScale for Postgres (`pgvector` HNSW). Zero AWS services (no EC2, ECS, Lambda, S3, RDS, ElastiCache).
- **Three-Zone Privacy & Copyright Isolation**: Yes. Public discovery and catalog extraction (Zone A) remain strictly isolated from private user library items (Zone B) and lawful user-authorized captures (Zone C). No paywall bypassing or credential sharing.

## Decided Direction vs. Unverified Candidates

### Decided Baseline (Phase A Active)
1. **Backend API & ORM**: **Django + Django Ninja** (Pydantic v2, OpenAPI 3.1 contract export, Django Admin for curation and regression fixtures).
2. **Primary Database & Vector Retrieval**: **PlanetScale for Postgres** with **`pgvector` HNSW** indexes for semantic similarity retrieval.
3. **Cloudflare-First Runtime & Async Infrastructure**:
   - **Cloudflare R2** for canonical article content JSON and media snapshots.
   - **Cloudflare Cron Triggers** for scheduled feed polling and catalog refresh.
   - **Cloudflare Queues** for decoupled extraction, embedding, and indexing workers.
   - **Cloudflare Workflows** for durable multi-step ingestion and enrichment orchestration.
4. **Paywall Allowlist Policy & Admin Blocklist Override**: Enforced in `backend/apps/extraction/policy.py`, `backend/apps/extraction/service.py`, and `infra/workers/extract.ts` before any managed extraction provider (`Exa Contents`, `Firecrawl`, `Apify`) is invoked:
   - **Open / free web sites** (blogs, Guardian, Aeon, Quanta, X Articles, WeChat, free Substack posts, etc.) proceed through normal lawful extraction (`Readability -> Exa -> Firecrawl -> Apify`).
   - **Curated Known Paywalled Publishers (`KNOWN_PAYWALLED_DOMAINS`)**: `wsj.com`, `washingtonpost.com`, `ft.com`, `economist.com`, `bloomberg.com`, `barrons.com`, `theathletic.com`, `theinformation.com`, `newyorker.com`, `theatlantic.com`, `wired.com`, `hbr.org`, `stratechery.com`, `nytimes.com`, `scmp.com`, `nikkei.com`, `caixin.com` (apex + subdomains).
   - **Explicit Paywall Allowlist (`PAYWALL_ALLOWLIST_DOMAINS`)**: Configurable via env var `PAYWALL_ALLOWLIST_DOMAINS`, defaulting to `["nytimes.com"]`. Only paywalled publishers explicitly listed here are permitted to run through the extraction pipeline (`is_paywall_allowlisted: true`, `paywall_policy: "allowlisted"`).
   - **Non-Allowlisted Paywalled Publishers**: Short-circuit immediately to `allowlist_handoff` without calling Firecrawl, Exa Contents, or Apify. On Cloudflare Edge `/v1/extract`, returns HTTP `200` with `access_state: "paywall_preview"` or `"paywall_direct"`, `paywall_policy: "allowlist_handoff"`, `is_paywall_allowlisted: false`, and safe public metadata (from a `<3s` lightweight `<head>` OG/meta fetch if publicly reachable, or graceful domain-derived title/site name if 401/403).
   - **Admin Domain Blocklist Override (`EXTRACTION_DOMAIN_BLOCKLIST` / legacy `EXTRACTION_BLOCKLIST_EXTRA`)**: Highest precedence; returns `DOMAIN_BLOCKLISTED` (HTTP `451` on edge, `fallback_reason="domain_blocklisted"` in Django) with zero outbound HTTP fetches.
5. **Product Analytics**: **PostHog** for extraction funnel, access-state distribution, blocklist hit telemetry, and discovery engagement (strictly excluding Zone B/C private article bodies).

### Unverified Candidates (Fail-Closed Pending Credit & Spike Verification)
- **Search Discovery Waterfall**: **Exa** (primary neural/semantic discovery) -> **Apify `apify/google-search-scraper`** (fallback search).
- **Managed Extraction Fallback Tiers**: **Exa Contents / Firecrawl** (Tier 2) -> **Apify `apify/website-content-crawler`** (Tier 3).
- **Embeddings & Reranking**: **Gemini Embedding** (indexing into PlanetScale `pgvector` HNSW) + **Google Ranking API** (semantic reranking).

All unverified paid providers MUST remain **fail-closed** (gated by `assert_billing_allowed` and explicit environment opt-in) until credit coverage and post-credit unit economics are verified.

## Options Considered

1. **Option A — Single-Vendor Scraping + Unbounded Retries**:
   - *Pros*: Simpler wiring.
   - *Cons*: High per-article cost on plain static blogs, single-vendor lock-in, and legal/operational risk from attempting to scrape hard-paywalled publishers.
2. **Option B — Cost-Disciplined Tiered Waterfall + Pre-Fetch Domain Blocklist (Chosen)**:
   - *Pros*: Zero marginal extraction cost on standard public HTML via Readability/Defuddle; structured escalation only when needed; zero outbound requests to blocklisted hard-paywalled domains; narrow provider interfaces prevent vendor lock-in.
   - *Cons*: Requires maintaining clear fallback rules, access-state telemetry, and fail-closed billing gates per provider.

## Decision

### 1. Search Discovery Waterfall
1. **Tier 1 — Exa**: Primary semantic/neural search for topic discovery, author lookup, and high-signal long-form web content.
2. **Tier 2 — Apify (`apify/google-search-scraper`)**: Fallback search provider when Exa is unavailable, rate-limited, or lacks fresh index coverage for a query.

### 2. Content Extraction Waterfall
1. **Pre-Fetch Gate — SSRF Guard, Admin Blocklist, and Paywall Allowlist Policy**:
   - Validate URL scheme/IP (`assert_safe_public_url`) and canonicalize URL (`canonicalize_url`).
   - Evaluate `evaluate_extraction_policy(domain)` (Python: `backend/apps/extraction/policy.py`; Edge: `evaluatePaywallPolicy` in `infra/workers/extract.ts`). Matching covers both apex domains (`wsj.com`, `nytimes.com`) and all subdomains (`www.wsj.com`, `blogs.wsj.com`, `cooking.nytimes.com`) while rejecting non-subdomain suffix collisions (`notwsj.com`, `mynytimes.com`).
   - **Admin Blocklist (`EXTRACTION_DOMAIN_BLOCKLIST` / `EXTRACTION_BLOCKLIST_EXTRA`)**: Highest precedence. On match, short-circuit immediately with **zero HTTP fetches**, returning `DOMAIN_BLOCKLISTED` (HTTP `451` on edge; `access_state="paywall_preview"`, `fallback_reason="domain_blocklisted"`, `provider_used="domain_blocklist"` in Django).
   - **Paywall Allowlist (`KNOWN_PAYWALLED_DOMAINS` vs. `PAYWALL_ALLOWLIST_DOMAINS`, default `["nytimes.com"]`)**:
     - If domain is in `KNOWN_PAYWALLED_DOMAINS` and **NOT** in `PAYWALL_ALLOWLIST_DOMAINS`: **NEVER** invoke Firecrawl, Exa Contents, or Apify. Short-circuit to `paywall_policy="allowlist_handoff"`, `is_paywall_allowlisted=false` (Edge `/v1/extract` returns HTTP `200` with `access_state="paywall_preview"` or `"paywall_direct"` plus safe public metadata via `<3s` `<head>` fetch or graceful domain fallback; Django returns `access_state="paywall_preview"`, `fallback_reason="paywall_allowlist_handoff"`, `provider_used="paywall_allowlist_policy"` with zero outbound fetches). iOS/iPadOS client renders a clean preview/handoff card with direct **Open in Safari**.
     - If domain is in `KNOWN_PAYWALLED_DOMAINS` and **IN** `PAYWALL_ALLOWLIST_DOMAINS` (e.g., `nytimes.com`): allow normal extraction with `paywall_policy="allowlisted"`, `is_paywall_allowlisted=true`.
     - Open/free web sites: proceed with `paywall_policy="open_web"`, `is_paywall_allowlisted=false`.
   - Re-evaluate policy after any HTTP redirect to prevent shortlinks from bypassing the policy.
2. **Tier 1 — Direct HTTP + Local Semantic Parser (Readability / Defuddle)**:
   - Primary zero-marginal-cost path for standard public web articles.
3. **Tier 2 — Exa Contents / Firecrawl**:
   - Escalate only when Tier 1 returns `partial_extraction` or `fetch_failed` (never escalate `401`/`403` paywalls, blocklisted domains, or unsupported MIME types), or for complex P0 multi-source targets per ADR 0005.
4. **Tier 3 — Apify (`apify/website-content-crawler`)**:
   - Final lawful extraction fallback for stubborn public sites when Tier 1 and Tier 2 fail quality checks and paid fallback is explicitly approved.

### 3. Semantic Retrieval, Ranking & Telemetry
- Generate vector embeddings via **Gemini Embedding** and store/query them in **PlanetScale PostgreSQL (`pgvector` HNSW)**.
- Rerank top candidates using the **Google Ranking API** (fail-closed until credit gate passes).
- Emit structured extraction and discovery metrics (access states, provider tier usage, blocklist hits, latency) to **PostHog** without transmitting Zone B/C private content.

### 4. Explicit Compliance Boundary
- **Apify** (`apify/google-search-scraper`, `apify/website-content-crawler`), **Firecrawl**, and **Exa Contents** are used **strictly** for lawful public content extraction, formatting, and search fallback.
- These tools MUST **NEVER** be used for paywall bypass, credential sharing, anti-bot evasion against authenticated walls, or asserting commercial republication rights.
- Publishers on the Domain Blocklist receive **zero scraping attempts** from ReaderPod infrastructure.

### 5. Credit Verification Gates (Fail-Closed)
Before enabling paid tiers in staging or production, engineering MUST verify billing account linkage, SKU eligibility, quota limits, and post-credit run-rate for:
1. **Cloudflare Startup Credit**: Containers, Workers, R2, Queues, Workflows, Cron Triggers, and AI Gateway.
2. **GCP General Credit**: Gemini Embedding API and Gemini inference SKUs.
3. **$1,000 Google Ranking API Credit**: Discovery Engine Ranking API SKU eligibility and per-query cost.

Any service whose credit applicability or budget cap is unverified MUST remain **fail-closed** (`allow_paid_fallback=False` / unconfigured provider returns graceful fallback without incurring unapproved spend).

## Verification Plan & Acceptance Criteria

1. **Unit & Contract Tests**:
   - `backend/apps/extraction/tests/test_blocklist.py` proves:
     - `nytimes.com` (and subdomains) defaults to `allowlisted_paywall` (`is_paywall_allowlisted=True`, `paywall_policy="allowlisted"`).
     - Non-allowlisted known paywalled publishers (`wsj.com`, `washingtonpost.com`, `ft.com`, `economist.com`, etc.) short-circuit to `paywall_handoff` (`paywall_policy="allowlist_handoff"`, `is_paywall_allowlisted=False`) with **zero** primary/Firecrawl scraping calls.
     - Open sites (`oliverburkeman.com`, `aeon.co`) and suffix non-collisions (`notwsj.com`, `mynytimes.com`) proceed normally (`paywall_policy="open_web"`).
     - `PAYWALL_ALLOWLIST_DOMAINS` and `EXTRACTION_DOMAIN_BLOCKLIST` (plus legacy `EXTRACTION_BLOCKLIST_EXTRA`) dynamically override policy via environment variables without code changes.
2. **Live Cloudflare Edge Verification**:
   - `POST /v1/extract` on `readerpod-edge-gateway` returns HTTP `200` with `paywall_policy: "allowlist_handoff"`, `is_paywall_allowlisted: false`, `access_state: "paywall_direct"`/`"paywall_preview"` in `<1s` for `wsj.com` and `ft.com` without invoking Firecrawl/Exa/Apify, while `nytimes.com` is allowlisted (`is_paywall_allowlisted: true`).
3. **Phase A Infrastructure & Credit Spikes**:
   - Verify PlanetScale Postgres `pgvector` HNSW index creation and query latency.
   - Confirm Cloudflare Startup Credit, GCP General Credit, and $1,000 Ranking API Credit balances/SKUs before toggling paid waterfall providers out of fail-closed mode.
4. **PostHog Telemetry Verification**:
   - Confirm `extraction_paywall_handoff`, `extraction_blocklisted`, and waterfall tier events emit cleanly with zero private content leakage.

## Consequences

- **Positive**: Hard-paywalled publishers on the blocklist experience zero scraping traffic and users get immediate, honest Safari handoff; standard public articles stay near-zero extraction cost; paid providers remain strictly bounded by fail-closed credit gates.
- **Trade-offs**: Operators must curate `EXTRACTION_BLOCKLIST_EXTRA` as publisher policies evolve; unverified Tier 2/3 providers and Ranking API stay disabled until credit verification completes.
- **Exit / Migration Path**: All search, extraction, embedding, and ranking providers sit behind narrow Python interfaces, allowing any tier to be swapped or removed without altering client API contracts.

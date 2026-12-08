# ADR 0004: Content Supply, Extraction Waterfall, and Configurable Domain Blocklist (Issue #11 Phase A)

- **Status**: Accepted (Phase A Baseline; Unverified Paid Providers Fail-Closed)
- **Date**: 2026-12-08
- **Related Issue / Spec**: `#11`, `#1`, `specs/001-article-import-and-library/spec.md`, `specs/002-discover-and-cold-start/spec.md`
- **Extends**: `docs/adr/0004-planetscale-postgres-django-ninja-and-cf-gateway.md`, `docs/adr/0005-multi-source-content-acquisition-and-transcript-routing.md`
- **Owners**: Backend / Content Extraction & Discovery Engineering

## Context

ReaderPod's Matter-first experience depends on a reliable, cost-disciplined, and legally compliant content supply pipeline spanning discovery search, article extraction, semantic indexing/ranking, and analytics. At the same time, certain hard-paywalled publishers (starting with **The Washington Post** and **The Wall Street Journal**) must never be scraped or have their access controls probed; instead, they must short-circuit cleanly to a Safari handoff preview.

Issue #11 Phase A establishes the canonical technology stack, multi-tier search and extraction waterfalls, configurable domain blocklist, compliance boundaries, and fail-closed credit verification gates before broader rollout.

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
4. **Configurable Domain Blocklist**: Enforced in `backend/apps/extraction/security.py` and `backend/apps/extraction/service.py` before any outbound HTTP fetch, initialized with `washingtonpost.com` and `wsj.com` (apex + subdomains) and dynamically extensible via `EXTRACTION_BLOCKLIST_EXTRA`.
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
1. **Pre-Fetch Gate — SSRF Guard + Configurable Domain Blocklist**:
   - Validate URL scheme/IP (`assert_safe_public_url`) and canonicalize URL (`canonicalize_url`).
   - Check `is_blocklisted_extraction_domain(domain)` against `DEFAULT_EXTRACTION_BLOCKLIST_DOMAINS = frozenset({"washingtonpost.com", "wsj.com"})` unioned with any comma-separated domains in `EXTRACTION_BLOCKLIST_EXTRA`.
   - Matching covers both apex domains (`wsj.com`, `washingtonpost.com`) and all subdomains (`www.wsj.com`, `blogs.wsj.com`, `www.washingtonpost.com`) while rejecting non-subdomain suffix collisions (e.g., `notwsj.com`).
   - On match, short-circuit immediately with **zero HTTP fetches** and return:
     - `access_state = "paywall_preview"`
     - `fallback_reason = "domain_blocklisted"`
     - `provider_used = "domain_blocklist"`
     - iOS/iPadOS client renders a clean preview card with direct **Open in Safari** handoff.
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
   - `backend/apps/extraction/tests/test_blocklist.py` proves `wsj.com`, `www.wsj.com`, `blogs.wsj.com`, `washingtonpost.com`, and `www.washingtonpost.com` short-circuit to `access_state="paywall_preview"` and `fallback_reason="domain_blocklisted"` with **zero HTTP calls**.
   - Non-matching domains (`notwsj.com`, `aeon.co`, `oliverburkeman.com`) are never falsely blocklisted.
   - `EXTRACTION_BLOCKLIST_EXTRA` dynamically extends the blocklist without code changes.
2. **Phase A Infrastructure & Credit Spikes**:
   - Verify PlanetScale Postgres `pgvector` HNSW index creation and query latency.
   - Confirm Cloudflare Startup Credit, GCP General Credit, and $1,000 Ranking API Credit balances/SKUs before toggling paid waterfall providers out of fail-closed mode.
3. **PostHog Telemetry Verification**:
   - Confirm blocklist and waterfall tier events emit cleanly with zero private content leakage.

## Consequences

- **Positive**: Hard-paywalled publishers on the blocklist experience zero scraping traffic and users get immediate, honest Safari handoff; standard public articles stay near-zero extraction cost; paid providers remain strictly bounded by fail-closed credit gates.
- **Trade-offs**: Operators must curate `EXTRACTION_BLOCKLIST_EXTRA` as publisher policies evolve; unverified Tier 2/3 providers and Ranking API stay disabled until credit verification completes.
- **Exit / Migration Path**: All search, extraction, embedding, and ranking providers sit behind narrow Python interfaces, allowing any tier to be swapped or removed without altering client API contracts.

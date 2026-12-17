# ADR-0014: Zone A Discover R2 Shared Caching & Official Media Pass-Through — No AI Pre-Warming

- **Status**: Accepted (2026-12-09 Revision; 2026-12-16 Cleanup & Edge Cache Auth/Privacy Hardening)
- **Date**: 2026-12-09 (updated 2026-12-16; originally 2026-12-08)
- **Related Issue**: `#14`
- **Related Issues**: `#1`, `#5`, `#7`, `#8`, `#9`, `#11`
- **Owners**: Edge Workers & Media Pipeline (`infra/workers/extract.ts`, `infra/workers/discover-prewarm.ts`, `infra/workers/stt-proxy.ts`, `infra/workers/index.ts`, `infra/wrangler.jsonc`)

## Context

An earlier 2026-12-08 revision of `ADR-0014` introduced a 30-minute Cron + `IMPORT_QUEUE` (`kind: "discover_prewarm"`) pipeline that pre-warmed full-article extraction, bilingual (`en` & `zh-Hans`) AI summaries, optional translations, and full-article TTS audio (`Aria` / Fish / Edge TTS) for top Discover articles.

On 2026-12-09, Issues `#1`, `#5`, `#7`, `#8`, `#9`, `#11`, and `#14` revoked all Discover background generative AI pre-warming to enforce strict cost governance, copyright boundaries, and a free-first Discover architecture. Free tiers, promotional windows, and startup credits do NOT justify speculative background generation.

## Decision

### 1. Retained Capabilities (Zone A Legitimate Caching & Official Media Pass-Through)
1. **PostgreSQL Authority + R2 Shared Cache Compatibility**:
   - PostgreSQL remains the authoritative catalog, rights/scope ledger, and R2 object index.
   - Cloudflare R2 private bucket retains existing legitimate cached assets and compatible read paths across `cache/extract/v6/`, `cache/discover-public/v1/`, `cache/summaries/v2/` (historical `v1/` untouched), `cache/translations/v2/` (with read-only `v1/` fallback), `cache/tts/v1/`, and `cache/stt/v2/`.
   - **Never delete legitimate historical R2 caches or private user assets** during migration.
2. **On-Demand Extraction Caching (`cache/extract/v6/<sha256(url)>.json`, 24h TTL) & Bounded Discover Proofs (`cache/discover-public/v1/`)**:
   - `/v1/extract` serves fresh Zone A hits from R2 (`X-ReaderPod-Cache: HIT`) and writes on user-initiated reads; Discover collection performs only bounded authorized reading proofs and NEVER bulk-pre-warms generative AI over the catalog.
   - Discover cards default strictly to original-language title, publisher original description (omitted if empty), and permitted cover artwork (`UserLanguagePreference.translate_discover_cards` defaults to `false`).
3. **Copyright-Compliant Official Media Pass-Through**:
   - Original publisher article audio, official Podcast RSS audio enclosures, and official video CDN embeds (`<iframe>` via publisher origin `baseURL`) play directly when lawfully accessible.
   - NEVER mirror, proxy-rehost, or bulk-download third-party publisher audio/video streams in R2, and NEVER bypass access controls.
4. **User-Initiated On-Demand AI, Auth & Zone B/C Isolation**:
   - When a user explicitly requests Translation, TTS playback, Transcript/STT, or Folio Summary/Q&A inside the Reader, handlers verify authorization (`verifyOptionalEdgeAuth` / Clerk JWT / personal API token) BEFORE reading R2 caches or invoking providers, check authorized Zone A cache on public items, and invoke configured providers on miss per `#5`/`#7`/`#8`.
   - Requests marked Zone B/C private (`visibility_zone: "private"` / `privacy_zone: "zone_b" | "zone_c"`) or carrying `Cache-Control: private` / `no-store` MUST bypass shared Zone A `cache/*` R2 reads and writes (`X-ReaderPod-Cache: BYPASS`, `Cache-Control: private, no-store`).
   - Browsing Discover, saving an article, opening an article, pull-to-refresh, and library sync MUST NOT trigger generative translation, summary, TTS, or STT.
   - iOS/library self-healing may fetch lawful public extraction metadata and official RSS `<podcast:transcript>` tracks, but MUST NOT invoke Cloud STT implicitly. Only explicit user-initiated Reader/Audio transcription flows may call `CloudSTTClient`.

### 2. Revoked & Removed Capabilities
1. **Zero Discover Background AI Pre-Warming**:
   - Permanently removed Discover pre-warming of `en`/`zh-Hans` title/summary/batch/full-text translations, AI summaries, full-article TTS (including free Aria, Fish `s3-pro-free`, Vercel promo, MiMo, and Edge TTS), and Podcast STT.
   - `scheduled()` in `infra/workers/index.ts` runs on the consolidated `*/15 * * * *` cron trigger for user Inbox RSS polling, daily Discover reading orchestration, PostgreSQL catalog sync reconciliation, and non-AI synthetic extraction canaries — NEVER enqueuing `discover_prewarm` or invoking generative AI.
2. **Dead Pre-Warming Code Removed; Safe Legacy Queue Drain & 410 Endpoint Retained**:
   - Removed all unused legacy pre-warming helpers and constants (`DISCOVER_AI_PREWARM_ENABLED`, `enqueueDiscoverPrewarmUrls`, `prewarmDiscoverArticle`, `prewarmMarkerKey`, `isArticlePrewarmed`, `DEFAULT_PREWARM_TTS_*`, `PREWARM_*`).
   - `infra/workers/discover-prewarm.ts` retains only `DISCOVER_PREWARM_DISABLED_REASON` and `drainLegacyPrewarmMessages()` so `queue()` in `infra/workers/index.ts` safely acks any legacy in-flight `kind: "discover_prewarm"` messages with structured JSON logging (`discover_prewarm_cancelled_legacy`) without deleting the shared `IMPORT_QUEUE` or affecting `kind: "import_job"` messages.
   - `POST /v1/ops/discover/prewarm` returns HTTP `410 Gone` (`DISCOVER_PREWARM_DISABLED`).

## Consequences

- Discover background runs produce **0** translation, summary, TTS, STT, embedding, and paid-search requests while preserving instant Zone A R2 cache hits and full user-initiated Reader/Folio/TTS/STT capabilities.
- **Architectural & Runtime Verification (CI Gate)**: Enforced permanently on every PR via static import-graph boundary checks + runtime outbound/provider spy suites (`infra/workers/__tests__/discover-prewarm.test.mjs`, `backend/apps/discovery/tests/test_discover_zero_background_ai.py`) proving zero background AI across cron, queues, Discover feed/sections/related/signals, save/open/refresh/sync, plus working user-initiated flows, auth revocation, and Zone B/C cache bypass.
- **Production Observability (Ongoing Ops)**: Cloudflare AI Gateway `cf-aig-metadata` trigger tags (`user_tap_*` vs `system_discover_jev`), Worker structured logs, and `ProviderCallLedger` / `DiscoverDailyRunLedger` provide continuous post-deploy monitoring without blocking architectural closure on a manual 7-day soak gate.

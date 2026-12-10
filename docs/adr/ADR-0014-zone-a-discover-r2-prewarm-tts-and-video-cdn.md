# ADR-0014: Zone A Discover R2 Shared Caching & Official Media Pass-Through — No AI Pre-Warming

- **Status**: Accepted (2026-12-09 Revision — Revokes Async AI Summary / Translation / TTS / STT Pre-Warming)
- **Date**: 2026-12-09 (originally 2026-12-08)
- **Related Issue**: `#14`
- **Related Issues**: `#1`, `#5`, `#7`, `#8`, `#9`, `#11`
- **Owners**: Edge Workers & Media Pipeline (`infra/workers/extract.ts`, `infra/workers/discover-prewarm.ts`, `infra/workers/index.ts`, `infra/wrangler.jsonc`)

## Context

An earlier 2026-12-08 revision of `ADR-0014` introduced a 30-minute Cron + `IMPORT_QUEUE` (`kind: "discover_prewarm"`) pipeline that pre-warmed full-article extraction, bilingual (`en` & `zh-Hans`) AI summaries, optional translations, and full-article TTS audio (`Aria` / Fish / Edge TTS) for top Discover articles.

On 2026-12-09, Issues `#1`, `#5`, `#7`, `#8`, `#9`, `#11`, and `#14` revoked all Discover background generative AI pre-warming to enforce strict cost governance, copyright boundaries, and free-first Discover architecture. Free tiers, promotional windows, and startup credits do NOT justify speculative background generation.

## Decision

### 1. Retained Capabilities (Zone A Legitimate Caching & Official Media Pass-Through)
1. **PostgreSQL Authority + R2 Shared Cache Compatibility**:
   - PostgreSQL remains the authoritative catalog, rights/scope ledger, and R2 object index.
   - Cloudflare R2 private bucket retains existing legitimate cached assets and compatible read paths across `cache/extract/v1/`, `cache/summaries/v1/`, `cache/translations/v1/`, and `cache/tts/v1/`.
   - **Never delete legitimate historical R2 caches or private user assets** during migration.
2. **On-Demand Extraction Caching (`cache/extract/v1/<sha256(url)>.json`, 24h TTL)**:
   - `/v1/extract` serves fresh Zone A hits from R2 (`X-ReaderPod-Cache: HIT`) and writes on user-initiated reads or strictly bounded authorized quality checks — NEVER bulk-downloading the entire Discover catalog.
   - Discover cards default strictly to original-language title, publisher original description (omitted if empty), and permitted cover artwork.
3. **Copyright-Compliant Official Media Pass-Through**:
   - Original publisher article audio, official Podcast RSS audio enclosures, and official video CDN embeds (`<iframe>` via publisher origin `baseURL`) play directly when lawfully accessible.
   - NEVER mirror, proxy-rehost, or bulk-download third-party publisher audio/video streams in R2, and NEVER bypass access controls.
4. **User-Initiated On-Demand AI Remains Intact**:
   - When a user explicitly requests Translation, TTS playback, Transcript/STT, or Folio Summary/Q&A inside the Reader, handlers check authorized R2 cache first and invoke configured providers on miss per `#5`/`#7`/`#8`.
   - Browsing Discover, saving an article, opening an article, pull-to-refresh, and library sync MUST NOT trigger generative translation, summary, TTS, or STT.
   - iOS/library self-healing may fetch lawful public extraction metadata and official RSS `<podcast:transcript>` tracks, but MUST NOT invoke Cloud STT implicitly. The dedicated automatic `transcribeAudioViaCloudSTT` helper is removed so future agents cannot accidentally reintroduce that trigger; only explicit user-initiated Reader/Audio transcription flows may call `CloudSTTClient`.

### 2. Revoked & Disabled Capabilities
1. **Zero Discover Background AI Pre-Warming**:
   - Removed Discover pre-warming of `en`/`zh-Hans` title/summary/batch/full-text translations, AI summaries, full-article TTS (including free Aria, Fish `s3-pro-free`, Vercel promo, MiMo, and Edge TTS), and Podcast STT.
   - `scheduled()` in `infra/workers/index.ts` no longer enqueues `discover_prewarm` messages and runs public Discover collection strictly **once per 24 hours** (`0 5 * * *` + R2 daily idempotency guard).
2. **Safe Legacy Queue Drain & Endpoint Shutdown**:
   - `infra/workers/discover-prewarm.ts` is locked to `DISCOVER_AI_PREWARM_ENABLED = false`: `enqueueDiscoverPrewarmUrls()` is a no-op and `prewarmDiscoverArticle()` returns `status: "disabled_by_policy"` with **zero** calls to extract, summarize, translate, or synthesizeTts.
   - `queue()` in `infra/workers/index.ts` safely drains and acks any legacy in-flight `kind: "discover_prewarm"` messages with structured audit logging (`discover_prewarm_cancelled_legacy`) without deleting the shared `IMPORT_QUEUE` or interrupting legitimate `kind: "import_job"` user imports.
   - `POST /v1/ops/discover/prewarm` returns HTTP `410 Gone` (`DISCOVER_PREWARM_DISABLED`).

## Consequences

- Discover background runs produce **0** translation, summary, TTS, STT, embedding, and paid-search requests while preserving instant R2 cache hits and full user-initiated Reader/Folio capabilities.
- Locally verified via `infra/workers/__tests__/discover-prewarm.test.mjs`, `infra/workers/__tests__/discover.test.mjs`, the iOS static no-implicit-STT guard, and the offline 7-day production-equivalent Discover V2 regression gate. A continuous 7-day live production trace remains an operational acceptance observation and MUST NOT be claimed complete from tests or PR merge alone.

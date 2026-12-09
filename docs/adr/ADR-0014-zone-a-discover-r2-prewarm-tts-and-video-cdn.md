# ADR-0014: Zone A Discover R2 Shared Caching, Async Full-Article TTS Pre-Warming & Official Video CDN Pass-Through

- **Status**: Accepted
- **Date**: 2026-12-08
- **Related Issue**: `#14`
- **Owners**: Edge Workers & Media Pipeline (`infra/workers/extract.ts`, `infra/workers/discover-prewarm.ts`, `infra/workers/index.ts`)

## Context

Previously, R2 shared caching for summaries, translations, TTS audio, and topic classification operated purely lazily (first reader incurred cold latency), and `/v1/extract` had no R2 cache. For Zone A public Discover catalog items, cold starts on opening an article, expanding Summary, or starting narration degraded first-read responsiveness.

## Decision

1. **Zone A Shared R2 Extraction Cache (`cache/extract/v1/<sha256(url)>.json`, 24h TTL)**:
   - `/v1/extract` serves fresh Zone A hits from R2 (`X-ReaderPod-Cache: HIT`, ~100–300ms) and skips caching paywall previews or empty results.
2. **Cloudflare Queue Async Full-Article Pre-Warming (`infra/workers/discover-prewarm.ts`)**:
   - Every 30-minute Discover refresh cron enqueues up to 30 un-warmed top Discover articles onto `IMPORT_QUEUE` (`kind: "discover_prewarm"`), guarded by a 24h R2 completion marker (`cache/prewarm/v1/<url_hash>.json`).
   - Each queued article pre-warms:
     - **Extraction + Video Metadata** (`cache/extract/v1/`)
     - **Bilingual Structured Summaries** (`en` and `zh-Hans` → `cache/summaries/v1/`)
     - **Full-Article TTS Narration** (`Aria` / `fish_audio` / `933563129e564b19a115bedd57b7406a` across all spoken blocks → `cache/tts/v1/`, prioritized through 3-tier free chain: R2 HIT → Vercel AI Gateway `fish-audio/s3-pro` promo → Fish `s3-pro-free` 6s timeout → Neural `edge_tts`).
   - **Full-Article Translation Pre-Warming is Disabled by Default** (`includeTranslation` defaults to `false`) to avoid spending Vertex Gemini translation tokens on unread articles; on-demand viewport translation continues to populate shared R2 cache (`cache/translations/v1/`).
3. **Copyright-Compliant Official Video CDN Pass-Through**:
   - Cache video metadata (`embed_url`, `poster`, `duration_seconds`, `provider`) in R2 for instant hero banner rendering.
   - NEVER mirror or re-host third-party publisher `.mp4`/`.m3u8` video streams (Aeon/Vimeo/YouTube) in R2 (violates copyright, ToS, and App Store Guideline 5.2.3). Playback streams directly from official CDNs via native `<iframe>` (`WKWebView` with publisher origin `baseURL`).

## Consequences

- Discover articles open, summarize, and narrate near-instantly from zero-egress Cloudflare R2 while keeping AI token spend strictly controlled and App Store compliance intact.
- Verified via `infra/workers/__tests__/discover-prewarm.test.mjs` and L1 extraction gate.

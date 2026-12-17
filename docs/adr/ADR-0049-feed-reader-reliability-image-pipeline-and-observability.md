# ADR-0049: Feed & Reader Reliability, Unified Async ImageIO Media Pipeline, and Production Observability

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#49`
- **Additional Linked Issues**: `#30`, `#38`, `#34`, `#12`, `#48`

## 1. Context & Verified Live Reproduction (`sspai.com`)

On 2026-12-09, live device testing on `sspai.com` (少数派) exposed three coupled reliability defects across Feed Refresh, Reader Body Completeness, and Inline Media Loading:

1. **Inline Images Showing `"Image unavailable offline"` While Online**:
   - Probing live `https://sspai.com/post/120244` (`"大公司怎么用 Mac？聊聊我们在 Apple at Work 看到的新玩法"`) via `POST https://api.getreaderpod.app/v1/extract` returns `HTTP 200` (`dom_defuddle`, 32 blocks, 1,158 words, 6 inline `cdnfile.sspai.com` image blocks + `rssfile.sspai.com` WebP hero).
   - Direct probes against `https://cdnfile.sspai.com/2026/12/09/53f8487a2a22a4cc2900e4c31fb63b76.jpg` return **`HTTP/2 403`** (`Content-Type: text/html`, `ERROR: ACCESS DENIED`) without a `Referer`, and **`HTTP/2 200`** (`Content-Type: image/jpeg`, 2.39 MB raw / 109 KB `?imageView2`) when sent with the article's legitimate origin `Referer: https://sspai.com/`.
   - `FixedAspectImage.swift` previously hardcoded `Referer` only for `qpic.cn`, failed to pass article canonical origin `Referer` from `ArticleReaderView`/`ReaderContentBlockView`, and unconditionally displayed `"Image unavailable offline"` on `NaturalFitRemoteImage` failure.
2. **Contradictory Feed Refresh Error & Duplicate Network Fetches**:
   - `GET https://sspai.com/feed` returns `HTTP 200` (`application/xml; charset=UTF-8`, 10 entries, 7 distinct authors, no `ETag`/`Last-Modified`; `HEAD` returns `HTTP 405`).
   - `FeedDetailView` prioritized stale `activeSubscriptionError` over a successful live preview (`unifiedFeedError = activeSubscriptionError ?? previewErrorMessage`), fired sequential duplicate `refreshRSSFeed` + `loadLiveFeedPreview` fetches, and bypassed the merged Edge `feedsmith_v1` canonical parser (`infra/workers/feed-parser.ts`).
3. **Summary Shown as Full Article + Abrupt Mid-Read Replacement**:
   - `sspai.com/feed` provides only truncated `<description>` snippets ending with `...<a href="...">查看全文</a>` and zero `<content:encoded>`.
   - `RSSFeedEntry.contentBlocks`, `ReaderPodAppStore`, and `ReaderPodAppStore+Features` previously marked non-empty RSS blocks `accessState = .publicFull` and `importStatus = "ready"` without `body_completeness`; `ArticleReaderView` rendered the 1-paragraph summary immediately (even marking `progressRatio = 1.0` when `displayBlocks.count <= 4`), then silently swapped in 32 extracted blocks seconds later; `needsMediaHeal` also unconditionally re-fetched full articles when inline images were missing.

## 2. Decision

### 2.1 Edge-First Canonical Feed Fetch (`POST /v1/feeds/fetch`) & `X-Request-Id` Correlation
- Expose free-only Cloudflare Edge `POST /v1/feeds/fetch` (`infra/workers/feed-fetch.ts`) backed directly by Issue `#38` SSOT `parseCanonicalFeed` (`feedsmith_v1` — zero duplicate parser, zero Firecrawl/LLM calls).
- Enforce SSRF checks, conditional `If-None-Match`/`If-Modified-Since` (`not_modified` on HTTP 304), safe `<link rel="alternate">` / feed-link HTML discovery, and distinct error categories (`http_401`, `http_403`, `http_404`, `http_429` with `Retry-After`, `http_5xx`, `timeout`, `parse_failed`, `no_feed_found`, `unsafe_url`).
- Harden `classifyBodyCompleteness` in BOTH `infra/workers/feed-parser.ts` and `backend/apps/ingestion/service.py` to detect truncation markers (`...`, `…`, `查看全文`, `阅读全文`, `read more`, `continue reading`) so truncated `content:encoded` or summary-only RSS items NEVER classify as `full`.
- Propagate privacy-safe `X-Request-Id` (`^[A-Za-z0-9_-]{8,64}$`, rejecting URLs/JWTs/PII) on all Edge Worker responses and Django Container forwards.

### 2.2 Explicit `body_completeness` + `content_version` Contract & Atomic Reader Publication
- Separate `access_state` (entitlement), `import_status` (fetch lifecycle), `body_completeness` (`full` | `summary_only` | `partial` | `empty` | `unknown`), and `content_version` end-to-end across Edge → Django → `ReaderPodCore` → `ReaderPodAppStore` → `ArticleReaderView`.
- Reader open contract:
  1. Verified authorized full cache or verified full feed (`bodyCompleteness == .full`) → immediate render (lazy `LazyVStack`, zero refetch).
  2. `summary_only` / `empty` / `unknown` → stable title + loading skeleton (`Loading article…`), single-flight foreground full extraction → quality gate → atomic publication. NEVER overwrite an existing `.full` cache with a shorter extraction result, NEVER enable completion/auto-archive/full-reading-time until `.full`, and NEVER trigger full-article refetch because an inline image failed.

### 2.3 Image Pipeline Evaluation: Unified Native `ImageIO` + `RemoteImageCache` vs. `kean/Nuke`
Per Issues `#30` and `#49` ("evaluate Nuke vs. existing unified image pipeline without building a second pipeline"):

| Criterion | Unified Native `ImageIO` + `RemoteImageCache` (Selected) | `kean/Nuke` (Third-Party SPM) |
|---|---|---|
| **Supply Chain & License** | First-party Apple `ImageIO`, `CryptoKit`, `URLSession`, `NSCache` (zero external dependency or PrivacyInfo delta) | MIT license; introduces external SPM dependency and maintenance surface |
| **Main-Thread Sync Safety** | Strictly memory-only (`NSCache`) in `cachedImage(for:)` / `init` — zero main-thread disk I/O or decode | Memory-only synchronous hit |
| **Off-Main-Thread Downsampling** | `CGImageSourceCreateThumbnailAtIndex` + `kCGImageSourceShouldCacheImmediately` capped to viewport pixel size cuts 2.39 MB sspai JPEG decode memory by > 75% off MainActor | Supported via `ImageProcessors.Resize` |
| **Signal-Driven Referer & Honest Errors** | Native per-request article-origin `refererURL`, single automatic 403/401 origin-referer retry (zero publisher domain whitelists per D9), MIME check, typed `ReliabilityErrorCategory`, per-image Retry UI, and direct `ReliabilityTelemetryEmitter` recording | Still requires custom `DataLoading` wrapper for article-origin Referer retry & typed error categories |

**Decision**: Retain a **single unified native pipeline** (`RemoteImageCache` + `ImageIO` background downsampling + signal-driven article-origin `Referer` + honest per-category failure/retry UI). Do NOT introduce `Nuke` as a second pipeline.

### 2.4 Unified PostHog Reliability Dashboard & `xctrace` Release Gate (`#30`)
- Reuse PR `#55`'s `ReliabilityTelemetryEmitter` + `LiveServicesManager.track` → `PostHogSDK.shared.capture` (zero second SDK, `sessionReplay = false`, opt-out & logout `reset()` enforced).
- Add `docs/governance/posthog-reliability-dashboard.json` + `scripts/posthog-dashboard-sync.mjs` (idempotent sync & privacy/denominator validator) and `scripts/xctrace-perf-gate.sh` (fail-closed `BLOCKED` without physical hardware, strict XML schema validation, and 6 injected regression proofs).

## 3. Consequences
- Positive: Resolves all three live `sspai.com` failures using signal-driven, fail-closed web primitives (zero hardcoded publisher lists per D9), aligns 100% with PR `#45`/`#43`/`#40`/`#55`, and gives continuous PostHog + Instruments regression protection.
- Trade-offs: Physical-device `xctrace` baseline calibration remains honestly `BLOCKED` on Linux runners until executed on tethered iPhone/iPad Release hardware.

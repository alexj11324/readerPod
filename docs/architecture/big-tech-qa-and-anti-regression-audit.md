# ReaderPod Big-Tech QA, Anti-Regression & UI Craft Engineering Audit

**Date**: 2026-12-08  
**Scope**: Full-stack audit of `ios/` (Swift 6 / SwiftUI / ShareExtension / `ReaderPodCore`), `infra/` (Cloudflare Workers / Workflows / Queues), `backend/` (Django Ninja / PostgreSQL / AI Gateway), `scripts/`, and `.github/workflows/`  
**Benchmark**: Production anti-regression, reliability, and UI craft architectures of **Google** (Testing Blog / SRE), **Apple** (WWDC / XCTest / MetricKit / iOS 26 HIG), **Uber** (Mobile Testing / SubmitQueue / Snapshot / Crash Gates), **X (Twitter)** (Client–Server Contract Testing / Feature Flags / CI Flake Quarantine), **Meta** (Sapienz / Rich-State Simulation / CT-Scan / Land-Blocking Signals), and **Airbnb / Linear / Stripe / Vercel** (Design-System Token Linters & Anti-AI-Slop Gates).

---

## 1. Executive Scorecard (8 Engineering Domains)

| # | Engineering Domain | Score | Current State (Verified in Repo) | Big-Tech Standard | Primary Gap | Priority |
|---|---|---|---|---|---|---|
| **1** | **iOS Runtime Stability, Concurrency & Performance** | **5.5 / 10** | Swift 6 strict concurrency + warnings-as-errors enabled; `MetricKitDiagnosticsMonitor` live & wired to PostHog; `ios-device-smoke.sh` checks `.ips` crash delta; 36-rule static guard catches `UIPasteboard` SIGTRAP. | TSan on every PR; `XCTMetric` / `XCTOSSignpostMetric` launch & scroll-hitch budgets; leak/OOM detection; Crash-Free Session Rate SLO ≥ 99.8% with automated Crash Gates. | No TSan in CI (`swift test` runs without `--sanitize=thread`); 2 `nonisolated(unsafe) static var` race vectors in `SourceFaviconView.swift`; zero `XCTMetric` / signpost perf tests; zero retain-cycle tests. | **P0** |
| **2** | **UI, Visual, Accessibility & Multi-Form-Factor Regression** | **2.5 / 10** | 7 `ReaderPodAcceptanceUITests` exist; 129 `accessibilityLabel`s in SwiftUI; `sim-capture.sh` enables fast in-process screen switching. | Multi-trait snapshot matrix (Light/Dark, Dynamic Type `AX3`, iPhone + iPad, CJK/EN); `XCUIApplication.performAccessibilityAudit()` in CI; deterministic XCUITests using `accessibilityIdentifier` (zero `sleep()`). | **0** snapshot tests; **0** `accessibilityIdentifier`s; **0** `performAccessibilityAudit()` calls; `ReaderPodUITests` never runs in CI, uses `sleep(1..2)`, and has a hardcoded local user path on line 5. | **P0** |
| **3** | **Local Persistence, Caching & Migration Safety** | **5.0 / 10** | GRDB WAL mode + `v2` migration test + offline FTS5 & `OfflineImportSyncEngine` idempotency tests in `ReaderPodCoreTests`; `RemoteImageCache` has memory/disk LRU caps + memory-warning eviction. | Forward + backward/fixture DB migration tests; strict `UserDefaults` size/type discipline (no unbounded caches); TTL + schema-versioned disk caches; Share Extension ↔ App Group crash-recovery tests. | Unbounded `UserDefaults.standard` blobs for translations (`ReaderModels.swift`), author profiles + article lists (`AuthorDirectory.swift`), favicons, and subscriptions/annotations (`ReaderPodAppStore.swift`); no real Share Extension App Group round-trip test. | **P1** |
| **4** | **Content Extraction, Author Enrichment & Media Pipeline** | **7.0 / 10** | Strong L1 Golden HTML corpus (`golden-extraction-corpus.test.mjs`, 5 tests), L2 `quality_signals` + PostHog drop telemetry, L3 `synthetic-canary.sh`, and paywall allowlist policy. | Hermetic Golden corpus gating every PR; scheduled synthetic canaries alerting on live publisher DOM drift; hotlink/User-Agent media verification. | `extraction-regression-gate.sh` is **not wired into `backend-ci.yml`**; `infra/workers/canary.ts` is **not wired into `infra/workers/index.ts`**; no GitHub Actions cron for `synthetic-canary.sh`; corpus covers 3 HTML fixtures (missing Substack/Medium/X/YouTube/PDF/broken-charset edge cases). | **P0** |
| **5** | **AI / LLM Evals, Prompt Regression & Rendering** | **4.0 / 10** | Strong cost/billing fail-closed governance (`provider_governance.py`); `CitationGroundingValidator` unit tests; 2 `FolioMarkdownNormalizerTests` for CJK bold; mocked `test_ai_gateway.py` & `test_co_reader.py`. | Versioned Golden Prompt Eval dataset (JSONL) with deterministic + LLM-as-a-Judge CI gates for grounding, non-refusal, summary/translation quality, latency & token budgets; structured-output chaos tests. | **0** offline Golden Prompt Evals; live Edge AI handlers in `infra/workers/index.ts` (Co-Reader, Translation, Entity Resolver) have **0** automated tests; prompts are inline strings rather than versioned templates; no CJK/Markdown fuzzing matrix. | **P1** |
| **6** | **Client–Server API Contracts & Failure Resilience** | **3.5 / 10** | `ReaderPodAPIClient` supports `HTTPTransport` DI, Clerk Bearer JWT, and `Idempotency-Key`; Django Ninja exposes OpenAPI `0.7.0`. | Consumer-driven / OpenAPI schema diff gating backend & Edge PRs so shipped iOS binaries never break; unified HTTP client with timeouts, jittered retries, circuit breaker, and 429 rate-limit tests. | **Split-brain API surface**: 10+ `/v1/*` endpoints live in `infra/workers/index.ts` outside Django OpenAPI; **0** Swift-DTO-vs-Backend/Edge contract tests; **15+ direct `URLSession.shared.data(for:)` calls** bypass `ReaderPodAPIClient`; **0** rate limiting / 429 protection on Edge AI/extract endpoints. | **P0** |
| **7** | **Release Engineering, Feature Flags, CI/CD & Post-Incident Guard Loop** | **4.5 / 10** | 3 GitHub Actions workflows (`ios-ci.yml`, `backend-ci.yml`, `sdd-governance-check.yml`); 36-rule post-incident `ios-architecture-guard.sh`; 151 backend `pytest` + 19 `ReaderPodCore` tests. | Hermetic PR gates matching prod DB (Postgres); Merge Queue / flake quarantine; remote feature flags & kill-switches; environment-separated `.xcconfig`; TestFlight + Phased Release + Crash Gates; automated postmortem → permanent guard loop. | **0** feature flags or kill-switches (PostHog installed but unused for flags); `backend-ci.yml` tests against SQLite instead of Postgres; `ios/project.yml` hardcodes `pk_test_*` & preview worker URL in `base` settings; `ReaderPodUITests` and `extraction-regression-gate.sh` do not run in CI. | **P0** |
| **8** | **UI Craft, Apple iOS 26 HIG Compliance & Anti-AI-Slop Gates** | **4.5 / 10** | `ios-architecture-guard.sh` already enforces 36 strong rules (no bare `AsyncImage`, 44pt icon buttons, dark-mode contrast, swipe-back integrity, no raw `.glassEffect` outside `LiquidGlassModifiers.swift`). | Canonical Design Tokens + static token/anti-slop linters banning raw hex/arbitrary fonts/content-layer Liquid Glass/redundant AI pills; `Reduce Transparency` fallbacks; `performAccessibilityAudit()`; independent visual critique gate (no self-approval). | **No `DesignTokens.swift`**; **222** raw `Color(red:/#/UIColor(` literals; **188** hardcoded `.font(.system(size:` calls (breaking Dynamic Type); **184** non-4pt `.padding(...)` values; **72** `readerPodGlass*` usages including content-layer cards (`ProPaywallView`, `InboxListView`); `LiquidGlassModifiers.swift` lacks `accessibilityReduceTransparency` fallback; no automated anti-slop linter. | **P0** |

**Overall Weighted Maturity**: **4.6 / 10** — Strong foundational instincts (Swift 6 strict concurrency, MetricKit, 36-rule iOS guard, L1/L2/L3 extraction pipeline, cost governance), but **critical gates are either unwired in CI, bypassed by ad-hoc call sites, or missing entirely** (contract tests, snapshot/a11y audits, TSan, feature flags, AI evals, design tokens).

---

## 2. Detailed Per-Domain Breakdown

### Domain 1 — iOS Runtime Stability, Concurrency & Performance

#### Big-Tech Production Standard
* **Apple (WWDC / Xcode / MetricKit)**: Compile-time data-race elimination via Swift 6 (`SWIFT_STRICT_CONCURRENCY = complete`), paired with runtime **Thread Sanitizer (TSan)** in CI to catch `@unchecked Sendable`, `nonisolated(unsafe)`, and Obj-C/UIKit bridging traps. Production health is monitored out-of-process via `MetricKit` (`MXCrashDiagnostic`, `MXHangDiagnostic`, `MXCPUExceptionDiagnostic`, `MXDiskWriteExceptionDiagnostic`) and pre-merge regressions are caught via `XCTMetric` (`XCTClockMetric`, `XCTMemoryMetric`, `XCTOSSignpostMetric`) on launch and scroll deceleration.
* **Uber & Meta (Crash Gates / CT-Scan)**: Mobile releases are gated by automated **Crash Gates** (blocking promotion if Crash-Free Session Rate drops below 99.8% or OOM/hang rates spike) and diff-level performance telemetry (**CT-Scan**) catching CPU/memory/frame-hitch regressions before merge.

#### Observed State in ReaderPod
* **Strengths**:
  * `ios/project.yml:11-13` enforces `SWIFT_VERSION: "6.0"`, `SWIFT_STRICT_CONCURRENCY: complete`, and `SWIFT_TREAT_WARNINGS_AS_ERRORS: YES`.
  * `ios/Apps/ReaderPodApp/Services/MetricKitDiagnosticsMonitor.swift` is implemented and registered in `ReaderPodApp.swift:24`, forwarding `MXDiagnosticPayload` (crashes, hangs, CPU/disk exceptions) and `MXMetricPayload` (launch time, scroll hitch ratio, peak/suspended memory) to PostHog.
  * `scripts/ios-architecture-guard.sh` Rule 36 statically blocks `UIPasteboard.detectPatterns/detectValues` inside `@MainActor`/SwiftUI `View` contexts (preventing Swift 6 `_dispatch_assert_queue_fail` SIGTRAP).
  * `scripts/ios-device-smoke.sh` verifies physical-device build, install, 6s launch soak, and `0` new `ReaderPod-*.ips` crash logs.
* **Verified Gaps**:
  1. **Zero Thread Sanitizer in CI**: `.github/workflows/ios-ci.yml:32` runs `swift test` without `--sanitize=thread`, and `ios-app-build` only compiles (`xcodebuild ... build`) without running tests under TSan or Main Thread Checker.
  2. **Unchecked Concurrency Escape Hatches**:
     * `ios/Apps/ReaderPodApp/SharedUI/SourceFaviconView.swift:12,65` declares two `private nonisolated(unsafe) static var cachedDictionary: [String: String]?` dictionaries — a direct runtime data-race hazard invisible to Swift 6's compiler.
     * `RemoteImageCache` (`FixedAspectImage.swift:10`) and `MetricKitDiagnosticsMonitor` (`MetricKitDiagnosticsMonitor.swift:12`) use `@unchecked Sendable` with manual `NSLock`, untested under concurrent TSan stress.
  3. **Zero Performance / Hitch / Memory Regression Tests**: Zero occurrences of `XCTMetric`, `XCTOSSignpostMetric`, `os_signpost`, or `OSSignposter` across `ios/`.
  4. **No Retain-Cycle / Leak Guards**: Zero unit tests asserting `weak` deallocation of heavy controllers (`AudioPlayerController`, `ReaderPodAppStore`, `ShareViewController`).

#### Concrete Failure Modes That Can Slip Through Today
* Concurrent reads/writes to `SourceFaviconView.cachedDictionary` during fast Queue/Discover scrolling causing `EXC_BAD_ACCESS` memory corruption on physical devices.
* A SwiftUI or TextKit2 change introducing 40ms/frame scroll hitches or a 2x cold-launch regression going unnoticed until post-release MetricKit reports arrive 24h later.
* A retain cycle in `AudioPlayerController` (e.g., `AVAudioSession` notification observer or `AVPlayer` time observer) leaking 100+ MB across listening sessions and triggering Jetsam OOM kills.

---

### Domain 2 — UI, Visual, Accessibility & Multi-Form-Factor Regression

#### Big-Tech Production Standard
* **Uber & Airbnb (Snapshot Testing Matrices)**: Pixel-accurate component & screen snapshots (`swift-snapshot-testing`) across a deterministic trait matrix: `Light` + `Dark`, Dynamic Type `Default` + `AX3`, `iPhone 16 Pro` + `iPad Pro 13"`, and `en` + `zh-Hans` (CJK truncation & line-height).
* **Apple (`performAccessibilityAudit()`)**: Automated HIG accessibility sweeps in XCUITest catching contrast failures, sub-44pt hit targets, missing labels, and clipped text under Dynamic Type.
* **Google & X (Deterministic UI Tests)**: Zero hardcoded `sleep()` calls; stable `accessibilityIdentifier`s decoupled from localized copy; hermetic mocked network fixtures; flake quarantine in CI.

#### Observed State in ReaderPod
* **Strengths**:
  * `ios/UITests/ReaderPodAcceptanceUITests.swift` defines 7 critical-path acceptance tests (Save Link, Queue Import, Inbox Gmail Honest Alert, Discover Love/Save, Search, Reader Bilingual/Audio/Co-Reader, Profile/Paywall).
  * `scripts/sim-capture.sh` avoids kill-and-restart loops via Darwin notifications (`app.readerpod.debug.navigate`).
  * 129 `accessibilityLabel` annotations exist across `ios/Apps/ReaderPodApp/`.
* **Verified Gaps**:
  1. **`ReaderPodUITests` Never Runs in CI**: `.github/workflows/ios-ci.yml` only builds `ReaderPodApp`; it never executes `xcodebuild test -scheme ReaderPodApp`.
  2. **Zero Snapshot Tests**: Neither `Package.swift` nor `project.yml` includes `swift-snapshot-testing` (or any visual diff harness).
  3. **Zero `accessibilityIdentifier`s**: Grep across `ios/Apps/ReaderPodApp/` returns **0** `accessibilityIdentifier` usages. `ReaderPodAcceptanceUITests.swift` relies on brittle localized text predicates (`label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'`).
  4. **Zero `performAccessibilityAudit()` Calls**: Never invoked in `ReaderPodAcceptanceUITests.swift`.
  5. **Flaky `sleep()` & Hardcoded Local Path in UI Tests**: `ReaderPodAcceptanceUITests.swift` has 14 `sleep(1)`/`sleep(2)` calls and a hardcoded local user directory on line 5 (which violates `sdd-governance-check.yml`'s local-path check on `main` PRs!).
  6. **Zero iPad Split-View / Landscape / Dynamic Type `AX3` Automated Verification**: `iPadRootSplitView.swift` has no automated UI or snapshot coverage.

#### Concrete Failure Modes That Can Slip Through Today
* Localized Chinese (`zh-Hans`) or `AX3` Dynamic Type clipping buttons, overlapping reader toolbars, or breaking `iPadRootSplitView` layouts with zero CI failure.
* Dark Mode contrast regressions on newly added views that don't trigger `ios-architecture-guard.sh`'s specific regexes.
* `ReaderPodAcceptanceUITests.swift` failing `sdd-governance-check.yml` when merged to `main` due to the hardcoded local path on line 5.

---

### Domain 3 — Local Persistence, Caching & Migration Safety

#### Big-Tech Production Standard
* **Apple / Uber / Meta**: Every SQLite/GRDB schema version is frozen as a real `.sqlite` fixture file; CI runs forward migration tests (`v1 → v2 → vN`) on populated fixtures to guarantee zero data loss. `UserDefaults` is strictly limited to tiny scalar preferences (< 64 KB total), never unbounded caches or user data blobs. Disk caches enforce explicit `schemaVersion`, TTL, LRU byte caps, and clean invalidation on schema bump. App Group cross-process writes (Share Extension ↔ Main App) are tested for WAL lock contention, crash durability, and idempotency.

#### Observed State in ReaderPod
* **Strengths**:
  * `ReaderPodCoreTests.swift` tests WAL mode, App Group container factory, offline FTS5 search, and `OfflineImportSyncEngine` synchronous enqueue (< 1s) + idempotent retry flush.
  * `Specs002To007CoreTests.swift:483` tests GRDB `v1 → v2_highlights_translations_sync` migration.
  * `RemoteImageCache` (`FixedAspectImage.swift:18-22`) enforces bounded memory (150 items / 80 MB) + disk (250 MB → prune to 200 MB) LRU caps and `didReceiveMemoryWarningNotification` eviction.
* **Verified Gaps**:
  1. **Unbounded `UserDefaults.standard` Caches & Data Blobs**:
     * `ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift:804,1041`: persists **all** article translations as a single `UserDefaults.standard` dictionary (`[String: String]`) with no size cap, TTL, or eviction. Since iOS loads the entire `UserDefaults` plist into RAM at launch, heavy bilingual reading will bloat launch time and trigger memory/disk-write exceptions.
     * `ios/Apps/ReaderPodApp/Services/AuthorDirectory.swift:546,565`: persists full `AuthorEntityProfile` objects (including nested `[AuthorResolvedArticle]` arrays) in `UserDefaults.standard` (`readerpod.authorDirectory.cache.v2`) with no TTL or LRU cap.
     * `ios/Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift:1798,1813,1834`: persists `subscriptions`, `annotations`, and `languagePreferences` as JSON `Data` blobs in `UserDefaults.standard` instead of GRDB.
     * `ios/Apps/ReaderPodApp/SharedUI/SourceFaviconView.swift:22,39,75,92`: persists unbounded favicon dictionaries in `UserDefaults.standard`.
  2. **No Frozen-Fixture DB Migration Matrix**: Only `v1 → v2` is tested in-memory; no committed binary `.sqlite` fixtures for multi-hop upgrades or corruption/recovery fallback.
  3. **No Share Extension Process-Boundary Test**: `ShareViewController.swift` (1,236 lines) writes to `group.app.readerpod.shared`, but there is no automated test verifying concurrent App Group WAL writes while the main app is open, or verifying `ShareExtension` builds and runs cleanly under the strict 120 MB iOS Share Extension memory ceiling.

#### Concrete Failure Modes That Can Slip Through Today
* Power users translating 100+ long-form articles hit multi-megabyte `UserDefaults` plist writes on every translation, triggering `MXDiskWriteExceptionDiagnostic` and slow cold starts.
* Stale `AuthorDirectory` entries cached forever in `UserDefaults` serving dead avatar URLs or outdated RSS feeds without TTL expiry.
* A `ShareExtension` memory spike (loading heavy SwiftUI/Assets) causing silent iOS extension termination before `pendingWriteTask` flushes to the App Group DB.

---

### Domain 4 — Content Extraction, Author Enrichment & Media Pipeline

#### Big-Tech Production Standard
* **Google (Hermetic Testing + Synthetic Canaries)**: Offline deterministic golden HTML corpora gating every PR (< 5s), paired with runtime quality-contract assertions (`quality_signals`) and scheduled live synthetic canaries probing top publishers every 15–60 min with alerting on DOM drift, hotlink 403s, or paywall policy regressions.

#### Observed State in ReaderPod
* **Strengths (Highest-Maturity Domain)**:
  * `infra/workers/__tests__/golden-extraction-corpus.test.mjs` + `scripts/extraction-regression-gate.sh` test NYT `<picture><source srcset>` + cover dedup, Exa/Firecrawl markdown fallback, WeChat `data-src` + noise stripping + CJK span-split anti-tearing, personal blog essays, WSJ paywall allowlist fast-handoff, and L2 `quality_signals` + PostHog `extraction_image_drop` telemetry.
  * `scripts/synthetic-canary.sh` probes 4 live targets (Paul Graham, Oliver Burkeman author portrait HEAD 200, WSJ allowlist handoff < 3s, The Guardian illustrated article + hero image HEAD 200).
  * `infra/workers/canary.ts` implements both an on-demand `POST /v1/ops/canary` handler and a Cloudflare Worker `scheduled()` helper emitting PostHog `synthetic_canary_completed` / `synthetic_canary_failed`.
  * `backend/apps/extraction/tests/` includes `test_blocklist.py`, `test_multisource_fixtures.py`, and `test_security_and_locators.py`.
* **Verified Gaps**:
  1. **L1 Gate Is NOT Wired Into CI**: `.github/workflows/backend-ci.yml` runs `tsc --noEmit` and grep checks, but **never executes `scripts/extraction-regression-gate.sh`**! A regression in `infra/workers/extract.ts` can merge to `main` with green CI.
  2. **L3 Canary Is NOT Wired Into Worker or Cron**: `infra/workers/canary.ts` is completely orphaned — `grep canary infra/workers/index.ts` returns **0 matches**! Neither `POST /v1/ops/canary` nor the `scheduled()` hook is called in `index.ts`, and there is no `.github/workflows/synthetic-canary.yml` cron workflow.
  3. **Narrow Golden Corpus**: Only 3 HTML fixtures exist (`nyt-longform.html`, `personal-blog-essay.html`, `wechat-official-account.html`). Missing: Substack, Medium, X/Twitter threads, YouTube/Podcast transcripts, malformed UTF-8/GBK encodings, lazy-loaded `noscript` images, and hostile SSRF/redirect chains.

#### Concrete Failure Modes That Can Slip Through Today
* An edit to `infra/workers/extract.ts` silently breaks WeChat `data-src` or NYT `<picture>` extraction and merges cleanly because `backend-ci.yml` never runs the golden corpus.
* A publisher (e.g., Guardian, Substack, unavatar) changes DOM or blocks `ReaderPod/1.0` User-Agent in production, and nobody notices for days because `canary.ts` is unwired.

---

### Domain 5 — AI / LLM Evals, Prompt Regression & Rendering

#### Big-Tech Production Standard
* **Google & Meta (Offline LLM Eval CI)**: Treat prompts like code — externalized in versioned files, gated by a curated **Golden Prompt Eval Dataset** (JSONL, 30–200 real edge cases) combining deterministic assertions (JSON schema validity, citation locator grounding, zero raw markdown/CJK artifacts, latency/token ceilings) with calibrated LLM-as-a-Judge rubrics (faithfulness, non-refusal, translation naturalness). Every production AI failure is converted into a permanent golden eval item.

#### Observed State in ReaderPod
* **Strengths**:
  * `backend/apps/core/provider_governance.py` enforces 5 billing tiers, automatic promo expiration (`promo_expires_at`), fail-closed paid fallback, shared concurrency pools, and Zone-scoped cache keys.
  * `CitationGroundingValidator` (Swift) and `backend/apps/ai_companion/grounding.py` verify locator grounding and separate `inArticle` vs. `externalKnowledge`.
  * `FolioMarkdownNormalizerTests.swift` locks down CJK quoted bold emphasis (`**"..."**`, `**「...」**`) so raw `**` asterisks never leak.
* **Verified Gaps**:
  1. **Zero Offline Golden Prompt Eval Suite**: All AI tests (`backend/tests/test_ai_gateway.py`, `backend/apps/ai_companion/tests/test_co_reader.py`) mock `urlopen` with canned JSON. There is **no** eval runner measuring real prompt quality, grounding faithfulness, non-refusal rate, CJK translation accuracy, or token/latency budgets against a golden dataset.
  2. **Zero Tests for Live Edge AI Handlers**: The iOS app actively hits Cloudflare Worker AI endpoints in `infra/workers/index.ts` (`handleLiveBlockTranslation`, `handleLiveCoReaderAsk`, `handleEntityResolve`), yet `infra/workers/__tests__/` has **0 tests** for any of them (including JSON-fence stripping, malformed LLM JSON fallback, batch-split translation retries, or prompt injection resilience).
  3. **Inline Unversioned Prompts**: Prompts are hardcoded inline in TypeScript (`infra/workers/index.ts`) and Python (`backend/apps/ai_companion/service.py`), making prompt diffs noisy and A/B eval comparison difficult.
  4. **Minimal Markdown/CJK Rendering Test Coverage**: Only 2 unit tests in `FolioMarkdownNormalizerTests.swift` (missing nested lists, tables, blockquotes, math/currency `$`, broken unclosed fences, mixed RTL/CJK/Emoji).

#### Concrete Failure Modes That Can Slip Through Today
* A Gemini model upgrade (`gemini-3.8-flash` in `wrangler.jsonc:16`) or prompt tweak silently increases refusal rates, breaks JSON structure in `handleLiveBlockTranslation`, or hallucinates ungrounded citations on Edge — with zero CI or nightly eval signal.
* A Markdown edge case (e.g., nested bold inside CJK list items or unclosed backticks) renders raw syntax or crashes `MarkdownUI` in Folio Co-Reader.

---

### Domain 6 — Client–Server API Contracts & Failure Resilience

#### Big-Tech Production Standard
* **X (Twitter) & Uber (Consumer-Driven / OpenAPI Contract Gates)**: Because shipped iOS binaries live in the wild for months, every backend and Edge PR runs an automated **OpenAPI breaking-change diff** + **Client DTO round-trip deserialization test** against real server schemas. All client HTTP traffic flows through a single resilient transport layer with per-endpoint timeouts, exponential backoff + jitter on `5xx`/`429`, circuit breaking, and offline graceful degradation. Edge gateways enforce per-user/IP rate limits (`429 Retry-After`) and fail-closed auth.

#### Observed State in ReaderPod
* **Strengths**:
  * `ReaderPodCore/ReaderPodAPIClient.swift` provides a clean, injectable `HTTPTransport` protocol, Clerk Bearer JWT injection, `Idempotency-Key` headers, and typed `ReaderPodAPIError`.
  * `backend/readerpod/api.py` uses Django Ninja (`NinjaAPI`, OpenAPI `0.7.0`), which supports `manage.py export_openapi_schema`.
* **Verified Gaps**:
  1. **Split-Brain API Surface with Zero Contract Tests**: `infra/workers/index.ts:901-943` handles 10+ `/v1/*` routes directly in TypeScript (including `/v1/extract`, `/v1/authors/resolve`, `/v1/entities/resolve`, `/v1/translations/blocks`, `/v1/co-reader/co-reader/ask`, `/v1/co-reader/co-reader/summary`, `/v1/discovery/search`), completely outside Django Ninja's OpenAPI schema. There is **0** OpenAPI diff check and **0** Swift DTO decoding test against live/exported Edge or Django response fixtures.
  2. **15+ Call Sites Bypass `ReaderPodAPIClient`**: Direct `URLSession.shared.data(for:)` calls are scattered across `CoReaderModels.swift` (3x), `LiveWebArticleExtractor.swift` (14x), `AuthorDirectory.swift`, `AuthorDetailView.swift`, `ReaderModels.swift`, `ReaderPodAppStore.swift`, `TTSVoiceCatalog.swift`, `AudioPlayerController.swift`, and `TranscriptReaderView.swift` — meaning inconsistent timeouts, no unified retry/backoff, no circuit breaker, and no centralized auth/telemetry.
  3. **Zero Edge Rate Limiting or Auth on Expensive AI/Extraction Routes**: `infra/workers/index.ts` has **no rate limiter** (`429`) and **no Clerk JWT enforcement** on `/v1/extract`, `/v1/translations/blocks`, `/v1/co-reader/co-reader/ask`, or `/v1/entities/resolve` — exposing Vertex AI / Exa / Firecrawl / Apify budgets to unbounded abuse or client retry storms.
  4. **Zero Chaos / Failure-Injection Tests**: No tests simulating `429`, `502`, truncated JSON, slow-loris timeouts, or mid-sync airplane mode across client + Edge.

#### Concrete Failure Modes That Can Slip Through Today
* A TypeScript refactor in `infra/workers/extract.ts` or `authors.ts` renames a JSON field (e.g., `hero_image_url` vs. `cover_image_url`) and breaks all shipped iOS builds silently with `DecodingError.keyNotFound`.
* A runaway client loop or external scraper hammers `/v1/translations/blocks` or `/v1/co-reader/co-reader/ask` with zero `429` throttling, burning through AI credits in minutes.

---

### Domain 7 — Release Engineering, Feature Flags, CI/CD & Post-Incident Guard Loop

#### Big-Tech Production Standard
* **Google, Uber (SubmitQueue) & X**:
  * **Hermetic PR Parity**: CI runs against the real production DB engine (PostgreSQL, not SQLite) and executes every fast regression gate automatically on PRs (zero manual-only critical gates).
  * **Feature Flags & Kill-Switches**: Every risky feature (new extractor tier, AI model swap, Liquid Glass surface, billing flow) is wrapped in a remote flag/kill-switch (e.g., PostHog Feature Flags / Cloudflare KV) so production incidents are mitigated in < 60s without an App Store hotfix.
  * **Environment Isolation**: Strict `Debug` / `Staging` / `Release` `.xcconfig` separation (impossible to ship `pk_test_` or `preview.workers.dev` to TestFlight/App Store).
  * **Progressive Rollout**: Internal TestFlight dogfooding → External Beta → App Store 7-day Phased Release gated by MetricKit/PostHog Crash Gates.
  * **Postmortem → Permanent Guard Loop**: Every production bug produces (a) a regression test or static lint rule and (b) a tracked postmortem link so the exact bug class can never recur.

#### Observed State in ReaderPod
* **Strengths**:
  * Three active GitHub Actions workflows (`ios-ci.yml`, `backend-ci.yml`, `sdd-governance-check.yml`) with 151 backend `pytest` tests, 19 `ReaderPodCore` tests, `swiftlint lint --strict`, and 36-rule `ios-architecture-guard.sh` (which already demonstrates an early post-incident → static-rule loop, e.g., Rules 31–36!).
* **Verified Gaps**:
  1. **Zero Feature Flags / Remote Kill-Switches**: `PostHog` SDK is initialized in `LiveServicesManager.swift:95`, yet `isFeatureEnabled` / `getFeatureFlag` appears **0 times** across iOS, Backend, and Edge. There is no way to remotely disable a broken AI provider, extractor fallback, or UI feature on shipped iOS builds.
  2. **Dev/Preview Credentials Hardcoded in `ios/project.yml` `base` Settings**: Lines 60–64 and 95–99 hardcode `CLERK_PUBLISHABLE_KEY: "pk_test_..."` and `API_BASE_URL: "https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1"` directly in `base` (shared by Debug AND Release builds!). No `Debug.xcconfig` / `Release.xcconfig` separation or CI guard preventing `pk_test_` / `preview.workers.dev` in Release archives.
  3. **SQLite-in-CI vs. PostgreSQL-in-Prod**: `.github/workflows/backend-ci.yml:75` sets `DATABASE_URL: sqlite:///ci_test.sqlite3`, hiding PostgreSQL-specific migration locks, `JSONField`/`ArrayField`/index behaviors, and transaction isolation differences.
  4. **Critical Local Scripts Not Wired Into CI**: `scripts/extraction-regression-gate.sh`, `ReaderPodUITests`, and `scripts/synthetic-canary.sh` exist locally but are absent from `.github/workflows/`.
  5. **No Automated TestFlight / Phased Release / dSYM Upload Pipeline**: No Xcode Cloud or Fastlane/App Store Connect CI workflow for signed builds, dSYM symbolication upload, or Release-mode sanity checks.

#### Concrete Failure Modes That Can Slip Through Today
* Shipping an App Store / TestFlight Release archive accidentally pointed at `pk_test_*` Clerk dev instance and `orvilo-preview.workers.dev`.
* A Django migration that passes on SQLite in CI fails on PlanetScale PostgreSQL during container rollout.
* A sudden Vertex AI or extractor regression affects 100% of users with no kill-switch to fall back cleanly while waiting 24–48h for App Store review.

---

### Domain 8 — UI Craft, Apple iOS 26 HIG Compliance & Anti-AI-Slop Engineering Gates

#### Big-Tech Production Standard (Apple, Airbnb, Linear, Stripe, Uber, Vercel)
Top design-led teams do **not** rely on developer memory or "vibes" to keep UI crisp and prevent **AI Slop** (redundant Copy/Retry/passage pills, clunky gray `"Translating... Original"` status banners, Liquid Glass slapped onto content layers, generic cards-in-cards, non-semantic colors/fonts, broken 8pt rhythm, clipped text):
1. **Single-Source Design Tokens + Static Anti-Slop Linters (`structure > lint > rule`)**:
   * All colors, typography styles, spacing (4pt/8pt grid), and corner radii come from a canonical `DesignTokens` module.
   * SwiftLint / SwiftSyntax / CI guards **fail the build** on raw `Color(red:/#)` literals, hardcoded `.font(.system(size:))` (which breaks Dynamic Type), odd padding values, or bespoke clones of shared primitives.
2. **Apple iOS 26 Liquid Glass HIG Enforcement**:
   * **Strict Layer Segregation**: Liquid Glass (`.glassEffect()`) is **strictly reserved for floating navigation & control chrome** — NEVER applied to content-layer cards, list rows, or document bodies.
   * **Accessibility Fallbacks**: Every custom glass modifier must honor `@Environment(\.accessibilityReduceTransparency)` and `@Environment(\.colorSchemeContrast)` (WCAG AA ≥ 4.5:1 / 3:1).
3. **Preview & Multi-Trait Snapshot Matrix**:
   * Automated pixel diffs across `Light / Dark`, `Default / AX3 Dynamic Type`, `Reduce Transparency ON / OFF`, `iPhone / iPad`, and `EN / zh-Hans`.
4. **Apple Native `XCUIApplication.performAccessibilityAudit()`**:
   * Automated HIG gate in XCUITest catching low contrast, `< 44pt` hit regions, clipped/truncated text, and missing element descriptions on every key screen.
5. **Isolated Visual Critique / Design-Review Gate (Anti Self-Approval)**:
   * Live Simulator screenshots compared side-by-side against Figma (`JS5EViwJvH8J0uUVNWff23`) / Mobbin references and scored on a **Cognitive Load (Cowan ≤ 4) + Anti-AI-Slop Rubric** by an **independent reviewer** (never self-approved by the author).

#### Observed State in ReaderPod
* **Strengths**:
  * `scripts/ios-architecture-guard.sh` is an unusually strong starting point (36 rules) — already banning bare `AsyncImage`, raw `.glassEffect(` outside `LiquidGlassModifiers.swift`, sub-44pt icon buttons, `.buttonStyle(.borderedProminent)` white-on-white dark-mode bugs, low-contrast foregrounds on prominent glass, hidden `NavigationLink` white-flash bugs, and broken swipe-back gestures.
  * `LiquidGlassModifiers.swift` centralizes `.readerPodGlassCapsule`, `.readerPodGlassCircle`, `.readerPodGlassRoundedRect`, and `.readerPodSoftScrollEdges()`.
* **Verified Gaps (Hard Numbers from `ios/Apps/ReaderPodApp/`)**:
  1. **Zero Canonical `DesignTokens.swift`**: No unified semantic token file for colors, spacing, radii, or typography exists in `ios/Apps/ReaderPodApp/DesignSystem/`.
  2. **Massive Raw Styling Proliferation**:
     * **222** raw `Color(red:/#/UIColor(` initializers across `ReaderPodApp` (drift risk across Light/Dark/Sepia themes).
     * **188** hardcoded `.font(.system(size:` calls (most do not scale with Dynamic Type, causing HIG failure for accessibility users).
     * **184** non-4pt `.padding(...)` literals (e.g., `3, 5, 6, 7, 9, 10, 11, 13, 14, 15...`), breaking 4pt/8pt spatial rhythm.
  3. **Liquid Glass Leaking Into Content Layer**: **72** calls to `readerPodGlass*` across `ReaderPodApp`, including `.readerPodGlassRoundedRect(cornerRadius: 24/20)` on content cards inside `ProPaywallView.swift:323,408` and `.readerPodGlassCapsule` on inline content rows/pills in `InboxListView.swift`, `LibrarySearchView.swift`, and `ReaderContentBlockView.swift:137` — violating Apple's iOS 26 HIG rule ("Do not use Liquid Glass in the content layer").
  4. **Missing `accessibilityReduceTransparency` Fallback**: `LiquidGlassModifiers.swift` never checks `@Environment(\.accessibilityReduceTransparency)` for its `< iOS 26` material fallbacks or custom prominent/tab pills.
  5. **No Automated Anti-AI-Slop Guard**: Nothing statically blocks redundant inline `Copy`/`Retry` pill clusters next to native text selection menus, clunky inline status banners (`"Translating..."` chrome bars), or nested cards-in-cards.
  6. **No Automated `performAccessibilityAudit()` or Independent Critique Gate in CI**.

#### Concrete Failure Modes That Can Slip Through Today
* An AI-generated SwiftUI view adds a shiny `.readerPodGlassRoundedRect()` card inside a scrolling `List`, uses hardcoded `.font(.system(size: 13))` + `Color(red: 0.15, ...)` + `.padding(10)` + redundant `Copy` / `Retry` pills, passes `ios-architecture-guard.sh` and `swiftlint`, and degrades ReaderPod's native Apple editorial feel into generic AI slop.
* Users with `Reduce Transparency` or `AX3` Dynamic Type enabled encounter unreadable translucent pills or truncated controls with zero automated detection.

---

## 3. Prioritized 1:1 Implementation Blueprint

Designed for a **high-velocity native iOS + Cloudflare + Django team** — zero enterprise bloat, maximum bug-catching leverage per engineering hour.

### Phase 1 — P0 Immediate (Week 1–2: Close High-Risk CI & Security Blind Spots)

| # | Domain | Concrete Deliverable | Exact File / Target | Verification |
|---|---|---|---|---|
| **P0-1** | D4, D7 | Wire L1 Golden Extraction Gate into `backend-ci.yml` | `.github/workflows/backend-ci.yml` (add step `bash scripts/extraction-regression-gate.sh` in `worker-guard`) | Intentionally break a regex in `extract.ts` → PR fails in < 5s. |
| **P0-2** | D4, D7 | Wire `canary.ts` into Worker + GitHub Actions 30m Cron | `infra/workers/index.ts` (mount `POST /v1/ops/canary` behind ops token + call canary in `scheduled()`); add `.github/workflows/synthetic-canary.yml` (`cron: "*/30 * * * *"`) | Run `scripts/synthetic-canary.sh` and verify PostHog `synthetic_canary_completed` event. |
| **P0-3** | D1 | Eliminate `nonisolated(unsafe)` races + Enable TSan in CI | Refactor `SourceFaviconView.swift` caches to an `actor` or `OSAllocatedUnfairLock`; update `.github/workflows/ios-ci.yml` to run `swift test --sanitize=thread` | Zero TSan warnings across `ReaderPodCoreTests`. |
| **P0-4** | D2, D8 | Fix `ReaderPodAcceptanceUITests` & Run in CI with `performAccessibilityAudit()` | Remove hardcoded local path on `ReaderPodAcceptanceUITests.swift:5` (use `NSTemporaryDirectory()` / `XCTAttachment`), replace `sleep()` with `waitForExistence`, add `try app.performAccessibilityAudit()` per screen, add `xcodebuild test` job to `ios-ci.yml` | Green `ReaderPodUITests` + zero a11y audit violations on iPhone 16 Pro Simulator in CI. |
| **P0-5** | D6, D7 | Add Edge Rate Limiting + Release-Config Guard | Add Cloudflare Worker rate-limit / Clerk JWT verification middleware in `infra/workers/index.ts` for `/v1/extract`, `/v1/translations/*`, `/v1/co-reader/*`; split `ios/Config/{Debug,Staging,Release}.xcconfig` and add CI rule blocking `pk_test_` or `preview.workers.dev` in `Release` | `curl` burst returns `429 Retry-After`; Release archive check fails if dev keys present. |
| **P0-6** | D6 | Export OpenAPI & Add Client–Server Contract Test Gate | Add `scripts/contract-check.sh` exporting Django Ninja OpenAPI (`manage.py export_openapi_schema`) + Worker Zod/JSON schemas for `/v1/extract`, `/v1/authors/resolve`, `/v1/translations/blocks`, `/v1/co-reader/*`, and decoding golden JSON payloads in `ReaderPodCoreTests` | Breaking a field name in Python or TS fails CI immediately. |
| **P0-7** | D7 | Switch `backend-ci.yml` from SQLite to PostgreSQL 16 Service | Add `services: postgres:16` in `.github/workflows/backend-ci.yml` and run `manage.py migrate --check` + `pytest -q` | All 151 tests + migrations pass against real Postgres. |
| **P0-8** | D8 | Add `DesignTokens.swift` + Anti-Slop & HIG Guard Rules (Rules 37–42) | Create `ios/Apps/ReaderPodApp/DesignSystem/DesignTokens.swift`; add `accessibilityReduceTransparency` fallback to `LiquidGlassModifiers.swift`; extend `scripts/ios-architecture-guard.sh` with baseline-ratcheted rules: (R37) no new raw `Color(red:/#)` outside `DesignTokens`, (R38) no new hardcoded `.font(.system(size:))` without `@ScaledMetric`, (R39) no `readerPodGlassRoundedRect` inside `List`/`LazyVStack` content rows, (R40) no `accessibilityIdentifier`-less primary CTAs, (R41) no `nonisolated(unsafe)` in `ReaderPodApp`, (R42) no hardcoded local paths in `ios/UITests` | `bash scripts/ios-architecture-guard.sh` enforces ratchets with 0 new violations. |

### Phase 2 — P1 Pre-TestFlight (Week 3–4: Catch Visual, AI, Cache & Network Regressions)

| # | Domain | Concrete Deliverable | Exact File / Target | Verification |
|---|---|---|---|---|
| **P1-1** | D2, D8 | Add `swift-snapshot-testing` Multi-Trait Matrix | Add `ReaderPodSnapshotTests` target in `ios/project.yml` testing 8 core screens (`Queue`, `Inbox`, `Discover`, `Reader EN`, `Reader Bilingual CJK`, `Folio Co-Reader`, `Audio Player`, `Paywall`) × `{Light, Dark}` × `{iPhone, iPad}` × `{Default, AX3}` | Deterministic pixel diffs committed in repo; PRs fail on unintended visual drift. |
| **P1-2** | D3 | Migrate Unbounded `UserDefaults` Caches to GRDB / Bounded Disk Cache | Move `ReaderModels` translations, `AuthorDirectory` profiles (with 24h TTL), and `ReaderPodAppStore` subscriptions/annotations out of `UserDefaults.standard` into GRDB tables; add `v1 → v2 → v3` binary `.sqlite` fixture migration tests + App Group WAL stress test | `UserDefaults` plist size stays < 32 KB even after 200 translated articles. |
| **P1-3** | D5 | Build Offline Golden Prompt Eval Suite (JSONL + CI Nightly/Prompt-Diff Gate) | Extract prompts to `infra/workers/prompts/` & `backend/apps/ai_companion/prompts/`; create `evals/golden-prompts.jsonl` (30–50 cases: Folio Q&A grounding, non-refusal, EN→ZH translation, entity resolution) + `scripts/ai-eval-gate.mjs` (deterministic + LLM-as-a-Judge + token/latency ceilings); add Edge Worker unit tests for `handleLiveBlockTranslation` & `handleLiveCoReaderAsk` | Prompt/model PRs post eval scorecard delta; block merge if grounding < 95% or JSON parse < 99%. |
| **P1-4** | D6 | Consolidate 15+ `URLSession.shared` Call Sites Into `ReaderPodAPIClient` | Route `CoReaderModels`, `ReaderModels`, `AuthorDirectory`, `TTSVoiceCatalog`, `AudioPlayerController`, `LiveWebArticleExtractor` through shared resilient client with timeouts, jittered retries (`5xx`/`429`), and circuit breaker; add chaos unit tests (`429`, `502`, timeout, truncated JSON) | Grep guard (`NO_BARE_URLSESSION_SHARED`) prevents future bypasses. |
| **P1-5** | D7 | Activate PostHog Remote Feature Flags & Kill-Switches | Add `FeatureFlags` enum in `LiveServicesManager.swift` + Edge KV/PostHog flags (`ai_coreader_enabled`, `bilingual_translation_enabled`, `extraction_apify_fallback`, `liquid_glass_chrome`) with fail-safe local defaults and unit tests for both ON/OFF states | Toggle flag in PostHog → live iOS app degrades cleanly without restart/crash. |
| **P1-6** | D1 | Add `XCTMetric` Launch, Scroll-Hitch & Memory-Leak Tests | Add `ReaderPodPerformanceTests` measuring `XCTApplicationLaunchMetric`, `XCTOSSignpostMetric.scrollingAndDecelerationMetric` on 50-item Queue + long-form Reader, and `weak` deallocation checks on `AudioPlayerController` & `ArticleReaderView` | Baseline budgets locked in Xcode test plan; regressions flagged pre-TestFlight. |

### Phase 3 — P2 Scale (Post-TestFlight / Public App Store Launch)

| # | Domain | Concrete Deliverable | Exact File / Target | Verification |
|---|---|---|---|---|
| **P2-1** | D4 | Expand Golden HTML Corpus to 15+ Publisher Archetypes | Add fixtures for Substack, Medium, X thread, YouTube transcript, Podcast RSS, GBK/Shift-JIS encoding, paywalled preview, and malformed HTML into `infra/workers/__tests__/fixtures/` | All 15+ archetypes pass L1 gate in < 8s. |
| **P2-2** | D7 | Automated TestFlight, dSYM Upload & Crash-Gate Release Pipeline | Add `.github/workflows/ios-release.yml` (or Xcode Cloud) for Release signing, dSYM upload, TestFlight distribution, and PostHog/MetricKit Crash-Free Session Rate ≥ 99.8% check before expanding 7-day App Store Phased Release | Zero manual archive uploads; automatic halt on crash spike. |
| **P2-3** | D7, D8 | Formalize Post-Incident → Permanent Guard Loop & Independent Visual Critique | Add a `## Regression Guard Added` mandatory section to `.github/pull_request_template.md` for bugfix PRs (requiring a unit/snapshot/golden test or `ios-architecture-guard.sh` rule) and enforce independent reviewer sign-off (Figma 1:1 + Anti-AI-Slop rubric) on UI PRs | Every production incident permanently eliminates its bug class. |
| **P2-4** | D1, D2 | Nightly Rich-State Fuzz / Monkey Explorer (Meta Sapienz-lite) | Run a 10-minute nightly `XCUITest` random-walk / stress-navigation script against a populated 500-article GRDB fixture on iPhone + iPad Simulators checking for crashes, hangs, and memory growth | Catches state-dependent crashes before users hit them. |

---

## 4. Primary References
* **Google Testing Blog & SRE**: *Hermetic Servers*, *Flaky Tests at Google and How We Mitigate Them*, *Blameless Postmortems* (Google SRE Book).
* **Apple Developer / WWDC**: *Eliminate Data Races Using Swift Concurrency (Swift 6)*, *Diagnose Power and Performance Regressions Using MetricKit (`MXMetricManager` / `MXHangDiagnostic`)*, *Perform Accessibility Audits for Your App (`performAccessibilityAudit()`)*, *Detect and Diagnose Memory & Scroll Hitches (`XCTOSSignpostMetric`)*, *Apple iOS 26 Human Interface Guidelines — Liquid Glass Materials & Accessibility*.
* **Uber Engineering**: *SubmitQueue: Speculative Merge Queues at Scale*, *RIBs Mobile Architecture & Deterministic Unit Testing*, *Mobile Snapshot Testing & Release Crash Gates*.
* **Meta Engineering**: *Sapienz: Intelligent Automated Software Testing at Scale*, *Rich-State Simulated User Populations for Mobile Reliability*, *CT-Scan: Continuous Mobile Performance Regression Detection*.
* **X (Twitter) Engineering**: *Consumer-Driven Contract Testing for Versioned Mobile Clients*, *Feature Flag State-Matrix Testing & Flake Quarantine*.
* **Airbnb / Linear / Stripe Design Engineering**: *Design Language System Token Linters (SwiftLint/SwiftSyntax AST Enforcement)*, *Multi-Trait Snapshot Matrices*, *Independent Design-Critique Gates*.

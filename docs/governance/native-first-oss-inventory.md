# ReaderPod Native-First / OSS-Second Adoption Inventory & Audit (Gate C)

- **Status**: Binding Engineering Standard (Issue `#31`, Epic `#28`, `AGENTS.md` §1 & D1–D9)
- **Effective Date**: 2026-12-09
- **Owner**: `@alexj11324`
- **Minimum Apple Deployment Target**: **iOS 18.0 / iPadOS 18.0** (progressive `#available(iOS 26.0, *)` / `#available(iOS 26.1, *)` Liquid Glass enhancements; macOS is post-MVP and explicitly marked `N/A` for UI acceptance until a macOS target exists)
- **Machine-Readable Rule Registry**: [`docs/governance/code-architecture-rule-registry.json`](./code-architecture-rule-registry.json)

---

## 1. Decision Hierarchy: Native First → Mature Permissive OSS Second → Custom Last

Whenever adding or rewriting general-purpose text layout, annotation, selection, search, navigation, animation, file parsing, compression, audio playback, or image caching capabilities, every PR and ADR MUST evaluate options in strict order:

1. **Apple Public SDK APIs First (iOS 18.0+ baseline, iOS 26+ progressive enhancement)**:
   - Check public Apple frameworks, minimum deployment target (`iOS 18.0`), accessibility (VoiceOver, Dynamic Type, Reduce Motion, Reduce Transparency), performance, and known platform limitations.
   - If Apple's public API satisfies the product requirement, **use it directly** — never hand-roll duplicate navigation bars, fake segmented glass pills, custom XML/ZIP/PDF engines, or legacy UIKit/Foundation wrappers.
2. **Mature Permissive Open-Source Libraries & Managed Services Second**:
   - Where Apple's public API has documented, verifiable capability gaps (e.g., SQLite WAL/FTS5/ShareExtension concurrency, GFM Markdown tables/CJK rendering, RFC 822 MIME parsing, cross-device subscription webhooks), adopt a well-maintained, permissively licensed library (`MIT`, `MIT-0`, `Apache-2.0`, `BSD-2/3-Clause`, `ISC`, `PSF-2.0`) or existing service.
   - **Anti-dogmatism guardrail**: Do NOT reinvent parsers/ZIP/SQLite/auth/billing in the name of "zero dependencies", and do NOT blindly replace high-value, already-proven components (`GRDB.swift`, `MarkdownUI`, `swift-markdown`, `Clerk`, `RevenueCat`, `Feedsmith`, `PostalMime`, or native `AudioToolbox` streaming MP3).
   - **Zero parallel implementations**: Do NOT introduce a second Markdown parser alongside `swift-markdown` (PR `#40`), a second feed parser alongside `feedsmith` (`ADR-0038`), or a second MIME parser alongside `postal-mime` (`ADR-0038`).
3. **Custom Implementation Last (Bounded & Dated Exception Only)**:
   - Permitted ONLY when both Apple APIs and mature permissive OSS have a documented gap.
   - Must record: concrete gap evidence, benchmark/accessibility comparison, license/security assessment, maintenance cost, single `owner`, and a calendar `expires_on` review date in an ADR (`docs/adr/ADR-NNNN-*.md`) and [`code-architecture-rule-registry.json`](./code-architecture-rule-registry.json).

---

## 2. Apple iOS 18+ Public API Adoption Matrix

| Capability Domain | Canonical Apple iOS 18+ Public API | ReaderPod Implementation / Roadmap | Notes & Guardrails |
| :--- | :--- | :--- | :--- |
| **Root Navigation & Tab Chrome** | `TabView` + `Tab(..., role: .search)`, `NavigationStack`, `NavigationSplitView`, `.toolbarTitleDisplayMode(.inlineLarge)`, `.tabBarMinimizeBehavior(.onScrollDown)` (`iOS 26+`), `.tabViewBottomAccessory` (`iOS 26.1+`) | `ios/Apps/ReaderPodApp/iPhone/MainTabView.swift`, `iPad/`, `ADR-0015` | Enforced by Rules 5, 33, 44, 46, 47, 48 (`scripts/ios-architecture-guard.sh`). |
| **Segmented Controls & Liquid Glass** | Native `Picker(.segmented)`, `.glassEffect(.regular[.interactive()])` (`iOS 26+`) via `LiquidGlassModifiers.swift` | `ios/Apps/ReaderPodApp/DesignSystem/LiquidGlassModifiers.swift` | Liquid Glass strictly limited to floating chrome (Rules 21, 32, 39); honors `accessibilityReduceTransparency` & `colorSchemeContrast`. |
| **Long-Form Text & Layout** | `TextKit 2` (`NSTextLayoutManager`, `NSTextContentStorage`), `AttributedString`, `UIEditMenuInteraction` | `ios/Apps/ReaderPodApp/Features/Reader/TextKit2ParagraphView.swift` | Roadmap `#47` adds native annotation / exact anchor / full-text find (`UIFindInteraction`) without custom text layout engines. |
| **Document Formats (PDF / OCR / EPUB)** | `PDFKit`, `Vision` (`VNRecognizeTextRequest`), `Compression` (paired with mature permissive ZIP/EPUB library where Apple lacks EPUB container parsing) | `ios/Apps/ReaderPodApp/Services/FileImportParsers.swift`; roadmap `#50` | Never hand-roll raw PDF rendering or custom deflate/ZIP codecs. |
| **System Indexing & Search** | `CoreSpotlight` (`CSSearchableIndex`) | Roadmap `#51` (P2) | Product scope (`#28`): **Core Spotlight only — zero Shortcuts / App Intents integration**. |
| **Streaming TTS Audio Playback** | `AudioToolbox` (`AudioFileStream` + `AudioQueue`), `AVAudioSession`, `MPNowPlayingInfoCenter` | `ios/Packages/ReaderPodCore/Sources/ReaderPodCore/StreamingMP3AudioPlayer.swift` | Justified native system framework: streams arbitrary chunked HTTP POST MP3 TTS bytes with zero start delay and sample-accurate timestamps where `AVPlayer` cannot stream unchunked POST responses cleanly. |
| **Concurrency & Synchronization** | Swift 6 strict concurrency (`complete`, warnings-as-errors), `TaskGroup`, `OSAllocatedUnfairLock`, `Synchronization.Mutex`, `os.Logger`, `OSSignposter` | `ios/project.yml`, `ReaderPodCore`, `ReaderPodApp` | Enforced by Rules 26, 27, 36, 40, 61, 62 (`NO_NONISOLATED_UNSAFE_IN_APP`, `REQUIRE_DETACHED_TASK_JUSTIFICATION`, `REQUIRE_UNCHECKED_SENDABLE_SYNC_OR_JUSTIFICATION`). |
| **Security & Billing Foundation** | `CryptoKit`, Keychain Services (`SecItem*`), `StoreKit 2` (`Transaction.currentEntitlements`) | `IntegrationsService.swift`, `LiveServicesManager.swift` | Enforced by Rules 23, 25, 28, 29, 63; zero secrets in `UserDefaults`, zero StoreKit 1. |
| **Accessibility & Runtime Audits** | `XCUIApplication.performAccessibilityAudit()`, Dynamic Type (`DesignTokens.Typography`), `accessibilityReduceMotion`, `accessibilityReduceTransparency`, VoiceOver labels/traits | `ios/UITests/ReaderPodAccessibilityAndFuzzUITests.swift` | Runs deterministic `.sufficientElementDescription`, `.trait`, `.elementDetection` audits across Queue, Inbox, Discover, and Search tabs. |
| **Production Telemetry & Diagnostics** | `MetricKit` (`MXMetricManager`), `XCTOSSignpostMetric` | `ios/Apps/ReaderPodApp/Services/MetricKitDiagnosticsMonitor.swift`, `ios/UITests/ReaderPodPerformanceUITests.swift` | Enforces `< 5 ms/s` scroll-hitch target (`> 10 ms/s` blocker) and Crash-Free Session Rate ≥ 99.8%. |

---

## 3. Justified OSS & Managed Service Component Inventory

All production dependencies across iOS, Cloudflare Edge Workers, and Django Backend are audited below with verified licenses and lockfile coverage (`scripts/supply-chain-and-release-guard.sh`):

### 3.1 Apple Client (`ios/project.yml` & `ios/Packages/ReaderPodCore/Package.swift`)

| Component | Pinned / Declared Version | Verified SPDX License | Runtime Scope | Why Not Apple Native API Alone | Exit / Maintenance Path |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **[`GRDB.swift`](https://github.com/groue/GRDB.swift)** | `7.12.1` (`Package.resolved`) | `MIT` | `ReaderPodCore` (`ReaderPodApp` + `ShareExtension`) | Deterministic SQLite WAL concurrency across App Group (`ShareExtension` + main app), native FTS5 full-text search, and explicit forward migrations (`v1 → vN`) where SwiftData has opaque SQLite locking and weaker ShareExtension WAL guarantees (`ADR-0003`). | Standard SQLite schema; portable SQL exports and migrations. |
| **[`MarkdownUI`](https://github.com/gonzalezreal/swift-markdown-ui)** | `>= 2.4.0` (`ios/project.yml`) | `MIT` | `ReaderPodApp` (`FolioSheetView`, `InlineArticleSummaryCard`) | Full CommonMark + GFM tables, blockquotes, code blocks, custom typography themes, and CJK flanking bold rendering (`FolioMarkdownNormalizer`) beyond SwiftUI's inline-only `Text(LocalizedStringKey)`. | Isolated to Folio Q&A & inline summary cards behind normalized Markdown strings. |
| **[`swift-markdown`](https://github.com/swiftlang/swift-markdown)** | Tracked in PR `#40` (`#33`/`#34`) | `Apache-2.0` | `ReaderPodCore` (`MarkdownBlockProjector`) | Official Swift AST Markdown parser (backed by `cmark-gfm`) for projecting canonical `markdown_v1` documents into stable `locator_id` blocks. **No second Markdown parser permitted.** | Official `swiftlang` repository; projects to ReaderPod canonical `ContentBlock` value types. |
| **[`ClerkIOS`](https://github.com/clerk/clerk-ios)** | `>= 1.0.0` (`ios/project.yml`) | `MIT` | `ReaderPodApp` | Managed Sign in with Apple, Google OAuth, email OTP, session refresh, and JWT JWKS verification (`ADR-0003`). | Wrapped behind `LiveServicesManager`; backend validates standard JWTs. |
| **[`RevenueCat`](https://github.com/RevenueCat/purchases-ios-spm)** | `>= 5.0.0` (`ios/project.yml`) | `MIT` | `ReaderPodApp` | Cross-device entitlement state, StoreKit 2 receipt reconciliation, introductory offer eligibility, Ask-to-Buy/refund streams, and webhook sync. | Paired directly with StoreKit 2 `Transaction.currentEntitlements` (`Rule 28`). |
| **[`PostHog`](https://github.com/PostHog/posthog-ios)** | `>= 3.0.0` (`ios/project.yml`) | `MIT` | `ReaderPodApp` | Remote Feature Flag kill-switches (< 60 s mitigation without App Store hotfix) and anonymized MetricKit diagnostics forwarding (`ADR-0003`, `D7`). | Wrapped behind `FeatureFlags` with fail-safe local defaults. |
| **`AudioToolbox` Streaming MP3** | Apple System SDK (`iOS 18+`) | Apple System Framework | `ReaderPodCore` (`StreamingMP3AudioPlayer.swift`) | Zero-dependency native Apple framework; retained as canonical progressive MP3 byte-stream player for Edge/Fish/MiMo/Edge-TTS synthesis. | Native Apple framework; zero external dependency risk. |

### 3.2 Cloudflare Edge Workers (`infra/package.json` & `infra/package-lock.json` — 64 locked packages, 0 GPL/AGPL/LGPL)

| Component | Locked Version | Verified SPDX License | Role & ADR |
| :--- | :--- | :--- | :--- |
| **`defuddle`** | `^0.19.13` | `MIT` | Primary canonical web article extraction & HTML → GFM Markdown SSOT (`ADR-0019`, `#33`). |
| **`@mozilla/readability`** | `^0.6.0` | `Apache-2.0` | Secondary structured article extraction fallback (`ADR-0019`). |
| **`linkedom`** | `^0.18.15` | `ISC` | Lightweight Worker-compatible DOM implementation for Defuddle/Readability (`ADR-0019`). |
| **`feedsmith`** | `3.1.0` | `MIT` | Single canonical RSS 2.0 / RDF / Atom / JSON Feed parser (`ADR-0038`, PR `#45`). Replaces 4 regex XML parsers. |
| **`postal-mime`** | `4.2.1` | `MIT-0` | Official Cloudflare Email Worker RFC 822 / MIME parser (`ADR-0038`, PR `#45`). Replaces hand-rolled MIME parsing. |
| **`@resvg/resvg-wasm`** | `^2.6.2` | `MPL-2.0` | Server-side SVG → PNG publisher wordmark conversion into R2 (`ADR-0021`). File-level weak copyleft, unmodified npm dependency in Worker only. |
| **`@cloudflare/containers`** | `^0.3.7` | `Apache-2.0` | Cloudflare Containers entrypoint binding (`ADR-0001`). |
| **`ai`** | `^7.1.4` | `Apache-2.0` | Official Vercel AI SDK core used only in Cloudflare Workers for validated structured output/streaming (`ADR-0107`); zero iOS/Web UI dependency. |
| **`@ai-sdk/openai-compatible`** | `^3.0.103` | `Apache-2.0` | Official Vercel AI SDK OpenAI-compatible provider adapter for Cloudflare AI Gateway `/compat` (`ADR-0107`). |
| **`zod`** | `^4.6.7` | `MIT` | Runtime schema validation for AI structured outputs (`ADR-0107`); permissive license and Worker-safe. |

### 3.3 Django Backend (`backend/pyproject.toml` & `backend/uv.lock` — 66 upstream packages, 0 GPL/AGPL)

| Component | Locked Version | Verified SPDX License | Policy Disposition |
| :--- | :--- | :--- | :--- |
| **`django`** | `5.2.20` | `BSD-3-Clause` | Approved core backend runtime (`ADR-0001`). |
| **`django-ninja`** | `1.8.0` | `MIT` | Approved typed REST/OpenAPI layer (`ADR-0004`). |
| **`feedparser`** | `6.0.14` | `BSD-2-Clause` | Approved Django RSS fallback aligned with `evals/feed-newsletter-conformance.json` (`ADR-0038`). |
| **`beautifulsoup4`**, **`httpx`**, **`openai`**, **`boto3`**, **`posthog`**, **`pyjwt`**, **`gunicorn`**, **`typesafe-sdk`** | Locked in `uv.lock` | `MIT` / `Apache-2.0` / `BSD-3-Clause` | Approved permissive dependencies. |
| **`certifi`** | `2026.11.20` | `MPL-2.0` | Approved file-level weak-copyleft CA certificate bundle (transitive via `requests`). |
| **`psycopg` + `psycopg-binary`** | `3.3.9` | **`LGPL-3.0-only`** | **Dated Server-Only Exception** (`owner: @alexj11324`, `expires_on: 2027-06-30`). Official PostgreSQL driver (`ADR-0001`/`0004`); unmodified PyPI wheel dynamically imported in server-side Django container only — never statically linked or shipped in iOS App Store binaries. |
| **`edge-tts`** | `7.4.2` | **`LGPL-3.0-only AND MIT`** | **Dated Server-Only Exception** (`owner: @alexj11324`, `expires_on: 2027-06-30`). Server-side free-tier Edge Neural TTS client (`backend/apps/audio/tts_providers.py`); unmodified PyPI wheel dynamically imported in server-side Django container only — never shipped in iOS App Store binaries. |

---

## 4. Explicit Copyleft (GPL / AGPL / LGPL) Prohibition Policy

Enforced fail-closed by [`scripts/supply-chain-and-release-guard.sh`](../../scripts/supply-chain-and-release-guard.sh) (and proven via negative fixture tests in [`scripts/test-gate-c-guards.mjs`](../../scripts/test-gate-c-guards.mjs)):

- **GPL (v2 / v3) & AGPL (v3) & SSPL**: **STRICTLY PROHIBITED** in all production targets (`ios/`, `infra/`, `backend/`). Any production dependency resolving to GPL, AGPL, or SSPL immediately fails CI non-zero.
- **Reference-Only GPLv3 Projects (e.g., Read Frog)**: Architectural mechanisms (small-batch streaming translation, marker validation, cache key design) may be studied for design inspiration only. **Zero source code copying, vendoring, or direct porting from GPL/AGPL repositories is allowed** (`#28`, `docs/architecture/governance.md` §5).
- **LGPL (v2.1 / v3)**:
  - **iOS (`ios/`) & Cloudflare Edge (`infra/`)**: **STRICTLY PROHIBITED** (static linking / App Store distribution incompatibility).
  - **Django Server Container (`backend/`)**: Blocked by default (fail-closed). Pre-existing unmodified upstream Python wheels dynamically imported strictly server-side require an explicit, dated allowlist entry (`psycopg`, `psycopg-binary`, `edge-tts`, reviewed before `2027-06-30`) in both `scripts/supply-chain-and-release-guard.sh` and `docs/governance/code-architecture-rule-registry.json`.

---

## 5. Live Reference Audit: `BorderlessTabBar.swift` & iOS 18–26 Compatibility Fallbacks

Audit executed on commit `9e55159` (`origin/main`) via full-repo symbol search (`rg`) across `ios/`, `docs/`, and `scripts/`:

### 5.1 `BorderlessTabBar.swift` & Orphaned Custom Tab-Lens Helpers (Removed & Guarded by Rule 69)

| Symbol / File | Live Runtime Callers | Build / Project References | Disposition |
| :--- | :--- | :--- | :--- |
| `struct BorderlessTabBar: View` (`ios/Apps/ReaderPodApp/DesignSystem/BorderlessTabBar.swift`) | **0 callers** anywhere in `ReaderPodApp`, `ShareExtension`, `Tests`, or `UITests`. Superseded by native Apple `TabView` + `Tab` + `.tabBarMinimizeBehavior(.onScrollDown)` + `.tabViewBottomAccessory` in `MainTabView.swift`. | Removed from source tree and `ios/ReaderPod.xcodeproj/project.pbxproj`; regenerated cleanly on macOS CI via `xcodegen generate`. | **Removed** (verified on macOS CI; reintroduction permanently blocked by Rule 69 `NO_DEAD_CUSTOM_TABBAR_REINTRODUCTION`). |
| `View.readerPodTabPillGlass(restingTint:)` & `ReaderPodTabPillModifier` (`ios/Apps/ReaderPodApp/DesignSystem/LiquidGlassModifiers.swift`) | Former sole caller was `BorderlessTabBar.swift:91`. | Removed cleanly from `LiquidGlassModifiers.swift`. | **Removed** (blocked by Rule 69). |
| `View.readerPodHorizontalGlassLens(...)`, `HorizontalGlassLensModifier` (`ProceduralDitheringView.swift`) & `horizontalGlassLens` Metal kernel (`Dithering.metal`) | Former sole caller was `BorderlessTabBar.swift:110`. | Removed cleanly from `ReaderPodShaders`. | **Removed** (blocked by Rule 69). |
| `PaperDitheringView`, `ProceduralDitheringBackground`, `LiquidMetalProBadge`, `ElevenLabsStaticOrbView` (`ReaderPodShaders`) | **Actively referenced** in `OnboardingView.swift`, `OnboardingPostCarouselFlow.swift`, `ProPaywallView.swift`, `VoiceOrbView.swift`, `ProfileSheetView.swift`. | Linked by `ReaderPodApp` via `ios/project.yml:55`. | **KEEP — active production UI shaders.** |

### 5.2 iOS 18–26 `#available(...)` Compatibility Fallbacks (All 16 Sites Active — MUST KEEP)

Because `ios/project.yml` declares `deploymentTarget.iOS: "18.0"`, every `#available(iOS 26.0/26.1, *)` branch is **actively required** to compile and render cleanly on iOS 18.0–25.x devices:

- `ios/Apps/ReaderPodApp/iPhone/MainTabView.swift:70,78`: iOS 26.1 `.tabViewBottomAccessory(isEnabled:)` → iOS 26.0 `.tabBarMinimizeBehavior` + `.safeAreaInset(edge: .bottom)` → iOS 18–25 `.safeAreaInset(edge: .bottom)` fallback.
- `ios/Apps/ReaderPodApp/DesignSystem/LiquidGlassModifiers.swift:43,123,168,215,281,322`: iOS 26 `.scrollEdgeEffectStyle(.soft)` & `.glassEffect(...)` → iOS 18–25 `.ultraThinMaterial` / opaque Reduce Transparency surface fallbacks.
- `ios/Apps/ReaderPodApp/Features/Inbox/InboxListView.swift:404`, `QueueListView.swift:216`, `QueueToolbarsAndArchiveView.swift:132`, `ArticleReaderView.swift:688`, `ReaderFindBarView.swift:110`, `SharedUI/AudioPlayerViews.swift:30`, `OnboardingView.swift:419`, `OnboardingPostCarouselFlow.swift:946`: Progressive iOS 26 Liquid Glass / toolbar / scroll-edge adoption with active iOS 18 fallbacks.

**Rule**: Never delete any of these 16 `#available(iOS 26...)` fallbacks unless an explicit product ADR raises `deploymentTarget.iOS` to `26.0+`.

---

## 6. Static Analysis Tooling & Non-Duplication Policy

Per Issue `#31` ("不要新增平行 lint 系统或重复规则") and [`ADR-0031`](../adr/ADR-0031-native-first-oss-second-and-apple-gates.md):

1. **SwiftLint (`strict` mode, `.swiftlint.yml`)**: Runs on macOS CI (`SwiftLint Strict Gate (macOS)` in `sdd-governance-check.yml` and `ios-release.yml`) for built-in Swift safety/modernization rules and narrow custom regexes (`no_nsregularexpression`, `no_legacy_dateformatter`, `no_nsorderedset`, `no_legacy_bytecountformatter`, `no_timer_scheduled`, `no_responder_chain_uiapplication`, `no_nskeyedarchiver`, `no_legacy_nsurlconnection`, `no_uiwebview`).
2. **Scope-Aware Architecture Guard (`scripts/ios-architecture-guard.sh`, 69 rules)**: Runs on `ubuntu-latest` in < 2 seconds on every iOS PR via `ios-ci.yml`. Uses a Swift comment/string/regex lexical stripper (`_strip_swift_lines`) and brace/paren scope stack (`ForEach`, `view_struct`, `non_view_type`, `view_body`, `view_init`, `scroll_cb`, `callback`) for Rules 36, 39, 56–69 (including `NO_SPARKLES_AI_SLOP`, Native First duplicate-parser prevention, paid AI/extraction gateway enforcement, and dead custom tab bar prevention).
   - **SwiftSyntax Evaluation**: Do NOT add a parallel SwiftSyntax CLI tool that duplicates existing SwiftLint or `ios-architecture-guard.sh` checks (compiling SwiftSyntax on macOS CI adds substantial build time). Introduce a SwiftSyntax rule module ONLY when a high-risk rule genuinely requires full Swift AST/type-checker semantics beyond lexical scoping, and pin its version to match the Swift 6 toolchain.
   - **Scope Honesty**: Static guards prevent structural anti-patterns but NEVER claim to prove all runtime performance properties; scroll hitches, memory growth, and energy regressions remain gated by Gate B (`ReaderPodPerformanceUITests`, `MetricKit`, physical-device Instruments).
3. **Formatter Selection**: Choose at most ONE formatter (`swift-format` from `swiftlang/swift-format` preferred over third-party `SwiftFormat` for Swift 6 alignment) if automated formatting is adopted later — never run both concurrently.
4. **Unused Code Detection (`Periphery`)**: `.periphery.yml` / Periphery scans are evaluated as **advisory/periodic macOS audits** (not PR-blocking until false positives on SwiftUI `@Entry`, previews, and reflection-bound symbols are baselined).
5. **Agent Skills**: Installed skills (`.agents/skills/*`, plugin skills) are engineering workflows, **never** substitutes for executable CI gates.

---

## 7. PR & ADR Native-First Review Checklist

Every PR or ADR adding a new capability, UI primitive, parser, or third-party package MUST confirm:

- [ ] **Apple iOS 18+ Public API Checked First**: Verified whether SwiftUI, UIKit, TextKit 2, PDFKit, Vision, CoreSpotlight, AudioToolbox, StoreKit 2, CryptoKit, or Foundation already covers the need (including VoiceOver, Dynamic Type, Reduce Motion/Transparency).
- [ ] **No Duplicate Parser / Chrome**: Confirmed no second Markdown parser (`#33`/`#40`), feed/MIME parser (`#38`/`#45`), or fake Liquid Glass / toolbar / tab bar chrome is introduced.
- [ ] **Permissive License & Supply-Chain Verified**: Confirmed lockfile updated (`Package.resolved` / `package-lock.json` / `uv.lock`), zero GPL/AGPL/unapproved LGPL dependencies, and `bash scripts/supply-chain-and-release-guard.sh` passes.
- [ ] **Dated Exception (If Custom / Non-Native)**: Documented the concrete API gap, benchmark/accessibility evidence, maintenance owner, and expiry date in an ADR and `docs/governance/code-architecture-rule-registry.json`.

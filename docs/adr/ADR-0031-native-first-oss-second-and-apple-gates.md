# ADR-0031: Native First / OSS Second Governance & Apple Official Diagnostic Gates

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#31` (paired with `#29` Gate A under Epic `#28`)
- **Supersedes**: Ad-hoc local scheme testing without committed `.xctestplan` files, non-blocking PR `RuntimeAPI` execution, and uncodified native-vs-custom implementation review

## Context

Under Epic `#28` (Issues `#29` Gate A and `#31` Gate C), PR `#53` and PR `#54` established ReaderPod's foundational machine-readable governance registries (`docs/governance/apple-diagnostics-gate-registry.json`, `docs/governance/code-architecture-rule-registry.json`, `docs/governance/native-first-oss-inventory.md`), committed 7 Xcode Test Plans (`ios/TestPlans/*.xctestplan`), and added supply-chain/license guards (`scripts/supply-chain-and-release-guard.sh`).

Audit of those merged foundations identified four remaining structural gaps that must be closed permanently so the engineering baseline is non-regressing and legally/operationally airtight:

1. **PR Merge Gate Completeness (`#29`)**: `ios-ci-gate` (`iOS Core & Build Gate`, Ruleset `#29108623`) still omitted `ios-ui-tests`, while `ios-ui-tests` passed `-only-testing:ReaderPodUITests` (excluding `ReaderPodAppTests` from PR CI), left noisy Simulator `ReaderPodPerformanceUITests` inside `RuntimeAPI.xctestplan`, and did not enforce `MTC_CRASH_ON_REPORT=1` or fail-closed runtime log scanning for `Main Thread Checker:` / `Thread Performance Checker:` diagnostics.
2. **Permanent Binding Engineering Rule (`#31`)**: `AGENTS.md` had not yet codified **D10 — Native First / OSS Second & Apple Official Diagnostic Gate Discipline**, nor was an Issue-bound `ADR-0031` indexed in `docs/adr/README.md`.
3. **High-Precision Anti-Duplication Guards (`#31`)**: `scripts/ios-architecture-guard.sh` Rule 60 checked only `Data(contentsOf:)` (missing `.resourceValues(forKeys:)`, synchronous `FileManager` reads, and scroll callbacks) and lacked automated rules preventing duplicate hand-rolled ZIP/EPUB, RSS/Atom XML, MIME, or regex HTML-to-Markdown parsers, direct paid AI/extraction API host bypasses, or reintroduction of removed custom tab bar shims.
4. **Verified-Unused Legacy Cleanup (`#31`)**: `docs/governance/native-first-oss-inventory.md` §5.1 confirmed zero runtime callers for `BorderlessTabBar.swift`, `readerPodTabPillGlass`, `readerPodHorizontalGlassLens`, and the `horizontalGlassLens` Metal kernel (superseded by native SwiftUI `TabView` + `Tab(...)`), leaving them queued for verified deletion.

## Decision

### 1. Permanent "Native First / OSS Second" Evaluation Hierarchy (Binding — `AGENTS.md` D10)

When adding or rewriting text layout, annotations, selection, search, navigation, animations, file/archive parsing, compression, or image caching/decoding capabilities on Apple platforms, every PR and ADR MUST evaluate options in strict order:

1. **Apple Official Public SDK First (minimum deployment target `iOS 18.0`)**: Evaluate built-in SwiftUI, UIKit, TextKit 2, `PDFKit`, `Vision`, `ImageIO`, `CoreSpotlight`, `UIFindInteraction`, `MetricKit`, `OSLog`/`OSSignposter`, `StoreKit 2`, and progressive `iOS 26+` enhancements behind `#available(iOS 26.0, *)` with clean iOS 18 fallbacks (all 16 active `#available` sites inventoried in `docs/governance/native-first-oss-inventory.md` §5.2 are explicitly kept).
2. **Mature Permissively Licensed Open Source Second**: When Apple public SDKs lack required capabilities or durable portability, adopt mature MIT/BSD/Apache-2.0 libraries (zero GPL/AGPL source copying; zero unapproved LGPL — enforced by `scripts/supply-chain-and-release-guard.sh`).
3. **Existing ReaderPod Edge / Backend Services Third**: Consume canonical Cloudflare Edge SSOT pipelines (`defuddle/full` HTML→Markdown per `ADR-0019`, `feedsmith` and `postal-mime` per `ADR-0038`) rather than duplicating parsers on iOS.
4. **Justified Custom Implementation Last (Exception Only)**: Permitted only when options 1–3 fail measurable functional, accessibility, privacy, or performance requirements. Must document gap evidence, comparative measurements, license/security review, maintenance owner, and an ISO `expires_on` date (zero wildcard suppressions).

**Anti-Dogmatism Invariant**: Never blindly rewrite proven high-value dependencies (`GRDB.swift`, `MarkdownUI`, `ClerkKit`, `RevenueCat`, `PostHog`, native `AudioToolbox` streaming MP3, Edge `defuddle/full` / `feedsmith` / `postal-mime`), and never hand-roll duplicate format parsers for "zero-dependency" purity.

### 2. Required `RuntimeAPI` PR Gating & Fail-Closed Diagnostics (`#29`)

- Harden `ios/TestPlans/RuntimeAPI.xctestplan` with `mainThreadCheckerEnabled: true`, `MTC_CRASH_ON_REPORT=1` (forcing `libMainThreadChecker` to abort non-zero on off-main UIKit calls), `testRepetitionMode: "none"`, and `skippedTests: ["ReaderPodPerformanceUITests"]` (keeping noisy Simulator performance benchmarks strictly inside `ReleasePerformance.xctestplan`).
- Wire `ios-ui-tests` (`Run RuntimeAPI Unit & Functional UI Tests (iOS Simulator)`, executing BOTH `ReaderPodAppTests` and deterministic functional/accessibility/layout `ReaderPodUITests`) directly into `ios-ci-gate.needs` (`iOS Core & Build Gate`) while preserving all 4 Ruleset `#29108623` check names and docs-only fast skip.
- Extend `scripts/verify-apple-gates.sh` with `--require-clean-runtime-log` (fail-closed scanning for Main Thread Checker, Thread Performance Checker, ASan, TSan, UBSan, Zombies, `EXC_BAD_ACCESS`, and `SIGABRT`) and 14 isolated negative self-tests, enforced in both `.github/workflows/ios-ci.yml` and `.github/workflows/ios-diagnostics-nightly.yml`.
- Preserve honest status reporting (`PASS`, `FAIL`, `BLOCKED` on Linux/no-device, `NOT_APPLICABLE` for post-MVP macOS App UI).

### 3. Unified 69-Rule iOS Static/AST Guard & Dead Legacy Removal (`#31`)

- Extend the single existing `scripts/ios-architecture-guard.sh` (zero parallel lint system) from 66 to 69 rules (preserving PR `#57`'s Rule 66 `NO_SPARKLES_AI_SLOP`) and maintain 100% registry parity in `docs/governance/code-architecture-rule-registry.json`:
  - **Rule 60 (Expanded)**: Rejects synchronous `Data`/`NSData`/`String(contentsOf:)`, `.resourceValues(forKeys:)`, `FileManager.default.{contents,contentsOfDirectory,attributesOfItem,fileExists}`, and `DispatchSemaphore.wait` inside SwiftUI `View.body`, `@ViewBuilder`, `View.init`, and scroll callbacks (`onScrollGeometryChange`, `onScrollTargetVisibilityChange`, `onGeometryChange`, `onChanged`, `scrollViewDidScroll`).
  - **Rule 67 (`NATIVE_FIRST_NO_DUPLICATE_PARSER`)**: Rejects new hand-rolled ZIP/EPUB archive parsers, duplicate Swift RSS/Atom XML feed parsers (while permitting Apple native `Foundation.XMLParser` for non-feed EPUB OPF/XHTML under `#50`), hand-rolled MIME parsers, and duplicate regex HTML-to-Markdown converters, with expiry-enforced temporary debt ONLY for tracked legacy files (`FileImportParsers.swift` `#50`, `RSSFeedFetcher.swift` `#49`, `LiveWebArticleExtractor.swift` `#38`, expiring `2027-02-28`).
  - **Rule 68 (`NO_DIRECT_PAID_OR_AI_BYPASS`)**: Rejects direct iOS calls to paid third-party AI/extraction/media APIs bypassing the Cloudflare Edge Gateway (`LiveServicesManager.apiBaseURL`) and Gate D budget controls.
  - **Rule 69 (`NO_DEAD_CUSTOM_TABBAR_REINTRODUCTION`)**: Permanently blocks reintroduction of the removed `BorderlessTabBar` stack (`BorderlessTabBar.swift`, `readerPodTabPillGlass`, `readerPodHorizontalGlassLens`, `horizontalGlassLens`).
- Delete verified-unused `BorderlessTabBar.swift` and its dead companion modifiers/shader (`LiquidGlassModifiers.swift`, `ProceduralDitheringView.swift`, `Dithering.metal`, `project.pbxproj`) and record completion in `docs/governance/native-first-oss-inventory.md`.

## Verification

- `bash scripts/ci-governance-guard.sh` (8 workflows, 4 required gates, 0 violations)
- `bash scripts/ios-architecture-guard.sh` (69 rules, 0 violations)
- `bash scripts/supply-chain-and-release-guard.sh` (lockfiles, SPDX copyleft, xcconfig, privacy/entitlements, 0 violations)
- `node scripts/test-gate-c-guards.mjs` (full positive, negative, debt-expiry, and 100% registry parity suite)
- `bash scripts/verify-apple-gates.sh --validate-only && bash scripts/verify-apple-gates.sh --self-test` (14 fail-closed negative proofs)
- `bash scripts/adr-governance-check.sh` (0 collisions, 1:1 issue binding, indexed)
- macOS CI (`SwiftLint Strict Gate (macOS)`, `ReaderPodCore` TSan, `xcodegen generate` + effective Swift 6/extension-safe build settings + Simulator build, and required `RuntimeAPI` unit + functional UI gate inside `iOS Core & Build Gate`).

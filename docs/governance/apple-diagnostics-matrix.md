# Apple Official Diagnostics Coverage Matrix & Xcode Test Plan Governance (Gate A — Issue #29)

- **Parent Tracking Issue**: `#28`
- **Gate Issue**: `#29` (`[P0][Gate A] Apple 官方诊断覆盖矩阵与 Xcode Test Plans：Sanitizers、Runtime API Checking、强制失败与 CI 接线`)
- **Machine-Readable Source of Truth**: [`docs/governance/apple-diagnostics-gate-registry.json`](apple-diagnostics-gate-registry.json)
- **Unified Fail-Closed Validator**: [`scripts/verify-apple-gates.sh`](../../scripts/verify-apple-gates.sh)
- **Declarative Project Spec**: [`ios/project.yml`](../../ios/project.yml) (never hand-edit generated `ios/ReaderPod.xcodeproj/project.pbxproj`)
- **Owner**: `ios-platform`
- **Last Audited**: `2026-12-09`

---

## 1. Execution Environment Truthfulness (No Fake PASS)

ReaderPod enforces strict honesty across three distinct execution environments. A skipped or unexecuted check is NEVER reported as `PASS`.

| Environment | What Runs Here | What CANNOT Run Here | Status Reporting Contract |
|---|---|---|---|
| **Linux Devbox / Ubuntu CI** (`ubuntu-latest`) | `scripts/verify-apple-gates.sh --validate-only`, `scripts/verify-apple-gates.sh --self-test`, `scripts/ios-architecture-guard.sh`, `scripts/ci-governance-guard.sh`, JSON/YAML/Swift static guards | `xcodebuild`, `xcodegen`, `swift test`, iOS Simulator, physical iPhone/iPad hardware | Reports static/schema validation & negative self-test results ONLY; never claims Simulator or hardware pass. |
| **macOS Cloud CI** (`macos-26`) | `swift test --sanitize=thread/address/undefined` (`ReaderPodCore`), `xcodegen generate`, `xcodebuild` Simulator builds, `FastCore` / `RuntimeAPI` / `ASan` / `TSan` / `UBSan` `.xctestplan` runs with `.xcresult` artifacts | Physical iPhone/iPad tethered Release performance, Jetsam/`.ips` crash soak, MetricKit payloads, physical Apple GPU Metal Shader Validation | Simulator diagnostics are reported as `ci_macos_simulator`; physical-device items remain `blocked_no_device`. |
| **Tethered Physical iPhone / iPad** (Local macOS + Xcode) | `scripts/ios-device-smoke.sh`, `ReaderPodReleasePerformance` / `ReleasePerformance.xctestplan` (`-O`, zero sanitizers), Instruments (`Time Profiler`, `Allocations`, `Leaks`, `Metal System Trace`), MetricKit production telemetry | Thread Sanitizer (Apple TSan is 64-bit macOS & Simulator only — unsupported on iOS hardware), Guard Malloc (`libgmalloc` is macOS/Simulator only) | Required before TestFlight / App Store release (handed off to Gate B `#30` for fixed-device performance budgets). |

---

## 2. Target Inventory

| Target | Path | Kind | Platforms | Native / C / Metal Footprint | Governance Status |
|---|---|---|---|---|---|
| `ReaderPodCore` | `ios/Packages/ReaderPodCore` | SwiftPM Library | iOS 18+, iPadOS 18+, macOS 15+ | Swift 6.0; C bridge via `GRDB.swift` (`CSQLite` / system `libsqlite3`) | Active (`PR` TSan + `Nightly` ASan/UBSan) |
| `ReaderPodShaders` | `ios/Packages/ReaderPodCore/Sources/ReaderPodShaders` | SwiftPM Metal Library | iOS 18+, iPadOS 18+, macOS 15+ | Swift 6.0 + `Dithering.metal` (SwiftUI `.colorEffect`) | Active (Metal API/Shader Validation scoped here ONLY) |
| `ReaderPodApp` | `ios/Apps/ReaderPodApp` | iOS/iPadOS App | iOS 18+, iPadOS 18+ | Swift 6.0; SPM deps (`GRDB`, `MarkdownUI`/`cmark-gfm`, `PostHog`, `ClerkIOS`, `RevenueCat`) | Active |
| `ShareExtension` | `ios/Apps/ShareExtension` | App Extension | iOS 18+, iPadOS 18+ | Swift 6.0 (`APPLICATION_EXTENSION_API_ONLY = YES`) + `SafariPagePreprocessor.js` | Active |
| `ReaderPodAppTests` | `ios/Tests` | XCTest Unit Bundle | iOS/iPadOS 18+ Simulator | Swift 6.0 (`ReaderPodSnapshotTests`, `AppleRuntimeAPIDiagnosticFixtureTests`) | Active |
| `ReaderPodUITests` | `ios/UITests` | XCUITest Bundle | iOS/iPadOS 18+ Simulator | Swift 6.0 (Acceptance, Accessibility/Fuzz, LayoutStability, Performance) | Active |
| `ReaderPodMacApp` | *(deferred post-MVP)* | Future macOS AppKit/SwiftUI App | macOS 15+ | None (deferred per Issue `#1` & `AGENTS.md §1`) | `not_applicable` |

---

## 3. Versioned Xcode Test Plans (`ios/TestPlans/`)

All 7 Test Plans are committed in canonical Xcode 16/26 JSON (`"version": 1`) and wired declaratively in [`ios/project.yml`](../../ios/project.yml) under `schemes.ReaderPodApp.test.testPlans` (plus `schemes.ReaderPodReleasePerformance` for clean Release profiling). Every plan sets `"testRepetitionMode": "none"` so runtime faults are **never** masked by test retries.

| Test Plan | Scheme Default | Targets | Key Diagnostic Settings | Mutual-Exclusion / Policy Rules |
|---|---|---|---|---|
| [`FastCore.xctestplan`](../../ios/TestPlans/FastCore.xctestplan) | `ReaderPodApp` (default) | `ReaderPodAppTests` | `mainThreadCheckerDetectionPolicy.severity = "failure"`, `testRepetitionMode = "none"`, all sanitizers `false` | Fast deterministic unit baseline |
| [`RuntimeAPI.xctestplan`](../../ios/TestPlans/RuntimeAPI.xctestplan) | — | `ReaderPodAppTests`, functional `ReaderPodUITests` (skips `ReaderPodPerformanceUITests`) | `mainThreadCheckerEnabled: true`, `MTC_CRASH_ON_REPORT=1`, `mainThreadCheckerDetectionPolicy.severity = "failure"`, `threadPerformanceCheckerRuntimeIssueDetection.severity = "failure"`, `runtimeIssueDetection.severity = "failure"`, `testRepetitionMode = "none"` | Required on every iOS PR via `ios-ui-tests` -> `iOS Core & Build Gate` & Nightly; ZERO retry masking + fail-closed `--require-clean-runtime-log` |
| [`ASan.xctestplan`](../../ios/TestPlans/ASan.xctestplan) | — | `ReaderPodAppTests` | `addressSanitizer: { enabled: true, detectStackUseAfterReturn: true }`, `threadSanitizerEnabled: false` | Strictly isolated from TSan; never used as Release perf baseline |
| [`TSan.xctestplan`](../../ios/TestPlans/TSan.xctestplan) | — | `ReaderPodAppTests` | `threadSanitizerEnabled: true`, `addressSanitizer.enabled: false` | Strictly isolated from ASan; 64-bit Simulator only (never physical iPhone/iPad) |
| [`UBSan.xctestplan`](../../ios/TestPlans/UBSan.xctestplan) | — | `ReaderPodAppTests` | `undefinedBehaviorSanitizerEnabled: true`, ASan/TSan `false` | Targets source-compiled C/ObjC SPM bridges (`GRDB`/`cmark-gfm`/`PostHog`); prebuilt binaries remain opaque |
| [`ReleasePerformance.xctestplan`](../../ios/TestPlans/ReleasePerformance.xctestplan) | `ReaderPodReleasePerformance` (`config: Release`) | `ReaderPodUITests` (`ReaderPodPerformanceUITests`) | **All** sanitizers, MTC, TPC, Runtime Issue Detection, Malloc Scribble/Guard Edges, and NSZombies explicitly `false` | Clean `-O` Release baseline only; handoff to Gate B `#30` on fixed physical hardware |
| [`DiagnosticDeep.xctestplan`](../../ios/TestPlans/DiagnosticDeep.xctestplan) | — | `ReaderPodAppTests` | `mallocScribbleEnabled: true`, `mallocGuardEdgesEnabled: true`, `mallocStackLoggingOptions.loggingType: "liveAllocations"`, `nsZombieEnabled: true` | Manual/runbook deep memory diagnosis; Guard Malloc (`libgmalloc`) intentionally `false` and run standalone |

---

## 4. Complete Apple Diagnostics Coverage Matrix (`APPLE-DIAG-001` .. `APPLE-DIAG-019`)

| ID | Diagnostic / Rule | Targets | Supported Platforms | Status | Trigger | Test Plan / Entrypoint | Limitations & Boundaries |
|---|---|---|---|---|---|---|---|
| `APPLE-DIAG-001` | Swift 6 Strict Concurrency (`complete`) & Warnings-as-Errors (`YES`) | All active targets | iOS 18+, iPadOS 18+, macOS 15+ (`ReaderPodCore`) | `enabled_hard_gate` | `pr` | `ios/project.yml` + `Package.swift` + `verify-apple-gates.sh` | Cannot inspect `@unchecked Sendable` internals or C/ObjC bridges (paired with TSan & Gate C). |
| `APPLE-DIAG-002` | ShareExtension Extension-Safe API (`APPLICATION_EXTENSION_API_ONLY=YES`) & Release Config Isolation | `ShareExtension`, `ReaderPodApp` | iOS 18+, iPadOS 18+ | `enabled_hard_gate` | `pr` | `ios/project.yml` + `Release.xcconfig` + `verify-apple-gates.sh` | Runtime 120 MB extension memory cap verified on device/Instruments (Gate B `#30`). |
| `APPLE-DIAG-003` | FastCore Deterministic Unit Test Plan | `ReaderPodAppTests` | iOS/iPadOS 18+ Simulator | `enabled_hard_gate` | `pr` | `ios/TestPlans/FastCore.xctestplan` | Unit target only; full RuntimeAPI unit + functional UI suite runs under `RuntimeAPI.xctestplan`. |
| `APPLE-DIAG-004` | Main Thread Checker (MTC) — **Fail on Runtime Issue** | `ReaderPodApp`, `ShareExtension`, `ReaderPodAppTests`, `ReaderPodUITests` | iOS/iPadOS 18+ Sim & Debug Device | `enabled_hard_gate` | `pr` | `ios/TestPlans/RuntimeAPI.xctestplan` (`mainThreadCheckerEnabled=true`, `MTC_CRASH_ON_REPORT=1`, `severity: failure`) | Covers exercised code paths only; zero retry masking (`testRepetitionMode: none`). Negative probe: `TEST_RUNNER_READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=main_thread_ui`. |
| `APPLE-DIAG-005` | Thread Performance Checker (TPC) — **Fail on Runtime Issue** | `ReaderPodApp`, `ShareExtension`, `ReaderPodAppTests`, `ReaderPodUITests` | iOS/iPadOS 18+ Sim & Debug Device, macOS 15+ | `enabled_hard_gate` | `pr` | `ios/TestPlans/RuntimeAPI.xctestplan` (`severity: failure`) + `--require-clean-runtime-log` | **Does not catch every hang** (Apple instruments priority inversions & select sync main-thread I/O only); paired with `ios-architecture-guard.sh` Rules 56–60 and Gate B Signposts/Instruments. Disabled in Release perf baselines. |
| `APPLE-DIAG-006` | Runtime API Checking (General Runtime Issues) — **Fail on Runtime Issue** | `ReaderPodApp`, `ReaderPodAppTests`, `ReaderPodUITests` | iOS/iPadOS 18+ Sim & Debug Device | `enabled_hard_gate` | `pr` | `ios/TestPlans/RuntimeAPI.xctestplan` (`severity: failure`) + `--require-clean-runtime-log` | Only catches Apple-instrumented runtime issues along executed UI/unit paths. |
| `APPLE-DIAG-007` | Thread Sanitizer (TSan) — `ReaderPodCore` Shared Package | `ReaderPodCore` | macOS 15+ (64-bit) | `enabled_hard_gate` | `pr` | `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread` | Runs separately from ASan; **never on physical iPhone/iPad**; sanitizer timings are invalid as Release baselines. Negative probe: `READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=tsan_race`. |
| `APPLE-DIAG-008` | Thread Sanitizer (TSan) — iOS App & Unit Test Plan | `ReaderPodApp`, `ReaderPodAppTests` | iOS/iPadOS 18+ 64-bit Simulator ONLY | `ci_nightly` | `nightly` | `ios/TestPlans/TSan.xctestplan` | **64-bit Simulator/macOS only** (Apple TSan does not support physical iOS hardware). Mutually exclusive with ASan. |
| `APPLE-DIAG-009` | Address Sanitizer (ASan + Detect Stack Use-After-Return) | `ReaderPodCore`, `ReaderPodApp`, `ReaderPodAppTests` | macOS 15+, iOS/iPadOS 18+ Sim & Debug Device | `ci_nightly` | `nightly` | `ios/TestPlans/ASan.xctestplan` + `swift test --sanitize=address` | Strictly separate from TSan; 2–5x RAM/CPU overhead; prebuilt binary frameworks are opaque. Negative probe: `READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=asan_oob`. |
| `APPLE-DIAG-010` | Undefined Behavior Sanitizer (UBSan) | `ReaderPodCore`, `ReaderPodApp`, `ReaderPodAppTests` | macOS 15+, iOS/iPadOS 18+ Sim & Debug Device | `ci_nightly` | `nightly` | `ios/TestPlans/UBSan.xctestplan` + `swift test --sanitize=undefined` | Zero first-party `.c/.m/.mm/.cpp` files; covers source-compiled C/ObjC SPM deps (`GRDB`, `cmark-gfm`, `PostHog`). Prebuilt XCFrameworks & Apple system dylibs are opaque. |
| `APPLE-DIAG-011` | Clang Static Analyzer (`xcodebuild analyze`) | `ReaderPodApp`, `ShareExtension` | macOS Xcode toolchain | `diagnostic_runbook` | `manual` | `xcodebuild analyze ...` | Applies to C/ObjC/C++ only; first-party codebase is Swift 6 + Metal. Retained as runbook if C/ObjC bridges are added. |
| `APPLE-DIAG-012` | Malloc Scribble, Guard Edges & Live Malloc Stack Logging | `ReaderPodApp`, `ReaderPodAppTests` | iOS/iPadOS 18+ Sim & Debug Device | `diagnostic_runbook` | `manual` | `ios/TestPlans/DiagnosticDeep.xctestplan` | High overhead; incompatible with ASan/TSan/Guard Malloc; manual deep debugging only. |
| `APPLE-DIAG-013` | NSZombie Objects (`nsZombieEnabled`) | `ReaderPodApp`, `ReaderPodAppTests` | iOS/iPadOS 18+ Sim & Debug Device | `diagnostic_runbook` | `manual` | `ios/TestPlans/DiagnosticDeep.xctestplan` | Zombies never reclaim RAM; prohibited in PR, Release, and Leaks/memory-footprint runs. |
| `APPLE-DIAG-014` | Guard Malloc (`libgmalloc`) | `ReaderPodApp`, `ReaderPodAppTests` | macOS 15+ & iOS 18+ Simulator ONLY | `diagnostic_runbook` | `manual` | Standalone `SIMCTL_CHILD_DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib` | Intentionally `false`/omitted in `DiagnosticDeep.xctestplan` (mutually exclusive with Malloc Scribble/Guard Edges; huge VM page overhead; Simulator/macOS only). |
| `APPLE-DIAG-015` | LLDB Memory Graph, Instruments Leaks & Weak-Ref Retain-Cycle Guards | `ReaderPodCore`, `ReaderPodApp`, `ShareExtension` | macOS 15+, iOS/iPadOS 18+ Sim & Device | `diagnostic_runbook` | `release` | `MemoryLeakTests.swift` (PR) + `xctrace record --template Leaks` (manual) | Core weak-ref tests run on every PR; UIKit/SwiftUI/AVPlayer graph audits run via Xcode Memory Graph / Instruments Leaks. |
| `APPLE-DIAG-016` | Metal API Validation, Shader Validation & GPU Frame Capture | `ReaderPodShaders` (`Dithering.metal`), `ReaderPodApp` | Physical iOS/iPadOS GPU & Apple Silicon macOS | `diagnostic_runbook` | `manual` | `MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1` on GPU hardware | **Scoped strictly to `ReaderPodShaders` (`Dithering.metal`)**. Explicitly `not_applicable` for `ReaderPodCore` and `ShareExtension` (zero Metal code). Software CI Simulator cannot replace physical GPU Shader Validation. |
| `APPLE-DIAG-017` | Release Performance Baseline (`ReleasePerformance.xctestplan`) | `ReaderPodApp`, `ReaderPodUITests` | Physical iPhone/iPad (Release `-O`) | `blocked_no_device` | `release` | `ios/TestPlans/ReleasePerformance.xctestplan` (`ReaderPodReleasePerformance`) | Cloud CI has no tethered iOS hardware; handed off to Gate B `#30`. Sanitizer/Debug/Simulator metrics MUST NEVER serve as Release baselines. |
| `APPLE-DIAG-018` | Physical Device Launch Soak, `.ips` Crash-Delta & MetricKit Telemetry | `ReaderPodApp` | Physical iPhone/iPad | `blocked_no_device` | `release` | `scripts/ios-device-smoke.sh` + `MetricKitDiagnosticsMonitor.swift` + `scripts/release-crash-gate.sh` | Cloud CI has no tethered iPhone/iPad; executed locally on hardware prior to TestFlight/App Store release. |
| `APPLE-DIAG-019` | Future macOS AppKit / Desktop Target | `ReaderPodMacApp` | macOS 15+ (Post-MVP) | `not_applicable` | `manual` | `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread` | macOS UI client is post-MVP (`Issue #1`, `AGENTS.md §1`). Only shared `ReaderPodCore` runs on macOS today. |

### Release stability evidence

For APPLE-DIAG-018 the live query in [release-crash-gate.sh](../../scripts/release-crash-gate.sh) counts starts and reports from `app.readerpod.ios` with an explicit `$is_emulator=false`. An automated simulator run can use the production bundle identifier. Its activity must not turn an otherwise failing release into a pass. The [regression tests](../../scripts/__tests__/test_release_crash_gate.py) exercise both sides of the 99.8% boundary.

The default window is 24 hours. The result estimates stability across reporting builds. A launch without a known app and device flag cannot increase the sample. A possible crash with incomplete attribution or a window with no verified starts returns `NOT_MEASURED`. Check delayed diagnostics and run the physical device checks separately before promotion.

---

## 5. CI & Ruleset `#29108623` Audit

- **Exact 4 Required Status Checks (Preserved 1:1 with `.mergify.yml` and GitHub Ruleset `#29108623`)**:
  1. `Verify Spec Kit integrity, hygiene & SDD traceability`
  2. `SwiftLint Strict Gate (macOS)`
  3. `Backend CI Gate`
  4. `iOS Core & Build Gate`
- **PR Path-Filter & Docs-Only Fast Skip**:
  - `.github/workflows/ios-ci.yml` keeps the Always-Reporting Path-Filter Gate (zero top-level `on.pull_request.paths`). Pure documentation PRs (`**/*.md`, `docs/**/*.md`) still fast-skip macOS runners.
  - `architecture-guard` (Ubuntu) runs `scripts/ios-architecture-guard.sh` (69 rules), `node scripts/test-gate-c-guards.mjs`, `scripts/verify-apple-gates.sh --validate-only`, and `scripts/verify-apple-gates.sh --self-test` (14 fail-closed proofs) on every iOS/governance PR, directly gating `iOS Core & Build Gate`.
  - `swift-package-tests` (`macos-26`) runs `swift test --sanitize=thread` on `ReaderPodCore`, directly gating `iOS Core & Build Gate`.
- **Audit of `ios-ui-tests` (`Run RuntimeAPI Unit & Functional UI Tests (iOS Simulator)`)**:
  - Builds once via `xcodebuild build-for-testing` and runs two isolated `test-without-building` steps under `-testPlan RuntimeAPI` (`mainThreadCheckerEnabled: true`, `MTC_CRASH_ON_REPORT=1`, `testRepetitionMode: none`, skipping noisy Simulator `ReaderPodPerformanceUITests`):
    1. **`ReaderPodAppTests`** (`AppleRuntimeAPIDiagnosticFixtureTests` positive controls + `ReaderPodSnapshotTests`) with **ZERO retries** (`-only-testing:ReaderPodAppTests`, strictly forbidden from enabling `-retry-tests-on-failure`).
    2. **Functional `ReaderPodUITests`** (`-only-testing:ReaderPodUITests` with `-retry-tests-on-failure -test-iterations 2` strictly for hosted Simulator UI hiccups, paired with fail-closed `verify-apple-gates.sh --ci-mode --require-clean-runtime-log` across the ENTIRE combined Attempt 1 + Attempt 2 log so any MTC/TPC/sanitizer/crash fault on attempt 1 still fails closed non-zero and can NEVER be masked by retries).
       The job summary and GitHub warnings list each UI test that **passed only on retry**. A later pass must match the failed suite and method in the same log. A remaining failure blocks the check. Preserve the first attempt's recording when investigating a retry. Verify the app is in front before testing its screen and that a reversible control is hittable before tapping it once.
  - Wired directly into `ios-ci-gate` (`iOS Core & Build Gate`) `needs: [changes, architecture-guard, swift-package-tests, ios-app-build, ios-ui-tests]` so RuntimeAPI regressions block merge under Ruleset `#29108623` without changing required check names; nightly [`.github/workflows/ios-diagnostics-nightly.yml`](../../.github/workflows/ios-diagnostics-nightly.yml) executes full `RuntimeAPI`, `ASan`, `TSan`, and `UBSan` plans (all zero retries) plus `ReaderPodCore` ASan/TSan/UBSan and archives `.xcresult` + runtime logs for 14 days.

---

## 6. Isolated Negative-Probe Verification Runbook (Test Targets Only)

Negative diagnostic fixtures live **exclusively** in test targets (`ReaderPodCoreTests` and `ReaderPodAppTests`) and are statically verified by `scripts/verify-apple-gates.sh` never to exist in production sources (`ios/Apps/` or `ios/Packages/ReaderPodCore/Sources/`).

1. **Static & Fail-Closed Gate Self-Test (Linux or macOS — exits `0` only if all 14 injected negative mutations exit non-zero)**:
   ```bash
   bash scripts/verify-apple-gates.sh --validate-only
   bash scripts/verify-apple-gates.sh --self-test
   ```
2. **Thread Sanitizer (TSan) Real Negative Proof (`macos-26` or local Mac — MUST exit non-zero)**:
   ```bash
   READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=tsan_race \
     swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread --filter AppleDiagnosticsGateFixtureTests
   ```
3. **Address Sanitizer (ASan) Real Negative Proof (`macos-26` or local Mac — MUST exit non-zero)**:
   ```bash
   READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=asan_oob \
     swift test --package-path ios/Packages/ReaderPodCore --sanitize=address --filter AppleDiagnosticsGateFixtureTests
   ```
4. **Main Thread Checker (`RuntimeAPI.xctestplan`) Real Negative Proof (`macos-26` or local Mac — MUST exit non-zero)**:
   ```bash
   TEST_RUNNER_READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=main_thread_ui \
     xcodebuild test \
       -project ios/ReaderPod.xcodeproj \
       -scheme ReaderPodApp \
       -testPlan RuntimeAPI \
       -configuration Debug \
       -destination 'platform=iOS Simulator,name=iPhone 16 Pro' \
       -only-testing:ReaderPodAppTests/AppleRuntimeAPIDiagnosticFixtureTests/testMainThreadCheckerNegativeProbe \
       CODE_SIGNING_ALLOWED=NO
   ```
5. **On-Demand Nightly Proof via GitHub Actions**:
   - Trigger `.github/workflows/ios-diagnostics-nightly.yml` via `workflow_dispatch` with `run_negative_probe_proof: true` to execute all negative probes on `macos-26` and archive `.xcresult` evidence.

---

## 7. Exception Policy

- Zero wildcard suppressions (`*`) are permitted in `docs/governance/apple-diagnostics-gate-registry.json` (`wildcard_suppressions_allowed: false`).
- Every active exception MUST specify `owner`, `reason`, `approved_by`, narrow `scope`, and an ISO-8601 `expires_on` date (`YYYY-MM-DD`).
- `scripts/verify-apple-gates.sh` fails closed (exit non-zero) on any expired exception, missing required field, missing `.xctestplan`, or missing `.xcresult` / required tool in `--ci-mode`.

---

## 8. Official Apple References

- [Diagnosing memory, thread, and crash issues early](https://developer.apple.com/documentation/xcode/diagnosing-memory-thread-and-crash-issues-early)
- [Diagnosing performance issues early](https://developer.apple.com/documentation/xcode/diagnosing-performance-issues-early)
- [Improving code assessment by organizing tests into test plans](https://developer.apple.com/documentation/xcode/organizing-tests-to-improve-feedback)
- [Performance and metrics (XCTest)](https://developer.apple.com/documentation/xcode/performance-and-metrics)
- [MetricKit](https://developer.apple.com/documentation/metrickit)
- [Diagnosing Metal programming issues early](https://developer.apple.com/documentation/metal/diagnosing-metal-programming-issues-early)
- [Adopting Swift 6](https://developer.apple.com/documentation/swift/adoptingswift6)

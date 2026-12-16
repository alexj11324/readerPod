# ReaderPod iOS SwiftUI Performance & Hitch Governance Standard

**Status**: Binding Engineering Standard (`AGENTS.md` D1 + D2 + D7)  
**Scope**: `ios/Apps/ReaderPodApp`, `ios/Apps/ShareExtension`, `ios/Packages/ReaderPodCore`, `ios/UITests`, and `scripts/ios-architecture-guard.sh`  
**Benchmarks**: Apple WWDC Animation Hitches & SwiftUI Demystify Performance (`XCTOSSignpostMetric`, `MetricKit`), Meta CT-Scan, and Uber Mobile Performance Gates.

---

## 1. The 4-Layer Performance Defense

ReaderPod enforces frame smoothness in strict priority order so regressions are prevented by construction, blocked statically in CI, caught quantitatively on simulators, and observed continuously in production:

```text
Layer 1: State & View Architecture      (O(1) indexes, narrow observation, route-derived nav state)
   ↓
Layer 2: Static CI Guard Rules 56–59    (scripts/ios-architecture-guard.sh — < 2s PR gate)
   ↓
Layer 3: XCTOSSignpostMetric Budgets    (ios/UITests/ReaderPodPerformanceUITests.swift)
   ↓
Layer 4: MetricKit + DEBUG Watchdog     (MetricKitDiagnosticsMonitor + MainThreadHitchWatchdog)
```

| Layer | Mechanism | Enforcement Point | What It Catches |
|---|---|---|---|
| **1. State Architecture** | O(1) `@ObservationIgnored` lookup indexes in `ReaderPodAppStore`, container-level scroll tracking, `@State` snapshots, scoped domain stores (Phase 2) | Code design & PR review | Structural O(N) / O(N×M) body recomputations and unnecessary broad view invalidations |
| **2. Static CI Rules 56–59** | `scripts/ios-architecture-guard.sh` (Rules 56–59 alongside Rules 1–55) | Pre-commit hook + `.github/workflows/ios-ci.yml` | Per-cell `ForEach` geometry observers, `UserDefaults` reads in `body`, `ForEach` annotation `.filter`, unguarded `activeReaderDepth` thrash |
| **3. Automated Hitch Budget Tests** | `ReaderPodPerformanceUITests` (`XCTApplicationLaunchMetric`, `scrollingAndDecelerationMetric`, `navigationTransitionMetric`) | Simulator performance runs & release validation | Cold launch slowdowns, Queue/Reader scroll hitches, and Reader↔Author / Queue↔Reader interactive swipe-back stalls |
| **4. Runtime Telemetry & Watchdog** | `MetricKitDiagnosticsMonitor` (`MXMetricPayload.animationMetrics.scrollHitchTimeRatio` + `MXHangDiagnostic` → PostHog) & `#if DEBUG` `MainThreadHitchWatchdog` | Local dev (`OSLog` + `OSSignposter`) & production real devices (PostHog) | Unanticipated real-world main-thread stalls (> 100 ms in DEBUG) and field scroll-hitch/hang regressions |

---

## 2. Explicit Frame-Time & Hitch Budgets

Every interactive surface in ReaderPod (Queue, Inbox, Discover, Search, Article Reader, Author Detail, Sheets) MUST hold the following budgets:

### 2.1 Per-Frame Commit & Render Budget
| Display Refresh Rate | Full Frame Budget | Target Main-Thread Commit Budget | Notes |
|---|---|---|---|
| **60 Hz** (standard iPhone / iPad) | `< 16.67 ms` | `< 10.0 ms` | Leaves ≥ 6.6 ms for Core Animation render server & GPU composite |
| **120 Hz ProMotion** (iPhone Pro / iPad Pro) | `< 8.33 ms` | `< 5.0 ms` | Interactive scroll & left-edge swipe-back run at 120 fps |

### 2.2 Scroll & Navigation Transition Hitch Time Ratio (`ms/s`)
Measured via `XCTOSSignpostMetric.scrollingAndDecelerationMetric`, `XCTOSSignpostMetric.navigationTransitionMetric`, and production `MXAnimationMetric.scrollHitchTimeRatio`:

| Band | Hitch Time Ratio | Status & Action |
|---|---|---|
| **Green (Target)** | **`< 5 ms/s`** | Meets Apple HIG fluid animation standard; safe to merge/ship |
| **Warning** | **`5–10 ms/s`** | Requires Instruments *Animation Hitches* trace & root-cause follow-up before release promotion |
| **Fail (Blocker)** | **`> 10 ms/s`** | **CI fail / release blocker**; must fix before merging or expanding phased rollout |

### 2.3 Main-Thread Stall & Hang Thresholds
| Signal | Source | Threshold | Action |
|---|---|---|---|
| **DEBUG Main-Thread Watchdog** | `MainThreadHitchWatchdog` (`#if DEBUG`, 50 ms `.utility` timer + `ContinuousClock`, auto-paused in background) | **`> 100 ms`** (`warning` > 100 ms, `fault` ≥ 250 ms; throttled ≤ 1 log / 2 s) | Emits `os.Logger` diagnostic + `OSSignposter` `MainThreadHitch` signpost visible in Xcode Console & Instruments |
| **Field Scroll Hitch Regression** | `MetricKitDiagnosticsMonitor` (`MXMetricPayload.animationMetrics`) | **`≥ 10 ms/s`** (`scroll_hitch_budget_status == "exceeded"`) | Emits `os.Logger.warning` + PostHog `ios_metrickit_diagnostic` (`diagnostic_kind: "scroll_hitch_regression"`) alongside `ios_metrickit_metrics` |
| **Field Hang Diagnostic** | `MetricKitDiagnosticsMonitor` (`MXHangDiagnostic` + `applicationResponsivenessMetrics`) | **`≥ 250 ms`** microhang / **`≥ 1,000 ms`** hang | Emits `os.Logger.warning` + PostHog `ios_metrickit_diagnostic` (`diagnostic_kind: "hang"`) |

---

## 3. Forbidden Patterns & Sanctioned Replacements

Rules 56–59 in `scripts/ios-architecture-guard.sh` permanently enforce the highest-severity hitch patterns uncovered during ReaderPod profiling:

| CI Rule | Forbidden Pattern | Why It Causes Hitches | Sanctioned Replacement |
|---|---|---|---|
| **Rule 56** (`NO_PER_CELL_GEOMETRY_IN_FOREACH`) | `.onGeometryChange(...)` or `GeometryReader { ... }` inside a scrolling `ForEach` row/block | Fires dozens of `@MainActor` geometry + `@State` mutations per frame during scroll and interactive swipe-back, causing layout feedback loops | Attach container-level `.onScrollTargetVisibilityChange(idType:)` + `.scrollTargetLayout()` or `.onScrollGeometryChange` on the parent `ScrollView` / `LazyVStack` (non-scrolling ≤ 4 item controls may only opt out with `// guard:allow-foreach-geometry`; never allowed in `ArticleReaderView.swift` or `AuthorDetailView.swift`) |
| **Rule 57** (`NO_USERDEFAULTS_IN_SWIFTUI_BODY`) | Synchronous `UserDefaults.standard` reads (or disk I/O) directly inside `var body: some View` or `@ViewBuilder` properties | Acquires plist locks / performs main-thread I/O on every SwiftUI body re-evaluation | Snapshot preferences into `@State` during `.onAppear` / `.task` or expose them from an `@Observable` store backed by GRDB / bounded disk cache |
| **Rule 58** (`NO_ANNOTATION_FILTER_IN_FOREACH`) | `store.annotations(for: item.id).filter { ... }` or repeated O(N) scans (`store.items.contains`, allocating full `DiscoverCardItem`s) inside `ForEach` | Triggers O(blocks × annotations) or O(rows × items) linear scans and heap allocations on every render tick | Use O(1) indexed accessors on the store (`store.annotations(for:locatorID:)`, `store.annotationCount(for:)`, `store.hasAnnotations(for:)`, `store.isCanonicalURLSaved(_:)`) or pre-group via `Dictionary(grouping:by:)` outside `ForEach` |
| **Rule 59** (`NO_UNGUARDED_READER_DEPTH_THRASH`) | Unconditionally decrementing `store.activeReaderDepth` in `ArticleReaderView.onDisappear` when pushing child routes (`AuthorDetailView`, `pushedSimilarArticle`) | Causes `activeReaderDepth` to bounce `1 → 0 → 1` mid-transition, invalidating root `AdaptiveRootView` / `MainTabView` chrome during push & interactive swipe-back | Guard `activeReaderDepth` transitions when child destinations (`isShowingAuthorDetail`, `pushedSimilarArticle`) are active, and migrate toward route-derived navigation stack depth |

---

## 4. Automated Verification Workflow

Run these non-interactive checks before merging any SwiftUI, navigation, or store change:

```bash
# 1. Static architecture, HIG & SwiftUI performance guard (59 rules)
bash scripts/ios-architecture-guard.sh

# 2. Swift 6 strict concurrency + Thread Sanitizer on ReaderPodCore
swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread

# 3. Compile App + UI Performance Tests under Swift 6 strict concurrency (warnings-as-errors)
xcodebuild -project ios/ReaderPod.xcodeproj \
  -scheme ReaderPodApp \
  -destination 'generic/platform=iOS Simulator' \
  -configuration Debug \
  CODE_SIGNING_ALLOWED=NO \
  build-for-testing

# 4. Measure the Reader on an approved physical iPhone, when assigned.
# Use a dedicated QA account with the synthetic Queue item already visible,
# signed in, and the intended language mode selected before launch.
: "${READERPOD_PERF_DEVICE_ID:?approved physical destination required}"
: "${READERPOD_PERF_QUEUE_TITLE:?synthetic Queue title required}"
: "${READERPOD_PERF_BODY:?synthetic visible prose marker required}"
: "${READERPOD_PERF_REVEALED_BODY:?distinct synthetic prose marker just below the starting viewport required}"
: "${READERPOD_PERF_TRANSLATED_BODY:?adjacent localized synthetic prose marker required}"
case "${READERPOD_PERF_MODE:-}" in
  original|bilingual) ;;
  *) echo "Set READERPOD_PERF_MODE to original or bilingual" >&2; exit 2 ;;
esac
: "${READERPOD_PERF_DERIVED_DATA:?managed worktree-local DerivedData required}"
: "${READERPOD_PERF_XCRESULT:?unique retained result path required}"
case "${READERPOD_PERF_GESTURE:-}" in
  slow|fast) ;;
  *) echo "Set READERPOD_PERF_GESTURE to slow or fast" >&2; exit 2 ;;
esac
# Use the installed repository-standard XcodeGen in this dedicated worktree.
(cd ios && xcodegen generate) || exit $?
TEST_RUNNER_READERPOD_PERF_QUEUE_TITLE="$READERPOD_PERF_QUEUE_TITLE" \
TEST_RUNNER_READERPOD_PERF_BODY="$READERPOD_PERF_BODY" \
TEST_RUNNER_READERPOD_PERF_REVEALED_BODY="$READERPOD_PERF_REVEALED_BODY" \
TEST_RUNNER_READERPOD_PERF_GESTURE="$READERPOD_PERF_GESTURE" \
TEST_RUNNER_READERPOD_PERF_MODE="$READERPOD_PERF_MODE" \
TEST_RUNNER_READERPOD_PERF_TRANSLATED_BODY="$READERPOD_PERF_TRANSLATED_BODY" \
xcodebuild -project ios/ReaderPod.xcodeproj \
  -scheme ReaderPodReleasePerformance -testPlan ReleasePerformance \
  -configuration Release -destination "platform=iOS,id=$READERPOD_PERF_DEVICE_ID" \
  -derivedDataPath "$READERPOD_PERF_DERIVED_DATA" -resultBundlePath "$READERPOD_PERF_XCRESULT" \
  -parallel-testing-enabled NO \
  -only-testing:ReaderPodUITests/ReaderPodPerformanceUITests/testReaderScrollAndDecelerationPerformance \
  test
```

The hitch selector opens the matching synthetic item from the regular Queue.
It must reach the article's own scroll surface and see expected rendered prose
before measuring; the DEBUG acceptance route is not active in Release. Run
`slow` (continuous finger-down drag) and `fast` (fling/deceleration) in separate
result bundles on the same build, hardware, content and reading mode. A gesture
is measured only after the same interaction displaces the starting marker or
reveals a distinct, previously offscreen prose marker, and the fixture returns
to its starting prose. A missing accessibility frame alone is not movement.
Keep the original XCTest metrics and do not interpret them as a per-phase trace
without separate profiling. For paired
Original and prepared Bilingual results, use the same fixture and put the localized
sentinel in the matching passage next to the starting prose. Original must not
show it in the starting viewport; Bilingual must visibly show it. Each timed
iteration verifies the same Reader start (within 12 points) and mode outside
Apple’s measurement window. If either drifts, the test fails and its metrics
must be discarded. Separately verify position restoration before comparing
performance. For an accepted comparison,
record the actual build, hardware, content, reading mode, hitch metrics and result
bundle. Keep hardware and fixture fixed across the comparison. Record functional
anchor restoration separately (for example, the same section after an Appearance
relayout). A section match is not evidence of smooth scrolling. Do not use
someone's normal library or treat a Simulator result as physical performance.

From each finalized result bundle, identify the Reader selector with
`xcrun xcresulttool get test-results tests --path "$READERPOD_PERF_XCRESULT"`.
Read raw measurements using that result's exact test identifier:

```bash
xcrun xcresulttool get test-results metrics --path "$READERPOD_PERF_XCRESULT" \
  --test-id "$READERPOD_PERF_TEST_IDENTIFIER"
```

Retain the raw metric names, units and individual measurements with the
matching result. An XCTest pass without the expected hitch measurements
does not establish scroll performance.

Covered automated tests in `ios/UITests/ReaderPodPerformanceUITests.swift`:
1. `testApplicationColdLaunchPerformance` (`XCTApplicationLaunchMetric`)
2. `testQueueScrollAndDecelerationPerformance` (`XCTOSSignpostMetric.scrollingAndDecelerationMetric`)
3. `testReaderScrollAndDecelerationPerformance` (`XCTOSSignpostMetric.scrollingAndDecelerationMetric`)
4. `testReaderToAuthorPushAndInteractiveSwipeBackPerformance` (`XCTOSSignpostMetric.navigationTransitionMetric`)
5. `testQueueToReaderPushAndInteractiveSwipeBackPerformance` (`XCTOSSignpostMetric.navigationTransitionMetric`)

---

## 5. Phase 2 Roadmap: Splitting `ReaderPodAppStore` (3,131 Lines) into Scoped Domain Stores

### Problem Statement
`ios/Apps/ReaderPodApp/Features/Library/ReaderPodAppStore.swift` currently spans **3,131 lines** and combines library CRUD, queue filtering/sorting, Discover feed hydration, audio playback, reading appearance, translation preferences, Folio threads, modal sheet routing, and cloud/GRDB persistence inside a single `@Observable` object. Even with `@Observable` property-level tracking, a single monolithic store encourages passing the entire store into leaf views, blurs mutation ownership, complicates isolated testing, and increases the blast radius of any cross-cutting state update (such as audio playback ticks or background cloud refreshes).

### Target Domain Store Topology
Split `ReaderPodAppStore` incrementally into four narrowly scoped `@MainActor @Observable` domain stores injected via SwiftUI `.environment(...)`, leaving only a thin root coordinator for cross-tab/modal orchestration:

| Scoped Store | Owned State & Responsibilities | Primary Consumers | Primary Performance Win |
|---|---|---|---|
| **`LibraryStore`** | `items`, `subscriptions`, `annotations`, O(1) `savedCanonicalURLKeys` / `annotationsByItemAndLocator` indexes, `queueSort`, `queueFilter`, `inboxFilter`, `previewStyle`, `undoSnapshot`, `artworkRevision`, GRDB & offline import sync | `QueueListView`, `InboxListView`, `ArchiveListView`, `LibrarySearchView`, `SubscriptionsView` | Isolates library mutations & O(1) index invalidation from Discover & Audio |
| **`DiscoverStore`** | `discoverCatalog`, `liveDiscoverSections`, `discoverRankingEngine`, `isLoadingDiscover`, `discoverErrorMessage`, `personalizationEnabled`, `dismissedDiscoverTargets`, `lastDismissedTarget`, `shuffleSeed` | `DiscoverView`, `DiscoverCardViews`, `DiscoverWritersAndFeedDetailView`, `AuthorDetailView` | Prevents live Discover feed refreshes & personalization toggles from invalidating Queue or active Reader subtrees |
| **`AudioPlaybackStore`** | Owns `AudioPlayerController` session state (`hasActiveSession`, `activeItem`, `activeLocatorID`, `isPlaying`, high-frequency `tickState`, `isExpandedPlayerPresented`), playback queue & lock-screen commands | `AudioMiniPlayerView`, `FullAudioPlayerSheet`, active paragraph highlight inside `ArticleReaderView` | Isolates high-frequency playback timer ticks so scrolling lists and inactive paragraphs perform zero body recomputations |
| **`ReaderSessionStore`** | `appearance`, `languagePreferences`, `folioThreads`, `lastReadTimestamps`, `pendingJumpLocatorID`, route-derived `activeReaderDepth`, active translation lifecycle coordination | `ArticleReaderView`, `AppearanceSheetView`, `FolioSheetView`, `AdaptiveRootView` | Decouples reader typography, translation state, and navigation depth from library & feed mutations |

### Incremental Strangler Migration Plan (Zero Big-Bang Rewrite)
1. **Slice 2.1 — Extract `AudioPlaybackStore`**: Wrap `AudioPlayerController` as an independent environment store (highest update frequency, cleanest boundary). Keep `store.audioPlayer` as a temporary forwarding property until all call sites read `@Environment(AudioPlaybackStore.self)`.
2. **Slice 2.2 — Extract `DiscoverStore`**: Move `discoverCatalog`, `liveDiscoverSections`, ranking/personalization state, and Discover fetch orchestration out of `ReaderPodAppStore`. Update Discover views to consume `DiscoverStore` + read-only O(1) saved-status queries from `LibraryStore`.
3. **Slice 2.3 — Extract `ReaderSessionStore`**: Move `appearance`, `languagePreferences`, `folioThreads`, `pendingJumpLocatorID`, and route-derived navigation depth out of `ReaderPodAppStore`. Eliminate manual `activeReaderDepth += 1 / -= 1` bookkeeping in favor of typed navigation path inspection.
4. **Slice 2.4 — Finalize `LibraryStore` & Thin Root Coordinator**: Rename the remaining library/persistence core to `LibraryStore` and keep root sheet/cover routing (`isPresentingProfileSheet`, `isPresentingProPaywall`, etc.) in a lightweight `AppNavigationCoordinator`.

### Exit Criteria per Phase 2 PR
- `bash scripts/ios-architecture-guard.sh` reports **0 violations** across all rules.
- `swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread` passes with **0 data races**.
- `ReaderPodPerformanceUITests` remains within `< 5 ms/s` target hitch budget across cold launch, Queue/Reader scroll, and Reader↔Author / Queue↔Reader interactive swipe-back.
- Zero `MainThreadHitchWatchdog` warnings (`> 100 ms`) during a 60-second manual scroll & swipe-back soak on iPhone Simulator / device.

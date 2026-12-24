# ReaderPod iOS Testing Best Practices

**Status**: Engineering Standard (`AGENTS.md` D1, D2, D7, D8)  
**Scope**: `ios/Packages/ReaderPodCore/Tests/`, `ios/Tests/`, `ios/UITests/`, `scripts/ios-*.sh`, and `.github/workflows/ios-ci.yml`

This guide documents ReaderPod's four core iOS testing practices designed to keep feedback loops fast, prevent brittle test failures during legitimate improvements, and make visual regressions impossible to miss in code review.

---

## 1. Invariant-First Assertions

Tests MUST lock **user-facing behavioral contracts**, not accidental internal formulas or implementation magic numbers. When an algorithm legitimately improves (for example, calibrating CJK line height to match Apple Books / WeRead instead of blindly stacking `+2pt`), invariant-first tests stay green while real regressions fail immediately.

### Good vs. Brittle Examples

| Area | Brittle (Anti-Pattern) | Invariant-First (Standard) |
|---|---|---|
| **Reader Typography** | `XCTAssertGreaterThan(settings.opticalChineseLineSpacing, settings.lineSpacing)` (locks a legacy `+2pt` stacking formula that broke paragraph hierarchy) | Assert `targetLineHeight / opticalBodySize` stays within the editorial range (`1.55...1.75`), increases monotonically with `fontSize` and `lineSpacing`, and preserves `paragraphSpacing >= estimatedInterLineGap * 1.75`. |
| **Layout & Frames** | Hardcoding `XCTAssertEqual(height, 412.5)` for a dynamic prose view | Assert `measuredHeight >= lastLayoutFragment.maxY`, `measuredHeight >= coreTextHeight`, and zero clipped trailing text (`TextKit2NativeReaderTests`). |
| **Localized UI Copy** | Matching exact English copy strings in unit/UI tests | Assert domain enums, stable `accessibilityIdentifier`s decoupled from localization, and structural state transitions (`AGENTS.md` D2). |
| **Timing & Async** | `sleep(1)` or `Task.sleep(for: .seconds(1))` | Inject deterministic clocks/executors, await explicit state conditions, and keep `ReaderPodCore` suites TSan-clean (`--sanitize=thread`). |
| **Smoke Assertions** | Bare `XCTAssertNotNil(result)` with no behavioral check | Assert concrete invariants: non-empty domain fields, idempotency, ordering, round-trip persistence, and fail-closed error states. |

### Authoring Checklist
- Prefer **monotonicity, bounds, ordering, idempotency, and round-trip invariants** over hard-coded intermediate arithmetic.
- Use seeded deterministic property tests (zero `Math.random` / unseeded randomness) for wide parameter spaces such as `(fontSize ∈ 14...28, lineSpacing ∈ 2...16, isCJK ∈ [false, true])`.
- Never weaken or delete a real regression guard to make a test pass — replace brittle formula checks with stronger user-visible contracts.

---

## 2. Local affected tests

While editing, run `python3 scripts/reader-test-impact.py --local` with one iOS simulator open. It selects individual package, app and functional UI checks and verifies the recorded results. See [local reader checks](../testing/reader-regressions.md) for choosing a simulator and reviewing indirect dependencies.

Use `scripts/ios-affected-tests.sh` for a wider package and app suite search, including file overrides and JSON output.

### Common Commands

```bash
# 1. Preview affected symbols, ReaderPodCore suites, and ReaderPodAppTests filters (vs origin/main)
bash scripts/ios-affected-tests.sh --list

# 2. Execute all affected ReaderPodCore + ReaderPodAppTests locally (uses scripts/readerpod-xcodebuild.sh)
bash scripts/ios-affected-tests.sh --run

# 3. Inspect affected tests for specific files without needing a git diff
bash scripts/ios-affected-tests.sh --files ios/Apps/ReaderPodApp/Features/Reader/ReaderModels.swift --list

# 4. Machine-readable JSON output for automation/scripting
bash scripts/ios-affected-tests.sh --base origin/main --json
```

### How It Works
- Scans changed `.swift` files under `ios/` against `--base` (default `origin/main` if present, else `HEAD~1`), extracting touched declarations and meaningful domain symbols while filtering noisy generic tokens.
- Always includes directly modified test classes/suites (`XCTestCase` subclasses and Swift Testing `@Suite` types).
- Reverse-scans `ios/Tests/` and `ios/Packages/ReaderPodCore/Tests/` for word-boundary references and explains **which symbol triggered each selected test**.
- Fails closed on any test failure during `--run`.

---

## 3. Golden Snapshot Recording & Visual Diff Review (`scripts/ios-update-snapshots.sh`)

`ios/Tests/ReaderPodSnapshotTests.swift` renders critical SwiftUI surfaces at `@2x` (`393x852` iPhone 16 Pro and `820x1180` iPad across Light, Dark, and Dynamic Type `AX3` traits), asserting non-collapsed dimensions, non-blank luminance variance (`> 4.0`), and perceptual pixel diff (`<= 1.00%`, RGB channel threshold `8`) against committed golden PNGs in `ios/Tests/__Snapshots__/`.

Always use `scripts/ios-update-snapshots.sh` rather than invoking bare `xcodebuild` when updating golden baselines:

### Common Commands

```bash
# Re-record ONE targeted snapshot test and generate BEFORE | AFTER | DIFF strips + PR Markdown
bash scripts/ios-update-snapshots.sh \
  --filter ReaderPodSnapshotTests/testPaywallPreviewHandoffSectionSnapshot

# Re-record the full snapshot test class on an explicit booted Simulator UDID
bash scripts/ios-update-snapshots.sh \
  --filter ReaderPodSnapshotTests \
  --sim-udid <BOOTED_SIM_UDID>

# Diff-only mode: generate visual strips & PR summary for currently modified/new PNGs (no xcodebuild)
bash scripts/ios-update-snapshots.sh --diff-only --base origin/main
```

### What the Workflow Guarantees
1. **Worktree-Safe Recording**: Runs `scripts/readerpod-xcodebuild.sh` on a deterministic already-booted iPhone Simulator with `RECORD_SNAPSHOTS=1`, `TEST_RUNNER_RECORD_SNAPSHOTS=1`, and `READERPOD_PREFIX_MAPPING=NO` (keeping LLVM CAS active while letting `#filePath` resolve to `<worktree>/ios/Tests/__Snapshots__/` instead of `/^readerpod`).
2. **Fail-Closed Execution**: If any snapshot test fails during `--filter`, the script exits non-zero immediately without emitting a review report.
3. **Zero-Dependency Visual Diff Strips**: Writes side-by-side `<name>.review.png` composites into `/tmp/readerpod-snapshot-review/` (never polluting the git worktree):
   - **Modified golden**: 3-panel **`BEFORE | AFTER | DIFF`** strip with crisp 4px dark dividers and magenta highlights on changed pixels (vivid magenta for perceptual `Δ > 8`, soft magenta for subtle `1–8` subpixel changes, coral-magenta for dimension mismatches).
   - **Added golden**: 2-panel **`NEW | AFTER`** strip.
   - **Deleted golden**: 2-panel **`BEFORE | DELETED`** strip.
   - Uses Pillow when installed and automatically falls back to a built-in pure-Python stdlib PNG codec (`zlib`/`struct`) on machines/CI runners without Pillow.
4. **Ready-to-Paste PR Review Summary**: Emits `/tmp/readerpod-snapshot-review/snapshot-review.md` (Markdown table with dimensions, exact `diff_percent`, perceptual `diff_percent (Δ>8)`, `max_channel_delta`, and strip paths) plus `snapshot-review.json`.

### Reviewer Sign-Off Rules
- Paste `snapshot-review.md` into the PR description whenever golden PNGs under `ios/Tests/__Snapshots__/` change.
- Inspect every `.review.png` strip to confirm every magenta highlight reflects an intentional visual or typography change (zero clipping, blank frames, or unintended trait regressions).
- Pair snapshot diffs with independent visual verification against Figma (`JS5EViwJvH8J0uUVNWff23`) for UI PRs (`AGENTS.md` D8).

---

## 4. CI Fast-Fail Sharding (`.github/workflows/ios-ci.yml`)

ReaderPod compiles the `ReaderPodApp`, `ShareExtension`, and `RuntimeAPI` `.xctestproducts` bundle **once** on `macos-26` (arm64 Simulator + LLVM CAS) and fans out unit tests and pure UI shards in parallel:

```text
Detect iOS Changes (changes)
  ├── SwiftUI Layout-Stability & Architecture Guard (architecture-guard, ubuntu-latest)
  ├── ReaderPodCore Swift Package Tests (swift-package-tests, TSan, macos-26)
  └── Build ReaderPodApp & RuntimeAPI Test Bundle (ios-app-build, arm64 + LLVM CAS, macos-26)
        ├── Run App Unit Tests (Fast-Fail)               [ios-app-unit-tests, 10m timeout, 0 retries]
        │     └── Single-pass ReaderPodAppTests + verify-focused-tests.py on PR-affected cases + runtime diagnostics
        ├── Run RuntimeAPI UI Tests (feature-ui)         [ios-ui-tests, 20m timeout]
        │     └── AuthorIdentity, SpotlightSettings, remaining Acceptance/LayoutStability + new ios/UITests/* catch-all
        ├── Run RuntimeAPI UI Tests (acceptance-ui)      [ios-ui-tests, 20m timeout]
        │     └── ReaderPodAcceptanceUITests (Pages 01–07 & Queue hints)
        ├── Run RuntimeAPI UI Tests (layout-stability-ui) [ios-ui-tests, 20m timeout]
        │     └── ReaderPodLayoutStabilityUITests (handoff, retry/empty, queue & reader layout/translate/reopen stability)
        └── Run RuntimeAPI UI Tests (accessibility-fuzz-ui) [ios-ui-tests, 20m timeout]
              └── ReaderPodAccessibilityAndFuzzUITests + ReaderPodNativeReaderUITests
                    ↓
              iOS Core & Build Gate (ios-ci-gate — Required Status Check)
```

### Why This Architecture Matters
- **Single-pass app unit + focused verification**. `ios-app-unit-tests` runs the complete `ReaderPodAppTests` suite once with zero retries (eliminating duplicate Simulator app-host launches), then audits the full runtime log and verifies up to eight directly affected PR cases against that exact `.xcresult` bundle (`scripts/verify-focused-tests.py`). Run the [local reader checks](../testing/reader-regressions.md) before pushing.
- **Simulator preparation**. All five simulator jobs start booting during download. Once the slimmed `.xctestproducts.tar.zst` archive arrives, each runner stream-unpacks it atomically while waiting for the simulator and checking supported Xcode options concurrently. Every prerequisite must succeed before testing. The ten-minute app job limit includes preparation, single-pass execution, verification, uploads and runner cleanup. A [run that expired after upload](https://github.com/alexj11324/readerPod/actions/runs/50760233407/job/156641209890) still requires a successful check.
- **4 Balanced Parallel UI Shards**: `feature-ui` (fail-closed catch-all), `acceptance-ui`, `layout-stability-ui`, and `accessibility-fuzz-ui` run concurrently with `ios-app-unit-tests` (5 parallel macOS jobs), balancing test runtime to ~7.3–7.8m per shard and keeping every UI job well below the 20m timeout ceiling.
- **Fail-Closed Coverage & Runtime Diagnostics**: Every shard enforces `Executed [1-9][0-9]* tests?` (preventing silent zero-test green runs), rejects accidental execution of `ReaderPodPerformanceUITests` inside PR shards, and runs `scripts/verify-apple-gates.sh --ci-mode` to audit `.xcresult` bundles and Main Thread Checker / Thread Performance Checker logs.
- **Docs-Only Fast-Skip**: Pure documentation PRs skip macOS runners via the always-reporting `ios-ci-gate` without stalling Required Status Checks (`AGENTS.md` D7).

---

## 5. Recommended Local Pre-Push Verification Loop

```bash
# 1. Static architecture & HIG guards (< 2s)
bash scripts/ios-architecture-guard.sh

# 2. Core package tests with Thread Sanitizer
swift test --package-path ios/Packages/ReaderPodCore --sanitize=thread

# 3. Check affected package, app and functional UI methods on the booted simulator
python3 scripts/reader-test-impact.py --local

# 4. If UI/snapshot tests changed, record & visually review golden diffs
bash scripts/ios-update-snapshots.sh --filter ReaderPodSnapshotTests/<TestMethod>
```

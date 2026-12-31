# Checking reader changes before review

A reader should see the last line of each paragraph, keep every character when changing fonts, and get more room when moving the spacing control up. The control value and an optical adjustment have different meanings. Comparing them to one another broke the older mixed-script test when [#759](https://github.com/alexj11324/readerPod/pull/759) changed how the app accounts for font height.

For layout changes, vary one control at a time and include large text, narrow widths, Latin and CJK fonts, mixed text and a short last line. Check visible bounds with the actual text layout. When a spacing range is specified, include its endpoints and allow the supported maximum to plateau. Keep the reasoning for numerical limits next to the test or in the specification.

The old mixed-script case set spacing to one third of the font size. Substituting that same value for the reader's choice made the control inert and still passed the case. [The app tests](../../ios/Tests/ReaderPodSnapshotTests.swift) now hold spacing steady while changing font size, then exercise all 15 spacing choices at each of the 15 supported sizes. They also measure wrapped paragraphs and translated headings at compact, default and wide spacing. If either control changes its range, include the new endpoints in this check.

## Before opening a PR

Fetch the current base, then run the same comparison as the iOS change-detection job.

```sh
git fetch origin main
python3 scripts/reader-test-impact.py --base origin/main
python3 scripts/__tests__/test_reader_test_impact.py
```

Some Worker tests also read files in the iOS tree. Even an iOS-only PR runs those files on Linux before building the simulator app. To run this check locally with Node 22.15 or newer, use

```sh
npm --prefix infra ci --ignore-scripts --no-audit --no-fund
(cd infra && npm exec --yes --package=bun@1.3.8 --call 'cd marketing && bun install --frozen-lockfile && bun audit --audit-level=high')
npm --prefix infra run build:marketing
python3 scripts/reader-test-impact.py --service-tests
```

This scan covers literal paths in Worker test files. The full Worker suite still covers indirect references. Keep behavior checks in the app. For example, opening an original or bilingual article must show the option to expand a summary and leave the card closed, regardless of how Swift declares the initial state.

## Run the affected tests on a Mac

Use the same [worktree and build cache](../architecture/xcode-worktree-cache.md) while iterating. Open an iPhone or iPad simulator, then run

```sh
python3 scripts/reader-test-impact.py --local
```

Package-only changes need no simulator. For app or UI checks, `--local` requires exactly one available, booted iOS simulator. If several are running, choose one by its ID from `xcrun simctl list devices booted`.

```sh
python3 scripts/reader-test-impact.py --base origin/main \
  --destination "platform=iOS Simulator,id=$SIM_UDID"
```

Both commands compare the working tree, including uncommitted Swift files, to the common ancestor with `origin/main`. Set `--base` to compare with another revision. Omit both execution options for a preview. Only a preview accepts `--head <revision>`.

The local run uses the locked package versions and checks the Swift test reports under Thread Sanitizer. App and functional UI tests share one Debug build and one simulator through the repository wrapper. Open the printed `.xcresult` in `DerivedData/TestResults/` for details. A local run fails if nothing matches or a requested test is missing or skipped. An interrupted build also fails. If the wrapper cannot establish which simulator or build directory another process uses, wait until the competing build finishes.

Xcode can silently omit Swift Testing methods when a filter lacks `()` or a label such as `(signal:)`. The selector includes those signatures for app tests. The verifier requires a passing result for each selected method and checks the reported argument rows. When changing the input set, compare the expected cases with those rows. The separate performance plan and full CI suites still apply.

The selector finds edited methods, changes to Swift Testing arguments and older cases that reference edited declarations. For UI tests, it also looks for accessibility identifiers from both versions of edited files, including fixed prefixes and references in directly called helpers. It includes tests that read a changed file via `loadAppSource(relativePath:)` or `appendingPathComponent`. A path may be a literal, a local constant or a static constant. For example, the paragraph sizing change in [#780](https://github.com/alexj11324/readerPod/pull/780) affects both the scroll performance and audio follow checks through the same file.

Common single-word names need a type reference to reduce false matches. A source scan can miss indirect calls, dynamically assembled paths, generated cases, unusual declarations or wrappers. Check those separately and keep the complete suite. For example, a change to a typography helper used through an appearance setting can affect views that never name the helper.

## At review

- A required UI action must fail if its control never appears. Wait for the intended article, perform the action and verify the result. In the [Discover retry](https://github.com/alexj11324/readerPod/actions/runs/50768949505/job/156673397630) a missing menu let the old test finish without a tap. The preflight flags edited UI tests that use `waitForExistence` with no assertion at method level. It also flags simple conditional waits, ignored wait results and unchecked flags used to skip an action. An earlier assertion can succeed while a later branch never runs. In [one run of the former checks](https://github.com/alexj11324/readerPod/actions/runs/50777248959/job/156699472893), the Queue menu opened with import disabled and a translated title appeared above a loading failure. Neither check reached its intended action. Set up each required state explicitly. Review fallbacks, helpers, and indirect conditions by hand. The hint alone cannot reject a change.
- A direct comparison of optical Chinese spacing with the raw control, an introduced skip, or removing an expectation without adding any replacement check fails preflight.
- Rewording a literal failure message still selects the edited test for execution. It cannot replace a deleted check. The comparison keeps the expected text, including spaces, and any numerical tolerance. If the argument roles are ambiguous, review the full expression. Adding a message to an unconditional pass does not make it evidence.
- When changing an existing Swift expectation, describe what a reader would have noticed before and after. Include a line beginning with **Reader impact —**. Use one `Regression check — Suite/testMethod` line per affected test. For a move or rename use `Regression check — OldSuite/testOld -> NewSuite/testNew`. Standalone tests use just their function name. Copy these names from the comparison report. Explain why each replacement protects the previous behavior or the deliberately revised requirement.
- An edited test that reads Swift source prompts review. Reserve structural checks for architecture boundaries. For a visual requirement, exercise the view with varied inputs and verify the result. The warning by itself does not block a change.
- A reviewer must verify that the new assertion covers the same risk. A script can check that a named assertion exists and changed. It cannot prove that it is sufficient.
- For a deliberate image update, reproduce the old and new states on the same simulator, OS, font settings and locale. Use `RECORD_SNAPSHOTS=1` only for the intentional recording run, inspect the diff, then check again with recording off. For tracked PNGs in `ios/Tests/__Snapshots__/` include distinct **Before —** and **After —** image links in the PR. A missing reference permits only the existing render checks. It gives no pixel comparison.
- The simulator runs the complete `ReaderPodAppTests` suite once against the shared compiled products with zero retries, and then verifies up to eight selected directly affected XCTest cases against that exact Xcode result bundle (`verify-focused-tests.py`). Existing affected cases take precedence over new ones. Each selected case must have exactly one passing result in the Xcode result bundle, with its own target, suite and method. The console log can interleave messages with test names, as happened in [#816](https://github.com/alexj11324/readerPod/actions/runs/50720959746/attempts/1). Runtime diagnostics in the log still fail this step. The regular package and simulator checks remain authoritative, including cases outside the selection.

The original PR supplies the description. If the only omission was a missing note, edit the description and rerun the failed jobs. The detection job reads the updated text on a rerun. Merge-queue builds repeat the code checks using the combined tree. The queue generates its own description.

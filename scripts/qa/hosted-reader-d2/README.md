# Supplemental simulator-only D2 evidence

One bounded QA-only branch, no main push, no change to the existing PRs or their
four required gates. GitHub standard macOS runner for the public repository
(no larger runner, credentials, deployment, release, or physical device). The single
matrix case checks out its original independently reviewed full commit, uses
the existing RuntimeAPI plan, creates exactly one normal hosted test build
and selects a real **iPad** simulator with Chinese (Simplified), China region,
dark appearance and accessibility size 3. No alternate destination and no
retry. Runtime settings must be asserted in the actual native UIKit host.

The existing #1102 tests verify late saved position/accepted-body and edition
isolation using the original native fixtures; the existing real reopen/first
swipe UI test supplies its metrics and screenshot. #1103 executes the original
admission, localization and native view attachment tests. The one independently
reviewed Swift proof is copied into the ephemeral unit test target after checking
the precise original source tree; the original production source and existing
test files must remain unmodified. Thus this is a supplemental test-only overlay
of exact app source, not a claim that the entire test bundle is byte-identical
to the previous PR artifact.

The iPad's operating system is set by the hosted environment, not a resized
iPhone. Existing snapshot test per-view trait overrides are still component
renderings and are not full-device screenshots; distinguish their scope when
reporting. The same workflow does not rerun English/iPhone; the original green
required jobs and existing EN iPhone evidence stay separate. A nonzero result,
missing probe, locale/device mismatch, diagnostic issue or missing selected
test is not acceptance. Keep only short-lived raw results and inspect the
actual attachments independently before any final verdict.

Public standard hosted runners are free: https://docs.github.com/en/actions/concepts/billing-and-usage .
The one-time branch trigger avoids adding a workflow to default main solely
for manual dispatch. It must be independently reviewed before its only push,
and must not be merged, used for release, or rerun to hide a failure.

The first hosted attempt (run 53081329892) stopped before any simulator
activity: system Bash 3.2 rejects empty arrays under nounset in the unchanged
Apple diagnostic gate. The supplemental workflow now selects a modern Bash
from Homebrew on the ephemeral runner and keeps both validation and negative
self-test, including a real required-tool check. The original failure is not
counted as native evidence.

The second hosted attempt (53081839615) successfully built both native bundles
on actual iPad mini simulators but stopped before test execution. Its complete
tracked diff was four XcodeGen references for the sole proof test (build file,
file reference, Tests group, ReaderPodAppTests Sources) and an already existing
lock mismatch. Both ordinary required CI builds and supplemental builds use
Nuke 13.2.3 at 9e37a277bdb527bf3ae71156ded1423f495f5168; the tracked Core
lock records 14.0.2 instead. The hosted script checks the unmodified baseline
generation and full SHA-256 of the only allowed project/lock outputs, preserves
the original lock in Git, records the actual diff, checks all 12 real graph
entries and checkout commits, and refuses every other tracked change.
This does not claim execution against the stale tracked pin and does not
resolve the repository's separate dependency-lock ownership problem.

The third run (53084140174) proved real iPad mini dark AX3 and the complete
12-package graph on #1103; 9 business/localization/snapshot tests passed.
The actual-runtime proof failed because the app's bundle and region were
still English/US; #1102 was cancelled at the 20-minute job limit.
The original RuntimeAPI plan explicitly hard-codes en/US. Apple documents
language/region in test-plan Configurations:
https://developer.apple.com/documentation/xcode/organizing-tests-to-improve-feedback .
The authorized hosted-only overlay changes exactly those two fields,
checks full pre/post plan hashes, and keeps the original diagnostic policy,
negative tests, execution limits, native runtime proof and test targets.
The ordinary Xcode build-for-testing action generates a FormatVersion2
.xctestrun whose actual TestLanguage/TestRegion in both native targets must
be zh-Hans/CN; the very same file is passed to the supported
test-without-building -xctestrun invocation. No evidence counts without
the runtime proof. This does not alter either PR's tracked plan or permit
the user's local wrapper to consume arbitrary test products. A single
35-minute bounded public standard runner job allows completion without a
paid runner, retries, or physical device. Earlier failures remain evidence.

Previous independent continuation scope was **#1103 only**, exact 902ae92. The preceding
#1102 run separately recorded a reader viewport precondition failure
(expected [0,27], actual [0,26]), the English locale failure and a job
deadline cancellation. Neither that result nor its business tests are
altered, retried, accepted, or waived by this workflow revision. #1102
remains with its original source owner for independent diagnosis and
ordinary protection. This continuation does not claim #1102 or release QA.

## Independent #1102 follow-up (new reviewed source)

This separate one-job branch tests **only #1102 exact
`ae78f3f1b691ce90cff530d5960e03ce84780890`**, not the active #1103
continuation. The independent test-only increment changed two existing test
files and no production, project, package, or original test-plan bytes.
Its original five SwiftTests, the independent locale/trait probe and the
original reader exit/reopen/first-swipe UI test are all selected. The latter
uses the existing exact toolbar identifier rather than searching English
labels across the accessibility tree. The late-restore fixture uses the
existing bounded prefetch/real TextKit measurement path, still requires
P26 visible and centered, actual text/progress/flush before the delayed P2
restore, and preserves the original sub-0.5pt position and visibility
assertions afterwards. A new `[ReaderLateRestore]` log captures estimated,
measured, settled geometry, viewport insets/offset, visible indices, and
the actual locator/progress. Require that diagnostic in the real native
result; do not treat a precondition failure as a product verdict.

The original branch name retains the superseded 3ad0a38 checkpoint,
whose actual native run 53087767582 passed all five SwiftTests and the
locale proof (including the P26 late-restore geometry), but failed the UI
setup before reopen: 18 native gestures reached P11, not the required P15.
This reviewed target changes only two test fixtures. It uses bounded actual
collection gestures and observable paragraph/frame progress to establish the
unchanged P15 minimum, and requires the `[ReaderContinuityScrollSetup] swipe`
log in the actual native result. Every original reopen and swipe assertion
remains in force. The separate temporary SQLite fixture now closes its
own pool and records any cleanup failure before removing its own files.
The previous failed run is retained; this is a new exact source checkpoint,
not a retry of the previous run or an acceptance waiver.

The superseded 6f7a888 required iOS build (run 53091049446, job
164403278480) failed to compile only the two rectangle-formatting calls
in the new diagnostic log. The present target follows the compiler
diagnostic by using `NSCoder.string(for:)` for both CGRects. No setup
logic, threshold, assertion, selector, or product byte changes.

The same separately reviewed host proof, generated project and 12-package
graph checks, two-field ephemeral plan overlay, generated FormatVersion2
locale verification, true iPad dark AX3 destination, all Apple gates,
focused result checks, and 35-minute bound remain. There is no retry or
waiver. A failed or missing result is not acceptance. This QA-only commit
is not a replacement for required PR CI and does not permit App Store release.

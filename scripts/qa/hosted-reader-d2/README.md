# Supplemental #1100 native audio admission QA

This isolated one-job branch tests only the original independently reviewed
formal #1100 commit e83047583b3fc7c7ef25d5b43b0cac7e0f2cb583, tree
f3969aec39e0d80ab8a62bc4e30dba08bc963d0a, separately checked out from this
QA-only workflow. The original formal Draft parent and required workflows
remain unchanged. One public standard macOS-26 runner, at most 35 minutes,
one existing actual iPad with dark appearance, AX3, and zh-Hans/CN. No
physical device, user account, production access, signing, upload, release,
new paid runner, retry or shared test artifact. Product API, Clerk, RC and
PostHog build settings are empty on purpose; verify no product lease.

The existing five AudioAdmissionPresentationTests exercise typed production
policy. A single additional Swift test-only file asserts actual native iPad
idiom, accessibility size, resource language and region, and exercises the
shipping .audioPlaybackFailureAlert SwiftUI modifier with eight typed
refusal, membership and authentication/plan scenarios. The test verifies the
actual presented UIAlertController message and actions against Chinese strings
and captures each real screen. An independent in-memory store must have no
verified subscription or Standard access. Do not enable a debug entitlement
override, sign in, or tap plan actions. Existing paid/trial policy tests
remain separate: these native alerts do not claim a real paid account,
checkout flow, real synthesis, or confirmed eligible Standard choice.
No fake UI or copy is drawn; the harness background is only a native window
for the actual shipping alert. Missing actual alert or mismatched text/action
fails, and every attachment/receipt requires independent review.

XcodeGen 2.49.0 reproduced the exact tracked project from a clean git archive
without compiling, then the overlay generated only four references for this
proof file (build file, file reference, Tests group, ReaderPodAppTests Sources).
Baseline/project output hashes are fixed separately for #1100, not reused
from prior reader QA. The existing RuntimeAPI test plan overlay is the same
two exact fields (language and region); its before/after full hashes and all
other diagnostics remain unchanged. The actual generated RuntimeAPI
FormatVersion2 xctestrun must have both targets configured to zh-Hans/CN,
then the same immutable xctestrun is used for native execution. The actual
runtime assertion cannot be replaced by a trait or metadata assertion.

The standard real graph uses 12 exact upstream versions and actual checkout
commits, including Nuke 13.2.3 rather than tracked 14.0.2. Before build, only
the unchanged original tracked lock or either of two previously observed
exact normalized locks is allowed; the second derives from actual
combined run 53092540975 and differs from the first only in originHash
and swift-cmark's GitHub URL .git suffix, with identical 12 pins.
No other resolved lock bytes are allowed. verify all graph rows and checkouts against the independently
reviewed expected lock. The actual generated project, plan and post-build
lock must satisfy full file hashes and exact changed path counts. Record
bounded pre/post diagnostics; do not publish complete build settings or
restore a divergent lock to claim it was verified. The original Apple
preflight, self-test and actual post-test gate all run; unsuccessful native
tests, warnings matching the unchanged gate, missing selected tests, any
required locale proof or any screenshot/receipt are not acceptance.

The formal PR and final main must separately pass all required normal gates;
this supplementary QA is not itself permission to mark Ready or release.

The branch name retains the initial reviewed bea2f69 checkpoint. Before any
hosted execution, the formal PR corrected one test-only localization oracle:
the trial Frontier copy belongs to ReaderPodCore, not the default App bundle.
The new formal source is e830475; all five original native test selectors
are retained, including both trial assertions with their independent expected
language values. Product, project, dependency lock and original plan bytes
are unchanged, so the independently generated overlay hash remains exact.

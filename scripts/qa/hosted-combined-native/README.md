# Supplemental combined native QA only

The sole source parent is local frozen QA source commit
`77607fe98633d32095d14d591496abc69a35acf5`, tree
`a171e504f75885c42b65babcd5bbc1e68f015d01`, from official main
`08dfe3cdb9dbee169c32848e5588cc02c8d1f473`. It contains the independently
reviewed source patches #1102 (3ad0a38d26ff4b5434b67a4121a55c03ab68056b),
#1103 (902ae92e30b1e1c82bca2b4f9d8b7c2ab9e46cdf), #1100
(cde6e32d0b26a812c08b624b5cd0b72d8e4b1b854423d4f348b257994cd3734b),
and correction sync
(0c4df65824665ca01ab5f2836c8856400cd93948f0893c4e6cb3e11ddb025198),
in that order. The QA child adds only one narrowly triggered workflow and the
six QA files. It performs no production operation, uses no external account
credentials or business payload, cannot upload a release or enter a merge
queue, and is not a combined PR or a required-check replacement.

This App-only follow-up retains separate actual Core evidence: run
53087943322, job 164392598540 passed stock full TSan 484 tests/63 suites,
including both expanded five-case byte-stream matrices and all three actual
Core checkout SHA checks. The current source parent differs from that tested
combined parent 272076f9c72678c2c237489817f4fdde0735c4ad only in one App test
file. Prior App job 164392598182 failed test compilation (exit 65) because a
fixture used LibraryItemDTO in a LocalLibraryRecord initializer. Current fixture
uses actual atomic SQLite saveLibraryEdition and hydrate; state and cursor
assertions are unchanged and actual persistent body/version/anchor assertions
are stronger. No production source or Core test changes. The previous fixture repair run 53090083237 built the real native test bundle successfully but stopped at a silent exact input guard before tests. This QA-only revision records exact limited input hashes/diffs and actual dependency graph and checkout SHA before the expensive build and repeats the same final strict guard afterward. Only byte-identical original lock is accepted temporarily before build, never as final app input. The actual diagnostic run 53092540975 independently proved project SHA unchanged, sole lock diff and both native graph blocks/all twelve checkout revisions. Its generated lock SHA 01cc70e16097de7b07ba69873be2b15a56411a8a6fdc6fbdbab227851bfbe4f5 differs from the earlier approved whole lock only by the observed originHash value and the same Swift cmark repository URL without its .git suffix. The complete observed lock bytes are restored from the exact diff and matched to the provider SHA; this QA guard accepts either of those two exact generated hashes only, not arbitrary normalized lock content. No real tracked lock is altered. The older cache gate
failure is retained as evidence; source preflight occurs before restore and
only the exact restored ios/.spm-cache root is accepted afterward.
One standard macOS-26 job, no retries, 35 minutes for one existing iPhone simulator native
build-for-testing + exactly ten affected App tests. The latter includes the
new automatic correction loop, existing cursor/expiry and error controls,
new audio action fixtures and the accepted-body positive control. The app
graph is the existing official native CI graph (12 external pins); the
tracked Core lock contains Nuke 14.0.2 but official Xcode resolves 13.2.3.
Exact file hashes, original tracked project, complete resolved graph versions
and actual checkout revisions are verified. The standalone Core has three
active dependencies; verify its actual workspace-state graph and checkout
commits against the original full lock. Any other tracked changes fail.
Neither runtime result is evidence of release readiness; all original PRs
and final formal main candidates must independently pass their normal gates.

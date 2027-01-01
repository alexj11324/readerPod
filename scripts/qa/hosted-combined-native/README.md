# Supplemental combined native QA only

The sole source parent is local frozen QA source commit
`272076f9c72678c2c237489817f4fdde0735c4ad`, tree
`fc9d45277ff92c705a999426997343501e84d173`, from official main
`08dfe3cdb9dbee169c32848e5588cc02c8d1f473`. It contains the independently
reviewed source patches #1102 (3ad0a38d26ff4b5434b67a4121a55c03ab68056b),
#1103 (902ae92e30b1e1c82bca2b4f9d8b7c2ab9e46cdf), #1100
(cde6e32d0b26a812c08b624b5cd0b72d8e4b1b854423d4f348b257994cd3734b),
and correction sync
(ca690e97f8d0845ff41a712678a5e01e3c1b35a5dc922051d749dd7d96d2fab1),
in that order. The QA child adds only one narrowly triggered workflow and the
four QA files. It performs no production operation, uses no external account
credentials or business payload, cannot upload a release or enter a merge
queue, and is not a combined PR or a required-check replacement.

The previous combined attempt 53086645495 ran stock full Core TSan: 484
tests/63 suites, two genuine test issues (legacy outer code vs recognized
monthly wire reason, and one outdated direct reader capability source assertion).
The new source parent corrects those test contracts without changing production,
expands actual byte-stream and local admission fixtures, includes the separately
reviewed #1102 test-only update, and requires fresh stock full Core TSan.
The previous App attempt stopped before native
build or tests: its restore-only cache was an untracked allowed cache root,
which the original whole-worktree pristine check rejected. This revision
verifies the full pristine source before restoring any cache and accepts only
the exact restored ios/.spm-cache root afterward; all actual package checkouts
are verified. Two standard macOS-26 jobs, no retries: Core 20 minutes and
App 35 minutes for one existing iPhone simulator native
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

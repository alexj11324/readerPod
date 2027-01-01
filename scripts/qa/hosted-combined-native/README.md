# Supplemental combined native QA only

The sole source parent is local frozen QA source commit
`55382479d0a83daee8ad060bce3468e43be62ff8`, tree
`d9c06f3bf3e1037e52aebcf8f0ecbde29d9b5925`, from official main
`08dfe3cdb9dbee169c32848e5588cc02c8d1f473`. It contains the independently
reviewed source patches #1102 (64c66ff9f76f2c2bb7bb0256feb8644f0e4a627d),
#1103 (902ae92e30b1e1c82bca2b4f9d8b7c2ab9e46cdf), #1100
(555cc9f5b619a4a2e3810f567e7c54528873742ab28ae466a26e8568c68e6045),
and correction sync
(ca690e97f8d0845ff41a712678a5e01e3c1b35a5dc922051d749dd7d96d2fab1),
in that order. The QA child adds only one narrowly triggered workflow and the
four QA files. It performs no production operation, uses no external account
credentials or business payload, cannot upload a release or enter a merge
queue, and is not a combined PR or a required-check replacement.

Two independent standard macOS-26 GitHub hosted jobs, no retries: 20 minutes
for stock full Core TSan, and 35 minutes for one existing iPhone simulator native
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

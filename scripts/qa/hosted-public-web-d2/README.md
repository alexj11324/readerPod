# Supplemental public webpage local simulator roundtrip

One independent, scoped QA-only branch; standard free GitHub macOS-26 runner
on this public repository, one preprovisioned actual iPhone simulator, exact
#1102 64c66ff9f76f2c2bb7bb0256feb8644f0e4a627d checkout and a single test-only
overlay. The production source, dependency lock, existing tests and required
PR workflows remain unmodified. No credentials, deployment, App Store, real
account or physical device. The ephemeral build explicitly blanks product
API, Clerk, RevenueCat and PostHog configuration; the test requires the
product network endpoint to be disabled and no product admission.

The sole intentional external data request is one normal anonymous GET,
no cookies, credential storage, redirect or retry, for Project Gutenberg's
public-domain transcription of the same 1787 US Constitution:
https://www.gutenberg.org/files/5/5-h/5-h.htm .
The preliminary normal GET received HTTP 200, exact URL, text/html,
30,175 bytes (SHA-256 8ec462865152ca95aa1ac41a1eccc3ffcf502e527dc1a1634daa2a044c517425).
The actual HTML contains 112 paragraphs, 4,822 words including its title
and markup text, all three historical anchors, and no image, cover,
picture, audio, video, iframe, embed, object, SVG or corresponding media
metadata. The actual product extractor recognizes paragraphs and media;
the no-media guard still runs on the result. The simulator must
independently retrieve the webpage and substantive prose, not reuse the
preliminary response or fabricate a document.

It passes the actual received HTML into the shipping anonymous
capture extractor, checks original body and public access, imports its
real blocks via the existing local library path into an in-memory DB,
opens the actual shipping ArticleReaderView in a native window and drives
the actual collection coordinator's drag/scroll/end contract to a deep
viewport. Reading progress must persist via the existing callback, then
the duplicate local import and newly constructed store must retain body
and locator, and the reopened native collection must display the saved
locator. Attach three actual native screenshots and a source/status/hash/
position receipt. Unexpected media, no native viewport, false body,
mismatched local reading position or any diagnostic failure stops acceptance.
The simulated drag exercises UIKit callbacks, not a human/XCUITest gesture.

This specifically verifies real public webpage content and the native
local extraction/persistence/reader path. It does not verify cloud import,
production user writes, Clerk login, or paid/private content; those would
need a separate authorized test account/environment. Preserve the prior
green required PR evidence, and inspect this new result independently.

The first hosted attempt (53082211223) reached actual iPhone Air, iOS 26.5,
English-light-default settings but was cancelled by the 20-minute job limit
while compiling native tests; no selected test, webpage GET or screenshot
was executed. One authorized standard free hosted continuation has a bounded
35-minute budget; no retry, larger runner or paid service. The same build and
all original diagnostic gates remain required.

XcodeGen 2.49.0 independently regenerated the exact original #1102 project
and the sole public-page overlay in an isolated git archive without compiling
or touching a simulator. The baseline bytes match the tracked project and the
overlay changes exactly four references (build file, file reference, Tests
group and ReaderPodAppTests Sources). Both expected project hashes are
enforced; the stock CI and previous hosted builds actually resolve Nuke 13.2.3
rather than the tracked Core lock's 14.0.2, so the only allowed lock output is
the exact previously observed full SHA (Nuke version/revision and originHash
only). All twelve real graph versions and checkout commits are checked, the
actual generated diff is retained, and all other tracked source stays exact.
This does not claim running against the stale tracked pin or fix the separate
lock ownership issue.

The second hosted attempt (53084682046), using the National Archives
transcript, built the actual app and tests, verified the twelve dependencies
and exact generated inputs, retrieved HTTP 200 and extracted the body and
all historical anchors. The real extractor then returned a media block
and the existing isolation assertion correctly failed before import,
scrolling or screenshots. The current sole source substitution is the
same public-domain Constitution on the official Project Gutenberg site;
the media guard and all downstream assertions are unchanged. No content
blocks are removed, and the actual hosted test still performs only one
normal GET. The failed attempt is not counted as roundtrip acceptance.

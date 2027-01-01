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
no cookies, credential storage, redirect or retry, for the US National
Archives public-domain transcription of the 1787 Constitution:
https://www.archives.gov/founding-docs/constitution-transcript .
The preliminary read-only verification received HTTP 200, 70,555 bytes
text/html and confirmed actual public-domain prose. The simulator test
must independently receive HTTP 200 and readable substantive prose, not
reuse that preliminary result or a fabricated document.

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

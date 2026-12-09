# ADR-0015: iOS 26 Native Liquid Glass HIG & 4-Layer Programmatic UI/Scroll Anti-Regression System

- **Status**: Accepted
- **Date**: 2026-12-08
- **Related Issue**: `#15`
- **Owners**: iOS Engineering (`ios/Apps/ReaderPodApp/`, `ios/UITests/`, `scripts/ios-architecture-guard.sh`, `.github/workflows/ios-ci.yml`)

## Context

Manual UI iterations previously introduced recurring regressions: fake 28pt root tab titles colliding with Apple's official 34pt `.inlineLarge` chrome, hand-rolled non-draggable glass pills, `.toolbarVisibility(.visible, for: .tabBar)` leaking the Tab Bar into `ArticleReaderView`, unvalidated `probableWebURL` clipboard alerts firing on prose/CSS, and viewport scroll jumps when toggling Reader translation ON/OFF.

## Decision

Adopt Apple iOS 26 native APIs exclusively and enforce them across **4 programmatic layers**:

1. **Native Apple iOS 26 Controls (Zero Hand-Rolled Fakes)**:
   - Root tabs (`Discover`, `Inbox`, `Search`) use official `.navigationTitle(...)` + `.toolbarTitleDisplayMode(.inlineLarge)` so the 34pt bold title aligns on the same horizontal row as top-right chrome (matching Apple App Store `Today`).
   - `Queue` uses `.navigationTitle("Queue")` + `.navigationBarTitleDisplayMode(.large)` with native `ToolbarItem(placement: .principal)` `Picker(.segmented)` (`Unread | Read`, full iOS 26 Liquid Glass & drag-to-scrub) and collapses `+` (`Save Link`) into `···`.
   - Clipboard link detection reads & strictly validates an explicit single-line `http(s)://` URL first (triggering native `Allow Paste` before any in-app dialog) and displays the real host and URL.
2. **Runtime Zero-Jump Scroll Anchoring**:
   - `ArticleReaderView` preserves the reading viewport on `languageMode`/`targetLanguage` changes via non-animated `Transaction` (`preserveReadingAnchor`), staying pinned at top when `scrollOffsetY < 48` and anchoring `centeredBlockLocatorID` to `.center` in-body.
   - `ReaderModels` sliding viewport translation starts strictly at `anchorIdx` (never `anchorIdx - 1`) to eliminate above-the-fold async CLS.
3. **Static Architecture & Lint Guard (`scripts/ios-architecture-guard.sh`, 49 rules + SwiftLint strict)**:
   - Rule 44 bans `.toolbarVisibility(.*\.visible.*for:\s*\.tabBar)` repo-wide.
   - Rule 45 enforces non-animated scroll anchoring & bans `anchorIdx - N` above-viewport CLS.
   - Rules 46–48 ban fake toolbar titles, empty `.navigationTitle("")` in root tabs, and fake `Capsule().fill(Color.primary.opacity(...))` + `matchedGeometryEffect` segmented pills.
4. **Dynamic XCUITest & CI Gate (`ios/UITests/ReaderPodLayoutStabilityUITests.swift`, `scripts/ios-ui-regression-gate.sh`, `.github/workflows/ios-ci.yml`)**:
   - Verifies zero title truncation, control presence/hit-testing, Tab Bar isolation in Reader, bounded frame-coordinate delta across Translate ON/OFF toggles, and non-blank visual screenshot attachments.

## Consequences

- Every UI bug class encountered in real-device testing is permanently locked in static guards and automated XCUITests before merge.

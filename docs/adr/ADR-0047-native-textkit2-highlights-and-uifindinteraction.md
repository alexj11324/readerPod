# ADR-0047: Native TextKit 2 Highlights, Exact UTF-16 Anchors, and `UIFindInteraction`

- **Status**: Accepted
- **Date**: 2026-12-09
- **Related Issue**: `#47` (linked with `#28`, `#15`, `#30`, `#31`, `#33`, `#34`, PR `#40`)
- **Supersedes**: Unconditional underline + line-spacing-padded `CAShapeLayer` highlights in `TextKit2ParagraphView.swift` (L675–845), quote-first-match / whole-paragraph fallback anchoring, and block-counting `searchMatchingBlocks` + custom `ReaderFindBarView` in `ArticleReaderView.swift` (L240–248, L986–1009)

## Context

Real-device testing (2026-12-09) and source audits of `TextKit2ParagraphView.swift`, `ReaderContentBlockView.swift`, `ArticleReaderView.swift`, `ReaderModels.swift`, and `ReaderPodAppStore+Features.swift` confirmed four systemic gaps in ReaderPod's iOS/iPadOS article reader:

1. **Duplicate underlines & over-thick multi-line highlight slabs (`TextKit2ParagraphView.swift` L697–698, L746–767, L794–829)**:
   - Every plain highlight unconditionally added `.underlineStyle: .single` + `.underlineColor`, visually conflating plain highlights, explicit underlines, hyperlinks (from PR `#40` `richSpans`), and notes.
   - All highlight backgrounds were hand-drawn via `CAShapeLayer` + `UIBezierPath(roundedRect:)` using `verticalPad = ceil(lineSpacing * 0.5) + 1.0`, causing multi-line highlight boxes to bloat vertically whenever the user increased line spacing or read CJK typography (`NotoSerifSC-Regular` / 思源宋体).
2. **Non-deterministic highlight anchoring & destructive fallback (`TextKit2ParagraphView.swift` L688–695, `ReaderPodAppStore+Features.swift` L779–786)**:
   - Highlight rendering searched `fullText.range(of: trimmedQuote, options: [.caseInsensitive])`, always binding duplicate quotes to the **first** occurrence in the paragraph.
   - When a quote failed to match and `annotations.count == 1`, it silently expanded `range = totalRange`, highlighting the **entire paragraph**.
   - `upsertAnnotation` deduplicated solely by `(itemID, locatorID, normalizedQuote)`, preventing two highlights of the same phrase at different offsets in the same paragraph and lacking `track` (`original` vs. `translation`), `utf16Start`/`utf16Length`, `prefixContext`/`suffixContext`, and `contentVersion`.
3. **Block-counted in-article find inside SwiftUI `body` (`ArticleReaderView.swift` L240–248, L986–1009)**:
   - `searchMatchingBlocks` scanned every block + translation cache on every SwiftUI `body` evaluation and counted matching **blocks** rather than **actual occurrences** (e.g., 3 hits in paragraph A + 2 hits in paragraph B reported `2` instead of `5`).
   - `TextKit2ParagraphView.applySearchHighlights` used a block-level `isCurrentSearchMatch: Bool` flag, highlighting every hit in the current paragraph as "active" instead of stepping occurrence-by-occurrence.
   - `ReaderFindBarView` reimplemented find bar UI in SwiftUI instead of adopting Apple's native `UIFindInteraction` + custom `UIFindSession` (with hardware keyboard `Cmd+F` / `Cmd+G` / `Shift+Cmd+G` support on iPadOS).
4. **Serial coordination with Markdown-first (`#33`/`#34`, PR `#40`)**:
   - PR `#40` adds `richSpans: [RichSpan]`, `linkTextAttributes`, and `applyRichSpans(to:baseFont:)` to `TextKit2ParagraphView.swift`, plus `MarkdownSidecar` (`offsetEncoding: "utf16"`, `locatorAliases`) and `LocatorBuilder.resolveLocator(_:aliases:)` to `ReaderPodCore`.
   - ReaderPod retains TextKit 2 (`UITextView(usingTextLayoutManager: true)` / `NSTextLayoutManager`) and MUST NOT rewrite the reading engine or introduce Readium.

## Platform & SDK Verification

- `ios/project.yml` sets `deploymentTarget.iOS: "18.0"`, `SWIFT_VERSION: "6.0"`, `SWIFT_STRICT_CONCURRENCY: complete`, `SWIFT_TREAT_WARNINGS_AS_ERRORS: YES`.
- `ios/Packages/ReaderPodCore/Package.swift` sets `platforms: [.iOS(.v18), .macOS(.v15)]`.
- Therefore, all **iOS 16+** (`UIFindInteraction`, `UIFindInteractionDelegate`, `UIFindSession`, `UITextSearchOptions`) and **iOS 18+** (`NSAttributedString.Key.textHighlightStyle`, `NSAttributedString.Key.textHighlightColorScheme`, `NSAttributedString.TextHighlightStyle`, `NSAttributedString.TextHighlightColorScheme`) APIs are unconditionally available without iOS 17 fallback branches.

## Decisions

### 1. Native TextKit 2 Highlight Rendering (`textHighlightStyle` / `textHighlightColorScheme`) & Minimal Custom Exception

Per Apple WWDC24 Session 10118 and official Foundation/UIKit documentation:
- `NSAttributedString.Key.textHighlightStyle` takes `NSAttributedString.TextHighlightStyle.default` (`Sendable`, `Equatable`, `Hashable`).
- `NSAttributedString.Key.textHighlightColorScheme` takes `NSAttributedString.TextHighlightColorScheme` (`Sendable`, `Equatable`, `Hashable`), which ships **exactly 6 built-in values**: `.default` (tracks view `tintColor`), `.purple`, `.pink`, `.orange`, `.mint`, `.blue`.
- **Verified SDK Gap — No `.yellow` scheme**: Apple's iOS 18+ `TextHighlightColorScheme` does **not** include `.yellow`. Mapping `.yellow` to `.default` would require setting `textView.tintColor = .systemYellow`, which breaks native selection handles, loupe, and `.link` tint color (`linkTextAttributes` uses `UIColor.tintColor`). Mapping `.yellow` to `.orange` visibly shifts ReaderPod's default classic yellow highlight to orange, contradicting the yellow swatch in the Color menu and `BlockAnnotationEditorSheet`.

**Decision (Native-First Hybrid with Strict Minimal Exception)**:
1. **Native TextKit 2 Attributes for 3 of 4 Palette Colors (Zero `CAShapeLayer`s)**:
   - `HighlightColor.blue` → `.textHighlightStyle: .default`, `.textHighlightColorScheme: .blue`
   - `HighlightColor.green` → `.textHighlightStyle: .default`, `.textHighlightColorScheme: .mint`
   - `HighlightColor.pink` → `.textHighlightStyle: .default`, `.textHighlightColorScheme: .pink`
   - TextKit 2 renders glyph-tight rounded highlight geometry across multi-line wraps, CJK (`NotoSerifSC-Regular` / 思源宋体) + Latin (`Newsreader`) runs, Light/Dark/Sepia themes, and Dynamic Type automatically, with automatic foreground contrast adjustment.
2. **Minimal Justified Custom Backdrop ONLY for `.yellow` (and `.yellow` only)**:
   - Render `.yellow` via a single reusable `CAShapeLayer` (created only when a `.yellow` highlight exists in the paragraph) driven by TextKit 2's `NSTextLayoutManager.enumerateTextSegments(in:type: .highlight)`.
   - **Strict Tight Glyph Metrics**: Fixed `verticalPad = 1.0pt` (NEVER `ceil(lineSpacing * 0.5) + 1.0`!), `horizontalPad = 1.5pt`, `cornerRadius = 3.0pt`, with theme-adaptive `UIColor.systemYellow` alpha (`0.26` light/sepia/paper, `0.30` dark/carbon/pureBlack) so `.yellow` matches the crisp height of native `.blue`/`.mint`/`.pink` highlights with zero thick multi-line slabs and zero interference with `textView.tintColor`.
   - Revisit if a future iOS SDK adds `NSAttributedString.TextHighlightColorScheme.yellow`.
3. **3-Way Semantic Visual Separation (Zero Duplicate Underlines)**:
   - **Plain Highlight** (`presentationStyle == .highlight`, `noteBody` empty): Background highlight ONLY — **strictly ZERO `.underlineStyle`**. Hyperlink `.link` underlines from PR `#40` `richSpans` remain intact and untouched.
   - **Explicit Underline** (`presentationStyle == .underline`): Crisp `.underlineStyle: .single` + `.underlineColor` (tinted to the annotation color) ONLY — **ZERO highlight background fill**. Exposed explicitly in the selection edit menu and tap menu as an independent style (`Highlight` vs. `Underline`).
   - **Note Indicator** (`!noteBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty`): Completely separated from plain highlights AND from solid underlines. Rendered as a subtle color-matched dotted note indicator (`NSUnderlineStyle([.single, .patternDot])` ONLY when `presentationStyle == .highlight`) plus a dedicated trailing margin note indicator pin/button on noted blocks (works cleanly even for `.underline` + note without colliding with CJK glyphs or reflowing text).
4. **Zero-Allocation On-Demand Tap Hit-Testing & TTS Preservation**:
   - Remove persistent `CGPath` `highlightHitRegions` built during `sizeThatFits` / scroll.
   - Inside `Coordinator.handleTap(_:)`, resolve the tapped highlight on-demand via TextKit 2 `NSTextLayoutManager.enumerateTextSegments(in:type: .highlight)` across only the paragraph's resolved highlight ranges, selecting the narrowest/most-recent matching highlight and presenting `UIEditMenuInteraction` (`Note`, `Color`, `Style`, `Copy`, `Ask`, `Remove`).
   - Preserve physical zero-reflow TTS follow-along (`applySpokenColors` updates only `.foregroundColor` in-place on `textStorage`, skipping updates while selection handles are active).
   - Render bilingual translation prose blocks (`paragraph`, `blockquote`, `list_item`) via `TextKit2ParagraphView` on the `.translation` track so CJK translations support native selection, Look Up, `.translation`-track UTF-16 highlights, and per-occurrence active search highlights (while keeping translated titles/headings as SwiftUI `Text` for `ReaderPodAcceptanceUITests` compatibility).

### 2. Exact UTF-16 Highlight Anchor Contract (`ReaderPodCore`)

Building directly on PR `#40`'s `#34` contract (`MarkdownSidecar.offsetEncoding == "utf16"`, `locatorAliases`, `LocatorBuilder.resolveLocator`, `contentVersion`):

- **Canonical Data Model (`ReaderPodCore/Sources/ReaderPodCore/HighlightAnchorResolver.swift`)**:
  - `HighlightTrack`: `.original`, `.translation`
  - `HighlightPresentationStyle`: `.highlight`, `.underline`
  - `UTF16TextRange`: Foundation-pure `{ location: Int, length: Int }`
  - `HighlightAnchor`: `locatorID`, `utf16Start: Int?`, `utf16Length: Int?`, `quotedText`, `prefixContext: String?` (≤32 UTF-16 units), `suffixContext: String?` (≤32 UTF-16 units), `track`, `viewLanguage`, `contentVersion`
- **Deterministic Resolution Cascade (`HighlightAnchorResolver.resolve`)**:
  1. **Locator Alias Mapping**: Resolve `anchor.locatorID` through `sidecar?.locatorAliases` (cycle-safe up to 8 hops). Missing target block → `.unresolved(.missingBlock)`.
  2. **Track Isolation**: Match `.original` exclusively against `block.plainText` and `.translation` exclusively against the block's translation text for `viewLanguage`. Legacy records with unknown track infer safely from `(viewLanguage, articleDetectedLanguage)` without cross-binding tracks.
  3. **Exact UTF-16 Offset Check** (when `utf16Start != nil && utf16Length > 0`): Validate bounds and UTF-16 surrogate-pair alignment (emoji & CJK Extension B safety). If the slice matches `quotedText` → `.exactOffset`.
  4. **Context-Disambiguated Re-Anchoring** (when offsets shifted across `contentVersion` updates or legacy record has `utf16Start == nil`):
     - Enumerate all non-overlapping occurrences of `quotedText` in the target track (exact match first, then case-insensitive fallback).
     - `0` matches → `.unresolved(.quoteNotFound)`.
     - `1` unique match → `.legacyUniqueMatch` (if legacy) or `.contextDisambiguated` (if context does not contradict).
     - `>= 2` matches → score every candidate against `prefixContext` + `suffixContext`, with offset distance tie-breaker only when `utf16Start != nil` and context score > 0. Accept ONLY if a single candidate has a strictly unique maximum score (`> 0`). Otherwise → `.unresolved(.ambiguousQuote(matchCount: N))`.
  5. **Hard Invariants (Fail-Closed)**:
     - **NEVER** expand an unresolved single annotation to `totalRange` (whole paragraph).
     - **NEVER** blindly pick the first match when a quote repeats without disambiguating offset or context.
     - Unresolved annotations remain preserved, editable, copyable, and deletable in `NotebookView` / `ArticleNotebookSheetView` with an explicit `"Unresolved location"` indicator.
- **Persistence & Backward Compatibility**:
  - Add GRDB forward migration `v6_highlight_anchor_context` on `local_highlights` adding `prefixContext TEXT`, `suffixContext TEXT`, `track TEXT NOT NULL DEFAULT 'original'`, `presentationStyle TEXT NOT NULL DEFAULT 'highlight'`.
  - Extend `ReaderAnnotation` and `PersistedAnnotationDTO` with backward-compatible `decodeIfPresent` defaults (`utf16Start`, `utf16Length`, `prefixContext`, `suffixContext`, `track`, `contentVersion`, `presentationStyle`).
  - Key `ReaderPodAppStore.upsertAnnotation` by `(item/article, locatorID, track, utf16Start, utf16Length, normalizedQuote)` so two highlights of the same repeated phrase at different offsets coexist independently.

### 3. Native `UIFindInteraction` + Custom `UIFindSession` & Core Occurrence Engine

Because `ArticleReaderView` uses SwiftUI `ScrollView` + `LazyVStack` (off-screen `TextKit2ParagraphView`s are not materialized) and supports `.original`, `.fullTranslation`, and `.bilingual` tracks, single-`UITextView` `isFindInteractionEnabled` cannot search the entire document.

**Decision (2-Layer Native Architecture)**:
1. **`ReaderDocumentFindEngine` in `ReaderPodCore` (`Sendable`, TSan-tested, zero SwiftUI/UIKit)**:
   - Builds an immutable `ReaderDocumentFindSnapshot` from `[FindSearchableSegment(locatorID, track, text)]` whenever `(articleID, contentVersion, languageMode, targetLanguage, translationRevision)` changes — **zero full-text scanning in SwiftUI `body`**.
   - `search(query:options:)` finds **all non-overlapping occurrences** across all segments (honoring case-sensitivity and whole-word matching from `UITextSearchOptions`) and returns `ReaderDocumentFindResult`:
     - `matches: [ReaderFindMatch]` with exact global index (`0..<totalCount`), `locatorID`, `track`, and `utf16Range`.
     - Example: 3 hits in paragraph A + 2 hits in paragraph B = **5** matches, stepped 1/5 → 2/5 → 3/5 → 4/5 → 5/5 → 1/5.
     - Pre-grouped `matchesBySegment: [FindSegmentKey: [ReaderFindMatch]]` for O(1) lookup per paragraph.
   - `TextKit2ParagraphView` receives precomputed `searchMatchRanges: [NSRange]` and `activeSearchMatchRange: NSRange?` (highlighting ONLY the active occurrence in strong orange and inactive occurrences in soft yellow).
2. **`ReaderNativeFindHost` + `ReaderFindSession: UIFindSession` (`ios/Apps/ReaderPodApp/Features/Reader/ReaderNativeFindHost.swift`)**:
   - Hosts a zero-layout `ReaderFindHostView: UIView` inside `ArticleReaderView` (implementing `sizeThatFits` per Architecture Guard Rule 4) with `UIFindInteraction(sessionDelegate:)`.
   - Custom `@MainActor final class ReaderFindSession: UIFindSession`:
     - `supportsReplacement = false`, `allowsReplacementForCurrentlyHighlightedResult = false`
     - `searchResultDisplayStyle = .currentAndTotal`
     - `resultCount` and `highlightedResultIndex` backed directly by `ReaderDocumentFindController`
     - `performSearch(query:options:)` → executes `ReaderDocumentFindEngine`, jumps to first/nearest match, and updates `findInteraction.updateResultCount()`
     - `highlightNextResult(in:)` → steps forward/backward occurrence-by-occurrence with wrap-around, updates active range highlight, scrolls via `ScrollViewProxy.scrollTo(match.locatorID, anchor: .center)`, and updates native navigator count
     - `invalidateFoundResults()` → clears search state on dismiss
   - **iPad & Hardware Keyboard Shortcuts**: `ReaderFindHostView` registers `Cmd+F` (present native find navigator), `Cmd+G` (find next), `Shift+Cmd+G` (find previous), and `Esc` (dismiss).
   - Retires custom `ReaderFindBarView` UI (preserving `ReaderBottomFloatingPills`) and reduces `ArticleReaderView.swift` safely under the 1,200-line Rule 6 ceiling.

### 4. Native Selection Suggested Actions & Look Up (`UIReferenceLibraryViewController`)

- Preserve Apple's native `.lookup` (`UIMenu.Identifier.lookup` → system Look Up / `UIReferenceLibraryViewController` dictionary) and system suggested actions in `TextKit2ParagraphView.Coordinator.textView(_:editMenuForTextIn:suggestedActions:)`, filtering out ONLY `.standardEdit` (replaced by our clean vertical `Copy` row).
- Factor menu assembly into `TextKit2SelectionMenuBuilder` so `ReaderPodAppTests` verifies `.lookup` preservation and zero custom dictionary / zero extra word-selection translation popup injection.
- **Explicit Non-Goals (Excluded by Issue `#47` & `#28`)**:
  - ZERO skeuomorphic page curl / pagination rewrite.
  - ZERO extra word-selection instant translation popup (existing on-demand full/bilingual article translation remains intact).
  - ZERO Shortcuts / App Intents integration.
  - ZERO custom dictionary service (use Apple Look Up / `UIReferenceLibraryViewController` exclusively).

## Verification & Permanent Guards

- **ReaderPodCore TSan Tests**: `HighlightAnchorResolverTests.swift`, `ReaderDocumentFindEngineTests.swift`, `DatabaseMigrationAndStressTests.swift` (`v1 → v6_highlight_anchor_context`).
- **ReaderPodApp Unit & Rendering Tests**: `TextKit2NativeReaderTests.swift` (4-color native/tight-yellow attributes, zero underline on plain highlights, explicit underline & note separation, `.link` preservation, `.lookup` menu preservation, `ReaderFindSession` 3+2=5 stepping, CJK Songti + Latin fonts, Light/Dark/Sepia & Dynamic Type).
- **ReaderPodUITests**: Native Reader highlights + bilingual + `UIFindInteraction` 5-match acceptance test + `performAccessibilityAudit()`.
- **Physical Device & Instruments Trace (`#30`)**: Tracked as macOS/physical-device verification (never faked on Linux).

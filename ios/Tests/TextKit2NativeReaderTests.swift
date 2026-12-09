import ReaderPodCore
@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

/// Deterministic App-layer verification suite for Issue #47 / ADR-0047:
/// - Native TextKit 2 `textHighlightStyle` / `textHighlightColorScheme` for `.blue`, `.green`, `.pink`
/// - Minimal tight glyph-metric backdrop ONLY for `.yellow` (zero `lineSpacing` bloat)
/// - Strict 3-way separation: plain highlight (ZERO underline) vs explicit `.underline` vs note indicator
/// - Preservation of PR #40 `.link` underlines
/// - Native `UITextView` selection menu preserving `.lookup` (`UIReferenceLibraryViewController`)
/// - `ReaderFindSession` (`UIFindSession`) + `ReaderDocumentFindController` exact `3 + 2 = 5` stepping
/// - Multi-script CJK (`NotoSerifSC-Regular` 思源宋体) + Latin (`Newsreader`) TextKit 2 layout metrics
@MainActor
final class TextKit2NativeReaderTests: XCTestCase {

    // MARK: - 1. Native 4-Color Highlight Matrix & Zero Duplicate Underlines

    func testPlainHighlightsNeverEmitUnderlineAndUseNativeSchemesForBlueGreenPink() {
        let sample = "Treat your reading list like a river, not a bucket."
        let targetRange = NSRange(location: 31, length: 5) // "river"

        let expectedSchemes: [(ReaderPod.HighlightColor, NSAttributedString.TextHighlightColorScheme)] = [
            (.blue, .blue),
            (.green, .mint),
            (.pink, .pink)
        ]

        for (color, expectedScheme) in expectedSchemes {
            let attributed = NSMutableAttributedString(string: sample)
            TextKit2HighlightPresentation.applyAttributes(
                to: attributed,
                range: targetRange,
                color: color,
                style: .highlight,
                hasNote: false
            )

            let highlightStyle = attributed.attribute(.textHighlightStyle, at: targetRange.location, effectiveRange: nil) as? NSAttributedString.TextHighlightStyle
            let colorScheme = attributed.attribute(.textHighlightColorScheme, at: targetRange.location, effectiveRange: nil) as? NSAttributedString.TextHighlightColorScheme
            let underline = attributed.attribute(.underlineStyle, at: targetRange.location, effectiveRange: nil)

            XCTAssertEqual(highlightStyle, .default, "\(color.rawValue) must use native TextHighlightStyle.default")
            XCTAssertEqual(colorScheme, expectedScheme, "\(color.rawValue) must map to native \(expectedScheme.rawValue)")
            XCTAssertNil(underline, "Plain \(color.rawValue) highlight MUST NOT add an underline")
        }

        // Yellow uses minimal tight backdrop backend with ZERO underline and ZERO native scheme distortion.
        XCTAssertEqual(
            TextKit2HighlightPresentation.renderBackend(color: .yellow, style: .highlight),
            .minimalTightBackdrop
        )
        let yellowAttributed = NSMutableAttributedString(string: sample)
        TextKit2HighlightPresentation.applyAttributes(
            to: yellowAttributed,
            range: targetRange,
            color: .yellow,
            style: .highlight,
            hasNote: false
        )
        XCTAssertNil(yellowAttributed.attribute(.underlineStyle, at: targetRange.location, effectiveRange: nil))
        XCTAssertNil(yellowAttributed.attribute(.textHighlightStyle, at: targetRange.location, effectiveRange: nil))

        // Tight yellow backdrop vertical padding is fixed (1pt) and never grows with lineSpacing.
        let segment = CGRect(x: 10, y: 20, width: 80, height: 22)
        let tightRect = TextKit2HighlightPresentation.tightYellowBackdropRect(for: segment)
        XCTAssertEqual(tightRect.height, segment.height + 2.0, accuracy: 0.01)
    }

    func testExplicitUnderlineAndNoteIndicatorAreSeparatedFromPlainHighlightAndPreserveLinks() throws {
        let sample = "Read the essay at readerpod.app for details."
        let linkRange = NSRange(location: 18, length: 13) // "readerpod.app"
        let fullHighlightRange = NSRange(location: 9, length: 22) // "essay at readerpod.app"
        let linkURL = try XCTUnwrap(URL(string: "https://readerpod.app"))

        // 1. Explicit `.underline` emits solid underline with ZERO highlight background
        let underlineAttr = NSMutableAttributedString(string: sample)
        underlineAttr.addAttributes(
            [.link: linkURL, .underlineStyle: NSUnderlineStyle.single.rawValue],
            range: linkRange
        )
        TextKit2HighlightPresentation.applyAttributes(
            to: underlineAttr,
            range: fullHighlightRange,
            color: .blue,
            style: .underline,
            hasNote: false
        )
        XCTAssertNil(underlineAttr.attribute(.textHighlightStyle, at: 9, effectiveRange: nil))
        XCTAssertEqual(
            underlineAttr.attribute(.underlineStyle, at: 9, effectiveRange: nil) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(underlineAttr.attribute(.link, at: 18, effectiveRange: nil) as? URL, linkURL)

        // 2. Highlight WITH note uses distinct dotted indicator on non-link text while keeping link solid
        let notedAttr = NSMutableAttributedString(string: sample)
        notedAttr.addAttributes(
            [.link: linkURL, .underlineStyle: NSUnderlineStyle.single.rawValue],
            range: linkRange
        )
        TextKit2HighlightPresentation.applyAttributes(
            to: notedAttr,
            range: fullHighlightRange,
            color: .green,
            style: .highlight,
            hasNote: true
        )
        let expectedDotted = NSUnderlineStyle([.single, .patternDot]).rawValue
        XCTAssertEqual(notedAttr.attribute(.underlineStyle, at: 9, effectiveRange: nil) as? Int, expectedDotted)
        XCTAssertEqual(notedAttr.attribute(.underlineStyle, at: 18, effectiveRange: nil) as? Int, NSUnderlineStyle.single.rawValue)
    }

    // MARK: - 2. Native Selection Menu & Look Up Preservation

    func testSelectionMenuPreservesNativeLookupAndExcludesCustomDictionaryOrTranslatePopup() {
        let lookupAction = UIAction(title: "Look Up") { _ in }
        let lookupMenu = UIMenu(title: "", identifier: .lookup, options: .displayInline, children: [lookupAction])
        let standardEditMenu = UIMenu(
            title: "",
            identifier: .standardEdit,
            options: .displayInline,
            children: [UIAction(title: "Copy") { _ in }]
        )
        let shareMenu = UIMenu(
            title: "",
            identifier: .share,
            options: .displayInline,
            children: [UIAction(title: "Share...") { _ in }]
        )

        let built = TextKit2SelectionMenuBuilder.buildSelectionMenu(
            defaultColor: .yellow,
            suggestedActions: [standardEditMenu, lookupMenu, shareMenu],
            handlers: TextKit2SelectionMenuBuilder.SelectionMenuHandlers(
                onHighlight: { _, _ in },
                onNote: {},
                onAskFolio: {},
                onListenFromHere: {},
                onCopy: {}
            )
        )

        XCTAssertTrue(
            TextKit2SelectionMenuBuilder.containsNativeLookupMenu(in: built),
            "Native Apple .lookup menu MUST be preserved in selection edit menu"
        )

        let flattenedTitles = collectActionTitles(in: built)
        XCTAssertTrue(flattenedTitles.contains("Highlight"))
        XCTAssertTrue(flattenedTitles.contains("Underline"))
        XCTAssertTrue(flattenedTitles.contains("Note"))
        XCTAssertTrue(flattenedTitles.contains("Ask"))
        XCTAssertTrue(flattenedTitles.contains("Copy"))
        XCTAssertTrue(flattenedTitles.contains("Look Up"))
        XCTAssertFalse(
            flattenedTitles.contains(where: { $0.localizedCaseInsensitiveContains("Translate Selection") || $0.localizedCaseInsensitiveContains("Dictionary") }),
            "Must NOT inject custom dictionary or extra word-selection translation popup"
        )
    }

    // MARK: - 3. UIFindSession (3 + 2 = 5 Exact Occurrence Stepping) & Per-Occurrence Highlighting

    func testReaderFindSessionExactOccurrenceSteppingAndHighlightIsolation() {
        let blocks = [
            ContentBlock(
                locatorID: "blk-a",
                position: 0,
                blockType: "paragraph",
                plainText: "A river flows past; every river carries ideas; watch the river."
            ),
            ContentBlock(
                locatorID: "blk-b",
                position: 1,
                blockType: "paragraph",
                plainText: "Two more mentions: river and RIVER."
            )
        ]
        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "article-47-v1",
            blocks: blocks,
            displayMode: .original,
            translatedTextForBlock: { _ in nil }
        )

        let controller = ReaderDocumentFindController()
        var navigatedMatches: [ReaderFindMatch] = []
        controller.onNavigateToMatch = { navigatedMatches.append($0) }
        controller.updateSnapshot(snapshot)
        controller.setNavigatorVisible(true)

        let session = ReaderFindSession(controller: controller)
        XCTAssertFalse(session.supportsReplacement)
        XCTAssertFalse(session.allowsReplacementForCurrentlyHighlightedResult)
        XCTAssertEqual(session.searchResultDisplayStyle, .currentAndTotal)

        session.performSearch(query: "river", options: nil)
        XCTAssertEqual(session.resultCount, 5)
        XCTAssertEqual(session.highlightedResultIndex, 0)
        XCTAssertEqual(navigatedMatches.last?.locatorID, "blk-a")

        // Verify ONLY occurrence 0 in blk-a is marked active (not all 3 occurrences in blk-a)
        let blkARanges = controller.matchRanges(for: "blk-a", track: .original)
        let activeRange = controller.activeMatchRange(for: "blk-a", track: .original)
        XCTAssertEqual(blkARanges.count, 3)
        XCTAssertEqual(activeRange, blkARanges[0])

        let attributed = NSMutableAttributedString(string: blocks[0].plainText)
        TextKit2HighlightPresentation.applyFindMatchHighlights(
            to: attributed,
            matchRanges: blkARanges,
            activeMatchRange: activeRange
        )
        XCTAssertEqual(
            attributed.attribute(.backgroundColor, at: blkARanges[0].location, effectiveRange: nil) as? UIColor,
            .systemOrange
        )
        XCTAssertNotEqual(
            attributed.attribute(.backgroundColor, at: blkARanges[1].location, effectiveRange: nil) as? UIColor,
            .systemOrange
        )

        // Step forward 3 times -> enters blk-b occurrence 0 (global index 3)
        session.highlightNextResult(in: .forward)
        session.highlightNextResult(in: .forward)
        session.highlightNextResult(in: .forward)
        XCTAssertEqual(session.highlightedResultIndex, 3)
        XCTAssertEqual(navigatedMatches.last?.locatorID, "blk-b")

        // Step backward -> returns to blk-a occurrence 2 (global index 2)
        session.highlightNextResult(in: .backward)
        XCTAssertEqual(session.highlightedResultIndex, 2)
        XCTAssertEqual(navigatedMatches.last?.locatorID, "blk-a")

        // Invalidate clears state cleanly
        session.invalidateFoundResults()
        XCTAssertEqual(session.resultCount, 0)
        XCTAssertEqual(session.highlightedResultIndex, NSNotFound)
    }

    func testReaderFindHostProvidesIPadKeyboardShortcuts() {
        let host = ReaderFindHostView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertTrue(host.canBecomeFirstResponder)
        let inputs = Set((host.keyCommands ?? []).compactMap(\.input))
        XCTAssertTrue(inputs.contains("f"))
        XCTAssertTrue(inputs.contains("g"))
    }

    // MARK: - 4. TextKit 2 Multi-Line CJK (思源宋体) + Latin Layout Non-Fallback Verification

    func testTextKit2HighlightLayoutWithCJKAndLatinFontsRemainsTextKit2() {
        let textView = UITextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isScrollEnabled = false
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0

        let appearance = ReaderAppearanceSettings()
        let text = "把待读清单当作一条河流：Treat your reading queue like a river flowing past every single day."
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = appearance.opticalChineseLineSpacing

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: appearance.pairedBodyUIFont(size: 19),
                .foregroundColor: UIColor.label,
                .paragraphStyle: paragraphStyle
            ]
        )
        let cjkFont = appearance.chineseBodyUIFont(size: 19)
        for range in ScriptFontRunDetector.cjkCharacterRanges(in: text) {
            attributed.addAttribute(.font, value: cjkFont, range: NSRange(range, in: text))
        }
        TextKit2HighlightPresentation.applyAttributes(
            to: attributed,
            range: NSRange(location: 0, length: attributed.length),
            color: .blue,
            style: .highlight,
            hasNote: false
        )

        textView.attributedText = attributed
        textView.textContainer.size = CGSize(width: 353, height: .greatestFiniteMagnitude)

        XCTAssertNotNil(textView.textLayoutManager, "UITextView must remain on pure TextKit 2")
        if let layoutManager = textView.textLayoutManager {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
            XCTAssertGreaterThan(layoutManager.usageBoundsForTextContainer.height, 40)
        }
    }

    private func collectActionTitles(in menu: UIMenu) -> [String] {
        var titles: [String] = []
        for child in menu.children {
            if let action = child as? UIAction {
                titles.append(action.title)
            } else if let submenu = child as? UIMenu {
                titles.append(contentsOf: collectActionTitles(in: submenu))
            }
        }
        return titles
    }
}

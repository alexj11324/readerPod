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

    func testNarrationProjectionKeepsTranslatedHighlightOffTheOriginalTrack() {
        let tick = AudioPlaybackTickState()
        tick.spokenText = "正在朗读的是译文，不是原文。"
        tick.spokenTrack = .translation
        tick.activeSpokenRange = NSRange(location: 0, length: 4)
        XCTAssertTrue(tick.matches(text: "正在朗读的是译文，不是原文。", track: .translation))
        XCTAssertFalse(tick.matches(text: "正在朗读的是译文，不是原文。", track: .original))
        XCTAssertFalse(tick.matches(text: "This is the original paragraph.", track: .original))
        XCTAssertFalse(tick.matches(text: "后来下载的另一版译文。", track: .translation))
    }

    func testReaderAndFullCaptionUseAudibleTranslationWhenTheStreamDurationChanges() throws {
        let original = "Readers increasingly prefer quiet vertical queues over algorithmic feeds."
        let spokenTranslation = String(repeating: "正在朗读的译文里有几个自然停顿。", count: 4)
        let block = ContentBlock(locatorID: "caption-runtime-different-translation", position: 0,
                                 blockType: "paragraph", plainText: original)
        let newerTranslation = ArticleTranslationHelper.translatedText(for: block, targetLanguage: .zhHans)
        XCTAssertNotEqual(newerTranslation, original)
        XCTAssertNotEqual(spokenTranslation, newerTranslation)
        let progress = SpokenTextProgress(text: spokenTranslation)
        var item = ReaderNativeAcceptanceSeed.makeSeedItem()
        item.blocks = [block]
        let controller = AudioPlayerController()
        defer { controller.stop() }
        controller.activeItem = item
        XCTAssertEqual(controller.spokenBlocks.map(\.locatorID), [block.locatorID])
        controller.activeLocatorID = block.locatorID
        controller.isPlaying = true
        let tick = controller.tickState
        tick.spokenTrack = .translation
        tick.spokenText = spokenTranslation

        func reader(mode: ReaderLanguageMode) -> ReaderContentBlockView {
            let active = controller.activeLocatorID == block.locatorID
            return ReaderContentBlockView(
                block: block, languageMode: mode, targetLanguage: .zhHans, appearance: ReaderAppearanceSettings(),
                annotation: nil, isAudioPlayingBlock: active, isPlayingAudio: controller.isPlaying, audioTickState: active ? tick : nil,
                isCenteredAudioPreview: false, followsSpokenLine: true, isCitationFlash: false,
                onQuickHighlight: { _, _, _ in }, onEditNote: { _, _ in }, onCopyText: {}, onAskFolio: { _ in },
                onRemoveHighlight: {}, onListenFromHere: {}
            )
        }
        func renderedNativeText<V: View>(for view: V) -> [(text: NSAttributedString, selectable: Bool)] {
            let host = UIHostingController(rootView: view)
            let frame = CGRect(x: 0, y: 0, width: 353, height: 900)
            let window = UIWindow(frame: frame)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            host.view.frame = frame
            _ = host.sizeThatFits(in: frame.size)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            _ = UIGraphicsImageRenderer(size: frame.size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            // Snapshot the actual native colors while UIKit still owns the views in the window.
            func texts(in view: UIView) -> [(NSAttributedString, Bool)] {
                if let text = view as? UITextView, let attributed = text.attributedText {
                    return [(NSAttributedString(attributedString: attributed), text.isSelectable)]
                }
                return view.subviews.flatMap { texts(in: $0) }
            }
            return texts(in: host.view)
        }
        func renderTracks() throws -> (original: NSAttributedString, reader: NSAttributedString, player: NSAttributedString) {
            let rendered = renderedNativeText(for: VStack {
                reader(mode: .bilingual)
                StableSpokenText(plainText: newerTranslation, baseColor: .primary, spokenColor: .primary,
                                 upcomingColor: .secondary, tickState: tick, followsSpokenLine: true)
            })
            let readerOriginal = try XCTUnwrap(rendered.first { $0.text.string == original }, "Original reader TextKit paragraph")
            let readerTranslation = try XCTUnwrap(rendered.first { $0.selectable && $0.text.string == spokenTranslation }, "Translation reader TextKit paragraph")
            let playerCaption = try XCTUnwrap(rendered.first { !$0.selectable && $0.text.string == spokenTranslation }, "Full player TextKit caption")
            return (readerOriginal.text, readerTranslation.text, playerCaption.text)
        }

        tick.updateSpokenRange(from: progress, position: 4, duration: 6)
        let estimated = try renderTracks()
        let estimatedLength = try XCTUnwrap(tick.activeSpokenRange?.length)
        tick.updateSpokenRange(from: progress, position: 5, duration: 18, isEstimate: true)
        XCTAssertEqual(tick.activeSpokenRange?.length, estimatedLength, "An incoming chunk must not rewind the highlighted words")
        tick.updateSpokenRange(from: progress, position: 5, duration: 18)
        let corrected = try renderTracks()
        let correctedLength = try XCTUnwrap(tick.activeSpokenRange?.length)
        XCTAssertLessThan(correctedLength, estimatedLength, "The decoded duration must correct a highlight that ran ahead")
        XCTAssertEqual(estimated.original, corrected.original, "The original is not the audible text")
        let changedOffset = (estimatedLength + correctedLength) / 2
        for (before, after) in [(estimated.reader, corrected.reader), (estimated.player, corrected.player)] {
            XCTAssertEqual(after.string, spokenTranslation)
            let highlighted = try XCTUnwrap(before.attribute(.foregroundColor, at: changedOffset, effectiveRange: nil) as? UIColor)
            let notYetSpoken = try XCTUnwrap(after.attribute(.foregroundColor, at: changedOffset, effectiveRange: nil) as? UIColor)
            XCTAssertNotEqual(highlighted, notYetSpoken)
            let unspokenEnd = after.attribute(.foregroundColor, at: after.length - 1, effectiveRange: nil) as? UIColor
            XCTAssertEqual(notYetSpoken, try XCTUnwrap(unspokenEnd))
        }

        tick.spokenTrack = .original
        tick.spokenText = original
        tick.updateSpokenRange(from: SpokenTextProgress(text: original), position: 5, duration: 18)
        let fallback = try XCTUnwrap(renderedNativeText(for: reader(mode: .fullTranslation)).first?.text)
        XCTAssertEqual(fallback.string, original, "Translation arriving after fallback playback must not replace the audible passage")
        let fallbackSpoken = fallback.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        let fallbackUpcoming = fallback.attribute(.foregroundColor, at: original.utf16.count - 1, effectiveRange: nil) as? UIColor
        XCTAssertNotEqual(try XCTUnwrap(fallbackSpoken), try XCTUnwrap(fallbackUpcoming))
        controller.pause()
        XCTAssertEqual(renderedNativeText(for: reader(mode: .fullTranslation)).first?.text.string, original)
        controller.isPlaying = true
        controller.advanceAfterBlockFinished() // Same callback reached by live and buffered article audio.
        XCTAssertNil(controller.activeLocatorID)
        XCTAssertNil(controller.activeSpokenRange)
        XCTAssertEqual(renderedNativeText(for: reader(mode: .fullTranslation)).first?.text.string, newerTranslation)
    }

    func testLiveObservableWordTickUpdatesAlreadyMountedReaderAndCaptionInPlace() throws {
        let passage = "AI 10X acceleration reshapes software engineering faster than anyone predicted."
        let block = ContentBlock(
            locatorID: "blk_live_tick_test",
            position: 0,
            blockType: "paragraph",
            plainText: passage
        )
        let progress = SpokenTextProgress(text: passage)
        let tick = AudioPlaybackTickState()
        tick.spokenTrack = .original
        tick.spokenText = passage

        let rootView = VStack(alignment: .leading, spacing: 16) {
            ReaderContentBlockView(
                block: block,
                languageMode: .original,
                targetLanguage: .zhHans,
                appearance: ReaderAppearanceSettings(),
                annotation: nil,
                isAudioPlayingBlock: true,
                isPlayingAudio: true,
                audioTickState: tick,
                isCenteredAudioPreview: false,
                followsSpokenLine: false,
                isCitationFlash: false,
                onQuickHighlight: { _, _, _ in },
                onEditNote: { _, _ in },
                onCopyText: {},
                onAskFolio: { _ in },
                onRemoveHighlight: {},
                onListenFromHere: {}
            )
            StableSpokenText(
                plainText: passage,
                baseColor: .primary,
                spokenColor: .primary,
                upcomingColor: .secondary,
                tickState: tick,
                followsSpokenLine: false
            )
        }

        // Mount ONCE and keep the same UIHostingController alive across word ticks.
        let host = UIHostingController(rootView: rootView)
        let frame = CGRect(x: 0, y: 0, width: 353, height: 600)
        let window = UIWindow(frame: frame)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = frame

        func flushSwiftUI() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            _ = UIGraphicsImageRenderer(size: frame.size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
        }

        func findTextViews(in view: UIView) -> [UITextView] {
            var found: [UITextView] = []
            if let tv = view as? UITextView { found.append(tv) }
            for sub in view.subviews { found.append(contentsOf: findTextViews(in: sub)) }
            return found
        }

        flushSwiftUI()
        let mountedViews = findTextViews(in: host.view)
        let readerTextView = try XCTUnwrap(mountedViews.first { $0.isSelectable && $0.text == passage })
        let captionTextView = try XCTUnwrap(mountedViews.first { !$0.isSelectable && $0.text == passage })

        // Tick 1: early word ("AI") -> MUST update the already-mounted UITextView in place!
        tick.updateSpokenRange(from: progress, position: 0.2, duration: 8.0)
        flushSwiftUI()

        let earlyReaderAttr = try XCTUnwrap(readerTextView.attributedText)
        let earlySpokenColor = try XCTUnwrap(earlyReaderAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
        let earlyUpcomingColor = try XCTUnwrap(earlyReaderAttr.attribute(.foregroundColor, at: passage.utf16.count - 1, effectiveRange: nil) as? UIColor)
        XCTAssertNotEqual(earlySpokenColor, earlyUpcomingColor, "Live @Observable tick must split spoken vs upcoming ink on mounted reader UITextView")

        let earlyCaptionAttr = try XCTUnwrap(captionTextView.attributedText)
        let earlyCaptionSpoken = try XCTUnwrap(earlyCaptionAttr.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
        let earlyCaptionUpcoming = try XCTUnwrap(earlyCaptionAttr.attribute(.foregroundColor, at: passage.utf16.count - 1, effectiveRange: nil) as? UIColor)
        XCTAssertNotEqual(earlyCaptionSpoken, earlyCaptionUpcoming, "Live @Observable tick must update mounted full-player StableSpokenText")

        let earlyBackdrop = readerTextView.layer.sublayers?.first { $0.name == "readerpod.spokenWordBackdrop" } as? CAShapeLayer
        XCTAssertNotNil(earlyBackdrop, "Active word backdrop CAShapeLayer must render on mounted reader UITextView")
        let earlyPathBounds = earlyBackdrop?.path?.boundingBox ?? .zero
        XCTAssertGreaterThan(earlyPathBounds.width, 1, "Active word backdrop must have non-zero glyph bounds")

        // Tick 2: advance further into the sentence -> previously upcoming midpoint must now be spoken AND backdrop must move!
        let midOffset = passage.utf16.count / 2
        let midBefore = try XCTUnwrap(earlyReaderAttr.attribute(.foregroundColor, at: midOffset, effectiveRange: nil) as? UIColor)
        XCTAssertEqual(midBefore, earlyUpcomingColor)

        tick.updateSpokenRange(from: progress, position: 5.0, duration: 8.0)
        flushSwiftUI()

        let midReaderAttr = try XCTUnwrap(readerTextView.attributedText)
        let midAfter = try XCTUnwrap(midReaderAttr.attribute(.foregroundColor, at: midOffset, effectiveRange: nil) as? UIColor)
        XCTAssertEqual(midAfter, earlySpokenColor, "Advancing word tick must flip midpoint from dimmed to spoken in place")

        let movedBackdrop = readerTextView.layer.sublayers?.first { $0.name == "readerpod.spokenWordBackdrop" } as? CAShapeLayer
        let movedPathBounds = movedBackdrop?.path?.boundingBox ?? .zero
        XCTAssertNotEqual(earlyPathBounds, movedPathBounds, "Active word backdrop must move to the newly spoken word")

        // Clear ranges -> backdrop cleans up cleanly.
        tick.clearSpokenRanges()
        flushSwiftUI()
        let clearedBackdrop = readerTextView.layer.sublayers?.first { $0.name == "readerpod.spokenWordBackdrop" }
        XCTAssertNil(clearedBackdrop, "Active word backdrop must be removed when spoken range clears")
    }

    func testNativeAudioFollowRevealsAnOffscreenLineOnceWithinTheSameParagraph() {
        final class RecordingScrollView: UIScrollView {
            var didReveal: ((CGRect) -> Void)?
            override func scrollRectToVisible(_ rect: CGRect, animated: Bool) {
                didReveal?(rect)
            }
        }

        let visible = CGRect(x: 0, y: 0, width: 240, height: 240)
        XCTAssertNil(NarrationLineFollow.speechFollowTarget(
            line: CGRect(x: 10, y: 100, width: 1, height: 24), visible: visible
        ))

        let scroll = RecordingScrollView(frame: visible)
        scroll.contentSize = CGSize(width: 240, height: 1_500)
        let paragraph = UITextView(usingTextLayoutManager: true)
        paragraph.frame = CGRect(x: 0, y: 0, width: 220, height: 1_500)
        paragraph.isScrollEnabled = false
        paragraph.textContainer.lineFragmentPadding = 0
        paragraph.textContainer.size = CGSize(width: 220, height: CGFloat.greatestFiniteMagnitude)
        paragraph.font = UIFont.systemFont(ofSize: 22)
        paragraph.text = String(repeating: "这是同一段很长的正文，播放时需要跟随当前行。", count: 30)
        scroll.addSubview(paragraph)
        paragraph.layoutIfNeeded()
        if let layout = paragraph.textLayoutManager {
            layout.ensureLayout(for: layout.documentRange)
        }

        let didReveal = expectation(description: "the native line, not the entire paragraph, is revealed")
        didReveal.assertForOverFulfill = true
        scroll.didReveal = { target in
            XCTAssertGreaterThan(target.midY, visible.maxY)
            XCTAssertLessThan(target.height, visible.height)
            didReveal.fulfill()
        }
        let range = NSRange(location: 0, length: paragraph.text.utf16.count - 2)
        let follow = NarrationLineFollow()
        follow.revealSpeechLine(in: paragraph, range: range)
        follow.revealSpeechLine(in: paragraph, range: range)
        wait(for: [didReveal], timeout: 2)
    }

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
        XCTAssertTrue(host.isUserInteractionEnabled, "isUserInteractionEnabled must stay true so UIKit becomeFirstResponder & UIFindInteraction succeed")
        XCTAssertNil(host.hitTest(.zero, with: nil), "hitTest must return nil so touches pass cleanly through to ScrollView")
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
        textView.textContainer.size = CGSize(width: 353, height: CGFloat.greatestFiniteMagnitude)

        XCTAssertNotNil(textView.textLayoutManager, "UITextView must remain on pure TextKit 2")
        if let layoutManager = textView.textLayoutManager {
            layoutManager.ensureLayout(for: layoutManager.documentRange)
            XCTAssertGreaterThan(layoutManager.usageBoundsForTextContainer.height, 40)
        }
    }

    // MARK: - 5. Store UTF-16 Duplicate-Quote Disambiguation, Track Isolation & Style Toggle

    func testStoreDistinguishesDuplicateQuotesByUTF16OffsetAndTrack() throws {
        let store = ReaderPodAppStore.previewStore()
        let paragraph = "A river flows past; every river carries ideas; watch the river."
        let item = ReaderNativeAcceptanceSeed.prepareItem(in: store)
        store.annotations.removeAll()

        let firstAnchor = try XCTUnwrap(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0001_47000001",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 2, length: 5),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )
        let secondAnchor = try XCTUnwrap(
            HighlightAnchorResolver.makeAnchor(
                locatorID: "blk_v1_0001_47000001",
                in: paragraph,
                selectedUTF16Range: UTF16TextRange(location: 26, length: 5),
                track: .original,
                viewLanguage: "en",
                contentVersion: 1
            )
        )

        let ann1 = store.upsertAnchoredAnnotation(item: item, anchor: firstAnchor, color: .yellow, presentationStyle: .highlight)
        let ann2 = store.upsertAnchoredAnnotation(item: item, anchor: secondAnchor, color: .blue, presentationStyle: .underline)

        XCTAssertNotEqual(ann1.id, ann2.id, "Repeated quotes at different UTF-16 offsets MUST create distinct annotations")
        XCTAssertEqual(store.annotations(for: item.id).count, 2)
        XCTAssertEqual(ann1.presentationStyle, .highlight)
        XCTAssertEqual(ann2.presentationStyle, .underline)

        // Toggle style on ann1 -> .underline without altering ann2
        store.updateAnnotationStyle(id: ann1.id, style: .underline)
        XCTAssertEqual(store.annotations.first(where: { $0.id == ann1.id })?.presentationStyle, .underline)
        XCTAssertEqual(store.annotations.first(where: { $0.id == ann2.id })?.color, .blue)

        // ReaderAnnotationMatcher distinguishes exact UTF-16 offsets
        let matched = ReaderAnnotationMatcher.matchingAnnotation(
            in: store.annotations(for: item.id),
            anchor: secondAnchor,
            selectedQuote: "river"
        )
        XCTAssertEqual(matched?.id, ann2.id)
    }

    // MARK: - 6. Multi-Theme (Light/Sepia/Dark) + Dynamic Type (Default/AX3) + CJK Rendering Matrix

    func testMultiThemeAndDynamicTypeReaderContentBlockRendering() {
        let store = ReaderPodAppStore.previewStore()
        let item = ReaderNativeAcceptanceSeed.prepareItem(in: store)
        let block = item.blocks[0]
        let anns = store.annotations(for: item.id).filter { $0.locatorID == block.locatorID }

        let configs: [(ReaderPod.ReaderTheme, ColorScheme, DynamicTypeSize)] = [
            (.light, .light, .large),
            (.sepia, .light, .accessibility3),
            (.dark, .dark, .large),
            (.pureBlack, .dark, .accessibility3)
        ]

        for (theme, colorScheme, dynamicType) in configs {
            var appearance = ReaderAppearanceSettings()
            appearance.theme = theme
            let view = ReaderContentBlockView(
                block: block,
                languageMode: .bilingual,
                targetLanguage: .zhHans,
                articleDetectedLanguage: "en",
                contentVersion: 1,
                locatorAliases: nil,
                appearance: appearance,
                annotation: anns.first,
                paragraphAnnotations: anns,
                isAudioPlayingBlock: false,
                isPlayingAudio: false,
                audioTickState: nil,
                isCenteredAudioPreview: false,
                originalSearchMatchRanges: [NSRange(location: 2, length: 5)],
                activeOriginalSearchMatchRange: NSRange(location: 2, length: 5),
                translationSearchMatchRanges: [],
                activeTranslationSearchMatchRange: nil,
                isCitationFlash: false,
                onQuickHighlight: { _, _, _ in },
                onEditNote: { _, _ in },
                onCopyText: {},
                onAskFolio: { _ in },
                onRemoveHighlight: {},
                onListenFromHere: {}
            )
            .environment(\.colorScheme, colorScheme)
            .environment(\.dynamicTypeSize, dynamicType)

            let host = UIHostingController(rootView: view)
            host.view.frame = CGRect(x: 0, y: 0, width: 353, height: 600)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            let fitted = host.sizeThatFits(in: CGSize(width: 353, height: UIView.layoutFittingExpandedSize.height))
            XCTAssertGreaterThan(fitted.height, 44, "Rendered block must never collapse under \(theme.rawValue)/\(dynamicType)")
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

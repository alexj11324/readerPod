import CoreText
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

    func testNativeLookupAndNoteKeepTheSelectedOccurrenceAcrossReusedTextAndTracks() throws {
        let quotes = ["river", "月光", "e\u{301}cho", "🧑🏽‍💻"]
        let prefix = "📚 "
        var item = ReaderNativeAcceptanceSeed.makeSeedItem()
        item.blocks = quotes.enumerated().map { index, quote in
            ContentBlock(locatorID: "selection-\(index)", position: index, blockType: "paragraph",
                         plainText: prefix + String(repeating: " \(quote) ", count: 3))
        }
        // The app persists annotations and review milestones even with an in-memory library.
        let defaults = UserDefaults.standard
        let savedDefaults = ["readerpod.persisted.annotations.v1", "readerpod.growth.reviewSnapshot.v1"].map {
            ($0, defaults.object(forKey: $0))
        }
        defer { for (key, value) in savedDefaults { defaults.set(value, forKey: key) } }
        let store = ReaderPodAppStore(database: try .inMemory(), seedItems: [item], apiBaseURL: nil, overrideOnboardingCompleted: true)
        store.annotations = []
        let coordinator = TextKit2ParagraphView.Coordinator()
        let view = TextKit2ParagraphView.makeConfiguredTextView(coordinator: coordinator, isNarrationCaption: false)
        let edit = UIMenu(title: "", identifier: .standardEdit, children: [UIAction(title: "System copy") { _ in }])
        let lookup = UIMenu(title: "", identifier: .lookup, children: [UIAction(title: "查词") { _ in }])
        let share = UIMenu(title: "", identifier: .share, children: [UIAction(title: "Share…") { _ in }])

        for (index, quote) in quotes.enumerated() {
            let locator = item.blocks[index].locatorID
            let phrase = " \(quote) "
            let text = item.blocks[index].plainText
            for track in HighlightTrack.allCases {
                var selectedAnchor: HighlightAnchor?
                let language = track == .original ? "en" : "zh-Hans"
                let paragraph = TextKit2ParagraphView(
                    text: text, font: .preferredFont(forTextStyle: .body), lineSpacing: 4,
                    primaryColor: .label, dimmedColor: .secondaryLabel, locatorID: locator,
                    track: track, viewLanguage: language, contentVersion: index + 1, isNarrationTrack: false,
                    onNoteSelection: { anchor, selected in
                        XCTAssertEqual(selected, quote)
                        selectedAnchor = anchor
                    }
                )
                paragraph.applyToTextView(view, coordinator: coordinator, onOpenLink: { _ in })
                XCTAssertTrue(view.isSelectable)
                for (occurrence, suggested) in [[edit, lookup, share], [share, lookup, edit], [share, edit]].enumerated() {
                    let start = prefix.utf16.count + occurrence * phrase.utf16.count
                    view.selectedRange = NSRange(location: start, length: phrase.utf16.count)
                    let menu = try XCTUnwrap(view.delegate?.textView?(
                        view, editMenuForTextIn: view.selectedRange, suggestedActions: suggested
                    ))
                    let supplied = menu.children.compactMap { $0 as? UIMenu }
                    let systemIDs = supplied.map(\.identifier).filter { [.lookup, .share, .standardEdit].contains($0) }
                    XCTAssertEqual(systemIDs, suggested.map(\.identifier).filter { $0 != .standardEdit })
                    let titles = collectActionTitles(in: menu)
                    XCTAssertEqual(titles.filter { $0 == "查词" }.count, occurrence == 2 ? 0 : 1)
                    XCTAssertFalse(titles.contains("System copy"))
                    XCTAssertEqual(titles.filter { $0 == String(localized: "Copy") }.count, 1)
                    let note = try XCTUnwrap(supplied.flatMap(\.children).compactMap { $0 as? UIAction }.first {
                        $0.title == String(localized: "Note")
                    })
                    selectedAnchor = nil
                    UIControl().sendAction(note)
                    let anchor = try XCTUnwrap(selectedAnchor)
                    XCTAssertEqual(anchor.locatorID, locator)
                    XCTAssertEqual(anchor.track, track)
                    XCTAssertEqual(anchor.viewLanguage, language)
                    XCTAssertEqual(anchor.contentVersion, index + 1)
                    XCTAssertEqual(anchor.utf16Start, start + 1)
                    XCTAssertEqual(anchor.utf16Length, quote.utf16.count)
                    XCTAssertEqual(anchor.quotedText, quote)
                    let saved = store.upsertAnchoredAnnotation(
                        item: item, anchor: anchor, noteBody: "\(language)-\(occurrence)", color: .blue
                    )
                    var marked = paragraph
                    marked.paragraphAnnotations = [saved]
                    marked.applyToTextView(view, coordinator: coordinator, onOpenLink: { _ in })
                    var highlights: [NSRange] = []
                    let rendered = try XCTUnwrap(view.attributedText)
                    rendered.enumerateAttribute(.textHighlightStyle, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
                        if value != nil { highlights.append(range) }
                    }
                    XCTAssertEqual(highlights, [NSRange(location: start + 1, length: quote.utf16.count)])
                }
            }
            let notes = store.annotations(for: item.id, locatorID: locator)
            XCTAssertEqual(notes.count, 6)
            XCTAssertEqual(Set(notes.map(\.noteBody)), ["en-0", "en-1", "en-2", "zh-Hans-0", "zh-Hans-1", "zh-Hans-2"])
        }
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

    func testFindKeepsTheSameDuplicateWhenTranslationsArriveAndClearsEveryTrackOnDismissal() {
        for track in HighlightTrack.allCases {
            let controller = ReaderDocumentFindController()
            let session = ReaderFindSession(controller: controller)
            controller.setNavigatorVisible(true)
            for (revision, count) in [0, 3, 1, 5, 0].enumerated() {
                let prefix = String(repeating: "前言📚 ", count: count)
                let segments = [
                    FindSearchableSegment(locatorID: "intro", track: .translation, text: String(repeating: "river ", count: count)),
                    FindSearchableSegment(locatorID: "body", track: .original, text: prefix + "river and river"),
                    FindSearchableSegment(locatorID: "body", track: .translation, text: prefix + "river 和 river")
                ]
                controller.updateSnapshot(ReaderDocumentFindSnapshot(documentSignature: "\(revision)", segments: segments))
                if revision == 0 {
                    session.performSearch(query: "river", options: nil)
                    session.highlightNextResult(in: track == .original ? .forward : .backward)
                }

                let lead = prefix + (track == .original ? "river and " : "river 和 ")
                let expected = NSRange(location: lead.utf16.count, length: "river".utf16.count)
                XCTAssertEqual(session.resultCount, count + 4)
                XCTAssertEqual(session.highlightedResultIndex, count + (track == .original ? 1 : 3))
                XCTAssertEqual(controller.activeMatchRange(for: "body", track: track), expected)
                XCTAssertNil(controller.activeMatchRange(for: "body", track: track == .original ? .translation : .original))
                XCTAssertNil(controller.activeMatchRange(for: "intro", track: .translation))
            }
            controller.setNavigatorVisible(false)
            XCTAssertEqual(session.resultCount, 0)
            XCTAssertEqual(session.highlightedResultIndex, NSNotFound)
            for visibleTrack in HighlightTrack.allCases {
                XCTAssertTrue(controller.matchRanges(for: "body", track: visibleTrack).isEmpty)
                XCTAssertNil(controller.activeMatchRange(for: "body", track: visibleTrack))
            }
        }
    }

    func testFindHostTakesKeyboardFocusWhileTouchesReachTheArticle() throws {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = try XCTUnwrap(scenes.flatMap(\.windows).first(where: \.isKeyWindow))
        let surface = UIView(frame: window.bounds)
        window.addSubview(surface)
        defer { surface.removeFromSuperview() }
        let article = UIButton(frame: surface.bounds)
        let host = ReaderFindHostView()
        surface.addSubview(article)
        surface.addSubview(host)
        for size in [CGSize(width: 1, height: 1), CGSize(width: 320, height: 44), article.bounds.size] {
            host.frame = CGRect(origin: .zero, size: size)
            XCTAssertTrue(host.becomeFirstResponder())
            XCTAssertTrue(host.isFirstResponder)
            let point = CGPoint(x: host.frame.midX, y: host.frame.midY)
            XCTAssertTrue(surface.hitTest(point, with: nil) === article)
            let commands = try XCTUnwrap(host.keyCommands)
            XCTAssertTrue(commands.contains { $0.input == "f" && $0.modifierFlags == .command })
            XCTAssertTrue(commands.contains { $0.input == "g" && $0.modifierFlags == .command })
            XCTAssertTrue(commands.contains { $0.input == "g" && $0.modifierFlags == [.command, .shift] })
            XCTAssertTrue(host.resignFirstResponder())
        }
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

    // MARK: - 7. TextKit 2 Last-Line Clipping & Editorial CJK Typography Regression Suite

    func testNewRepublicMixedCJKParagraphNeverClipsLastLineAndUsesEditorialParagraphStyle() throws {
        let newRepublicParagraph = """
        在民主党全国委员会（DNC）敲定新的2028年初选规则之后，党内关于透明度和初选公平性的争议迅速升温。The New Republic指出，委员会试图通过更严格的辩论资格和行程备案机制来维持所谓“团结”，但多位基层组织者和前竞选幕僚批评这种集中管控削弱了草根候选人的突围空间。更有批评人士在公开声明中直言，这些新规定显然对像他这样的参选人有失公允。《政客》声称，新规实际上把民主党全国委员会变成了“走廊管理员”。
        """
        let targetWidth: CGFloat = 353

        for spacing in [8.0, 16.0] {
            var appearance = ReaderAppearanceSettings()
            appearance.fontFamily = .newsreader
            appearance.chineseFontFamily = .notoSerifSC
            appearance.fontSize = 19
            appearance.lineSpacing = spacing

            let latinFont = appearance.pairedBodyUIFont(size: 19)
            let cjkFont = appearance.chineseBodyUIFont(size: 19, opticalScale: 0.90)

            let paragraphView = TextKit2ParagraphView(
                text: newRepublicParagraph,
                font: latinFont,
                cjkFont: cjkFont,
                lineSpacing: CGFloat(spacing),
                primaryColor: .label,
                dimmedColor: .secondaryLabel,
                isNarrationTrack: false
            )

            let host = UIHostingController(rootView: paragraphView)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: targetWidth, height: 1_400))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }

            host.view.frame = CGRect(x: 0, y: 0, width: targetWidth, height: 1_400)
            let fitted = host.sizeThatFits(in: CGSize(width: targetWidth, height: UIView.layoutFittingExpandedSize.height))
            host.view.frame = CGRect(x: 0, y: 0, width: targetWidth, height: fitted.height)
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            _ = UIGraphicsImageRenderer(size: CGSize(width: targetWidth, height: fitted.height)).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }

            let textView = try XCTUnwrap(findFirstTextView(in: host.view), "Expected hosted TextKit 2 UITextView")
            let layoutManager = try XCTUnwrap(textView.textLayoutManager, "UITextView must remain pure TextKit 2")
            let attributed = try XCTUnwrap(textView.attributedText)
            XCTAssertEqual(attributed.string, newRepublicParagraph)

            // 1. Verify NSParagraphStyle editorial CJK typography attributes.
            let style = try XCTUnwrap(attributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertTrue(style.lineBreakStrategy.contains(.standard), "Must enable .standard kinsoku lineBreakStrategy")
            XCTAssertTrue(style.lineBreakStrategy.contains(.pushOut), "Must enable .pushOut orphan prevention")
            XCTAssertEqual(style.alignment, .justified, "Multi-sentence CJK prose must use .justified alignment")
            XCTAssertEqual(style.hyphenationFactor, 0.0, accuracy: 0.001, "CJK prose must disable Latin hyphenation")
            XCTAssertGreaterThan(style.minimumLineHeight, 20.0, "Must lock uniform minimumLineHeight across mixed Latin+CJK lines")
            XCTAssertGreaterThanOrEqual(style.maximumLineHeight, style.minimumLineHeight)

            // 2. Verify zero vertical last-line clipping against ALL three authoritative signals.
            layoutManager.ensureLayout(for: layoutManager.documentRange)
            var lastFragmentMaxY: CGFloat = 0
            var totalLineCount = 0
            layoutManager.enumerateTextLayoutFragments(
                from: layoutManager.documentRange.location,
                options: [.ensuresLayout]
            ) { fragment in
                lastFragmentMaxY = max(lastFragmentMaxY, fragment.layoutFragmentFrame.maxY)
                totalLineCount += fragment.textLineFragments.count
                if let lastLine = fragment.textLineFragments.last {
                    lastFragmentMaxY = max(lastFragmentMaxY, fragment.layoutFragmentFrame.minY + lastLine.typographicBounds.maxY)
                }
                return true
            }
            XCTAssertGreaterThanOrEqual(totalLineCount, 9, "Paragraph should wrap across ~10-12 lines at 353pt width")

            let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
            let coreTextSize = CTFramesetterSuggestFrameSizeWithConstraints(
                framesetter,
                CFRange(location: 0, length: 0),
                nil,
                CGSize(width: targetWidth, height: .greatestFiniteMagnitude),
                nil
            )

            XCTAssertGreaterThanOrEqual(
                fitted.height,
                lastFragmentMaxY,
                "Measured height (\(fitted.height)) must be >= last TextKit 2 fragment maxY (\(lastFragmentMaxY)) at lineSpacing=\(spacing)"
            )
            XCTAssertGreaterThanOrEqual(
                fitted.height,
                coreTextSize.height,
                "Measured height (\(fitted.height)) must be >= CoreText height (\(coreTextSize.height)) at lineSpacing=\(spacing)"
            )
            XCTAssertGreaterThanOrEqual(
                textView.bounds.height,
                lastFragmentMaxY,
                "Laid-out UITextView bounds (\(textView.bounds.height)) must fully contain the final line at lineSpacing=\(spacing)"
            )

            // 3. Verify the exact reported trailing phrase ("管理员”。") sits strictly inside bounds.
            let tailRange = (newRepublicParagraph as NSString).range(of: "管理员”。")
            XCTAssertNotEqual(tailRange.location, NSNotFound)
            if let contentManager = layoutManager.textContentManager,
               let startLoc = contentManager.location(contentManager.documentRange.location, offsetBy: tailRange.location),
               let endLoc = contentManager.location(startLoc, offsetBy: tailRange.length),
               let tailTextRange = NSTextRange(location: startLoc, end: endLoc) {
                var tailSegmentMaxY: CGFloat = 0
                var tailSegmentCount = 0
                layoutManager.enumerateTextSegments(in: tailTextRange, type: .standard, options: []) { _, segmentFrame, _, _ in
                    tailSegmentMaxY = max(tailSegmentMaxY, segmentFrame.maxY)
                    tailSegmentCount += 1
                    return true
                }
                XCTAssertGreaterThan(tailSegmentCount, 0, "Final phrase '管理员”。' must lay out into a visible TextKit 2 segment")
                XCTAssertLessThanOrEqual(
                    tailSegmentMaxY,
                    textView.bounds.height,
                    "Final phrase '管理员”。' bottom (\(tailSegmentMaxY)) must stay strictly inside UITextView bounds (\(textView.bounds.height))"
                )
            } else {
                XCTFail("Failed to resolve NSTextRange for trailing phrase '管理员”。'")
            }

            // 4. Verify container width narrowing invalidates TextKit 2 layout cleanly without clipping.
            let narrowWidth: CGFloat = 280
            let narrowFitted = host.sizeThatFits(in: CGSize(width: narrowWidth, height: UIView.layoutFittingExpandedSize.height))
            XCTAssertGreaterThan(narrowFitted.height, fitted.height, "Narrowing width must invalidate layout and increase measured height")
        }
    }

    func testCJKOpticalPunctuationCompressionWorksSafelyAcrossAllBundledChineseFonts() throws {
        var appearance = ReaderAppearanceSettings()
        appearance.fontSize = 19

        // All 4 Chinese fonts must resolve cleanly with positive finite line heights and zero crashes.
        for family in ReaderChineseFontFamily.allCases {
            appearance.chineseFontFamily = family
            let font = appearance.chineseBodyUIFont(size: 19, opticalScale: 0.90)
            XCTAssertTrue(font.lineHeight.isFinite && font.lineHeight > 12.0, "Font \(family.rawValue) must produce valid lineHeight")
        }

        // NotoSerifSC natively supports OpenType `chws` contextual punctuation squeezing:
        // adjacent CJK punctuation pairs (`”。《`) must compress compared to plain un-featured NotoSerifSC.
        appearance.chineseFontFamily = .notoSerifSC
        let featuredFont = appearance.chineseBodyUIFont(size: 19, opticalScale: 0.90)
        if let rawPlain = UIFont(name: "NotoSerifSC-Regular", size: featuredFont.pointSize) {
            let sample = "”。《政客》变成了“走廊管理员”。"
            let plainLine = CTLineCreateWithAttributedString(NSAttributedString(string: sample, attributes: [.font: rawPlain]))
            let featuredLine = CTLineCreateWithAttributedString(NSAttributedString(string: sample, attributes: [.font: featuredFont]))
            let plainWidth = CTLineGetTypographicBounds(plainLine, nil, nil, nil)
            let featuredWidth = CTLineGetTypographicBounds(featuredLine, nil, nil, nil)
            XCTAssertLessThan(
                featuredWidth,
                plainWidth - 1.0,
                "CJK optical punctuation compression must tighten adjacent fullwidth quotes/brackets (plain=\(plainWidth), featured=\(featuredWidth))"
            )
        }
    }

    func testYellowHighlightAndSpokenBackdropStayTightUnderUniformLineHeightAndHighLineSpacing() throws {
        let passage = "新规实际上把民主党全国委员会变成了“走廊管理员”，并引发了党内进步派与温和派关于初选规则的广泛争论。"
        var appearance = ReaderAppearanceSettings()
        appearance.fontSize = 19
        appearance.lineSpacing = 16 // Maximum user lineSpacing — backdrops must NOT bloat vertically.

        let block = ContentBlock(locatorID: "blk_tight_backdrop", position: 0, blockType: "paragraph", plainText: passage)
        // Pick a phrase contained cleanly on line 1 so path.boundingBox measures single-line backdrop height.
        let quote = "民主党全国"
        let quoteRange = (passage as NSString).range(of: quote)
        let yellowAnnotation = ReaderAnnotation(
            itemID: "item-tight",
            articleID: "art-tight",
            articleTitle: "Test",
            sourceDomain: "newrepublic.com",
            locatorID: block.locatorID,
            utf16Start: quoteRange.location,
            utf16Length: quoteRange.length,
            quotedText: quote,
            track: .original,
            presentationStyle: .highlight,
            color: .yellow,
            viewLanguage: "zh-Hans"
        )

        let tick = AudioPlaybackTickState()
        tick.spokenTrack = .original
        tick.spokenText = passage
        tick.activeSpokenRange = NSRange(location: 0, length: NSMaxRange(quoteRange))
        tick.activeWordRange = quoteRange

        let view = ReaderContentBlockView(
            block: block,
            languageMode: .original,
            targetLanguage: .zhHans,
            articleDetectedLanguage: "zh-Hans",
            appearance: appearance,
            annotation: yellowAnnotation,
            paragraphAnnotations: [yellowAnnotation],
            isAudioPlayingBlock: true,
            isPlayingAudio: true,
            audioTickState: tick,
            isCenteredAudioPreview: false,
            isCitationFlash: false,
            onQuickHighlight: { _, _, _ in },
            onEditNote: { _, _ in },
            onCopyText: {},
            onAskFolio: { _ in },
            onRemoveHighlight: {},
            onListenFromHere: {}
        )
        .frame(width: 353, alignment: .leading)

        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 353, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        host.view.frame = CGRect(x: 0, y: 0, width: 353, height: 600)
        _ = host.sizeThatFits(in: CGSize(width: 353, height: UIView.layoutFittingExpandedSize.height))
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        _ = UIGraphicsImageRenderer(size: CGSize(width: 353, height: 600)).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }

        let textView = try XCTUnwrap(findFirstTextView(in: host.view))
        let yellowLayer = try XCTUnwrap(
            textView.layer.sublayers?.first { $0.name == "readerpod.yellowHighlightBackdrop" } as? CAShapeLayer
        )
        let spokenLayer = try XCTUnwrap(
            textView.layer.sublayers?.first { $0.name == "readerpod.spokenWordBackdrop" } as? CAShapeLayer
        )

        let cjkLineHeight = appearance.chineseBodyUIFont(size: 19, opticalScale: 0.90).lineHeight
        let yellowHeight = yellowLayer.path?.boundingBox.height ?? 0
        let spokenHeight = spokenLayer.path?.boundingBox.height ?? 0
        XCTAssertGreaterThan(yellowHeight, 10)
        XCTAssertGreaterThan(spokenHeight, 10)
        // Tight glyph backdrops stay within glyph box + small fixed padding (must NOT absorb the 16pt lineSpacing).
        XCTAssertLessThan(yellowHeight, cjkLineHeight + 6.0, "Yellow backdrop must stay tight around glyph metrics")
        XCTAssertLessThan(spokenHeight, cjkLineHeight + 6.0, "Spoken-word backdrop must stay tight around glyph metrics")
    }

    private func findFirstTextView(in view: UIView) -> UITextView? {
        if let tv = view as? UITextView { return tv }
        for sub in view.subviews {
            if let found = findFirstTextView(in: sub) { return found }
        }
        return nil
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

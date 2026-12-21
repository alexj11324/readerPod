import ReaderPodCore
@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

@MainActor
final class ReaderParagraphSizingTests: XCTestCase {
    private func metrics(_ text: String, font: UIFont) -> TextKit2LayoutMetricsKey {
        TextKit2LayoutMetricsKey(
            text: text, fontName: font.fontName, fontSizeTenths: Int(font.pointSize * 10),
            cascadePrimaryName: nil, cjkFontName: nil, cjkFontSizeTenths: 0, lineSpacingTenths: 0,
            targetLineHeightTenths: 0, minimumLineHeightTenths: 0, maximumLineHeightTenths: 0,
            alignmentRawValue: 0, lineBreakStrategyRawValue: 0, cjkPunctuationCompression: false, richSpans: []
        )
    }

    func testOnePixelWidthChangesKeepDifferentLineCountsIndependent() {
        let cache = TextKit2LayoutCache.shared
        let font = UIFont.systemFont(ofSize: 19)
        for base: CGFloat in [240, 320, 375, 640] {
            for scale: CGFloat in [2, 3] {
                let key = metrics("Last line 末行 \(base)@\(scale)", font: font)
                let narrow = base - 0.5 / scale
                let wide = base + 0.5 / scale
                // A single pixel may fit the final word on the previous line.
                let short = ceil(font.lineHeight * 2)
                let tall = ceil(font.lineHeight * 3)
                for narrowFirst in [true, false] {
                    if narrowFirst { cache.storeHeight(tall, for: key, width: narrow) }
                    cache.storeHeight(short, for: key, width: wide)
                    if !narrowFirst { cache.storeHeight(tall, for: key, width: narrow) }
                    XCTAssertEqual(cache.cachedHeight(for: key, width: wide), short)
                    XCTAssertEqual(cache.cachedHeight(for: key, width: narrow), tall)
                }
            }
        }
    }

    func testInvalidDimensionsCannotReplaceAValidMeasurement() {
        let key = metrics("Invalid sizes keep the last good result", font: .systemFont(ofSize: 19))
        let cache = TextKit2LayoutCache.shared
        cache.storeHeight(96, for: key, width: 320)
        for invalid: CGFloat in [.nan, -.infinity, .infinity, -1, 0] {
            cache.storeHeight(12, for: key, width: invalid)
            XCTAssertNil(cache.cachedHeight(for: key, width: invalid))
            cache.storeHeight(invalid, for: key, width: 320)
            XCTAssertEqual(cache.cachedHeight(for: key, width: 320), 96)
        }
    }

    func testRepeatedMeasurementsRespectTheCurrentWidthAndKeepTheLastLineVisible() throws {
        let font = UIFont.systemFont(ofSize: 19)
        for text in ["Some words wrap at the edge of the paragraph. A final word.",
                     "阅读时不要漏掉最后一行。 The final word needs enough room. 最后一行。"] {
            let paragraph = TextKit2ParagraphView(
                text: text, font: font, lineSpacing: 0, primaryColor: .label, dimmedColor: .secondaryLabel,
                isNarrationTrack: false
            )
            let view = UITextView(usingTextLayoutManager: true)
            view.textContainerInset = .zero
            view.textContainer.lineFragmentPadding = 0
            view.textContainer.widthTracksTextView = false
            view.attributedText = NSAttributedString(string: text, attributes: [.font: font])
            let layout = try XCTUnwrap(view.textLayoutManager)
            let coordinator = paragraph.makeCoordinator()
            let key = metrics(text, font: font)
            coordinator.lastLayoutMetricsKey = key
            coordinator.lastBaseKey = TextKit2BaseKey(
                metrics: key, primaryColorRGBA: 0, dimmedColorRGBA: 0, locatorID: "width-test",
                track: .original, viewLanguage: "en", isDarkSurface: false, isAudioPlayingBlock: false,
                searchMatchRanges: [], activeSearchMatchRange: nil, annotations: []
            )
            func measure(_ width: CGFloat) -> CGSize? {
                paragraph.measuredSize(.init(width: width, height: nil), textView: view, coordinator: coordinator)
            }
            for width: CGFloat in [320, 319.5, 320, 320 + 1.0 / 3, 180, 180, 320] {
                let fitted = try XCTUnwrap(measure(width))
                XCTAssertEqual(fitted.width, width, accuracy: 0.001)
                XCTAssertEqual(view.textContainer.size.width, width, accuracy: 0.001)
                XCTAssertTrue(fitted.height.isFinite && fitted.height > 0)
                layout.ensureLayout(for: layout.documentRange)
                XCTAssertGreaterThanOrEqual(fitted.height, layout.usageBoundsForTextContainer.maxY)
                XCTAssertEqual(TextKit2LayoutCache.shared.cachedHeight(for: key, width: width), fitted.height)
                let container = view.textContainer.size
                for invalid: CGFloat in [.nan, -.infinity, 0, -1] {
                    XCTAssertNil(measure(invalid))
                }
                let unbounded = try XCTUnwrap(measure(.infinity))
                XCTAssertTrue(unbounded.width.isFinite && unbounded.height.isFinite)
                XCTAssertEqual(view.textContainer.size, container)
                XCTAssertEqual(measure(width), fitted)
                XCTAssertEqual(view.text, text)
            }
        }
    }

    func testMakeUIViewDisablesWidthTracksTextView() throws {
        let paragraph = TextKit2ParagraphView(
            text: "TextKit 2 container width must not track UITextView bounds mutations.",
            font: .systemFont(ofSize: 18),
            lineSpacing: 6,
            primaryColor: .label,
            dimmedColor: .secondaryLabel,
            isNarrationTrack: false
        )
        let host = UIHostingController(rootView: paragraph)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 353, height: 300))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = window.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let textView = try XCTUnwrap(findFirstTextView(in: host.view))
        XCTAssertFalse(textView.textContainer.widthTracksTextView)
        XCTAssertEqual(textView.textContainer.lineFragmentPadding, 0, accuracy: 0.001)
    }

    func testPureTextKit2OffscreenMeasurementMatchesLiveSizeThatFitsWithoutClippingMixedCJKAndLatin() throws {
        let samples: [(String, [RichSpan])] = [
            (
                "在民主党全国委员会（DNC）敲定新的2028年初选规则之后，党内关于透明度和初选公平性的争议迅速升温。The New Republic指出，委员会试图通过更严格的辩论资格和行程备案机制来维持所谓“团结”，但多位基层组织者和前竞选幕僚批评这种集中管控削弱了草根候选人的突围空间。《政客》声称，新规实际上把民主党全国委员会变成了“走廊管理员”。",
                [RichSpan(start: 49, end: 65, kind: "italic")]
            ),
            (
                "Pure TextKit 2 pre-measurement reuses one offscreen NSTextLayoutManager so live paragraphs hit TextKit2LayoutCache without invalidating layout or clipping descenders like g, y, p, q.",
                [RichSpan(start: 0, end: 14, kind: "bold"), RichSpan(start: 52, end: 71, kind: "link", href: "https://example.com/tk2")]
            )
        ]

        var appearance = ReaderAppearanceSettings()
        appearance.fontFamily = .newsreader
        appearance.chineseFontFamily = .notoSerifSC
        appearance.fontSize = 19

        let latinFont = appearance.pairedBodyUIFont(size: 19)
        let cjkFont = appearance.chineseBodyUIFont(size: 19, opticalScale: 0.90)

        for (text, spans) in samples {
            for spacing: CGFloat in [0, 8, 16] {
                for width: CGFloat in [280, 353, 430] {
                    let effectiveCJK: UIFont? = ScriptFontRunDetector.containsCJK(text) ? cjkFont : nil
                    let premeasured = TextKit2ParagraphView.measureHeight(
                        text: text,
                        font: latinFont,
                        cjkFont: effectiveCJK,
                        lineSpacing: spacing,
                        primaryColor: .label,
                        paragraphRole: .prose,
                        richSpans: spans,
                        width: width
                    )

                    let paragraph = TextKit2ParagraphView(
                        text: text,
                        font: latinFont,
                        cjkFont: effectiveCJK,
                        lineSpacing: spacing,
                        primaryColor: .label,
                        dimmedColor: .secondaryLabel,
                        isNarrationTrack: false,
                        richSpans: spans
                    )
                    let host = UIHostingController(rootView: paragraph)
                    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 1_200))
                    window.rootViewController = host
                    window.makeKeyAndVisible()
                    defer {
                        window.isHidden = true
                        window.rootViewController = nil
                    }
                    host.view.frame = CGRect(x: 0, y: 0, width: width, height: 1_200)
                    let liveFitted = host.sizeThatFits(in: CGSize(width: width, height: UIView.layoutFittingExpandedSize.height))
                    host.view.frame = CGRect(x: 0, y: 0, width: width, height: liveFitted.height)
                    host.view.setNeedsLayout()
                    host.view.layoutIfNeeded()

                    let textView = try XCTUnwrap(findFirstTextView(in: host.view))
                    let coordinator = paragraph.makeCoordinator()
                    let attributed = try XCTUnwrap(textView.attributedText)
                    let directAttrHeight = TextKit2ParagraphView.measureHeight(
                        attributedString: attributed,
                        width: width,
                        minLineHeight: max(latinFont.lineHeight, effectiveCJK?.lineHeight ?? 0)
                    )
                    let directViewSize = try XCTUnwrap(
                        paragraph.measuredSize(.init(width: width, height: nil), textView: textView, coordinator: coordinator)
                    )

                    XCTAssertEqual(premeasured, directViewSize.height, accuracy: 0.001)
                    XCTAssertEqual(directAttrHeight, directViewSize.height, accuracy: 0.001)

                    let layoutManager = try XCTUnwrap(textView.textLayoutManager)
                    layoutManager.ensureLayout(for: layoutManager.documentRange)
                    var lastFragmentMaxY: CGFloat = 0
                    layoutManager.enumerateTextLayoutFragments(
                        from: layoutManager.documentRange.location,
                        options: [.ensuresLayout]
                    ) { fragment in
                        lastFragmentMaxY = max(lastFragmentMaxY, fragment.layoutFragmentFrame.maxY)
                        if let lastLine = fragment.textLineFragments.last {
                            lastFragmentMaxY = max(lastFragmentMaxY, fragment.layoutFragmentFrame.minY + lastLine.typographicBounds.maxY)
                        }
                        return true
                    }
                    XCTAssertGreaterThanOrEqual(
                        premeasured,
                        lastFragmentMaxY,
                        "Pure TextKit 2 height (\(premeasured)) must never clip final line (\(lastFragmentMaxY)) at width=\(width), spacing=\(spacing)"
                    )
                }
            }
        }
    }

    func testSizeThatFitsDefersBackdropMutationToLayoutAndLinkHitTakesPrecedenceOverHighlight() throws {
        let text = "Read the specification link inside a highlighted sentence."
        let linkRange = NSRange(try XCTUnwrap(text.range(of: "specification link")), in: text)
        let linkURL = try XCTUnwrap(URL(string: "https://example.com/spec"))
        let spans = [RichSpan(start: linkRange.location, end: linkRange.location + linkRange.length, kind: "link", href: linkURL.absoluteString)]
        let annotation = ReaderAnnotation(
            id: "ann-yellow-link",
            itemID: "item-1",
            articleID: "art-1",
            articleTitle: "Specification",
            sourceDomain: "example.com",
            locatorID: "blk_1",
            utf16Start: 0,
            utf16Length: text.utf16.count,
            quotedText: text,
            track: .original,
            presentationStyle: .highlight,
            color: .yellow
        )
        let paragraph = TextKit2ParagraphView(
            text: text,
            font: .systemFont(ofSize: 18),
            lineSpacing: 6,
            primaryColor: .label,
            dimmedColor: .secondaryLabel,
            locatorID: "blk_1",
            isNarrationTrack: false,
            paragraphAnnotations: [annotation],
            richSpans: spans
        )
        let textView = UITextView(usingTextLayoutManager: true)
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.widthTracksTextView = false
        let mutable = NSMutableAttributedString(
            string: text,
            attributes: [.font: UIFont.systemFont(ofSize: 18), .foregroundColor: UIColor.label]
        )
        mutable.addAttribute(.link, value: linkURL, range: linkRange)
        textView.attributedText = mutable

        let coordinator = paragraph.makeCoordinator()
        coordinator.lastResolvedHighlights = [
            TextKit2ParagraphView.ResolvedHighlight(
                annotation: annotation,
                quote: text,
                range: NSRange(location: 0, length: text.utf16.count),
                color: .yellow,
                style: .highlight,
                hasNote: false,
                backend: .minimalTightBackdrop
            )
        ]

        // 1. Before layout (bounds == .zero), measuredSize must NOT allocate/mutate CAShapeLayer backdrops.
        let fitted = try XCTUnwrap(
            paragraph.measuredSize(.init(width: 320, height: nil), textView: textView, coordinator: coordinator)
        )
        XCTAssertNil(coordinator.yellowBackdropLayer, "sizeThatFits must defer CAShapeLayer creation to layout")
        XCTAssertTrue(coordinator.needsBackdropRefresh)

        // 2. Once layout assigns bounds and flushes deferred backdrops, the yellow layer materializes.
        textView.frame = CGRect(origin: .zero, size: fitted)
        coordinator.flushDeferredBackdropsIfNeeded(on: textView)
        XCTAssertNotNil(coordinator.yellowBackdropLayer)

        // 3. Link hit-test inside the highlighted range resolves the link URL so handleTap opens the link instead of highlight menu.
        let layoutManager = try XCTUnwrap(textView.textLayoutManager)
        let contentManager = try XCTUnwrap(layoutManager.textContentManager)
        let docStart = contentManager.documentRange.location
        let startLoc = try XCTUnwrap(contentManager.location(docStart, offsetBy: linkRange.location))
        let endLoc = try XCTUnwrap(contentManager.location(startLoc, offsetBy: linkRange.length))
        let linkTextRange = try XCTUnwrap(NSTextRange(location: startLoc, end: endLoc))
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        var linkMidpoint: CGPoint?
        layoutManager.enumerateTextSegments(in: linkTextRange, type: .highlight, options: []) { _, frame, _, _ in
            if frame.width > 1 {
                linkMidpoint = CGPoint(x: frame.midX, y: frame.midY)
                return false
            }
            return true
        }
        let tapPoint = try XCTUnwrap(linkMidpoint)
        XCTAssertEqual(coordinator.hitTestLink(at: tapPoint, in: textView), linkURL)
    }

    func testTranscriptReaderUsesReaderDepthLeaseAndDefersProgressWritesOffRowOnAppear() throws {
        let transcriptURL = try XCTUnwrap(
            resolveRepoFile(relativePath: "ios/Apps/ReaderPodApp/SharedUI/TranscriptReaderView.swift"),
            "Expected TranscriptReaderView.swift in worktree"
        )
        let source = try String(contentsOf: transcriptURL, encoding: .utf8)

        XCTAssertTrue(source.contains("@State private var depthLease = ReaderDepthLease()"))
        XCTAssertTrue(source.contains("depthLease.acquire(store: store)"))
        XCTAssertTrue(source.contains("depthLease.release("))
        XCTAssertFalse(source.contains("activeReaderDepth += 1"))
        XCTAssertFalse(source.contains("activeReaderDepth - 1"))
        XCTAssertTrue(source.contains(".onScrollPhaseChange"))

        // Row onAppear must only buffer visible locators and never write GRDB directly.
        let rowLoopStart = try XCTUnwrap(source.range(of: "ForEach(displayedSegments)"))
        let scrollEnd = try XCTUnwrap(source.range(of: "depthLease.acquire(store: store)"))
        let rowSlice = String(source[rowLoopStart.lowerBound..<scrollEnd.lowerBound])
        XCTAssertTrue(rowSlice.contains("progressBuffer.noteVisible("))
        XCTAssertFalse(rowSlice.contains("updateReadingProgress("))
        XCTAssertFalse(rowSlice.contains("recordScrollProgress("))

        let store = ReaderPodAppStore()
        XCTAssertEqual(store.activeReaderDepth, 0)
        let lease = ReaderDepthLease()
        lease.acquire(store: store)
        lease.acquire(store: store)
        XCTAssertEqual(store.activeReaderDepth, 1, "ReaderDepthLease must be idempotent across repeated onAppear")
        lease.release(isShowingAuthorDetail: false, hasPushedSimilar: false)
        XCTAssertEqual(store.activeReaderDepth, 0)

        let buffer = TranscriptScrollProgressBuffer()
        buffer.noteVisible("trn_v1_001")
        buffer.noteVisible("trn_v1_002")
        XCTAssertTrue(buffer.isVisible("trn_v1_002"))
        XCTAssertEqual(buffer.drainVisible(), ["trn_v1_001", "trn_v1_002"])
        XCTAssertTrue(buffer.drainVisible().isEmpty, "Repeated idle phase without new visible rows must not re-flush GRDB")
        buffer.noteHidden("trn_v1_001")
        XCTAssertFalse(buffer.isVisible("trn_v1_001"))
    }

    private func resolveRepoFile(relativePath: String) -> URL? {
        var seeds: [URL] = [
            Bundle(for: Self.self).bundleURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        ]
        for envKey in [
            "XCTestBundlePath",
            "XCTestConfigurationFilePath",
            "DYLD_FRAMEWORK_PATH",
            "__XPC_DYLD_FRAMEWORK_PATH",
            "DYLD_LIBRARY_PATH",
            "READERPOD_WORKTREE_ROOT",
            "GITHUB_WORKSPACE",
            "SRCROOT",
            "PROJECT_DIR"
        ] {
            if let rawValue = ProcessInfo.processInfo.environment[envKey], !rawValue.isEmpty {
                for segment in rawValue.split(separator: ":").map(String.init) where !segment.isEmpty {
                    seeds.append(URL(fileURLWithPath: segment))
                }
            }
        }
        let rawFile = #filePath
        if !rawFile.hasPrefix("/^") {
            seeds.append(URL(fileURLWithPath: rawFile))
        }
        for seed in seeds {
            var cursor = seed
            for _ in 0..<10 {
                let candidate = cursor.appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    func testInlineArticleSummaryCacheKeyStaysConsistentAcrossSummaryLanguageModes() {
        let suiteName = "ReaderParagraphSizingTests.SummaryKey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = LanguagePreferences(defaults: defaults)
        prefs.followsSystemLanguage = false
        prefs.preferredReadingLanguage = .zhHans

        let englishBlocks = [
            ContentBlock(
                locatorID: "blk_0",
                position: 0,
                blockType: "paragraph",
                plainText: "This long-form English article explains how modern layout engines measure typography without layout shifts."
            )
        ]
        let detected = LanguagePreferences.detectArticleLanguage(
            title: "Modern Typography Without Layout Shifts",
            blocks: englishBlocks
        )

        // When folioSummaryLanguageMode is .matchArticle ("en") while preferredReadingLanguage is .zhHans,
        // InlineArticleSummaryCard init and .task(id:) MUST resolve the exact same language ("en") & cache key.
        prefs.folioSummaryLanguageMode = .matchArticle
        let resolvedMatch = InlineArticleSummaryCard.summaryLanguage(preferences: prefs, articleLanguage: detected)
        XCTAssertEqual(resolvedMatch, SupportedLanguage.en)
        XCTAssertEqual(resolvedMatch, prefs.resolvedSummaryLanguage(articleLanguage: detected))
        let matchKeyA = ArticleAISummaryCache.cacheKey(
            canonicalURL: "https://example.com/typography",
            articleID: "art-typo",
            itemID: "item-typo",
            language: resolvedMatch
        )
        let matchKeyB = ArticleAISummaryCache.cacheKey(
            canonicalURL: "https://example.com/typography",
            articleID: "art-typo",
            itemID: "item-typo",
            language: prefs.resolvedSummaryLanguage(articleLanguage: detected)
        )
        XCTAssertEqual(matchKeyA, matchKeyB)

        prefs.folioSummaryLanguageMode = .pinned(.ja)
        let resolvedPinned = InlineArticleSummaryCard.summaryLanguage(preferences: prefs, articleLanguage: detected)
        XCTAssertEqual(resolvedPinned, SupportedLanguage.ja)

        prefs.folioSummaryLanguageMode = .myLanguage
        let resolvedMyLang = InlineArticleSummaryCard.summaryLanguage(preferences: prefs, articleLanguage: detected)
        XCTAssertEqual(resolvedMyLang, SupportedLanguage.zhHans)
    }

    private func findFirstTextView(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView { return textView }
        for subview in view.subviews {
            if let found = findFirstTextView(in: subview) { return found }
        }
        return nil
    }
}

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
}

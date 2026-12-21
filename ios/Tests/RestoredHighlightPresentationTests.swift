import ReaderPodCore
@testable import ReaderPod
import UIKit
import XCTest

@MainActor
final class RestoredHighlightPresentationTests: XCTestCase {
    func testSavedHighlightsKeepTheirColorsPositionsAndNotesOnBothTracks() throws {
        let db = try ReaderPodDatabase.inMemory()
        let date = Date(timeIntervalSince1970: 1_760_000_000)
        let quote = "月光 📚 and a river"
        for color in ReaderPod.HighlightColor.allCases {
            for style in HighlightPresentationStyle.allCases {
                for track in HighlightTrack.allCases {
                    for note in ["", "重读这段 ✍️"] {
                        let saved = ReaderAnnotation(
                            id: "saved", itemID: "item", articleID: "article", articleTitle: "夜读",
                            sourceDomain: "reader.example", locatorID: "p1", utf16Start: "📖 ".utf16.count,
                            utf16Length: quote.utf16.count, quotedText: quote, prefixContext: "📖 ", suffixContext: ".",
                            track: track, contentVersion: 3, presentationStyle: style, noteBody: note, color: color,
                            viewLanguage: track == .original ? "en" : "zh-Hans", createdAt: date, updatedAt: date
                        )
                        try db.upsertHighlight(saved.toNotebookHighlightRecord())
                        let row = try XCTUnwrap(db.fetchHighlight(id: saved.id))
                        let restored = ReaderAnnotation(from: row)
                        XCTAssertEqual(restored, saved)
                        let match = HighlightAnchorResolver.resolve(
                            anchor: restored.highlightAnchor(), in: "📖 \(quote).",
                            targetLocatorID: saved.locatorID, targetTrack: track
                        )
                        XCTAssertEqual(match.status, .exactOffset)
                        XCTAssertEqual(match.utf16Range?.length, quote.utf16.count)
                    }
                }
            }
        }
        XCTAssertEqual(try db.fetchHighlights(articleID: "article").count, 1)
    }

    func testAnUnusableSavedPositionDoesNotDiscardTheNoteOrAttachItToTheFirstCopy() throws {
        let db = try ReaderPodDatabase.inMemory()
        for start in [NSNotFound, Int.max - 1, -1] {
            let saved = ReaderAnnotation(
                itemID: "item", articleID: "article", articleTitle: "标题", sourceDomain: "reader.example",
                locatorID: "p", utf16Start: start, utf16Length: 2, quotedText: "月光", noteBody: "重读", color: .blue
            )
            try db.upsertHighlight(saved.toNotebookHighlightRecord())
            let restored = ReaderAnnotation(from: try XCTUnwrap(db.fetchHighlight(id: saved.id)))
            XCTAssertNil(restored.utf16Start)
            XCTAssertNil(restored.utf16Length)
            XCTAssertEqual(restored.quotedText, saved.quotedText)
            XCTAssertEqual(restored.noteBody, saved.noteBody)
            XCTAssertEqual(restored.color, saved.color)
            let result = HighlightAnchorResolver.resolve(
                anchor: restored.highlightAnchor(), in: "月光，月光", targetLocatorID: "p", targetTrack: .original
            )
            XCTAssertEqual(result.failureReason, .ambiguousQuote(matchCount: 2))
        }
    }

    func testAddingAHighlightOrNoteDoesNotMoveTextToAnotherLine() throws {
        let quote = "一条河流 📚 The river crosses the page from one side to the other. 月光落在河面上。"
        let text = "序言 " + quote + " 后记"
        let range = try XCTUnwrap(text.range(of: quote))
        let plain = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 21)])
        for width: CGFloat in [176, 353, 620] {
            let original = try lineRanges(plain, width: width)
            XCTAssertGreaterThan(original.count, 1)
            for color in ReaderPod.HighlightColor.allCases {
                for style in HighlightPresentationStyle.allCases {
                    for hasNote in [false, true] {
                        let marked = NSMutableAttributedString(attributedString: plain)
                        TextKit2HighlightPresentation.applyAttributes(
                            to: marked, range: NSRange(range, in: text), color: color, style: style, hasNote: hasNote
                        )
                        XCTAssertEqual(marked.string, text)
                        XCTAssertEqual(
                            try lineRanges(marked, width: width), original,
                            "Line breaks changed at width \(width) for \(color), \(style), note=\(hasNote)"
                        )
                    }
                }
            }
        }
    }

    private func lineRanges(_ text: NSAttributedString, width: CGFloat) throws -> [NSRange] {
        let view = UITextView(usingTextLayoutManager: true)
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.widthTracksTextView = false
        view.textContainer.size = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        view.attributedText = text
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        var ranges: [NSRange] = []
        manager.enumerateTextLayoutFragments(from: manager.documentRange.location, options: [.ensuresLayout]) { fragment in
            ranges.append(contentsOf: fragment.textLineFragments.map(\.characterRange))
            return true
        }
        return ranges
    }
}

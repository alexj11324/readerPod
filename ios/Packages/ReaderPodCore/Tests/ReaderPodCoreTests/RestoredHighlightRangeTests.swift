import Foundation
import ReaderPodCore
import Testing

@Suite("Restoring selections from older reading sessions")
struct RestoredHighlightRangeTests {
    @Test("Invalid positions never masquerade as a selection at the beginning of a paragraph")
    func invalidPositions() throws {
        for (start, length) in [
            (-1, 4), (Int.min, 4), (0, 0), (4, -1), (NSNotFound, 4), (Int.max - 2, 4), (1, Int.max)
        ] {
            let data = try JSONEncoder().encode(["location": start, "length": length])
            let decoded = try JSONDecoder().decode(UTF16TextRange.self, from: data)
            for selection in [
                UTF16TextRange(location: start, length: length),
                UTF16TextRange(nsRange: NSRange(location: start, length: length)),
                decoded
            ] {
                #expect(selection.isEmpty, "Unexpected selection for \(start), \(length)")
                #expect(!selection.contains(utf16Offset: 0))
                #expect(HighlightAnchorResolver.swiftRange(for: selection, in: "book book") == nil)
            }
        }
    }

    @Test("Usable selections survive encoding even when the end equals the largest valid offset")
    func preserveUsableRanges() throws {
        for length in [1, 2, 20, 1_024] {
            for start in [0, 1, 6, Int.max - length] {
                let range = try #require(UTF16TextRange.selection(start: start, length: length))
                let decoded = try JSONDecoder().decode(UTF16TextRange.self, from: JSONEncoder().encode(range))
                #expect(decoded.location == start)
                #expect(decoded.length == length)
                #expect(decoded.contains(utf16Offset: start))
                #expect(!decoded.contains(utf16Offset: start + length))
                #expect(UTF16TextRange(nsRange: decoded.nsRange) == decoded)
            }
        }
    }

    @Test("An unusable saved position preserves a unique quote but never guesses among repeats")
    func recoverOnlyUniqueQuotes() throws {
        for quote in ["book", "月光", "📚", "café"] {
            for start in [Int.min, -1, NSNotFound, Int.max - 1] {
                let anchor = HighlightAnchor(
                    locatorID: "p", utf16Start: start, utf16Length: quote.utf16.count, quotedText: quote
                )
                var fields = try #require(
                    JSONSerialization.jsonObject(with: JSONEncoder().encode(anchor)) as? [String: Any]
                )
                fields["utf16Start"] = start
                fields["utf16Length"] = quote.utf16.count
                let restored = try JSONDecoder().decode(
                    HighlightAnchor.self, from: JSONSerialization.data(withJSONObject: fields)
                )
                for input in [anchor, restored] {
                    #expect(input.explicitRange == nil)
                    let unique = HighlightAnchorResolver.resolve(
                        anchor: input, in: "📖 \(quote).", targetLocatorID: "p", targetTrack: .original
                    )
                    #expect(unique.utf16Range == UTF16TextRange(location: 3, length: quote.utf16.count))
                    let repeated = HighlightAnchorResolver.resolve(
                        anchor: input, in: "\(quote) \(quote)", targetLocatorID: "p", targetTrack: .original
                    )
                    #expect(repeated.failureReason == .ambiguousQuote(matchCount: 2))
                    #expect(repeated.utf16Range == nil)
                }
            }
        }
    }
}

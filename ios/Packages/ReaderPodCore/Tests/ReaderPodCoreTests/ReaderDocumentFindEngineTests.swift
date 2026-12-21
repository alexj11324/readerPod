import Foundation
import ReaderPodCore
import Testing

@Suite("Reader Document Find Engine Tests (#47)")
struct ReaderDocumentFindEngineTests {

    @Test("Counts exact occurrences across paragraphs (3 + 2 = 5) instead of matching block count")
    func exactOccurrenceCountingThreePlusTwoEqualsFive() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_v1_0001_11111111",
                position: 0,
                blockType: "paragraph",
                plainText: "A river flows past; every river carries ideas; watch the River move."
            ),
            ContentBlock(
                locatorID: "blk_v1_0002_22222222",
                position: 1,
                blockType: "paragraph",
                plainText: "No matches in this bridge paragraph."
            ),
            ContentBlock(
                locatorID: "blk_v1_0003_33333333",
                position: 2,
                blockType: "paragraph",
                plainText: "Drink from the river without trying to drain the whole river."
            )
        ]

        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "doc-1",
            blocks: blocks,
            displayMode: .original,
            translatedTextForBlock: { _ in nil }
        )

        let result = ReaderDocumentFindEngine.search(query: "river", in: snapshot)
        #expect(result.totalCount == 5)
        #expect(result.matches(for: "blk_v1_0001_11111111", track: .original).count == 3)
        #expect(result.matches(for: "blk_v1_0002_22222222", track: .original).isEmpty)
        #expect(result.matches(for: "blk_v1_0003_33333333", track: .original).count == 2)

        // Stepping forward walks 0 -> 1 -> 2 -> 3 -> 4 -> wraps to 0
        #expect(result.steppedIndex(from: nil, forward: true) == 0)
        #expect(result.steppedIndex(from: 0, forward: true) == 1)
        #expect(result.steppedIndex(from: 2, forward: true) == 3)
        #expect(result.steppedIndex(from: 4, forward: true) == 0)
        // Stepping backward wraps 0 -> 4
        #expect(result.steppedIndex(from: 0, forward: false) == 4)
        #expect(result.matches[3].locatorID == "blk_v1_0003_33333333")
        #expect(result.matches[3].occurrenceIndexInSegment == 0)
        #expect(result.matches[4].occurrenceIndexInSegment == 1)
    }

    @Test("Find visits each occurrence once in both directions regardless of paragraph breaks")
    func allMatchesRemainReachableAcrossParagraphSplits() throws {
        for total in [0, 1, 2, 3, 4, 5, 6, 15] {
            for split in 0...total {
                // Include an unmatched paragraph and vary which side holds the repeated word.
                let counts = [split, 0, total - split]
                let blocks = counts.enumerated().map { position, repeats in
                    ContentBlock(
                        locatorID: "paragraph-\(position)",
                        position: position,
                        blockType: "paragraph",
                        plainText: "Bank. " + String(repeating: "River flows. ", count: repeats)
                    )
                }
                let snapshot = ReaderDocumentFindEngine.makeSnapshot(
                    documentSignature: "find-\(total)-\(split)", blocks: blocks,
                    displayMode: .original, translatedTextForBlock: { _ in nil }
                )
                let result = ReaderDocumentFindEngine.search(query: "river", in: snapshot)
                try #require(result.totalCount == total)
                for block in blocks {
                    let hits = result.matches(for: block.locatorID, track: .original)
                    #expect(hits.map(\.occurrenceIndexInSegment) == Array(0..<counts[block.position]))
                }
                for forward in [true, false] {
                    let order = forward ? Array(0..<total) : Array((0..<total).reversed())
                    #expect(result.steppedIndex(from: nil, forward: forward) == order.first)
                    for start in order.indices {
                        var current = order[start]
                        for expected in order.dropFirst(start + 1) + order.prefix(start + 1) {
                            current = try #require(result.steppedIndex(from: current, forward: forward))
                            #expect(current == expected)
                        }
                    }
                }
            }
        }
    }

    @Test("Bilingual mode indexes both original and translation tracks in exact reading order")
    func bilingualModeIndexesOriginalAndTranslationTracks() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_v1_0001_aaaaaaaa",
                position: 0,
                blockType: "paragraph",
                plainText: "Apple Silicon improves TextKit performance."
            ),
            ContentBlock(
                locatorID: "blk_v1_0002_bbbbbbbb",
                position: 1,
                blockType: "paragraph",
                plainText: "TextKit 2 renders smoothly."
            )
        ]
        let translations: [String: String] = [
            "blk_v1_0001_aaaaaaaa": "Apple 芯片提升了 TextKit 的渲染性能。",
            "blk_v1_0002_bbbbbbbb": "TextKit 2 渲染非常流畅，河流般顺滑。"
        ]

        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "doc-bilingual",
            blocks: blocks,
            displayMode: .bilingual,
            translatedTextForBlock: { translations[$0.locatorID] }
        )

        let textKitResult = ReaderDocumentFindEngine.search(query: "TextKit", in: snapshot)
        #expect(textKitResult.totalCount == 4)
        #expect(textKitResult.matches.map(\.track) == [.original, .translation, .original, .translation])
        #expect(textKitResult.matches.map(\.locatorID) == [
            "blk_v1_0001_aaaaaaaa",
            "blk_v1_0001_aaaaaaaa",
            "blk_v1_0002_bbbbbbbb",
            "blk_v1_0002_bbbbbbbb"
        ])

        let cjkResult = ReaderDocumentFindEngine.search(query: "河流", in: snapshot)
        #expect(cjkResult.totalCount == 1)
        #expect(cjkResult.matches.first?.track == .translation)
        #expect(cjkResult.matches.first?.locatorID == "blk_v1_0002_bbbbbbbb")
    }

    @Test("Full translation mode searches translated track and falls back cleanly for untranslated/code blocks")
    func fullTranslationModeTracksAndFallbacks() {
        let blocks = [
            ContentBlock(locatorID: "blk-1", position: 0, blockType: "paragraph", plainText: "Original prose"),
            ContentBlock(locatorID: "blk-2", position: 1, blockType: "code", plainText: "let river = 42")
        ]
        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "doc-ft",
            blocks: blocks,
            displayMode: .fullTranslation,
            translatedTextForBlock: { $0.locatorID == "blk-1" ? "中文译文里的 river 示例" : nil }
        )
        let result = ReaderDocumentFindEngine.search(query: "river", in: snapshot)
        #expect(result.totalCount == 2)
        #expect(result.matches[0].track == .translation)
        #expect(result.matches[1].track == .original)
    }

    @Test("Respects case-sensitive, starts-with, and full-word search options including CJK text")
    func respectsSearchOptionsIncludingCJK() {
        let blocks = [
            ContentBlock(
                locatorID: "blk_v1_0001_cccccccc",
                position: 0,
                blockType: "paragraph",
                plainText: "River riverside river RIVER 河流"
            )
        ]
        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "doc-opts",
            blocks: blocks,
            displayMode: .original,
            translatedTextForBlock: { _ in nil }
        )

        #expect(ReaderDocumentFindEngine.search(query: "river", in: snapshot).totalCount == 4)

        let caseSensitiveRes = ReaderDocumentFindEngine.search(
            query: "River",
            in: snapshot,
            options: ReaderFindSearchOptions(caseSensitive: true)
        )
        #expect(caseSensitiveRes.totalCount == 1)
        #expect(caseSensitiveRes.matches.first?.utf16Range == UTF16TextRange(location: 0, length: 5))

        let fullWordRes = ReaderDocumentFindEngine.search(
            query: "river",
            in: snapshot,
            options: ReaderFindSearchOptions(caseSensitive: false, wordMatchMode: .fullWord)
        )
        #expect(fullWordRes.totalCount == 3)

        let cjkFullWord = ReaderDocumentFindEngine.search(
            query: "河流",
            in: snapshot,
            options: ReaderFindSearchOptions(caseSensitive: false, wordMatchMode: .fullWord)
        )
        #expect(cjkFullWord.totalCount == 1)
    }

    @Test("UTF-16 offsets stay exact after surrogate-pair emoji characters")
    func emojiUTF16OffsetsExact() {
        let blocks = [
            ContentBlock(locatorID: "blk-emoji", position: 0, blockType: "paragraph", plainText: "🌊 river 🌊 river")
        ]
        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "doc-emoji",
            blocks: blocks,
            displayMode: .original,
            translatedTextForBlock: { _ in nil }
        )
        let result = ReaderDocumentFindEngine.search(query: "river", in: snapshot)
        #expect(result.totalCount == 2)
        // "🌊" = 2 UTF-16 units, " " = 1 => first "river" starts at UTF-16 offset 3
        #expect(result.matches[0].utf16Range == UTF16TextRange(location: 3, length: 5))
        // "🌊 river 🌊 " = 2 + 1 + 5 + 1 + 2 + 1 = 12 => second "river" starts at UTF-16 offset 12
        #expect(result.matches[1].utf16Range == UTF16TextRange(location: 12, length: 5))
    }

    @Test("Initial match selection starts from current viewport locator when reading mid-article")
    func initialMatchStartsNearCurrentViewportLocator() {
        let blocks = [
            ContentBlock(locatorID: "blk-0", position: 0, blockType: "paragraph", plainText: "focus here"),
            ContentBlock(locatorID: "blk-1", position: 1, blockType: "paragraph", plainText: "nothing"),
            ContentBlock(locatorID: "blk-2", position: 2, blockType: "paragraph", plainText: "focus mid-article"),
            ContentBlock(locatorID: "blk-3", position: 3, blockType: "paragraph", plainText: "focus end")
        ]
        let snapshot = ReaderDocumentFindEngine.makeSnapshot(
            documentSignature: "doc-mid",
            blocks: blocks,
            displayMode: .original,
            translatedTextForBlock: { _ in nil }
        )
        let result = ReaderDocumentFindEngine.search(query: "focus", in: snapshot)
        #expect(result.totalCount == 3)
        #expect(result.initialMatchIndex(preferredLocatorID: "blk-1", segmentOrder: snapshot.locatorOrder) == 1)
        #expect(result.initialMatchIndex(preferredLocatorID: "blk-3", segmentOrder: snapshot.locatorOrder) == 2)
        #expect(result.initialMatchIndex(preferredLocatorID: "missing", segmentOrder: snapshot.locatorOrder) == 0)
    }
}

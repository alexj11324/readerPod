import Foundation
import ReaderPodCore
import Testing

@Suite("Translation and Folio history")
struct ReadingToolsHistoryPropertyTests {
    @Test("Translation starts at or below the viewport and never repeats a completed paragraph")
    func translationProgress() {
        for count in [1, 8, 10, 41] {
            for strideLength in [2, 3, 7] {
                let blocks = (0..<count).map { position in
                    TranslationViewportBlockDescriptor(
                        locatorID: "p\(position)",
                        isTranslatable: position % strideLength != 0,
                        isTranslated: position % 5 == 0
                    )
                }
                for anchor in blocks.indices {
                    let remaining = blocks[anchor...].filter { $0.isTranslatable && !$0.isTranslated }
                    for limit in [1, 4, 9] {
                        let plan = TranslationViewportPlanner.plan(
                            blocks: blocks, anchorIndex: anchor, lookaheadTarget: count,
                            visibleImmediateWindow: count, maxBlocksPerCycle: limit
                        )
                        #expect(plan.hasVisibleUntranslated == !remaining.isEmpty)
                        #expect(plan.locatorIDsToTranslate == remaining.prefix(limit).map(\.locatorID))
                    }
                }
            }
        }
    }

    @Test("A new headline invalidates the older translation without invalidating equivalent whitespace")
    func titleEditionIdentity() {
        for article in ["brief", "analysis", "每日", "文-101"] {
            let key = { (text: String) in
                TranslationViewportPlanner.titleCacheLocatorID(articleID: article, originalTitle: text)
            }
            let titles = ["An early headline", "A revised headline", "今日简报", "后续报道"]
            for title in titles {
                #expect(key(title) == key("  \(title)\n"))
                #expect(key(title) != key(""))
                let other = TranslationViewportPlanner.titleCacheLocatorID(
                    articleID: "other", originalTitle: title
                )
                #expect(key(title) != other)
            }
            #expect(Set(titles.map(key)).count == titles.count)
        }
    }

    @Test("Folio distinguishes finished, interrupted and failed answers at every byte split")
    func messageBoundaries() {
        let endings: [(String, VercelUIMessageStreamEvent)] = [
            (#"{"type":"finish","finishReason":"stop"}"#, .finish(finishReason: "stop")),
            (#"{"type":"abort","reason":"cancel"}"#, .abort(reason: "cancel")),
            (#"{"type":"error","errorText":"unavailable"}"#, .error("unavailable"))
        ]
        let delta = #"{"type":"text-delta","id":"a","delta":"简报 📖 — café"}"#
        let citation = #"{"type":"data-citations","data":[{"locator_id":"p2","quoted_text":"第一段"}]}"#
        let prefix: [VercelUIMessageStreamEvent] = [
            .textDelta(id: "a", delta: "简报 📖 — café"),
            .dataCitations([VercelUICitation(locatorID: "p2", quotedText: "第一段")])
        ]
        for newline in ["\n", "\r\n", "\r"] {
            let separator = newline + newline
            let intro = "data: \(delta)" + separator + "data: \(citation)" + separator
            for (payload, event) in endings {
                let wire = Array((intro + "data: \(payload)" + separator).utf8)
                let expected = prefix + [event]
                for split in 0...wire.count {
                    var decoder = VercelUIMessageStreamDecoder()
                    var received = decoder.feed(wire.prefix(split))
                    received += decoder.feed(wire.dropFirst(split))
                    received += decoder.finish()
                    #expect(received == expected)
                }
                let tail = Array(("data: " + payload).utf8)
                for split in 0..<tail.count {
                    var decoder = VercelUIMessageStreamDecoder()
                    var received = decoder.feed(intro.utf8)
                    received += decoder.feed(tail.prefix(split))
                    received += decoder.finish()
                    #expect(received == prefix)
                }
            }
        }
    }

    @Test("Mixed-language emphasis survives reformatting and code remains literal")
    func emphasisAndCode() {
        for delimiter in ["*", "**"] {
            for title in ["「书」", "《The Book》", "“答案”", "（第2版）"] {
                let phrase = "阅读" + delimiter + title + delimiter + "之后"
                let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(phrase)
                #expect(normalized.replacingOccurrences(of: "\u{200B}", with: "") == phrase)
                #expect(FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(normalized) == normalized)
                let inline = "\u{60}" + phrase + "\u{60}"
                #expect(FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(inline) == inline)
                let fenced = "~~~\n" + phrase + "\n~~~"
                #expect(FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(fenced) == fenced)
            }
        }
    }
}

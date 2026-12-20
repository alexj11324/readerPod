import Foundation
import ReaderPodCore
import Testing

@Suite("Reader history across revisions, languages and playback")
struct ReaderHistoryPropertyTests {
    @Test("A highlight and a search match point to the same quote after a paragraph moves")
    func highlightAfterRevision() throws {
        for quote in ["The river", "这一句话", "café", "🧑🏽‍💻", "e\u{301}cho"] {
            for lead in ["", "第一节  ", "📚 Foreword — ", "مقدمة "] {
                let old = "Earlier version begins here. " + quote + " End of first paragraph."
                let selection = UTF16TextRange(
                    location: "Earlier version begins here. ".utf16.count, length: quote.utf16.count
                )
                let revised = lead + old
                let expected = UTF16TextRange(
                    location: selection.location + lead.utf16.count, length: selection.length
                )
                for track in HighlightTrack.allCases {
                    let anchor = try #require(HighlightAnchorResolver.makeAnchor(
                        locatorID: "old", in: old, selectedUTF16Range: selection, track: track,
                        viewLanguage: track == .original ? "en" : "zh-Hans", contentVersion: 1
                    ))
                    let aliases = ["old": "intermediate", "intermediate": "current"]
                    let resolved = HighlightAnchorResolver.resolve(
                        anchor: anchor, in: revised, targetLocatorID: "current",
                        targetTrack: track, locatorAliases: aliases
                    )
                    #expect(resolved.utf16Range == expected)
                    let snapshot = ReaderDocumentFindSnapshot(
                        documentSignature: "revision-2",
                        segments: [FindSearchableSegment(locatorID: "current", track: track, text: revised)]
                    )
                    let found = ReaderDocumentFindEngine.search(query: quote, in: snapshot)
                    #expect(found.totalCount == 1)
                    #expect(found.matches.first?.utf16Range == expected)
                    #expect(found.matches.first?.track == track)
                    let wrongTrack: HighlightTrack = track == .original ? .translation : .original
                    let unrelated = HighlightAnchorResolver.resolve(
                        anchor: anchor, in: revised, targetLocatorID: "current",
                        targetTrack: wrongTrack, locatorAliases: aliases
                    )
                    #expect(unrelated.utf16Range == nil)
                    #expect(unrelated.failureReason == .trackMismatch)
                }
            }
        }
    }

    @Test("Find visits each visible occurrence once in both directions across partial translations")
    func bilingualFindOrder() {
        let blocks = (0..<4).map { index in
            ContentBlock(
                locatorID: "p\(index)", position: index,
                blockType: index == 2 ? "code" : "paragraph", plainText: "📚 river \(index)"
            )
        }
        for mask in 0..<16 {
            for mode in ReadingDisplayMode.allCases {
                let snapshot = ReaderDocumentFindEngine.makeSnapshot(
                    documentSignature: "doc-\(mask)", blocks: blocks, displayMode: mode,
                    translatedTextForBlock: { block in
                        (mask & (1 << block.position)) == 0 ? nil : "河流 river \(block.position)"
                    }
                )
                let result = ReaderDocumentFindEngine.search(query: "river", in: snapshot)
                var expected = [FindSegmentKey]()
                for index in 0..<4 {
                    let translated = index != 2 && (mask & (1 << index)) != 0
                    if mode != .fullTranslation || !translated {
                        expected.append(FindSegmentKey(locatorID: "p\(index)", track: .original))
                    }
                    if mode != .original && translated {
                        expected.append(FindSegmentKey(locatorID: "p\(index)", track: .translation))
                    }
                }
                #expect(result.matches.map(\.segmentKey) == expected)
                for index in expected.indices {
                    let next = result.steppedIndex(from: index, forward: true)
                    #expect(next == (index + 1) % expected.count)
                    #expect(result.steppedIndex(from: next, forward: false) == index)
                }
            }
        }
    }

    @Test("The jump button points from every visible range to the active paragraph")
    func jumpToNarration() {
        let ids = (0..<8).map { "paragraph-\($0)" }
        for first in ids.indices {
            for last in first..<ids.count {
                let visible = Set(ids[first...last])
                for current in ids.indices {
                    for following in [false, true] {
                        let state = ReaderAudioFollowPolicy.evaluate(
                            isAudioActiveOnArticle: true, activeLocatorID: ids[current],
                            orderedLocatorIDs: ids, visibleLocatorIDs: visible, hasReportedVisibility: true,
                            centeredLocatorID: ids[(first + last) / 2], followsAudioPlayback: following
                        )
                        let outside = !(first...last).contains(current)
                        #expect(state.isScrolledAway == outside)
                        #expect(state.shouldShowJumpToPlaying == (outside || !following))
                        if outside {
                            #expect(state.isActiveBlockAboveViewport == (current < first))
                        }
                    }
                }
            }
        }
    }

    @Test("A partial refresh cannot replace a verified body or mark an incomplete web article as read")
    func bodyReplacementBoundaries() {
        for version in [1, 2, 91] {
            for current in [200, 1_000, 20_000] {
                let boundary = current * 7 / 10
                for length in [0, boundary - 1, boundary, current, current + 1] {
                    for incoming in BodyCompleteness.allCases {
                        let change = BodyCompletenessPolicy.evaluateUpdate(
                            currentCompleteness: .full, currentBlockCount: 8,
                            currentCharCount: current, currentContentVersion: version,
                            hasRenderedNonPlaceholderBody: true, incomingCompleteness: incoming,
                            incomingBlockCount: length == 0 ? 0 : 8,
                            incomingCharCount: length, incomingIsPaywall: false
                        )
                        let publish = incoming == .full && length >= boundary
                        #expect(change.shouldPublish == publish)
                        #expect(change.nextContentVersion == version + (publish ? 1 : 0))
                        #expect(change.nextCompleteness == .full)
                    }
                }
            }
        }
        for incoming in BodyCompleteness.allCases {
            for access in [AccessState.publicFull, .authorizedFull, .paywallPreview, .unsupportedFormat] {
                let complete = BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
                    bodyCompleteness: incoming, accessState: access, isTranscriptItem: false
                )
                let readable = access == .publicFull || access == .authorizedFull
                #expect(complete == (readable && incoming == .full))
            }
        }
    }
}

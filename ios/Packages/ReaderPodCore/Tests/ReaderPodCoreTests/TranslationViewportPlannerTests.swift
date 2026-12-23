import Foundation
import ReaderPodCore
import Testing

@Suite("Translation Viewport Lookahead Planner Tests")
struct TranslationViewportPlannerTests {

    @Test("Cold open selects 14 translatable prose blocks while skipping images, charts, and code")
    func coldOpenSkipsNonTranslatableBlocks() {
        var descriptors: [TranslationViewportBlockDescriptor] = []
        for idx in 0..<30 {
            let isNonProse = idx % 3 == 2 // Every 3rd block is an image/code/divider
            descriptors.append(
                TranslationViewportBlockDescriptor(
                    locatorID: "blk-\(idx)",
                    isTranslatable: !isNonProse,
                    isTranslated: false
                )
            )
        }

        let plan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: 0)
        #expect(plan.hasVisibleUntranslated == true)
        #expect(plan.locatorIDsToTranslate.count == TranslationViewportPlanner.maxBlocksPerCycle)
        #expect(plan.locatorIDsToTranslate.allSatisfy { id in
            let num = Int(id.replacingOccurrences(of: "blk-", with: "")) ?? -1
            return num % 3 != 2
        })
    }

    @Test("Does not chatter with 1-block requests while >= 8 translated prose blocks remain ahead")
    func skipsRedundantPrefetchAboveWatermark() {
        let descriptors = (0..<30).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: idx < 14
            )
        }

        // At anchor 0..6, 14..8 contiguous translated blocks remain ahead (>= 8).
        for anchor in 0...6 {
            let plan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: anchor)
            #expect(plan.locatorIDsToTranslate.isEmpty)
            #expect(plan.hasVisibleUntranslated == false)
        }
    }

    @Test("Proactively prefetches next chunk as soon as remaining translated runway drops below 8 blocks")
    func proactivePrefetchBeforeUserReachesUntranslatedBlocks() {
        let descriptors = (0..<30).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: idx < 14
            )
        }

        // At anchor 7, blocks 7..13 (7 blocks < 8 watermark) are still translated on screen,
        // so the planner proactively fetches blocks 14..22 in the background!
        let plan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: 7)
        #expect(plan.hasVisibleUntranslated == false)
        #expect(plan.locatorIDsToTranslate == (14...22).map { "blk-\($0)" })
    }

    @Test("Never translates blocks above anchorIndex to prevent above-viewport CLS jumps")
    func neverTranslatesAboveAnchor() {
        let descriptors = (0..<25).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: false
            )
        }

        let plan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: 10)
        #expect(plan.hasVisibleUntranslated == true)
        #expect(plan.locatorIDsToTranslate.first == "blk-10")
        #expect(plan.locatorIDsToTranslate.allSatisfy { id in
            let num = Int(id.replacingOccurrences(of: "blk-", with: "")) ?? -1
            return num >= 10
        })
    }

    @Test("Jumping to an untranslated mid-article section translates immediately")
    func jumpToUntranslatedSectionTranslatesImmediately() {
        let descriptors = (0..<40).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: idx < 10
            )
        }

        let plan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: 25)
        #expect(plan.hasVisibleUntranslated == true)
        #expect(plan.locatorIDsToTranslate == (25...38).map { "blk-\($0)" })
    }

    @Test("Top-of-article anchor starts at opening paragraph even when centered block is paragraph 2")
    func topOfArticleNeverSkipsOpeningParagraphs() {
        let descriptors = (0..<12).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: false
            )
        }
        // Blocks 0 & 1 sit in the top half of an 844pt viewport; block 2 sits near 45% midline (~380pt).
        let frames: [String: ReaderBlockVerticalFrame] = [
            "blk-0": ReaderBlockVerticalFrame(locatorID: "blk-0", minY: 160, maxY: 240),
            "blk-1": ReaderBlockVerticalFrame(locatorID: "blk-1", minY: 258, maxY: 330),
            "blk-2": ReaderBlockVerticalFrame(locatorID: "blk-2", minY: 348, maxY: 430),
            "blk-3": ReaderBlockVerticalFrame(locatorID: "blk-3", minY: 448, maxY: 600)
        ]

        let anchor = TranslationViewportPlanner.firstVisibleAnchorIndex(
            blocks: descriptors,
            frames: frames,
            viewportHeight: 844,
            isScrolledPastTop: false,
            fallbackLocatorID: "blk-2"
        )
        #expect(anchor == 0)

        let plan = TranslationViewportPlanner.plan(blocks: descriptors, anchorIndex: anchor)
        #expect(plan.locatorIDsToTranslate.prefix(3) == ["blk-0", "blk-1", "blk-2"])
    }

    @Test("Scrolled viewport anchor includes visible top-half paragraphs while excluding off-screen blocks above viewport")
    func scrolledViewportIncludesTopHalfButExcludesAboveViewport() {
        let descriptors = (0..<20).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: idx >= 12
            )
        }
        // blk-9 is fully off-screen above viewport; blk-10 has only 10pt peeking; blk-11 is visibly in top half;
        // blk-12 sits at 45% viewport midline.
        let frames: [String: ReaderBlockVerticalFrame] = [
            "blk-9": ReaderBlockVerticalFrame(locatorID: "blk-9", minY: -220, maxY: -40),
            "blk-10": ReaderBlockVerticalFrame(locatorID: "blk-10", minY: -120, maxY: 10),
            "blk-11": ReaderBlockVerticalFrame(locatorID: "blk-11", minY: 28, maxY: 210),
            "blk-12": ReaderBlockVerticalFrame(locatorID: "blk-12", minY: 228, maxY: 440),
            "blk-13": ReaderBlockVerticalFrame(locatorID: "blk-13", minY: 458, maxY: 700)
        ]

        let anchor = TranslationViewportPlanner.firstVisibleAnchorIndex(
            blocks: descriptors,
            frames: frames,
            viewportHeight: 844,
            isScrolledPastTop: true,
            fallbackLocatorID: "blk-12"
        )
        #expect(anchor == 11)

        // Scrolling back up brings blk-10 into view (maxY > 24) and immediately translates it.
        var scrolledUpFrames = frames
        scrolledUpFrames["blk-10"] = ReaderBlockVerticalFrame(locatorID: "blk-10", minY: -20, maxY: 96)
        let scrollUpAnchor = TranslationViewportPlanner.firstVisibleAnchorIndex(
            blocks: descriptors,
            frames: scrolledUpFrames,
            viewportHeight: 844,
            isScrolledPastTop: true,
            fallbackLocatorID: "blk-12"
        )
        #expect(scrollUpAnchor == 10)
    }

    @Test("Visible untranslated prose check drives toolbar spinner strictly from on-screen blocks")
    func visibleUntranslatedProseReflectsOnScreenBlocksOnly() {
        // Opening paragraphs 0..1 are untranslated while downstream blocks 2..12 ARE translated.
        let missingOpening = (0..<15).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: idx >= 2
            )
        }
        let topFrames: [String: ReaderBlockVerticalFrame] = [
            "blk-0": ReaderBlockVerticalFrame(locatorID: "blk-0", minY: 220, maxY: 480),
            "blk-1": ReaderBlockVerticalFrame(locatorID: "blk-1", minY: 498, maxY: 780)
        ]
        #expect(
            TranslationViewportPlanner.hasVisibleUntranslatedProse(
                blocks: missingOpening,
                frames: topFrames,
                viewportHeight: 844,
                anchorIndex: 0
            ) == true
        )

        // Once visible blocks 0..1 are translated, off-screen lookahead blocks 2..14 must NOT keep spinner spinning.
        let visibleDoneLookaheadPending = (0..<15).map { idx in
            TranslationViewportBlockDescriptor(
                locatorID: "blk-\(idx)",
                isTranslatable: true,
                isTranslated: idx < 2
            )
        }
        #expect(
            TranslationViewportPlanner.hasVisibleUntranslatedProse(
                blocks: visibleDoneLookaheadPending,
                frames: topFrames,
                viewportHeight: 844,
                anchorIndex: 0
            ) == false
        )
    }

    @Test("Title cache locator key changes when extracted page title replaces Discover RSS title")
    func titleCacheKeyInvalidatesWhenTitleChanges() {
        let rssKey = TranslationViewportPlanner.titleCacheLocatorID(
            articleID: "art-aeon-9242",
            originalTitle: "What was coding?"
        )
        let extractedKey = TranslationViewportPlanner.titleCacheLocatorID(
            articleID: "art-aeon-9242",
            originalTitle: "Programming existed before code. It will survive AI too | Aeon Essays"
        )
        #expect(rssKey != extractedKey)
        #expect(rssKey == TranslationViewportPlanner.titleCacheLocatorID(articleID: "art-aeon-9242", originalTitle: "  What was coding?\n"))
    }
}

@Suite("Translation Ordered Top-Down Reveal Buffer Tests")
struct TranslationOrderedRevealBufferTests {

    @Test("Ahead-of-frontier Batch 1 buffers while Batch 0 is in flight and flushes strictly top-down with 0ms delay when Batch 0 finishes")
    func parallelBatchesRevealStrictlyTopDown() {
        var buffer = TranslationOrderedRevealBuffer(batches: [
            ["p0", "p1", "p2", "p3"],
            ["p4", "p5", "p6", "p7"]
        ])

        #expect(buffer.frontierBatchIndex == 0)
        #expect(buffer.frontierBatchLocatorIDs == Set(["p0", "p1", "p2", "p3"]))
        #expect(buffer.canEmitStreamingDelta(batchIndex: 0, locatorID: "p0") == true)
        #expect(buffer.canEmitStreamingDelta(batchIndex: 0, locatorID: "p1") == false)
        #expect(buffer.canEmitStreamingDelta(batchIndex: 1, locatorID: "p4") == false)

        // Batch 1 arrives and finishes completely before Batch 0 delivers anything -> stays buffered!
        for idx in 4...7 {
            let emitted = buffer.receiveBlock(batchIndex: 1, locatorID: "p\(idx)", text: "译文\(idx)")
            #expect(emitted.isEmpty)
        }
        #expect(buffer.finishBatch(batchIndex: 1).isEmpty)
        #expect(buffer.frontierBatchIndex == 0)

        // Batch 0 delivers p0, p1, p2 sequentially -> reveals immediately in strict order
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "p0", text: "译文0") == [
            RevealedTranslationPair(locatorID: "p0", text: "译文0")
        ])
        #expect(buffer.canEmitStreamingDelta(batchIndex: 0, locatorID: "p1") == true)
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "p1", text: "译文1") == [
            RevealedTranslationPair(locatorID: "p1", text: "译文1")
        ])
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "p2", text: "译文2") == [
            RevealedTranslationPair(locatorID: "p2", text: "译文2")
        ])

        // Final block of Batch 0 immediately flushes p3 AND buffered Batch 1 (p4..p7) top-down!
        let finalFlush = buffer.receiveBlock(batchIndex: 0, locatorID: "p3", text: "译文3")
        #expect(finalFlush.map(\.locatorID) == ["p3", "p4", "p5", "p6", "p7"])
        #expect(buffer.frontierBatchIndex == 2)
        #expect(buffer.frontierBatchLocatorIDs.isEmpty)
        // Idempotent finishBatch after auto-advance
        #expect(buffer.finishBatch(batchIndex: 0).isEmpty)
    }

    @Test("Out-of-order SSE blocks within a single batch ([b2, b0, b1]) commit strictly b0 -> b1 -> b2")
    func withinBatchOutOfOrderBlocksRevealTopDown() {
        var buffer = TranslationOrderedRevealBuffer(batches: [["b0", "b1", "b2"]])

        // b2 arrives first -> buffered (cannot reveal ahead of b0/b1, and delta for b2 is gated off)
        #expect(buffer.canEmitStreamingDelta(batchIndex: 0, locatorID: "b2") == false)
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "b2", text: "T2").isEmpty)

        // b0 arrives -> reveals b0 immediately; b2 still waits for b1
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "b0", text: "T0") == [
            RevealedTranslationPair(locatorID: "b0", text: "T0")
        ])
        #expect(buffer.canEmitStreamingDelta(batchIndex: 0, locatorID: "b1") == true)

        // b1 arrives -> flushes b1 then buffered b2 in strict order!
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "b1", text: "T1") == [
            RevealedTranslationPair(locatorID: "b1", text: "T1"),
            RevealedTranslationPair(locatorID: "b2", text: "T2")
        ])
    }

    @Test("Partial or total failure of Batch 0 never deadlocks buffered Batch 1")
    func partialAndTotalFailureNeverDeadlockFollowingBatches() {
        // 1. Partial failure: Batch 0 receives only p0 and p2, then fails/closes while Batch 1 is buffered.
        var partial = TranslationOrderedRevealBuffer(batches: [
            ["p0", "p1", "p2", "p3"],
            ["p4", "p5"]
        ])
        #expect(partial.receiveBlock(batchIndex: 1, locatorID: "p4", text: "T4").isEmpty)
        #expect(partial.receiveBlock(batchIndex: 1, locatorID: "p5", text: "T5").isEmpty)
        #expect(partial.finishBatch(batchIndex: 1).isEmpty)

        #expect(partial.receiveBlock(batchIndex: 0, locatorID: "p0", text: "T0").map(\.locatorID) == ["p0"])
        #expect(partial.receiveBlock(batchIndex: 0, locatorID: "p2", text: "T2").isEmpty)

        let unblocked = partial.finishBatch(batchIndex: 0)
        #expect(unblocked.map(\.locatorID) == ["p2", "p4", "p5"])
        #expect(partial.frontierBatchIndex == 2)

        // 2. Total failure: Batch 0 delivers 0 blocks and settles -> Batch 1 flushes immediately.
        var total = TranslationOrderedRevealBuffer(batches: [
            ["p0", "p1"],
            ["p2", "p3"]
        ])
        #expect(total.receiveBlock(batchIndex: 1, locatorID: "p2", text: "T2").isEmpty)
        #expect(total.receiveBlock(batchIndex: 1, locatorID: "p3", text: "T3").isEmpty)
        #expect(total.finishBatch(batchIndex: 1).isEmpty)

        let flushed = total.finishBatch(batchIndex: 0)
        #expect(flushed.map(\.locatorID) == ["p2", "p3"])
    }

    @Test("Scroll pivot drain reuses buffered prefetch at or below new anchor without flushing above-viewport blocks")
    func scrollPivotDrainReusesPrefetchWithoutAboveViewportCLS() {
        var buffer = TranslationOrderedRevealBuffer(batches: [
            ["p0", "p1", "p2", "p3"],
            ["p4", "p5", "p6", "p7"],
            ["p8", "p9"]
        ])

        // p2 arrived out-of-order in stalled Batch 0; Batch 1 (p4..p7) fully prefetched into buffer.
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "p2", text: "T2").isEmpty)
        for idx in 4...7 {
            #expect(buffer.receiveBlock(batchIndex: 1, locatorID: "p\(idx)", text: "T\(idx)").isEmpty)
        }
        #expect(buffer.finishBatch(batchIndex: 1).isEmpty)

        // User scrolls to p4 -> allowed locators are p4..p19.
        // Must flush p4..p7 in strict order and MUST NOT flush above-viewport p2 (zero CLS)!
        let allowed = Set((4...19).map { "p\($0)" })
        let reused = buffer.drainBufferedTranslations(matchingAllowedLocators: allowed)
        #expect(reused.map(\.locatorID) == ["p4", "p5", "p6", "p7"])

        // Draining again is idempotent (already consumed)
        #expect(buffer.drainBufferedTranslations(matchingAllowedLocators: allowed).isEmpty)
    }

    @Test("Teardown drainAllBufferedTranslations preserves every buffered block across gaps and ahead-of-frontier batches in top-down order")
    func teardownDrainAllBufferedTranslationsPreservesEveryBlock() {
        var buffer = TranslationOrderedRevealBuffer(batches: [
            ["p0", "p1", "p2", "p3"],
            ["p4", "p5", "p6", "p7"],
            ["p8", "p9"]
        ])

        // p0 revealed immediately; p2 buffered behind missing p1; Batch 1 (p4..p7) and Batch 2 (p9) buffered ahead of frontier.
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "p0", text: "T0").map(\.locatorID) == ["p0"])
        #expect(buffer.receiveBlock(batchIndex: 0, locatorID: "p2", text: "T2").isEmpty)
        for idx in 4...7 {
            #expect(buffer.receiveBlock(batchIndex: 1, locatorID: "p\(idx)", text: "T\(idx)").isEmpty)
        }
        #expect(buffer.receiveBlock(batchIndex: 2, locatorID: "p9", text: "T9").isEmpty)

        let drained = buffer.drainAllBufferedTranslations()
        #expect(drained.map(\.locatorID) == ["p2", "p4", "p5", "p6", "p7", "p9"])
        #expect(drained.map(\.text) == ["T2", "T4", "T5", "T6", "T7", "T9"])
        #expect(buffer.frontierBatchIndex == 3)

        // Idempotent on second call
        #expect(buffer.drainAllBufferedTranslations().isEmpty)
    }
}

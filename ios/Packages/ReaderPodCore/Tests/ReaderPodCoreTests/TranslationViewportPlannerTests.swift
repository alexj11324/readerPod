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

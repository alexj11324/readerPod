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
}

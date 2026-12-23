import Foundation
import ReaderPodCore
import Testing

struct ReaderTypographyMetricsTests {
    private struct SeededGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUnit() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let top = (state >> 11) & 0x1F_FFFF_FFFF_FFFF
            return Double(top) / Double(1 << 53)
        }

        mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
            range.lowerBound + nextUnit() * (range.upperBound - range.lowerBound)
        }
    }

    @Test func defaultEditorialCalibrationMatchesAppleBooksAndCLREQRhythm() {
        let fontSize = 19.0
        let userLineSpacing = 8.0
        let cjkIntrinsic = 18.0 * 1.437 // NotoSerifSC-Regular at 18pt (0.95x optical scale)
        let latinIntrinsic = 19.0 * 1.000 // Newsreader-Regular at 19pt

        let cjk = ReaderTypographyMetrics.lineMetrics(
            fontSize: fontSize,
            userLineSpacing: userLineSpacing,
            isCJKDominant: true,
            intrinsicLineHeight: cjkIntrinsic
        )
        let latin = ReaderTypographyMetrics.lineMetrics(
            fontSize: fontSize,
            userLineSpacing: userLineSpacing,
            isCJKDominant: false,
            intrinsicLineHeight: latinIntrinsic
        )

        // Default CJK: ~30.0–31.5pt total line height (~1.68x–1.75x of 18pt optical CJK), visual gap ~12.0–13.5pt.
        #expect(cjk.targetLineHeight >= 30.0 && cjk.targetLineHeight <= 31.5)
        let cjkRatioToOptical18 = cjk.targetLineHeight / 18.0
        #expect(cjkRatioToOptical18 >= 1.68 && cjkRatioToOptical18 <= 1.75)
        #expect(cjk.estimatedInterLineGap >= 12.0 && cjk.estimatedInterLineGap <= 13.5)
        // Must NOT stack +10pt blindly on top of NotoSerifSC's 25.87pt intrinsic line height.
        #expect(cjk.effectiveLineSpacing < 6.0)
        #expect(cjk.minimumLineHeight >= cjkIntrinsic)

        // Default Latin: ~29–30.5pt total line height (~1.52x–1.60x of 19pt).
        #expect(latin.targetLineHeight >= 29.0 && latin.targetLineHeight <= 30.5)
        let latinRatio = latin.targetLineHeight / fontSize
        #expect(latinRatio >= 1.52 && latinRatio <= 1.60)
        #expect(latin.minimumLineHeight > latinIntrinsic)

        // Default paragraph spacing: ~26–30pt, clearly separated from wrapped lines.
        let cjkParaGap = ReaderTypographyMetrics.paragraphSpacing(
            fontSize: fontSize,
            userLineSpacing: userLineSpacing,
            isCJKDominant: true
        )
        let latinParaGap = ReaderTypographyMetrics.paragraphSpacing(
            fontSize: fontSize,
            userLineSpacing: userLineSpacing,
            isCJKDominant: false
        )
        #expect(cjkParaGap >= 26.0 && cjkParaGap <= 30.0)
        #expect(latinParaGap >= 26.0 && latinParaGap <= 30.0)
        #expect(cjkParaGap >= cjk.estimatedInterLineGap * 1.85)
        #expect(latinParaGap >= latin.estimatedInterLineGap * 1.85)
    }

    @Test func exhaustiveGridEnforcesParagraphSpacingFloorAndStrictMonotonicity() {
        let intrinsicProfiles: [(String, (Double, Bool) -> Double)] = [
            ("zero", { _, _ in 0.0 }),
            ("Newsreader+NotoSerifSC", { fs, cjk in cjk ? (fs * 0.95 * 1.437) : (fs * 1.000) }),
            ("Literata+Shippori", { fs, cjk in cjk ? (fs * 0.95 * 1.448) : (fs * 1.485) }),
            ("SourceSerif4+LXGW", { fs, cjk in cjk ? (fs * 0.95 * 1.317) : (fs * 1.371) })
        ]

        for (_, intrinsicFn) in intrinsicProfiles {
            for isCJK in [false, true] {
                for fontSizeInt in 14...28 {
                    let fs = Double(fontSizeInt)
                    for lineSpacingInt in 2...16 {
                        let ls = Double(lineSpacingInt)
                        let intrinsic = intrinsicFn(fs, isCJK)
                        let metrics = ReaderTypographyMetrics.lineMetrics(
                            fontSize: fs,
                            userLineSpacing: ls,
                            isCJKDominant: isCJK,
                            intrinsicLineHeight: intrinsic
                        )
                        let paraGap = ReaderTypographyMetrics.paragraphSpacing(
                            fontSize: fs,
                            userLineSpacing: ls,
                            isCJKDominant: isCJK
                        )

                        #expect(metrics.minimumLineHeight <= metrics.targetLineHeight + 0.0001)
                        #expect(metrics.maximumLineHeight >= metrics.targetLineHeight)
                        #expect(abs((metrics.minimumLineHeight + metrics.effectiveLineSpacing) - metrics.targetLineHeight) < 0.0001)
                        if intrinsic > 0 {
                            #expect(metrics.targetLineHeight >= intrinsic)
                        }

                        // Hard paragraph-spacing invariants across the entire parameter matrix.
                        #expect(paraGap >= 24.0)
                        #expect(paraGap >= fs * 1.25)
                        #expect(paraGap >= metrics.estimatedInterLineGap * 1.85)
                        #expect(paraGap >= metrics.estimatedInterLineGap * 1.75)

                        if fontSizeInt > 14 {
                            let prevFS = Double(fontSizeInt - 1)
                            let prevMetrics = ReaderTypographyMetrics.lineMetrics(
                                fontSize: prevFS,
                                userLineSpacing: ls,
                                isCJKDominant: isCJK,
                                intrinsicLineHeight: intrinsicFn(prevFS, isCJK)
                            )
                            let prevPara = ReaderTypographyMetrics.paragraphSpacing(
                                fontSize: prevFS,
                                userLineSpacing: ls,
                                isCJKDominant: isCJK
                            )
                            #expect(metrics.targetLineHeight > prevMetrics.targetLineHeight)
                            #expect(paraGap > prevPara)
                        }

                        if lineSpacingInt > 2 {
                            let prevLS = Double(lineSpacingInt - 1)
                            let prevMetrics = ReaderTypographyMetrics.lineMetrics(
                                fontSize: fs,
                                userLineSpacing: prevLS,
                                isCJKDominant: isCJK,
                                intrinsicLineHeight: intrinsic
                            )
                            let prevPara = ReaderTypographyMetrics.paragraphSpacing(
                                fontSize: fs,
                                userLineSpacing: prevLS,
                                isCJKDominant: isCJK
                            )
                            #expect(metrics.targetLineHeight > prevMetrics.targetLineHeight)
                            #expect(paraGap > prevPara)
                        }
                    }
                }
            }
        }
    }

    @Test func seededPropertySuitePreservesTypographyInvariantsAcrossContinuousInputs() {
        var rng = SeededGenerator(seed: 0x5245_4144_4552_504F)
        for _ in 0..<500 {
            let fs = rng.nextDouble(in: 14.0...28.0)
            let ls = rng.nextDouble(in: 2.0...16.0)
            let isCJK = rng.nextUnit() >= 0.5
            let intrinsicRatio = rng.nextDouble(in: 1.0...1.50)
            let intrinsic = (isCJK ? fs * 0.95 : fs) * intrinsicRatio

            let metrics = ReaderTypographyMetrics.lineMetrics(
                fontSize: fs,
                userLineSpacing: ls,
                isCJKDominant: isCJK,
                intrinsicLineHeight: intrinsic
            )
            let paraGap = ReaderTypographyMetrics.paragraphSpacing(
                fontSize: fs,
                userLineSpacing: ls,
                isCJKDominant: isCJK,
                intrinsicLineHeight: intrinsic
            )

            #expect(metrics.targetLineHeight.isFinite && metrics.targetLineHeight > 0)
            #expect(metrics.minimumLineHeight <= metrics.targetLineHeight + 0.0001)
            #expect(metrics.maximumLineHeight >= metrics.minimumLineHeight)
            #expect(paraGap >= 24.0)
            #expect(paraGap >= fs * 1.25)
            #expect(paraGap >= metrics.estimatedInterLineGap * 1.85)

            // Monotonicity on positive perturbations.
            let bumpedFS = ReaderTypographyMetrics.paragraphSpacing(
                fontSize: fs + 0.5,
                userLineSpacing: ls,
                isCJKDominant: isCJK,
                intrinsicLineHeight: (isCJK ? (fs + 0.5) * 0.95 : (fs + 0.5)) * intrinsicRatio
            )
            let bumpedLS = ReaderTypographyMetrics.paragraphSpacing(
                fontSize: fs,
                userLineSpacing: ls + 0.5,
                isCJKDominant: isCJK,
                intrinsicLineHeight: intrinsic
            )
            #expect(bumpedFS > paraGap)
            #expect(bumpedLS > paraGap)
        }
    }

    @Test func semanticBlockRhythmEnforcesHeadingListAndBilingualHierarchy() {
        for isCJK in [false, true] {
            for fontSize in [14.0, 19.0, 24.0, 28.0] {
                for lineSpacing in [2.0, 8.0, 16.0] {
                    let paraGap = ReaderTypographyMetrics.paragraphSpacing(
                        fontSize: fontSize,
                        userLineSpacing: lineSpacing,
                        isCJKDominant: isCJK
                    )
                    let beforeHeading = ReaderTypographyMetrics.spacingAfter(
                        blockType: "paragraph",
                        nextBlockType: "heading",
                        fontSize: fontSize,
                        userLineSpacing: lineSpacing,
                        isCJKDominant: isCJK
                    )
                    let afterHeading = ReaderTypographyMetrics.spacingAfter(
                        blockType: "heading",
                        nextBlockType: "paragraph",
                        fontSize: fontSize,
                        userLineSpacing: lineSpacing,
                        isCJKDominant: isCJK
                    )
                    let betweenListItems = ReaderTypographyMetrics.spacingAfter(
                        blockType: "list_item",
                        nextBlockType: "list_item",
                        fontSize: fontSize,
                        userLineSpacing: lineSpacing,
                        isCJKDominant: isCJK,
                        isBilingual: false
                    )
                    let intraBilingual = ReaderTypographyMetrics.bilingualIntraBlockSpacing(fontSize: fontSize)
                    let interBilingual = ReaderTypographyMetrics.spacingAfter(
                        blockType: "paragraph",
                        nextBlockType: "paragraph",
                        fontSize: fontSize,
                        userLineSpacing: lineSpacing,
                        isCJKDominant: isCJK,
                        isBilingual: true
                    )

                    // Extra +12pt breathing room above headings; tighter binding below headings.
                    #expect(abs(beforeHeading - (paraGap + 12.0)) < 0.0001)
                    #expect(afterHeading >= 12.0 && afterHeading < paraGap)

                    // Cohesive tight list rhythm (10–12pt) in monolingual mode.
                    #expect(betweenListItems >= 10.0 && betweenListItems <= 12.0)
                    #expect(betweenListItems < paraGap)

                    // Bilingual: tight intra-block gap (8–10pt) vs unmistakable inter-block gap (>= paraGap).
                    #expect(intraBilingual >= 8.0 && intraBilingual <= 10.0)
                    #expect(interBilingual >= paraGap)
                    #expect(interBilingual >= intraBilingual * 2.5)
                }
            }
        }
    }

    @Test func blockSpacingMapMatchesExactSpacingAfterAndSkipsHiddenCovers() {
        let blocks: [(locatorID: String, blockType: String)] = [
            ("cover", "cover"),
            ("p1", "paragraph"),
            ("h1", "heading"),
            ("p2", "paragraph"),
            ("li1", "list_item"),
            ("li2", "list_item"),
            ("p3", "paragraph")
        ]
        let fontSize = 19.0
        let lineSpacing = 8.0
        let stackBase = ReaderTypographyMetrics.listItemSpacing(fontSize: fontSize)
        let map = ReaderTypographyMetrics.blockSpacingMap(
            blocks: blocks,
            fontSize: fontSize,
            userLineSpacing: lineSpacing,
            isCJKDominant: true,
            isBilingual: false,
            stackBaseSpacing: stackBase
        )

        #expect(map["cover"] == nil)
        let visible = blocks.filter { $0.blockType != "cover" }
        for idx in 0..<(visible.count - 1) {
            let cur = visible[idx]
            let next = visible[idx + 1]
            let curSpacing = map[cur.locatorID] ?? .zero
            let nextSpacing = map[next.locatorID] ?? .zero
            let renderedGap = curSpacing.bottom + stackBase + nextSpacing.top
            let expectedGap = ReaderTypographyMetrics.spacingAfter(
                blockType: cur.blockType,
                nextBlockType: next.blockType,
                fontSize: fontSize,
                userLineSpacing: lineSpacing,
                isCJKDominant: true,
                isBilingual: false
            )
            #expect(abs(renderedGap - expectedGap) < 0.0001)
        }
        // Last block has zero trailing bottom padding.
        #expect((map["p3"] ?? .zero).bottom == 0)
        // Mid-article heading carries the +12pt top breathing room cleanly on itself.
        #expect((map["h1"] ?? .zero).top == 12.0)
    }

    @Test func cjkDominanceAndAlignmentRulesFollowEditorialConventions() {
        let newRepublicCJK = "这种做法引发了党内进步派与温和派的激烈争论，一些潜在候选人公开批评全国委员会在初选尚未正式启动之前就设定过多门槛，认为这对像他这样的参选人有失公允。《政客》声称，新规实际上把民主党全国委员会变成了“走廊管理员”。"
        #expect(ReaderTypographyMetrics.isCJKDominant(newRepublicCJK))
        #expect(ReaderTypographyMetrics.preferredAlignment(for: newRepublicCJK, blockRole: .prose) == .justified)

        // Short lines, headings, captions, narration captions, code, and Latin prose stay .natural.
        #expect(ReaderTypographyMetrics.preferredAlignment(for: "短标题", blockRole: .prose) == .natural)
        #expect(ReaderTypographyMetrics.preferredAlignment(for: newRepublicCJK, blockRole: .heading) == .natural)
        #expect(ReaderTypographyMetrics.preferredAlignment(for: newRepublicCJK, blockRole: .caption) == .natural)
        #expect(ReaderTypographyMetrics.preferredAlignment(for: newRepublicCJK, blockRole: .narrationCaption) == .natural)
        #expect(ReaderTypographyMetrics.preferredAlignment(for: newRepublicCJK, blockRole: .code) == .natural)
        #expect(ReaderTypographyMetrics.preferredAlignment(for: "一条简短的引用内容。", blockRole: .blockquote) == .natural)
        #expect(ReaderTypographyMetrics.preferredAlignment(for: newRepublicCJK, blockRole: .blockquote) == .justified)

        let englishWithOneCJKTerm = "In classical Chinese aesthetics, 留白 (liubai) describes intentional negative space that gives every visual element room to breathe."
        #expect(!ReaderTypographyMetrics.isCJKDominant(englishWithOneCJKTerm))
        #expect(ReaderTypographyMetrics.preferredAlignment(for: englishWithOneCJKTerm, blockRole: .prose) == .natural)

        let verse = "床前明月光\n疑是地上霜\n举头望明月\n低头思故乡"
        #expect(ReaderTypographyMetrics.preferredAlignment(for: verse, blockRole: .prose) == .natural)

        // Non-finite inputs fail safely without NaN.
        let safe = ReaderTypographyMetrics.lineMetrics(
            fontSize: .nan,
            userLineSpacing: .infinity,
            isCJKDominant: true,
            intrinsicLineHeight: .nan
        )
        #expect(safe.targetLineHeight.isFinite && safe.targetLineHeight > 0)
        #expect(safe.minimumLineHeight.isFinite && safe.maximumLineHeight.isFinite)
    }

    @Test func cjkOpticalKerningComputesExactBoundariesWithoutMutatingUTF16Offsets() {
        let fontSize = 18.0
        let expectedKern = CJKOpticalKerning.boundaryKern(forFontSize: fontSize)
        #expect(expectedKern >= fontSize * 0.16 && expectedKern <= fontSize * 0.20)

        // 1. CJK <-> Digit transitions: "超过43万人玩了这个游戏"
        // Indices: 0:超 1:过 2:4 3:3 4:万 5:人 ...
        let numericSample = "超过43万人玩了这个游戏"
        let originalCount = numericSample.utf16.count
        let numericBoundaries = CJKOpticalKerning.boundaryAdjustments(in: numericSample, fontSize: fontSize)
        #expect(numericSample.utf16.count == originalCount)
        #expect(numericBoundaries == [
            CJKOpticalKernAdjustment(utf16Location: 1, utf16Length: 1, kern: expectedKern),
            CJKOpticalKernAdjustment(utf16Location: 3, utf16Length: 1, kern: expectedKern)
        ])

        // 2. CJK <-> Latin transitions: "在UK App Store上"
        // Indices: 0:在 1:U 2:K 3:' ' 4:A 5:p 6:p 7:' ' 8:S 9:t 10:o 11:r 12:e 13:上
        let latinSample = "在UK App Store上"
        let latinBoundaries = CJKOpticalKerning.boundaryAdjustments(in: latinSample, fontSize: fontSize)
        #expect(latinBoundaries == [
            CJKOpticalKernAdjustment(utf16Location: 0, utf16Length: 1, kern: expectedKern),
            CJKOpticalKernAdjustment(utf16Location: 12, utf16Length: 1, kern: expectedKern)
        ])

        // 3. Existing whitespace or CJK punctuation MUST produce 0 boundary adjustments (never double-spaces).
        for spacedOrPunctuated in [
            "我的足球游戏 38-0-0 在上线",
            "在民主党全国委员会（DNC）敲定规则之后",
            "《The New Republic》发表评论",
            "所谓“App Store”生态",
            "Pure English prose with 430000 players."
        ] {
            #expect(
                CJKOpticalKerning.boundaryAdjustments(in: spacedOrPunctuated, fontSize: fontSize).isEmpty,
                "Expected 0 kerning adjustments for: \(spacedOrPunctuated)"
            )
        }

        // 4. Surrogate-pair CJK Extension B ideographs preserve exact UTF-16 length=2 and offsets.
        let extB = "\u{20000}42\u{20000}"
        let extBBoundaries = CJKOpticalKerning.boundaryAdjustments(in: extB, fontSize: fontSize)
        #expect(extB.utf16.count == 6)
        #expect(extBBoundaries == [
            CJKOpticalKernAdjustment(utf16Location: 0, utf16Length: 2, kern: expectedKern),
            CJKOpticalKernAdjustment(utf16Location: 3, utf16Length: 1, kern: expectedKern)
        ])

        // 5. Prose tracking applies subtly (+0.30pt..+0.40pt at 18–19pt) to CJK ideograph pairs only,
        //    never to Latin runs, digits, or CJK punctuation.
        let tracking19 = CJKOpticalKerning.ideographTracking(forFontSize: 19.0)
        #expect(tracking19 >= 0.30 && tracking19 <= 0.40)
        let proseAdj = CJKOpticalKerning.proseAdjustments(
            in: "超过43万人。",
            fontSize: fontSize,
            includeIdeographTracking: true
        )
        let tracking18 = CJKOpticalKerning.ideographTracking(forFontSize: fontSize)
        #expect(proseAdj == [
            CJKOpticalKernAdjustment(utf16Location: 0, utf16Length: 1, kern: tracking18), // 超->过
            CJKOpticalKernAdjustment(utf16Location: 1, utf16Length: 1, kern: expectedKern), // 过->4
            CJKOpticalKernAdjustment(utf16Location: 3, utf16Length: 1, kern: expectedKern), // 3->万
            CJKOpticalKernAdjustment(utf16Location: 4, utf16Length: 1, kern: tracking18) // 万->人 (人->。 stays 0)
        ])
    }
}

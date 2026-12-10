import Foundation
import ReaderPodCore
import Testing

struct FolioMarkdownNormalizerTests {
    @Test func cjkQuotedBoldRendersWithoutLiteralAsterisks() throws {
        let samples = [
            "由此诞生的**\"屋顶上的韩国人\" (Roof Koreans)**现象",
            "这是**「城堡法」**在现实中的体现",
            "文章讨论了**“零信任架构”**与**（边缘计算）**的结合",
            "核心观点是**《创新者的窘境》**中的*「颠覆性创新」*理论"
        ]

        for raw in samples {
            let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(raw)
            let attributed = try AttributedString(markdown: normalized)
            let rendered = String(attributed.characters)
            #expect(!rendered.contains("**"), "Raw ** leaked in: \(rendered)")
            #expect(!rendered.contains("*"), "Raw * leaked in: \(rendered)")
        }
    }

    @Test func preservesCodeBlocksAndInlineCode() {
        let raw = """
        Inline `**"code"**` stays intact.
        ```swift
        let x = **"not bold"**
        ```
        """
        let normalized = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(raw)
        #expect(normalized == raw)
    }

    @Test func preservesLegitimateLocatorLikeProse() {
        let raw = "The migration note mentions blk_v1_00025_b494f877 and seg_v1_00002_abcd1234 as literal documentation tokens."
        #expect(FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(raw) == raw)
    }
}

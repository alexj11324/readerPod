#if DEBUG && targetEnvironment(simulator)
import Foundation
import ReaderPodCore
import Testing
@testable import ReaderPod

@Suite("Structured translation delivery")
@MainActor
struct ReaderStructuredDeliveryTests {
    @Test func fullRSSKeepsTableAndDistinctTargetsWithoutPromotingAPreview() throws {
        let html = """
        <p>Before the table.</p>
        <table><tr><th>Subject</th><th>Reference</th><th>Reference</th></tr>
        <tr><td>甲|乙</td><td><a href="https://a.example/guide?q=1">Read</a></td>
        <td><a href="https://b.example/manual">Read</a></td></tr></table>
        <p>After the table.</p>
        """
        let parsed = RSSHTMLContentParser.extractBlocks(fromHTML: html, baseURL: nil)
        func content(_ completeness: BodyCompleteness) -> [ContentBlock] {
            RSSFeedEntry(
                title: "News", link: "https://source.example/article", summary: "Preview",
                paragraphs: [], blocks: parsed, author: nil, publishedAt: nil,
                bodyCompleteness: completeness
            ).contentBlocks(idPrefix: "feed")
        }
        let result = content(.full)
        #expect(result.map(\.blockType) == ["paragraph", "table", "paragraph"])
        let table = try #require(result.first(where: { $0.blockType == "table" })?.tableData)
        #expect(table.rows == [["甲|乙", "Read", "Read"]])
        #expect(table.cellLinks.flatMap(\.links).map(\.href) == ["https://a.example/guide?q=1", "https://b.example/manual"])
        #expect(content(.summaryOnly).isEmpty)
    }

    @Test func committedLeavesReassembleOnlyOnTheSameAuthorizedDocument() throws {
        let source = MarkdownBlockProjector.project(markdown: ReaderStructureFixture.markdown)
        let scope = ReaderTextScope.current(articleID: "gfm", contentVersion: 1)
        let table = try #require(source.blocks.first)
        let entries = try #require(ReaderStructureFixture.finished(on: table, scope: scope))
        let cache = LiveTranslationCache(memoryOnly: entries)
        let rendered = try #require(cache.structuredText(for: table, targetLanguage: .zhHans, scope: scope))
        #expect(table.tableData?.rows.count == 2)
        #expect(table.tableData?.rows.last == ["松柏", "metadata", "no link", "字符", "03", "Already preserved"])
        #expect(rendered.table?.rows.count == 2)
        #expect(rendered.table?.rows.last == ["松柏", "元数据", "无链接", "字符", "03", "完整保留"])
        #expect(rendered.table?.rows[0][1] == "请先查阅🙂：安装指南")
        #expect(rendered.table?.rows[0][2] == "另外可查看：标点与格式说明")
        #expect(rendered.table?.cellLinks.map { $0.links.first?.href } == table.tableData?.cellLinks.map { $0.links.first?.href })
        #expect(cache.committedTranslatedText(for: table, targetLanguage: .zhHans, scope: scope) == rendered.text)
        let changed = ReaderTextScope.current(articleID: "gfm", contentVersion: 2)
        #expect(cache.structuredText(for: table, targetLanguage: .zhHans, scope: changed) == nil)
        #expect(cache.structuredText(for: table, targetLanguage: .en, scope: scope) == nil)
        let other = ReaderTextScope(articleID: "gfm", contentVersion: 1, ownerKey: "someone-else")
        #expect(cache.structuredText(for: table, targetLanguage: .zhHans, scope: other) == nil)
        let incomplete = try #require(ReaderStructureFixture.finished(on: table, scope: scope, omitLast: true))
        #expect(incomplete.count + 1 == entries.count)
        let subset = LiveTranslationCache(memoryOnly: incomplete)
        #expect(subset.structuredText(for: table, targetLanguage: .zhHans, scope: scope) == nil)
        #expect(subset.committedTranslatedText(for: table, targetLanguage: .zhHans, scope: scope) == nil)
        let old = LiveTranslationCache(memoryOnly: [scope.key(block: table, targetLanguage: .zhHans): "a flattened table"])
        #expect(old.translatedText(for: table, targetLanguage: .zhHans, scope: scope) == nil)
    }

    @Test func duplicateLabelsUseTheSourceParagraphNotModelURLs() throws {
        let source = MarkdownBlockProjector.project(markdown: ReaderStructureFixture.markdown)
        let scope = ReaderTextScope.current(articleID: "gfm", contentVersion: 1)
        let paragraph = try #require(source.blocks.last)
        let cache = LiveTranslationCache(memoryOnly: try #require(ReaderStructureFixture.finished(on: paragraph, scope: scope)))
        let value = try #require(cache.structuredText(for: paragraph, targetLanguage: .zhHans, scope: scope))
        let links = value.spans.filter { $0.kind == "link" }
        #expect(links.count == 2)
        let labels = links.map { (value.text as NSString).substring(with: NSRange(location: $0.start, length: $0.end - $0.start)) }
        #expect(labels == ["现场手册", "田野指南"])
        #expect(links.first?.href == "https://reference.example/long/original?section=reader#introduction")
        #expect(links.last?.href == "https://reference.example/other/original?section=reader#introduction")
        let changed = ReaderStructureFixture.markdown.replacingOccurrences(of: "long/original", with: "new/original")
        let replacement = try #require(MarkdownBlockProjector.project(markdown: changed).blocks.last)
        #expect(replacement.locatorID == paragraph.locatorID)
        #expect(cache.structuredText(for: replacement, targetLanguage: .zhHans, scope: scope) == nil)
    }
}
#endif

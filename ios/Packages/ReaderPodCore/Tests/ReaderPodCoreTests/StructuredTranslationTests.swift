import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Markdown table and paragraph source integrity")
struct StructuredTranslationTests {
    // Exact output from the isolated Worker parser. Repeating the label
    // cannot cause the two publisher targets to collapse to the first one.
    private let markdown = #"""
| Title | First guide | Second guide | Format | Revision | Note |
| :--- | ---: | :---: | :--- | ---: | :---: |
| 中文🙂 | See🙂 [Reference](https://destination.example/reference/languages/reader/inline-resources/installation-and-devices-for-english-readers?edition=27&track=print#page-4) | Other: [Reference](https://other.example/library/approved-guides/reading-bridges/international-preservation-and-punctuation-supported-formats?release=2026-12&view=mobile#table-11) | 甲\|乙 | 版本二 | 文本 |
| 松柏 | metadata | no link | 字符 | 03 | Already preserved |
"""#
    private let wire = #"{"locator_id":"blk_v1_0000_713312f0","position":0,"block_type":"table","level":null,"plain_text":"Title | First guide | Second guide | Format | Revision | Note\n中文🙂 | See🙂 Reference | Other: Reference | 甲|乙 | 版本二 | 文本\n松柏 | metadata | no link | 字符 | 03 | Already preserved","media_ref":null,"rich_spans":[],"media_meta":{"headers":["Title","First guide","Second guide","Format","Revision","Note"],"rows":[["中文🙂","See🙂 Reference","Other: Reference","甲|乙","版本二","文本"],["松柏","metadata","no link","字符","03","Already preserved"]],"alignments":["left","right","center","left","right","center"],"cell_links_v1":[{"row":1,"column":1,"links":[{"id":"r1c1a0","start":6,"end":15,"href":"https://destination.example/reference/languages/reader/inline-resources/installation-and-devices-for-english-readers?edition=27&track=print#page-4"}]},{"row":1,"column":2,"links":[{"id":"r1c2a0","start":7,"end":16,"href":"https://other.example/library/approved-guides/reading-bridges/international-preservation-and-punctuation-supported-formats?release=2026-12&view=mobile#table-11"}]}]},"md_start":0,"md_end":546,"md_fragment":"| Title | First guide | Second guide | Format | Revision | Note |\n| :--- | ---: | :---: | :--- | ---: | :---: |\n| 中文🙂 | See🙂 [Reference](https://destination.example/reference/languages/reader/inline-resources/installation-and-devices-for-english-readers?edition=27&track=print#page-4) | Other: [Reference](https://other.example/library/approved-guides/reading-bridges/international-preservation-and-punctuation-supported-formats?release=2026-12&view=mobile#table-11) | 甲\\|乙 | 版本二 | 文本 |\n| 松柏 | metadata | no link | 字符 | 03 | Already preserved |"}"#

    @Test("Worker geometry, native Markdown AST and local persisted table agree")
    func sourceRoundTrip() throws {
        let source = try JSONDecoder().decode(ContentBlock.self, from: Data(wire.utf8))
        let document = MarkdownBlockProjector.project(markdown: markdown)
        let projected = try #require(document.blocks.first)
        let table = try #require(source.tableData)
        #expect(projected.tableData == table)
        #expect(document.tablesByLocator[source.locatorID] == table)
        #expect(table.alignments == ["left", "right", "center", "left", "right", "center"])
        #expect(table.rows.first?[3] == "甲|乙")
        #expect(table.cellLinks.count == 2)
        let restored = LocalContentBlockRecord(articleID: "table", block: projected).toContentBlock()
        #expect(restored.plainText == source.plainText)
        #expect(restored.tableData == table)
        let old = LocalContentBlockRecord(articleID: "table", block: projected, richSpansJSON: "[]").toContentBlock()
        #expect(old.tableData == nil)
        #expect(old.plainText == source.plainText)
        let noMetadata = ArticleContentPayload(articleID: "table", contentVersion: 1, detectedLanguage: "en", blocks: [old],
                                               contentFormat: "markdown_v1", markdownBody: markdown)
        #expect(MarkdownBlockProjector.resolveBlocks(from: noMetadata, preferMarkdown: true).blocks.first?.tableData == table)
        #expect(MarkdownBlockProjector.resolveBlocks(from: noMetadata, preferMarkdown: false).blocks.first?.tableData == nil)
    }

    @Test("Malformed optional cells never remove otherwise readable text")
    func malformedCells() throws {
        let source = try JSONDecoder().decode(ContentBlock.self, from: Data(wire.utf8))
        for (original, invalid) in [
            (#""id":"r1c1a0""#, #""id":"r1c2a0""#),
            (#""start":6"#, #""start":4"#),
            (#""start":6"#, #""start":-1"#),
            (#""start":6"#, #""start":"6""#),
            (#""end":15"#, #""end":999"#),
            (#""row":1"#, #""row":[] "#),
            (#""column":1"#, #""column":4"#),
            ("https://destination.example/", "https://name@destination.example/"),
            ("https://destination.example/", "mailto:destination.example/")
        ] {
            let invalidWire = wire.replacingOccurrences(of: original, with: invalid)
            #expect(invalidWire != wire)
            let altered = try JSONDecoder().decode(ContentBlock.self, from: Data(invalidWire.utf8))
            #expect(altered.tableData?.rows == source.tableData?.rows)
            #expect(altered.tableData?.cellLinks.isEmpty == true)
            #expect(altered.plainText == source.plainText)
        }
        let mismatched = wire.replacingOccurrences(of: #""plain_text":"Title"#, with: #""plain_text":"Title v2"#)
        let other = try JSONDecoder().decode(ContentBlock.self, from: Data(mismatched.utf8))
        #expect(other.tableData == nil)
    }

    @Test("Only the local tree owns coordinates, formatting and targets")
    func genuineLabelTranslation() throws {
        let source = try #require(MarkdownBlockProjector.project(markdown: markdown).blocks.first)
        let graph = try #require(ReaderStructuredTranslation(source, scope: "edition-one"))
        #expect(Set(graph.leaves.map(\.id)).count == graph.leaves.count)
        #expect(graph.leaves.allSatisfy { $0.id.utf8.count <= 160 && !$0.text.contains("://") })
        let reply = graph.leaves.map { leaf -> (String, String) in
            if leaf.id.contains("_r1c1_a0_") { return (leaf.id, "安装指南") }
            if leaf.id.contains("_r1c2_a0_") { return (leaf.id, "标点与格式说明") }
            if leaf.id.contains("_r1c1_t0_") { return (leaf.id, "请先查阅🙂：") }
            if leaf.id.contains("_r1c2_t0_") { return (leaf.id, "另外可查看：") }
            return (leaf.id, leaf.text)
        }
        let table = try #require(graph.render(pairs: reply)?.table)
        #expect(table.rows.first?[1] == "请先查阅🙂：安装指南")
        #expect(table.rows.first?[2] == "另外可查看：标点与格式说明")
        #expect(table.rows.first?[3] == "甲|乙")
        #expect(table.alignments == source.tableData?.alignments)
        #expect(table.cellLinks.count == 2)
        for link in table.cellLinks {
            let span = try #require(link.links.first)
            let text = table.rows[link.row - 1][link.column]
            let range = try #require(Range(NSRange(location: span.start, length: span.end - span.start), in: text))
            #expect(String(text[range]) == (link.column == 1 ? "安装指南" : "标点与格式说明"))
            #expect(span.href == source.tableData?.spans(row: link.row, column: link.column).first?.href)
        }
        #expect(graph.render(pairs: Array(reply.dropLast())) == nil)
        #expect(graph.render(pairs: Array(reply.reversed())) == nil)
        #expect(graph.render(pairs: reply + [reply[0]]) == nil)
        var changed = reply
        changed[0].1 = "[Go](https://model.example/)"
        #expect(graph.render(pairs: changed) == nil)
        changed[0].1 = "   "
        #expect(graph.render(pairs: changed) == nil)
        let replacement = try #require(ReaderStructuredTranslation(source, scope: "edition-two"))
        #expect(replacement.render(pairs: reply) == nil)
        let revised = markdown.replacingOccurrences(of: "edition=27", with: "edition=28")
        let newSource = try #require(MarkdownBlockProjector.project(markdown: revised).blocks.first)
        #expect(newSource.plainText == source.plainText)
        #expect(ReaderStructuredTranslation(newSource, scope: "edition-one")?.render(pairs: reply) == nil)
    }

    @Test("Nested emphasis, duplicate labels and inline code survive real relabeling")
    func inlineParagraphAndCells() throws {
        let paragraph = "**[Read](https://one.example/post)** and *[Read](https://two.example/post)*. \u{60}print()\u{60}"
        for md in [paragraph, "| Title | Info |\n| --- | --- |\n| \(paragraph) | 甲\\|乙 |"] {
            let block = try #require(MarkdownBlockProjector.project(markdown: md).blocks.first)
            #expect(!block.plainText.contains("\u{200B}"))
            let graph = try #require(ReaderStructuredTranslation(block, scope: "paragraph"))
            #expect(!graph.leaves.contains { $0.text.contains("print()") })
            let reply = try #require(graph.render { leaf in leaf.text == "Read" ? "阅读详情" : leaf.text })
            let spans = reply.table?.spans(row: 1, column: 0) ?? reply.spans
            #expect(spans.filter { $0.kind == "link" }.compactMap(\.href) == ["https://one.example/post", "https://two.example/post"])
            #expect(spans.contains { $0.kind == "bold" && $0.end == 4 })
            #expect(spans.contains { $0.kind == "italic" })
            #expect(reply.text.contains("print()"))
            let unchanged = graph.render { $0.text }
            #expect(unchanged?.text == block.plainText)
        }
    }

    @Test("HTML bracket examples do not manufacture cell links")
    func localXHTML() throws {
        let html = """
        <html><body><table><tr><th>Topic</th><th>Reference</th></tr>
        <tr><td>甲|乙</td><td>Text [Read](https://literal.example/a)</td></tr>
        <tr><td>See</td><td><strong><a href="https://real.example/complete?u=foo&amp;q=2#first">Read</a></strong></td></tr>
        </table></body></html>
        """
        let source = try LocalHTMLMarkdownConverter.convertXHTMLToMarkdown(Data(html.utf8))
        let table = try #require(MarkdownBlockProjector.project(markdown: source.markdown).blocks.first?.tableData)
        #expect(table.rows[0] == ["甲|乙", "Text [Read](https://literal.example/a)"])
        #expect(table.cellLinks.count == 1)
        #expect(table.cellLinks.first?.links.first?.href == "https://real.example/complete?u=foo&q=2#first")
    }
}

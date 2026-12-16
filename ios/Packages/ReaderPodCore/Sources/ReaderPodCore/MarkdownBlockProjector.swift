import Foundation
import Markdown

/// Pure `Sendable` projection of a canonical `markdown_v1` article (and optional sidecar)
/// into ReaderPod's deterministic `ContentBlock` IR, structured GFM tables, code languages,
/// and historical locator alias map.
///
/// Architectural guarantee (Swift 6 Strict Concurrency):
/// `swift-markdown` AST types (`Document`, `any Markup`) are strictly confined inside
/// `MarkdownBlockProjector`'s synchronous functions and NEVER cross actor boundaries.
public struct ProjectedArticleDocument: Equatable, Sendable {
    public let blocks: [ContentBlock]
    public let tablesByLocator: [String: MarkdownTableData]
    public let codeLanguageByLocator: [String: String]
    public let locatorAliases: [String: String]

    public init(
        blocks: [ContentBlock],
        tablesByLocator: [String: MarkdownTableData] = [:],
        codeLanguageByLocator: [String: String] = [:],
        locatorAliases: [String: String] = [:]
    ) {
        self.blocks = blocks
        self.tablesByLocator = tablesByLocator
        self.codeLanguageByLocator = codeLanguageByLocator
        self.locatorAliases = locatorAliases
    }
}

/// Deterministic `markdown_v1` AST projector built on Apple's `swiftlang/swift-markdown` (cmark-gfm).
///
/// Conforms byte-for-byte with `evals/markdown-v1-conformance.json` across Edge (markdown-it),
/// Backend (markdown-it-py), and iOS (swift-markdown) with UTF-16 `RichSpan` offsets.
public enum MarkdownBlockProjector {
    public static let canonicalContentFormat = "markdown_v1"

    private struct RawProjectedBlock {
        let blockType: String
        let level: Int?
        let plainText: String
        let mediaRef: String?
        let richSpans: [RichSpan]
        let tableData: MarkdownTableData?
        let codeLanguage: String?
    }

    private static func isStandardWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value != 0x200B && scalar.properties.isWhitespace
    }

    private static func trimmingStandardWhitespace(_ text: String) -> String {
        let scalars = text.unicodeScalars
        var startIdx = scalars.startIndex
        while startIdx < scalars.endIndex, isStandardWhitespace(scalars[startIdx]) {
            startIdx = scalars.index(after: startIdx)
        }
        var endIdx = scalars.endIndex
        while endIdx > startIdx {
            let prev = scalars.index(before: endIdx)
            if isStandardWhitespace(scalars[prev]) {
                endIdx = prev
            } else {
                break
            }
        }
        var result = ""
        result.unicodeScalars.append(contentsOf: scalars[startIdx..<endIdx])
        return result
    }

    private struct InlineBuffer {
        var text: String = ""
        var utf16Length: Int = 0
        var spans: [RichSpan] = []
        let stripSyntheticZWSP: Bool

        mutating func append(_ fragment: String) {
            guard !fragment.isEmpty else { return }
            let clean: String
            if stripSyntheticZWSP && MarkdownBlockProjector.trimmingStandardWhitespace(fragment) != "\u{200B}" {
                clean = fragment.replacingOccurrences(of: "\u{200B}", with: "")
            } else {
                clean = fragment
            }
            guard !clean.isEmpty else { return }
            text.append(clean)
            utf16Length += clean.utf16.count
        }

        mutating func appendNewlineSeparator() {
            text.append("\n")
            utf16Length += 1
        }
    }

    /// Projects canonical Markdown (plus optional sidecar metadata) into a `Sendable`
    /// `ProjectedArticleDocument` with deterministic `blk_v1_*` locators and UTF-16 `RichSpan` offsets.
    public static func project(
        markdown: String,
        sidecar: MarkdownSidecar? = nil
    ) -> ProjectedArticleDocument {
        let normalizedLineEndings = markdown
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let normalizedMarkdown = FolioMarkdownNormalizer.normalizeCJKMarkdownEmphasis(normalizedLineEndings)
        let stripSyntheticZWSP = normalizedMarkdown != normalizedLineEndings

        // Disable cmark smart punctuation so ASCII quotes/apostrophes/dashes remain literal
        // and produce byte-identical locators with Edge (markdown-it) and Django (markdown-it-py).
        let document = Document(parsing: normalizedMarkdown, options: [.disableSmartOpts])
        var rawBlocks: [RawProjectedBlock] = []
        for child in document.children {
            collectBlock(child, listDepth: 0, stripSyntheticZWSP: stripSyntheticZWSP, into: &rawBlocks)
        }

        return applySidecarOverlay(rawBlocks: rawBlocks, sidecar: sidecar)
    }

    /// Resolves a `ProjectedArticleDocument` from an `ArticleContentPayload`, projecting from
    /// `markdownBody` once when `preferMarkdown` is enabled and `contentFormat == "markdown_v1"`,
    /// or falling back safely to legacy `payload.blocks` for v1 payloads or unknown future formats.
    public static func resolveBlocks(
        from payload: ArticleContentPayload,
        preferMarkdown: Bool
    ) -> ProjectedArticleDocument {
        if preferMarkdown,
           payload.contentFormat == canonicalContentFormat,
           let markdownBody = payload.markdownBody,
           !trimmingStandardWhitespace(markdownBody).isEmpty {
            let projected = project(markdown: markdownBody, sidecar: payload.sidecar)
            if !projected.blocks.isEmpty {
                return projected
            }
        }

        var tablesByLocator: [String: MarkdownTableData] = [:]
        var codeLanguageByLocator: [String: String] = [:]
        let sidecarByLocator: [String: MarkdownSidecarBlock] = Dictionary(
            (payload.sidecar?.blocks ?? []).map { ($0.locatorID, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        for block in payload.blocks {
            let meta = sidecarByLocator[block.locatorID]?.mediaMeta
            if block.blockType == "table" {
                if let decoded = block.tableData ?? decodeTableData(from: meta)?.matching(block.plainText) {
                    tablesByLocator[block.locatorID] = decoded
                } else if let parsed = parseTableData(from: block.plainText) {
                    tablesByLocator[block.locatorID] = parsed
                }
            } else if block.blockType == "code",
                      let language = meta?["language"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !language.isEmpty {
                codeLanguageByLocator[block.locatorID] = language
            }
        }

        return ProjectedArticleDocument(
            blocks: payload.blocks,
            tablesByLocator: tablesByLocator,
            codeLanguageByLocator: codeLanguageByLocator,
            locatorAliases: payload.sidecar?.locatorAliases ?? [:]
        )
    }

    /// Sanitizes an inline link destination so ONLY safe `http:`, `https:`, and `mailto:`
    /// schemes are preserved in `RichSpan.href`. Rejects `javascript:`, `data:`, and `vbscript:`.
    public static func sanitizedLinkURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var schemeCheck = ""
        schemeCheck.unicodeScalars.append(
            contentsOf: trimmed.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        )
        let lower = schemeCheck.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:") {
            return trimmed
        }
        return nil
    }

    /// Returns `true` when a fenced code block language tag denotes a math/LaTeX formula block.
    public static func isMathFenceLanguage(_ language: String?) -> Bool {
        guard let normalized = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !normalized.isEmpty else {
            return false
        }
        return normalized == "math" || normalized == "latex" || normalized == "tex"
    }

    /// Reconstructs structured `MarkdownTableData` from canonical pipe-delimited table `plainText`
    /// (`"Header 1 | Header 2\nVal 1 | Val 2"`).
    public static func parseTableData(from plainText: String) -> MarkdownTableData? {
        let lines = plainText
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let firstLine = lines.first else { return nil }
        let headers = firstLine
            .components(separatedBy: " | ")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !headers.isEmpty else { return nil }
        let rows = lines.dropFirst().map { line in
            line.components(separatedBy: " | ")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        guard rows.allSatisfy({ $0.count == headers.count }) else { return nil }
        let alignments = Array(repeating: "none", count: headers.count)
        return MarkdownTableData(headers: headers, rows: rows, alignments: alignments)
    }

    // MARK: - Block AST Walking

    private static func collectBlock(
        _ node: any Markup,
        listDepth: Int,
        stripSyntheticZWSP: Bool,
        into output: inout [RawProjectedBlock]
    ) {
        switch node {
        case let heading as Markdown.Heading:
            var buffer = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
            for child in heading.children {
                appendInline(child, into: &buffer)
            }
            let (plainText, spans) = trimInlineResult(text: buffer.text, spans: buffer.spans)
            guard !plainText.isEmpty else { return }
            output.append(
                RawProjectedBlock(
                    blockType: "heading",
                    level: min(max(heading.level, 1), 6),
                    plainText: plainText,
                    mediaRef: nil,
                    richSpans: spans,
                    tableData: nil,
                    codeLanguage: nil
                )
            )

        case let paragraph as Markdown.Paragraph:
            if let standaloneImage = extractStandaloneImage(
                from: paragraph,
                stripSyntheticZWSP: stripSyntheticZWSP
            ) {
                output.append(standaloneImage)
                return
            }
            var buffer = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
            for child in paragraph.children {
                appendInline(child, into: &buffer)
            }
            let (plainText, spans) = trimInlineResult(text: buffer.text, spans: buffer.spans)
            guard !plainText.isEmpty else { return }
            if let latex = extractStandaloneDisplayMath(from: plainText) {
                output.append(
                    RawProjectedBlock(
                        blockType: "formula",
                        level: nil,
                        plainText: latex,
                        mediaRef: nil,
                        richSpans: [],
                        tableData: nil,
                        codeLanguage: nil
                    )
                )
                return
            }
            output.append(
                RawProjectedBlock(
                    blockType: "paragraph",
                    level: nil,
                    plainText: plainText,
                    mediaRef: nil,
                    richSpans: spans,
                    tableData: nil,
                    codeLanguage: nil
                )
            )

        case let blockQuote as Markdown.BlockQuote:
            var buffer = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
            collectBlockQuoteChildren(blockQuote.children, stripSyntheticZWSP: stripSyntheticZWSP, into: &buffer)
            let (plainText, spans) = trimInlineResult(text: buffer.text, spans: buffer.spans)
            guard !plainText.isEmpty else { return }
            output.append(
                RawProjectedBlock(
                    blockType: "blockquote",
                    level: nil,
                    plainText: plainText,
                    mediaRef: nil,
                    richSpans: spans,
                    tableData: nil,
                    codeLanguage: nil
                )
            )

        case let unorderedList as Markdown.UnorderedList:
            let nextDepth = listDepth + 1
            for item in unorderedList.listItems {
                collectListItem(item, depth: nextDepth, stripSyntheticZWSP: stripSyntheticZWSP, into: &output)
            }

        case let orderedList as Markdown.OrderedList:
            let nextDepth = listDepth + 1
            for item in orderedList.listItems {
                collectListItem(item, depth: nextDepth, stripSyntheticZWSP: stripSyntheticZWSP, into: &output)
            }

        case let codeBlock as Markdown.CodeBlock:
            let language = codeBlock.language?.trimmingCharacters(in: .whitespacesAndNewlines)
            var codeText = codeBlock.code
            if codeText.hasSuffix("\r\n") {
                codeText.removeLast(2)
            } else if codeText.hasSuffix("\n") {
                codeText.removeLast()
            }
            if isMathFenceLanguage(language) {
                let formula = codeText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !formula.isEmpty else { return }
                output.append(
                    RawProjectedBlock(
                        blockType: "formula",
                        level: nil,
                        plainText: formula,
                        mediaRef: nil,
                        richSpans: [],
                        tableData: nil,
                        codeLanguage: nil
                    )
                )
            } else {
                guard !codeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                let resolvedLang = (language?.isEmpty == false) ? language : nil
                output.append(
                    RawProjectedBlock(
                        blockType: "code",
                        level: nil,
                        plainText: codeText,
                        mediaRef: nil,
                        richSpans: [],
                        tableData: nil,
                        codeLanguage: resolvedLang
                    )
                )
            }

        case let table as Markdown.Table:
            collectTable(table, stripSyntheticZWSP: stripSyntheticZWSP, into: &output)

        case is Markdown.ThematicBreak:
            output.append(
                RawProjectedBlock(
                    blockType: "divider",
                    level: nil,
                    plainText: "",
                    mediaRef: nil,
                    richSpans: [],
                    tableData: nil,
                    codeLanguage: nil
                )
            )

        case let htmlBlock as Markdown.HTMLBlock:
            collectSafeHTMLBlock(htmlBlock.rawHTML, into: &output)

        default:
            for child in node.children {
                collectBlock(child, listDepth: listDepth, stripSyntheticZWSP: stripSyntheticZWSP, into: &output)
            }
        }
    }

    private static func collectBlockQuoteChildren(
        _ children: MarkupChildren,
        stripSyntheticZWSP: Bool,
        into buffer: inout InlineBuffer
    ) {
        for child in children {
            switch child {
            case let paragraph as Markdown.Paragraph:
                var local = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
                for inlineChild in paragraph.children {
                    appendInline(inlineChild, into: &local)
                }
                let (plain, spans) = trimInlineResult(text: local.text, spans: local.spans)
                guard !plain.isEmpty else { continue }
                if !buffer.text.isEmpty {
                    buffer.appendNewlineSeparator()
                }
                let baseOffset = buffer.utf16Length
                buffer.append(plain)
                for span in spans {
                    buffer.spans.append(
                        RichSpan(
                            start: span.start + baseOffset,
                            end: span.end + baseOffset,
                            kind: span.kind,
                            href: span.href
                        )
                    )
                }

            case let nestedQuote as Markdown.BlockQuote:
                collectBlockQuoteChildren(nestedQuote.children, stripSyntheticZWSP: stripSyntheticZWSP, into: &buffer)

            case let heading as Markdown.Heading:
                var local = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
                for inlineChild in heading.children {
                    appendInline(inlineChild, into: &local)
                }
                let (plain, spans) = trimInlineResult(text: local.text, spans: local.spans)
                guard !plain.isEmpty else { continue }
                if !buffer.text.isEmpty {
                    buffer.appendNewlineSeparator()
                }
                let baseOffset = buffer.utf16Length
                buffer.append(plain)
                for span in spans {
                    buffer.spans.append(
                        RichSpan(
                            start: span.start + baseOffset,
                            end: span.end + baseOffset,
                            kind: span.kind,
                            href: span.href
                        )
                    )
                }

            case let codeBlock as Markdown.CodeBlock:
                let trimmed = codeBlock.code.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if !buffer.text.isEmpty {
                    buffer.appendNewlineSeparator()
                }
                buffer.append(trimmed)

            default:
                collectBlockQuoteChildren(child.children, stripSyntheticZWSP: stripSyntheticZWSP, into: &buffer)
            }
        }
    }

    private static func collectListItem(
        _ item: Markdown.ListItem,
        depth: Int,
        stripSyntheticZWSP: Bool,
        into output: inout [RawProjectedBlock]
    ) {
        var itemBuffer = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)

        func flushItemText() {
            let (plain, spans) = trimInlineResult(text: itemBuffer.text, spans: itemBuffer.spans)
            itemBuffer = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
            guard !plain.isEmpty else { return }
            output.append(
                RawProjectedBlock(
                    blockType: "list_item",
                    level: depth,
                    plainText: plain,
                    mediaRef: nil,
                    richSpans: spans,
                    tableData: nil,
                    codeLanguage: nil
                )
            )
        }

        for child in item.children {
            switch child {
            case let paragraph as Markdown.Paragraph:
                if let standaloneImage = extractStandaloneImage(
                    from: paragraph,
                    stripSyntheticZWSP: stripSyntheticZWSP
                ) {
                    flushItemText()
                    output.append(standaloneImage)
                    continue
                }
                var local = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
                for inlineChild in paragraph.children {
                    appendInline(inlineChild, into: &local)
                }
                let (plain, spans) = trimInlineResult(text: local.text, spans: local.spans)
                guard !plain.isEmpty else { continue }
                if !itemBuffer.text.isEmpty {
                    itemBuffer.appendNewlineSeparator()
                }
                let baseOffset = itemBuffer.utf16Length
                itemBuffer.append(plain)
                for span in spans {
                    itemBuffer.spans.append(
                        RichSpan(
                            start: span.start + baseOffset,
                            end: span.end + baseOffset,
                            kind: span.kind,
                            href: span.href
                        )
                    )
                }

            case let nestedUnordered as Markdown.UnorderedList:
                flushItemText()
                for nestedItem in nestedUnordered.listItems {
                    collectListItem(
                        nestedItem,
                        depth: depth + 1,
                        stripSyntheticZWSP: stripSyntheticZWSP,
                        into: &output
                    )
                }

            case let nestedOrdered as Markdown.OrderedList:
                flushItemText()
                for nestedItem in nestedOrdered.listItems {
                    collectListItem(
                        nestedItem,
                        depth: depth + 1,
                        stripSyntheticZWSP: stripSyntheticZWSP,
                        into: &output
                    )
                }

            default:
                flushItemText()
                collectBlock(child, listDepth: depth, stripSyntheticZWSP: stripSyntheticZWSP, into: &output)
            }
        }

        flushItemText()
    }

    private static func collectTable(
        _ table: Markdown.Table,
        stripSyntheticZWSP: Bool,
        into output: inout [RawProjectedBlock]
    ) {
        var spans: [String: [RichSpan]] = [:]
        func render(_ children: MarkupChildren, row: Int, column: Int) -> String {
            var content = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
            for child in children { appendInline(child, into: &content) }
            let (plain, ranges) = trimInlineResult(text: content.text, spans: content.spans)
            let source = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ranges.isEmpty, plain.utf8.elementsEqual(source.utf8) {
                spans[MarkdownTableData.key(row, column)] = ranges
            }
            return source
        }
        let headers = table.head.cells.enumerated().map { column, cell in
            render(cell.children, row: 0, column: column)
        }
        let rows = table.body.rows.enumerated().map { index, row in
            row.cells.enumerated().map { column, cell in
                render(cell.children, row: index + 1, column: column)
            }
        }
        let alignments: [String] = table.columnAlignments.map { alignment in
            switch alignment {
            case .left?:
                return "left"
            case .center?:
                return "center"
            case .right?:
                return "right"
            case nil:
                return "none"
            }
        }

        var lines: [String] = []
        if !headers.isEmpty {
            lines.append(headers.joined(separator: " | "))
        }
        for row in rows {
            lines.append(row.joined(separator: " | "))
        }
        let plainText = lines.joined(separator: "\n")
        guard !plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        output.append(
            RawProjectedBlock(
                blockType: "table",
                level: nil,
                plainText: plainText,
                mediaRef: nil,
                richSpans: [],
                tableData: MarkdownTableData(headers: headers, rows: rows, alignments: alignments, spans: spans),
                codeLanguage: nil
            )
        )
    }

    private static func collectSafeHTMLBlock(_ rawHTML: String, into output: inout [RawProjectedBlock]) {
        let trimmed = rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.hasPrefix("<!--") && trimmed.hasSuffix("-->") {
            return
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<script") || lower.hasPrefix("<style") {
            return
        }
        if lower == "<hr>" || lower == "<hr/>" || lower == "<hr />" {
            output.append(
                RawProjectedBlock(
                    blockType: "divider",
                    level: nil,
                    plainText: "",
                    mediaRef: nil,
                    richSpans: [],
                    tableData: nil,
                    codeLanguage: nil
                )
            )
            return
        }
        let stripped = trimmed
            .replacing(#/<script[\s\S]*?</script>/#.ignoresCase(), with: "")
            .replacing(#/<style[\s\S]*?</style>/#.ignoresCase(), with: "")
            .replacing(#/<[^>]+>/#, with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return }
        output.append(
            RawProjectedBlock(
                blockType: "paragraph",
                level: nil,
                plainText: stripped,
                mediaRef: nil,
                richSpans: [],
                tableData: nil,
                codeLanguage: nil
            )
        )
    }

    // MARK: - Inline AST Walking & UTF-16 Offsets

    private static func appendInline(_ node: any Markup, into buffer: inout InlineBuffer) {
        switch node {
        case let textNode as Markdown.Text:
            // CJK emphasis normalization can insert a marker *outside*
            // the nested link node, leaving it as a separate sibling.
            // Do not count that marker in a cell or paragraph's UTF-16
            // offsets. A legacy standalone placeholder stays untouched.
            if buffer.stripSyntheticZWSP, textNode.string == "\u{200B}",
               textNode.parent is Markdown.Strong || textNode.parent is Markdown.Emphasis { return }
            buffer.append(textNode.string)

        case is Markdown.SoftBreak:
            buffer.append(" ")

        case is Markdown.LineBreak:
            buffer.appendNewlineSeparator()

        case let codeNode as Markdown.InlineCode:
            let start = buffer.utf16Length
            buffer.append(codeNode.code)
            let end = buffer.utf16Length
            if end > start {
                buffer.spans.append(RichSpan(start: start, end: end, kind: "code", href: nil))
            }

        case let strong as Markdown.Strong:
            let start = buffer.utf16Length
            for child in strong.children {
                appendInline(child, into: &buffer)
            }
            let end = buffer.utf16Length
            if end > start {
                buffer.spans.append(RichSpan(start: start, end: end, kind: "bold", href: nil))
            }

        case let emphasis as Markdown.Emphasis:
            let start = buffer.utf16Length
            for child in emphasis.children {
                appendInline(child, into: &buffer)
            }
            let end = buffer.utf16Length
            if end > start {
                buffer.spans.append(RichSpan(start: start, end: end, kind: "italic", href: nil))
            }

        case let strikethrough as Markdown.Strikethrough:
            let start = buffer.utf16Length
            for child in strikethrough.children {
                appendInline(child, into: &buffer)
            }
            let end = buffer.utf16Length
            if end > start {
                buffer.spans.append(RichSpan(start: start, end: end, kind: "strike", href: nil))
            }

        case let link as Markdown.Link:
            let start = buffer.utf16Length
            for child in link.children {
                appendInline(child, into: &buffer)
            }
            let end = buffer.utf16Length
            if end > start, let safeHref = sanitizedLinkURL(link.destination) {
                buffer.spans.append(RichSpan(start: start, end: end, kind: "link", href: safeHref))
            }

        case let image as Markdown.Image:
            let alt = extractPlainText(from: image.children, stripSyntheticZWSP: buffer.stripSyntheticZWSP)
            if !alt.isEmpty {
                buffer.append(alt)
            } else if let title = image.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                buffer.append(title)
            }

        case let inlineHTML as Markdown.InlineHTML:
            let lower = inlineHTML.rawHTML.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "<br>" || lower == "<br/>" || lower == "<br />" {
                buffer.appendNewlineSeparator()
            }

        default:
            for child in node.children {
                appendInline(child, into: &buffer)
            }
        }
    }

    private static func extractPlainText(from children: MarkupChildren, stripSyntheticZWSP: Bool) -> String {
        var buffer = InlineBuffer(stripSyntheticZWSP: stripSyntheticZWSP)
        for child in children {
            appendInline(child, into: &buffer)
        }
        return buffer.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractStandaloneImage(
        from paragraph: Markdown.Paragraph,
        stripSyntheticZWSP: Bool
    ) -> RawProjectedBlock? {
        let significant = Array(paragraph.children).filter { child in
            if child is Markdown.SoftBreak || child is Markdown.LineBreak {
                return false
            }
            if let textNode = child as? Markdown.Text {
                return !textNode.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return true
        }
        guard significant.count == 1 else { return nil }

        let targetImage: Markdown.Image?
        if let image = significant[0] as? Markdown.Image {
            targetImage = image
        } else if let link = significant[0] as? Markdown.Link {
            let linkChildren = Array(link.children).filter { child in
                if let textNode = child as? Markdown.Text {
                    return !textNode.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                return true
            }
            targetImage = linkChildren.count == 1 ? (linkChildren[0] as? Markdown.Image) : nil
        } else {
            targetImage = nil
        }

        guard let image = targetImage else { return nil }
        let mediaRef = sanitizedMediaURL(image.source)
        let alt = extractPlainText(from: image.children, stripSyntheticZWSP: stripSyntheticZWSP)
        let caption = !alt.isEmpty
            ? alt
            : (image.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
        guard mediaRef != nil || !caption.isEmpty else { return nil }

        return RawProjectedBlock(
            blockType: "image",
            level: nil,
            plainText: caption,
            mediaRef: mediaRef,
            richSpans: [],
            tableData: nil,
            codeLanguage: nil
        )
    }

    private static func sanitizedMediaURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var schemeCheck = ""
        schemeCheck.unicodeScalars.append(
            contentsOf: trimmed.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
        )
        let lower = schemeCheck.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") || lower.hasPrefix("data:text/html") {
            return nil
        }
        return trimmed
    }

    private static func extractStandaloneDisplayMath(from trimmedText: String) -> String? {
        guard trimmedText.hasPrefix("$$"),
              trimmedText.hasSuffix("$$"),
              trimmedText.count > 4 else {
            return nil
        }
        let inner = String(trimmedText.dropFirst(2).dropLast(2))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return inner.isEmpty ? nil : inner
    }

    private static func trimInlineResult(text: String, spans: [RichSpan]) -> (String, [RichSpan]) {
        guard !text.isEmpty else { return ("", []) }
        let scalars = text.unicodeScalars
        var startIdx = scalars.startIndex
        var leadingUTF16 = 0
        while startIdx < scalars.endIndex,
              isStandardWhitespace(scalars[startIdx]) {
            leadingUTF16 += scalars[startIdx].utf16.count
            startIdx = scalars.index(after: startIdx)
        }
        var endIdx = scalars.endIndex
        while endIdx > startIdx {
            let prev = scalars.index(before: endIdx)
            if isStandardWhitespace(scalars[prev]) {
                endIdx = prev
            } else {
                break
            }
        }
        var trimmed = ""
        trimmed.unicodeScalars.append(contentsOf: scalars[startIdx..<endIdx])
        let trimmedUTF16Length = trimmed.utf16.count
        guard trimmedUTF16Length > 0 else { return ("", []) }

        let adjusted: [RichSpan] = spans.compactMap { span in
            let newStart = max(0, min(span.start - leadingUTF16, trimmedUTF16Length))
            let newEnd = max(0, min(span.end - leadingUTF16, trimmedUTF16Length))
            guard newEnd > newStart else { return nil }
            return RichSpan(start: newStart, end: newEnd, kind: span.kind, href: span.href)
        }.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            if lhs.end != rhs.end { return lhs.end < rhs.end }
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return (lhs.href ?? "") < (rhs.href ?? "")
        }
        return (trimmed, adjusted)
    }

    // MARK: - Sidecar Overlay & Locator Resolution

    private struct VideoBlockPlainTextMetadata: Encodable {
        let posterURL: String?
        let embedURL: String?
        let provider: String?
        let durationSeconds: Int?
    }

    private static func nonEmptyTrimmed(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func looksLikeHTTPURL(_ raw: String?) -> Bool {
        guard let trimmed = nonEmptyTrimmed(raw)?.lowercased() else { return false }
        return trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
    }

    private static func isCompatibleOverlay(rawType: String, sidecarType: String) -> Bool {
        if rawType == sidecarType { return true }
        if rawType == "image" && sidecarType == "cover" { return true }
        if (rawType == "blockquote" || rawType == "quote") && (sidecarType == "blockquote" || sidecarType == "quote") {
            return true
        }
        if sidecarType == "video" && (rawType == "image" || rawType == "paragraph" || rawType == "blockquote") {
            return true
        }
        if sidecarType == "tweet" && (rawType == "blockquote" || rawType == "paragraph") {
            return true
        }
        return false
    }

    private static func isStructuredEmbedType(_ blockType: String) -> Bool {
        blockType == "cover" || blockType == "video" || blockType == "tweet"
    }

    private static func isEmptyPlaceholderText(_ text: String, meta: [String: JSONValue]?) -> Bool {
        if meta?["empty_plain_text"]?.boolValue == true {
            return true
        }
        let trimmed = trimmingStandardWhitespace(text)
        return !trimmed.isEmpty && trimmed.unicodeScalars.allSatisfy { $0.value == 0x200B }
    }

    private static func resolveVideoFields(
        overlay: MarkdownSidecarBlock?,
        raw: RawProjectedBlock?
    ) -> (mediaRef: String?, plainText: String, level: Int?) {
        let meta = overlay?.mediaMeta
        let videoURL = nonEmptyTrimmed(meta?["video_url"]?.stringValue)
        let embedURL = nonEmptyTrimmed(meta?["embed_url"]?.stringValue)
        let overlayMediaRef = nonEmptyTrimmed(overlay?.mediaRef)
        let rawMediaRef = nonEmptyTrimmed(raw?.mediaRef)
        let resolvedMediaRef = videoURL ?? embedURL ?? overlayMediaRef ?? rawMediaRef

        let posterURL = nonEmptyTrimmed(meta?["poster_url"]?.stringValue)
            ?? nonEmptyTrimmed(meta?["poster"]?.stringValue)
            ?? nonEmptyTrimmed(meta?["image_url"]?.stringValue)
            ?? (raw?.blockType == "image" ? rawMediaRef : nil)
            ?? (looksLikeHTTPURL(raw?.plainText) ? nonEmptyTrimmed(raw?.plainText) : nil)

        let provider = nonEmptyTrimmed(meta?["provider"]?.stringValue)
        let durationSeconds: Int? = meta?["duration_seconds"]?.doubleValue.map { max(0, Int($0.rounded())) }
            ?? overlay?.level
            ?? raw?.level

        let resolvedPlainText: String
        if let rawText = nonEmptyTrimmed(raw?.plainText), rawText.hasPrefix("{") {
            resolvedPlainText = rawText
        } else if embedURL != nil || provider != nil || durationSeconds != nil {
            let metadata = VideoBlockPlainTextMetadata(
                posterURL: posterURL,
                embedURL: embedURL,
                provider: provider,
                durationSeconds: durationSeconds
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if let data = try? encoder.encode(metadata),
               let encoded = String(data: data, encoding: .utf8) {
                resolvedPlainText = encoded
            } else {
                resolvedPlainText = posterURL ?? ""
            }
        } else if let posterURL {
            resolvedPlainText = posterURL
        } else if let rawText = raw?.plainText, !isEmptyPlaceholderText(rawText, meta: meta), !rawText.isEmpty {
            resolvedPlainText = rawText
        } else if let caption = nonEmptyTrimmed(overlay?.caption), !isEmptyPlaceholderText(caption, meta: meta) {
            resolvedPlainText = caption
        } else {
            resolvedPlainText = ""
        }

        return (mediaRef: resolvedMediaRef, plainText: resolvedPlainText, level: durationSeconds)
    }

    private static func makeEmbedBlock(from embed: MarkdownSidecarBlock, position: Int) -> ContentBlock {
        let finalLocatorID: String
        if let legacy = nonEmptyTrimmed(embed.legacyV1LocatorID) {
            finalLocatorID = legacy
        } else if let explicit = nonEmptyTrimmed(embed.locatorID) {
            finalLocatorID = explicit
        } else {
            let seed = embed.caption ?? embed.mediaRef ?? embed.blockType
            finalLocatorID = LocatorBuilder.blockLocator(position: position, plainText: seed)
        }

        if embed.blockType == "video" {
            let resolved = resolveVideoFields(overlay: embed, raw: nil)
            return ContentBlock(
                locatorID: finalLocatorID,
                position: position,
                blockType: "video",
                level: resolved.level,
                plainText: resolved.plainText,
                mediaRef: resolved.mediaRef,
                richSpans: embed.richSpans ?? []
            )
        }

        var embedPlainText: String
        if let caption = embed.caption, !caption.isEmpty {
            embedPlainText = caption
        } else {
            embedPlainText = embed.alt ?? ""
        }
        if isEmptyPlaceholderText(embedPlainText, meta: embed.mediaMeta) {
            embedPlainText = ""
        }

        return ContentBlock(
            locatorID: finalLocatorID,
            position: position,
            blockType: embed.blockType,
            level: embed.level,
            plainText: embedPlainText,
            mediaRef: embed.mediaRef,
            richSpans: embed.richSpans ?? []
        )
    }

    private static func applySidecarOverlay(
        rawBlocks: [RawProjectedBlock],
        sidecar: MarkdownSidecar?
    ) -> ProjectedArticleDocument {
        let sidecarBlocksByPosition: [Int: MarkdownSidecarBlock] = Dictionary(
            (sidecar?.blocks ?? []).map { ($0.position, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var consumedPositions: Set<Int> = []
        var finalBlocks: [ContentBlock] = []
        var tablesByLocator: [String: MarkdownTableData] = [:]
        var codeLanguageByLocator: [String: String] = [:]
        var aliases: [String: String] = sidecar?.locatorAliases ?? [:]
        var positionShift = 0

        for (index, raw) in rawBlocks.enumerated() {
            while let pendingEmbed = sidecarBlocksByPosition[index + positionShift],
                  isStructuredEmbedType(pendingEmbed.blockType),
                  !isCompatibleOverlay(rawType: raw.blockType, sidecarType: pendingEmbed.blockType),
                  !consumedPositions.contains(pendingEmbed.position) {
                if raw.tableData != nil,
                   !sidecarBlocksByPosition.values.contains(where: {
                       $0.position > pendingEmbed.position && $0.blockType == "table" &&
                           !consumedPositions.contains($0.position)
                   }) {
                    // A stale image placeholder at this table position isn't
                    // a new cover that can shift every subsequent locator.
                    consumedPositions.insert(pendingEmbed.position)
                    break
                }
                consumedPositions.insert(pendingEmbed.position)
                let embedPosition = finalBlocks.count
                finalBlocks.append(makeEmbedBlock(from: pendingEmbed, position: embedPosition))
                positionShift += 1
            }

            let targetPos = index + positionShift
            let candidateOverlay = sidecarBlocksByPosition[targetPos]
            let overlay: MarkdownSidecarBlock? = {
                guard let candidateOverlay, !consumedPositions.contains(candidateOverlay.position) else {
                    return nil
                }
                return isCompatibleOverlay(rawType: raw.blockType, sidecarType: candidateOverlay.blockType)
                    ? candidateOverlay
                    : nil
            }()
            if let overlay {
                consumedPositions.insert(overlay.position)
            }

            let blockType: String = {
                if let overlayType = nonEmptyTrimmed(overlay?.blockType) {
                    return overlayType
                }
                return raw.blockType
            }()

            let level: Int?
            let mediaRef: String?
            var plainText: String
            var spans: [RichSpan]

            if raw.tableData != nil {
                // Source AST is authoritative for table structure and inline links.
                // Sidecars only contribute locator continuity here.
                level = raw.level
                mediaRef = nil
                plainText = raw.plainText
                spans = raw.richSpans
            } else if blockType == "video" {
                let videoFields = resolveVideoFields(overlay: overlay, raw: raw)
                level = videoFields.level
                mediaRef = videoFields.mediaRef
                plainText = videoFields.plainText
                spans = []
            } else {
                level = overlay?.level ?? raw.level
                mediaRef = overlay?.mediaRef ?? raw.mediaRef

                if blockType == "cover" || blockType == "image" {
                    if let caption = overlay?.caption, !caption.isEmpty {
                        plainText = caption
                    } else if !raw.plainText.isEmpty {
                        plainText = raw.plainText
                    } else if let alt = overlay?.alt, !alt.isEmpty {
                        plainText = alt
                    } else {
                        plainText = ""
                    }
                } else if blockType == "tweet" {
                    if !raw.plainText.isEmpty {
                        plainText = raw.plainText
                    } else {
                        plainText = overlay?.caption ?? ""
                    }
                } else {
                    plainText = raw.plainText
                }

                spans = !raw.richSpans.isEmpty ? raw.richSpans : (overlay?.richSpans ?? [])

                if isEmptyPlaceholderText(plainText, meta: overlay?.mediaMeta) {
                    plainText = ""
                    spans = []
                }
            }

            let blockPosition = finalBlocks.count
            let seed: String
            if !plainText.isEmpty {
                seed = plainText
            } else if let mediaRef, !mediaRef.isEmpty {
                seed = mediaRef
            } else {
                seed = blockType
            }
            let computedLocator = LocatorBuilder.blockLocator(position: blockPosition, plainText: seed)

            let finalLocatorID: String
            if let legacy = nonEmptyTrimmed(overlay?.legacyV1LocatorID) {
                finalLocatorID = legacy
            } else if let explicit = nonEmptyTrimmed(overlay?.locatorID) {
                finalLocatorID = explicit
            } else {
                finalLocatorID = computedLocator
            }

            if let explicit = nonEmptyTrimmed(overlay?.locatorID),
               let legacy = nonEmptyTrimmed(overlay?.legacyV1LocatorID),
               explicit != legacy,
               aliases[explicit] == nil {
                aliases[explicit] = legacy
            }

            if let tableData = raw.tableData, blockType == "table" {
                tablesByLocator[finalLocatorID] = tableData
            }
            if let lang = raw.codeLanguage
                ?? nonEmptyTrimmed(overlay?.mediaMeta?["language"]?.stringValue) {
                codeLanguageByLocator[finalLocatorID] = lang
            }

            finalBlocks.append(
                ContentBlock(
                    locatorID: finalLocatorID,
                    position: blockPosition,
                    blockType: blockType,
                    level: level,
                    plainText: plainText,
                    mediaRef: mediaRef,
                    richSpans: spans,
                    tableData: raw.tableData
                )
            )
        }

        // Preserve any trailing structured non-Markdown sidecar embeds (cover/video/tweet).
        let unconsumedEmbeds = (sidecar?.blocks ?? [])
            .filter { block in
                !consumedPositions.contains(block.position) && isStructuredEmbedType(block.blockType)
            }
            .sorted { $0.position < $1.position }

        for embed in unconsumedEmbeds {
            let embedPosition = finalBlocks.count
            finalBlocks.append(makeEmbedBlock(from: embed, position: embedPosition))
        }

        return ProjectedArticleDocument(
            blocks: finalBlocks,
            tablesByLocator: tablesByLocator,
            codeLanguageByLocator: codeLanguageByLocator,
            locatorAliases: aliases
        )
    }

    private static func decodeTableData(from meta: [String: JSONValue]?) -> MarkdownTableData? {
        // For old sidecars, accept only complete matching geometry. A sidecar
        // without the original source is not independently a link author.
        guard let meta,
              let data = try? JSONEncoder().encode(meta),
              let shape = try? JSONDecoder().decode(MarkdownTableData.self, from: data) else { return nil }
        return MarkdownTableData(headers: shape.headers, rows: shape.rows, alignments: shape.alignments)
    }
}

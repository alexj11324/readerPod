import Foundation

// MARK: - Structured Local HTML / XHTML DOM AST

/// Platform-agnostic, immutable HTML/XHTML DOM tree node for offline local document conversion.
///
/// Designed so both Apple `Foundation.XMLParser` (well-formed EPUB XHTML) and `SwiftSoup`
/// (lenient WHATWG HTML5 local files) project into a single structured DOM -> canonical
/// `markdown_v1` converter — eliminating custom regex HTML strippers and parallel parsers.
public indirect enum LocalHTMLDOMNode: Equatable, Hashable, Sendable {
    case document(children: [LocalHTMLDOMNode])
    case element(tag: String, attributes: [String: String], children: [LocalHTMLDOMNode])
    case text(String)
}

public struct LocalHTMLConversionResult: Equatable, Hashable, Sendable {
    public let title: String?
    public let author: String?
    public let markdown: String
    public let contentFormat: String

    public init(
        title: String?,
        author: String?,
        markdown: String,
        contentFormat: String = "markdown_v1"
    ) {
        self.title = title
        self.author = author
        self.markdown = markdown
        self.contentFormat = contentFormat
    }
}

public enum LocalHTMLParseError: Error, LocalizedError, Equatable, Sendable {
    case emptyInput
    case malformedXHTML(String)
    case nestingDepthExceeded(maxDepth: Int)

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "The HTML or XHTML document is empty."
        case .malformedXHTML(let reason):
            return "Malformed XHTML content: \(reason)"
        case .nestingDepthExceeded(let maxDepth):
            return "Document element nesting exceeded the safe depth limit (\(maxDepth))."
        }
    }
}

// MARK: - Deterministic DOM -> Canonical Markdown (`markdown_v1`) Converter

/// Converts a structured `LocalHTMLDOMNode` tree (from Apple `XMLParser` or `SwiftSoup`)
/// into canonical GFM Markdown (`markdown_v1`) suitable for `MarkdownBlockProjector` (`swift-markdown`).
///
/// Zero regex HTML parsing: all structure, metadata, lists, blockquotes, code fences,
/// GFM tables, and safe links are derived strictly from DOM nodes.
public enum LocalHTMLMarkdownConverter: Sendable {
    public static let canonicalContentFormat = "markdown_v1"
    public static let defaultMaxNestingDepth = 64

    private static let skippedContainerTags: Set<String> = [
        "head", "script", "style", "noscript", "svg", "template",
        "iframe", "object", "embed", "canvas", "audio", "video",
        "form", "button", "input", "select", "textarea"
    ]

    private static let allowedLinkSchemes: Set<String> = ["http", "https", "mailto"]
    private static let allowedImageSchemes: Set<String> = ["http", "https"]

    /// Parses well-formed XHTML (e.g. EPUB 2/3 chapters) using Apple's native `Foundation.XMLParser`
    /// with XXE external entity resolution explicitly disabled and bounded nesting depth.
    public static func parseXHTMLToDOM(
        _ data: Data,
        maxDepth: Int = defaultMaxNestingDepth
    ) throws -> LocalHTMLDOMNode {
        guard !data.isEmpty else {
            throw LocalHTMLParseError.emptyInput
        }
        let clampedDepth = max(8, maxDepth)
        let delegate = XHTMLDOMParserDelegate(maxDepth: clampedDepth)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false

        let succeeded = parser.parse()
        if delegate.exceededDepth {
            throw LocalHTMLParseError.nestingDepthExceeded(maxDepth: clampedDepth)
        }
        if !succeeded {
            let reason = parser.parserError?.localizedDescription ?? "Invalid XML syntax"
            throw LocalHTMLParseError.malformedXHTML(reason)
        }
        return LocalHTMLDOMNode.document(children: delegate.rootChildren)
    }

    /// Convenience helper for UTF-8 XHTML strings.
    public static func parseXHTMLToDOM(
        _ xhtml: String,
        maxDepth: Int = defaultMaxNestingDepth
    ) throws -> LocalHTMLDOMNode {
        let stripped = stripUTF8BOM(xhtml)
        guard let data = stripped.data(using: .utf8), !data.isEmpty else {
            throw LocalHTMLParseError.emptyInput
        }
        return try parseXHTMLToDOM(data, maxDepth: maxDepth)
    }

    /// Converts a structured DOM tree into canonical `markdown_v1` plus extracted title/author metadata.
    public static func convertDOMToMarkdown(
        _ root: LocalHTMLDOMNode,
        fallbackHeadingTitle: String? = nil
    ) -> LocalHTMLConversionResult {
        var extractedTitle: String?
        var extractedAuthor: String?
        extractHeadMetadata(from: root, title: &extractedTitle, author: &extractedAuthor)

        var blocks: [String] = []
        renderBlocks(from: root, listDepth: 0, into: &blocks)

        let normalizedBlocks = blocks
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var finalBlocks: [String] = []
        if let heading = fallbackHeadingTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !heading.isEmpty {
            let firstHasHeading = normalizedBlocks.first?.hasPrefix("#") == true
            if !firstHasHeading {
                finalBlocks.append("## \(escapeInlineText(heading))")
            }
        }
        finalBlocks.append(contentsOf: normalizedBlocks)

        let markdown = finalBlocks
            .joined(separator: "\n\n")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return LocalHTMLConversionResult(
            title: extractedTitle,
            author: extractedAuthor,
            markdown: markdown,
            contentFormat: canonicalContentFormat
        )
    }

    /// Parses well-formed XHTML directly to canonical `markdown_v1` using Apple `Foundation.XMLParser`.
    public static func convertXHTMLToMarkdown(
        _ data: Data,
        fallbackHeadingTitle: String? = nil,
        maxDepth: Int = defaultMaxNestingDepth
    ) throws -> LocalHTMLConversionResult {
        let dom = try parseXHTMLToDOM(data, maxDepth: maxDepth)
        return convertDOMToMarkdown(dom, fallbackHeadingTitle: fallbackHeadingTitle)
    }

    // MARK: - Metadata Extraction

    private static func extractHeadMetadata(
        from node: LocalHTMLDOMNode,
        title: inout String?,
        author: inout String?
    ) {
        switch node {
        case .text:
            return
        case .document(let children):
            for child in children {
                extractHeadMetadata(from: child, title: &title, author: &author)
            }
        case .element(let tag, let attributes, let children):
            let lowerTag = localTagName(tag)
            if lowerTag == "title", title == nil {
                let raw = collapseInlineWhitespace(collectPlainText(from: children))
                if !raw.isEmpty {
                    title = raw
                }
                return
            }
            if lowerTag == "meta", author == nil {
                let nameAttr = (attributes["name"] ?? attributes["property"] ?? "").lowercased()
                if nameAttr == "author" || nameAttr == "article:author" || nameAttr == "dc.creator" {
                    let content = (attributes["content"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !content.isEmpty {
                        author = content
                    }
                }
                return
            }
            if lowerTag == "body" {
                return
            }
            for child in children {
                extractHeadMetadata(from: child, title: &title, author: &author)
            }
        }
    }

    // MARK: - Block-Level DOM Traversal

    private static func renderBlocks(
        from node: LocalHTMLDOMNode,
        listDepth: Int,
        into blocks: inout [String]
    ) {
        switch node {
        case .text(let text):
            let cleaned = collapseInlineWhitespace(text)
            if !cleaned.isEmpty {
                blocks.append(cleaned)
            }
        case .document(let children):
            renderChildFlow(children, listDepth: listDepth, into: &blocks)
        case .element(let rawTag, let attributes, let children):
            let tag = localTagName(rawTag)
            if skippedContainerTags.contains(tag) {
                return
            }

            switch tag {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                let level = Int(String(tag.dropFirst())) ?? 2
                let text = collapseInlineWhitespace(renderInline(children))
                if !text.isEmpty {
                    let prefix = String(repeating: "#", count: min(6, max(1, level)))
                    blocks.append("\(prefix) \(text)")
                }

            case "p":
                let text = normalizeParagraphInline(renderInline(children))
                if !text.isEmpty {
                    blocks.append(text)
                }

            case "blockquote":
                var innerBlocks: [String] = []
                renderChildFlow(children, listDepth: listDepth, into: &innerBlocks)
                let cleanedInner = innerBlocks
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !cleanedInner.isEmpty {
                    let joined = cleanedInner.joined(separator: "\n\n")
                    let quoted = joined
                        .components(separatedBy: "\n")
                        .map { $0.isEmpty ? ">" : "> \($0)" }
                        .joined(separator: "\n")
                    blocks.append(quoted)
                }

            case "pre":
                let (language, codeText) = extractPreformattedCode(attributes: attributes, children: children)
                let trimmedCode = trimCodeFenceBody(codeText)
                if !trimmedCode.isEmpty {
                    let fence = chooseCodeFence(for: trimmedCode)
                    blocks.append("\(fence)\(language)\n\(trimmedCode)\n\(fence)")
                }

            case "ul", "ol":
                let lines = renderList(children: children, ordered: tag == "ol", depth: listDepth)
                if !lines.isEmpty {
                    blocks.append(lines.joined(separator: "\n"))
                }

            case "table":
                if let tableMarkdown = renderGFMTable(children: children) {
                    blocks.append(tableMarkdown)
                }

            case "hr":
                blocks.append("---")

            case "img":
                if let imgMarkdown = renderImage(attributes: attributes) {
                    blocks.append(imgMarkdown)
                }

            case "figure":
                var figureParts: [String] = []
                renderChildFlow(children, listDepth: listDepth, into: &figureParts)
                blocks.append(contentsOf: figureParts)

            case "figcaption":
                let caption = normalizeParagraphInline(renderInline(children))
                if !caption.isEmpty {
                    blocks.append("*\(caption)*")
                }

            case "html", "body", "main", "article", "section", "div", "header", "aside", "details", "summary", "dl", "dt", "dd":
                renderChildFlow(children, listDepth: listDepth, into: &blocks)

            default:
                renderChildFlow(children, listDepth: listDepth, into: &blocks)
            }
        }
    }

    private static func renderChildFlow(
        _ children: [LocalHTMLDOMNode],
        listDepth: Int,
        into blocks: inout [String]
    ) {
        var inlineBuffer: [LocalHTMLDOMNode] = []

        for child in children {
            if isBlockNode(child) {
                flushInlineBuffer(&inlineBuffer, into: &blocks)
                renderBlocks(from: child, listDepth: listDepth, into: &blocks)
            } else {
                inlineBuffer.append(child)
            }
        }
        flushInlineBuffer(&inlineBuffer, into: &blocks)
    }

    private static func flushInlineBuffer(
        _ inlineBuffer: inout [LocalHTMLDOMNode],
        into blocks: inout [String]
    ) {
        guard !inlineBuffer.isEmpty else { return }
        let rendered = normalizeParagraphInline(renderInline(inlineBuffer))
        inlineBuffer.removeAll()
        if !rendered.isEmpty {
            blocks.append(rendered)
        }
    }

    private static func isBlockNode(_ node: LocalHTMLDOMNode) -> Bool {
        guard case .element(let rawTag, _, _) = node else { return false }
        let tag = localTagName(rawTag)
        if skippedContainerTags.contains(tag) {
            return true
        }
        switch tag {
        case "html", "body", "main", "article", "section", "div", "header", "footer", "nav", "aside",
             "h1", "h2", "h3", "h4", "h5", "h6", "p", "blockquote", "pre",
             "ul", "ol", "li", "dl", "dt", "dd", "table", "hr", "figure", "figcaption", "details", "summary":
            return true
        default:
            return false
        }
    }

    // MARK: - List & Table Serialization

    private static func renderList(
        children: [LocalHTMLDOMNode],
        ordered: Bool,
        depth: Int
    ) -> [String] {
        var lines: [String] = []
        var itemNumber = 1
        let indent = String(repeating: "  ", count: min(depth, 6))

        for child in children {
            guard case .element(let rawTag, _, let itemChildren) = child,
                  localTagName(rawTag) == "li" else {
                continue
            }

            var inlineNodes: [LocalHTMLDOMNode] = []
            var nestedLists: [LocalHTMLDOMNode] = []
            for itemChild in itemChildren {
                if case .element(let nestedTag, _, _) = itemChild,
                   localTagName(nestedTag) == "ul" || localTagName(nestedTag) == "ol" {
                    nestedLists.append(itemChild)
                } else {
                    inlineNodes.append(itemChild)
                }
            }

            let marker = ordered ? "\(itemNumber)." : "-"
            let text = collapseInlineWhitespace(renderInline(inlineNodes))
            if !text.isEmpty {
                lines.append("\(indent)\(marker) \(text)")
                itemNumber += 1
            }

            for nested in nestedLists {
                if case .element(let nestedTag, _, let nestedChildren) = nested {
                    let subLines = renderList(
                        children: nestedChildren,
                        ordered: localTagName(nestedTag) == "ol",
                        depth: depth + 1
                    )
                    lines.append(contentsOf: subLines)
                }
            }
        }
        return lines
    }

    private static func renderGFMTable(children: [LocalHTMLDOMNode]) -> String? {
        var rows: [[String]] = []
        collectTableRows(from: children, into: &rows)
        let nonEmptyRows = rows.filter { row in
            row.contains { !$0.isEmpty }
        }
        guard let headerRow = nonEmptyRows.first, !headerRow.isEmpty else {
            return nil
        }

        let colCount = max(headerRow.count, nonEmptyRows.map(\.count).max() ?? headerRow.count)
        guard colCount > 0 else { return nil }

        func formatRow(_ cells: [String]) -> String {
            var padded = cells
            while padded.count < colCount {
                padded.append("")
            }
            let escaped = padded.prefix(colCount).map {
                $0.replacingOccurrences(of: "|", with: "\\|")
                    .replacingOccurrences(of: "\n", with: " ")
            }
            return "| \(escaped.joined(separator: " | ")) |"
        }

        var output: [String] = []
        output.append(formatRow(headerRow))
        output.append("| \(Array(repeating: "---", count: colCount).joined(separator: " | ")) |")
        for dataRow in nonEmptyRows.dropFirst() {
            output.append(formatRow(dataRow))
        }
        return output.joined(separator: "\n")
    }

    private static func collectTableRows(from nodes: [LocalHTMLDOMNode], into rows: inout [[String]]) {
        for node in nodes {
            guard case .element(let rawTag, _, let children) = node else { continue }
            let tag = localTagName(rawTag)
            if tag == "tr" {
                var cells: [String] = []
                for cellNode in children {
                    guard case .element(let cellTag, _, let cellChildren) = cellNode else { continue }
                    let lowerCell = localTagName(cellTag)
                    if lowerCell == "th" || lowerCell == "td" {
                        cells.append(collapseInlineWhitespace(renderInline(cellChildren, escapeLiterals: true)))
                    }
                }
                if !cells.isEmpty {
                    rows.append(cells)
                }
            } else if tag == "thead" || tag == "tbody" || tag == "tfoot" {
                collectTableRows(from: children, into: &rows)
            }
        }
    }

    // MARK: - Inline Serialization

    private static func renderInline(_ nodes: [LocalHTMLDOMNode], escapeLiterals: Bool = false) -> String {
        var result = ""
        for node in nodes {
            result.append(renderInlineNode(node, escapeLiterals: escapeLiterals))
        }
        return result
    }

    private static func renderInlineNode(_ node: LocalHTMLDOMNode, escapeLiterals: Bool = false) -> String {
        switch node {
        case .text(let text):
            guard escapeLiterals else { return text }
            // In HTML a bracketed Markdown sample is ordinary text, not
            // permission to invent a link or an emphasis run. Pipe escaping
            // happens once in formatRow after the cells are assembled.
            return text.reduce(into: "") { result, ch in
                if "\\[]*_`~<>".contains(ch) { result.append("\\") }
                result.append(ch)
            }
        case .document(let children):
            return renderInline(children, escapeLiterals: escapeLiterals)
        case .element(let rawTag, let attributes, let children):
            let tag = localTagName(rawTag)
            if skippedContainerTags.contains(tag) {
                return ""
            }
            switch tag {
            case "br":
                return "\n"
            case "strong", "b":
                let inner = collapseInlineWhitespace(renderInline(children, escapeLiterals: escapeLiterals))
                return inner.isEmpty ? "" : "**\(inner)**"
            case "em", "i":
                let inner = collapseInlineWhitespace(renderInline(children, escapeLiterals: escapeLiterals))
                return inner.isEmpty ? "" : "*\(inner)*"
            case "del", "s", "strike":
                let inner = collapseInlineWhitespace(renderInline(children, escapeLiterals: escapeLiterals))
                return inner.isEmpty ? "" : "~~\(inner)~~"
            case "code":
                let rawCode = collectPlainText(from: children)
                    .replacingOccurrences(of: "\r\n", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawCode.isEmpty else { return "" }
                if rawCode.contains("`") {
                    return "`` \(rawCode) ``"
                }
                return "`\(rawCode)`"
            case "a":
                let label = collapseInlineWhitespace(renderInline(children, escapeLiterals: escapeLiterals))
                guard !label.isEmpty else { return "" }
                if let safeHref = sanitizedLinkURL(attributes["href"]) {
                    return "[\(label)](\(safeHref))"
                }
                return label
            case "img":
                return renderImage(attributes: attributes) ?? ""
            case "p", "div":
                let inner = collapseInlineWhitespace(renderInline(children, escapeLiterals: escapeLiterals))
                return inner.isEmpty ? "" : "\(inner)\n"
            default:
                return renderInline(children, escapeLiterals: escapeLiterals)
            }
        }
    }

    private static func renderImage(attributes: [String: String]) -> String? {
        guard let safeSrc = sanitizedImageURL(attributes["src"]) else { return nil }
        let alt = collapseInlineWhitespace(attributes["alt"] ?? "")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
        return "![\(alt)](\(safeSrc))"
    }

    private static func sanitizedLinkURL(_ rawHref: String?) -> String? {
        guard let rawHref else { return nil }
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedLinkSchemes.contains(scheme) else {
            return nil
        }
        return trimmed.replacingOccurrences(of: " ", with: "%20")
    }

    private static func sanitizedImageURL(_ rawSrc: String?) -> String? {
        guard let rawSrc else { return nil }
        let trimmed = rawSrc.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              allowedImageSchemes.contains(scheme) else {
            return nil
        }
        return trimmed.replacingOccurrences(of: " ", with: "%20")
    }

    // MARK: - Code Block & Whitespace Helpers

    private static func extractPreformattedCode(
        attributes: [String: String],
        children: [LocalHTMLDOMNode]
    ) -> (language: String, code: String) {
        var language = extractCodeLanguage(fromClassAttribute: attributes["class"])
        for child in children {
            if case .element(let tag, let childAttrs, _) = child,
               localTagName(tag) == "code",
               language.isEmpty {
                language = extractCodeLanguage(fromClassAttribute: childAttrs["class"])
            }
        }
        let rawCode = collectPlainText(from: children)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return (language, rawCode)
    }

    private static func extractCodeLanguage(fromClassAttribute rawClass: String?) -> String {
        guard let rawClass, !rawClass.isEmpty else { return "" }
        for token in rawClass.split(whereSeparator: \.isWhitespace) {
            let lower = token.lowercased()
            let candidate: String
            if lower.hasPrefix("language-") {
                candidate = String(lower.dropFirst("language-".count))
            } else if lower.hasPrefix("lang-") {
                candidate = String(lower.dropFirst("lang-".count))
            } else {
                continue
            }
            let safe = candidate.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "+" || $0 == "#" }
            if !safe.isEmpty {
                return safe
            }
        }
        return ""
    }

    private static func trimCodeFenceBody(_ code: String) -> String {
        var lines = code.components(separatedBy: "\n")
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }

    private static func chooseCodeFence(for code: String) -> String {
        var run = 0
        var maxRun = 0
        for ch in code {
            if ch == "`" {
                run += 1
                maxRun = max(maxRun, run)
            } else {
                run = 0
            }
        }
        return String(repeating: "`", count: max(3, maxRun + 1))
    }

    private static func collectPlainText(from nodes: [LocalHTMLDOMNode]) -> String {
        var buffer = ""
        for node in nodes {
            switch node {
            case .text(let value):
                buffer.append(value)
            case .document(let children):
                buffer.append(collectPlainText(from: children))
            case .element(let tag, _, let children):
                let lower = localTagName(tag)
                if skippedContainerTags.contains(lower) {
                    continue
                }
                if lower == "br" {
                    buffer.append("\n")
                } else {
                    buffer.append(collectPlainText(from: children))
                }
            }
        }
        return buffer
    }

    private static func collapseInlineWhitespace(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func normalizeParagraphInline(_ raw: String) -> String {
        let lines = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private static func escapeInlineText(_ raw: String) -> String {
        collapseInlineWhitespace(raw)
    }

    private static func localTagName(_ rawTag: String) -> String {
        if let colonIndex = rawTag.lastIndex(of: ":") {
            return String(rawTag[rawTag.index(after: colonIndex)...]).lowercased()
        }
        return rawTag.lowercased()
    }

    private static func stripUTF8BOM(_ text: String) -> String {
        if text.hasPrefix("\u{FEFF}") {
            return String(text.dropFirst())
        }
        return text
    }

    // MARK: - Native XMLParser XHTML DOM Builder (Strictly Confined, Non-Escaping)

    private final class XHTMLDOMParserDelegate: NSObject, XMLParserDelegate {
        private struct Frame {
            let tag: String
            let attributes: [String: String]
            var children: [LocalHTMLDOMNode]
        }

        private let maxDepth: Int
        private var stack: [Frame] = []
        var rootChildren: [LocalHTMLDOMNode] = []
        var exceededDepth = false

        init(maxDepth: Int) {
            self.maxDepth = maxDepth
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if stack.count >= maxDepth {
                exceededDepth = true
                parser.abortParsing()
                return
            }
            var normalizedAttrs: [String: String] = [:]
            normalizedAttrs.reserveCapacity(attributeDict.count)
            for (key, value) in attributeDict {
                normalizedAttrs[key.lowercased()] = value
            }
            stack.append(Frame(tag: elementName, attributes: normalizedAttrs, children: []))
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard !string.isEmpty else { return }
            appendChild(.text(string))
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard let text = String(data: CDATABlock, encoding: .utf8), !text.isEmpty else { return }
            appendChild(.text(text))
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard let popped = stack.popLast() else { return }
            let element = LocalHTMLDOMNode.element(
                tag: popped.tag,
                attributes: popped.attributes,
                children: popped.children
            )
            appendChild(element)
        }

        private func appendChild(_ node: LocalHTMLDOMNode) {
            if stack.isEmpty {
                rootChildren.append(node)
            } else {
                stack[stack.count - 1].children.append(node)
            }
        }
    }
}

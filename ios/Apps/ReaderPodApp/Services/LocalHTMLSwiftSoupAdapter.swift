import Foundation
import ReaderPodCore
import SwiftSoup

/// Bridges `SwiftSoup` (WHATWG HTML5 parser, MIT) into ReaderPodCore's structured
/// `LocalHTMLDOMNode` -> canonical `markdown_v1` converter (`LocalHTMLMarkdownConverter`).
///
/// Strictly confined to offline Zone C local `.html`/`.htm` files and legacy non-XML EPUB 2
/// chapters — zero custom regex HTML stripping and zero remote Edge upload of private files.
public enum LocalHTMLSwiftSoupAdapter: Sendable {
    public static func parseHTMLToDOM(
        _ html: String,
        maxDepth: Int = LocalHTMLMarkdownConverter.defaultMaxNestingDepth
    ) throws -> LocalHTMLDOMNode {
        let trimmed = html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LocalHTMLParseError.emptyInput
        }
        let document = try SwiftSoup.parseHTML(html)
        let children = document.getChildNodes().compactMap {
            convertNode($0, depth: 0, maxDepth: max(8, maxDepth))
        }
        return LocalHTMLDOMNode.document(children: children)
    }

    public static func convertHTMLToMarkdown(
        _ html: String,
        fallbackHeadingTitle: String? = nil,
        maxDepth: Int = LocalHTMLMarkdownConverter.defaultMaxNestingDepth
    ) throws -> LocalHTMLConversionResult {
        let dom = try parseHTMLToDOM(html, maxDepth: maxDepth)
        return LocalHTMLMarkdownConverter.convertDOMToMarkdown(
            dom,
            fallbackHeadingTitle: fallbackHeadingTitle
        )
    }

    private static func convertNode(
        _ node: SwiftSoup.Node,
        depth: Int,
        maxDepth: Int
    ) -> LocalHTMLDOMNode? {
        guard depth <= maxDepth else { return nil }

        if let textNode = node as? SwiftSoup.TextNode {
            let text = textNode.getWholeText()
            return text.isEmpty ? nil : .text(text)
        }

        if let element = node as? SwiftSoup.Element {
            var attributes: [String: String] = [:]
            if let rawAttrs = element.getAttributes()?.asList() {
                attributes.reserveCapacity(rawAttrs.count)
                for attr in rawAttrs {
                    attributes[attr.getKey().lowercased()] = attr.getValue()
                }
            }
            let children = element.getChildNodes().compactMap {
                convertNode($0, depth: depth + 1, maxDepth: maxDepth)
            }
            return .element(
                tag: element.tagName(),
                attributes: attributes,
                children: children
            )
        }

        // Comments, DOCTYPE declarations, and script/style DataNodes are safely ignored.
        return nil
    }
}

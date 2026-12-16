import Foundation

/// Cell coordinates are zero-based and include the header at row zero.
/// Offsets refer only to the cell's displayed UTF-16 text, never the block.
public struct MarkdownTableData: Codable, Hashable, Sendable {
    public struct Link: Codable, Hashable, Sendable {
        public let id: String
        public let start: Int
        public let end: Int
        public let href: String

        var span: RichSpan { RichSpan(start: start, end: end, kind: "link", href: href) }
    }
    public struct CellLinks: Codable, Hashable, Sendable {
        public let row: Int
        public let column: Int
        public let links: [Link]
    }
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [String]
    public let cellLinks: [CellLinks]

    // Derived in one pass. Keying by the cell, rather than its plain text,
    // lets identical labels point to different publisher destinations.
    private let styles: [String: [RichSpan]]
    private let linksByCell: [String: [RichSpan]]

    enum CodingKeys: String, CodingKey {
        case headers, rows, alignments
        case cellLinks = "cell_links_v1"
        case styles = "cell_styles_v1"
    }

    public init(headers: [String], rows: [[String]], alignments: [String] = []) {
        self.init(headers: headers, rows: rows, alignments: alignments, spans: [:])
    }

    static func key(_ row: Int, _ column: Int) -> String { "r\(row)c\(column)" }

    init(headers: [String], rows: [[String]], alignments: [String], spans: [String: [RichSpan]]) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        var links: [CellLinks] = []
        var styleMap: [String: [RichSpan]] = [:]
        var linkMap: [String: [RichSpan]] = [:]
        if !spans.isEmpty {
            for (row, cells) in ([headers] + rows).enumerated() {
                for (column, text) in cells.enumerated() {
                    let key = Self.key(row, column)
                    guard let ranges = spans[key] else { continue }
                    let styled = ranges.filter {
                        ["bold", "italic", "code", "strike"].contains($0.kind) && $0.href == nil &&
                            $0.start >= 0 && $0.start < $0.end && $0.end <= text.utf16.count &&
                            Range(NSRange(location: $0.start, length: $0.end - $0.start), in: text) != nil
                    }
                    if !styled.isEmpty { styleMap[key] = styled }
                    let safe = ReaderInlineLinks.webLinks(in: text, spans: ranges)
                    guard !safe.isEmpty else { continue }
                    linkMap[key] = safe
                    links.append(CellLinks(row: row, column: column, links: safe.enumerated().compactMap { offset, span in
                        guard let href = span.href else { return nil }
                        return Link(id: key + "a\(offset)", start: span.start, end: span.end, href: href)
                    }))
                }
            }
        }
        self.cellLinks = links
        self.styles = styleMap
        self.linksByCell = linkMap
    }

    public func spans(row: Int, column: Int) -> [RichSpan] {
        let key = Self.key(row, column)
        return (styles[key] ?? []) + (linksByCell[key] ?? [])
    }

    public var plainText: String {
        ([headers] + rows).map { $0.joined(separator: " | ") }.joined(separator: "\n")
    }

    public func matching(_ source: String) -> MarkdownTableData? {
        !headers.isEmpty && plainText.utf8.elementsEqual(source.utf8) ? self : nil
    }

    /// Link metadata is optional. Invalid cells never displace the text or
    /// manufacture a new destination for a neighboring or duplicated label.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let headers = try values.decode([String].self, forKey: .headers)
        let rows = try values.decode([[String]].self, forKey: .rows)
        guard !headers.isEmpty, rows.allSatisfy({ $0.count == headers.count }) else {
            throw DecodingError.dataCorruptedError(forKey: .rows, in: values, debugDescription: "Not a rectangular table")
        }
        let alignments = (try? values.decode([String?].self, forKey: .alignments)) ?? []
        let alignment = headers.indices.map { i -> String in
            guard alignments.indices.contains(i), let code = alignments[i],
                  ["left", "center", "right"].contains(code) else { return "none" }
            return code
        }
        var spans = ((try? values.decode([String: [RichSpan]].self, forKey: .styles)) ?? [:])
            .mapValues { $0.filter { $0.kind != "link" } }
        if let records = try? values.decode([CellLinks].self, forKey: .cellLinks),
           let links = Self.verify(records, cells: [headers] + rows) {
            spans.merge(links, uniquingKeysWith: +)
        }
        self.init(headers: headers, rows: rows, alignments: alignment, spans: spans)
    }

    private static func verify(_ records: [CellLinks], cells: [[String]]) -> [String: [RichSpan]]? {
        var byKey: [String: [RichSpan]] = [:]
        for entry in records {
            let row = entry.row
            let column = entry.column
            let key = Self.key(row, column)
            guard cells.indices.contains(row), cells[row].indices.contains(column),
                  byKey[key] == nil, !entry.links.isEmpty else { return nil }
            let text = cells[row][column]
            let raw = entry.links.map(\.span)
            let accepted = ReaderInlineLinks.webLinks(in: text, spans: raw)
            guard accepted == raw else { return nil }
            for (index, link) in entry.links.enumerated() {
                guard link.id == "\(key)a\(index)", accepted[index].href?.utf8.elementsEqual(link.href.utf8) == true else {
                    return nil
                }
            }
            byKey[key] = accepted
        }
        return byKey
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(headers, forKey: .headers)
        try values.encode(rows, forKey: .rows)
        try values.encode(alignments, forKey: .alignments)
        if !cellLinks.isEmpty { try values.encode(cellLinks, forKey: .cellLinks) }
        if !styles.isEmpty { try values.encode(styles, forKey: .styles) }
    }
}

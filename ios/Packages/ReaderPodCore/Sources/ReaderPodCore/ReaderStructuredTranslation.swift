import Foundation

/// Translation owns only a set of text leaves, never a destination, a style,
/// an ordered list of cells, or an offset into another language's text.
/// Scope is the caller's local owner + article + edition fingerprint. Only
/// opaque, source-bound leaf IDs and plain display strings go over the wire.
public struct ReaderStructuredTranslation: Equatable, Sendable {
    public struct Leaf: Equatable, Sendable {
        public let id: String
        public let text: String
    }
    public struct Rendered: Equatable, Sendable {
        public let text: String
        public let spans: [RichSpan]
        public let table: MarkdownTableData?
    }

    private struct Part: Equatable, Sendable {
        let value: String
        let leaf: Int?
        let end: Int
    }

    private struct Container: Equatable, Sendable {
        let key: String
        let parts: [Part]
        let spans: [RichSpan]
    }

    private let containers: [Container]
    private let original: MarkdownTableData?
    public let leaves: [Leaf]

    /// URLs inside human-visible labels (including clipped URL labels) and
    /// literal code stay local. No Markdown, href metadata or destination URL
    /// is needed by the translation service to translate an anchor label.
    public static func isLocalLiteral(_ text: String) -> Bool {
        text.contains("://") || text.localizedCaseInsensitiveContains("mailto:") ||
            text.firstMatch(of: #/(?:^|\s)(?:[\w-]+\.)+[\w-]{2,}(?:[\/?#]|$)/#) != nil
    }

    public init?(_ block: ContentBlock, scope: String) {
        guard !scope.isEmpty, !block.locatorID.isEmpty else { return nil }
        let table = block.tableData
        if block.blockType == "table" {
            guard table != nil else { return nil }
        } else if (block.richSpans ?? []).isEmpty { return nil }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let bytes = try? encoder.encode(block) else { return nil }
        let digest = LocatorBuilder.sha256Hex("readerpod.leaves.v1:\(scope.utf8.count):\(scope):\(String(decoding: bytes, as: UTF8.self))")
        var containers: [Container] = []
        var leaves: [Leaf] = []

        func append(_ text: String, key: String, spans raw: [RichSpan]) -> Bool {
            let links = ReaderInlineLinks.verified(in: text, spans: raw)
            guard links.count == raw.filter({ $0.kind == "link" }).count else { return false }
            let spans = links + raw.filter {
                ["code", "bold", "italic", "strike"].contains($0.kind) && $0.href == nil &&
                    $0.start >= 0 && $0.end > $0.start && $0.end <= text.utf16.count &&
                    Range(NSRange(location: $0.start, length: $0.end - $0.start), in: text) != nil
            }
            // Split only at actual inline boundaries; strong/emphasis may be
            // nested inside a link, and a single linked label may cross styles.
            let ends = Set(spans.flatMap { [$0.start, $0.end] } + [0, text.utf16.count]).sorted()
            var parts: [Part] = []
            var ordinary = 0
            for (lo, hi) in zip(ends, ends.dropFirst()) {
                guard let range = Range(NSRange(location: lo, length: hi - lo), in: text) else { return false }
                let rawSlice = String(text[range])
                let anchor = links.firstIndex { $0.start <= lo && $0.end >= hi }
                let literal = spans.contains { $0.kind == "code" && $0.start <= lo && $0.end >= hi }
                let name: String
                if let anchor { name = "a\(anchor)" } else { name = "t\(ordinary)"; ordinary += 1 }
                // Retain edge whitespace locally. The transport strips it and
                // is not responsible for spacing between neighboring runs.
                let first = rawSlice.firstIndex { !$0.isWhitespace } ?? rawSlice.endIndex
                let limit = rawSlice.lastIndex { !$0.isWhitespace }.map { rawSlice.index(after: $0) } ?? first
                let clean = String(rawSlice[first..<limit])
                let local = literal || clean.isEmpty || Self.isLocalLiteral(clean) ||
                    !clean.contains(where: { $0.isLetter })
                if local {
                    parts.append(Part(value: rawSlice, leaf: nil, end: hi))
                    continue
                }
                var position = lo
                let left = String(rawSlice[..<first])
                if !left.isEmpty {
                    let next = position + left.utf16.count
                    parts.append(Part(value: left, leaf: nil, end: next))
                    position = next
                }
                // The existing Worker prompt caps a leaf at 2,400 UTF-16 units.
                // Split earlier at complete characters rather than losing a tail.
                var segment = ""
                var segmentLength = 0
                func submit() {
                    guard !segment.isEmpty else { return }
                    let index = leaves.count
                    let id = "leaf1_\(digest)_\(key)_\(name)_\(index)"
                    leaves.append(Leaf(id: id, text: segment))
                    parts.append(Part(value: segment, leaf: index, end: position + segmentLength))
                    position += segmentLength
                    segment = ""
                    segmentLength = 0
                }
                for ch in clean {
                    let count = ch.utf16.count
                    guard count <= 2200 else { return false }
                    if segmentLength + count > 2200 { submit() }
                    segment.append(ch)
                    segmentLength += count
                }
                submit()
                if position < hi {
                    parts.append(Part(value: String(rawSlice[limit...]), leaf: nil, end: hi))
                }
            }
            containers.append(Container(key: key, parts: parts, spans: spans))
            return true
        }

        if let table {
            for (row, cells) in ([table.headers] + table.rows).enumerated() {
                for (column, text) in cells.enumerated() {
                    guard append(text, key: MarkdownTableData.key(row, column),
                                 spans: table.spans(row: row, column: column)) else { return nil }
                }
            }
        } else {
            guard append(block.plainText, key: "p", spans: block.richSpans ?? []) else { return nil }
        }
        self.containers = containers
        self.leaves = leaves
        self.original = table
    }

    public static func accepts(_ result: String) -> Bool {
        !result.isEmpty && result.utf16.count <= 32_768 && !isLocalLiteral(result) &&
            !result.contains("](") && !result.localizedCaseInsensitiveContains("href=") &&
            !result.unicodeScalars.contains {
                ($0.value < 32 && ![9, 10, 13].contains($0.value)) || $0.value == 127
            } && result.contains(where: { !$0.isWhitespace })
    }

    /// Strict batch proof for local callers. The production text transport
    /// checks each response ID and terminal receipt before committing a leaf;
    /// neither drafts nor unknown word positions enter a rendered block.
    public func render(pairs: [(String, String)]) -> Rendered? {
        guard pairs.count == leaves.count,
              zip(pairs, leaves).allSatisfy({ $0.0.0 == $0.1.id }) else { return nil }
        var index = 0
        return render { _ in
            defer { index += 1 }
            return pairs[index].1
        }
    }

    public func render(lookup: (Leaf) -> String?) -> Rendered? {
        var values: [String] = []
        for leaf in leaves {
            guard let output = lookup(leaf), Self.accepts(output) else { return nil }
            values.append(output)
        }
        var ranges: [String: [RichSpan]] = [:]
        var result: [String] = []
        for container in containers {
            var text = ""
            var offsets: [Int: Int] = [0: 0]
            var length = 0
            var translatedBefore = false
            for part in container.parts {
                var value = part.leaf.map { values[$0] } ?? part.value
                // One separator space after the English lead-in is not
                // needed after translated CJK punctuation. Keep hard
                // breaks, code, and all source offsets otherwise intact.
                if part.leaf == nil, translatedBefore, value == " ",
                   let last = text.last, "。！？：、；，".contains(last) {
                    value = ""
                }
                translatedBefore = part.leaf != nil && !value.utf8.elementsEqual(part.value.utf8)
                length += value.utf16.count
                offsets[part.end] = length
                text += value
            }
            var mapped: [RichSpan] = []
            for old in container.spans {
                guard let start = offsets[old.start], let end = offsets[old.end], end > start,
                      Range(NSRange(location: start, length: end - start), in: text) != nil else { return nil }
                mapped.append(RichSpan(start: start, end: end, kind: old.kind, href: old.href))
            }
            guard ReaderInlineLinks.verified(in: text, spans: mapped).count == mapped.filter({ $0.kind == "link" }).count else {
                return nil
            }
            if !mapped.isEmpty { ranges[container.key] = mapped }
            result.append(text)
        }
        guard let original else {
            return Rendered(text: result[0], spans: ranges["p"] ?? [], table: nil)
        }
        let width = original.headers.count
        let headers = Array(result.prefix(width))
        var i = width
        let rows = original.rows.map { row -> [String] in
            defer { i += row.count }
            return Array(result[i..<(i + row.count)])
        }
        let table = MarkdownTableData(headers: headers, rows: rows, alignments: original.alignments, spans: ranges)
        return Rendered(text: table.plainText, spans: [], table: table)
    }
}

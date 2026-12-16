import Foundation

/// Link destinations come from the publisher, never the visible (often truncated)
/// label. Coordinates are UTF-16 for TextKit, the wire and LocalContentBlock.
public enum ReaderInlineLinks {
    public static func target(_ raw: String?, relativeTo base: URL? = nil) -> URL? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 8_192,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: value, relativeTo: base)?.absoluteURL,
              url.user == nil, url.password == nil, let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "mailto" { return url }
        guard scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    /// Keep only valid, non-overlapping links. Never clip bounds onto another
    /// character, a partial UTF-16 scalar, an unrelated label or an empty range.
    public static func verified(in text: String, spans: [RichSpan]?) -> [RichSpan] {
        guard let spans, !spans.isEmpty else { return [] }
        let length = text.utf16.count
        let candidates = spans.filter {
            $0.kind == "link" && $0.start >= 0 && $0.end > $0.start && $0.end <= length
        }.sorted { $0.start < $1.start }
        var previousEnd = 0
        return candidates.enumerated().compactMap { i, link in
            defer { previousEnd = max(previousEnd, link.end) }
            guard previousEnd <= link.start,
                  i == candidates.count - 1 || candidates[i + 1].start >= link.end,
                  let range = Range(NSRange(location: link.start, length: link.end - link.start), in: text),
                  range.lowerBound.samePosition(in: text) != nil, range.upperBound.samePosition(in: text) != nil,
                  text[range].contains(where: { !$0.isWhitespace }),
                  let url = target(link.href) else { return nil }
            return RichSpan(start: link.start, end: link.end, kind: "link", href: url.absoluteString)
        }
    }

    /// Preview metadata is restricted to web links, even though body text
    /// can also carry an explicit mail action.
    public static func webLinks(in text: String, spans: [RichSpan]?) -> [RichSpan] {
        verified(in: text, spans: spans).filter {
            guard let scheme = target($0.href)?.scheme?.lowercased() else { return false }
            return scheme == "https" || scheme == "http"
        }
    }

    /// Translation cannot reuse source positions. Only an unchanged unique
    /// label in both strings has an unambiguous coordinate; otherwise the
    /// original link remains available on the original track.
    public static func translated(from source: String, to rendered: String, spans: [RichSpan]?) -> [RichSpan] {
        let links = verified(in: source, spans: spans)
        if source.utf8.elementsEqual(rendered.utf8) { return links }
        guard links.count <= 128, rendered.utf8.count <= 128_000 else { return [] }
        func unique(_ label: String, in value: String) -> NSRange? {
            guard let hit = value.range(of: label, options: .literal),
                  value.range(of: label, options: [.literal, .backwards]) == hit else { return nil }
            return NSRange(hit, in: value)
        }
        let mapped = links.compactMap { link -> RichSpan? in
            let original = NSRange(location: link.start, length: link.end - link.start)
            let label = (source as NSString).substring(with: original)
            guard label.count >= 2, unique(label, in: source) == original,
                  let destination = unique(label, in: rendered) else { return nil }
            return RichSpan(start: destination.location, end: NSMaxRange(destination), kind: "link", href: link.href)
        }
        return verified(in: rendered, spans: mapped)
    }

    /// The existing article/feed parser still owns whitespace, entity decoding
    /// and block identity. Preserve anchor boundaries through that same pass.
    /// Any ambiguity leaves the original plain text untouched and unlinked.
    public static func inHTML(
        _ html: String, baseURL: URL?, plainText: String,
        decode: (String) -> String, render: (String) -> String
    ) -> [RichSpan]? {
        guard html.utf8.count <= 256_000, html.range(of: "<a", options: .caseInsensitive) != nil,
              !html.contains("\u{E000}"), !html.contains("\u{E001}"),
              !plainText.contains("\u{E000}"), !plainText.contains("\u{E001}") else { return nil }
        var marked = ""
        var cursor = html.startIndex
        var open = false
        var addresses: [URL?] = []
        for match in html.matches(of: #/<!--[\s\S]*?-->|<(?:[^<>"']|"[^"]*"|'[^']*')*>/#) {
            let tag = String(html[match.range])
            let starts = tag.firstMatch(of: #/^<a(?:\s|>)/#.ignoresCase()) != nil
            let ends = tag.firstMatch(of: #/^<\/a\s*>$/#.ignoresCase()) != nil
            guard starts || ends else { continue }
            if starts {
                guard !open, addresses.count < 256 else { return nil }
                open = true
                let raw = attributeHref(tag)
                addresses.append(raw.flatMap { target(decode($0), relativeTo: baseURL) })
                marked += html[cursor..<match.range.upperBound]
                marked.append("\u{E000}")
            } else {
                guard open else { return nil }
                open = false
                marked += html[cursor..<match.range.lowerBound]
                marked.append("\u{E001}")
                marked += tag
            }
            cursor = match.range.upperBound
        }
        guard !open, !addresses.isEmpty else { return nil }
        marked += html[cursor...]
        var visible = ""
        var next = 0
        var pendingSpace = false
        var start: Int?
        var offset = 0
        var spans: [RichSpan] = []
        for scalar in render(marked).unicodeScalars {
            switch scalar {
            case "\u{E000}":
                guard !open, next < addresses.count else { return nil }
                open = true
            case "\u{E001}":
                guard open, next < addresses.count else { return nil }
                if let start, let address = addresses[next], start < offset {
                    spans.append(RichSpan(start: start, end: offset, kind: "link", href: address.absoluteString))
                }
                next += 1
                open = false
                start = nil
            default:
                if scalar.properties.isWhitespace { pendingSpace = offset > 0; continue }
                if pendingSpace { visible.append(" "); offset += 1; pendingSpace = false }
                if open, start == nil { start = offset }
                visible.unicodeScalars.append(scalar)
                offset += scalar.utf16.count
            }
        }
        guard !open, next == addresses.count, visible.utf8.elementsEqual(plainText.utf8) else { return nil }
        let result = verified(in: plainText, spans: spans)
        return result.isEmpty ? nil : result
    }

    /// Parse attribute names, not arbitrary substrings (data-href and quoted
    /// text in another attribute do not designate a destination).
    private static func attributeHref(_ tag: String) -> String? {
        let attributes = tag.dropFirst(2).dropLast()
        var cursor = attributes.startIndex
        var href: String?
        for match in attributes.matches(of: #/\s+([^\s"'<>=\/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+)))?/#) {
            guard match.range.lowerBound == cursor else { return nil }
            cursor = match.range.upperBound
            if match.output.1.lowercased() == "href" {
                guard href == nil, let raw = match.output.2 ?? match.output.3 ?? match.output.4 else { return nil }
                href = String(raw)
            }
        }
        return attributes[cursor...].allSatisfy(\.isWhitespace) ? href : nil
    }
}

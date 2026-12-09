import Foundation

/// Normalizes CommonMark emphasis delimiters around CJK text and punctuation so
/// patterns like `由此诞生的**"屋顶上的韩国人" (Roof Koreans)**现象` and `**「城堡法」**是重要的`
/// satisfy CommonMark left/right-flanking delimiter rules without leaving raw `**` or `*`.
public enum FolioMarkdownNormalizer {
    private static let zeroWidthSpace = "\u{200B}"

    /// Strips any leaked internal locator IDs (e.g. `[[blk_v1_00025_b494f877]]`,
    /// `[blk_v1_00025_b494f877]`, `(blk_v1_...)`, or bare `blk_v1_...` / `seg_v1_...`)
    /// so internal grounding tokens never appear in user-visible Markdown.
    public static func stripLeakedLocatorIDs(_ text: String) -> String {
        guard text.contains("[[") || text.contains("blk_v") || text.contains("seg_v") || text.contains("BLK_V") || text.contains("SEG_V") else {
            return text
        }
        var cleaned = text
        let doubleBracket = /[ \t]*\[\[[A-Za-z0-9_:,;\s-]+\]\]/
        cleaned = cleaned.replacing(doubleBracket, with: "")
        let wrappedLocator = /[ \t]*(?:\[|\(|`)\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+(?:\s*[,;、]\s*(?:blk|seg)_v\d+_[A-Za-z0-9_]+)*\s*(?:\]|\)|`)/.ignoresCase()
        cleaned = cleaned.replacing(wrappedLocator, with: "")
        let bareLocator = /[ \t]*\b(?:blk|seg)_v\d+_[A-Za-z0-9_]+\b/.ignoresCase()
        cleaned = cleaned.replacing(bareLocator, with: "")
        return cleaned
    }

    /// Inserts invisible zero-width spaces (`\u{200B}`) inside emphasis delimiters
    /// when inner content begins or ends with punctuation (quotes, brackets, CJK punctuation)
    /// that would otherwise fail CommonMark left/right-flanking rules next to CJK characters.
    public static func normalizeCJKMarkdownEmphasis(_ text: String) -> String {
        let scrubbed = stripLeakedLocatorIDs(text)
        guard scrubbed.contains("*") else { return scrubbed }

        let lines = scrubbed.components(separatedBy: "\n")
        var inFencedCodeBlock = false
        var output: [String] = []
        output.reserveCapacity(lines.count)

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFencedCodeBlock.toggle()
                output.append(line)
                continue
            }
            if inFencedCodeBlock || !line.contains("*") {
                output.append(line)
                continue
            }
            output.append(normalizeLineOutsideInlineCode(line))
        }

        return output.joined(separator: "\n")
    }

    private static func normalizeLineOutsideInlineCode(_ line: String) -> String {
        guard line.contains("`") else {
            return normalizeSegment(line)
        }
        let inlineCodeRegex = /`+[^`]*`+/
        var result = ""
        var cursor = line.startIndex

        for match in line.matches(of: inlineCodeRegex) {
            if match.range.lowerBound > cursor {
                result.append(normalizeSegment(String(line[cursor..<match.range.lowerBound])))
            }
            result.append(String(line[match.range]))
            cursor = match.range.upperBound
        }
        if cursor < line.endIndex {
            result.append(normalizeSegment(String(line[cursor...])))
        }
        return result
    }

    private static func normalizeSegment(_ segment: String) -> String {
        let strongRegex = /\*\*((?:(?!\*\*).)+?)\*\*/
        let afterStrong = segment.replacing(strongRegex) { match in
            wrapIfNeeded(inner: String(match.output.1), delimiter: "**", original: String(match.output.0))
        }

        let italicRegex = /(^|[^*])\*([^*\n]+?)\*(?!\*)/
        return afterStrong.replacing(italicRegex) { match in
            let leading = String(match.output.1)
            let inner = String(match.output.2)
            let wrapped = wrapIfNeeded(inner: inner, delimiter: "*", original: "*\(inner)*")
            return "\(leading)\(wrapped)"
        }
    }

    private static func wrapIfNeeded(inner: String, delimiter: String, original: String) -> String {
        guard let firstScalar = inner.unicodeScalars.first,
              let lastScalar = inner.unicodeScalars.last,
              !CharacterSet.whitespacesAndNewlines.contains(firstScalar),
              !CharacterSet.whitespacesAndNewlines.contains(lastScalar) else {
            return original
        }
        let prefix = isFlankingBlockerPunctuation(firstScalar) ? zeroWidthSpace : ""
        let suffix = isFlankingBlockerPunctuation(lastScalar) ? zeroWidthSpace : ""
        if prefix.isEmpty && suffix.isEmpty {
            return original
        }
        return "\(delimiter)\(prefix)\(inner)\(suffix)\(delimiter)"
    }

    private static func isFlankingBlockerPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.punctuationCharacters.contains(scalar)
            || CharacterSet.symbols.contains(scalar)
    }
}

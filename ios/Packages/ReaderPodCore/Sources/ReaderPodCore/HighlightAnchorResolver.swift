import Foundation

/// Identifies which text track inside a content block a highlight or find match belongs to.
public enum HighlightTrack: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case original
    case translation
}

/// Visual presentation style for a reader annotation, cleanly separating plain highlights
/// from explicit underlines so plain highlights never emit redundant underlines.
public enum HighlightPresentationStyle: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case highlight
    case underline
}

/// Platform-independent UTF-16 range (`location`, `length`) aligned with `NSRange` / TextKit 2
/// and `#34` `MarkdownSidecar.offsetEncoding == "utf16"`.
public struct UTF16TextRange: Codable, Equatable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    public var upperBound: Int { location + length }
    public var isEmpty: Bool { length <= 0 }

    public init(location: Int, length: Int) {
        // A missing position (including NSNotFound) must never become a
        // selection at offset zero or produce an unrepresentable upper bound.
        guard location >= 0, length >= 0, location <= Int.max - length else {
            self.location = 0
            self.length = 0
            return
        }
        self.location = location
        self.length = length
    }

    public init(nsRange: NSRange) {
        self.init(location: nsRange.length > 0 ? nsRange.location : 0, length: nsRange.length)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            location: values.decode(Int.self, forKey: .location),
            length: values.decode(Int.self, forKey: .length)
        )
    }

    /// Old annotations can carry just one endpoint or an unusable position.
    /// Retain their text and context for the normal quote recovery path.
    public static func selection(start: Int?, length: Int?) -> Self? {
        guard let start, let length else { return nil }
        let range = Self(location: start, length: length)
        return range.isEmpty ? nil : range
    }

    public var nsRange: NSRange {
        NSRange(location: location, length: length)
    }

    public func contains(utf16Offset: Int) -> Bool {
        length > 0 && utf16Offset >= location && utf16Offset < upperBound
    }
}

/// Canonical, versioned UTF-16 highlight anchor built on `#34` block locators (`blk_v1_*`).
///
/// Legacy annotations created before Issue `#47` have `utf16Start == nil`, `utf16Length == nil`,
/// `prefixContext == nil`, and `suffixContext == nil`; they are recovered strictly when the
/// quote matches uniquely in the target track, and otherwise marked `.unresolved`.
public struct HighlightAnchor: Codable, Equatable, Hashable, Sendable {
    public static let maxContextUTF16Units = 32

    public let locatorID: String
    public let utf16Start: Int?
    public let utf16Length: Int?
    public let quotedText: String
    public let prefixContext: String?
    public let suffixContext: String?
    public let track: HighlightTrack
    public let viewLanguage: String
    public let contentVersion: Int

    public init(
        locatorID: String,
        utf16Start: Int? = nil,
        utf16Length: Int? = nil,
        quotedText: String,
        prefixContext: String? = nil,
        suffixContext: String? = nil,
        track: HighlightTrack = .original,
        viewLanguage: String = "en",
        contentVersion: Int = 1
    ) {
        self.locatorID = locatorID
        let selection = UTF16TextRange.selection(start: utf16Start, length: utf16Length)
        self.utf16Start = selection?.location
        self.utf16Length = selection?.length
        self.quotedText = quotedText
        self.prefixContext = prefixContext?.isEmpty == true ? nil : prefixContext
        self.suffixContext = suffixContext?.isEmpty == true ? nil : suffixContext
        self.track = track
        self.viewLanguage = viewLanguage
        self.contentVersion = max(1, contentVersion)
    }

    public var explicitRange: UTF16TextRange? {
        UTF16TextRange.selection(start: utf16Start, length: utf16Length)
    }

    public var isLegacyUnanchored: Bool {
        explicitRange == nil && prefixContext == nil && suffixContext == nil
    }
}

public enum HighlightResolutionStatus: String, Codable, Equatable, Hashable, Sendable {
    /// Exact UTF-16 offset & length validated directly against the target track text.
    case exactOffset = "exact_offset"
    /// Re-anchored deterministically via prefix/suffix context (or unique match after edit/version bump).
    case contextDisambiguated = "context_disambiguated"
    /// Legacy pre-#47 highlight (no offsets/context) matched a single unambiguous occurrence.
    case legacyUniqueMatch = "legacy_unique_match"
    /// Could not deterministically anchor — NEVER expands to full paragraph or guesses first match.
    case unresolved
}

public enum HighlightUnresolvedReason: Equatable, Hashable, Sendable {
    case missingBlock
    case trackMismatch
    case emptyTargetText
    case emptyQuote
    case quoteNotFound
    case ambiguousQuote(matchCount: Int)
    case contextMismatch
}

public struct HighlightResolution: Equatable, Hashable, Sendable {
    public let resolvedLocatorID: String
    public let utf16Range: UTF16TextRange?
    public let status: HighlightResolutionStatus
    public let failureReason: HighlightUnresolvedReason?

    public var isResolved: Bool {
        status != .unresolved && utf16Range != nil
    }

    public init(
        resolvedLocatorID: String,
        utf16Range: UTF16TextRange?,
        status: HighlightResolutionStatus,
        failureReason: HighlightUnresolvedReason? = nil
    ) {
        self.resolvedLocatorID = resolvedLocatorID
        self.utf16Range = utf16Range
        self.status = status
        self.failureReason = failureReason
    }
}

/// Deterministic UTF-16 highlight anchor builder and resolver for TextKit 2 & Markdown-first content.
public enum HighlightAnchorResolver {
    /// Resolves historical or aliased locator IDs via PR #40's canonical `LocatorBuilder.resolveLocator`.
    public static func resolveLocatorAlias(_ locatorID: String, aliases: [String: String]?) -> String {
        LocatorBuilder.resolveLocator(locatorID, aliases: aliases)
    }

    /// Convenience overload resolving `anchor` using `#34` `MarkdownSidecar.locatorAliases`.
    public static func resolve(
        anchor: HighlightAnchor,
        in targetText: String,
        targetLocatorID: String,
        targetTrack: HighlightTrack,
        targetLanguage: String? = nil,
        sidecar: MarkdownSidecar?
    ) -> HighlightResolution {
        resolve(
            anchor: anchor,
            in: targetText,
            targetLocatorID: targetLocatorID,
            targetTrack: targetTrack,
            targetLanguage: targetLanguage,
            locatorAliases: sidecar?.locatorAliases
        )
    }

    /// Constructs a canonical `HighlightAnchor` from a user selection range inside `text`,
    /// trimming leading/trailing whitespace while preserving exact UTF-16 offsets and capturing
    /// up to 32 UTF-16 units of surrounding prefix/suffix context without splitting surrogate pairs.
    public static func makeAnchor(
        locatorID: String,
        in text: String,
        selectedUTF16Range: UTF16TextRange,
        track: HighlightTrack,
        viewLanguage: String,
        contentVersion: Int
    ) -> HighlightAnchor? {
        guard let swiftRange = swiftRange(for: selectedUTF16Range, in: text) else {
            return nil
        }
        guard let trimmedBounds = trimmedBounds(of: swiftRange, in: text) else {
            return nil
        }

        let startUTF16 = text.utf16.distance(from: text.utf16.startIndex, to: trimmedBounds.lowerBound)
        let lengthUTF16 = text.utf16.distance(from: trimmedBounds.lowerBound, to: trimmedBounds.upperBound)
        guard lengthUTF16 > 0 else { return nil }

        let quote = String(text.unicodeScalars[trimmedBounds])
        let prefix = extractPrefixContext(before: trimmedBounds.lowerBound, in: text)
        let suffix = extractSuffixContext(after: trimmedBounds.upperBound, in: text)

        return HighlightAnchor(
            locatorID: locatorID,
            utf16Start: startUTF16,
            utf16Length: lengthUTF16,
            quotedText: quote,
            prefixContext: prefix,
            suffixContext: suffix,
            track: track,
            viewLanguage: viewLanguage,
            contentVersion: contentVersion
        )
    }

    /// Resolves `anchor` against a single paragraph's text on `targetTrack`.
    ///
    /// Guarantees:
    /// - Never expands a failed match to the entire paragraph.
    /// - Never blindly binds an ambiguous repeated quote to the first occurrence.
    /// - Never cross-binds `.original` and `.translation` tracks.
    public static func resolve(
        anchor: HighlightAnchor,
        in targetText: String,
        targetLocatorID: String,
        targetTrack: HighlightTrack,
        targetLanguage: String? = nil,
        locatorAliases: [String: String]? = nil
    ) -> HighlightResolution {
        let canonicalLocatorID = resolveLocatorAlias(anchor.locatorID, aliases: locatorAliases)
        guard canonicalLocatorID == targetLocatorID else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .missingBlock
            )
        }

        guard anchor.track == targetTrack else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .trackMismatch
            )
        }

        if targetTrack == .translation,
           let targetLanguage,
           !targetLanguage.isEmpty,
           !anchor.viewLanguage.isEmpty,
           !languagesCompatible(anchor.viewLanguage, targetLanguage) {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .trackMismatch
            )
        }

        guard !targetText.isEmpty else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .emptyTargetText
            )
        }

        let trimmedQuote = anchor.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuote.isEmpty else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .emptyQuote
            )
        }

        // Step 1: Exact UTF-16 offset validation (surrogate-pair safe).
        let savedRange = anchor.explicitRange
        if let explicit = savedRange,
           let exactSwiftRange = swiftRange(for: explicit, in: targetText) {
            let candidate = String(targetText.unicodeScalars[exactSwiftRange])
            if quotesMatch(candidate, anchor.quotedText) || quotesMatch(candidate, trimmedQuote) {
                return HighlightResolution(
                    resolvedLocatorID: canonicalLocatorID,
                    utf16Range: explicit,
                    status: .exactOffset
                )
            }
        }

        // Step 2: Enumerate all non-overlapping candidate occurrences (exact first, then case-insensitive).
        let exactCandidates = allOccurrenceRanges(of: anchor.quotedText, in: targetText, caseInsensitive: false)
        let candidates: [UTF16TextRange]
        if !exactCandidates.isEmpty {
            candidates = exactCandidates
        } else if trimmedQuote != anchor.quotedText {
            let trimmedExact = allOccurrenceRanges(of: trimmedQuote, in: targetText, caseInsensitive: false)
            candidates = trimmedExact.isEmpty
                ? allOccurrenceRanges(of: trimmedQuote, in: targetText, caseInsensitive: true)
                : trimmedExact
        } else {
            candidates = allOccurrenceRanges(of: trimmedQuote, in: targetText, caseInsensitive: true)
        }

        guard !candidates.isEmpty else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .quoteNotFound
            )
        }

        // Step 3: Single unique occurrence.
        if candidates.count == 1, let only = candidates.first {
            if anchor.isLegacyUnanchored {
                return HighlightResolution(
                    resolvedLocatorID: canonicalLocatorID,
                    utf16Range: only,
                    status: .legacyUniqueMatch
                )
            }
            if hasContradictingContext(anchor: anchor, candidate: only, in: targetText) {
                return HighlightResolution(
                    resolvedLocatorID: canonicalLocatorID,
                    utf16Range: nil,
                    status: .unresolved,
                    failureReason: .contextMismatch
                )
            }
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: only,
                status: .contextDisambiguated
            )
        }

        // Step 4: Multiple occurrences (N >= 2) — strictly require context disambiguation.
        let hasContext = (anchor.prefixContext?.isEmpty == false) || (anchor.suffixContext?.isEmpty == false)
        guard hasContext else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .ambiguousQuote(matchCount: candidates.count)
            )
        }

        struct ScoredCandidate {
            let range: UTF16TextRange
            let contextScore: Int
            let offsetDistance: Int
        }

        let scored: [ScoredCandidate] = candidates.map { range in
            let score = contextMatchScore(anchor: anchor, candidate: range, in: targetText)
            let distance = savedRange.map { abs(range.location - $0.location) } ?? Int.max
            return ScoredCandidate(range: range, contextScore: score, offsetDistance: distance)
        }

        let maxScore = scored.map(\.contextScore).max() ?? 0
        guard maxScore > 0 else {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: nil,
                status: .unresolved,
                failureReason: .ambiguousQuote(matchCount: candidates.count)
            )
        }

        let topCandidates = scored.filter { $0.contextScore == maxScore }
        if topCandidates.count == 1, let winner = topCandidates.first {
            return HighlightResolution(
                resolvedLocatorID: canonicalLocatorID,
                utf16Range: winner.range,
                status: .contextDisambiguated
            )
        }

        // Tie-break identical positive context scores ONLY when explicit utf16Start yields a unique closest hit.
        if savedRange != nil {
            let minDistance = topCandidates.map(\.offsetDistance).min() ?? Int.max
            let closest = topCandidates.filter { $0.offsetDistance == minDistance }
            if closest.count == 1, let winner = closest.first {
                return HighlightResolution(
                    resolvedLocatorID: canonicalLocatorID,
                    utf16Range: winner.range,
                    status: .contextDisambiguated
                )
            }
        }

        return HighlightResolution(
            resolvedLocatorID: canonicalLocatorID,
            utf16Range: nil,
            status: .unresolved,
            failureReason: .ambiguousQuote(matchCount: candidates.count)
        )
    }

    /// Resolves a batch of anchors against the same paragraph track in input order.
    public static func resolveBatch(
        anchors: [HighlightAnchor],
        in targetText: String,
        targetLocatorID: String,
        targetTrack: HighlightTrack,
        targetLanguage: String? = nil,
        locatorAliases: [String: String]? = nil
    ) -> [HighlightResolution] {
        anchors.map { anchor in
            resolve(
                anchor: anchor,
                in: targetText,
                targetLocatorID: targetLocatorID,
                targetTrack: targetTrack,
                targetLanguage: targetLanguage,
                locatorAliases: locatorAliases
            )
        }
    }

    /// Infers the intended `HighlightTrack` for legacy annotations that predate explicit `track` storage.
    public static func inferredLegacyTrack(
        viewLanguage: String,
        articleDetectedLanguage: String
    ) -> HighlightTrack {
        let viewBase = normalizedLanguagePrefix(viewLanguage)
        let articleBase = normalizedLanguagePrefix(articleDetectedLanguage)
        guard !viewBase.isEmpty, !articleBase.isEmpty else {
            return .original
        }
        return viewBase == articleBase ? .original : .translation
    }

    /// Converts a UTF-16 range to a safe `Range<String.Index>`, returning `nil` if out of bounds
    /// or if either endpoint splits a UTF-16 surrogate pair.
    public static func swiftRange(for utf16Range: UTF16TextRange, in text: String) -> Range<String.Index>? {
        let total = text.utf16.count
        guard utf16Range.length > 0,
              utf16Range.location >= 0,
              utf16Range.upperBound <= total else {
            return nil
        }
        let startUTF16 = text.utf16.index(text.utf16.startIndex, offsetBy: utf16Range.location)
        let endUTF16 = text.utf16.index(startUTF16, offsetBy: utf16Range.length)
        guard let startScalar = startUTF16.samePosition(in: text.unicodeScalars),
              let endScalar = endUTF16.samePosition(in: text.unicodeScalars),
              startScalar < endScalar else {
            return nil
        }
        return startScalar..<endScalar
    }

    // MARK: - Private Helpers

    private static func trimmedBounds(
        of range: Range<String.Index>,
        in fullText: String
    ) -> Range<String.Index>? {
        var lower = range.lowerBound
        var upper = range.upperBound
        let scalars = fullText.unicodeScalars
        while lower < upper, CharacterSet.whitespacesAndNewlines.contains(scalars[lower]) {
            lower = scalars.index(after: lower)
        }
        while upper > lower {
            let prev = scalars.index(before: upper)
            if CharacterSet.whitespacesAndNewlines.contains(scalars[prev]) {
                upper = prev
            } else {
                break
            }
        }
        return lower < upper ? lower..<upper : nil
    }

    private static func extractPrefixContext(
        before index: String.Index,
        in text: String
    ) -> String? {
        let available = text.utf16.distance(from: text.utf16.startIndex, to: index)
        guard available > 0 else { return nil }
        let want = min(available, HighlightAnchor.maxContextUTF16Units)
        var startUTF16 = text.utf16.index(index, offsetBy: -want)
        while startUTF16 < index && startUTF16.samePosition(in: text.unicodeScalars) == nil {
            startUTF16 = text.utf16.index(after: startUTF16)
        }
        guard let startScalar = startUTF16.samePosition(in: text.unicodeScalars),
              let endScalar = index.samePosition(in: text.unicodeScalars),
              startScalar < endScalar else {
            return nil
        }
        return String(text.unicodeScalars[startScalar..<endScalar])
    }

    private static func extractSuffixContext(
        after index: String.Index,
        in text: String
    ) -> String? {
        let available = text.utf16.distance(from: index, to: text.utf16.endIndex)
        guard available > 0 else { return nil }
        let want = min(available, HighlightAnchor.maxContextUTF16Units)
        var endUTF16 = text.utf16.index(index, offsetBy: want)
        while endUTF16 > index && endUTF16.samePosition(in: text.unicodeScalars) == nil {
            endUTF16 = text.utf16.index(before: endUTF16)
        }
        guard let startScalar = index.samePosition(in: text.unicodeScalars),
              let endScalar = endUTF16.samePosition(in: text.unicodeScalars),
              startScalar < endScalar else {
            return nil
        }
        return String(text.unicodeScalars[startScalar..<endScalar])
    }

    private static func quotesMatch(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        return normalizedWhitespace(lhs).caseInsensitiveCompare(normalizedWhitespace(rhs)) == .orderedSame
    }

    private static func normalizedWhitespace(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func allOccurrenceRanges(
        of needle: String,
        in haystack: String,
        caseInsensitive: Bool
    ) -> [UTF16TextRange] {
        guard !needle.isEmpty, !haystack.isEmpty else { return [] }
        let options: String.CompareOptions = caseInsensitive ? [.caseInsensitive] : []
        var results: [UTF16TextRange] = []
        var cursor = haystack.startIndex
        while cursor < haystack.endIndex,
              let found = haystack.range(of: needle, options: options, range: cursor..<haystack.endIndex) {
            let loc = haystack.utf16.distance(from: haystack.utf16.startIndex, to: found.lowerBound)
            let len = haystack.utf16.distance(from: found.lowerBound, to: found.upperBound)
            if len > 0 {
                results.append(UTF16TextRange(location: loc, length: len))
            }
            cursor = found.upperBound > cursor ? found.upperBound : haystack.index(after: cursor)
        }
        return results
    }

    private static func contextMatchScore(
        anchor: HighlightAnchor,
        candidate: UTF16TextRange,
        in text: String
    ) -> Int {
        guard let swiftRange = swiftRange(for: candidate, in: text) else { return 0 }
        var score = 0

        if let expectedPrefix = anchor.prefixContext, !expectedPrefix.isEmpty {
            let actualPrefix = extractPrefixContext(before: swiftRange.lowerBound, in: text) ?? ""
            score += commonSuffixUTF16Length(expectedPrefix, actualPrefix)
        }

        if let expectedSuffix = anchor.suffixContext, !expectedSuffix.isEmpty {
            let actualSuffix = extractSuffixContext(after: swiftRange.upperBound, in: text) ?? ""
            score += commonPrefixUTF16Length(expectedSuffix, actualSuffix)
        }

        return score
    }

    private static func hasContradictingContext(
        anchor: HighlightAnchor,
        candidate: UTF16TextRange,
        in text: String
    ) -> Bool {
        let expectedPrefixCount = anchor.prefixContext?.utf16.count ?? 0
        let expectedSuffixCount = anchor.suffixContext?.utf16.count ?? 0
        guard expectedPrefixCount >= 6 && expectedSuffixCount >= 6 else { return false }
        return contextMatchScore(anchor: anchor, candidate: candidate, in: text) == 0
    }

    private static func commonSuffixUTF16Length(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.lowercased().utf16)
        let b = Array(rhs.lowercased().utf16)
        var i = a.count - 1
        var j = b.count - 1
        var matched = 0
        while i >= 0 && j >= 0 && a[i] == b[j] {
            matched += 1
            i -= 1
            j -= 1
        }
        return matched
    }

    private static func commonPrefixUTF16Length(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.lowercased().utf16)
        let b = Array(rhs.lowercased().utf16)
        let limit = min(a.count, b.count)
        var matched = 0
        while matched < limit && a[matched] == b[matched] {
            matched += 1
        }
        return matched
    }

    private static func normalizedLanguagePrefix(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("zh") { return "zh" }
        return cleaned.split(separator: "-").first.map(String.init) ?? cleaned
    }

    private static func languagesCompatible(_ lhs: String, _ rhs: String) -> Bool {
        normalizedLanguagePrefix(lhs) == normalizedLanguagePrefix(rhs)
    }
}

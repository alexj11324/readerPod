import Foundation

// MARK: - Deterministic Zero-LLM Entity Extraction (Zone C On-Device)

/// A named concept, technical term, wiki-link, or CJK quoted concept extracted
/// deterministically without any network or LLM call.
public struct ExtractedEntity: Equatable, Hashable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        /// Explicit user-authored wiki-link such as `[[Liquid Glass]]` or `[[卡片盒笔记法]]`.
        case wikiLink
        /// Multi-word capitalized proper noun or CamelCase/MixedCase technical term in English
        /// (e.g., `Cloudflare Workers`, `PostgreSQL`, `SwiftUI`, `Liquid Glass`, `RevenueCat`, `Apple Silicon`).
        case properNounOrTerm
        /// Single mid-sentence proper noun or distinctive technical acronym (e.g., `Raft`, `Paxos`, `GRDB`).
        case singleTerm
        /// Quoted CJK concept (`《...》`, `〈...〉`, `「...」`, `『...』`, `“...”`, 2–16 CJK chars).
        case quotedCJK
    }

    /// Lowercased, whitespace-collapsed canonical matching key.
    public let canonical: String
    /// Human-readable display casing preserved from source text.
    public let display: String
    public let kind: Kind

    /// High-specificity entities (`[[wiki-links]]`, multi-word proper nouns, CamelCase technical terms,
    /// and quoted CJK concepts) are precise enough to surface a cross-article connection on their own.
    public var isHighSpecificity: Bool {
        switch kind {
        case .wikiLink, .properNounOrTerm, .quotedCJK:
            return true
        case .singleTerm:
            return false
        }
    }

    public init(canonical: String, display: String, kind: Kind) {
        self.canonical = canonical
        self.display = display
        self.kind = kind
    }
}

/// Fast, deterministic, zero-LLM entity extractor designed for local-first Zone C Notebook recall.
///
/// Guarantees:
/// - Pure linear O(n) scanning with zero regular expressions and zero backtracking risk.
/// - Extracts explicit `[[wiki-links]]`, English proper nouns & technical terms (filtering
///   sentence-initial stopwords to eliminate noise), and CJK quoted concepts (`《》`/`〈〉`/`「」`/`『』`/`“”`).
/// - Supports optional FNV-1a 64-bit hash prefiltering for zero-allocation hot-path recall across 1,000+ highlights.
public enum DeterministicEntityExtractor: Sendable {

    /// Extracts deduplicated entities from `text`, preserving strongest kind and first clean display casing.
    public static func extract(
        from text: String,
        includeWikiLinks: Bool = true,
        isTitleContext: Bool = false
    ) -> [ExtractedEntity] {
        guard !text.isEmpty else { return [] }

        var results: [ExtractedEntity] = []
        var indexByCanonical: [String: Int] = [:]

        func record(_ entity: ExtractedEntity) {
            if let existingIdx = indexByCanonical[entity.canonical] {
                if kindPriority(entity.kind) > kindPriority(results[existingIdx].kind) {
                    results[existingIdx] = entity
                }
            } else {
                indexByCanonical[entity.canonical] = results.count
                results.append(entity)
            }
        }

        if includeWikiLinks {
            for entity in extractWikiLinks(from: text) {
                record(entity)
            }
        }

        for entity in extractQuotedCJKConcepts(from: text) {
            record(entity)
        }

        forEachEnglishEntity(in: text, isTitleContext: isTitleContext, filterHashes: nil) { entity in
            record(entity)
        }

        return results
    }

    /// Extracts explicit user wiki-links `[[Concept Name]]` (also supporting `[[Concept Name|Alias]]`).
    public static func extractWikiLinks(from text: String) -> [ExtractedEntity] {
        guard !text.isEmpty, text.utf8.contains(0x5B) else { return [] }

        let scalars = Array(text.unicodeScalars)
        let count = scalars.count
        var results: [ExtractedEntity] = []
        var seen: Set<String> = []
        var idx = 0

        while idx + 3 < count {
            if scalars[idx].value == 0x5B && scalars[idx + 1].value == 0x5B {
                let contentStart = idx + 2
                let maxEnd = min(count - 1, contentStart + 80)
                var closeStart: Int?
                var scan = contentStart
                while scan < maxEnd {
                    let v = scalars[scan].value
                    if v == 0x0A || v == 0x0D || v == 0x5B {
                        break
                    }
                    if v == 0x5D && scan + 1 < count && scalars[scan + 1].value == 0x5D {
                        closeStart = scan
                        break
                    }
                    scan += 1
                }

                if let closeStart {
                    var targetEnd = closeStart
                    for pipeIdx in contentStart..<closeStart where scalars[pipeIdx].value == 0x7C {
                        targetEnd = pipeIdx
                        break
                    }
                    if targetEnd > contentStart {
                        let raw = String(String.UnicodeScalarView(scalars[contentStart..<targetEnd]))
                        if let cleaned = cleanWikiLinkDisplay(raw) {
                            let canonical = canonicalKey(for: cleaned)
                            if isValidWikiLinkCanonical(canonical), seen.insert(canonical).inserted {
                                results.append(
                                    ExtractedEntity(canonical: canonical, display: cleaned, kind: .wikiLink)
                                )
                            }
                        }
                    }
                    idx = closeStart + 2
                    continue
                }
            }
            idx += 1
        }

        return results
    }

    /// Extracts CJK quoted concepts inside `《...》`, `〈...〉`, `「...」`, `『...』`, and `“...”`
    /// containing between 2 and 16 CJK characters (Han / Hiragana / Katakana / Hangul).
    public static func extractQuotedCJKConcepts(from text: String) -> [ExtractedEntity] {
        guard !text.isEmpty else { return [] }
        // Fast ASCII exit: none of the CJK quote delimiters are ASCII bytes.
        var hasNonASCII = false
        for byte in text.utf8 where byte >= 0x80 {
            hasNonASCII = true
            break
        }
        guard hasNonASCII else { return [] }

        let scalars = Array(text.unicodeScalars)
        let count = scalars.count
        var results: [ExtractedEntity] = []
        var seen: Set<String> = []
        var idx = 0

        while idx + 2 < count {
            let openVal = scalars[idx].value
            guard let closeVal = matchingCJKCloseQuote(for: openVal) else {
                idx += 1
                continue
            }

            let isCurlyDoubleQuote = (openVal == 0x201C)
            let contentStart = idx + 1
            let maxScan = min(count, contentStart + 34)
            var closeIdx: Int?
            var aborted = false

            var scan = contentStart
            while scan < maxScan {
                let v = scalars[scan].value
                if v == closeVal {
                    closeIdx = scan
                    break
                }
                if v == openVal
                    || v == 0x0A
                    || v == 0x0D
                    || isSentenceEndingScalar(v)
                    || (isCurlyDoubleQuote && isClauseBreakScalar(v)) {
                    aborted = true
                    break
                }
                scan += 1
            }

            if !aborted, let closeIdx, closeIdx > contentStart {
                let slice = scalars[contentStart..<closeIdx]
                var cjkCount = 0
                var totalNonSpace = 0
                for scalar in slice {
                    if isCJKScalar(scalar) {
                        cjkCount += 1
                    }
                    if !scalar.properties.isWhitespace {
                        totalNonSpace += 1
                    }
                }
                let maxTotal = isCurlyDoubleQuote ? 18 : 24
                if (2...16).contains(cjkCount) && totalNonSpace <= maxTotal {
                    let raw = String(String.UnicodeScalarView(slice))
                    let display = collapseWhitespace(raw)
                    let canonical = display.lowercased()
                    if !canonical.isEmpty,
                       !cjkConceptStopTerms.contains(canonical),
                       seen.insert(canonical).inserted {
                        results.append(
                            ExtractedEntity(canonical: canonical, display: display, kind: .quotedCJK)
                        )
                    }
                }
                idx = closeIdx + 1
                continue
            }

            idx += 1
        }

        return results
    }

    /// Extracts English multi-word capitalized proper nouns, CamelCase/MixedCase technical terms,
    /// mid-sentence proper nouns, and distinctive acronyms while rejecting sentence-initial stopwords.
    public static func extractEnglishEntities(
        from text: String,
        isTitleContext: Bool = false
    ) -> [ExtractedEntity] {
        guard !text.isEmpty else { return [] }
        var results: [ExtractedEntity] = []
        var indexByCanonical: [String: Int] = [:]

        forEachEnglishEntity(in: text, isTitleContext: isTitleContext, filterHashes: nil) { entity in
            if let existingIdx = indexByCanonical[entity.canonical] {
                if kindPriority(entity.kind) > kindPriority(results[existingIdx].kind) {
                    results[existingIdx] = entity
                }
            } else {
                indexByCanonical[entity.canonical] = results.count
                results.append(entity)
            }
        }
        return results
    }

    /// Normalizes a raw concept string into its canonical lowercased, whitespace-collapsed lookup key.
    public static func canonicalKey(for raw: String) -> String {
        collapseWhitespace(raw).lowercased()
    }

    /// FNV-1a 64-bit hash of a canonical entity key (used for zero-allocation hot-path prefiltering).
    static func canonicalHash(for canonical: String) -> UInt64 {
        fnv1a64LowercasedUTF8(canonical.utf8)
    }

    /// Checks whether `canonical` concept occurs in `normalizedLowerText` with word-boundary safety
    /// for Latin scripts (preventing substring false positives like `"ai"` inside `"said"`).
    static func textContainsConcept(_ normalizedLowerText: String, concept canonical: String) -> Bool {
        guard !canonical.isEmpty, !normalizedLowerText.isEmpty else { return false }
        let hasCJK = canonical.unicodeScalars.contains(where: isCJKScalar)
        if hasCJK {
            return normalizedLowerText.contains(canonical)
        }
        var searchStart = normalizedLowerText.startIndex
        while let range = normalizedLowerText.range(of: canonical, range: searchStart..<normalizedLowerText.endIndex) {
            let leftOK: Bool
            if range.lowerBound > normalizedLowerText.startIndex {
                let prev = normalizedLowerText[normalizedLowerText.index(before: range.lowerBound)]
                leftOK = !(prev.isLetter || prev.isNumber)
            } else {
                leftOK = true
            }
            let rightOK: Bool
            if range.upperBound < normalizedLowerText.endIndex {
                let next = normalizedLowerText[range.upperBound]
                rightOK = !(next.isLetter || next.isNumber)
            } else {
                rightOK = true
            }
            if leftOK && rightOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private struct RawWord {
        let start: Int
        let end: Int
        let startsUpper: Bool
        let isCamelOrMixedCase: Bool
        let isAllUpperAcronym: Bool
        let isAllUppercaseLetters: Bool
        let isAllDigits: Bool
        let isConnector: Bool
        let wasSentenceStart: Bool

        var byteCount: Int { end - start }
    }

    /// Streaming zero-allocation-prefiltered English entity scanner used by both public `extract`
    /// and `NotebookRecallEngine`'s hot loop across 1,000+ highlights.
    static func forEachEnglishEntity(
        in text: String,
        isTitleContext: Bool = false,
        filterHashes: Set<UInt64>? = nil,
        yield: (ExtractedEntity) -> Void
    ) {
        let utf8 = Array(text.utf8)
        let count = utf8.count
        guard count > 0 else { return }

        var phraseRun: [RawWord] = []
        phraseRun.reserveCapacity(8)
        var isSentenceStart = true
        var idx = 0

        func lowercasedString(_ word: RawWord) -> String {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(word.byteCount)
            for p in word.start..<word.end {
                let b = utf8[p]
                bytes.append((b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b)
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        func displayString(_ word: RawWord) -> String {
            String(decoding: utf8[word.start..<word.end], as: UTF8.self)
        }

        func isStopword(_ word: RawWord) -> Bool {
            if word.isCamelOrMixedCase { return false }
            let len = word.byteCount
            guard len >= 1, len <= 16 else { return false }
            return englishEntityStopwords.contains(lowercasedString(word))
        }

        func emitSingle(_ word: RawWord, kind: ExtractedEntity.Kind) {
            if let filterHashes {
                let hash = fnv1a64LowercasedSlice(utf8, start: word.start, end: word.end)
                guard filterHashes.contains(hash) else { return }
            }
            let lower = lowercasedString(word)
            guard !englishEntityStopwords.contains(lower) else { return }
            if kind == .singleTerm {
                if word.isAllUpperAcronym {
                    guard !genericAcronymStopwords.contains(lower) else { return }
                } else {
                    guard !calendarAndGenericWords.contains(lower) else { return }
                }
            }
            yield(ExtractedEntity(canonical: lower, display: displayString(word), kind: kind))
        }

        func emitPhrase(_ slice: ArraySlice<RawWord>) {
            guard slice.count >= 2, slice.count <= 4 else { return }

            // Reject ALL-CAPS shouting phrases of 3+ words (e.g. "HOW TO READ BOOKS").
            if slice.count >= 3 && slice.allSatisfy(\.isAllUppercaseLetters) {
                return
            }

            if let filterHashes {
                let hash = fnv1a64LowercasedPhrase(utf8, words: slice)
                guard filterHashes.contains(hash) else { return }
            }

            var hasMeaningfulWord = false
            var canonicalParts: [String] = []
            var displayParts: [String] = []
            canonicalParts.reserveCapacity(slice.count)
            displayParts.reserveCapacity(slice.count)

            for word in slice {
                let lower = lowercasedString(word)
                canonicalParts.append(lower)
                displayParts.append(displayString(word))
                if word.isCamelOrMixedCase
                    || (!englishEntityStopwords.contains(lower) && !calendarAndGenericWords.contains(lower)) {
                    hasMeaningfulWord = true
                }
            }
            guard hasMeaningfulWord else { return }

            let canonical = canonicalParts.joined(separator: " ")
            let display = displayParts.joined(separator: " ")
            yield(ExtractedEntity(canonical: canonical, display: display, kind: .properNounOrTerm))
        }

        func flushPhraseRun() {
            guard !phraseRun.isEmpty else { return }
            defer { phraseRun.removeAll(keepingCapacity: true) }

            // Reject ALL-CAPS shouting headlines (e.g. "HOW TO READ BOOKS").
            if phraseRun.count >= 3 && phraseRun.allSatisfy(\.isAllUppercaseLetters) {
                return
            }

            // Trim trailing connector words (e.g. "Cloudflare of" -> "Cloudflare").
            var endIdx = phraseRun.count
            while endIdx > 0 && phraseRun[endIdx - 1].isConnector {
                endIdx -= 1
            }

            // Trim leading sentence-initial or generic stopwords/connectors
            // (e.g. "The Liquid Glass" -> "Liquid Glass", "However Cloudflare Workers" -> "Cloudflare Workers").
            var startIdx = 0
            while startIdx < endIdx {
                let first = phraseRun[startIdx]
                if first.isConnector || isStopword(first) {
                    startIdx += 1
                } else {
                    break
                }
            }

            guard startIdx < endIdx else { return }
            let trimmed = phraseRun[startIdx..<endIdx]

            // Always surface embedded CamelCase/MixedCase technical terms individually too
            // (e.g. "SwiftUI" inside "Building SwiftUI Views" or "PostgreSQL" inside "PostgreSQL Locks").
            if trimmed.count >= 2 {
                for word in trimmed where word.isCamelOrMixedCase {
                    emitSingle(word, kind: .properNounOrTerm)
                }
            }

            if trimmed.count == 1, let only = trimmed.first {
                if only.isCamelOrMixedCase {
                    emitSingle(only, kind: .properNounOrTerm)
                } else if only.isAllUpperAcronym {
                    emitSingle(only, kind: .singleTerm)
                } else if !only.wasSentenceStart && !isTitleContext && only.byteCount >= 4 {
                    emitSingle(only, kind: .singleTerm)
                }
            } else if trimmed.count >= 2 && trimmed.count <= 4 {
                emitPhrase(trimmed)
            } else if trimmed.count > 4 {
                // Long Title Case run (> 4 capitalized words): emit high-confidence CamelCase or acronyms only
                // rather than swallowing a whole headline as a single entity.
                for word in trimmed where word.isAllUpperAcronym {
                    emitSingle(word, kind: .singleTerm)
                }
            }
        }

        while idx < count {
            let b = utf8[idx]

            // Start of an ASCII word token
            if isASCIIAlphaNum(b) {
                let wordStart = idx
                idx += 1
                while idx < count {
                    let c = utf8[idx]
                    if isASCIIAlphaNum(c) {
                        idx += 1
                    } else if (c == 0x2D || c == 0x27) && idx + 1 < count && isASCIIAlphaNum(utf8[idx + 1]) {
                        // Internal hyphen (`Local-First`, `GPT-4`) or apostrophe (`Apple's`)
                        idx += 1
                    } else {
                        break
                    }
                }
                var wordEnd = idx

                // Strip trailing possessive `'s` or `'S`
                if wordEnd - wordStart >= 3
                    && utf8[wordEnd - 2] == 0x27
                    && (utf8[wordEnd - 1] == 0x73 || utf8[wordEnd - 1] == 0x53) {
                    wordEnd -= 2
                }

                // Analyze word shape in O(wordLen) with zero heap allocations
                let firstByte = utf8[wordStart]
                let startsUpper = firstByte >= 0x41 && firstByte <= 0x5A
                var letterCount = 0
                var upperCount = 0
                var lowerCount = 0
                var allDigits = true
                var hasLowerToUpperTransition = false
                var leadingUpperRun = 0
                var seenLowerAfterLeadingUpper = 0
                var sawNonLeadingUpperTransition = false
                var prevWasLower = false

                for p in wordStart..<wordEnd {
                    let ch = utf8[p]
                    if ch >= 0x41 && ch <= 0x5A {
                        letterCount += 1
                        upperCount += 1
                        allDigits = false
                        if prevWasLower {
                            hasLowerToUpperTransition = true
                        }
                        if !sawNonLeadingUpperTransition && seenLowerAfterLeadingUpper == 0 {
                            leadingUpperRun += 1
                        }
                        prevWasLower = false
                    } else if ch >= 0x61 && ch <= 0x7A {
                        letterCount += 1
                        lowerCount += 1
                        allDigits = false
                        if leadingUpperRun >= 2 && !sawNonLeadingUpperTransition {
                            seenLowerAfterLeadingUpper += 1
                        }
                        prevWasLower = true
                    } else if ch >= 0x30 && ch <= 0x39 {
                        prevWasLower = false
                        if leadingUpperRun >= 2 && seenLowerAfterLeadingUpper > 0 {
                            sawNonLeadingUpperTransition = true
                        }
                    } else {
                        // Hyphen or apostrophe resets adjacent lower->upper transition
                        allDigits = false
                        prevWasLower = false
                        sawNonLeadingUpperTransition = true
                    }
                }

                let wordLen = wordEnd - wordStart
                let isCamelOrMixed = wordLen >= 3
                    && lowerCount >= 1
                    && upperCount >= 1
                    && (hasLowerToUpperTransition || (leadingUpperRun >= 2 && seenLowerAfterLeadingUpper >= 2))
                let isAllUppercaseLetters = !allDigits && lowerCount == 0 && letterCount >= 1
                let isAllUpper = isAllUppercaseLetters
                    && letterCount >= 2
                    && wordLen >= 3
                    && wordLen <= 8
                let isConnector = !startsUpper && !isCamelOrMixed && isASCIIPhraseConnector(utf8, start: wordStart, end: wordEnd)

                let word = RawWord(
                    start: wordStart,
                    end: wordEnd,
                    startsUpper: startsUpper,
                    isCamelOrMixedCase: isCamelOrMixed,
                    isAllUpperAcronym: isAllUpper,
                    isAllUppercaseLetters: isAllUppercaseLetters,
                    isAllDigits: allDigits,
                    isConnector: isConnector,
                    wasSentenceStart: isSentenceStart
                )

                if !allDigits && (startsUpper || isCamelOrMixed) {
                    phraseRun.append(word)
                } else if isConnector && phraseRun.last?.isConnector == false {
                    phraseRun.append(word)
                } else {
                    flushPhraseRun()
                }

                isSentenceStart = false
                continue
            }

            // Separator / punctuation handling
            if b == 0x20 || b == 0x09 {
                // Ordinary horizontal space keeps an active phrase run alive.
                idx += 1
                continue
            }

            // Handle `&` connector inside proper nouns (e.g. "Weights & Biases")
            if b == 0x26 && phraseRun.last?.isConnector == false {
                let ampWord = RawWord(
                    start: idx,
                    end: idx + 1,
                    startsUpper: false,
                    isCamelOrMixedCase: false,
                    isAllUpperAcronym: false,
                    isAllUppercaseLetters: false,
                    isAllDigits: false,
                    isConnector: true,
                    wasSentenceStart: false
                )
                phraseRun.append(ampWord)
                idx += 1
                continue
            }

            // Any other byte breaks an active proper-noun phrase.
            flushPhraseRun()

            if b == 0x2E || b == 0x21 || b == 0x3F || b == 0x0A || b == 0x0D || b == 0x3A || b == 0x3B {
                // `.`, `!`, `?`, `\n`, `\r`, `:`, `;`
                isSentenceStart = true
                idx += 1
            } else if b >= 0x80 {
                // Properly step across 2-, 3-, or 4-byte UTF-8 sequences without splitting scalars.
                let seqLen: Int
                if b < 0xE0 {
                    seqLen = 2
                } else if b < 0xF0 {
                    seqLen = 3
                } else {
                    seqLen = 4
                }
                if seqLen == 3 && idx + 2 < count {
                    let b1 = utf8[idx + 1]
                    let b2 = utf8[idx + 2]
                    // CJK sentence-ending punctuation (`。`, `！`, `？`, `：`, `；`)
                    if (b == 0xE3 && b1 == 0x80 && b2 == 0x82)
                        || (b == 0xEF && b1 == 0xBC && (b2 == 0x81 || b2 == 0x9F || b2 == 0x9A || b2 == 0x9B)) {
                        isSentenceStart = true
                    } else {
                        isSentenceStart = false
                    }
                } else {
                    isSentenceStart = false
                }
                idx = min(count, idx + seqLen)
            } else {
                // Commas, quotes, parens, slashes, brackets
                idx += 1
            }
        }

        flushPhraseRun()
    }

    // MARK: - Helpers

    private static func kindPriority(_ kind: ExtractedEntity.Kind) -> Int {
        switch kind {
        case .wikiLink: return 4
        case .quotedCJK: return 3
        case .properNounOrTerm: return 2
        case .singleTerm: return 1
        }
    }

    private static func isASCIIAlphaNum(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
    }

    private static func isASCIIPhraseConnector(_ utf8: [UInt8], start: Int, end: Int) -> Bool {
        let len = end - start
        guard len == 2 || len == 3 else { return false }
        let b0 = utf8[start]
        let b1 = utf8[start + 1]
        if len == 2 {
            // Restrict to true intra-entity connectors (`of`, `de`) so prose conjunctions
            // like "SwiftUI and Liquid Glass" or "PostgreSQL on Cloudflare Workers" stay distinct.
            return (b0 == 0x6F && b1 == 0x66)
                || (b0 == 0x64 && b1 == 0x65)
        }
        let b2 = utf8[start + 2]
        // `van`, `von`
        return (b0 == 0x76 && b1 == 0x61 && b2 == 0x6E)
            || (b0 == 0x76 && b1 == 0x6F && b2 == 0x6E)
    }

    private static func matchingCJKCloseQuote(for openValue: UInt32) -> UInt32? {
        switch openValue {
        case 0x300A: return 0x300B // 《...》
        case 0x3008: return 0x3009 // 〈...〉
        case 0x300C: return 0x300D // 「...」
        case 0x300E: return 0x300F // 『...』
        case 0x201C: return 0x201D // “...”
        default: return nil
        }
    }

    private static func isSentenceEndingScalar(_ v: UInt32) -> Bool {
        v == 0x3002 || v == 0xFF01 || v == 0xFF1F || v == 0xFF1B || v == 0x21 || v == 0x3F || v == 0x3B
    }

    private static func isClauseBreakScalar(_ v: UInt32) -> Bool {
        v == 0xFF0C || v == 0x2C || v == 0xFF1A || v == 0x3A
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 0x4E00 && v <= 0x9FFF)       // CJK Unified Ideographs
            || (v >= 0x3400 && v <= 0x4DBF)       // CJK Extension A
            || (v >= 0xF900 && v <= 0xFAFF)       // CJK Compatibility Ideographs
            || (v >= 0x20000 && v <= 0x2A6DF)     // CJK Extension B
            || (v >= 0x3040 && v <= 0x309F)       // Hiragana
            || (v >= 0x30A0 && v <= 0x30FF)       // Katakana
            || (v >= 0x31F0 && v <= 0x31FF)       // Katakana Phonetic Extensions
            || (v >= 0xAC00 && v <= 0xD7AF)       // Hangul Syllables
            || v == 0x30FC                        // Katakana/Hiragana Prolonged Sound Mark
    }

    private static func cleanWikiLinkDisplay(_ raw: String) -> String? {
        let collapsed = collapseWhitespace(raw)
        guard !collapsed.isEmpty else { return nil }
        let trimmed = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()[]{}"))
        guard trimmed.count >= 2, trimmed.count <= 64 else { return nil }
        return trimmed
    }

    private static func isValidWikiLinkCanonical(_ canonical: String) -> Bool {
        guard canonical.count >= 2, canonical.count <= 64 else { return false }
        var hasLetterOrCJK = false
        var alnumOrCJKCount = 0
        for scalar in canonical.unicodeScalars {
            if isCJKScalar(scalar) || scalar.properties.isAlphabetic {
                hasLetterOrCJK = true
                alnumOrCJKCount += 1
            } else if scalar.value >= 0x30 && scalar.value <= 0x39 {
                alnumOrCJKCount += 1
            } else if scalar.value == 0x2B || scalar.value == 0x23 {
                // Allow C++, C#, F#
                alnumOrCJKCount += 1
            }
        }
        guard hasLetterOrCJK, alnumOrCJKCount >= 2 else { return false }
        return !englishEntityStopwords.contains(canonical) && !cjkConceptStopTerms.contains(canonical)
    }

    private static func collapseWhitespace(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(min(text.count, 128))
        var lastWasSpace = true
        for ch in text {
            if ch.isWhitespace || ch.isNewline {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.append(ch)
                lastWasSpace = false
            }
        }
        if result.last == " " {
            result.removeLast()
        }
        return result
    }

    // MARK: - Zero-Allocation FNV-1a 64-bit Hashing

    private static func fnv1a64LowercasedUTF8<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in bytes {
            let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
            hash ^= UInt64(lower)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private static func fnv1a64LowercasedSlice(_ utf8: [UInt8], start: Int, end: Int) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for idx in start..<end {
            let b = utf8[idx]
            let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
            hash ^= UInt64(lower)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    private static func fnv1a64LowercasedPhrase(
        _ utf8: [UInt8],
        words: ArraySlice<RawWord>
    ) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        var first = true
        for word in words {
            if !first {
                hash ^= 0x20
                hash = hash &* 1_099_511_628_211
            }
            first = false
            for idx in word.start..<word.end {
                let b = utf8[idx]
                let lower = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                hash ^= UInt64(lower)
                hash = hash &* 1_099_511_628_211
            }
        }
        return hash
    }

    // MARK: - Stopword & Noise Filter Tables

    /// Sentence-initial & common English stopwords rejected as proper-noun entities.
    private static let englishEntityStopwords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "when", "where", "while",
        "what", "which", "who", "whom", "whose", "why", "how", "however", "although",
        "though", "because", "after", "before", "during", "since", "until", "unless",
        "without", "within", "through", "between", "among", "against", "toward", "towards",
        "instead", "rather", "therefore", "furthermore", "moreover", "meanwhile",
        "otherwise", "nevertheless", "nonetheless", "still", "yet", "also", "even",
        "just", "only", "now", "then", "here", "there", "some", "many", "most", "more",
        "much", "few", "several", "various", "every", "each", "both", "either", "neither",
        "all", "any", "another", "other", "such", "first", "second", "third", "last",
        "next", "new", "old", "good", "great", "best", "better", "modern", "simple",
        "using", "building", "designing", "understanding", "comparing", "running",
        "writing", "reading", "choosing", "avoiding", "keeping", "making", "taking",
        "getting", "finding", "looking", "going", "being", "having", "doing", "working",
        "trying", "note", "notes", "see", "read", "compare", "try", "check", "remember",
        "consider", "imagine", "suppose", "notice", "observe", "finally", "initially",
        "generally", "typically", "usually", "often", "sometimes", "always", "never",
        "actually", "really", "simply", "clearly", "obviously", "interestingly",
        "surprisingly", "importantly", "specifically", "especially", "particularly",
        "recently", "currently", "previously", "originally", "ultimately", "essentially",
        "basically", "notably", "fortunately", "unfortunately", "for", "from", "with",
        "into", "over", "under", "about", "above", "below", "across", "along", "around",
        "behind", "beyond", "like", "unlike", "despite", "except", "given", "once",
        "in", "on", "at", "by", "to", "of", "as", "if", "or", "so", "no", "yes", "not",
        "nor", "and", "but", "it", "its", "we", "our", "you", "your", "they", "their",
        "he", "his", "she", "her", "i", "my", "me", "us", "them", "can", "could", "will",
        "would", "should", "may", "might", "must", "shall", "is", "are", "was", "were",
        "be", "been", "has", "have", "had", "do", "does", "did", "done", "very", "too"
    ]

    /// Calendar & generic structural words rejected as standalone single-word proper nouns.
    private static let calendarAndGenericWords: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "june", "july", "august", "september",
        "october", "november", "december",
        "part", "section", "chapter", "figure", "table", "update", "summary",
        "introduction", "conclusion", "example", "guide", "review", "overview",
        "today", "tomorrow", "yesterday", "morning", "evening", "night", "week",
        "month", "year", "entry", "item", "page", "post", "article", "book", "paper",
        "system", "approach", "method", "model", "design", "process", "principle",
        "principles", "people", "person", "world", "life", "work", "time", "water",
        "english", "chinese", "japanese", "french", "spanish", "korean"
    ]

    /// Generic 3-letter acronyms that cause noisy false-positive connections when alone.
    private static let genericAcronymStopwords: Set<String> = [
        "the", "and", "for", "not", "but", "you", "are", "was", "has", "had", "all",
        "new", "now", "one", "two", "out", "who", "why", "how", "can", "may", "its",
        "our", "her", "his", "yes", "faq", "ceo", "cto", "cfo", "coo", "usa", "est",
        "pst", "utc", "gmt", "pdf", "url", "api", "app", "web", "com", "org", "net",
        "pro", "vip", "diy", "fyi", "tbd", "eta", "roi", "kpi", "b2b", "b2c", "inc",
        "llc", "ltd", "etc", "via", "per", "day", "end", "top", "big", "old"
    ]

    private static let cjkConceptStopTerms: Set<String> = [
        "我们", "你们", "他们", "她们", "它们", "自己", "可以", "可能", "因为", "所以",
        "但是", "如果", "虽然", "不过", "然而", "而且", "并且", "或者", "以及", "这个",
        "那个", "这些", "那些", "一个", "一种", "一些", "没有", "已经", "不是", "还是",
        "通过", "进行", "使用", "问题", "方法", "时间", "时候", "应该", "需要", "非常",
        "比较", "其实", "当然", "主要", "不同", "重要", "一般", "目前", "现在", "这样",
        "那样", "什么", "怎么", "为什么", "如何", "文章", "内容", "东西", "地方", "很多",
        "就是", "只是", "也是", "都是", "不会", "不能", "不要"
    ]
}

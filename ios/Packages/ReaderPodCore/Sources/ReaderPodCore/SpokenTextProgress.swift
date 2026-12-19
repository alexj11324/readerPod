import Foundation

/// A single highlightable spoken unit (word, CJK syllable, or symbol) with cumulative
/// spoken + pause timing weights and grapheme-safe UTF-16 offsets.
public struct SpokenTextSegment: Equatable, Sendable {
    /// UTF-16 start offset of this token in the source text.
    public let utf16Start: Int
    /// UTF-16 end offset of the spoken word core (excluding trailing clause/sentence punctuation).
    public let utf16WordEnd: Int
    /// UTF-16 end offset inclusive of tightly attached trailing punctuation.
    public let utf16End: Int
    /// Relative vocal duration weight of the spoken token itself.
    public let speechWeight: Double
    /// Relative pause weight following this token.
    public let pauseWeight: Double
    /// Cumulative weight strictly before this token starts.
    public let cumulativeStartWeight: Double
    /// Cumulative weight after this token and its trailing pause complete.
    public let cumulativeEndWeight: Double

    public var wordRange: NSRange {
        NSRange(location: utf16Start, length: max(0, utf16WordEnd - utf16Start))
    }

    public var progressiveRange: NSRange {
        NSRange(location: 0, length: utf16End)
    }

    public init(
        utf16Start: Int,
        utf16WordEnd: Int,
        utf16End: Int,
        speechWeight: Double,
        pauseWeight: Double,
        cumulativeStartWeight: Double,
        cumulativeEndWeight: Double
    ) {
        self.utf16Start = utf16Start
        self.utf16WordEnd = utf16WordEnd
        self.utf16End = utf16End
        self.speechWeight = speechWeight
        self.pauseWeight = pauseWeight
        self.cumulativeStartWeight = cumulativeStartWeight
        self.cumulativeEndWeight = cumulativeEndWeight
    }
}

/// Converts the player's media time to stable, pause-weighted UTF-16 word and progressive ranges
/// for Cloud TTS article narration across Latin, CJK, Hangul, and mixed-script prose.
public struct SpokenTextProgress: Equatable, Sendable {
    public let utf16Length: Int
    public let segments: [SpokenTextSegment]
    public let totalWeight: Double

    private enum PauseLevel: Int, Comparable {
        case none = 0
        case whitespace = 1
        case soft = 2
        case minor = 3
        case major = 4

        static func < (lhs: PauseLevel, rhs: PauseLevel) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        var weight: Double {
            switch self {
            case .none: return 0.0
            case .whitespace: return 0.3
            case .soft: return 1.0
            case .minor: return 3.2
            case .major: return 6.2
            }
        }
    }

    private struct RawSegment {
        let utf16Start: Int
        let utf16WordEnd: Int
        var utf16End: Int
        let speechWeight: Double
        var trailingPause: PauseLevel
    }

    private struct GraphemeEntry {
        let character: Character
        let utf16Start: Int
        let utf16End: Int
    }

    public init(text: String) {
        let totalUTF16 = text.utf16.count
        self.utf16Length = totalUTF16
        guard totalUTF16 > 0 else {
            self.segments = []
            self.totalWeight = 0
            return
        }

        var entries: [GraphemeEntry] = []
        entries.reserveCapacity(text.count)
        var runningUTF16 = 0
        for ch in text {
            let len = ch.utf16.count
            entries.append(GraphemeEntry(character: ch, utf16Start: runningUTF16, utf16End: runningUTF16 + len))
            runningUTF16 += len
        }

        var rawSegments: [RawSegment] = []
        rawSegments.reserveCapacity(max(8, entries.count / 3))

        var index = 0
        let count = entries.count

        while index < count {
            let entry = entries[index]
            let ch = entry.character

            if Self.isWhitespace(ch) {
                let level: PauseLevel = Self.isNewline(ch) ? .major : .whitespace
                Self.mergePause(level, into: &rawSegments)
                index += 1
                continue
            }

            if Self.isCJKSyllable(ch) {
                let weight = Self.isSmallKanaOrProlongation(ch) ? 1.8 : 3.1
                let wordEnd = entry.utf16End
                var segEnd = wordEnd
                var pause = PauseLevel.none
                index += 1
                Self.consumeTightTrailingPunctuation(
                    entries: entries,
                    index: &index,
                    segmentEnd: &segEnd,
                    pause: &pause
                )
                rawSegments.append(
                    RawSegment(
                        utf16Start: entry.utf16Start,
                        utf16WordEnd: wordEnd,
                        utf16End: segEnd,
                        speechWeight: weight,
                        trailingPause: pause
                    )
                )
                continue
            }

            if Self.startsURL(entries: entries, at: index) {
                let startUTF16 = entry.utf16Start
                var charCount = 0
                var segEnd = entry.utf16End
                while index < count, Self.isURLBodyCharacter(entries[index].character) {
                    segEnd = entries[index].utf16End
                    charCount += 1
                    index += 1
                }
                var pause = PauseLevel.none
                if charCount > 1 {
                    pause = Self.pauseLevel(for: entries[index - 1].character)
                }
                let urlWeight = min(max(4.0, Double(charCount) * 0.45), 14.0)
                rawSegments.append(
                    RawSegment(
                        utf16Start: startUTF16,
                        utf16WordEnd: segEnd,
                        utf16End: segEnd,
                        speechWeight: urlWeight,
                        trailingPause: pause
                    )
                )
                continue
            }

            let isCurrencyPrefix = Self.isCurrencySymbol(ch)
                && index + 1 < count
                && Self.isDigit(entries[index + 1].character)

            if isCurrencyPrefix || Self.isWordStart(ch) {
                let startUTF16 = entry.utf16Start
                var wordEnd = entry.utf16End
                var letterCount = 0
                var digitCount = 0
                var hangulCount = 0
                var symbolBonus = 0.0

                if isCurrencyPrefix {
                    symbolBonus += 2.2
                    index += 1
                }

                while index < count {
                    let cur = entries[index].character
                    if Self.isCJKSyllable(cur) {
                        break
                    }
                    if Self.isHangul(cur) {
                        hangulCount += 1
                        wordEnd = entries[index].utf16End
                        index += 1
                    } else if Self.isDigit(cur) {
                        digitCount += 1
                        wordEnd = entries[index].utf16End
                        index += 1
                    } else if Self.isWordLetter(cur) {
                        letterCount += 1
                        wordEnd = entries[index].utf16End
                        index += 1
                    } else if Self.isInternalWordJoiner(entries: entries, at: index) {
                        if cur == "." && index > 0 && Self.isDigit(entries[index - 1].character) {
                            symbolBonus += 2.0
                        }
                        wordEnd = entries[index].utf16End
                        index += 1
                    } else if cur == "%" && digitCount > 0 {
                        symbolBonus += 3.2
                        wordEnd = entries[index].utf16End
                        index += 1
                        break
                    } else {
                        break
                    }
                }

                var segEnd = wordEnd
                var pause = PauseLevel.none
                Self.consumeTightTrailingPunctuation(
                    entries: entries,
                    index: &index,
                    segmentEnd: &segEnd,
                    pause: &pause
                )

                let hangulWeight = Double(hangulCount) * 2.8
                let digitWeight = min(Double(digitCount) * 2.1, 16.0)
                let latinWeight = letterCount > 0
                    ? max(1.6, Double(letterCount) * 0.92 + 0.65)
                    : 0.0
                let speechWeight = max(1.2, hangulWeight + digitWeight + latinWeight + symbolBonus)

                rawSegments.append(
                    RawSegment(
                        utf16Start: startUTF16,
                        utf16WordEnd: wordEnd,
                        utf16End: segEnd,
                        speechWeight: speechWeight,
                        trailingPause: pause
                    )
                )
                continue
            }

            if Self.isSpokenSymbol(ch) {
                let wordEnd = entry.utf16End
                var segEnd = wordEnd
                var pause = PauseLevel.none
                index += 1
                Self.consumeTightTrailingPunctuation(
                    entries: entries,
                    index: &index,
                    segmentEnd: &segEnd,
                    pause: &pause
                )
                rawSegments.append(
                    RawSegment(
                        utf16Start: entry.utf16Start,
                        utf16WordEnd: wordEnd,
                        utf16End: segEnd,
                        speechWeight: 2.4,
                        trailingPause: pause
                    )
                )
                continue
            }

            let pause = Self.pauseLevel(for: ch)
            if pause > .none {
                Self.mergePause(pause, into: &rawSegments)
            }
            index += 1
        }

        if rawSegments.isEmpty {
            let nonWhitespace = entries.filter { !Self.isWhitespace($0.character) }
            if !nonWhitespace.isEmpty {
                for entry in nonWhitespace {
                    rawSegments.append(
                        RawSegment(
                            utf16Start: entry.utf16Start,
                            utf16WordEnd: entry.utf16End,
                            utf16End: entry.utf16End,
                            speechWeight: 1.5,
                            trailingPause: .none
                        )
                    )
                }
            }
        }

        var built: [SpokenTextSegment] = []
        built.reserveCapacity(rawSegments.count)
        var cumulative = 0.0
        for idx in rawSegments.indices {
            let seg = rawSegments[idx]
            let isLast = idx == rawSegments.index(before: rawSegments.endIndex)
            let rawPauseWeight = seg.trailingPause.weight
            let effectivePauseWeight = isLast ? min(rawPauseWeight, 1.5) : rawPauseWeight
            let endWeight = cumulative + seg.speechWeight + effectivePauseWeight
            let resolvedEnd = isLast ? max(seg.utf16End, totalUTF16) : seg.utf16End
            let clampedEnd = min(resolvedEnd, totalUTF16)
            let clampedWordEnd = min(max(seg.utf16Start, seg.utf16WordEnd), clampedEnd)
            built.append(
                SpokenTextSegment(
                    utf16Start: seg.utf16Start,
                    utf16WordEnd: clampedWordEnd,
                    utf16End: clampedEnd,
                    speechWeight: seg.speechWeight,
                    pauseWeight: effectivePauseWeight,
                    cumulativeStartWeight: cumulative,
                    cumulativeEndWeight: endWeight
                )
            )
            cumulative = endWeight
        }

        self.segments = built
        self.totalWeight = cumulative
    }

    /// Resolves both the progressive spoken prefix (`0..<wordEnd`) and the exact active word range
    /// (`wordStart..<wordCoreEnd`) for an audio timeline position.
    public func activeProgress(
        elapsed: TimeInterval,
        duration: TimeInterval
    ) -> (spokenRange: NSRange, wordRange: NSRange)? {
        guard utf16Length > 0,
              !segments.isEmpty,
              totalWeight > 0,
              elapsed.isFinite,
              duration.isFinite,
              elapsed > 0,
              duration > 0 else {
            return nil
        }

        let safeDuration = max(duration, 0.05)
        let clampedTime = min(max(elapsed, 0), safeDuration)
        let leadIn = min(0.04, safeDuration * 0.02)
        let tailOut = min(0.12, safeDuration * 0.06)
        let activeSpan = max(safeDuration - leadIn - tailOut, safeDuration * 0.5, 0.05)
        let progress = min(1.0, max(0.0, (clampedTime - leadIn) / activeSpan))

        if progress >= 1.0 {
            let lastWord = segments[segments.count - 1].wordRange
            return (NSRange(location: 0, length: utf16Length), lastWord)
        }

        let targetWeight = progress * totalWeight
        var low = 0
        var high = segments.count - 1
        var matchedIndex = 0
        while low <= high {
            let mid = (low + high) / 2
            if segments[mid].cumulativeStartWeight <= targetWeight {
                matchedIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        let segment = segments[matchedIndex]
        let spokenRange = NSRange(location: 0, length: min(max(1, segment.utf16End), utf16Length))
        let wordRange = segment.wordRange.length > 0 ? segment.wordRange : spokenRange
        return (spokenRange, wordRange)
    }

    public func range(elapsed: TimeInterval, duration: TimeInterval) -> NSRange? {
        activeProgress(elapsed: elapsed, duration: duration)?.spokenRange
    }

    public func activeWordRange(elapsed: TimeInterval, duration: TimeInterval) -> NSRange? {
        activeProgress(elapsed: elapsed, duration: duration)?.wordRange
    }

    /// Resolves the active word segment corresponding to a progressive spoken range (`0..<spokenEnd`).
    public func wordRange(forSpokenRange spokenRange: NSRange?) -> NSRange? {
        guard let spokenRange,
              spokenRange.location != NSNotFound,
              spokenRange.length > 0,
              !segments.isEmpty else {
            return nil
        }
        let targetEnd = min(NSMaxRange(spokenRange), utf16Length)
        guard targetEnd > 0 else { return nil }
        var low = 0
        var high = segments.count - 1
        var matchedIndex = 0
        while low <= high {
            let mid = (low + high) / 2
            if segments[mid].utf16Start < targetEnd {
                matchedIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let candidate = segments[matchedIndex].wordRange
        return candidate.length > 0 ? candidate : nil
    }

    /// Resolves the authoritative block duration used to map media `currentTime` onto spoken progress.
    ///
    /// - Once streaming finishes (`isStreaming == false`): uses exact `decodedDuration` (never inflated).
    /// - While streaming (`isStreaming == true`): uses `estimatedDuration` until `decodedDuration` overtakes it,
    ///   then applies bounded streaming headroom so highlights don't pin prematurely at 100% mid-stream.
    public static func effectiveDuration(
        decodedDuration: TimeInterval,
        estimatedDuration: TimeInterval,
        isStreaming: Bool
    ) -> TimeInterval {
        let safeEstimated = max(estimatedDuration.isFinite ? estimatedDuration : 0, 0.25)
        let safeDecoded = decodedDuration.isFinite ? max(decodedDuration, 0) : 0

        if !isStreaming {
            return safeDecoded > 0.05 ? safeDecoded : safeEstimated
        }
        if safeDecoded <= safeEstimated {
            return safeEstimated
        }
        let headroom = min(1.5, max(0.35, safeDecoded * 0.12))
        return safeDecoded + headroom
    }

    private static func mergePause(_ level: PauseLevel, into segments: inout [RawSegment]) {
        guard !segments.isEmpty else { return }
        let lastIdx = segments.index(before: segments.endIndex)
        if level > segments[lastIdx].trailingPause {
            segments[lastIdx].trailingPause = level
        }
    }

    private static func consumeTightTrailingPunctuation(
        entries: [GraphemeEntry],
        index: inout Int,
        segmentEnd: inout Int,
        pause: inout PauseLevel
    ) {
        while index < entries.count {
            let ch = entries[index].character
            if isTightTrailingPunctuation(ch) {
                let level = pauseLevel(for: ch)
                if level > pause {
                    pause = level
                }
                segmentEnd = entries[index].utf16End
                index += 1
            } else {
                break
            }
        }
    }

    private static func startsURL(entries: [GraphemeEntry], at index: Int) -> Bool {
        let prefixes = ["https://", "http://", "www."]
        for prefix in prefixes {
            let prefixChars = Array(prefix)
            guard index + prefixChars.count < entries.count else { continue }
            var matched = true
            for offset in 0..<prefixChars.count {
                if entries[index + offset].character.lowercased() != String(prefixChars[offset]) {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }

    private static func isURLBodyCharacter(_ ch: Character) -> Bool {
        guard !isWhitespace(ch), !isCJKSyllable(ch), !isHangul(ch) else { return false }
        if ch.isLetter || ch.isNumber { return true }
        switch ch {
        case ":", "/", ".", "-", "_", "~", "?", "#", "[", "]", "@", "!", "$", "&", "'", "(", ")", "*", "+", ",", ";", "=", "%":
            return true
        default:
            return false
        }
    }

    private static func isInternalWordJoiner(entries: [GraphemeEntry], at index: Int) -> Bool {
        guard index > 0, index + 1 < entries.count else { return false }
        let cur = entries[index].character
        let prev = entries[index - 1].character
        let next = entries[index + 1].character
        switch cur {
        case "'", "\u{2019}":
            return isWordLetter(prev) && isWordLetter(next)
        case ".", ",":
            return isDigit(prev) && isDigit(next)
        case "-":
            return (isWordLetter(prev) || isDigit(prev)) && (isWordLetter(next) || isDigit(next))
        default:
            return false
        }
    }

    private static func isWhitespace(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy { CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private static func isNewline(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { CharacterSet.newlines.contains($0) }
    }

    private static func isCJKSyllable(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3040...0x309F,
             0x30A0...0x30FF,
             0x3100...0x312F,
             0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }

    private static func isSmallKanaOrProlongation(_ ch: Character) -> Bool {
        switch ch {
        case "ぁ", "ぃ", "ぅ", "ぇ", "ぉ", "っ", "ゃ", "ゅ", "ょ", "ゎ",
             "ァ", "ィ", "ゥ", "ェ", "ォ", "ッ", "ャ", "ュ", "ョ", "ヮ", "ー":
            return true
        default:
            return false
        }
    }

    private static func isHangul(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF:
            return true
        default:
            return false
        }
    }

    private static func isDigit(_ ch: Character) -> Bool {
        ch.isNumber && !isCJKSyllable(ch)
    }

    private static func isWordLetter(_ ch: Character) -> Bool {
        ch.isLetter && !isCJKSyllable(ch) && !isHangul(ch)
    }

    private static func isWordStart(_ ch: Character) -> Bool {
        isWordLetter(ch) || isDigit(ch) || isHangul(ch)
    }

    private static func isCurrencySymbol(_ ch: Character) -> Bool {
        switch ch {
        case "$", "€", "£", "¥", "₩", "₹":
            return true
        default:
            return false
        }
    }

    private static func isSpokenSymbol(_ ch: Character) -> Bool {
        switch ch {
        case "&", "+", "%", "@", "#", "=", "§":
            return true
        default:
            return false
        }
    }

    private static func isTightTrailingPunctuation(_ ch: Character) -> Bool {
        switch ch {
        case ".", ",", "!", "?", ";", ":", "…",
             "。", "，", "、", "！", "？", "；", "：",
             ")", "]", "}", "）", "】", "》", "」", "』", "”", "’", "\"", "'", "»":
            return true
        default:
            return false
        }
    }

    private static func pauseLevel(for ch: Character) -> PauseLevel {
        switch ch {
        case ".", "!", "?", "。", "！", "？", "…":
            return .major
        case ",", ";", ":", "，", "、", "；", "：", "—", "–":
            return .minor
        case "(", ")", "[", "]", "{", "}", "（", "）", "「", "」", "『", "』", "《", "》", "\"", "“", "”", "-":
            return .soft
        default:
            return .none
        }
    }
}

/// Estimates incomplete audio using only previous complete passages of the same voice and language.
/// Rendered media time, never wall-clock time, owns the exact duration after decoding finishes.
public struct SpokenDurationEstimates: Sendable {
    private struct Voice: Hashable, Sendable {
        let id: String
        let language: String
    }
    private var factors: [Voice: Double] = [:]
    public init() {}

    public func estimate(baseline: TimeInterval, voiceID: String, language: String) -> TimeInterval {
        max(0.35, baseline * (factors[Voice(id: voiceID, language: language)] ?? 1))
    }

    public mutating func observe(baseline: TimeInterval, decoded: TimeInterval, voiceID: String, language: String) {
        guard baseline.isFinite, baseline >= 1, decoded.isFinite, decoded >= 0.4 else { return }
        let voice = Voice(id: voiceID, language: language)
        let observed = min(3, max(0.35, decoded / baseline))
        factors[voice] = factors[voice].map { 0.7 * $0 + 0.3 * observed } ?? observed
    }
}

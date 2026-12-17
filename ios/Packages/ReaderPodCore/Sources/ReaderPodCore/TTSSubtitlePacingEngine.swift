import Foundation

/// Normalized cache key identifying a TTS voice and spoken language pair for online
/// speech-rate calibration.
public struct TTSVoiceRateKey: Hashable, Sendable {
    public let voiceID: String
    public let languageCode: String

    public init(voiceID: String, languageCode: String) {
        let trimmedVoice = voiceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.voiceID = trimmedVoice.isEmpty ? "default" : trimmedVoice
        self.languageCode = Self.normalizeLanguage(languageCode)
    }

    private static func normalizeLanguage(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "en" }
        if lower.hasPrefix("zh") {
            return "zh-Hans"
        }
        let base = lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lower
        return base.isEmpty ? "en" : base
    }
}

/// A single highlightable spoken unit (word, CJK syllable, or symbol) with its cumulative
/// spoken + pause timing weight inside a paragraph.
public struct SpokenTextSegment: Equatable, Sendable {
    /// UTF-16 start offset of this token in the source text (always on a valid grapheme boundary).
    public let utf16Start: Int
    /// UTF-16 end offset inclusive of tightly attached trailing punctuation (e.g. `"world,"`).
    public let utf16End: Int
    /// Relative vocal duration weight of the spoken token itself.
    public let speechWeight: Double
    /// Relative pause weight following this token (punctuation breath, clause/sentence stop, newline).
    public let pauseWeight: Double
    /// Cumulative weight strictly before this token starts.
    public let cumulativeStartWeight: Double
    /// Cumulative weight after this token and its trailing pause complete.
    public let cumulativeEndWeight: Double

    public init(
        utf16Start: Int,
        utf16End: Int,
        speechWeight: Double,
        pauseWeight: Double,
        cumulativeStartWeight: Double,
        cumulativeEndWeight: Double
    ) {
        self.utf16Start = utf16Start
        self.utf16End = utf16End
        self.speechWeight = speechWeight
        self.pauseWeight = pauseWeight
        self.cumulativeStartWeight = cumulativeStartWeight
        self.cumulativeEndWeight = cumulativeEndWeight
    }
}

/// Precomputed spoken-weight timeline for a paragraph.
///
/// Built once per spoken block in O(N) pure Swift (zero `NLTokenizer` mixed-script drops,
/// zero UTF-16 surrogate splitting), allowing O(log K) binary search on every audio tick.
///
/// Relative weight scale (normalized so ~16.0 spoken units/sec ≈ natural TTS pace across scripts):
/// - Alphabetic/Latin word: sub-linear `max(1.6, letters * 0.92 + 0.65)`
/// - Digits: `2.1` per digit (capped for long IDs)
/// - CJK ideograph / full Kana: `3.1` per character (~5.15 chars/sec at 16 units/sec)
/// - Small Kana / prolongation mark: `1.8` per character
/// - Hangul syllable: `2.8` per syllable (grouped in space-delimited words)
/// - Sentence-ending pause (`. ! ? 。 ！ ？ … \n`): `6.2` (~390 ms; capped to `1.5` at paragraph end)
/// - Clause pause (`, ; : ， 、 ； ： — –`): `3.2` (~200 ms)
/// - Soft boundary (parentheses, standalone dashes/quotes): `1.0` (~60 ms)
/// - Inter-word whitespace: `0.3` (consecutive whitespace collapsed)
public struct SpokenTextTimeline: Equatable, Sendable {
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

            // CJK ideographs & Kana advance syllable-by-syllable without requiring spaces.
            if Self.isCJKSyllable(ch) {
                let weight = Self.isSmallKanaOrProlongation(ch) ? 1.8 : 3.1
                var segEnd = entry.utf16End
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
                        utf16End: segEnd,
                        speechWeight: weight,
                        trailingPause: pause
                    )
                )
                continue
            }

            // URL token (http://, https://, www.) kept bounded so long slugs don't skew timing.
            if Self.startsURL(entries: entries, at: index) {
                let startUTF16 = entry.utf16Start
                var charCount = 0
                var segEnd = entry.utf16End
                while index < count, Self.isURLBodyCharacter(entries[index].character) {
                    segEnd = entries[index].utf16End
                    charCount += 1
                    index += 1
                }
                // Record any trailing sentence/clause punctuation attached to the URL
                // (e.g. "https://example.com." or "https://example.com,") so its pause is preserved.
                var pause = PauseLevel.none
                if charCount > 1 {
                    let lastChar = entries[index - 1].character
                    pause = Self.pauseLevel(for: lastChar)
                }
                let urlWeight = min(max(4.0, Double(charCount) * 0.45), 14.0)
                rawSegments.append(
                    RawSegment(
                        utf16Start: startUTF16,
                        utf16End: segEnd,
                        speechWeight: urlWeight,
                        trailingPause: pause
                    )
                )
                continue
            }

            // Currency prefix immediately before a number (e.g. "$100", "¥50", "€9.99").
            let isCurrencyPrefix = Self.isCurrencySymbol(ch)
                && index + 1 < count
                && Self.isDigit(entries[index + 1].character)

            if isCurrencyPrefix || Self.isWordStart(ch) {
                let startUTF16 = entry.utf16Start
                var segEnd = entry.utf16End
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
                        segEnd = entries[index].utf16End
                        index += 1
                    } else if Self.isDigit(cur) {
                        digitCount += 1
                        segEnd = entries[index].utf16End
                        index += 1
                    } else if Self.isWordLetter(cur) {
                        letterCount += 1
                        segEnd = entries[index].utf16End
                        index += 1
                    } else if Self.isInternalWordJoiner(entries: entries, at: index) {
                        // Internal contraction ("don't"), decimal ("3.14"), or hyphenated compound ("real-time").
                        if cur == "." && index > 0 && Self.isDigit(entries[index - 1].character) {
                            symbolBonus += 2.0 // Spoken "point" in decimals like 3.14
                        }
                        segEnd = entries[index].utf16End
                        index += 1
                    } else if cur == "%" && digitCount > 0 {
                        symbolBonus += 3.2 // Spoken "percent"
                        segEnd = entries[index].utf16End
                        index += 1
                        break
                    } else {
                        break
                    }
                }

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
                        utf16End: segEnd,
                        speechWeight: speechWeight,
                        trailingPause: pause
                    )
                )
                continue
            }

            if Self.isSpokenSymbol(ch) {
                var segEnd = entry.utf16End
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
                        utf16End: segEnd,
                        speechWeight: 2.4,
                        trailingPause: pause
                    )
                )
                continue
            }

            // Standalone punctuation / quotes / dashes / opening brackets / decorative symbols.
            let pause = Self.pauseLevel(for: ch)
            if pause > .none {
                Self.mergePause(pause, into: &rawSegments)
            }
            index += 1
        }

        // Fallback for punctuation-only or emoji-only text so callers still get a valid segment.
        if rawSegments.isEmpty {
            let nonWhitespace = entries.filter { !Self.isWhitespace($0.character) }
            if let first = nonWhitespace.first, let last = nonWhitespace.last {
                rawSegments.append(
                    RawSegment(
                        utf16Start: first.utf16Start,
                        utf16End: last.utf16End,
                        speechWeight: max(1.0, Double(nonWhitespace.count) * 0.8),
                        trailingPause: .none
                    )
                )
            }
        }

        var built: [SpokenTextSegment] = []
        built.reserveCapacity(rawSegments.count)
        var cumulative = 0.0
        for idx in rawSegments.indices {
            let seg = rawSegments[idx]
            let isLast = idx == rawSegments.index(before: rawSegments.endIndex)
            let rawPauseWeight = seg.trailingPause.weight
            // Paragraph-final punctuation has no subsequent spoken token waiting on a full
            // inter-sentence pause; cap it gently so the last word highlights cleanly on time.
            let effectivePauseWeight = isLast ? min(rawPauseWeight, 1.5) : rawPauseWeight
            let endWeight = cumulative + seg.speechWeight + effectivePauseWeight
            // Ensure the final segment's highlight covers any trailing closing punctuation/emoji
            // up to the end of non-whitespace content.
            let resolvedEnd = isLast ? max(seg.utf16End, totalUTF16) : seg.utf16End
            built.append(
                SpokenTextSegment(
                    utf16Start: seg.utf16Start,
                    utf16End: min(resolvedEnd, totalUTF16),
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
            if Self.isTightTrailingPunctuation(ch) {
                let level = Self.pauseLevel(for: ch)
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
            if matched {
                return true
            }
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
        case "'", "\u{2019}": // Apostrophe in contractions (don't, l'homme)
            return isWordLetter(prev) && isWordLetter(next)
        case ".", ",": // Decimal or thousands separator between digits (3.14, 1,000)
            return isDigit(prev) && isDigit(next)
        case "-": // Compound word hyphen (real-time, state-of-the-art)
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
        case 0x3040...0x309F, // Hiragana
             0x30A0...0x30FF, // Katakana
             0x3100...0x312F, // Bopomofo
             0x3400...0x4DBF, // CJK Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x20000...0x2FA1F: // CJK Extensions B–F & Compatibility Supplement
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
        case "$", "€", "£", "¥", "%", "&", "+", "@":
            return true
        default:
            return false
        }
    }

    private static func isMajorPauseChar(_ ch: Character) -> Bool {
        switch ch {
        case ".", "!", "?", "。", "！", "？", "…", "‽":
            return true
        default:
            return false
        }
    }

    private static func isMinorPauseChar(_ ch: Character) -> Bool {
        switch ch {
        case ",", ";", ":", "，", "、", "；", "：", "—", "–":
            return true
        default:
            return false
        }
    }

    private static func isTightTrailingPunctuation(_ ch: Character) -> Bool {
        if isMajorPauseChar(ch) || isMinorPauseChar(ch) {
            return true
        }
        switch ch {
        case "\"", "'", "\u{201D}", "\u{2019}", ")", "]", "}", "）", "」", "』", "》", "】", "〉", "〕":
            return true
        default:
            return false
        }
    }

    private static func pauseLevel(for ch: Character) -> PauseLevel {
        if isMajorPauseChar(ch) || isNewline(ch) {
            return .major
        }
        if isMinorPauseChar(ch) {
            return .minor
        }
        switch ch {
        case "(", ")", "[", "]", "{", "}", "（", "）", "「", "」", "『", "』", "《", "》",
             "\"", "'", "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}", "/", "-", "·", "•":
            return .soft
        default:
            return .none
        }
    }
}

/// Online per-(voice, language) exponential moving average speech-rate calibrator.
///
/// Tracks real spoken-weight units per 1.0x audio-timeline second as blocks finish decoding,
/// so fast voices (e.g. Fish Audio) and slow/dramatic voices automatically converge onto their
/// true natural speaking speed after the very first decoded block.
public struct TTSSpeechRateCalibrator: Equatable, Sendable {
    public struct VoiceRateEstimate: Equatable, Sendable {
        public var unitsPerSecond: Double
        public var observationCount: Int

        public init(unitsPerSecond: Double, observationCount: Int) {
            self.unitsPerSecond = unitsPerSecond
            self.observationCount = observationCount
        }
    }

    public static let defaultUnitsPerSecond: Double = 16.0
    public static let minUnitsPerSecond: Double = 5.0
    public static let maxUnitsPerSecond: Double = 40.0
    public static let minDurationFloor: TimeInterval = 0.35
    public static let minCalibrationWeight: Double = 6.0
    public static let minCalibrationDuration: TimeInterval = 0.4

    private var estimatesByVoice: [TTSVoiceRateKey: VoiceRateEstimate] = [:]

    public init() {}

    public func unitsPerSecond(for voiceKey: TTSVoiceRateKey) -> Double {
        estimatesByVoice[voiceKey]?.unitsPerSecond ?? Self.defaultUnitsPerSecond
    }

    public func observationCount(for voiceKey: TTSVoiceRateKey) -> Int {
        estimatesByVoice[voiceKey]?.observationCount ?? 0
    }

    public func estimatedDuration(
        for timeline: SpokenTextTimeline,
        voiceKey: TTSVoiceRateKey
    ) -> TimeInterval {
        guard timeline.totalWeight > 0 else { return Self.minDurationFloor }
        let rate = unitsPerSecond(for: voiceKey)
        return max(Self.minDurationFloor, timeline.totalWeight / rate)
    }

    public func estimatedDuration(
        forText text: String,
        voiceKey: TTSVoiceRateKey
    ) -> TimeInterval {
        estimatedDuration(for: SpokenTextTimeline(text: text), voiceKey: voiceKey)
    }

    /// Incorporates an observed 1.0x audio-timeline duration for a fully decoded block.
    ///
    /// Uses an adaptive EMA gain (`0.80` on block 1 -> `0.45` on block 2 -> `0.30` steady state)
    /// so the very first decoded paragraph rapidly locks onto the active voice's real cadence
    /// while remaining smooth against single-paragraph prosody variation.
    public mutating func recordObservation(
        timeline: SpokenTextTimeline,
        actualDuration: TimeInterval,
        voiceKey: TTSVoiceRateKey
    ) {
        guard actualDuration.isFinite,
              actualDuration >= Self.minCalibrationDuration,
              timeline.totalWeight >= Self.minCalibrationWeight else {
            return
        }

        let rawRate = timeline.totalWeight / actualDuration
        guard rawRate.isFinite, rawRate > 0 else { return }
        let clampedObserved = min(max(rawRate, Self.minUnitsPerSecond), Self.maxUnitsPerSecond)

        let existing = estimatesByVoice[voiceKey]
            ?? VoiceRateEstimate(unitsPerSecond: Self.defaultUnitsPerSecond, observationCount: 0)

        let alpha: Double = switch existing.observationCount {
        case 0: 0.80
        case 1: 0.45
        default: 0.30
        }

        let updatedRate = existing.unitsPerSecond * (1.0 - alpha) + clampedObserved * alpha
        estimatesByVoice[voiceKey] = VoiceRateEstimate(
            unitsPerSecond: updatedRate,
            observationCount: existing.observationCount + 1
        )
    }
}

/// Pure, deterministic subtitle pacing and duration-resolution engine for Cloud TTS playback.
public enum TTSSubtitlePacingEngine {
    /// Resolves the authoritative block duration used to map 1.0x audio-timeline `currentTime`
    /// onto spoken-weight progress.
    ///
    /// - When `isStreaming == false` (audio fully decoded — cached/prefetched blocks and streamed
    ///   blocks after EOF): returns the exact `decodedDuration` (never inflated by `estimatedDuration`!).
    /// - When `isStreaming == true`: uses `estimatedDuration` until `decodedDuration` overtakes it,
    ///   then applies bounded streaming headroom so subtitles don't prematurely pin at 100% mid-stream.
    public static func effectiveDuration(
        decodedDuration: TimeInterval,
        estimatedDuration: TimeInterval,
        isStreaming: Bool
    ) -> TimeInterval {
        let safeEstimated = max(estimatedDuration.isFinite ? estimatedDuration : 0, 0.25)
        let safeDecoded = decodedDuration.isFinite ? max(decodedDuration, 0) : 0

        if !isStreaming {
            if safeDecoded > 0.05 {
                return safeDecoded
            }
            return safeEstimated
        }

        if safeDecoded <= safeEstimated {
            return safeEstimated
        }
        let headroom = min(1.5, max(0.35, safeDecoded * 0.12))
        return safeDecoded + headroom
    }

    public static func defaultEstimatedDuration(for timeline: SpokenTextTimeline) -> TimeInterval {
        guard timeline.totalWeight > 0 else { return TTSSpeechRateCalibrator.minDurationFloor }
        return max(
            TTSSpeechRateCalibrator.minDurationFloor,
            timeline.totalWeight / TTSSpeechRateCalibrator.defaultUnitsPerSecond
        )
    }

    /// Maps an audio-timeline position (`currentTime`) inside a block of `effectiveDuration`
    /// onto the progressive UTF-16 `NSRange` (`0..<wordEnd`) snapped cleanly to word/CJK boundaries.
    ///
    /// Accounts for mild bounded TTS lead-in (~50 ms) and trailing silence (~140 ms) so the first
    /// word lights up right as speech starts and the final word finishes when speech ends.
    public static func spokenRange(
        at currentTime: TimeInterval,
        effectiveDuration: TimeInterval,
        timeline: SpokenTextTimeline
    ) -> NSRange? {
        guard !timeline.segments.isEmpty, timeline.totalWeight > 0, timeline.utf16Length > 0 else {
            return nil
        }

        let safeDuration = max(effectiveDuration.isFinite ? effectiveDuration : 0, 0.05)
        let clampedTime = min(max(currentTime.isFinite ? currentTime : 0, 0), safeDuration)

        let leadIn = min(0.05, safeDuration * 0.025)
        let tailOut = min(0.14, safeDuration * 0.07)
        let activeSpan = max(safeDuration - leadIn - tailOut, safeDuration * 0.5, 0.05)
        let progress = min(1.0, max(0.0, (clampedTime - leadIn) / activeSpan))

        if progress >= 1.0 {
            return NSRange(location: 0, length: timeline.utf16Length)
        }

        let targetWeight = progress * timeline.totalWeight

        // Binary search for the last segment whose cumulativeStartWeight <= targetWeight.
        var low = 0
        var high = timeline.segments.count - 1
        var matchedIndex = 0
        while low <= high {
            let mid = low + (high - low) / 2
            if timeline.segments[mid].cumulativeStartWeight <= targetWeight {
                matchedIndex = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }

        let utf16End = min(max(1, timeline.segments[matchedIndex].utf16End), timeline.utf16Length)
        return NSRange(location: 0, length: utf16End)
    }
}

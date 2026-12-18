import Foundation
import NaturalLanguage

/// Converts the player's media time to stable UTF-16 boundaries for approximate article narration.
public struct SpokenTextProgress: Sendable {
    private let ends: [Int]
    private let length: Int

    public init(text: String) {
        length = text.utf16.count
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        let indexed = tokenizer.tokens(for: text.startIndex..<text.endIndex).map { NSMaxRange(NSRange($0, in: text)) }
        // Unsupported scripts or unspaced input can be returned as one long token.
        // Keep the estimate progressive without splitting a visible character or a surrogate pair.
        if indexed.count <= 1 && text.count > 1 {
            ends = text.indices.dropFirst().map { $0.utf16Offset(in: text) } + [length]
        } else if indexed.last != length {
            ends = indexed + [length]
        } else {
            ends = indexed
        }
    }

    public func range(elapsed: TimeInterval, duration: TimeInterval) -> NSRange? {
        guard length > 0, elapsed.isFinite, duration.isFinite, elapsed > 0, duration > 0 else { return nil }
        let target = min(length - 1, Int(min(1, elapsed / duration) * Double(length)))
        var lower = 0
        var upper = ends.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if ends[middle] <= target {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return NSRange(location: 0, length: lower < ends.count ? ends[lower] : length)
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

import Foundation

/// A server limit is per request, not per paragraph. Keep the chapter and
/// locator in the reader stable while delivering one complete passage at a
/// time. Swift Character, UTF-16 indices and server Unicode scalars differ.
public struct NarrationPlan: Sendable, Equatable {
    public enum PlanError: Error { case emptyPassage, unsplittableCharacter, oversizedPayload }
    public struct Segment: Sendable, Equatable {
        public let text: String
        public let utf16Offset: Int
    }
    public static let maxScalars = 4000
    public let segments: [Segment]

    public init(_ text: String) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PlanError.emptyPassage
        }
        var result: [Segment] = []
        var start = text.startIndex
        var offset = 0
        while start < text.endIndex {
            var end = start, sentence: String.Index?, word: String.Index?
            var size = 0
            while end < text.endIndex {
                let character = text[end]
                let count = character.unicodeScalars.count
                guard count <= Self.maxScalars else { throw PlanError.unsplittableCharacter }
                guard size + count <= Self.maxScalars else { break }
                size += count
                end = text.index(after: end)
                if size >= Self.maxScalars / 2 {
                    if ".!?。！？\n".contains(character) { sentence = end }
                    else if character.isWhitespace { word = end }
                }
            }
            let boundary = end == text.endIndex ? end : (sentence ?? word ?? end)
            let piece = String(text[start..<boundary])
            result.append(Segment(text: piece, utf16Offset: offset))
            offset += piece.utf16.count
            start = boundary
        }
        segments = result
    }
}

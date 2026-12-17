import Foundation

/// Composite key identifying a single searchable text track within a content block.
public struct FindSegmentKey: Equatable, Hashable, Sendable {
    public let locatorID: String
    public let track: HighlightTrack

    public init(locatorID: String, track: HighlightTrack) {
        self.locatorID = locatorID
        self.track = track
    }
}

/// Ordered searchable text segment indexed off SwiftUI's `body` hot path.
public struct FindSearchableSegment: Equatable, Hashable, Sendable {
    public let locatorID: String
    public let track: HighlightTrack
    public let text: String

    public var key: FindSegmentKey {
        FindSegmentKey(locatorID: locatorID, track: track)
    }

    public init(locatorID: String, track: HighlightTrack, text: String) {
        self.locatorID = locatorID
        self.track = track
        self.text = text
    }
}

/// Search options mirroring UIKit's `UITextSearchOptions` without requiring UIKit in `ReaderPodCore`.
public struct ReaderFindSearchOptions: Equatable, Hashable, Sendable {
    public enum WordMatchMode: String, Equatable, Hashable, Sendable {
        case contains
        case startsWith
        case fullWord
    }

    public let caseSensitive: Bool
    public let diacriticInsensitive: Bool
    public let wordMatchMode: WordMatchMode

    public init(
        caseSensitive: Bool = false,
        diacriticInsensitive: Bool = false,
        wordMatchMode: WordMatchMode = .contains
    ) {
        self.caseSensitive = caseSensitive
        self.diacriticInsensitive = diacriticInsensitive
        self.wordMatchMode = wordMatchMode
    }
}

/// Single exact text occurrence inside an article document.
public struct ReaderFindMatch: Equatable, Hashable, Identifiable, Sendable {
    /// 0-based global occurrence index (`0..<result.totalCount`).
    public let id: Int
    public let locatorID: String
    public let track: HighlightTrack
    public let utf16Range: UTF16TextRange
    /// 0-based occurrence index within its containing `(locatorID, track)` segment.
    public let occurrenceIndexInSegment: Int

    public var segmentKey: FindSegmentKey {
        FindSegmentKey(locatorID: locatorID, track: track)
    }

    public init(
        id: Int,
        locatorID: String,
        track: HighlightTrack,
        utf16Range: UTF16TextRange,
        occurrenceIndexInSegment: Int
    ) {
        self.id = id
        self.locatorID = locatorID
        self.track = track
        self.utf16Range = utf16Range
        self.occurrenceIndexInSegment = occurrenceIndexInSegment
    }
}

/// Immutable search result pre-grouped by `(locatorID, track)` for O(1) rendering in `TextKit2ParagraphView`.
public struct ReaderDocumentFindResult: Equatable, Sendable {
    public static let empty = ReaderDocumentFindResult(
        query: "",
        options: ReaderFindSearchOptions(),
        matches: [],
        matchesBySegment: [:]
    )

    public let query: String
    public let options: ReaderFindSearchOptions
    public let matches: [ReaderFindMatch]
    public let matchesBySegment: [FindSegmentKey: [ReaderFindMatch]]

    public var totalCount: Int { matches.count }
    public var isEmpty: Bool { matches.isEmpty }

    public init(
        query: String,
        options: ReaderFindSearchOptions,
        matches: [ReaderFindMatch],
        matchesBySegment: [FindSegmentKey: [ReaderFindMatch]]
    ) {
        self.query = query
        self.options = options
        self.matches = matches
        self.matchesBySegment = matchesBySegment
    }

    public func matches(for locatorID: String, track: HighlightTrack) -> [ReaderFindMatch] {
        matchesBySegment[FindSegmentKey(locatorID: locatorID, track: track)] ?? []
    }

    /// Returns the next occurrence index when stepping forward (`+1`) or backward (`-1`) with wrap-around.
    public func steppedIndex(from currentIndex: Int?, forward: Bool) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let currentIndex, (0..<matches.count).contains(currentIndex) else {
            return forward ? 0 : matches.count - 1
        }
        if forward {
            return (currentIndex + 1) % matches.count
        }
        return (currentIndex - 1 + matches.count) % matches.count
    }

    /// Returns the first occurrence index at or after `preferredLocatorID` (wrapping to `0` if none follow),
    /// giving users immediate contextual focus when starting Find mid-article.
    public func initialMatchIndex(
        preferredLocatorID: String?,
        segmentOrder: [String: Int]
    ) -> Int? {
        guard !matches.isEmpty else { return nil }
        guard let preferredLocatorID, let anchorOrder = segmentOrder[preferredLocatorID] else {
            return 0
        }
        if let firstAtOrAfter = matches.firstIndex(where: { (segmentOrder[$0.locatorID] ?? Int.max) >= anchorOrder }) {
            return firstAtOrAfter
        }
        return 0
    }
}

/// Immutable pre-indexed document snapshot built outside SwiftUI `body` so find queries never
/// recompute display text or translation lookups per frame.
public struct ReaderDocumentFindSnapshot: Equatable, Sendable {
    public let documentSignature: String
    public let segments: [FindSearchableSegment]
    public let locatorOrder: [String: Int]

    public init(documentSignature: String, segments: [FindSearchableSegment]) {
        self.documentSignature = documentSignature
        self.segments = segments
        var order: [String: Int] = [:]
        order.reserveCapacity(segments.count)
        for (idx, seg) in segments.enumerated() where order[seg.locatorID] == nil {
            order[seg.locatorID] = idx
        }
        self.locatorOrder = order
    }
}

/// Pure, `Sendable`, TSan-safe document occurrence search engine backing `UIFindInteraction` + `UIFindSession`.
public enum ReaderDocumentFindEngine {
    /// Builds an ordered searchable snapshot across original, full-translation, or bilingual tracks.
    public static func makeSnapshot(
        documentSignature: String,
        blocks: [ContentBlock],
        displayMode: ReadingDisplayMode,
        translatedTextForBlock: (ContentBlock) -> String?
    ) -> ReaderDocumentFindSnapshot {
        var segments: [FindSearchableSegment] = []
        segments.reserveCapacity(displayMode == .bilingual ? blocks.count * 2 : blocks.count)

        for block in blocks {
            guard isSearchableBlockType(block.blockType) else { continue }
            let originalText = block.plainText

            switch displayMode {
            case .original:
                if !originalText.isEmpty {
                    segments.append(
                        FindSearchableSegment(locatorID: block.locatorID, track: .original, text: originalText)
                    )
                }

            case .fullTranslation:
                let translated = translatedTextForBlock(block)
                if let translated, !translated.isEmpty, translated != originalText, isTranslatableBlockType(block.blockType) {
                    segments.append(
                        FindSearchableSegment(locatorID: block.locatorID, track: .translation, text: translated)
                    )
                } else if !originalText.isEmpty {
                    segments.append(
                        FindSearchableSegment(locatorID: block.locatorID, track: .original, text: originalText)
                    )
                }

            case .bilingual:
                if !originalText.isEmpty {
                    segments.append(
                        FindSearchableSegment(locatorID: block.locatorID, track: .original, text: originalText)
                    )
                }
                if isTranslatableBlockType(block.blockType),
                   let translated = translatedTextForBlock(block),
                   !translated.isEmpty,
                   translated != originalText {
                    segments.append(
                        FindSearchableSegment(locatorID: block.locatorID, track: .translation, text: translated)
                    )
                }
            }
        }

        return ReaderDocumentFindSnapshot(documentSignature: documentSignature, segments: segments)
    }

    /// Searches every segment in reading order and returns **every** non-overlapping occurrence.
    ///
    /// Example: 3 hits in paragraph A + 2 hits in paragraph B → `totalCount == 5`.
    public static func search(
        query rawQuery: String,
        in snapshot: ReaderDocumentFindSnapshot,
        options: ReaderFindSearchOptions = ReaderFindSearchOptions()
    ) -> ReaderDocumentFindResult {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !snapshot.segments.isEmpty else {
            return ReaderDocumentFindResult(
                query: rawQuery,
                options: options,
                matches: [],
                matchesBySegment: [:]
            )
        }

        var compareOptions: String.CompareOptions = []
        if !options.caseSensitive {
            compareOptions.insert(.caseInsensitive)
        }
        if options.diacriticInsensitive {
            compareOptions.insert(.diacriticInsensitive)
        }

        var allMatches: [ReaderFindMatch] = []
        var bySegment: [FindSegmentKey: [ReaderFindMatch]] = [:]

        for segment in snapshot.segments {
            let text = segment.text
            guard !text.isEmpty else { continue }
            var cursor = text.startIndex
            var segmentOccurrence = 0

            while cursor < text.endIndex,
                  let found = text.range(of: trimmed, options: compareOptions, range: cursor..<text.endIndex) {
                if matchesWordBoundary(found, in: text, mode: options.wordMatchMode) {
                    let loc = text.utf16.distance(from: text.utf16.startIndex, to: found.lowerBound)
                    let len = text.utf16.distance(from: found.lowerBound, to: found.upperBound)
                    if len > 0 {
                        let match = ReaderFindMatch(
                            id: allMatches.count,
                            locatorID: segment.locatorID,
                            track: segment.track,
                            utf16Range: UTF16TextRange(location: loc, length: len),
                            occurrenceIndexInSegment: segmentOccurrence
                        )
                        allMatches.append(match)
                        bySegment[segment.key, default: []].append(match)
                        segmentOccurrence += 1
                    }
                }
                cursor = found.upperBound > cursor ? found.upperBound : text.index(after: cursor)
            }
        }

        return ReaderDocumentFindResult(
            query: rawQuery,
            options: options,
            matches: allMatches,
            matchesBySegment: bySegment
        )
    }

    // MARK: - Private Helpers

    private static func isSearchableBlockType(_ blockType: String) -> Bool {
        blockType != "cover" && blockType != "divider" && blockType != "video"
    }

    private static func isTranslatableBlockType(_ blockType: String) -> Bool {
        blockType != "code"
            && blockType != "formula"
            && blockType != "divider"
            && blockType != "image"
            && blockType != "video"
            && blockType != "cover"
            && blockType != "tweet"
    }

    private static func matchesWordBoundary(
        _ range: Range<String.Index>,
        in text: String,
        mode: ReaderFindSearchOptions.WordMatchMode
    ) -> Bool {
        switch mode {
        case .contains:
            return true
        case .startsWith:
            return isWordStartBoundary(at: range.lowerBound, in: text)
        case .fullWord:
            return isWordStartBoundary(at: range.lowerBound, in: text)
                && isWordEndBoundary(at: range.upperBound, in: text)
        }
    }

    private static func isWordStartBoundary(at index: String.Index, in text: String) -> Bool {
        guard index > text.startIndex else { return true }
        let prev = text[text.index(before: index)]
        let current = text[index]
        if isCJKCharacter(current) || isCJKCharacter(prev) { return true }
        return !isLatinWordCharacter(prev)
    }

    private static func isWordEndBoundary(at index: String.Index, in text: String) -> Bool {
        guard index < text.endIndex else { return true }
        let prev = text[text.index(before: index)]
        let next = text[index]
        if isCJKCharacter(prev) || isCJKCharacter(next) { return true }
        return !isLatinWordCharacter(next)
    }

    private static func isLatinWordCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
        }
    }

    private static func isCJKCharacter(_ ch: Character) -> Bool {
        ch.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (0x4E00...0x9FFF).contains(value)
                || (0x3400...0x4DBF).contains(value)
                || (0x20000...0x2A6DF).contains(value)
                || (0x3040...0x30FF).contains(value)
                || (0xAC00...0xD7AF).contains(value)
        }
    }
}

import Foundation
import GRDB

public enum ReadingDisplayMode: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case original
    case fullTranslation = "full_translation"
    case bilingual
}

public enum TranslationStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case queued
    case inProgress = "in_progress"
    case partialFailed = "partial_failed"
    case completed
    case cancelled
    case failed
}

public enum TranslatedBlockStatus: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case pending
    case completed
    case failed
    case skippedPassthrough = "skipped_passthrough"
}

public enum TranslatedRichSpanKind: String, Codable, CaseIterable, Equatable, Hashable, Sendable {
    case link
    case bold
    case italic
    case inlineCode = "inline_code"
}

public struct TranslatedRichSpan: Codable, Equatable, Hashable, Sendable {
    public let start: Int
    public let end: Int
    public let kind: TranslatedRichSpanKind
    public let href: String?

    public init(start: Int, end: Int, kind: TranslatedRichSpanKind, href: String? = nil) {
        self.start = start
        self.end = end
        self.kind = kind
        self.href = href
    }
}

public struct TranslatedBlock: Codable, Equatable, Sendable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let segmentIndex: Int
    public let status: TranslatedBlockStatus
    public let isPassthrough: Bool
    public let translatedText: String?
    public let translatedRichSpans: [TranslatedRichSpan]

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case segmentIndex = "segment_index"
        case status
        case isPassthrough = "is_passthrough"
        case translatedText = "translated_text"
        case translatedRichSpans = "translated_rich_spans"
    }

    public init(
        locatorID: String,
        segmentIndex: Int,
        status: TranslatedBlockStatus,
        isPassthrough: Bool = false,
        translatedText: String? = nil,
        translatedRichSpans: [TranslatedRichSpan] = []
    ) {
        self.locatorID = locatorID
        self.segmentIndex = segmentIndex
        self.status = status
        self.isPassthrough = isPassthrough
        self.translatedText = translatedText
        self.translatedRichSpans = translatedRichSpans
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.locatorID = try container.decode(String.self, forKey: .locatorID)
        self.segmentIndex = try container.decode(Int.self, forKey: .segmentIndex)
        self.status = try container.decode(TranslatedBlockStatus.self, forKey: .status)
        self.isPassthrough = try container.decode(Bool.self, forKey: .isPassthrough)
        self.translatedText = try container.decodeIfPresent(String.self, forKey: .translatedText)
        self.translatedRichSpans = try container.decodeIfPresent([TranslatedRichSpan].self, forKey: .translatedRichSpans) ?? []
    }
}

public struct ArticleTranslationPayload: Codable, Equatable, Sendable {
    public let articleID: String
    public let contentVersion: Int
    public let sourceLanguage: String
    public let targetLanguage: String
    public let status: TranslationStatus
    public let completedSegments: Int
    public let totalSegments: Int
    public let failedSegmentIndices: [Int]
    public let disclosureLabel: String
    public let blocks: [TranslatedBlock]

    enum CodingKeys: String, CodingKey {
        case articleID = "article_id"
        case contentVersion = "content_version"
        case sourceLanguage = "source_lang"
        case targetLanguage = "target_lang"
        case status
        case completedSegments = "completed_segments"
        case totalSegments = "total_segments"
        case failedSegmentIndices = "failed_segment_indices"
        case disclosureLabel = "disclosure_label"
        case blocks
    }

    public init(
        articleID: String,
        contentVersion: Int,
        sourceLanguage: String,
        targetLanguage: String,
        status: TranslationStatus,
        completedSegments: Int,
        totalSegments: Int,
        failedSegmentIndices: [Int] = [],
        disclosureLabel: String,
        blocks: [TranslatedBlock]
    ) {
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.status = status
        self.completedSegments = completedSegments
        self.totalSegments = totalSegments
        self.failedSegmentIndices = failedSegmentIndices
        self.disclosureLabel = disclosureLabel
        self.blocks = blocks
    }
}

public struct LocalTranslationRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "local_translations"

    public var articleID: String
    public var contentVersion: Int
    public var targetLanguage: String
    public var locatorID: String
    public var segmentIndex: Int
    public var status: String
    public var isPassthrough: Bool
    public var translatedText: String?
    public var translatedRichSpansJSON: String
    public var updatedAt: Date

    public init(
        articleID: String,
        contentVersion: Int,
        targetLanguage: String,
        locatorID: String,
        segmentIndex: Int,
        status: String,
        isPassthrough: Bool = false,
        translatedText: String? = nil,
        translatedRichSpansJSON: String = "[]",
        updatedAt: Date = Date()
    ) {
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.targetLanguage = targetLanguage
        self.locatorID = locatorID
        self.segmentIndex = segmentIndex
        self.status = status
        self.isPassthrough = isPassthrough
        self.translatedText = translatedText
        self.translatedRichSpansJSON = translatedRichSpansJSON
        self.updatedAt = updatedAt
    }

    public init(
        articleID: String,
        contentVersion: Int,
        targetLanguage: String,
        block: TranslatedBlock,
        updatedAt: Date = Date()
    ) {
        let encodedSpans: String
        if let data = try? JSONEncoder().encode(block.translatedRichSpans),
           let json = String(data: data, encoding: .utf8)
        {
            encodedSpans = json
        } else {
            encodedSpans = "[]"
        }

        self.init(
            articleID: articleID,
            contentVersion: contentVersion,
            targetLanguage: targetLanguage,
            locatorID: block.locatorID,
            segmentIndex: block.segmentIndex,
            status: block.status.rawValue,
            isPassthrough: block.isPassthrough,
            translatedText: block.translatedText,
            translatedRichSpansJSON: encodedSpans,
            updatedAt: updatedAt
        )
    }

    public func toTranslatedBlock() -> TranslatedBlock {
        let spans: [TranslatedRichSpan]
        if let data = translatedRichSpansJSON.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([TranslatedRichSpan].self, from: data)
        {
            spans = decoded
        } else {
            spans = []
        }

        return TranslatedBlock(
            locatorID: locatorID,
            segmentIndex: segmentIndex,
            status: TranslatedBlockStatus(rawValue: status) ?? .pending,
            isPassthrough: isPassthrough,
            translatedText: translatedText,
            translatedRichSpans: spans
        )
    }
}

// MARK: - Proactive Sliding Lookahead Viewport Translation Planner

public struct TranslationViewportBlockDescriptor: Equatable, Sendable {
    public let locatorID: String
    public let isTranslatable: Bool
    public let isTranslated: Bool

    public init(locatorID: String, isTranslatable: Bool, isTranslated: Bool) {
        self.locatorID = locatorID
        self.isTranslatable = isTranslatable
        self.isTranslated = isTranslated
    }
}

public struct ReaderBlockVerticalFrame: Equatable, Sendable {
    public let locatorID: String
    public let minY: Double
    public let maxY: Double

    public var midY: Double {
        (minY + maxY) * 0.5
    }

    public init(locatorID: String, minY: Double, maxY: Double) {
        self.locatorID = locatorID
        self.minY = minY
        self.maxY = maxY
    }
}

public struct TranslationViewportPlan: Equatable, Sendable {
    public let locatorIDsToTranslate: [String]
    public let hasVisibleUntranslated: Bool

    public init(locatorIDsToTranslate: [String], hasVisibleUntranslated: Bool) {
        self.locatorIDsToTranslate = locatorIDsToTranslate
        self.hasVisibleUntranslated = hasVisibleUntranslated
    }
}

public enum TranslationViewportPlanner {
    /// Target number of translatable prose blocks kept translated ahead of the reader's anchor
    /// (~2.5–3.5 phone screens; skips images, videos, code, formulas, and dividers).
    public static let lookaheadTarget = 16
    /// Immediate visible viewport budget starting at `anchorIndex`.
    public static let visibleImmediateWindow = 6
    /// Proactive prefetch threshold: once fewer than `refillWatermark` contiguous translated prose
    /// blocks remain ahead of `anchorIndex`, fetch the next chunk in the background before the
    /// reader scrolls into untranslated text.
    public static let refillWatermark = 8
    /// Maximum untranslated prose blocks queued per viewport translation cycle.
    public static let maxBlocksPerCycle = 14
    /// Minimum visible points below the top viewport edge for a partially scrolled-out block
    /// to count as still visible on screen (~1 line of prose).
    public static let visibleTopEdgeThreshold: Double = 24.0

    public static func isFrameVisible(
        _ frame: ReaderBlockVerticalFrame,
        viewportHeight: Double,
        topEdgeThreshold: Double = TranslationViewportPlanner.visibleTopEdgeThreshold
    ) -> Bool {
        guard viewportHeight > 0 else { return false }
        return frame.minY < viewportHeight && (frame.minY >= 0 || frame.maxY > topEdgeThreshold)
    }

    /// Resolves the lowest-index translatable block currently visible in the viewport so translation
    /// starts at the top visible paragraph (never skipping opening/top-half paragraphs above the 45% midline)
    /// while still excluding off-screen blocks above `y = 0` (preventing above-viewport CLS).
    public static func firstVisibleAnchorIndex(
        blocks: [TranslationViewportBlockDescriptor],
        frames: [String: ReaderBlockVerticalFrame],
        viewportHeight: Double,
        isScrolledPastTop: Bool,
        fallbackLocatorID: String? = nil
    ) -> Int {
        guard !blocks.isEmpty else { return 0 }
        if !isScrolledPastTop {
            return blocks.firstIndex(where: \.isTranslatable) ?? 0
        }
        if viewportHeight > 0, !frames.isEmpty {
            for (idx, block) in blocks.enumerated() where block.isTranslatable {
                if let frame = frames[block.locatorID],
                   isFrameVisible(frame, viewportHeight: viewportHeight) {
                    return idx
                }
            }
        }
        if let fallbackLocatorID,
           let idx = blocks.firstIndex(where: { $0.locatorID == fallbackLocatorID }) {
            return idx
        }
        return blocks.firstIndex(where: \.isTranslatable) ?? 0
    }

    /// Returns the indices of currently visible translatable blocks (falling back to the first 3
    /// translatable blocks at or after `anchorIndex` before frames are populated).
    public static func visibleTranslatableIndices(
        blocks: [TranslationViewportBlockDescriptor],
        frames: [String: ReaderBlockVerticalFrame],
        viewportHeight: Double,
        anchorIndex: Int
    ) -> [Int] {
        guard !blocks.isEmpty else { return [] }
        if viewportHeight > 0, !frames.isEmpty {
            let visibleIndices = blocks.indices.filter { idx in
                let block = blocks[idx]
                guard block.isTranslatable, let frame = frames[block.locatorID] else { return false }
                return isFrameVisible(frame, viewportHeight: viewportHeight)
            }
            if !visibleIndices.isEmpty {
                return visibleIndices
            }
        }
        let start = min(max(0, anchorIndex), blocks.count - 1)
        var fallback: [Int] = []
        fallback.reserveCapacity(3)
        for idx in start..<blocks.count where blocks[idx].isTranslatable {
            fallback.append(idx)
            if fallback.count == 3 { break }
        }
        return fallback
    }

    /// Returns `true` when at least one currently visible translatable block still lacks a translation.
    /// Drives the toolbar buffering spinner strictly from on-screen blocks rather than off-screen lookahead.
    public static func hasVisibleUntranslatedProse(
        blocks: [TranslationViewportBlockDescriptor],
        frames: [String: ReaderBlockVerticalFrame],
        viewportHeight: Double,
        anchorIndex: Int
    ) -> Bool {
        visibleTranslatableIndices(
            blocks: blocks,
            frames: frames,
            viewportHeight: viewportHeight,
            anchorIndex: anchorIndex
        ).contains { !blocks[$0].isTranslated }
    }

    /// Deterministic content-addressed cache key for article titles so updating a title
    /// (e.g. Discover RSS headline -> full extracted HTML `<title>`) never reuses a stale translation.
    public static func titleCacheLocatorID(articleID: String, originalTitle: String? = nil) -> String {
        guard let trimmed = originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return "title::\(articleID)"
        }
        let fingerprint = LocatorBuilder.blockLocator(position: 0, plainText: trimmed)
        return "title::\(articleID)::\(fingerprint)"
    }

    public static func plan(
        blocks: [TranslationViewportBlockDescriptor],
        anchorIndex: Int,
        lookaheadTarget: Int = TranslationViewportPlanner.lookaheadTarget,
        visibleImmediateWindow: Int = TranslationViewportPlanner.visibleImmediateWindow,
        refillWatermark: Int = TranslationViewportPlanner.refillWatermark,
        maxBlocksPerCycle: Int = TranslationViewportPlanner.maxBlocksPerCycle
    ) -> TranslationViewportPlan {
        guard !blocks.isEmpty else {
            return TranslationViewportPlan(locatorIDsToTranslate: [], hasVisibleUntranslated: false)
        }
        let windowStart = min(max(0, anchorIndex), blocks.count - 1)

        // Scan forward strictly from windowStart (never anchorIndex - N, preventing above-viewport CLS).
        var translatableAhead: [TranslationViewportBlockDescriptor] = []
        translatableAhead.reserveCapacity(lookaheadTarget)
        for idx in windowStart..<blocks.count {
            let block = blocks[idx]
            if block.isTranslatable {
                translatableAhead.append(block)
                if translatableAhead.count >= lookaheadTarget {
                    break
                }
            }
        }
        guard !translatableAhead.isEmpty else {
            return TranslationViewportPlan(locatorIDsToTranslate: [], hasVisibleUntranslated: false)
        }

        let visibleSlice = translatableAhead.prefix(visibleImmediateWindow)
        let hasVisibleUntranslated = visibleSlice.contains { !$0.isTranslated }
        let contiguousTranslatedAhead = translatableAhead.prefix { $0.isTranslated }.count

        guard hasVisibleUntranslated || contiguousTranslatedAhead < refillWatermark else {
            return TranslationViewportPlan(locatorIDsToTranslate: [], hasVisibleUntranslated: false)
        }

        let targetIDs = Array(
            translatableAhead
                .filter { !$0.isTranslated }
                .prefix(maxBlocksPerCycle)
                .map(\.locatorID)
        )
        return TranslationViewportPlan(
            locatorIDsToTranslate: targetIDs,
            hasVisibleUntranslated: hasVisibleUntranslated
        )
    }
}

// MARK: - Ordered Top-Down Translation Reveal Coordinator

/// A single finalized `(locatorID, text)` translation pair ready to commit to UI slots.
public struct RevealedTranslationPair: Equatable, Sendable {
    public let locatorID: String
    public let text: String

    public init(locatorID: String, text: String) {
        self.locatorID = locatorID
        self.text = text
    }
}

/// Pure, `Sendable` top-down reveal state machine across concurrent translation batches and
/// out-of-order SSE block events within a single batch.
///
/// Invariants:
/// 1. Only the frontier batch (`batchIndex == frontierBatchIndex`) reveals blocks immediately
///    and emits streaming deltas (strictly for the next unrevealed block in that batch).
/// 2. Within a batch, out-of-order blocks (e.g. `b2` before `b0`) buffer until earlier blocks
///    arrive or the batch finishes, then flush strictly top-down.
/// 3. Ahead-of-frontier batches (`batchIndex > frontierBatchIndex`) buffer all received pairs
///    so parallel prefetching stays warm and flushes instantaneously (`0 ms`) once earlier batches
///    complete — even if an earlier batch fails partially or completely (non-deadlock).
/// 4. On a preemptive scroll pivot past a stalled frontier batch, `drainBufferedTranslations`
///    reuses buffered prefetch pairs at or below the new anchor in strict top-down order without
///    revealing above-viewport blocks (zero CLS).
public struct TranslationOrderedRevealBuffer: Sendable {
    private struct BatchState: Sendable {
        let expectedOrder: [String]
        let indexByLocator: [String: Int]
        let expectedSet: Set<String>
        var nextExpectedBlockIndex: Int = 0
        var receivedByLocator: [String: String] = [:]
        var overflowPairs: [RevealedTranslationPair] = []
        var isFinished: Bool = false

        init(expectedOrder: [String]) {
            self.expectedOrder = expectedOrder
            var map: [String: Int] = [:]
            map.reserveCapacity(expectedOrder.count)
            for (idx, id) in expectedOrder.enumerated() where map[id] == nil {
                map[id] = idx
            }
            self.indexByLocator = map
            self.expectedSet = Set(expectedOrder)
            self.isFinished = expectedOrder.isEmpty
        }
    }

    private var batchStates: [BatchState]
    private var nextRevealBatchIndex: Int = 0

    public init(batches: [[String]]) {
        self.batchStates = batches.map { BatchState(expectedOrder: $0) }
        while nextRevealBatchIndex < batchStates.count && batchStates[nextRevealBatchIndex].isFinished {
            nextRevealBatchIndex += 1
        }
    }

    /// Index of the earliest batch that has not yet finished revealing.
    public var frontierBatchIndex: Int {
        nextRevealBatchIndex
    }

    /// Locator IDs belonging to the currently active frontier batch, or empty once all batches finish.
    public var frontierBatchLocatorIDs: Set<String> {
        guard batchStates.indices.contains(nextRevealBatchIndex) else { return [] }
        return batchStates[nextRevealBatchIndex].expectedSet
    }

    /// Returns `true` only when `batchIndex` is the active frontier batch and `locatorID` is the
    /// next unrevealed block in that batch, preventing out-of-order streaming delta flashes.
    public func canEmitStreamingDelta(batchIndex: Int, locatorID: String) -> Bool {
        guard batchIndex == nextRevealBatchIndex,
              batchStates.indices.contains(batchIndex),
              !batchStates[batchIndex].isFinished else {
            return false
        }
        let state = batchStates[batchIndex]
        guard state.nextExpectedBlockIndex < state.expectedOrder.count else {
            return false
        }
        return state.expectedOrder[state.nextExpectedBlockIndex] == locatorID
    }

    /// Records a finalized translation block for `batchIndex` and returns any pairs now eligible
    /// for immediate top-down UI reveal.
    public mutating func receiveBlock(
        batchIndex: Int,
        locatorID: String,
        text: String
    ) -> [RevealedTranslationPair] {
        guard batchStates.indices.contains(batchIndex),
              !batchStates[batchIndex].isFinished else {
            return []
        }

        if let expectedIndex = batchStates[batchIndex].indexByLocator[locatorID] {
            if expectedIndex >= batchStates[batchIndex].nextExpectedBlockIndex {
                batchStates[batchIndex].receivedByLocator[locatorID] = text
            }
        } else {
            batchStates[batchIndex].overflowPairs.append(
                RevealedTranslationPair(locatorID: locatorID, text: text)
            )
        }

        guard batchIndex == nextRevealBatchIndex else {
            return []
        }
        return drainFrontier()
    }

    /// Marks `batchIndex` settled (success, partial, or failure/timeout) and flushes any newly
    /// unblocked blocks in this batch and any subsequent already-buffered batches strictly top-down.
    public mutating func finishBatch(batchIndex: Int) -> [RevealedTranslationPair] {
        guard batchStates.indices.contains(batchIndex),
              !batchStates[batchIndex].isFinished else {
            return []
        }
        batchStates[batchIndex].isFinished = true
        guard batchIndex == nextRevealBatchIndex else {
            return []
        }
        return drainFrontier()
    }

    /// Flushes contiguous buffered translations whose locators are in `allowedLocators` (i.e. at or
    /// below a new scroll anchor) in strict top-down order so scrolled-to prefetched blocks appear
    /// immediately on pivot without causing above-viewport CLS or out-of-order gaps.
    public mutating func drainBufferedTranslations(
        matchingAllowedLocators allowedLocators: Set<String>
    ) -> [RevealedTranslationPair] {
        guard !allowedLocators.isEmpty else { return [] }
        var emitted: [RevealedTranslationPair] = []
        outer: for batchIndex in nextRevealBatchIndex..<batchStates.count {
            var state = batchStates[batchIndex]
            for idx in state.nextExpectedBlockIndex..<state.expectedOrder.count {
                let locatorID = state.expectedOrder[idx]
                guard allowedLocators.contains(locatorID) else { continue }
                guard let text = state.receivedByLocator.removeValue(forKey: locatorID) else {
                    batchStates[batchIndex] = state
                    break outer
                }
                emitted.append(RevealedTranslationPair(locatorID: locatorID, text: text))
            }
            if !state.overflowPairs.isEmpty {
                var remainingOverflow: [RevealedTranslationPair] = []
                for pair in state.overflowPairs {
                    if allowedLocators.contains(pair.locatorID) {
                        emitted.append(pair)
                    } else {
                        remainingOverflow.append(pair)
                    }
                }
                state.overflowPairs = remainingOverflow
            }
            batchStates[batchIndex] = state
        }
        return emitted
    }

    /// Drains every already-received buffered translation across all remaining batches in top-down
    /// order regardless of frontier blockers or gaps. Intended for teardown/exit paths where there
    /// is no active viewport to suffer layout shifts, ensuring ahead-of-frontier translated blocks
    /// are persisted to local cache instead of being discarded.
    public mutating func drainAllBufferedTranslations() -> [RevealedTranslationPair] {
        var emitted: [RevealedTranslationPair] = []
        guard nextRevealBatchIndex < batchStates.count else { return emitted }
        for batchIndex in nextRevealBatchIndex..<batchStates.count {
            var state = batchStates[batchIndex]
            for idx in state.nextExpectedBlockIndex..<state.expectedOrder.count {
                let locatorID = state.expectedOrder[idx]
                if let text = state.receivedByLocator.removeValue(forKey: locatorID) {
                    emitted.append(RevealedTranslationPair(locatorID: locatorID, text: text))
                }
            }
            if !state.receivedByLocator.isEmpty {
                for (locatorID, text) in state.receivedByLocator.sorted(by: { $0.key < $1.key }) {
                    emitted.append(RevealedTranslationPair(locatorID: locatorID, text: text))
                }
                state.receivedByLocator.removeAll()
            }
            if !state.overflowPairs.isEmpty {
                emitted.append(contentsOf: state.overflowPairs)
                state.overflowPairs.removeAll()
            }
            state.isFinished = true
            batchStates[batchIndex] = state
        }
        nextRevealBatchIndex = batchStates.count
        return emitted
    }

    private mutating func drainFrontier() -> [RevealedTranslationPair] {
        var emitted: [RevealedTranslationPair] = []
        while nextRevealBatchIndex < batchStates.count {
            var state = batchStates[nextRevealBatchIndex]
            while state.nextExpectedBlockIndex < state.expectedOrder.count {
                let expectedID = state.expectedOrder[state.nextExpectedBlockIndex]
                if let text = state.receivedByLocator.removeValue(forKey: expectedID) {
                    emitted.append(RevealedTranslationPair(locatorID: expectedID, text: text))
                    state.nextExpectedBlockIndex += 1
                } else if state.isFinished {
                    // Batch settled with a missing/failed block: skip so subsequent blocks
                    // and ahead-of-frontier batches never deadlock.
                    state.nextExpectedBlockIndex += 1
                } else {
                    break
                }
            }

            if state.isFinished {
                if !state.overflowPairs.isEmpty {
                    emitted.append(contentsOf: state.overflowPairs)
                    state.overflowPairs.removeAll()
                }
                batchStates[nextRevealBatchIndex] = state
                nextRevealBatchIndex += 1
                continue
            }

            if state.nextExpectedBlockIndex >= state.expectedOrder.count {
                if !state.overflowPairs.isEmpty {
                    emitted.append(contentsOf: state.overflowPairs)
                    state.overflowPairs.removeAll()
                }
                state.isFinished = true
                batchStates[nextRevealBatchIndex] = state
                nextRevealBatchIndex += 1
                continue
            }

            batchStates[nextRevealBatchIndex] = state
            break
        }
        return emitted
    }
}

// MARK: - Script-Paired Typography Run Segmentation

/// Detects contiguous CJK (Hanzi + CJK symbols/fullwidth punctuation + CJK-adjacent typographic
/// punctuation) character runs so mixed-script text renders Latin characters in the user's Latin
/// typeface (e.g., Newsreader) and Chinese prose in their chosen Chinese typeface
/// (e.g., 思源宋体 / NotoSerifSC-Regular) across both SwiftUI `AttributedString` and TextKit 2.
public enum ScriptFontRunDetector {
    /// Returns true if a Unicode scalar is unambiguously CJK (Hanzi, CJK punctuation, or fullwidth forms).
    public static func isStrongCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2E80...0x2FDF, // CJK Radicals Supplement & Kangxi Radicals
             0x3000...0x303F, // CJK Symbols and Punctuation (。、「」《》【】)
             0x3100...0x312F, // Bopomofo
             0x31A0...0x31BF, // Bopomofo Extended
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0xFE30...0xFE4F, // CJK Compatibility Forms
             0xFE50...0xFE6F, // Small Form Variants
             0xFF00...0xFFEF, // Halfwidth and Fullwidth Forms (（）：，！？)
             0x20000...0x2FA1F, // CJK Extensions B–F & Compatibility Supplement
             0x30000...0x323AF: // CJK Extensions G–I
            return true
        default:
            return false
        }
    }

    /// Returns true if a character contains at least one strong CJK scalar.
    public static func isStrongCJKCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains(where: isStrongCJKScalar)
    }

    /// Returns true if `text` contains any strong CJK scalar.
    public static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isStrongCJKScalar)
    }

    /// Typographic punctuation shared between Latin and CJK that adopts CJK metrics when
    /// immediately adjacent to strong CJK characters (e.g., “独立思考”——亚当·斯密……).
    public static func isAmbiguousCJKPunctuation(_ character: Character) -> Bool {
        switch character {
        case "\u{201C}", "\u{201D}", // “ ”
             "\u{2018}", "\u{2019}", // ‘ ’
             "\u{2014}", "\u{2013}", // — –
             "\u{2026}",             // …
             "\u{00B7}":             // ·
            return true
        default:
            return false
        }
    }

    /// Returns contiguous `Range<String.Index>` slices in `text` that should be rendered with
    /// the paired Chinese typeface. Pure Latin/ASCII strings short-circuit with an empty array.
    public static func cjkCharacterRanges(in text: String) -> [Range<String.Index>] {
        guard !text.isEmpty, containsCJK(text) else {
            return []
        }

        var indices: [String.Index] = []
        var strongFlags: [Bool] = []
        var ambiguousFlags: [Bool] = []
        indices.reserveCapacity(text.count)
        strongFlags.reserveCapacity(text.count)
        ambiguousFlags.reserveCapacity(text.count)

        var idx = text.startIndex
        while idx < text.endIndex {
            let char = text[idx]
            indices.append(idx)
            let strong = isStrongCJKCharacter(char)
            strongFlags.append(strong)
            ambiguousFlags.append(!strong && isAmbiguousCJKPunctuation(char))
            idx = text.index(after: idx)
        }

        let count = indices.count
        var isCJK = strongFlags

        // Promote contiguous runs of ambiguous typographic punctuation (e.g., ——, ……, “, ”)
        // when immediately bordered on either side by a strong CJK character.
        var cursor = 0
        while cursor < count {
            if ambiguousFlags[cursor] {
                let runStart = cursor
                while cursor < count && ambiguousFlags[cursor] {
                    cursor += 1
                }
                let runEnd = cursor
                let leftStrong = runStart > 0 && strongFlags[runStart - 1]
                let rightStrong = runEnd < count && strongFlags[runEnd]
                if leftStrong || rightStrong {
                    for pos in runStart..<runEnd {
                        isCJK[pos] = true
                    }
                }
            } else {
                cursor += 1
            }
        }

        var ranges: [Range<String.Index>] = []
        var runStartIndex: String.Index?
        for pos in 0..<count {
            if isCJK[pos] {
                if runStartIndex == nil {
                    runStartIndex = indices[pos]
                }
            } else if let start = runStartIndex {
                ranges.append(start..<indices[pos])
                runStartIndex = nil
            }
        }
        if let start = runStartIndex {
            ranges.append(start..<text.endIndex)
        }
        return ranges
    }
}

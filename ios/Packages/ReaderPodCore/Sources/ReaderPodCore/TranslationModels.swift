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

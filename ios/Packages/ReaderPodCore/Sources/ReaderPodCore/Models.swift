import CryptoKit
import Foundation

public enum SourceType: String, Codable, CaseIterable, Sendable {
    case web
    case xPost = "x_post"
    case xArticle = "x_article"
    case wechat
    case youtube
    case podcast
}

public enum AccessState: String, Codable, CaseIterable, Sendable {
    case publicFull = "public_full"
    case authorizedFull = "authorized_full"
    case paywallPreview = "paywall_preview"
    case partialExtraction = "partial_extraction"
    case fetchFailed = "fetch_failed"
    case unsupportedFormat = "unsupported_format"
}

public enum LibraryState: String, Codable, CaseIterable, Sendable {
    case inbox
    case queue
    case archive
}

public enum SavedVia: String, Codable, CaseIterable, Sendable {
    case manual
    case shareExtension = "share_extension"
    case authorizedWeb = "authorized_web"
    case rss
}

public enum XSaveMode: String, Codable, CaseIterable, Sendable {
    case post
    case linkedArticle = "linked_article"
}

public enum ImportStatus: String, Codable, CaseIterable, Sendable {
    case queued
    case processing
    case ready
    case fallback
    case failed
}

public enum ImportJobStatus: String, Codable, CaseIterable, Sendable {
    case queued
    case fetching
    case parsing
    case completed
    case fallback
    case failed
}

public enum ReadStatus: String, Codable, CaseIterable, Sendable {
    case unread
    case inProgress = "in_progress"
    case read
}

public enum LibrarySortOrder: String, Codable, CaseIterable, Sendable {
    case manual
    case dateAdded = "date_added"
    case length
    case publishDate = "publish_date"
}

public enum TranscriptSourceKind: String, Codable, CaseIterable, Sendable {
    case manualCaption = "manual_caption"
    case autoCaption = "auto_caption"
    case rssTranscript = "rss_transcript"
    case authorizedProvider = "authorized_provider"
    case stt
}

public enum FeedSubscriptionStatus: String, Codable, CaseIterable, Sendable {
    case active
    case paused
    case error
}

public enum BulkActionKind: String, Codable, CaseIterable, Sendable {
    case archive
    case queue
    case delete
    case addTags = "add_tags"
    case removeTags = "remove_tags"
}

public struct ContentBlock: Codable, Equatable, Sendable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let position: Int
    public let blockType: String
    public let level: Int?
    public let plainText: String
    public let mediaRef: String?

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case position
        case blockType = "block_type"
        case level
        case plainText = "plain_text"
        case mediaRef = "media_ref"
    }

    public init(
        locatorID: String,
        position: Int,
        blockType: String,
        level: Int? = nil,
        plainText: String,
        mediaRef: String? = nil
    ) {
        self.locatorID = locatorID
        self.position = position
        self.blockType = blockType
        self.level = level
        self.plainText = plainText
        self.mediaRef = mediaRef
    }
}

public struct TranscriptSegment: Codable, Equatable, Sendable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let startMS: Int
    public let endMS: Int
    public let speaker: String?
    public let text: String

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case startMS = "start_ms"
        case endMS = "end_ms"
        case speaker
        case text
    }

    public init(
        locatorID: String,
        startMS: Int,
        endMS: Int,
        speaker: String? = nil,
        text: String
    ) {
        self.locatorID = locatorID
        self.startMS = startMS
        self.endMS = endMS
        self.speaker = speaker
        self.text = text
    }
}

public struct TranscriptPayload: Codable, Equatable, Sendable {
    public let audioLanguage: String
    public let transcriptLanguage: String
    public let sourceKind: TranscriptSourceKind
    public let isTranslatedTrack: Bool
    public let segments: [TranscriptSegment]

    enum CodingKeys: String, CodingKey {
        case audioLanguage = "audio_language"
        case transcriptLanguage = "transcript_language"
        case sourceKind = "source_kind"
        case isTranslatedTrack = "is_translated_track"
        case segments
    }

    public init(
        audioLanguage: String,
        transcriptLanguage: String,
        sourceKind: TranscriptSourceKind,
        isTranslatedTrack: Bool,
        segments: [TranscriptSegment]
    ) {
        self.audioLanguage = audioLanguage
        self.transcriptLanguage = transcriptLanguage
        self.sourceKind = sourceKind
        self.isTranslatedTrack = isTranslatedTrack
        self.segments = segments
    }
}

public struct ArticleContentPayload: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let articleID: String
    public let contentVersion: Int
    public let detectedLanguage: String
    public let blocks: [ContentBlock]
    public let transcript: TranscriptPayload?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case articleID = "article_id"
        case contentVersion = "content_version"
        case detectedLanguage = "detected_language"
        case blocks
        case transcript
    }

    public init(
        schemaVersion: Int = 1,
        articleID: String,
        contentVersion: Int,
        detectedLanguage: String,
        blocks: [ContentBlock],
        transcript: TranscriptPayload? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.detectedLanguage = detectedLanguage
        self.blocks = blocks
        self.transcript = transcript
    }
}

public struct ArticleSummaryDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let sourceType: SourceType
    public let canonicalURL: String
    public let sourceDomain: String
    public let title: String
    public let authors: [String]
    public let authorID: String?
    public let authorAvatarURL: String?
    public let publishedAt: Date?
    public let detectedLanguage: String
    public let accessState: AccessState
    public let fallbackReason: String?
    public let wordCount: Int
    public let durationSeconds: Int?
    public let contentVersion: Int

    enum CodingKeys: String, CodingKey {
        case id
        case sourceType = "source_type"
        case canonicalURL = "canonical_url"
        case sourceDomain = "source_domain"
        case title
        case authors
        case authorID = "author_id"
        case authorAvatarURL = "author_avatar_url"
        case publishedAt = "published_at"
        case detectedLanguage = "detected_language"
        case accessState = "access_state"
        case fallbackReason = "fallback_reason"
        case wordCount = "word_count"
        case durationSeconds = "duration_seconds"
        case contentVersion = "content_version"
    }

    public init(
        id: String,
        sourceType: SourceType,
        canonicalURL: String,
        sourceDomain: String,
        title: String,
        authors: [String] = [],
        authorID: String? = nil,
        authorAvatarURL: String? = nil,
        publishedAt: Date? = nil,
        detectedLanguage: String = "en",
        accessState: AccessState = .publicFull,
        fallbackReason: String? = nil,
        wordCount: Int = 0,
        durationSeconds: Int? = nil,
        contentVersion: Int = 1
    ) {
        self.id = id
        self.sourceType = sourceType
        self.canonicalURL = canonicalURL
        self.sourceDomain = sourceDomain
        self.title = title
        self.authors = authors
        self.authorID = authorID
        self.authorAvatarURL = authorAvatarURL
        self.publishedAt = publishedAt
        self.detectedLanguage = detectedLanguage
        self.accessState = accessState
        self.fallbackReason = fallbackReason
        self.wordCount = wordCount
        self.durationSeconds = durationSeconds
        self.contentVersion = contentVersion
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.sourceType = try container.decode(SourceType.self, forKey: .sourceType)
        self.canonicalURL = try container.decode(String.self, forKey: .canonicalURL)
        self.sourceDomain = try container.decode(String.self, forKey: .sourceDomain)
        self.title = try container.decode(String.self, forKey: .title)
        self.authors = try container.decodeIfPresent([String].self, forKey: .authors) ?? []
        self.authorID = try container.decodeIfPresent(String.self, forKey: .authorID)
        self.authorAvatarURL = try container.decodeIfPresent(String.self, forKey: .authorAvatarURL)
        self.publishedAt = try container.decodeIfPresent(Date.self, forKey: .publishedAt)
        self.detectedLanguage = try container.decode(String.self, forKey: .detectedLanguage)
        self.accessState = try container.decode(AccessState.self, forKey: .accessState)
        self.fallbackReason = try container.decodeIfPresent(String.self, forKey: .fallbackReason)
        self.wordCount = try container.decodeIfPresent(Int.self, forKey: .wordCount) ?? 0
        self.durationSeconds = try container.decodeIfPresent(Int.self, forKey: .durationSeconds)
        self.contentVersion = try container.decode(Int.self, forKey: .contentVersion)
    }
}

public struct LibraryItemDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let articleID: String
    public let state: LibraryState
    public let queueOrder: Double
    public let isPinned: Bool
    public let isFavorite: Bool
    public let tags: [String]
    public let note: String
    public let progressLocatorID: String?
    public let progressRatio: Double
    public let savedVia: SavedVia
    public let importStatus: ImportStatus
    public let savedAt: Date
    public let article: ArticleSummaryDTO

    enum CodingKeys: String, CodingKey {
        case id
        case articleID = "article_id"
        case state
        case queueOrder = "queue_order"
        case isPinned = "is_pinned"
        case isFavorite = "is_favorite"
        case tags
        case note
        case progressLocatorID = "progress_locator_id"
        case progressRatio = "progress_ratio"
        case savedVia = "saved_via"
        case importStatus = "import_status"
        case savedAt = "saved_at"
        case article
    }

    public init(
        id: String,
        articleID: String,
        state: LibraryState,
        queueOrder: Double = 0,
        isPinned: Bool = false,
        isFavorite: Bool = false,
        tags: [String] = [],
        note: String = "",
        progressLocatorID: String? = nil,
        progressRatio: Double = 0,
        savedVia: SavedVia = .manual,
        importStatus: ImportStatus = .ready,
        savedAt: Date = Date(),
        article: ArticleSummaryDTO
    ) {
        self.id = id
        self.articleID = articleID
        self.state = state
        self.queueOrder = queueOrder
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.tags = tags
        self.note = note
        self.progressLocatorID = progressLocatorID
        self.progressRatio = progressRatio
        self.savedVia = savedVia
        self.importStatus = importStatus
        self.savedAt = savedAt
        self.article = article
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.articleID = try container.decode(String.self, forKey: .articleID)
        self.state = try container.decode(LibraryState.self, forKey: .state)
        self.queueOrder = try container.decode(Double.self, forKey: .queueOrder)
        self.isPinned = try container.decode(Bool.self, forKey: .isPinned)
        self.isFavorite = try container.decode(Bool.self, forKey: .isFavorite)
        self.tags = try container.decode([String].self, forKey: .tags)
        self.note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
        self.progressLocatorID = try container.decodeIfPresent(String.self, forKey: .progressLocatorID)
        self.progressRatio = try container.decodeIfPresent(Double.self, forKey: .progressRatio) ?? 0
        self.savedVia = try container.decode(SavedVia.self, forKey: .savedVia)
        self.importStatus = try container.decode(ImportStatus.self, forKey: .importStatus)
        self.savedAt = try container.decode(Date.self, forKey: .savedAt)
        self.article = try container.decode(ArticleSummaryDTO.self, forKey: .article)
    }
}

public struct ImportResponseDTO: Codable, Equatable, Sendable {
    public let deduplicated: Bool
    public let importJobID: String?
    public let libraryItem: LibraryItemDTO

    enum CodingKeys: String, CodingKey {
        case deduplicated
        case importJobID = "import_job_id"
        case libraryItem = "library_item"
    }

    public init(deduplicated: Bool, importJobID: String? = nil, libraryItem: LibraryItemDTO) {
        self.deduplicated = deduplicated
        self.importJobID = importJobID
        self.libraryItem = libraryItem
    }
}

public struct ImportJobDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let status: ImportJobStatus
    public let sourceType: SourceType
    public let providerUsed: String?
    public let errorCategory: String?
    public let createdAt: Date
    public let completedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case status
        case sourceType = "source_type"
        case providerUsed = "provider_used"
        case errorCategory = "error_category"
        case createdAt = "created_at"
        case completedAt = "completed_at"
    }

    public init(
        id: String,
        status: ImportJobStatus,
        sourceType: SourceType,
        providerUsed: String? = nil,
        errorCategory: String? = nil,
        createdAt: Date,
        completedAt: Date? = nil
    ) {
        self.id = id
        self.status = status
        self.sourceType = sourceType
        self.providerUsed = providerUsed
        self.errorCategory = errorCategory
        self.createdAt = createdAt
        self.completedAt = completedAt
    }
}

public struct FeedSubscriptionDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let feedURL: String
    public let title: String
    public let status: FeedSubscriptionStatus
    public let lastErrorCode: String?

    enum CodingKeys: String, CodingKey {
        case id
        case feedURL = "feed_url"
        case title
        case status
        case lastErrorCode = "last_error_code"
    }

    public init(
        id: String,
        feedURL: String,
        title: String,
        status: FeedSubscriptionStatus,
        lastErrorCode: String? = nil
    ) {
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.status = status
        self.lastErrorCode = lastErrorCode
    }
}

public struct LibraryItemListResponseDTO: Codable, Equatable, Sendable {
    public let items: [LibraryItemDTO]
    public let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }

    public init(items: [LibraryItemDTO], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

public struct BulkUpdateResponseDTO: Codable, Equatable, Sendable {
    public let updatedCount: Int

    enum CodingKeys: String, CodingKey {
        case updatedCount = "updated_count"
    }

    public init(updatedCount: Int) {
        self.updatedCount = updatedCount
    }
}

public struct FeedSubscriptionListResponseDTO: Codable, Equatable, Sendable {
    public let subscriptions: [FeedSubscriptionDTO]

    public init(subscriptions: [FeedSubscriptionDTO]) {
        self.subscriptions = subscriptions
    }
}

public struct APIErrorResponse: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let requestID: String?

    enum CodingKeys: String, CodingKey {
        case code
        case message
        case requestID = "request_id"
    }

    public init(code: String, message: String, requestID: String? = nil) {
        self.code = code
        self.message = message
        self.requestID = requestID
    }
}

public enum LocatorBuilder {
    public static func blockLocator(position: Int, plainText: String) -> String {
        let normalized = plainText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let prefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return String(format: "blk_v1_%04d_%@", position, prefix)
    }

    public static func transcriptLocator(position: Int, startMS: Int, text: String) -> String {
        let normalized = text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let payload = "\(startMS):\(normalized)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        let prefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return String(format: "trn_v1_%04d_%@", position, prefix)
    }
}

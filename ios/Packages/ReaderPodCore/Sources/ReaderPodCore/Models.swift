import CryptoKit
import Foundation

public enum SourceType: String, Codable, CaseIterable, Sendable {
    case web
    case xPost = "x_post"
    case xArticle = "x_article"
    case wechat
    case youtube
    case podcast
    case pdf
    case epub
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
    case fileImport = "file_import"
    case browserExtension = "browser_extension"
    case newsletterForwarding = "newsletter_forwarding"

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        self = SavedVia(rawValue: rawValue) ?? .manual
    }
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

public enum JSONValue: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([JSONValue])
    case object([String: JSONValue])
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
            return
        }
        if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
            return
        }
        if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
            return
        }
        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }
        if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
            return
        }
        if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Unsupported JSONValue payload"
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

public struct RichSpan: Codable, Hashable, Sendable {
    public let start: Int
    public let end: Int
    public let kind: String
    public let href: String?

    public init(start: Int, end: Int, kind: String, href: String? = nil) {
        self.start = start
        self.end = end
        self.kind = kind
        self.href = href
    }

    enum CodingKeys: String, CodingKey {
        case start
        case end
        case kind
        case href
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.start = try container.decode(Int.self, forKey: .start)
        self.end = try container.decode(Int.self, forKey: .end)
        self.kind = try container.decode(String.self, forKey: .kind)
        self.href = try container.decodeIfPresent(String.self, forKey: .href)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        try container.encode(kind, forKey: .kind)
        try container.encode(href, forKey: .href)
    }
}

public struct MarkdownTableData: Codable, Hashable, Sendable {
    public let headers: [String]
    public let rows: [[String]]
    public let alignments: [String]

    public init(headers: [String], rows: [[String]], alignments: [String] = []) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
    }
}

public struct MarkdownSidecarBlock: Codable, Hashable, Sendable {
    public let locatorID: String
    public let position: Int
    public let blockType: String
    public let level: Int?
    public let mdStart: Int?
    public let mdEnd: Int?
    public let plainTextSha256: String?
    public let mediaRef: String?
    public let caption: String?
    public let alt: String?
    public let mediaMeta: [String: JSONValue]?
    public let richSpans: [RichSpan]?
    public let legacyV1LocatorID: String?

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case position
        case blockType = "block_type"
        case level
        case mdStart = "md_start"
        case mdEnd = "md_end"
        case plainTextSha256 = "plain_text_sha256"
        case mediaRef = "media_ref"
        case caption
        case alt
        case mediaMeta = "media_meta"
        case richSpans = "rich_spans"
        case legacyV1LocatorID = "legacy_v1_locator_id"
    }

    public init(
        locatorID: String,
        position: Int,
        blockType: String,
        level: Int? = nil,
        mdStart: Int? = nil,
        mdEnd: Int? = nil,
        plainTextSha256: String? = nil,
        mediaRef: String? = nil,
        caption: String? = nil,
        alt: String? = nil,
        mediaMeta: [String: JSONValue]? = nil,
        richSpans: [RichSpan]? = nil,
        legacyV1LocatorID: String? = nil
    ) {
        self.locatorID = locatorID
        self.position = position
        self.blockType = blockType
        self.level = level
        self.mdStart = mdStart
        self.mdEnd = mdEnd
        self.plainTextSha256 = plainTextSha256
        self.mediaRef = mediaRef
        self.caption = caption
        self.alt = alt
        self.mediaMeta = mediaMeta
        self.richSpans = richSpans
        self.legacyV1LocatorID = legacyV1LocatorID
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.locatorID = try container.decode(String.self, forKey: .locatorID)
        self.position = try container.decode(Int.self, forKey: .position)
        self.blockType = try container.decode(String.self, forKey: .blockType)
        self.level = try container.decodeIfPresent(Int.self, forKey: .level)
        self.mdStart = try container.decodeIfPresent(Int.self, forKey: .mdStart)
        self.mdEnd = try container.decodeIfPresent(Int.self, forKey: .mdEnd)
        self.plainTextSha256 = try container.decodeIfPresent(String.self, forKey: .plainTextSha256)
        self.mediaRef = try container.decodeIfPresent(String.self, forKey: .mediaRef)
        self.caption = try container.decodeIfPresent(String.self, forKey: .caption)
        self.alt = try container.decodeIfPresent(String.self, forKey: .alt)
        self.mediaMeta = try container.decodeIfPresent([String: JSONValue].self, forKey: .mediaMeta)
        self.richSpans = try container.decodeIfPresent([RichSpan].self, forKey: .richSpans)
        self.legacyV1LocatorID = try container.decodeIfPresent(String.self, forKey: .legacyV1LocatorID)
    }

    public var mediaMetaJSON: String? {
        guard let mediaMeta, !mediaMeta.isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(mediaMeta) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

public struct MarkdownSidecar: Codable, Hashable, Sendable {
    public let schemaVersion: Int
    public let contentFormat: String
    public let dialect: String
    public let offsetEncoding: String
    public let contentSha256: String
    public let blocks: [MarkdownSidecarBlock]
    public let locatorAliases: [String: String]?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case contentFormat = "content_format"
        case dialect
        case offsetEncoding = "offset_encoding"
        case contentSha256 = "content_sha256"
        case blocks
        case locatorAliases = "locator_aliases"
    }

    public init(
        schemaVersion: Int = 1,
        contentFormat: String = "markdown_v1",
        dialect: String = "gfm+math+footnotes+controlled-html",
        offsetEncoding: String = "utf16",
        contentSha256: String = "",
        blocks: [MarkdownSidecarBlock] = [],
        locatorAliases: [String: String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.contentFormat = contentFormat
        self.dialect = dialect
        self.offsetEncoding = offsetEncoding
        self.contentSha256 = contentSha256
        self.blocks = blocks
        self.locatorAliases = locatorAliases
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.contentFormat = try container.decodeIfPresent(String.self, forKey: .contentFormat) ?? "markdown_v1"
        self.dialect = try container.decodeIfPresent(String.self, forKey: .dialect) ?? "gfm+math+footnotes+controlled-html"
        self.offsetEncoding = try container.decodeIfPresent(String.self, forKey: .offsetEncoding) ?? "utf16"
        self.contentSha256 = try container.decodeIfPresent(String.self, forKey: .contentSha256) ?? ""
        self.blocks = try container.decodeIfPresent([MarkdownSidecarBlock].self, forKey: .blocks) ?? []
        self.locatorAliases = try container.decodeIfPresent([String: String].self, forKey: .locatorAliases)
    }
}

public struct ContentBlock: Codable, Equatable, Sendable, Identifiable {
    public var id: String { locatorID }
    public let locatorID: String
    public let position: Int
    public let blockType: String
    public let level: Int?
    public let plainText: String
    public let mediaRef: String?
    public let richSpans: [RichSpan]?

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case position
        case blockType = "block_type"
        case level
        case plainText = "plain_text"
        case mediaRef = "media_ref"
        case richSpans = "rich_spans"
    }

    public init(
        locatorID: String,
        position: Int,
        blockType: String,
        level: Int? = nil,
        plainText: String,
        mediaRef: String? = nil,
        richSpans: [RichSpan]? = nil
    ) {
        self.locatorID = locatorID
        self.position = position
        self.blockType = blockType
        self.level = level
        self.plainText = plainText
        self.mediaRef = mediaRef
        self.richSpans = richSpans
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.locatorID = try container.decode(String.self, forKey: .locatorID)
        self.position = try container.decode(Int.self, forKey: .position)
        self.blockType = try container.decode(String.self, forKey: .blockType)
        self.level = try container.decodeIfPresent(Int.self, forKey: .level)
        self.plainText = try container.decode(String.self, forKey: .plainText)
        self.mediaRef = try container.decodeIfPresent(String.self, forKey: .mediaRef)
        self.richSpans = try container.decodeIfPresent([RichSpan].self, forKey: .richSpans)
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
    public let contentFormat: String?
    public let markdownBody: String?
    public let contentSha256: String?
    public let sidecar: MarkdownSidecar?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case articleID = "article_id"
        case contentVersion = "content_version"
        case detectedLanguage = "detected_language"
        case blocks
        case transcript
        case contentFormat = "content_format"
        case markdownBody = "markdown_body"
        case contentSha256 = "content_sha256"
        case sidecar
    }

    public init(
        schemaVersion: Int = 1,
        articleID: String,
        contentVersion: Int,
        detectedLanguage: String,
        blocks: [ContentBlock],
        transcript: TranscriptPayload? = nil,
        contentFormat: String? = nil,
        markdownBody: String? = nil,
        contentSha256: String? = nil,
        sidecar: MarkdownSidecar? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.detectedLanguage = detectedLanguage
        self.blocks = blocks
        self.transcript = transcript
        self.contentFormat = contentFormat
        self.markdownBody = markdownBody
        self.contentSha256 = contentSha256
        self.sidecar = sidecar
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.articleID = try container.decode(String.self, forKey: .articleID)
        self.contentVersion = try container.decode(Int.self, forKey: .contentVersion)
        self.detectedLanguage = try container.decode(String.self, forKey: .detectedLanguage)
        self.blocks = try container.decodeIfPresent([ContentBlock].self, forKey: .blocks) ?? []
        self.transcript = try container.decodeIfPresent(TranscriptPayload.self, forKey: .transcript)
        self.contentFormat = try container.decodeIfPresent(String.self, forKey: .contentFormat)
        self.markdownBody = try container.decodeIfPresent(String.self, forKey: .markdownBody)
        self.contentSha256 = try container.decodeIfPresent(String.self, forKey: .contentSha256)
        self.sidecar = try container.decodeIfPresent(MarkdownSidecar.self, forKey: .sidecar)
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

public enum FeedRouteKind: String, Codable, Equatable, Hashable, Sendable {
    case direct
    case rsshub
}

public enum FeedPollCadenceTier: String, Codable, Equatable, Hashable, Sendable {
    case free
    case pro
}

public struct FeedSubscriptionDTO: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let feedURL: String
    public let title: String
    public let status: FeedSubscriptionStatus
    public let lastErrorCode: String?
    public let feedSourceID: String?
    public let siteURL: String?
    public let routeKind: FeedRouteKind?
    public let pollCadenceTier: FeedPollCadenceTier?
    public let pollIntervalMinutes: Int?
    public let lastPolledAt: Date?
    public let nextPollAt: Date?
    public let consecutiveFailures: Int

    enum CodingKeys: String, CodingKey {
        case id
        case feedURL = "feed_url"
        case title
        case status
        case lastErrorCode = "last_error_code"
        case feedSourceID = "feed_source_id"
        case siteURL = "site_url"
        case routeKind = "route_kind"
        case pollCadenceTier = "poll_cadence_tier"
        case pollIntervalMinutes = "poll_interval_minutes"
        case lastPolledAt = "last_polled_at"
        case nextPollAt = "next_poll_at"
        case consecutiveFailures = "consecutive_failures"
    }

    public init(
        id: String,
        feedURL: String,
        title: String,
        status: FeedSubscriptionStatus,
        lastErrorCode: String? = nil,
        feedSourceID: String? = nil,
        siteURL: String? = nil,
        routeKind: FeedRouteKind? = nil,
        pollCadenceTier: FeedPollCadenceTier? = nil,
        pollIntervalMinutes: Int? = nil,
        lastPolledAt: Date? = nil,
        nextPollAt: Date? = nil,
        consecutiveFailures: Int = 0
    ) {
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.status = status
        self.lastErrorCode = lastErrorCode
        self.feedSourceID = feedSourceID
        self.siteURL = siteURL
        self.routeKind = routeKind
        self.pollCadenceTier = pollCadenceTier
        self.pollIntervalMinutes = pollIntervalMinutes
        self.lastPolledAt = lastPolledAt
        self.nextPollAt = nextPollAt
        self.consecutiveFailures = max(0, consecutiveFailures)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.feedURL = try container.decode(String.self, forKey: .feedURL)
        self.title = try container.decode(String.self, forKey: .title)
        self.status = try container.decode(FeedSubscriptionStatus.self, forKey: .status)
        self.lastErrorCode = try container.decodeIfPresent(String.self, forKey: .lastErrorCode)
        self.feedSourceID = try container.decodeIfPresent(String.self, forKey: .feedSourceID)
        self.siteURL = try container.decodeIfPresent(String.self, forKey: .siteURL)
        if let rawRoute = try container.decodeIfPresent(String.self, forKey: .routeKind) {
            self.routeKind = FeedRouteKind(rawValue: rawRoute.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        } else {
            self.routeKind = nil
        }
        if let rawTier = try container.decodeIfPresent(String.self, forKey: .pollCadenceTier) {
            self.pollCadenceTier = FeedPollCadenceTier(rawValue: rawTier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        } else {
            self.pollCadenceTier = nil
        }
        self.pollIntervalMinutes = try container.decodeIfPresent(Int.self, forKey: .pollIntervalMinutes)
        self.lastPolledAt = try container.decodeIfPresent(Date.self, forKey: .lastPolledAt)
        self.nextPollAt = try container.decodeIfPresent(Date.self, forKey: .nextPollAt)
        self.consecutiveFailures = max(0, try container.decodeIfPresent(Int.self, forKey: .consecutiveFailures) ?? 0)
    }
}

public struct FeedSubscriptionArticleDTO: Codable, Equatable, Sendable, Identifiable {
    public var id: String { article.id }
    public let article: ArticleSummaryDTO
    public let feedSourceID: String
    public let publishedAt: Date?
    public let discoveredAt: Date
    public let libraryItemID: String?
    public let state: LibraryState?
    public let importStatus: ImportStatus?
    public let savedAt: Date?
    public let isCompleted: Bool?

    enum CodingKeys: String, CodingKey {
        case article
        case feedSourceID = "feed_source_id"
        case publishedAt = "published_at"
        case discoveredAt = "discovered_at"
        case libraryItemID = "library_item_id"
        case state
        case importStatus = "import_status"
        case savedAt = "saved_at"
        case isCompleted = "is_completed"
    }

    public init(
        article: ArticleSummaryDTO,
        feedSourceID: String,
        publishedAt: Date? = nil,
        discoveredAt: Date,
        libraryItemID: String? = nil,
        state: LibraryState? = nil,
        importStatus: ImportStatus? = nil,
        savedAt: Date? = nil,
        isCompleted: Bool? = nil
    ) {
        self.article = article
        self.feedSourceID = feedSourceID
        self.publishedAt = publishedAt
        self.discoveredAt = discoveredAt
        self.libraryItemID = libraryItemID
        self.state = state
        self.importStatus = importStatus
        self.savedAt = savedAt
        self.isCompleted = isCompleted
    }
}

public struct FeedSubscriptionArticlesResponseDTO: Codable, Equatable, Sendable {
    public let subscriptionID: String
    public let feedSourceID: String
    public let feedURL: String
    public let title: String
    public let articles: [FeedSubscriptionArticleDTO]

    enum CodingKeys: String, CodingKey {
        case subscriptionID = "subscription_id"
        case feedSourceID = "feed_source_id"
        case feedURL = "feed_url"
        case title
        case articles
    }

    public init(
        subscriptionID: String,
        feedSourceID: String,
        feedURL: String,
        title: String,
        articles: [FeedSubscriptionArticleDTO]
    ) {
        self.subscriptionID = subscriptionID
        self.feedSourceID = feedSourceID
        self.feedURL = feedURL
        self.title = title
        self.articles = articles
    }
}

public struct ManualFeedRefreshAcceptedDTO: Codable, Equatable, Sendable {
    public let status: String
    public let subscriptionID: String?
    public let feedSourceID: String?
    public let nextAllowedAt: Date?

    enum CodingKeys: String, CodingKey {
        case status
        case subscriptionID = "subscription_id"
        case feedSourceID = "feed_source_id"
        case nextAllowedAt = "next_allowed_at"
    }

    public init(
        status: String = "queued",
        subscriptionID: String? = nil,
        feedSourceID: String? = nil,
        nextAllowedAt: Date? = nil
    ) {
        self.status = status
        self.subscriptionID = subscriptionID
        self.feedSourceID = feedSourceID
        self.nextAllowedAt = nextAllowedAt
    }
}

public enum ManualFeedRefreshOutcome: Equatable, Sendable {
    case queued(ManualFeedRefreshAcceptedDTO)
    case rateLimited(retryAfterSeconds: Int, nextAllowedAt: Date?, message: String)
    case tierRequired(message: String)
    case featureDisabled(message: String)
    case notFound(message: String)
    case serviceUnavailable(message: String)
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
    public let subscriptionLimit: Int?

    enum CodingKeys: String, CodingKey {
        case subscriptions
        case subscriptionLimit = "subscription_limit"
    }

    public init(subscriptions: [FeedSubscriptionDTO], subscriptionLimit: Int? = nil) {
        self.subscriptions = subscriptions
        self.subscriptionLimit = subscriptionLimit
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
    public static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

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

    /// Resolves a historical or aliased locator ID against a sidecar's `locatorAliases` table,
    /// walking chained aliases up to a fixed hop ceiling to guarantee termination on cycles.
    public static func resolveLocator(_ locatorID: String, aliases: [String: String]?) -> String {
        guard let aliases, !aliases.isEmpty else { return locatorID }
        var current = locatorID
        var visited: Set<String> = [current]
        for _ in 0..<8 {
            guard let next = aliases[current], !next.isEmpty, visited.insert(next).inserted else {
                break
            }
            current = next
        }
        return current
    }

    /// Validates canonical block locators including 4+ digit positions (`blk_v1_0000_...`, `blk_v1_10000_...`).
    public static func isValidBlockLocator(_ locatorID: String) -> Bool {
        locatorID.wholeMatch(of: /^blk_v1_[0-9]{4,}_[a-f0-9]{8}$/) != nil
    }
}

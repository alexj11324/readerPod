import CryptoKit
import Foundation

public enum SourceType: String, Codable, CaseIterable, Sendable {
    case web
    case xPost = "x_post"
    case xArticle = "x_article"
    case wechat
    case youtube
    case podcast
    case newsletter
    case pdf
    case epub
}

public enum AccessState: String, Codable, CaseIterable, Sendable {
    case publicFull = "public_full"
    case metadataOnly = "metadata_only"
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
    case newsletterForwarding = "newsletter_forwarding"
    case gmailOAuth = "gmail_oauth"
    case browserExtension = "browser_extension"
    case fileImport = "file_import"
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

/// A position is not an explicit read command. Only an exact legacy completion
/// is inferred when the server has not supplied a completion fact.
public enum ReadingProjection {
    public static func status(completed: Bool?, ratio: Double, sourceType: SourceType? = nil) -> ReadStatus {
        // Historic media ratios are cue position, not evidence of reading.
        // Don't silently upgrade them to a completion on restore or a filter switch.
        if sourceType == .podcast || sourceType == .youtube { return completed == true ? .read : .unread }
        if completed ?? (ratio == 1) { return .read }
        return ratio.isFinite && ratio > 0 ? .inProgress : .unread
    }

    /// A local comparison key, never a credential or a request parameter.
    public static func ownerKey(_ principal: String?) -> String? {
        guard let principal, !principal.isEmpty else { return nil }
        return LocatorBuilder.sha256Hex("readerpod.reading.scope.v1:" + principal)
    }
}

/// An immutable foreground observation or an explicit status command.
/// The local hash scopes storage; the actual authorization still comes from
/// the already-bound bearer. Only an approved public preview carries a URL.
public struct ReadingIntent: Codable, Equatable, Sendable {
    public let id: String
    public let acknowledgementID: String
    /// Nil for library rows and all existing unbound, immutable journal entries.
    public let publicationEdition: PublishedReadingEdition?
    public let ownerKey: String
    public let itemID: String?
    public let articleID: String?
    public let canonicalURL: String?
    public let contentVersion: Int?
    public let observedRevision: Int?
    public let desiredCompletion: Bool?
    public let archiveAfter: Bool
    public let duration: Int?
    public let occurredAt: Date
    // The first wire instant stays fixed across retries, restoration and formatter updates.
    // Older pending intents have no stamp and continue to use their original Date.
    let observationStamp: String?
    // A validated rejection ends this immutable status intent. A fresh
    // inventory must reconcile it before another user action can be queued.
    // Legacy rows lack these local-only keys and retain their original wire.
    public internal(set) var rejectedStatusID: String?
    public internal(set) var requiresReadEdition: Bool?
    public var isAwaitingStatusRefresh: Bool { rejectedStatusID != nil }

    /// Historical unbound status is local evidence of an old intent, not
    /// permission to send it under today's owner or content edition.
    public var isUnboundLegacyStatus: Bool {
        itemID != nil && desiredCompletion != nil && requiresReadEdition != true
    }


    public init?(
        ownerKey: String, itemID: String? = nil, articleID: String? = nil,
        canonicalURL: String? = nil, contentVersion: Int? = nil, observedRevision: Int? = nil,
        desiredCompletion: Bool? = nil, archiveAfter: Bool = false,
        duration: Int? = nil, occurredAt: Date = Date(), publicationEdition: PublishedReadingEdition? = nil
    ) {
        if let publicationEdition {
            guard let canonicalURL, publicationEdition.matches(canonicalURL) else { return nil }
        }
        guard !ownerKey.isEmpty, duration.map({ (15...86400).contains($0) }) ?? true,
              !archiveAfter || desiredCompletion == true,
              duration != nil || desiredCompletion != nil,
              duration == nil || desiredCompletion != false else { return nil }
        if let canonicalURL {
            guard itemID == nil, articleID == nil, observedRevision == nil,
                  duration != nil, !archiveAfter, let url = URL(string: canonicalURL),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
                  url.user == nil, url.password == nil else { return nil }
        } else {
            guard let itemID, UUID(uuidString: itemID) != nil,
                  let articleID, UUID(uuidString: articleID) != nil,
                  let contentVersion, contentVersion > 0, let observedRevision,
                  observedRevision >= 0, observedRevision < Int.max else { return nil }
        }
        self.id = UUID().uuidString.lowercased()
        self.acknowledgementID = UUID().uuidString.lowercased()
        self.publicationEdition = publicationEdition
        self.ownerKey = ownerKey
        self.itemID = itemID
        self.articleID = articleID
        self.canonicalURL = canonicalURL
        self.contentVersion = contentVersion
        self.observedRevision = observedRevision
        // Only newly created status commands carry edition authority. The
        // synthesized decoder leaves this nil for legacy immutable envelopes.
        self.requiresReadEdition = itemID != nil && desiredCompletion != nil ? true : nil
        self.desiredCompletion = desiredCompletion
        self.archiveAfter = archiveAfter
        self.duration = duration
        self.occurredAt = occurredAt
        self.observationStamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(occurredAt)
    }
}

public struct RecentReadEntry: Identifiable, Decodable, Equatable, Sendable {
    public let id: String
    public let articleID: String
    public let libraryItemID: String?
    public let title: String?
    public let canonicalURL: String?
    public let occurredAt: Date
    enum CodingKeys: String, CodingKey {
        case id, title
        case articleID = "article_id"
        case libraryItemID = "library_item_id"
        case canonicalURL = "canonical_url"
        case occurredAt = "occurred_at"
    }
}

public struct RecentReadPage: Decodable, Sendable {
    public let entityType: String
    public let cursor: Int64
    public let next: String?
    public let items: [RecentReadEntry]
    enum CodingKeys: String, CodingKey {
        case items
        case entityType = "entity_type"
        case cursor = "snapshot_cursor"
        case next = "next_page_token"
    }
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
    case unknown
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

public struct PodcastCueTiming: Codable, Equatable, Sendable {
    public let startMS: Int
    public let endMS: Int

    enum CodingKeys: String, CodingKey {
        case startMS = "start_ms"
        case endMS = "end_ms"
    }

    public init(startMS: Int, endMS: Int) {
        self.startMS = startMS
        self.endMS = endMS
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
    public let podcastCueTiming: PodcastCueTiming?
    public let tableData: MarkdownTableData?

    enum CodingKeys: String, CodingKey {
        case locatorID = "locator_id"
        case position
        case blockType = "block_type"
        case level
        case plainText = "plain_text"
        case mediaRef = "media_ref"
        case richSpans = "rich_spans"
        case podcastCueTiming = "podcast_cue_timing"
        case tableData = "media_meta"
    }

    public init(
        locatorID: String,
        position: Int,
        blockType: String,
        level: Int? = nil,
        plainText: String,
        mediaRef: String? = nil,
        richSpans: [RichSpan]? = nil,
        podcastCueTiming: PodcastCueTiming? = nil,
        tableData: MarkdownTableData? = nil
    ) {
        self.locatorID = locatorID
        self.position = position
        self.blockType = blockType
        self.level = level
        self.plainText = plainText
        self.mediaRef = mediaRef
        self.richSpans = richSpans
        self.podcastCueTiming = podcastCueTiming
        self.tableData = blockType == "table" ? tableData?.matching(plainText) : nil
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
        self.podcastCueTiming = try container.decodeIfPresent(PodcastCueTiming.self, forKey: .podcastCueTiming)
        self.tableData = blockType == "table"
            ? (try? container.decode(MarkdownTableData.self, forKey: .tableData))?.matching(plainText)
            : nil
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
    // Absence is explicit. Legacy nil, incomplete data and processing are
    // not proof that a cloud transcription is needed or permitted.
    public let transcriptStatus: String?
    public let generationAllowed: Bool?
    public let allowedSTTModelKeys: [String]?
    // Network observation only. It must not enter Codable output, document
    // projections or persisted library content, even while still unexpired.
    public let transcriptionOffer: FirstTranscriptOffer?
    private enum LiveOnly: String, CodingKey { case offer = "transcription_offer" }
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
        case transcriptStatus = "transcript_status"
        case generationAllowed = "generation_allowed"
        case allowedSTTModelKeys = "allowed_stt_model_keys"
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
        transcriptStatus: String? = nil,
        generationAllowed: Bool? = nil,
        allowedSTTModelKeys: [String]? = nil,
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
        self.transcriptStatus = transcriptStatus
        self.generationAllowed = generationAllowed
        self.allowedSTTModelKeys = allowedSTTModelKeys
        self.transcriptionOffer = nil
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
        self.transcriptStatus = try container.decodeIfPresent(String.self, forKey: .transcriptStatus)
        self.generationAllowed = try container.decodeIfPresent(Bool.self, forKey: .generationAllowed)
        self.allowedSTTModelKeys = try container.decodeIfPresent([String].self, forKey: .allowedSTTModelKeys)
        if transcriptStatus == "none", transcript == nil, generationAllowed == false,
           allowedSTTModelKeys == [] {
            let live = try decoder.container(keyedBy: LiveOnly.self)
            self.transcriptionOffer = try? live.decode(FirstTranscriptOffer.self, forKey: .offer)
        } else {
            self.transcriptionOffer = nil
        }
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
    public let audioEnclosureURL: String?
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
        case audioEnclosureURL = "audio_enclosure_url"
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
        audioEnclosureURL: String? = nil,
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
        self.audioEnclosureURL = audioEnclosureURL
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
        self.audioEnclosureURL = try container.decodeIfPresent(String.self, forKey: .audioEnclosureURL)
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
    public let readCompleted: Bool?
    public let readRevision: Int?
    public let savedVia: SavedVia
    public let importStatus: ImportStatus
    public let savedAt: Date
    public let article: ArticleSummaryDTO

    public private(set) var saveMode: String?
    public private(set) var guardedPublishedBody: Bool = false

    enum CodingKeys: String, CodingKey {
        case saveMode = "save_mode"
        case guardedPublishedBody = "guarded_published_body"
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
        case readCompleted = "is_completed"
        case readRevision = "read_revision"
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
        readCompleted: Bool? = nil,
        readRevision: Int? = nil,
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
        self.readCompleted = readCompleted
        self.readRevision = readRevision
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
        let completed = try container.decodeIfPresent(Bool.self, forKey: .readCompleted)
        let revision = try container.decodeIfPresent(Int.self, forKey: .readRevision)
        guard (completed == nil) == (revision == nil), (revision ?? 0) >= 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .readRevision, in: container, debugDescription: "Incomplete or invalid reading authority"
            )
        }
        self.readCompleted = completed
        self.readRevision = revision
        self.savedVia = try container.decode(SavedVia.self, forKey: .savedVia)
        self.importStatus = try container.decode(ImportStatus.self, forKey: .importStatus)
        self.savedAt = try container.decode(Date.self, forKey: .savedAt)
        self.article = try container.decode(ArticleSummaryDTO.self, forKey: .article)
        self.saveMode = try container.decodeIfPresent(String.self, forKey: .saveMode)
        self.guardedPublishedBody = try container.decodeIfPresent(Bool.self, forKey: .guardedPublishedBody) ?? false
        if saveMode == "link_only" && !isDiscoverLink {
            throw DecodingError.dataCorruptedError(
                forKey: .saveMode, in: container, debugDescription: "Invalid link-only bookmark"
            )
        }
        if guardedPublishedBody {
            let savedShell = importStatus == .fallback && article.accessState == .metadataOnly
            let saveReceipt = importStatus == .ready && article.accessState == .publicFull
            guard saveMode == nil, savedVia == .manual, readRevision != nil,
                  ![.podcast, .youtube, .pdf, .epub, .newsletter].contains(article.sourceType),
                  savedShell || saveReceipt else {
                throw DecodingError.dataCorruptedError(
                    forKey: .guardedPublishedBody, in: container, debugDescription: "Invalid guarded save"
                )
            }
        }
    }
}

public struct ImportResponseDTO: Codable, Equatable, Sendable {
    public let deduplicated: Bool
    public let importJobID: String?
    public let libraryItem: LibraryItemDTO
    public let importReceipt: ImportReceiptDTO?
    public let publicationVersion: String?

    public private(set) var saveMode: String?

    enum CodingKeys: String, CodingKey {
        case saveMode = "save_mode"
        case deduplicated
        case importJobID = "import_job_id"
        case libraryItem = "library_item"
        case importReceipt = "import_receipt"
        case publicationVersion = "publication_version"
    }

    public init(
        deduplicated: Bool, importJobID: String? = nil, libraryItem: LibraryItemDTO,
        importReceipt: ImportReceiptDTO? = nil, publicationVersion: String? = nil
    ) {
        self.deduplicated = deduplicated
        self.importJobID = importJobID
        self.libraryItem = libraryItem
        self.importReceipt = importReceipt
        self.publicationVersion = publicationVersion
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

    public private(set) var saveMode: String?
    public private(set) var publicationVersion: String?
    public private(set) var canonicalURL: String?

    enum CodingKeys: String, CodingKey {
        case saveMode = "save_mode"
        case publicationVersion = "publication_version"
        case canonicalURL = "canonical_url"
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

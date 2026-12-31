import Foundation
import GRDB

public enum ReaderPodDatabaseError: Error, Equatable, Sendable {
    case appGroupContainerUnavailable(identifier: String)
    case itemNotFound(id: String)
    case invalidStateTransition(String)
}

public struct LocalLibraryRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable, Identifiable {
    public static let databaseTableName = "local_library_items"

    public var id: String
    public var articleID: String
    public var sourceType: String
    public var canonicalURL: String
    public var sourceDomain: String
    public var title: String
    public var authorsText: String
    public var state: String
    public var queueOrder: Double
    public var isPinned: Bool
    public var isFavorite: Bool
    public var tagsText: String
    public var tagsJSON: String
    public var note: String
    public var accessState: String
    public var fallbackReason: String?
    public var progressLocatorID: String?
    public var progressRatio: Double
    public var savedVia: String
    public var importStatus: String
    public var wordCount: Int
    public var durationSeconds: Int?
    public var detectedLanguage: String
    public var contentVersion: Int
    public var bodyCompleteness: String
    public var publishedAt: Date?
    public var savedAt: Date
    public var archivedAt: Date?
    public var cachedContentText: String

    public init(
        id: String,
        articleID: String,
        sourceType: String = "web",
        canonicalURL: String,
        sourceDomain: String = "",
        title: String,
        authorsText: String = "",
        state: String = "queue",
        queueOrder: Double = 0,
        isPinned: Bool = false,
        isFavorite: Bool = false,
        tagsText: String = "",
        tagsJSON: String? = nil,
        note: String = "",
        accessState: String = "public_full",
        fallbackReason: String? = nil,
        progressLocatorID: String? = nil,
        progressRatio: Double = 0,
        savedVia: String = "manual",
        importStatus: String = "ready",
        wordCount: Int = 0,
        durationSeconds: Int? = nil,
        detectedLanguage: String = "en",
        contentVersion: Int = 1,
        bodyCompleteness: String? = nil,
        publishedAt: Date? = nil,
        savedAt: Date = Date(),
        archivedAt: Date? = nil,
        cachedContentText: String = ""
    ) {
        self.id = id
        self.articleID = articleID
        self.sourceType = sourceType
        self.canonicalURL = canonicalURL
        self.sourceDomain = sourceDomain
        self.title = title
        self.authorsText = authorsText
        self.state = state
        self.queueOrder = queueOrder
        self.isPinned = isPinned
        self.isFavorite = isFavorite

        if let tagsJSON {
            self.tagsJSON = tagsJSON
            if tagsText.isEmpty, let decoded = Self.decodeTagsJSON(tagsJSON) {
                self.tagsText = decoded.joined(separator: " ")
            } else {
                self.tagsText = tagsText
            }
        } else {
            let normalizedTags = Self.normalizeTags(
                tagsText.split(whereSeparator: \.isWhitespace).map(String.init)
            )
            self.tagsJSON = Self.encodeTagsJSON(normalizedTags)
            self.tagsText = tagsText
        }

        self.note = note
        self.accessState = accessState
        self.fallbackReason = fallbackReason
        self.progressLocatorID = progressLocatorID
        self.progressRatio = min(max(progressRatio, 0), 1)
        self.savedVia = savedVia
        self.importStatus = importStatus
        self.wordCount = wordCount
        self.durationSeconds = durationSeconds
        self.detectedLanguage = detectedLanguage
        self.contentVersion = contentVersion
        if let bodyCompleteness, !bodyCompleteness.isEmpty {
            self.bodyCompleteness = bodyCompleteness
        } else if accessState == AccessState.paywallPreview.rawValue {
            self.bodyCompleteness = BodyCompleteness.partial.rawValue
        } else if importStatus == "queued" {
            self.bodyCompleteness = BodyCompleteness.empty.rawValue
        } else if savedVia == SavedVia.rss.rawValue && wordCount < 120 {
            self.bodyCompleteness = BodyCompleteness.summaryOnly.rawValue
        } else if importStatus == "ready" && (accessState == AccessState.publicFull.rawValue || accessState == AccessState.authorizedFull.rawValue) {
            self.bodyCompleteness = BodyCompleteness.full.rawValue
        } else {
            self.bodyCompleteness = BodyCompleteness.unknown.rawValue
        }
        self.publishedAt = publishedAt
        self.savedAt = savedAt
        self.archivedAt = archivedAt
        self.cachedContentText = cachedContentText
    }

    public init(from dto: LibraryItemDTO, cachedContentText: String = "") {
        let normalizedTags = Self.normalizeTags(dto.tags)
        let inferredCompleteness: BodyCompleteness = {
            if dto.article.accessState == .paywallPreview { return .partial }
            if dto.importStatus == .queued { return .empty }
            if dto.savedVia == .rss && dto.article.wordCount < 120 { return .summaryOnly }
            if dto.importStatus == .ready && (dto.article.accessState == .publicFull || dto.article.accessState == .authorizedFull) {
                return .full
            }
            return .unknown
        }()
        self.init(
            id: dto.id,
            articleID: dto.articleID,
            sourceType: dto.article.sourceType.rawValue,
            canonicalURL: dto.article.canonicalURL,
            sourceDomain: dto.article.sourceDomain,
            title: dto.article.title,
            authorsText: dto.article.authors.joined(separator: ", "),
            state: dto.state.rawValue,
            queueOrder: dto.queueOrder,
            isPinned: dto.isPinned,
            isFavorite: dto.isFavorite,
            tagsText: normalizedTags.joined(separator: " "),
            tagsJSON: Self.encodeTagsJSON(normalizedTags),
            note: dto.note,
            accessState: dto.article.accessState.rawValue,
            fallbackReason: dto.article.fallbackReason,
            progressLocatorID: dto.progressLocatorID,
            progressRatio: dto.progressRatio,
            savedVia: dto.savedVia.rawValue,
            importStatus: dto.importStatus.rawValue,
            wordCount: dto.article.wordCount,
            durationSeconds: dto.article.durationSeconds,
            detectedLanguage: dto.article.detectedLanguage,
            contentVersion: dto.article.contentVersion,
            bodyCompleteness: inferredCompleteness.rawValue,
            publishedAt: dto.article.publishedAt,
            savedAt: dto.savedAt,
            archivedAt: dto.state == .archive ? Date() : nil,
            cachedContentText: cachedContentText
        )
    }

    public var tags: [String] {
        get {
            if let decoded = Self.decodeTagsJSON(tagsJSON), !decoded.isEmpty {
                return decoded
            }
            return Self.normalizeTags(
                tagsText.split(whereSeparator: \.isWhitespace).map(String.init)
            )
        }
        set {
            let normalized = Self.normalizeTags(newValue)
            tagsJSON = Self.encodeTagsJSON(normalized)
            tagsText = normalized.joined(separator: " ")
        }
    }

    public var libraryState: LibraryState {
        get { LibraryState(rawValue: state) ?? .queue }
        set { state = newValue.rawValue }
    }

    public var estimatedMinutes: Int {
        if let durationSeconds, durationSeconds > 0 {
            return max(1, Int(ceil(Double(durationSeconds) / 60.0)))
        }
        guard wordCount > 0 else { return 0 }
        return max(1, Int(ceil(Double(wordCount) / 220.0)))
    }

    public static func normalizeTags(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for tag in raw {
            let cleaned = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleaned.isEmpty, !seen.contains(cleaned) else { continue }
            seen.insert(cleaned)
            result.append(cleaned)
        }
        return result
    }

    public static func encodeTagsJSON(_ tags: [String]) -> String {
        guard let data = try? JSONEncoder().encode(tags),
              let str = String(data: data, encoding: .utf8)
        else {
            return "[]"
        }
        return str
    }

    public static func decodeTagsJSON(_ json: String) -> [String]? {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data)
        else {
            return nil
        }
        return decoded
    }
}

public struct LocalContentBlockRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "local_content_blocks"

    public var articleID: String
    public var locatorID: String
    public var position: Int
    public var blockType: String
    public var level: Int?
    public var plainText: String
    public var richSpansJSON: String
    public var mediaRef: String?
    public var localMediaPath: String?

    public init(
        articleID: String,
        locatorID: String,
        position: Int,
        blockType: String,
        level: Int? = nil,
        plainText: String,
        richSpansJSON: String = "[]",
        mediaRef: String? = nil,
        localMediaPath: String? = nil
    ) {
        self.articleID = articleID
        self.locatorID = locatorID
        self.position = position
        self.blockType = blockType
        self.level = level
        self.plainText = plainText
        self.richSpansJSON = richSpansJSON
        self.mediaRef = mediaRef
        self.localMediaPath = localMediaPath
    }

    public init(
        articleID: String,
        block: ContentBlock,
        richSpansJSON: String? = nil,
        localMediaPath: String? = nil
    ) {
        let resolvedSpansJSON: String
        if let richSpansJSON {
            resolvedSpansJSON = richSpansJSON
        } else if let spans = block.richSpans, !spans.isEmpty,
                  let data = try? JSONEncoder().encode(spans),
                  let json = String(data: data, encoding: .utf8) {
            resolvedSpansJSON = json
        } else {
            resolvedSpansJSON = "[]"
        }
        self.init(
            articleID: articleID,
            locatorID: block.locatorID,
            position: block.position,
            blockType: block.blockType,
            level: block.level,
            plainText: block.plainText,
            richSpansJSON: resolvedSpansJSON,
            mediaRef: block.mediaRef,
            localMediaPath: localMediaPath
        )
    }

    public func toContentBlock() -> ContentBlock {
        let decodedSpans: [RichSpan]?
        if richSpansJSON != "[]",
           !richSpansJSON.isEmpty,
           let data = richSpansJSON.data(using: .utf8),
           let spans = try? JSONDecoder().decode([RichSpan].self, from: data),
           !spans.isEmpty {
            decodedSpans = spans
        } else {
            decodedSpans = nil
        }
        return ContentBlock(
            locatorID: locatorID,
            position: position,
            blockType: blockType,
            level: level,
            plainText: plainText,
            mediaRef: mediaRef,
            richSpans: decodedSpans
        )
    }
}

public struct LocalArticleDocumentRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "local_article_documents"

    public var articleID: String
    public var contentVersion: Int
    public var contentFormat: String
    public var markdownBody: String?
    public var contentSha256: String?
    public var sidecarJSON: String?
    public var updatedAt: Date

    public init(
        articleID: String,
        contentVersion: Int = 1,
        contentFormat: String = "json_v1",
        markdownBody: String? = nil,
        contentSha256: String? = nil,
        sidecarJSON: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.articleID = articleID
        self.contentVersion = contentVersion
        self.contentFormat = contentFormat
        self.markdownBody = markdownBody
        self.contentSha256 = contentSha256
        self.sidecarJSON = sidecarJSON
        self.updatedAt = updatedAt
    }

    public func decodedSidecar() -> MarkdownSidecar? {
        guard let sidecarJSON,
              !sidecarJSON.isEmpty,
              let data = sidecarJSON.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(MarkdownSidecar.self, from: data)
    }

    public static func encodeSidecar(_ sidecar: MarkdownSidecar?) -> String? {
        guard let sidecar,
              let data = try? JSONEncoder().encode(sidecar) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}

public struct LocalTranscriptSegmentRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "local_transcript_segments"

    public var articleID: String
    public var locatorID: String
    public var position: Int
    public var startMS: Int
    public var endMS: Int
    public var speaker: String?
    public var text: String

    public init(
        articleID: String,
        locatorID: String,
        position: Int,
        startMS: Int,
        endMS: Int,
        speaker: String? = nil,
        text: String
    ) {
        self.articleID = articleID
        self.locatorID = locatorID
        self.position = position
        self.startMS = startMS
        self.endMS = endMS
        self.speaker = speaker
        self.text = text
    }

    public init(articleID: String, position: Int, segment: TranscriptSegment) {
        self.init(
            articleID: articleID,
            locatorID: segment.locatorID,
            position: position,
            startMS: segment.startMS,
            endMS: segment.endMS,
            speaker: segment.speaker,
            text: segment.text
        )
    }

    public func toTranscriptSegment() -> TranscriptSegment {
        TranscriptSegment(
            locatorID: locatorID,
            startMS: startMS,
            endMS: endMS,
            speaker: speaker,
            text: text
        )
    }
}

public struct PendingImportRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable, Identifiable {
    public static let databaseTableName = "pending_import_queue"

    public var id: String { idempotencyKey }
    public var idempotencyKey: String
    public var submittedURL: String
    public var savedVia: String
    public var tagsJSON: String
    public var note: String
    public var xSaveMode: String?
    public var isFavorite: Bool
    public var isArchived: Bool
    public var createdAt: Date
    public var retryCount: Int
    public var lastError: String?

    public init(
        idempotencyKey: String,
        submittedURL: String,
        savedVia: String = SavedVia.shareExtension.rawValue,
        tags: [String] = [],
        note: String = "",
        xSaveMode: String? = nil,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        createdAt: Date = Date(),
        retryCount: Int = 0,
        lastError: String? = nil
    ) {
        self.idempotencyKey = idempotencyKey
        self.submittedURL = submittedURL
        self.savedVia = savedVia
        self.tagsJSON = LocalLibraryRecord.encodeTagsJSON(LocalLibraryRecord.normalizeTags(tags))
        self.note = note
        self.xSaveMode = xSaveMode
        self.isFavorite = isFavorite
        self.isArchived = isArchived
        self.createdAt = createdAt
        self.retryCount = retryCount
        self.lastError = lastError
    }

    public var tags: [String] {
        LocalLibraryRecord.decodeTagsJSON(tagsJSON) ?? []
    }
}

/// GRDB persistence record for followed RSS/Atom/RSSHub feed subscriptions (Spec 011 / D3).
public struct FeedSubscriptionRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable, Identifiable {
    public static let databaseTableName = "local_feed_subscriptions"

    public var id: String
    public var feedURL: String
    public var title: String
    public var siteDomain: String
    public var status: String
    public var lastErrorCode: String?
    public var consecutiveFailures: Int
    public var unreadInboxCount: Int
    public var sourceKind: String
    public var authorID: String?
    public var feedID: String
    public var authorAvatarURL: String?
    public var feedSourceID: String?
    public var siteURL: String?
    public var routeKind: String?
    public var pollCadenceTier: String?
    public var pollIntervalMinutes: Int?
    public var lastPolledAt: Date?
    public var nextPollAt: Date?

    public init(
        id: String,
        feedURL: String,
        title: String,
        siteDomain: String,
        status: String = "active",
        lastErrorCode: String? = nil,
        consecutiveFailures: Int = 0,
        unreadInboxCount: Int = 0,
        sourceKind: String = "feed",
        authorID: String? = nil,
        feedID: String = "",
        authorAvatarURL: String? = nil,
        feedSourceID: String? = nil,
        siteURL: String? = nil,
        routeKind: String? = nil,
        pollCadenceTier: String? = nil,
        pollIntervalMinutes: Int? = nil,
        lastPolledAt: Date? = nil,
        nextPollAt: Date? = nil
    ) {
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.siteDomain = siteDomain
        self.status = status
        self.lastErrorCode = lastErrorCode
        self.consecutiveFailures = max(0, consecutiveFailures)
        self.unreadInboxCount = max(0, unreadInboxCount)
        self.sourceKind = sourceKind
        self.authorID = authorID
        self.feedID = feedID
        self.authorAvatarURL = authorAvatarURL
        self.feedSourceID = feedSourceID
        self.siteURL = siteURL
        self.routeKind = routeKind
        self.pollCadenceTier = pollCadenceTier
        self.pollIntervalMinutes = pollIntervalMinutes
        self.lastPolledAt = lastPolledAt
        self.nextPollAt = nextPollAt
    }
}

public final class ReaderPodDatabase: Sendable {
    public let dbWriter: any DatabaseWriter

    public init(dbWriter: any DatabaseWriter) throws {
        self.dbWriter = dbWriter
        try Self.migrator.migrate(dbWriter)
    }

    public static func inMemory() throws -> ReaderPodDatabase {
        try ReaderPodDatabase(dbWriter: DatabaseQueue())
    }

    /// Opens a WAL-mode SQLite `DatabasePool` at an explicit filesystem path.
    /// Safe for concurrent reads/writes across processes (Main App + Share Extension).
    public static func atPath(_ path: String) throws -> ReaderPodDatabase {
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(5.0)
        config.prepareDatabase { db in
            if !db.configuration.readonly {
                try db.execute(sql: "PRAGMA synchronous = NORMAL")
            }
        }

        let pool = try DatabasePool(path: path, configuration: config)
        return try ReaderPodDatabase(dbWriter: pool)
    }

    /// Opens the shared App Group SQLite WAL database for Main App + Share Extension concurrency.
    public static func appGroup(
        identifier: String,
        filename: String = "readerpod.sqlite",
        containerURLProvider: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    ) throws -> ReaderPodDatabase {
        guard let containerURL = containerURLProvider(identifier) else {
            throw ReaderPodDatabaseError.appGroupContainerUnavailable(identifier: identifier)
        }
        let dbURL = containerURL
            .appendingPathComponent("Database", isDirectory: true)
            .appendingPathComponent(filename, isDirectory: false)
        return try atPath(dbURL.path)
    }

    public static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_initial_library_and_fts5") { db in
            try db.create(table: "local_library_items") { t in
                t.primaryKey("id", .text)
                t.column("articleID", .text).notNull().indexed()
                t.column("sourceType", .text).notNull()
                t.column("canonicalURL", .text).notNull()
                t.column("title", .text).notNull()
                t.column("authorsText", .text).notNull().defaults(to: "")
                t.column("state", .text).notNull().indexed()
                t.column("queueOrder", .double).notNull().defaults(to: 0)
                t.column("isPinned", .boolean).notNull().defaults(to: false)
                t.column("isFavorite", .boolean).notNull().defaults(to: false)
                t.column("tagsText", .text).notNull().defaults(to: "")
                t.column("note", .text).notNull().defaults(to: "")
                t.column("accessState", .text).notNull().defaults(to: "public_full")
                t.column("progressLocatorID", .text)
                t.column("progressRatio", .double).notNull().defaults(to: 0)
            }

            try db.create(table: "pending_import_queue") { t in
                t.primaryKey("idempotencyKey", .text)
                t.column("submittedURL", .text).notNull()
                t.column("tagsJSON", .text).notNull().defaults(to: "[]")
                t.column("note", .text).notNull().defaults(to: "")
                t.column("xSaveMode", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("retryCount", .integer).notNull().defaults(to: 0)
            }

            try db.create(virtualTable: "local_search_fts", using: FTS5()) { t in
                t.synchronize(withTable: "local_library_items")
                t.column("title")
                t.column("authorsText")
                t.column("tagsText")
                t.column("note")
            }
        }

        migrator.registerMigration("v2_content_blocks_transcripts_and_fts5") { db in
            try db.alter(table: "local_library_items") { t in
                t.add(column: "sourceDomain", .text).notNull().defaults(to: "")
                t.add(column: "tagsJSON", .text).notNull().defaults(to: "[]")
                t.add(column: "fallbackReason", .text)
                t.add(column: "savedVia", .text).notNull().defaults(to: "manual")
                t.add(column: "importStatus", .text).notNull().defaults(to: "ready")
                t.add(column: "wordCount", .integer).notNull().defaults(to: 0)
                t.add(column: "durationSeconds", .integer)
                t.add(column: "detectedLanguage", .text).notNull().defaults(to: "en")
                t.add(column: "contentVersion", .integer).notNull().defaults(to: 1)
                t.add(column: "publishedAt", .datetime)
                t.add(column: "savedAt", .datetime).notNull().defaults(to: "1970-01-01 00:00:00")
                t.add(column: "archivedAt", .datetime)
                t.add(column: "cachedContentText", .text).notNull().defaults(to: "")
            }
            try db.execute(
                sql: "UPDATE local_library_items SET savedAt = CURRENT_TIMESTAMP WHERE savedAt = '1970-01-01 00:00:00'"
            )

            try db.alter(table: "pending_import_queue") { t in
                t.add(column: "savedVia", .text).notNull().defaults(to: "share_extension")
                t.add(column: "lastError", .text)
            }

            try db.create(table: "local_content_blocks") { t in
                t.column("articleID", .text).notNull().indexed()
                t.column("locatorID", .text).notNull()
                t.column("position", .integer).notNull()
                t.column("blockType", .text).notNull()
                t.column("level", .integer)
                t.column("plainText", .text).notNull()
                t.column("richSpansJSON", .text).notNull().defaults(to: "[]")
                t.column("mediaRef", .text)
                t.column("localMediaPath", .text)
                t.primaryKey(["articleID", "locatorID"])
            }
            try db.create(
                index: "idx_local_content_blocks_article_position",
                on: "local_content_blocks",
                columns: ["articleID", "position"]
            )

            try db.create(table: "local_transcript_segments") { t in
                t.column("articleID", .text).notNull().indexed()
                t.column("locatorID", .text).notNull()
                t.column("position", .integer).notNull()
                t.column("startMS", .integer).notNull()
                t.column("endMS", .integer).notNull()
                t.column("speaker", .text)
                t.column("text", .text).notNull()
                t.primaryKey(["articleID", "locatorID"])
            }
            try db.create(
                index: "idx_local_transcript_segments_article_position",
                on: "local_transcript_segments",
                columns: ["articleID", "position"]
            )

            // Rebuild local_search_fts to include cachedContentText (blocks + transcripts)
            try db.dropFTS5SynchronizationTriggers(forTable: "local_search_fts")
            try db.drop(table: "local_search_fts")
            try db.create(virtualTable: "local_search_fts", using: FTS5()) { t in
                t.synchronize(withTable: "local_library_items")
                t.column("title")
                t.column("authorsText")
                t.column("tagsText")
                t.column("note")
                t.column("cachedContentText")
            }
            try db.execute(sql: "INSERT INTO local_search_fts(local_search_fts) VALUES('rebuild')")
        }

        migrator.registerMigration("v2_highlights_translations_sync") { db in
            try db.create(table: "local_highlights") { t in
                t.primaryKey("id", .text)
                t.column("libraryItemID", .text).notNull().indexed()
                t.column("articleID", .text).notNull().indexed()
                t.column("contentVersion", .integer).notNull().defaults(to: 1)
                t.column("kind", .text).notNull().defaults(to: "highlight")
                t.column("startLocatorID", .text).notNull()
                t.column("endLocatorID", .text).notNull()
                t.column("startOffset", .integer).notNull().defaults(to: 0)
                t.column("endOffset", .integer).notNull().defaults(to: 0)
                t.column("quotedText", .text).notNull().defaults(to: "")
                t.column("noteBody", .text).notNull().defaults(to: "")
                t.column("color", .text).notNull().defaults(to: "yellow")
                t.column("viewLanguage", .text).notNull().defaults(to: "en")
                t.column("viewMode", .text).notNull().defaults(to: "original")
                t.column("version", .integer).notNull().defaults(to: 1)
                t.column("hasConflict", .boolean).notNull().defaults(to: false)
                t.column("syncStatus", .text).notNull().defaults(to: "pending_upsert")
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("deletedAt", .datetime)
            }
            try db.create(
                index: "idx_local_highlights_item_locator",
                on: "local_highlights",
                columns: ["libraryItemID", "startLocatorID"]
            )
            try db.create(
                index: "idx_local_highlights_article_updated",
                on: "local_highlights",
                columns: ["articleID", "updatedAt"]
            )

            try db.create(table: "local_translations") { t in
                t.column("articleID", .text).notNull()
                t.column("contentVersion", .integer).notNull()
                t.column("targetLanguage", .text).notNull()
                t.column("locatorID", .text).notNull()
                t.column("segmentIndex", .integer).notNull().defaults(to: 0)
                t.column("status", .text).notNull().defaults(to: "pending")
                t.column("isPassthrough", .boolean).notNull().defaults(to: false)
                t.column("translatedText", .text)
                t.column("translatedRichSpansJSON", .text).notNull().defaults(to: "[]")
                t.column("updatedAt", .datetime).notNull()
                t.primaryKey(["articleID", "contentVersion", "targetLanguage", "locatorID"])
            }
            try db.create(
                index: "idx_local_translations_article_lang_segment",
                on: "local_translations",
                columns: ["articleID", "targetLanguage", "segmentIndex"]
            )

            try db.create(table: "local_sync_cursor") { t in
                t.primaryKey("id", .text)
                t.column("deviceID", .text).notNull()
                t.column("lastSyncedCursor", .integer).notNull().defaults(to: 0)
                t.column("minValidCursor", .integer).notNull().defaults(to: 0)
                t.column("resyncRequired", .boolean).notNull().defaults(to: false)
                t.column("lastSyncedAt", .datetime)
                t.column("updatedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v4_pending_import_flags") { db in
            try db.alter(table: "pending_import_queue") { t in
                t.add(column: "isFavorite", .boolean).notNull().defaults(to: false)
                t.add(column: "isArchived", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v5_markdown_content_cache") { db in
            try db.create(table: "local_article_documents") { t in
                t.primaryKey("articleID", .text)
                t.column("contentVersion", .integer).notNull().defaults(to: 1)
                t.column("contentFormat", .text).notNull().defaults(to: "json_v1")
                t.column("markdownBody", .text)
                t.column("contentSha256", .text)
                t.column("sidecarJSON", .text)
                t.column("updatedAt", .datetime).notNull()
            }
        }
        migrator.registerMigration("v6_highlight_anchor_context") { db in
            try db.alter(table: "local_highlights") { t in
                t.add(column: "prefixContext", .text)
                t.add(column: "suffixContext", .text)
                t.add(column: "track", .text).notNull().defaults(to: "original")
                t.add(column: "presentationStyle", .text).notNull().defaults(to: "highlight")
            }
        }
        migrator.registerMigration("v7_body_completeness") { db in
            try db.alter(table: "local_library_items") { t in
                t.add(column: "bodyCompleteness", .text).notNull().defaults(to: "unknown")
            }
            try db.execute(sql: """
                UPDATE local_library_items
                SET bodyCompleteness = CASE
                    WHEN accessState = 'paywall_preview' THEN 'partial'
                    WHEN importStatus = 'queued' THEN 'empty'
                    WHEN savedVia = 'rss' AND length(cachedContentText) < 320 THEN 'summary_only'
                    WHEN importStatus = 'ready' AND (length(cachedContentText) >= 400 OR wordCount >= 120) THEN 'full'
                    WHEN length(cachedContentText) > 0 THEN 'summary_only'
                    ELSE 'unknown'
                END
                """)
        }
        migrator.registerMigration("v8_notebook_highlights") { db in
            try db.create(table: "highlights") { t in
                t.primaryKey("id", .text)
                t.column("article_id", .text).notNull()
                t.column("locator_id", .text).notNull()
                t.column("quote", .text).notNull().defaults(to: "")
                t.column("note", .text).notNull().defaults(to: "")
                t.column("color", .text).notNull().defaults(to: "yellow")
                t.column("created_at", .datetime).notNull()
                t.column("updated_at", .datetime).notNull()
                t.column("utf16_start", .integer)
                t.column("utf16_end", .integer)
                t.column("is_deleted", .boolean).notNull().defaults(to: false)
                t.column("item_id", .text).notNull().defaults(to: "")
                t.column("article_title", .text).notNull().defaults(to: "")
                t.column("source_domain", .text).notNull().defaults(to: "")
                t.column("prefix_context", .text)
                t.column("suffix_context", .text)
                t.column("track", .text)
                t.column("content_version", .integer).notNull().defaults(to: 1)
                t.column("presentation_style", .text).notNull().defaults(to: "highlight")
                t.column("view_language", .text).notNull().defaults(to: "en")
            }
            try db.create(
                index: "idx_highlights_article_deleted_created",
                on: "highlights",
                columns: ["article_id", "is_deleted", "created_at"]
            )
            try db.create(
                index: "idx_highlights_article_locator",
                on: "highlights",
                columns: ["article_id", "locator_id"]
            )
            try db.create(
                index: "idx_highlights_deleted_created",
                on: "highlights",
                columns: ["is_deleted", "created_at"]
            )
            try db.create(
                index: "idx_highlights_item_deleted",
                on: "highlights",
                columns: ["item_id", "is_deleted"]
            )

            // Backfill any pre-existing legacy local_highlights rows losslessly into highlights.
            try db.execute(sql: """
                INSERT OR IGNORE INTO highlights (
                    id, article_id, locator_id, quote, note, color,
                    created_at, updated_at, utf16_start, utf16_end, is_deleted,
                    item_id, article_title, source_domain,
                    prefix_context, suffix_context, track, content_version,
                    presentation_style, view_language
                )
                SELECT
                    id,
                    articleID,
                    startLocatorID,
                    quotedText,
                    noteBody,
                    color,
                    createdAt,
                    updatedAt,
                    CASE WHEN endOffset > startOffset THEN startOffset ELSE NULL END,
                    CASE WHEN endOffset > startOffset THEN endOffset ELSE NULL END,
                    CASE WHEN deletedAt IS NOT NULL THEN 1 ELSE 0 END,
                    libraryItemID,
                    '',
                    '',
                    prefixContext,
                    suffixContext,
                    track,
                    contentVersion,
                    presentationStyle,
                    viewLanguage
                FROM local_highlights
                """)
        }
        migrator.registerMigration("v9_article_reading_state") { db in
            try db.create(table: "local_article_reading_state") { t in
                t.primaryKey("articleKey", .text)
                t.column("languageMode", .text)
                t.column("targetLanguage", .text)
                t.column("progressLocatorID", .text)
                t.column("progressRatio", .double).notNull().defaults(to: 0)
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(
                index: "idx_local_article_reading_state_updated_at",
                on: "local_article_reading_state",
                columns: ["updatedAt"]
            )
        }
        migrator.registerMigration("v10_feed_subscriptions") { db in
            try db.create(table: "local_feed_subscriptions") { t in
                t.primaryKey("id", .text)
                t.column("feedURL", .text).notNull().indexed()
                t.column("title", .text).notNull()
                t.column("siteDomain", .text).notNull().defaults(to: "")
                t.column("status", .text).notNull().defaults(to: "active")
                t.column("lastErrorCode", .text)
                t.column("consecutiveFailures", .integer).notNull().defaults(to: 0)
                t.column("unreadInboxCount", .integer).notNull().defaults(to: 0)
                t.column("sourceKind", .text).notNull().defaults(to: "feed")
                t.column("authorID", .text)
                t.column("feedID", .text).notNull().defaults(to: "")
                t.column("authorAvatarURL", .text)
            }
        }
        migrator.registerMigration("v11_feed_subscription_cloud_sync_metadata") { db in
            try db.alter(table: "local_feed_subscriptions") { t in
                t.add(column: "feedSourceID", .text)
                t.add(column: "siteURL", .text)
                t.add(column: "routeKind", .text)
                t.add(column: "pollCadenceTier", .text)
                t.add(column: "pollIntervalMinutes", .integer)
                t.add(column: "lastPolledAt", .datetime)
                t.add(column: "nextPollAt", .datetime)
            }
            try db.create(
                index: "idx_local_feed_subscriptions_source_id",
                on: "local_feed_subscriptions",
                columns: ["feedSourceID"]
            )
        }
        migrator.registerMigration("v12_provisional_local_items") { db in
            try db.create(table: "provisional_local_item_ids", ifNotExists: true) { t in
                t.primaryKey("itemID", .text)
            }
        }
        return migrator
    }

    public func containsLibraryURL(_ rawURL: String) throws -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = Self.canonicalizeTrackingFreeURL(trimmed)
        return try dbWriter.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM local_library_items WHERE canonicalURL = ? OR canonicalURL = ?",
                arguments: [canonical, trimmed]
            ).map { $0 > 0 } ?? false
        }
    }

    public func fetchAllDistinctTags() throws -> [String] {
        try dbWriter.read { db in
            let rows = try String.fetchAll(db, sql: "SELECT tagsJSON FROM local_library_items WHERE tagsJSON != '[]'")
            var tagSet = Set<String>()
            for json in rows {
                for tag in LocalLibraryRecord.decodeTagsJSON(json) ?? [] {
                    let clean = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !clean.isEmpty { tagSet.insert(clean) }
                }
            }
            return tagSet.sorted()
        }
    }

    private static func canonicalizeTrackingFreeURL(_ raw: String) -> String {
        guard var components = URLComponents(string: raw) else { return raw }
        components.fragment = nil
        if let items = components.queryItems {
            let filtered = items.filter { item in
                let lower = item.name.lowercased()
                return !lower.hasPrefix("utm_") && lower != "fbclid" && lower != "gclid" && lower != "mc_cid" && lower != "mc_eid"
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        return components.url?.absoluteString ?? raw
    }

    // MARK: - Library Items

    public func upsert(_ item: LocalLibraryRecord) throws {
        try dbWriter.write { db in
            var record = item
            if record.cachedContentText.isEmpty {
                record.cachedContentText = try Self.aggregateCachedText(db: db, articleID: record.articleID)
            }
            try record.save(db)
        }
    }

    public func fetchItem(id: String) throws -> LocalLibraryRecord? {
        try dbWriter.read { db in
            try LocalLibraryRecord.fetchOne(db, key: id)
        }
    }

    // MARK: - Content Blocks & Transcript Segments

    public func saveContentBlocks(
        articleID: String,
        blocks: [ContentBlock],
        localMediaPaths: [String: String] = [:]
    ) throws {
        try dbWriter.write { db in
            try Self.replaceContentBlocks(db, articleID: articleID, blocks: blocks, localMediaPaths: localMediaPaths)
        }
    }

    /// Keep the cached body and the version used to decide freshness in one transaction.
    public func saveLibraryEdition(
        _ item: LocalLibraryRecord,
        blocks: [ContentBlock],
        document: LocalArticleDocumentRecord?
    ) throws {
        try dbWriter.write { db in
            try item.save(db)
            if let document {
                try document.save(db)
            } else {
                _ = try LocalArticleDocumentRecord.deleteOne(db, key: item.articleID)
            }
            try Self.replaceContentBlocks(db, articleID: item.articleID, blocks: blocks, localMediaPaths: [:])
        }
    }

    private static func replaceContentBlocks(
        _ db: Database, articleID: String, blocks: [ContentBlock], localMediaPaths: [String: String]
    ) throws {
        try db.execute(sql: "DELETE FROM local_content_blocks WHERE articleID = ?", arguments: [articleID])
        for block in blocks {
            let record = LocalContentBlockRecord(
                articleID: articleID, block: block, localMediaPath: localMediaPaths[block.locatorID]
            )
            try record.insert(db)
        }
        try refreshCachedContentText(db: db, articleID: articleID)
    }

    public func fetchContentBlocks(articleID: String) throws -> [ContentBlock] {
        try dbWriter.read { db in
            let records = try LocalContentBlockRecord.fetchAll(
                db,
                sql: "SELECT * FROM local_content_blocks WHERE articleID = ? ORDER BY position ASC",
                arguments: [articleID]
            )
            return records.map { $0.toContentBlock() }
        }
    }

    public func saveTranscriptSegments(articleID: String, segments: [TranscriptSegment]) throws {
        try dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM local_transcript_segments WHERE articleID = ?",
                arguments: [articleID]
            )
            for (index, segment) in segments.enumerated() {
                let record = LocalTranscriptSegmentRecord(
                    articleID: articleID,
                    position: index,
                    segment: segment
                )
                try record.insert(db)
            }
            try Self.refreshCachedContentText(db: db, articleID: articleID)
        }
    }

    public func fetchTranscriptSegments(articleID: String) throws -> [TranscriptSegment] {
        try dbWriter.read { db in
            let records = try LocalTranscriptSegmentRecord.fetchAll(
                db,
                sql: "SELECT * FROM local_transcript_segments WHERE articleID = ? ORDER BY position ASC, startMS ASC",
                arguments: [articleID]
            )
            return records.map { $0.toTranscriptSegment() }
        }
    }

    // MARK: - Canonical Markdown Content Cache (v5)

    public func saveArticleDocument(_ document: LocalArticleDocumentRecord) throws {
        try dbWriter.write { db in
            try document.save(db)
        }
    }

    public func saveArticleDocument(
        articleID: String,
        contentVersion: Int,
        contentFormat: String,
        markdownBody: String?,
        contentSha256: String?,
        sidecar: MarkdownSidecar?
    ) throws {
        let record = LocalArticleDocumentRecord(
            articleID: articleID,
            contentVersion: contentVersion,
            contentFormat: contentFormat,
            markdownBody: markdownBody,
            contentSha256: contentSha256,
            sidecarJSON: LocalArticleDocumentRecord.encodeSidecar(sidecar),
            updatedAt: Date()
        )
        try saveArticleDocument(record)
    }

    public func fetchArticleDocument(articleID: String) throws -> LocalArticleDocumentRecord? {
        try dbWriter.read { db in
            try LocalArticleDocumentRecord.fetchOne(db, key: articleID)
        }
    }

    // MARK: - Full-Text Offline Search (FTS5)

    public func searchOffline(query: String, state: LibraryState? = nil) throws -> [LocalLibraryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try dbWriter.read { db in
            guard let pattern = FTS5Pattern(matchingAllPrefixesIn: trimmed) else {
                return []
            }
            if let state {
                let sql = """
                    SELECT local_library_items.*
                    FROM local_library_items
                    JOIN local_search_fts ON local_search_fts.rowid = local_library_items.rowid
                    WHERE local_search_fts MATCH ? AND local_library_items.state = ?
                    ORDER BY local_library_items.isPinned DESC, local_library_items.queueOrder ASC, local_library_items.savedAt DESC
                """
                return try LocalLibraryRecord.fetchAll(db, sql: sql, arguments: [pattern, state.rawValue])
            } else {
                let sql = """
                    SELECT local_library_items.*
                    FROM local_library_items
                    JOIN local_search_fts ON local_search_fts.rowid = local_library_items.rowid
                    WHERE local_search_fts MATCH ?
                    ORDER BY local_library_items.isPinned DESC, local_library_items.queueOrder ASC, local_library_items.savedAt DESC
                """
                return try LocalLibraryRecord.fetchAll(db, sql: sql, arguments: [pattern])
            }
        }
    }

    // MARK: - Pending Import Queue

    public func enqueuePendingImport(_ record: PendingImportRecord) throws {
        try dbWriter.write { db in
            try record.save(db)
        }
    }

    public func fetchPendingImports() throws -> [PendingImportRecord] {
        try dbWriter.read { db in
            try PendingImportRecord.fetchAll(
                db,
                sql: "SELECT * FROM pending_import_queue ORDER BY createdAt ASC"
            )
        }
    }

    public func deletePendingImport(idempotencyKey: String) throws {
        try dbWriter.write { db in
            _ = try PendingImportRecord.deleteOne(db, key: idempotencyKey)
        }
    }

    public func recordPendingImportFailure(idempotencyKey: String, error: String) throws {
        try dbWriter.write { db in
            try db.execute(
                sql: "UPDATE pending_import_queue SET retryCount = retryCount + 1, lastError = ? WHERE idempotencyKey = ?",
                arguments: [error, idempotencyKey]
            )
        }
    }

    // MARK: - Highlights, Translations & Sync Cursor (v2)

    public func upsertHighlight(_ highlight: HighlightRecord) throws {
        try dbWriter.write { db in
            try highlight.save(db)
        }
    }

    public func fetchHighlights(libraryItemID: String, includeDeleted: Bool = false) throws -> [HighlightRecord] {
        try dbWriter.read { db in
            let sql = includeDeleted
                ? "SELECT * FROM local_highlights WHERE libraryItemID = ? ORDER BY createdAt ASC"
                : "SELECT * FROM local_highlights WHERE libraryItemID = ? AND deletedAt IS NULL ORDER BY createdAt ASC"
            return try HighlightRecord.fetchAll(db, sql: sql, arguments: [libraryItemID])
        }
    }

    public func fetchAllLocalHighlights(includeDeleted: Bool = false) throws -> [HighlightRecord] {
        try dbWriter.read { db in
            let sql = includeDeleted
                ? "SELECT * FROM local_highlights ORDER BY createdAt ASC"
                : "SELECT * FROM local_highlights WHERE deletedAt IS NULL ORDER BY createdAt ASC"
            return try HighlightRecord.fetchAll(db, sql: sql)
        }
    }

    public func softDeleteHighlight(id: String, at deletedAt: Date = Date()) throws {
        try dbWriter.write { db in
            try db.execute(
                sql: "UPDATE local_highlights SET deletedAt = ?, updatedAt = ?, syncStatus = 'pending_delete' WHERE id = ?",
                arguments: [deletedAt, deletedAt, id]
            )
        }
    }

    // MARK: - Notebook Highlights (v8)

    public func upsertHighlight(_ highlight: NotebookHighlightRecord) throws {
        try dbWriter.write { db in
            try highlight.save(db)
        }
    }

    public func fetchHighlight(id: String, includeDeleted: Bool = false) throws -> NotebookHighlightRecord? {
        try dbWriter.read { db in
            let sql = includeDeleted
                ? "SELECT * FROM highlights WHERE id = ? LIMIT 1"
                : "SELECT * FROM highlights WHERE id = ? AND is_deleted = 0 LIMIT 1"
            return try NotebookHighlightRecord.fetchOne(db, sql: sql, arguments: [id])
        }
    }

    public func fetchHighlights(articleID: String, includeDeleted: Bool = false) throws -> [NotebookHighlightRecord] {
        try dbWriter.read { db in
            let sql = includeDeleted
                ? "SELECT * FROM highlights WHERE article_id = ? ORDER BY created_at ASC, id ASC"
                : "SELECT * FROM highlights WHERE article_id = ? AND is_deleted = 0 ORDER BY created_at ASC, id ASC"
            return try NotebookHighlightRecord.fetchAll(db, sql: sql, arguments: [articleID])
        }
    }

    public func fetchHighlights(itemID: String, includeDeleted: Bool = false) throws -> [NotebookHighlightRecord] {
        try dbWriter.read { db in
            let sql = includeDeleted
                ? "SELECT * FROM highlights WHERE item_id = ? ORDER BY created_at ASC, id ASC"
                : "SELECT * FROM highlights WHERE item_id = ? AND is_deleted = 0 ORDER BY created_at ASC, id ASC"
            return try NotebookHighlightRecord.fetchAll(db, sql: sql, arguments: [itemID])
        }
    }

    public func fetchAllHighlights(includeDeleted: Bool = false) throws -> [NotebookHighlightRecord] {
        try dbWriter.read { db in
            let sql = includeDeleted
                ? "SELECT * FROM highlights ORDER BY created_at DESC, id ASC"
                : "SELECT * FROM highlights WHERE is_deleted = 0 ORDER BY created_at DESC, id ASC"
            return try NotebookHighlightRecord.fetchAll(db, sql: sql)
        }
    }

    public func deleteHighlight(id: String, hardDelete: Bool = false, at updatedAt: Date = Date()) throws {
        try dbWriter.write { db in
            if hardDelete {
                _ = try NotebookHighlightRecord.deleteOne(db, key: id)
            } else {
                try db.execute(
                    sql: "UPDATE highlights SET is_deleted = 1, updated_at = ? WHERE id = ?",
                    arguments: [updatedAt, id]
                )
            }
        }
    }

    /// Idempotently imports legacy highlights into the `highlights` table in a single atomic transaction.
    /// Existing rows (including soft-deleted tombstones) are never overwritten or resurrected.
    /// - Returns: The number of newly inserted rows.
    @discardableResult
    public func importLegacyHighlightsIfNeeded(_ legacyHighlights: [NotebookHighlightRecord]) throws -> Int {
        guard !legacyHighlights.isEmpty else { return 0 }

        var deduplicatedByID: [String: NotebookHighlightRecord] = [:]
        var insertionOrder: [String] = []
        for candidate in legacyHighlights {
            let cleanID = candidate.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else { continue }
            var normalized = candidate
            normalized.id = cleanID
            if let existing = deduplicatedByID[cleanID] {
                if normalized.updatedAt >= existing.updatedAt {
                    deduplicatedByID[cleanID] = normalized
                }
            } else {
                insertionOrder.append(cleanID)
                deduplicatedByID[cleanID] = normalized
            }
        }
        guard !insertionOrder.isEmpty else { return 0 }

        return try dbWriter.write { db in
            var insertedCount = 0
            for id in insertionOrder {
                guard let record = deduplicatedByID[id] else { continue }
                if try !NotebookHighlightRecord.exists(db, key: id) {
                    try record.insert(db)
                    insertedCount += 1
                }
            }
            return insertedCount
        }
    }

    /// Decodes a legacy JSON highlights array (UserDefaults `PersistedAnnotationDTO` or snake_case JSON)
    /// and idempotently imports unseen highlights into the `highlights` table.
    /// - Returns: The number of newly inserted rows.
    @discardableResult
    public func importLegacyHighlightsIfNeeded(jsonData: Data) throws -> Int {
        guard !jsonData.isEmpty else { return 0 }
        let payloads = try JSONDecoder().decode([LegacyHighlightPayload].self, from: jsonData)
        guard !payloads.isEmpty else { return 0 }
        let records = payloads.map { $0.toNotebookHighlightRecord() }
        return try importLegacyHighlightsIfNeeded(records)
    }

    public func saveTranslatedBlocks(
        articleID: String,
        contentVersion: Int,
        targetLanguage: String,
        blocks: [TranslatedBlock]
    ) throws {
        try dbWriter.write { db in
            let now = Date()
            for block in blocks {
                let record = LocalTranslationRecord(
                    articleID: articleID,
                    contentVersion: contentVersion,
                    targetLanguage: targetLanguage,
                    block: block,
                    updatedAt: now
                )
                try record.save(db)
            }
        }
    }

    public func fetchTranslatedBlocks(
        articleID: String,
        contentVersion: Int,
        targetLanguage: String
    ) throws -> [TranslatedBlock] {
        try dbWriter.read { db in
            let records = try LocalTranslationRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM local_translations
                    WHERE articleID = ? AND contentVersion = ? AND targetLanguage = ?
                    ORDER BY segmentIndex ASC, locatorID ASC
                """,
                arguments: [articleID, contentVersion, targetLanguage]
            )
            return records.map { $0.toTranslatedBlock() }
        }
    }

    public func saveSyncCursor(_ cursor: LocalSyncCursorRecord) throws {
        try dbWriter.write { db in
            try cursor.save(db)
        }
    }

    public func fetchSyncCursor(id: String = "singleton") throws -> LocalSyncCursorRecord? {
        try dbWriter.read { db in
            try LocalSyncCursorRecord.fetchOne(db, key: id)
        }
    }

    // MARK: - Per-Article Reading Continuity State (Bounded LRU in GRDB)

    public func saveArticleReadingState(
        _ record: ArticleReadingStateRecord,
        maxEntries: Int = 1000
    ) throws {
        guard !record.articleKey.isEmpty else { return }
        try dbWriter.write { db in
            try record.save(db)
            let cap = max(50, maxEntries)
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_article_reading_state") ?? 0
            if count > cap + 100 {
                try db.execute(
                    sql: """
                    DELETE FROM local_article_reading_state
                    WHERE articleKey NOT IN (
                        SELECT articleKey FROM local_article_reading_state
                        ORDER BY updatedAt DESC
                        LIMIT ?
                    )
                    """,
                    arguments: [cap]
                )
            }
        }
    }

    public func fetchArticleReadingState(articleKey: String) throws -> ArticleReadingStateRecord? {
        guard !articleKey.isEmpty else { return nil }
        return try dbWriter.read { db in
            try ArticleReadingStateRecord.fetchOne(db, key: articleKey)
        }
    }

    public func fetchAllArticleReadingStates(limit: Int = 1000) throws -> [ArticleReadingStateRecord] {
        try dbWriter.read { db in
            try ArticleReadingStateRecord.fetchAll(
                db,
                sql: "SELECT * FROM local_article_reading_state ORDER BY updatedAt DESC LIMIT ?",
                arguments: [max(1, limit)]
            )
        }
    }

    public func deleteArticleReadingState(articleKey: String) throws {
        guard !articleKey.isEmpty else { return }
        try dbWriter.write { db in
            _ = try ArticleReadingStateRecord.deleteOne(db, key: articleKey)
        }
    }

    // MARK: - Feed Subscriptions (v10 / v11 Spec 011 Cloud Sync Metadata)

    public func upsertFeedSubscription(_ record: FeedSubscriptionRecord) throws {
        try dbWriter.write { db in
            try record.save(db)
        }
    }

    public func replaceAllFeedSubscriptions(_ records: [FeedSubscriptionRecord]) throws {
        try dbWriter.write { db in
            try db.execute(sql: "DELETE FROM local_feed_subscriptions")
            for record in records {
                try record.save(db)
            }
        }
    }

    public func fetchFeedSubscriptions() throws -> [FeedSubscriptionRecord] {
        try dbWriter.read { db in
            try FeedSubscriptionRecord.fetchAll(
                db,
                sql: "SELECT * FROM local_feed_subscriptions ORDER BY rowid ASC"
            )
        }
    }

    public func deleteFeedSubscription(id: String) throws {
        try dbWriter.write { db in
            _ = try FeedSubscriptionRecord.deleteOne(db, key: id)
        }
    }

    /// Creates an on-disk SQLite fixture migrated strictly up to `v10_feed_subscriptions` (pre-Spec 011
    /// cloud-sync columns) and populated with legacy subscription rows for forward-migration testing.
    public static func createPreV11FeedSubscriptionsFixture(
        atPath path: String,
        rows: [FeedSubscriptionRecord]
    ) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let pool = try DatabasePool(path: path)
        try Self.migrator.migrate(pool, upTo: "v10_feed_subscriptions")
        try pool.write { db in
            for row in rows {
                try db.execute(
                    sql: """
                    INSERT INTO local_feed_subscriptions
                        (id, feedURL, title, siteDomain, status, lastErrorCode, consecutiveFailures, unreadInboxCount, sourceKind, authorID, feedID, authorAvatarURL)
                    VALUES
                        (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        row.id,
                        row.feedURL,
                        row.title,
                        row.siteDomain,
                        row.status,
                        row.lastErrorCode,
                        row.consecutiveFailures,
                        row.unreadInboxCount,
                        row.sourceKind,
                        row.authorID,
                        row.feedID,
                        row.authorAvatarURL
                    ]
                )
            }
        }
    }

    /// Atomically deletes all rows across every local SQLite table inside a single write transaction.
    public func wipeAllTables() throws {
        try dbWriter.write { db in
            let tables = [
                "local_library_items",
                "local_content_blocks",
                "local_article_documents",
                "local_transcript_segments",
                "local_highlights",
                "highlights",
                "local_translations",
                "local_article_reading_state",
                "local_feed_subscriptions",
                "local_sync_cursor",
                "pending_import_queue",
                "provisional_local_item_ids"
            ]
            for table in tables {
                try db.execute(sql: "DELETE FROM \(table)")
            }
        }
    }

    public func fetchProvisionalLocalItemIDs() throws -> Set<String> {
        try dbWriter.read { db in
            let ids = try String.fetchAll(
                db,
                sql: "SELECT itemID FROM provisional_local_item_ids"
            )
            return Set(ids)
        }
    }

    public func markProvisionalLocalItemID(_ itemID: String) throws {
        guard !itemID.isEmpty else { return }
        try dbWriter.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO provisional_local_item_ids (itemID) VALUES (?)",
                arguments: [itemID]
            )
        }
    }

    public func clearProvisionalLocalItemID(_ itemID: String) throws {
        guard !itemID.isEmpty else { return }
        try dbWriter.write { db in
            try db.execute(
                sql: "DELETE FROM provisional_local_item_ids WHERE itemID = ?",
                arguments: [itemID]
            )
        }
    }

    public func clearAllProvisionalLocalItemIDs() throws {
        try dbWriter.write { db in
            try db.execute(sql: "DELETE FROM provisional_local_item_ids")
        }
    }

    public func replaceProvisionalLocalItemIDs(_ itemIDs: Set<String>) throws {
        try dbWriter.write { db in
            try db.execute(sql: "DELETE FROM provisional_local_item_ids")
            for itemID in itemIDs where !itemID.isEmpty {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO provisional_local_item_ids (itemID) VALUES (?)",
                    arguments: [itemID]
                )
            }
        }
    }

    // MARK: - Internal Helpers

    private static func aggregateCachedText(db: Database, articleID: String) throws -> String {
        let blockTexts = try String.fetchAll(
            db,
            sql: "SELECT plainText FROM local_content_blocks WHERE articleID = ? ORDER BY position ASC",
            arguments: [articleID]
        )
        let transcriptTexts = try String.fetchAll(
            db,
            sql: "SELECT text FROM local_transcript_segments WHERE articleID = ? ORDER BY position ASC, startMS ASC",
            arguments: [articleID]
        )
        return (blockTexts + transcriptTexts)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func refreshCachedContentText(db: Database, articleID: String) throws {
        let aggregated = try aggregateCachedText(db: db, articleID: articleID)
        try db.execute(
            sql: "UPDATE local_library_items SET cachedContentText = ? WHERE articleID = ?",
            arguments: [aggregated, articleID]
        )
    }
}

import Foundation
import GRDB

/// Stable, disjoint local paths for the existing development and production apps.
public enum ReaderPodLocalStorage: Equatable, Sendable {
    case development
    case production

    public static var current: Self {
        #if DEBUG
        .development
        #else
        .production
        #endif
    }

    public var directoryName: String {
        self == .development ? "ReaderPod" : "ReaderPod-production"
    }

    public var databaseFilename: String {
        self == .development ? "readerpod.sqlite" : "readerpod-production.sqlite"
    }

    public var readingActivityDefaultsKey: String {
        self == .development ? "readerpod.readingActivity.lastReadAt.v1" : "readerpod.production.readingActivity.lastReadAt.v1"
    }

    public var canReadLegacyDevelopmentDefaults: Bool { self == .development }

    public var gmailSessionExpiredDefaultsKey: String {
        self == .development ? "readerpod.gmail.sessionExpired" : "readerpod.production.gmail.sessionExpired"
    }

    public var integrationCredentialServiceName: String {
        self == .development ? "app.readerpod.integrations" : "app.readerpod.integrations.production"
    }

    public var authorAvatarDefaultsKey: String {
        self == .development ? AuthorAvatarCacheStore.defaultStorageKey : "readerpod.production.author_avatar_cache.v2"
    }
}

public enum ReaderPodDatabaseError: Error, Equatable, Sendable {
    case appGroupContainerUnavailable(identifier: String)
    case itemNotFound(id: String)
    case invalidStateTransition(String)
}

/// Only a previously acknowledged note can be clean. Unknown ancestry
/// never permits discarding a nonempty draft, and clearing is an edit.
public struct NoteLineage: Equatable, Hashable, Sendable {
    public let baseDigest: String?
    public let pending: Bool
    public let other: String?

    public init(baseDigest: String? = nil, pending: Bool = false, other: String? = nil) {
        self.baseDigest = baseDigest
        self.pending = pending
        self.other = other
    }

    public static func confirmed(_ value: String) -> Self {
        Self(baseDigest: LocatorBuilder.sha256Hex(value))
    }

    public func editing(_ value: String) -> Self {
        if let other, other == value { return .confirmed(value) }
        let changed = other != nil || baseDigest != LocatorBuilder.sha256Hex(value)
        return Self(baseDigest: baseDigest, pending: changed, other: other)
    }

    public func reconcile(local: String, remote: String) -> (text: String, lineage: Self) {
        if local == remote { return (remote, .confirmed(remote)) }
        let knownClean = !pending && (baseDigest == LocatorBuilder.sha256Hex(local) ||
            (baseDigest == nil && local.isEmpty))
        if knownClean { return (remote, .confirmed(remote)) }
        let unchanged = baseDigest == LocatorBuilder.sha256Hex(remote)
        return (local, Self(baseDigest: baseDigest, pending: true, other: unchanged ? nil : remote))
    }
}

public struct LocalLibraryRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable, Identifiable {
    public static let databaseTableName = "local_library_items"

    public var id: String
    public var articleID: String
    public var sourceType: String
    public var canonicalURL: String
    public var audioEnclosureURL: String?
    public var transcriptSource: String?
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
    public var readCompleted: Bool?
    public var readRevision: Int?
    public var readOwnerKey: String?
    public var noteBaseDigest: String?
    public var notePending: Bool?
    public var otherNote: String?
    public var noteLineage: NoteLineage {
        get { NoteLineage(baseDigest: noteBaseDigest, pending: notePending == true, other: otherNote) }
        set {
            noteBaseDigest = newValue.baseDigest
            notePending = newValue.pending ? true : nil
            otherNote = newValue.other
        }
    }
    public var isCompleted: Bool {
        ReadingProjection.status(completed: readCompleted, ratio: progressRatio,
                                 sourceType: SourceType(rawValue: sourceType)) == .read
    }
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
        audioEnclosureURL: String? = nil,
        transcriptSource: String? = nil,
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
        readCompleted: Bool? = nil,
        readRevision: Int? = nil,
        readOwnerKey: String? = nil,
        noteLineage: NoteLineage = NoteLineage(),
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
        self.audioEnclosureURL = audioEnclosureURL
        self.transcriptSource = transcriptSource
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
        self.readCompleted = readCompleted
        self.readRevision = readRevision
        self.readOwnerKey = readOwnerKey
        self.noteBaseDigest = noteLineage.baseDigest
        self.notePending = noteLineage.pending ? true : nil
        self.otherNote = noteLineage.other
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
            // A ready article summary is not evidence of an offline body.
            if cachedContentText.isEmpty { return .empty }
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
            audioEnclosureURL: dto.article.sourceType == .podcast
                && (dto.article.accessState == .publicFull || dto.article.accessState == .authorizedFull)
                ? dto.article.audioEnclosureURL : nil,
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
            readCompleted: dto.readCompleted,
            readRevision: dto.readRevision,
            noteLineage: .confirmed(dto.note),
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
        guard wordCount > 0 else { return 1 }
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
        } else if let table = block.tableData,
                  let data = try? JSONEncoder().encode(table),
                  let json = String(data: data, encoding: .utf8) {
            // Table offsets are cell-local, never flat article ranges. Old
            // readers already ignore unrecognized per-block decorations;
            // the original plain text and locator stay byte identical.
            resolvedSpansJSON = json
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
        let table: MarkdownTableData? = if blockType == "table", richSpansJSON.hasPrefix("{") {
            try? JSONDecoder().decode(MarkdownTableData.self, from: Data(richSpansJSON.utf8))
        } else {
            nil
        }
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
            richSpans: decodedSpans,
            tableData: table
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
    public var ownerKey: String? = nil
    public var shareCapture: Bool? = nil
    var shareItemID: String? = nil
    var shareArticleID: String? = nil
    var shareOrder: Double? = nil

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
        filename: String = ReaderPodLocalStorage.current.databaseFilename,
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
        migrator.registerMigration("v8_local_reading_projection") { db in
            try db.alter(table: "local_library_items") { t in
                t.add(column: "readCompleted", .boolean)
                t.add(column: "readRevision", .integer)
                t.add(column: "readOwnerKey", .text)
            }
        }
        migrator.registerMigration("v9_local_note_lineage") { db in
            try db.alter(table: "local_library_items") { t in
                t.add(column: "noteBaseDigest", .text)
                t.add(column: "notePending", .boolean)
                t.add(column: "otherNote", .text)
            }
        }
        migrator.registerMigration("v10_private_reading_delivery") { db in
            try db.create(table: "reading_delivery") { table in
                table.autoIncrementedPrimaryKey("seq")
                table.column("operationID", .text).notNull().unique()
                table.column("ownerKey", .text).notNull()
                table.column("statusItem", .text)
                table.column("payload", .blob).notNull()
                table.uniqueKey(["ownerKey", "statusItem"])
            }
            try db.create(index: "reading_owner_seq", on: "reading_delivery", columns: ["ownerKey", "seq"])
        }
        migrator.registerMigration("v11_import_owner") { db in
            try db.alter(table: "pending_import_queue") { table in
                table.add(column: "ownerKey", .text)
                table.add(column: "shareCapture", .boolean)
            }
            try db.create(table: "share_recipient") { table in
                table.primaryKey("slot", .integer)
                table.column("ownerKey", .text).notNull()
            }
        }
        migrator.registerMigration("v12_library_replica") { db in
            try db.create(table: "library_replica") { table in
                table.primaryKey("ownerKey", .text)
                table.column("generation", .text).notNull()
                table.column("payload", .blob).notNull()
            }
            try db.create(table: "library_delivery") { table in
                table.autoIncrementedPrimaryKey("seq")
                table.column("operationID", .text).notNull().unique()
                table.column("ownerKey", .text).notNull()
                table.column("itemID", .text).notNull()
                table.column("plane", .text).notNull()
                table.column("payload", .blob).notNull()
            }
            try db.create(index: "library_owner_seq", on: "library_delivery", columns: ["ownerKey", "seq"])
        }
        migrator.registerMigration("v13_library_anchor_delivery") { db in
            try db.create(table: "library_anchor_delivery") { table in
                table.autoIncrementedPrimaryKey("seq")
                table.column("operationID", .text).notNull().unique()
                table.column("ownerKey", .text).notNull()
                table.column("anchorID", .text).notNull()
                table.column("payload", .blob).notNull()
            }
            try db.create(index: "library_anchor_owner_seq", on: "library_anchor_delivery", columns: ["ownerKey", "seq"])
        }
        migrator.registerMigration("v14_episode_media_identity") { db in
            try db.alter(table: "local_library_items") { t in
                t.add(column: "audioEnclosureURL", .text)
                t.add(column: "transcriptSource", .text)
            }
        }
        migrator.registerMigration("v15_verified_share_handoff") { db in
            // No backfill from filename or URL. Legacy queue entries remain intact.
            try db.alter(table: "pending_import_queue") { t in
                t.add(column: "shareItemID", .text)
                t.add(column: "shareArticleID", .text)
                t.add(column: "shareOrder", .double)
            }
            try db.execute(sql: """
                CREATE TABLE pending_share_handoffs (
                    idempotencyKey TEXT NOT NULL PRIMARY KEY REFERENCES pending_import_queue(idempotencyKey) ON DELETE CASCADE,
                    ownerKey TEXT NOT NULL,
                    submittedURL TEXT NOT NULL,
                    capturedHTML TEXT
                )
                """)
        }
        migrator.registerMigration("v16_device_library_receipts") { db in
            // No bulk backfill: an old NULL is not proof of a guest save.
            try db.execute(sql: """
                CREATE TABLE library_session_guard (singleton INTEGER NOT NULL PRIMARY KEY CHECK(singleton=1))
                """)
            try db.execute(sql: """
                INSERT INTO library_session_guard(singleton) SELECT 1 WHERE EXISTS(SELECT 1 FROM share_recipient)
                """)
            try db.execute(sql: """
                CREATE TABLE library_device_receipts (
                    itemID TEXT NOT NULL PRIMARY KEY REFERENCES local_library_items(id) ON DELETE CASCADE,
                    articleID TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE library_scoped_annotations (
                    ownerKey TEXT NOT NULL PRIMARY KEY,
                    payload BLOB NOT NULL
                )
                """)
            // Snapshot only the historical ownership we can actually prove,
            // never future associations created by a later import or pull.
            try db.execute(sql: """
                CREATE TABLE library_legacy_annotation_owners AS
                SELECT l.id AS itemID, l.articleID, l.readOwnerKey AS ownerKey,
                       l.contentVersion, l.accessState,
                       l.readRevision IS NULL AND NOT EXISTS(
                         SELECT 1 FROM local_library_items s WHERE s.articleID=l.articleID AND s.id!=l.id
                       ) AND EXISTS(
                         SELECT 1 FROM local_content_blocks b WHERE b.articleID=l.articleID
                         UNION ALL
                         SELECT 1 FROM local_transcript_segments t WHERE t.articleID=l.articleID
                       ) AS uniqueBody
                FROM local_library_items l WHERE l.readOwnerKey IS NOT NULL AND l.readOwnerKey != ''
                """)
            try db.execute(sql: """
                CREATE UNIQUE INDEX library_legacy_items ON library_legacy_annotation_owners(itemID)
                """)
        }
        migrator.registerMigration("v17_scoped_rss_receipts") { db in
            try db.execute(sql: """
                CREATE TABLE library_feed_catalog (
                    ownerKey TEXT NOT NULL PRIMARY KEY,
                    generation TEXT NOT NULL,
                    payload BLOB NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE TABLE library_feed_origins (
                    itemID TEXT NOT NULL PRIMARY KEY REFERENCES local_library_items(id) ON DELETE CASCADE,
                    articleID TEXT NOT NULL, ownerKey TEXT NOT NULL, subscriptionID TEXT NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX library_feed_source ON library_feed_origins(ownerKey, subscriptionID)
                """)
        }
        migrator.registerMigration("v18_authenticated_share_opening") { db in
            try db.execute(sql: "ALTER TABLE share_recipient ADD COLUMN ownerSession TEXT")
            try db.execute(sql: "ALTER TABLE share_recipient ADD COLUMN validThrough DOUBLE")
        }
        return migrator
    }

    public func containsLibraryURL(_ rawURL: String, owner: String? = nil) throws -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let canonical = Self.canonicalizeTrackingFreeURL(trimmed)
        return try dbWriter.read { db in
            guard try LibraryScope.authorized(db, owner: owner) else { return false }
            return try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM local_library_items l WHERE \(LibraryScope.eligible) AND canonicalURL IN (?,?)",
                arguments: [owner, canonical, trimmed]
            ).map { $0 > 0 } ?? false
        }
    }

    public func fetchAllDistinctTags(owner: String? = nil) throws -> [String] {
        try dbWriter.read { db in
            guard try LibraryScope.authorized(db, owner: owner) else { return [] }
            let rows = try String.fetchAll(db, sql: """
                SELECT tagsJSON FROM local_library_items l WHERE \(LibraryScope.eligible) AND tagsJSON != '[]'
                """, arguments: [owner])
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
            try DiscoverSaveIntent.checkProvisionalWrite(db, record: item)
            let previous = try LocalLibraryRecord.fetchOne(db, key: item.id)
            var record = item
            if !record.acceptsLibraryBody {
                record.cachedContentText = ""
            } else if record.cachedContentText.isEmpty {
                record.cachedContentText = try Self.aggregateCachedText(db: db, articleID: record.bodyStorageKey)
            }
            try record.save(db)
            try LibraryScope.recordInsertion(db, row: record, previous: previous)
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
            try db.execute(
                sql: "DELETE FROM local_content_blocks WHERE articleID = ?",
                arguments: [articleID]
            )
            for block in blocks {
                let record = LocalContentBlockRecord(
                    articleID: articleID,
                    block: block,
                    localMediaPath: localMediaPaths[block.locatorID]
                )
                try record.insert(db)
            }
            try Self.refreshCachedContentText(db: db, articleID: articleID)
        }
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

    public func searchOffline(
        query: String, state: LibraryState? = nil, owner: String? = nil
    ) throws -> [LocalLibraryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try dbWriter.read { db in
            guard try LibraryScope.authorized(db, owner: owner), let pattern = FTS5Pattern(matchingAllPrefixesIn: trimmed) else { return [] }
            let args: StatementArguments = [pattern, owner, state?.rawValue, state?.rawValue]
            let sql = """
                SELECT l.* FROM local_library_items AS l
                JOIN local_search_fts ON local_search_fts.rowid = l.rowid
                WHERE local_search_fts MATCH ?
                    AND \(LibraryScope.eligible)
                    AND (? IS NULL OR l.state = ?)
                ORDER BY l.isPinned DESC, l.queueOrder ASC, l.savedAt DESC, l.id
                """
            let hits = try LocalLibraryRecord.fetchAll(db, sql: sql, arguments: args)
            let verified = try LibraryStore.bodyKeys(db, records: hits, owner: owner)
            guard hits.contains(where: { verified[$0.id] == nil }) else { return hits }
            // A stale pre-upgrade text column may match a withdrawn article.
            // Its title, tags and the reader's own note remain searchable.
            let metadata = Set(try String.fetchAll(db, sql: """
                SELECT l.id FROM local_library_items AS l
                JOIN local_search_fts ON local_search_fts.rowid = l.rowid
                WHERE local_search_fts MATCH ('{title authorsText tagsText note} : (' || ? || ')')
                    AND \(LibraryScope.eligible)
                    AND (? IS NULL OR l.state = ?)
                """, arguments: args))
            return hits.compactMap { row in
                if verified[row.id] != nil { return row }
                guard metadata.contains(row.id) else { return nil }
                var safe = row
                safe.cachedContentText = ""
                return safe
            }
        }
    }

    // MARK: - Pending Import Queue

    /// The extension cannot ask the SDK for a bearer. This single local
    /// routing marker is not an authorization grant. The main app must
    /// independently revalidate the live principal and pin its credential.
    public func setShareRecipient(_ key: String?) throws {
        try dbWriter.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO library_session_guard(singleton) VALUES(1)")
            try db.execute(sql: "DELETE FROM share_recipient")
            if let key, !key.isEmpty {
                try db.execute(sql: "INSERT INTO share_recipient(slot, ownerKey) VALUES(1,?)", arguments: [key])
            }
        }
    }

    public struct ShareAccountOpening: Equatable, Sendable {
        public let ownerKey: String
        public let session: UUID
        public let pairedScope: UUID
    }

    /// A local routing witness only, never a bearer or authority to sync.
    /// The Share extension never sees the SDK identity or its credentials.
    @discardableResult
    public func setSignedShareOpening(ownerKey: String, session: UUID, pairedScope: UUID,
                                      validThrough: Date) throws -> ShareAccountOpening {
        guard ownerKey.utf8.count == 64,
              ownerKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              validThrough.timeIntervalSince1970.isFinite, validThrough > Date()
        else { throw ReaderPodDatabaseError.invalidStateTransition("No current signed share account") }
        try dbWriter.write { db in
            try db.execute(sql: "INSERT OR IGNORE INTO library_session_guard(singleton) VALUES(1)")
            try db.execute(sql: "DELETE FROM share_recipient")
            try db.execute(sql: """
                INSERT INTO share_recipient(slot, ownerKey, ownerSession, validThrough) VALUES(1,?,?,?)
                """, arguments: [ownerKey,
                    "linked-v1." + session.uuidString.lowercased() + "." + pairedScope.uuidString.lowercased(),
                    validThrough.timeIntervalSince1970,
                ])
        }
        return .init(ownerKey: ownerKey, session: session, pairedScope: pairedScope)
    }

    public func signedShareOpening() throws -> ShareAccountOpening? {
        try dbWriter.read { try Self.signedShareOpening($0) }
    }

    private static func signedShareOpening(_ db: Database) throws -> ShareAccountOpening? {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT ownerKey, ownerSession FROM share_recipient
            WHERE slot = 1 AND validThrough > ?
            """, arguments: [Date().timeIntervalSince1970]),
              let ownerKey: String = row["ownerKey"], ownerKey.utf8.count == 64,
              ownerKey.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let marker: String = row["ownerSession"]
        else { return nil }
        let parts = marker.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "linked-v1",
              let session = UUID(uuidString: String(parts[1])),
              let pairedScope = UUID(uuidString: String(parts[2])) else { return nil }
        return .init(ownerKey: ownerKey, session: session, pairedScope: pairedScope)
    }

    public func captureSharedImport(
        _ input: PendingImportRecord, expected: String?,
        openingFor: String? = nil, capturedHTML: String? = nil,
        signedOpening: ShareAccountOpening? = nil
    ) throws -> (recipient: String, exists: Bool, tags: [String])? {
        try dbWriter.write { db in
            if let signedOpening, try Self.signedShareOpening(db) != signedOpening { return nil }
            guard let recipient = try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1"),
                  !recipient.isEmpty, expected == nil || expected == recipient,
                  openingFor == nil || openingFor == recipient,
                  signedOpening == nil || signedOpening?.ownerKey == recipient,
                  input.savedVia == SavedVia.shareExtension.rawValue, input.xSaveMode == nil,
                  ShareHandoff.webURL(input.submittedURL) != nil, PendingShare.validHTML(capturedHTML),
                  capturedHTML == nil || (openingFor != nil && expected == nil),
                  openingFor == nil || ShareHandoff.validKey(input.idempotencyKey) else { return nil }
            var record = input
            if let old = try PendingImportRecord.fetchOne(db, key: input.idempotencyKey) {
                guard expected == recipient, old.shareCapture == true, old.ownerKey == recipient,
                      old.submittedURL == input.submittedURL, old.savedVia == input.savedVia,
                      openingFor != nil,
                      try PendingShare.read(db, key: input.idempotencyKey, recipient: recipient) != nil
                else { return nil }
                record.createdAt = old.createdAt
            } else if expected != nil {
                // A late editor must never recreate an already consumed operation.
                return nil
            }
            record.ownerKey = recipient
            record.shareCapture = true
            try record.save(db)
            if openingFor != nil && expected == nil {
                try db.execute(sql: """
                    INSERT INTO pending_share_handoffs(idempotencyKey, ownerKey, submittedURL, capturedHTML)
                    VALUES(?, ?, ?, ?)
                    """, arguments: [record.idempotencyKey, recipient, record.submittedURL, capturedHTML])
            }
            let owner: String? = recipient == "guest-v1" ? nil : recipient
            let url = Self.canonicalizeTrackingFreeURL(input.submittedURL)
            let exists = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM local_library_items l
                WHERE \(LibraryScope.eligible) AND canonicalURL IN (?, ?))
                """, arguments: [owner, url, input.submittedURL]) ?? false
            let raw = try String.fetchAll(db, sql: """
                SELECT DISTINCT tagsJSON FROM local_library_items l
                WHERE \(LibraryScope.eligible) AND tagsJSON != '[]'
                """, arguments: [owner])
            let tags = Set(raw.flatMap { LocalLibraryRecord.decodeTagsJSON($0) ?? [] }).sorted()
            return (recipient, exists, tags)
        }
    }

    public func removeSharedImport(
        _ key: String, recipient: String, matching snapshot: PendingImportRecord? = nil,
        signedOpening: ShareAccountOpening? = nil
    ) throws {
        try dbWriter.write { db in
            if let signedOpening, try Self.signedShareOpening(db) != signedOpening {
                throw ReaderPodDatabaseError.invalidStateTransition("Shared account changed")
            }
            guard let old = try PendingImportRecord.fetchOne(db, key: key),
                  old.shareCapture == true, old.ownerKey == recipient,
                  snapshot == nil || old == snapshot,
                  signedOpening == nil || signedOpening?.ownerKey == recipient,
                  try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == recipient
            else { throw ReaderPodDatabaseError.invalidStateTransition("Shared import changed") }
            _ = try PendingImportRecord.deleteOne(db, key: key)
        }
    }

    public func enqueuePendingImport(_ record: PendingImportRecord) throws {
        try dbWriter.write { db in
            guard record.shareCapture != true,
                  try PendingImportRecord.fetchOne(db, key: record.idempotencyKey)?.shareCapture != true
            else { throw ReaderPodDatabaseError.invalidStateTransition("Share requires the active recipient") }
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
            guard try PendingImportRecord.fetchOne(db, key: idempotencyKey)?.shareCapture != true
            else { throw ReaderPodDatabaseError.invalidStateTransition("Share requires the active recipient") }
            _ = try PendingImportRecord.deleteOne(db, key: idempotencyKey)
        }
    }

    public func recordPendingImportFailure(idempotencyKey: String, error: String) throws {
        try dbWriter.write { db in
            try db.execute(
                sql: "UPDATE pending_import_queue SET retryCount = retryCount + 1, lastError = ? WHERE idempotencyKey = ? AND COALESCE(shareCapture, 0) = 0",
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

    public func fetchAllHighlights(includeDeleted: Bool = false) throws -> [HighlightRecord] {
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

    /// Atomically deletes all rows across every local SQLite table inside a single write transaction.
    public func wipeAllTables() throws {
        try dbWriter.write { db in
            let tables = [
                "library_feed_origins", "library_feed_catalog",
                "library_scoped_annotations", "library_legacy_annotation_owners",
                "library_device_receipts", "local_library_items",
                "local_content_blocks",
                "local_article_documents",
                "local_transcript_segments",
                "local_highlights",
                "local_translations",
                "local_sync_cursor",
                "pending_share_handoffs", "pending_import_queue", "reading_delivery", "share_recipient",
                "library_replica", "library_delivery", "library_anchor_delivery"
            ]
            for table in tables {
                try db.execute(sql: "DELETE FROM \(table)")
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
            sql: """
                UPDATE local_library_items SET cachedContentText = ? WHERE articleID = ?
                    AND readOwnerKey IS NULL AND readRevision IS NULL
                    AND accessState NOT IN ('metadata_only','unsupported_format')
                """,
            arguments: [aggregated, articleID]
        )
    }
}

import Foundation
import GRDB

public struct LocalLibraryRecord: Codable, FetchableRecord, PersistableRecord, Equatable, Sendable {
    public static let databaseTableName = "local_library_items"

    public var id: String
    public var articleID: String
    public var sourceType: String
    public var canonicalURL: String
    public var title: String
    public var authorsText: String
    public var state: String
    public var queueOrder: Double
    public var isPinned: Bool
    public var isFavorite: Bool
    public var tagsText: String
    public var note: String
    public var accessState: String
    public var progressLocatorID: String?
    public var progressRatio: Double

    public init(
        id: String,
        articleID: String,
        sourceType: String = "web",
        canonicalURL: String,
        title: String,
        authorsText: String = "",
        state: String = "queue",
        queueOrder: Double = 0,
        isPinned: Bool = false,
        isFavorite: Bool = false,
        tagsText: String = "",
        note: String = "",
        accessState: String = "public_full",
        progressLocatorID: String? = nil,
        progressRatio: Double = 0
    ) {
        self.id = id
        self.articleID = articleID
        self.sourceType = sourceType
        self.canonicalURL = canonicalURL
        self.title = title
        self.authorsText = authorsText
        self.state = state
        self.queueOrder = queueOrder
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.tagsText = tagsText
        self.note = note
        self.accessState = accessState
        self.progressLocatorID = progressLocatorID
        self.progressRatio = progressRatio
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
        return migrator
    }

    public func upsert(_ item: LocalLibraryRecord) throws {
        try dbWriter.write { db in
            try item.save(db)
        }
    }

    public func searchOffline(query: String) throws -> [LocalLibraryRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        return try dbWriter.read { db in
            let pattern = FTS5Pattern(matchingAllPrefixesIn: trimmed)
            let sql = """
                SELECT local_library_items.*
                FROM local_library_items
                JOIN local_search_fts ON local_search_fts.rowid = local_library_items.rowid
                WHERE local_search_fts MATCH ?
                ORDER BY local_library_items.isPinned DESC, local_library_items.queueOrder ASC
            """
            return try LocalLibraryRecord.fetchAll(db, sql: sql, arguments: [pattern])
        }
    }
}

import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

@Suite("Highlight Persistence Migration & WAL Safety Tests")
struct HighlightPersistenceMigrationTests {

    private static func makeTempDatabaseURL(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("readerpod.sqlite", isDirectory: false)
    }

    // MARK: - Forward Schema Migration (v1 -> v8)

    @Test("Forward migrates populated on-disk v1 SQLite fixture to v8 highlights schema with zero data loss")
    func forwardMigratesPopulatedV1FixtureToV8Highlights() throws {
        let dbURL = try Self.makeTempDatabaseURL(prefix: "hl-v1-v8")
        let tempDir = dbURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            let legacyPool = try DatabasePool(path: dbURL.path)
            var v1Migrator = DatabaseMigrator()
            v1Migrator.registerMigration("v1_initial_library_and_fts5") { db in
                try db.create(table: "local_library_items") { t in
                    t.primaryKey("id", .text)
                    t.column("articleID", .text).notNull().indexed()
                    t.column("sourceType", .text).notNull()
                    t.column("canonicalURL", .text).notNull()
                    t.column("title", .text).notNull()
                    t.column("authorsText", .text).notNull().defaults(to: "")
                    t.column("state", .text).notNull().defaults(to: "queue").indexed()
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
            try v1Migrator.migrate(legacyPool)

            try legacyPool.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO local_library_items
                        (id, articleID, sourceType, canonicalURL, title, authorsText, state, queueOrder, isPinned, isFavorite, tagsText, note, accessState, progressRatio)
                    VALUES
                        (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        "v1-item-42",
                        "v1-art-42",
                        "web",
                        "https://example.org/deep-reading",
                        "Deep Reading in the Age of Feeds",
                        "Ada Lovelace",
                        "queue",
                        50.0,
                        true,
                        true,
                        "reading craft",
                        "V1 fixture note",
                        "public_full",
                        0.3
                    ]
                )
            }
        }

        // Open with latest ReaderPodDatabase migrator (v2..v8).
        let upgraded = try ReaderPodDatabase.atPath(dbURL.path)

        // Existing v1 data survives intact.
        let migratedItem = try #require(try upgraded.fetchItem(id: "v1-item-42"))
        #expect(migratedItem.articleID == "v1-art-42")
        #expect(migratedItem.title == "Deep Reading in the Age of Feeds")
        #expect(migratedItem.note == "V1 fixture note")

        // Verify highlights table columns and indexes exist.
        let columns: Set<String> = try upgraded.dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(highlights)")
            return Set(rows.compactMap { $0["name"] as String? })
        }
        let expectedCoreColumns: Set<String> = [
            "id", "article_id", "locator_id", "quote", "note", "color",
            "created_at", "updated_at", "utf16_start", "utf16_end", "is_deleted"
        ]
        #expect(expectedCoreColumns.isSubset(of: columns))

        let indexes: Set<String> = try upgraded.dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: "PRAGMA index_list(highlights)")
            return Set(rows.compactMap { $0["name"] as String? })
        }
        #expect(indexes.contains("idx_highlights_article_deleted_created"))
        #expect(indexes.contains("idx_highlights_article_locator"))
        #expect(indexes.contains("idx_highlights_deleted_created"))
        #expect(indexes.contains("idx_highlights_item_deleted"))

        // Verify post-migration highlights CRUD works cleanly.
        let createdAt = Date(timeIntervalSince1970: 1_770_000_000)
        let record = NotebookHighlightRecord(
            id: "hl-v8-001",
            articleID: "v1-art-42",
            locatorID: "blk_v1_0002_deadbeef",
            quote: "Attention is the rarest and purest form of generosity.",
            note: "Core thesis",
            color: .blue,
            createdAt: createdAt,
            updatedAt: createdAt,
            utf16Start: 12,
            utf16End: 66,
            itemID: "v1-item-42",
            articleTitle: "Deep Reading in the Age of Feeds",
            sourceDomain: "example.org",
            prefixContext: "She wrote: ",
            suffixContext: " — Simone Weil",
            track: .original,
            contentVersion: 2,
            presentationStyle: .underline,
            viewLanguage: "en"
        )
        try upgraded.upsertHighlight(record)

        let byArticle = try upgraded.fetchHighlights(articleID: "v1-art-42")
        #expect(byArticle.count == 1)
        #expect(byArticle[0].id == "hl-v8-001")
        #expect(byArticle[0].utf16Start == 12)
        #expect(byArticle[0].utf16End == 66)
        #expect(byArticle[0].utf16Length == 54)
        #expect(byArticle[0].highlightColor == .blue)
        #expect(byArticle[0].highlightPresentationStyle == .underline)
        #expect(byArticle[0].note == "Core thesis")
    }

    // MARK: - Forward Schema Migration (v7 -> v8 with Pre-Existing Data)

    @Test("Forward migrates populated on-disk v7 SQLite fixture to v8 preserving all tables and backfilling local_highlights")
    func forwardMigratesPopulatedV7FixtureToV8WithZeroDataLoss() throws {
        let dbURL = try Self.makeTempDatabaseURL(prefix: "hl-v7-v8")
        let tempDir = dbURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let activeTimestamp = Date(timeIntervalSince1970: 1_765_000_100)
        let deletedTimestamp = Date(timeIntervalSince1970: 1_765_000_200)

        // Seed an on-disk fixture strictly at v7_body_completeness (excluding v8_notebook_highlights).
        do {
            let v7Pool = try DatabasePool(path: dbURL.path)
            try ReaderPodDatabase.migrator.migrate(v7Pool, upTo: "v7_body_completeness")

            try v7Pool.write { db in
                let applied = try ReaderPodDatabase.migrator.appliedMigrations(db)
                #expect(applied.contains("v7_body_completeness"))
                #expect(!applied.contains("v8_notebook_highlights"))

                let item = LocalLibraryRecord(
                    id: "v7-item-1",
                    articleID: "v7-art-1",
                    canonicalURL: "https://example.org/v7-article",
                    sourceDomain: "example.org",
                    title: "V7 Existing Article",
                    state: "queue",
                    note: "Keep this v7 article note",
                    bodyCompleteness: BodyCompleteness.full.rawValue
                )
                try item.insert(db)

                let activeLegacy = HighlightRecord(
                    id: "v7-hl-active",
                    libraryItemID: "v7-item-1",
                    articleID: "v7-art-1",
                    contentVersion: 3,
                    startLocatorID: "blk_v1_0001_aaaa1111",
                    startOffset: 5,
                    endOffset: 24,
                    quotedText: "signal over noise",
                    prefixContext: "Prefer ",
                    suffixContext: " every day.",
                    track: .translation,
                    presentationStyle: .underline,
                    noteBody: "Remember this principle",
                    color: .green,
                    viewLanguage: "zh-Hans",
                    createdAt: activeTimestamp,
                    updatedAt: activeTimestamp
                )
                try activeLegacy.insert(db)

                let deletedLegacy = HighlightRecord(
                    id: "v7-hl-deleted",
                    libraryItemID: "v7-item-1",
                    articleID: "v7-art-1",
                    startLocatorID: "blk_v1_0002_bbbb2222",
                    startOffset: 0,
                    endOffset: 0,
                    quotedText: "Deleted highlight quote",
                    noteBody: "",
                    color: .pink,
                    createdAt: activeTimestamp,
                    updatedAt: deletedTimestamp,
                    deletedAt: deletedTimestamp
                )
                try deletedLegacy.insert(db)
            }
        }

        // Upgrade via production ReaderPodDatabase.atPath -> applies v8_notebook_highlights.
        let upgraded = try ReaderPodDatabase.atPath(dbURL.path)

        // Verify v7 library row and legacy local_highlights both survived untouched.
        let item = try #require(try upgraded.fetchItem(id: "v7-item-1"))
        #expect(item.title == "V7 Existing Article")
        #expect(item.note == "Keep this v7 article note")
        #expect(item.bodyCompleteness == BodyCompleteness.full.rawValue)
        #expect(try upgraded.fetchHighlights(libraryItemID: "v7-item-1", includeDeleted: true).count == 2)

        // Verify v8 highlights table backfilled active + tombstone rows accurately.
        let activeV8 = try upgraded.fetchHighlights(articleID: "v7-art-1")
        #expect(activeV8.count == 1)
        let migrated = activeV8[0]
        #expect(migrated.id == "v7-hl-active")
        #expect(migrated.itemID == "v7-item-1")
        #expect(migrated.locatorID == "blk_v1_0001_aaaa1111")
        #expect(migrated.quote == "signal over noise")
        #expect(migrated.note == "Remember this principle")
        #expect(migrated.highlightColor == .green)
        #expect(migrated.utf16Start == 5)
        #expect(migrated.utf16End == 24)
        #expect(migrated.utf16Length == 19)
        #expect(migrated.prefixContext == "Prefer ")
        #expect(migrated.suffixContext == " every day.")
        #expect(migrated.highlightTrack == .translation)
        #expect(migrated.highlightPresentationStyle == .underline)
        #expect(migrated.viewLanguage == "zh-Hans")
        #expect(migrated.contentVersion == 3)
        #expect(migrated.isDeleted == false)

        let allIncludingDeleted = try upgraded.fetchHighlights(articleID: "v7-art-1", includeDeleted: true)
        #expect(allIncludingDeleted.count == 2)
        let deletedV8 = try #require(allIncludingDeleted.first(where: { $0.id == "v7-hl-deleted" }))
        #expect(deletedV8.isDeleted == true)
        #expect(deletedV8.utf16Start == nil)
        #expect(deletedV8.utf16End == nil)
    }

    // MARK: - CRUD, Soft Delete, Restore & Wipe Semantics

    @Test("Supports thread-safe upsert, article/global fetch, soft delete, restore, hard delete, and wipe")
    func highlightsCRUDSemantics() throws {
        let db = try ReaderPodDatabase.inMemory()
        let t1 = Date(timeIntervalSince1970: 1_771_000_000)
        let t2 = Date(timeIntervalSince1970: 1_771_000_100)
        let t3 = Date(timeIntervalSince1970: 1_771_000_200)

        var first = NotebookHighlightRecord(
            id: "hl-crud-1",
            articleID: "art-alpha",
            locatorID: "blk_v1_0000_1111",
            quote: "First quote",
            note: "Initial note",
            color: .yellow,
            createdAt: t1,
            updatedAt: t1,
            utf16Start: 4,
            utf16End: 15,
            itemID: "item-alpha"
        )
        let second = NotebookHighlightRecord(
            id: "hl-crud-2",
            articleID: "art-beta",
            locatorID: "blk_v1_0001_2222",
            quote: "Second quote with invalid range normalized",
            note: "",
            color: .purple,
            createdAt: t2,
            updatedAt: t2,
            utf16Start: 20,
            utf16End: 10, // Invalid end <= start -> normalized to nil/nil
            itemID: "item-beta"
        )

        try db.upsertHighlight(first)
        try db.upsertHighlight(second)

        #expect(try db.fetchHighlights(articleID: "art-alpha").count == 1)
        #expect(try db.fetchHighlights(articleID: "art-beta").count == 1)
        #expect(try db.fetchHighlights(itemID: "item-beta").first?.utf16Start == nil)
        #expect(try db.fetchHighlights(itemID: "item-beta").first?.utf16End == nil)

        // fetchAllHighlights returns newest first.
        let all = try db.fetchAllHighlights()
        #expect(all.map(\.id) == ["hl-crud-2", "hl-crud-1"])

        // Upsert updates existing row without duplicating.
        first.note = "Updated note"
        first.highlightColor = .pink
        first.updatedAt = t3
        try db.upsertHighlight(first)
        let updated = try #require(try db.fetchHighlight(id: "hl-crud-1"))
        #expect(updated.note == "Updated note")
        #expect(updated.highlightColor == .pink)
        #expect(try db.fetchAllHighlights().count == 2)

        // Soft delete hides from active queries while retaining tombstone.
        try db.deleteHighlight(id: "hl-crud-1", at: t3)
        #expect(try db.fetchHighlight(id: "hl-crud-1") == nil)
        #expect(try db.fetchHighlights(articleID: "art-alpha").isEmpty)
        #expect(try db.fetchAllHighlights().map(\.id) == ["hl-crud-2"])
        let tombstone = try #require(try db.fetchHighlight(id: "hl-crud-1", includeDeleted: true))
        #expect(tombstone.isDeleted == true)

        // Restoring via upsert clears is_deleted cleanly.
        first.isDeleted = false
        try db.upsertHighlight(first)
        #expect(try db.fetchHighlights(articleID: "art-alpha").count == 1)

        // Hard delete removes row physically.
        try db.deleteHighlight(id: "hl-crud-1", hardDelete: true)
        #expect(try db.fetchHighlight(id: "hl-crud-1", includeDeleted: true) == nil)

        // wipeAllTables clears highlights too.
        try db.wipeAllTables()
        #expect(try db.fetchAllHighlights(includeDeleted: true).isEmpty)
    }

    // MARK: - Idempotent Legacy UserDefaults JSON Migration

    @Test("Idempotently imports legacy UserDefaults JSON highlights without duplicating, overwriting edits, or resurrecting deletions")
    func idempotentLegacyJSONHighlightsMigration() throws {
        let db = try ReaderPodDatabase.inMemory()
        let created1 = Date(timeIntervalSince1970: 1_772_000_000)
        let created2 = Date(timeIntervalSince1970: 1_772_000_120)
        let created3 = Date(timeIntervalSince1970: 1_772_000_240)
        let newerUpdated1 = Date(timeIntervalSince1970: 1_772_000_500)

        // Construct realistic legacy UserDefaults JSON array matching PersistedAnnotationDTO
        // including duplicate ID (older + newer), CJK quote/note, explicit UTF-16 range, and legacy inferred track (nil).
        let legacyPayloads: [LegacyHighlightPayload] = [
            LegacyHighlightPayload(
                id: "legacy-hl-1",
                itemID: "item-100",
                articleID: "art-100",
                articleTitle: "Essays on Taste",
                sourceDomain: "paulgraham.com",
                locatorID: "blk_v1_0003_1234abcd",
                utf16Start: 8,
                utf16Length: 19,
                quotedText: "Good design is simple",
                prefixContext: "In practice, ",
                suffixContext: " and enduring.",
                trackRaw: "original",
                contentVersion: 2,
                presentationStyleRaw: "highlight",
                noteBody: "Stale duplicate copy",
                colorRaw: "yellow",
                viewLanguage: "en",
                createdAt: created1,
                updatedAt: created1
            ),
            LegacyHighlightPayload(
                id: "legacy-hl-1",
                itemID: "item-100",
                articleID: "art-100",
                articleTitle: "Essays on Taste",
                sourceDomain: "paulgraham.com",
                locatorID: "blk_v1_0003_1234abcd",
                utf16Start: 8,
                utf16Length: 19,
                quotedText: "Good design is simple",
                prefixContext: "In practice, ",
                suffixContext: " and enduring.",
                trackRaw: "original",
                contentVersion: 2,
                presentationStyleRaw: "underline",
                noteBody: "Newer duplicate wins",
                colorRaw: "blue",
                viewLanguage: "en",
                createdAt: created1,
                updatedAt: newerUpdated1
            ),
            LegacyHighlightPayload(
                id: "legacy-hl-2",
                itemID: "item-200",
                articleID: "art-200",
                articleTitle: "深度学习与阅读",
                sourceDomain: "example.cn",
                locatorID: "blk_v1_0005_5678ef00",
                utf16Start: nil,
                utf16Length: nil,
                quotedText: "深度阅读需要安静的思考空间。",
                trackRaw: nil, // Legacy annotation predating explicit track
                contentVersion: 1,
                presentationStyleRaw: "highlight",
                noteBody: "中文批注保留完整",
                colorRaw: "green",
                viewLanguage: "zh-Hans",
                createdAt: created2,
                updatedAt: created2
            )
        ]

        let legacyJSONData = try JSONEncoder().encode(legacyPayloads)

        // First import inserts the 2 unique highlights.
        let firstInsertCount = try db.importLegacyHighlightsIfNeeded(jsonData: legacyJSONData)
        #expect(firstInsertCount == 2)

        let importedFirst = try #require(try db.fetchHighlight(id: "legacy-hl-1"))
        #expect(importedFirst.note == "Newer duplicate wins")
        #expect(importedFirst.highlightColor == .blue)
        #expect(importedFirst.highlightPresentationStyle == .underline)
        #expect(importedFirst.utf16Start == 8)
        #expect(importedFirst.utf16End == 27)
        #expect(importedFirst.utf16Length == 19)
        #expect(importedFirst.isLegacyTrackInferred == false)

        let importedSecond = try #require(try db.fetchHighlight(id: "legacy-hl-2"))
        #expect(importedSecond.quote == "深度阅读需要安静的思考空间。")
        #expect(importedSecond.note == "中文批注保留完整")
        #expect(importedSecond.utf16Start == nil)
        #expect(importedSecond.utf16End == nil)
        #expect(importedSecond.isLegacyTrackInferred == true)

        // User edits highlight #1 and deletes highlight #2 in GRDB.
        var editedFirst = importedFirst
        editedFirst.note = "Edited in GRDB after migration"
        editedFirst.updatedAt = Date(timeIntervalSince1970: 1_772_001_000)
        try db.upsertHighlight(editedFirst)
        try db.deleteHighlight(id: "legacy-hl-2")

        // Repeated legacy imports MUST be strictly idempotent: 0 inserts, edit preserved, deletion NOT resurrected.
        let secondInsertCount = try db.importLegacyHighlightsIfNeeded(jsonData: legacyJSONData)
        let thirdInsertCount = try db.importLegacyHighlightsIfNeeded(jsonData: legacyJSONData)
        #expect(secondInsertCount == 0)
        #expect(thirdInsertCount == 0)
        #expect(try db.fetchHighlight(id: "legacy-hl-1")?.note == "Edited in GRDB after migration")
        #expect(try db.fetchHighlight(id: "legacy-hl-2") == nil)
        #expect(try db.fetchHighlight(id: "legacy-hl-2", includeDeleted: true)?.isDeleted == true)

        // Snake_case JSON with ISO-8601 timestamps also imports cleanly and skips already-imported IDs.
        let snakeCaseJSON = """
        [
          {
            "id": "legacy-hl-1",
            "article_id": "art-100",
            "locator_id": "blk_v1_0003_1234abcd",
            "quote": "Should be ignored because id already exists",
            "note": "Should not overwrite",
            "color": "pink",
            "created_at": "2026-03-01T12:00:00Z",
            "updated_at": "2026-03-01T12:00:00Z"
          },
          {
            "id": "legacy-hl-3",
            "article_id": "art-300",
            "locator_id": "blk_v1_0009_9999aaaa",
            "quote": "Snake-case legacy highlight",
            "note": "ISO date parsed cleanly",
            "color": "purple",
            "utf16_start": 3,
            "utf16_end": 30,
            "created_at": "2026-03-02T08:30:45.250Z",
            "updated_at": "2026-03-02T08:35:00Z"
          }
        ]
        """
        let snakeInsertCount = try db.importLegacyHighlightsIfNeeded(jsonData: Data(snakeCaseJSON.utf8))
        #expect(snakeInsertCount == 1)
        let importedThird = try #require(try db.fetchHighlight(id: "legacy-hl-3"))
        #expect(importedThird.articleID == "art-300")
        #expect(importedThird.utf16Start == 3)
        #expect(importedThird.utf16End == 30)
        #expect(importedThird.highlightColor == .purple)
        #expect(try db.fetchHighlight(id: "legacy-hl-1")?.note == "Edited in GRDB after migration")

        // Direct record-array overload imports only unseen IDs.
        let directBatch = [
            importedThird,
            NotebookHighlightRecord(
                id: "legacy-hl-4",
                articleID: "art-300",
                locatorID: "blk_v1_0010_bbbb",
                quote: "Fourth highlight",
                createdAt: created3
            )
        ]
        #expect(try db.importLegacyHighlightsIfNeeded(directBatch) == 1)
        #expect(try db.importLegacyHighlightsIfNeeded(directBatch) == 0)

        // Empty array and malformed JSON edge cases.
        #expect(try db.importLegacyHighlightsIfNeeded(jsonData: Data("[]".utf8)) == 0)
        #expect(try db.importLegacyHighlightsIfNeeded([]) == 0)
        #expect(throws: DecodingError.self) {
            try db.importLegacyHighlightsIfNeeded(jsonData: Data("[{\"unexpected\":true}]".utf8))
        }
    }

    // MARK: - Concurrent WAL Read/Write & Race Safety (--sanitize=thread)

    @Test("Survives concurrent WAL legacy imports, upserts, deletes, and reads under TSan with zero SQLITE_BUSY errors")
    func concurrentWALReadWriteAndLegacyImportSafety() async throws {
        let dbURL = try Self.makeTempDatabaseURL(prefix: "hl-wal-tsan")
        let tempDir = dbURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let database = try ReaderPodDatabase.atPath(dbURL.path)

        let journalMode: String = try await database.dbWriter.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        #expect(journalMode.lowercased() == "wal")

        // Prepare shared legacy JSON payload that multiple concurrent tasks will race to import.
        let legacyCount = 12
        let legacyPayloads: [LegacyHighlightPayload] = (0..<legacyCount).map { idx in
            LegacyHighlightPayload(
                id: "wal-legacy-\(idx)",
                itemID: "wal-item-\(idx % 4)",
                articleID: "wal-art-\(idx % 4)",
                articleTitle: "WAL Article \(idx % 4)",
                sourceDomain: "example.org",
                locatorID: "blk_v1_000\(idx)_wal",
                utf16Start: idx * 2,
                utf16Length: 12,
                quotedText: "Legacy WAL quote \(idx)",
                noteBody: "Legacy note \(idx)",
                colorRaw: "yellow",
                createdAt: Date(timeIntervalSince1970: 1_773_000_000 + Double(idx))
            )
        }
        let legacyJSON = try JSONEncoder().encode(legacyPayloads)

        let racerCount = 8
        let writerCount = 32
        let readerCount = 32

        let totalLegacyInserted = try await withThrowingTaskGroup(of: Int.self) { group in
            // 1. Concurrent idempotent legacy JSON imports racing on the same batch.
            for _ in 0..<racerCount {
                group.addTask {
                    try database.importLegacyHighlightsIfNeeded(jsonData: legacyJSON)
                }
            }

            // 2. Concurrent writers upserting, editing notes, and soft-deleting every 4th highlight.
            for idx in 0..<writerCount {
                group.addTask {
                    let articleID = "wal-art-\(idx % 4)"
                    let recordID = "wal-live-\(idx)"
                    var record = NotebookHighlightRecord(
                        id: recordID,
                        articleID: articleID,
                        locatorID: "blk_v1_\(idx)_live",
                        quote: "Live highlight \(idx)",
                        note: "Initial \(idx)",
                        color: .blue,
                        createdAt: Date(timeIntervalSince1970: 1_773_100_000 + Double(idx)),
                        utf16Start: 1,
                        utf16End: 16,
                        itemID: "wal-item-\(idx % 4)"
                    )
                    try database.upsertHighlight(record)
                    record.note = "Updated \(idx)"
                    record.updatedAt = Date(timeIntervalSince1970: 1_773_200_000 + Double(idx))
                    try database.upsertHighlight(record)
                    if idx.isMultiple(of: 4) {
                        try database.deleteHighlight(id: recordID)
                    }
                    return 0
                }
            }

            // 3. Concurrent readers querying by article and globally during active writes.
            for idx in 0..<readerCount {
                group.addTask {
                    _ = try database.fetchHighlights(articleID: "wal-art-\(idx % 4)")
                    _ = try database.fetchAllHighlights()
                    _ = try database.fetchHighlight(id: "wal-live-\(idx % writerCount)")
                    return 0
                }
            }

            var sum = 0
            for try await inserted in group {
                sum += inserted
            }
            return sum
        }

        // Exactly `legacyCount` legacy rows inserted across all 8 racing tasks (zero duplicates).
        #expect(totalLegacyInserted == legacyCount)

        // Verify exact final row counts: 12 legacy + 24 active live = 36 active, 8 tombstones = 44 total.
        let activeHighlights = try database.fetchAllHighlights()
        let allHighlights = try database.fetchAllHighlights(includeDeleted: true)
        #expect(activeHighlights.count == legacyCount + (writerCount - writerCount / 4))
        #expect(allHighlights.count == legacyCount + writerCount)

        for idx in 0..<writerCount {
            let recordID = "wal-live-\(idx)"
            if idx.isMultiple(of: 4) {
                #expect(try database.fetchHighlight(id: recordID) == nil)
                let deleted = try #require(try database.fetchHighlight(id: recordID, includeDeleted: true))
                #expect(deleted.isDeleted == true)
                #expect(deleted.note == "Updated \(idx)")
            } else {
                let active = try #require(try database.fetchHighlight(id: recordID))
                #expect(active.isDeleted == false)
                #expect(active.note == "Updated \(idx)")
            }
        }
    }
}

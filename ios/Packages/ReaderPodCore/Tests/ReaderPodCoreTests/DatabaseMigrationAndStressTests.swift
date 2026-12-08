import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

@Suite("GRDB Migration Integrity & Concurrent WAL Stress Tests")
struct DatabaseMigrationAndStressTests {

    private static func makeTempDatabaseURL(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("readerpod.sqlite", isDirectory: false)
    }

    // MARK: - Forward Schema Migration Integrity (v1 -> v2 -> v4)

    @Test("Upgrades populated on-disk v1 SQLite fixture cleanly through v2 and v4 with zero data loss")
    func upgradesPopulatedV1FixtureToLatestSchema() throws {
        let dbURL = try Self.makeTempDatabaseURL(prefix: "migration")
        let tempDir = dbURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Seed a real on-disk SQLite database at v1_initial_library_and_fts5 only.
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
                        "legacy-item-1",
                        "legacy-art-1",
                        "web",
                        "https://paulgraham.com/greatwork.html",
                        "How to Do Great Work",
                        "Paul Graham",
                        "queue",
                        100.0,
                        true,
                        true,
                        "essays craft",
                        "Legacy v1 note",
                        "public_full",
                        0.45
                    ]
                )
                try db.execute(
                    sql: """
                    INSERT INTO pending_import_queue
                        (idempotencyKey, submittedURL, tagsJSON, note, createdAt, retryCount)
                    VALUES
                        (?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        "idem-legacy-0001",
                        "https://stratechery.com/aggregation-theory/",
                        "[\"strategy\"]",
                        "Queued before upgrade",
                        Date(timeIntervalSince1970: 1_760_000_000),
                        1
                    ]
                )
            }
        }

        // 2. Open with production ReaderPodDatabase.atPath (runs v2 + v4 migrations).
        let upgraded = try ReaderPodDatabase.atPath(dbURL.path)

        // 3. Verify legacy library row survived intact with valid v2 defaults.
        let migratedItem = try #require(try upgraded.fetchItem(id: "legacy-item-1"))
        #expect(migratedItem.articleID == "legacy-art-1")
        #expect(migratedItem.title == "How to Do Great Work")
        #expect(migratedItem.isPinned == true)
        #expect(migratedItem.isFavorite == true)
        #expect(migratedItem.progressRatio == 0.45)
        #expect(migratedItem.detectedLanguage == "en")
        #expect(migratedItem.importStatus == "ready")

        // 4. Verify legacy pending import row survived with v4 flags defaulted cleanly.
        let pending = try upgraded.fetchPendingImports()
        #expect(pending.count == 1)
        #expect(pending[0].idempotencyKey == "idem-legacy-0001")
        #expect(pending[0].isFavorite == false)
        #expect(pending[0].isArchived == false)
        #expect(pending[0].savedVia == "share_extension")

        // 5. Verify rebuilt FTS5 index searches both legacy metadata and newly saved content blocks.
        let legacyMatches = try upgraded.searchOffline(query: "Great Work")
        #expect(legacyMatches.map(\.id) == ["legacy-item-1"])

        try upgraded.saveContentBlocks(
            articleID: "legacy-art-1",
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Curiosity drives frontier discovery."),
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Curiosity drives frontier discovery."
                )
            ]
        )
        let blockMatches = try upgraded.searchOffline(query: "frontier discovery")
        #expect(blockMatches.map(\.id) == ["legacy-item-1"])

        // 6. Verify v2 tables (highlights, translations, sync cursor) work post-migration.
        let highlight = HighlightRecord(
            id: "hl-1",
            libraryItemID: "legacy-item-1",
            articleID: "legacy-art-1",
            startLocatorID: "blk_v1_0000_abcd1234",
            endLocatorID: "blk_v1_0000_abcd1234",
            quotedText: "Curiosity drives frontier discovery."
        )
        try upgraded.upsertHighlight(highlight)
        #expect(try upgraded.fetchHighlights(libraryItemID: "legacy-item-1").count == 1)
    }

    // MARK: - Concurrent WAL Read/Write Stress Test

    @Test("Survives 60+ concurrent WAL read/write operations with zero SQLITE_BUSY failures")
    func concurrentWALReadWriteStressZeroBusyErrors() async throws {
        let dbURL = try Self.makeTempDatabaseURL(prefix: "wal-stress")
        let tempDir = dbURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let database = try ReaderPodDatabase.atPath(dbURL.path)

        // Verify WAL journal mode is active on the on-disk DatabasePool.
        let journalMode: String = try await database.dbWriter.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        #expect(journalMode.lowercased() == "wal")

        let writerCount = 32
        let readerCount = 32

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<writerCount {
                group.addTask {
                    let itemID = "stress-item-\(idx)"
                    let articleID = "stress-art-\(idx)"
                    let record = LocalLibraryRecord(
                        id: itemID,
                        articleID: articleID,
                        canonicalURL: "https://example.com/stress/\(idx)",
                        sourceDomain: "example.com",
                        title: "Concurrent WAL Stress Article \(idx)",
                        authorsText: "Author \(idx)",
                        state: idx.isMultiple(of: 2) ? "queue" : "inbox",
                        queueOrder: Double(idx * 10),
                        tagsText: "stress wal concurrency"
                    )
                    try database.upsert(record)
                    try database.saveContentBlocks(
                        articleID: articleID,
                        blocks: [
                            ContentBlock(
                                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Paragraph \(idx) verifying SQLite WAL durability."),
                                position: 0,
                                blockType: "paragraph",
                                plainText: "Paragraph \(idx) verifying SQLite WAL durability."
                            )
                        ]
                    )
                    try database.enqueuePendingImport(
                        PendingImportRecord(
                            idempotencyKey: "stress-idem-\(idx)",
                            submittedURL: "https://example.com/pending/\(idx)",
                            tags: ["stress"],
                            isFavorite: idx.isMultiple(of: 3)
                        )
                    )
                }
            }

            for idx in 0..<readerCount {
                group.addTask {
                    _ = try database.searchOffline(query: "Stress")
                    _ = try database.fetchItem(id: "stress-item-\(idx % writerCount)")
                    _ = try database.fetchContentBlocks(articleID: "stress-art-\(idx % writerCount)")
                    _ = try database.fetchPendingImports()
                }
            }

            try await group.waitForAll()
        }

        // Verify every single write landed cleanly with zero dropped rows.
        for idx in 0..<writerCount {
            let item = try database.fetchItem(id: "stress-item-\(idx)")
            #expect(item != nil)
            let blocks = try database.fetchContentBlocks(articleID: "stress-art-\(idx)")
            #expect(blocks.count == 1)
        }

        let allPending = try database.fetchPendingImports()
        #expect(allPending.count == writerCount)

        let searchHits = try database.searchOffline(query: "durability")
        #expect(searchHits.count == writerCount)
    }
}

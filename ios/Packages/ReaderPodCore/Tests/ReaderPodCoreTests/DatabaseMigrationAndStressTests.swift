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

    @Test("A corrected body and its version commit together; a failed write leaves the old edition")
    func libraryEditionCommitsAtomically() throws {
        let database = try ReaderPodDatabase.inMemory()
        var item = LocalLibraryRecord(
            id: "saved", articleID: "article", sourceType: "web",
            canonicalURL: "https://publisher.example/story", title: "Story", note: "Keep this note",
            progressRatio: 0.6
        )
        let block = ContentBlock(locatorID: "paragraph", position: 0, blockType: "paragraph", plainText: "Corrected.")
        let previous = ContentBlock(locatorID: "old", position: 0, blockType: "paragraph", plainText: "Original.")
        try database.saveLibraryEdition(item, blocks: [previous], document: .init(articleID: "article", markdownBody: "Original."))
        item.contentVersion = 2
        let corrected = LocalArticleDocumentRecord(articleID: "article", contentVersion: 2, markdownBody: "Corrected.")
        #expect(throws: DatabaseError.self) {
            try database.saveLibraryEdition(item, blocks: [block, block], document: corrected)
        }
        #expect(try database.fetchItem(id: item.id)?.contentVersion == 1)
        #expect(try database.fetchContentBlocks(articleID: "article").map(\.plainText) == ["Original."])
        #expect(try database.fetchArticleDocument(articleID: "article")?.contentVersion == 1)
        try database.saveLibraryEdition(item, blocks: [block], document: corrected)
        let saved = try #require(try database.fetchItem(id: item.id))
        #expect(saved.contentVersion == 2 && saved.note == "Keep this note" && saved.progressRatio == 0.6)
        #expect(try database.fetchContentBlocks(articleID: "article").map(\.plainText) == ["Corrected."])
        #expect(try database.fetchArticleDocument(articleID: "article")?.contentVersion == 2)

        item.contentVersion = 3
        item.accessState = "paywall_preview"
        try database.saveLibraryEdition(item, blocks: [], document: nil)
        // The same persistence reads used at startup cannot resurrect either old representation.
        #expect(try database.fetchItem(id: item.id)?.accessState == "paywall_preview")
        #expect(try database.fetchContentBlocks(articleID: "article").isEmpty)
        #expect(try database.fetchArticleDocument(articleID: "article") == nil)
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
        #expect(!migratedItem.bodyCompleteness.isEmpty)
        var summaryRecord = LocalLibraryRecord(
            id: "rss-sspai-120244",
            articleID: "art-rss-sspai-120244",
            sourceType: "web",
            canonicalURL: "https://sspai.com/post/120244",
            sourceDomain: "sspai.com",
            title: "Apple at Work",
            savedVia: "rss",
            importStatus: "queued",
            wordCount: 35,
            bodyCompleteness: BodyCompleteness.summaryOnly.rawValue
        )
        try upgraded.upsert(summaryRecord)
        let fetchedSummary = try #require(try upgraded.fetchItem(id: "rss-sspai-120244"))
        #expect(fetchedSummary.bodyCompleteness == BodyCompleteness.summaryOnly.rawValue)
        summaryRecord.bodyCompleteness = BodyCompleteness.full.rawValue
        summaryRecord.importStatus = "ready"
        summaryRecord.contentVersion = 2
        try upgraded.upsert(summaryRecord)
        let fetchedFull = try #require(try upgraded.fetchItem(id: "rss-sspai-120244"))
        #expect(fetchedFull.bodyCompleteness == BodyCompleteness.full.rawValue)
        #expect(fetchedFull.contentVersion == 2)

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

        // 6. Verify v2 + v6_highlight_anchor_context tables work post-migration with UTF-16 anchor metadata.
        let highlight = HighlightRecord(
            id: "hl-1",
            libraryItemID: "legacy-item-1",
            articleID: "legacy-art-1",
            contentVersion: 2,
            startLocatorID: "blk_v1_0000_abcd1234",
            endLocatorID: "blk_v1_0000_abcd1234",
            startOffset: 10,
            endOffset: 26,
            quotedText: "frontier discovery",
            prefixContext: "Curiosity drives ",
            suffixContext: ".",
            track: .original,
            presentationStyle: .underline
        )
        try upgraded.upsertHighlight(highlight)
        let fetchedHighlights = try upgraded.fetchHighlights(libraryItemID: "legacy-item-1")
        #expect(fetchedHighlights.count == 1)
        #expect(fetchedHighlights[0].prefixContext == "Curiosity drives ")
        #expect(fetchedHighlights[0].suffixContext == ".")
        #expect(fetchedHighlights[0].highlightTrack == .original)
        #expect(fetchedHighlights[0].highlightPresentationStyle == .underline)
        let roundTrippedAnchor = fetchedHighlights[0].toHighlightAnchor()
        #expect(roundTrippedAnchor.utf16Start == 10)
        #expect(roundTrippedAnchor.utf16Length == 16)

        // 7. Verify v5 local_article_documents + richSpansJSON round-trip & legacy v1 backward read.
        let v1Blocks = try upgraded.fetchContentBlocks(articleID: "legacy-art-1")
        #expect(v1Blocks.count == 1)
        #expect(v1Blocks[0].richSpans == nil)

        let richSpan = RichSpan(start: 0, end: 9, kind: "bold", href: nil)
        let richLink = RichSpan(start: 17, end: 25, kind: "link", href: "https://example.org/frontier")
        try upgraded.saveContentBlocks(
            articleID: "legacy-art-1",
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Curiosity drives frontier discovery."),
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Curiosity drives frontier discovery.",
                    richSpans: [richSpan, richLink]
                )
            ]
        )
        let richBlocks = try upgraded.fetchContentBlocks(articleID: "legacy-art-1")
        #expect(richBlocks.count == 1)
        #expect(richBlocks[0].richSpans == [richSpan, richLink])

        let sidecar = MarkdownSidecar(
            schemaVersion: 1,
            contentFormat: "markdown_v1",
            contentSha256: LocatorBuilder.sha256Hex("**Curiosity** drives [frontier](https://example.org/frontier) discovery."),
            blocks: [
                MarkdownSidecarBlock(
                    locatorID: "blk_v1_0000_legacy01",
                    position: 0,
                    blockType: "paragraph",
                    legacyV1LocatorID: "blk_v1_0000_legacy01"
                )
            ],
            locatorAliases: ["blk_v1_0000_old": "blk_v1_0000_legacy01"]
        )
        try upgraded.saveArticleDocument(
            articleID: "legacy-art-1",
            contentVersion: 2,
            contentFormat: "markdown_v1",
            markdownBody: "**Curiosity** drives [frontier](https://example.org/frontier) discovery.",
            contentSha256: sidecar.contentSha256,
            sidecar: sidecar
        )
        let fetchedDoc = try #require(try upgraded.fetchArticleDocument(articleID: "legacy-art-1"))
        #expect(fetchedDoc.contentFormat == "markdown_v1")
        #expect(fetchedDoc.contentVersion == 2)
        #expect(fetchedDoc.markdownBody?.contains("**Curiosity**") == true)
        #expect(fetchedDoc.decodedSidecar()?.locatorAliases?["blk_v1_0000_old"] == "blk_v1_0000_legacy01")

        // 8. Verify v12_provisional_local_items and wipeAllTables() clears all tables cleanly.
        try upgraded.markProvisionalLocalItemID("prov-uuid-1")
        try upgraded.markProvisionalLocalItemID("prov-uuid-2")
        #expect(try upgraded.fetchProvisionalLocalItemIDs() == Set(["prov-uuid-1", "prov-uuid-2"]))
        try upgraded.clearProvisionalLocalItemID("prov-uuid-1")
        #expect(try upgraded.fetchProvisionalLocalItemIDs() == Set(["prov-uuid-2"]))
        try upgraded.replaceProvisionalLocalItemIDs(["prov-uuid-3"])
        #expect(try upgraded.fetchProvisionalLocalItemIDs() == Set(["prov-uuid-3"]))

        try upgraded.upsertFeedSubscription(
            FeedSubscriptionRecord(
                id: "sub-legacy-1",
                feedURL: "https://sspai.com/feed",
                title: "少数派",
                siteDomain: "sspai.com",
                feedSourceID: "src-sspai-1",
                routeKind: "direct",
                pollCadenceTier: "pro",
                pollIntervalMinutes: 60,
                lastPolledAt: Date(timeIntervalSince1970: 1_766_100_000),
                nextPollAt: Date(timeIntervalSince1970: 1_766_103_600)
            )
        )
        #expect(try upgraded.fetchFeedSubscriptions().count == 1)

        try upgraded.wipeAllTables()
        #expect(try upgraded.fetchItem(id: "legacy-item-1") == nil)
        #expect(try upgraded.fetchContentBlocks(articleID: "legacy-art-1").isEmpty)
        #expect(try upgraded.fetchArticleDocument(articleID: "legacy-art-1") == nil)
        #expect(try upgraded.fetchFeedSubscriptions().isEmpty)
        #expect(try upgraded.fetchProvisionalLocalItemIDs().isEmpty)
    }

    @Test("Upgrades populated pre-v11 local_feed_subscriptions table cleanly with Spec 011 cloud-sync columns and zero data loss")
    func upgradesPreV11FeedSubscriptionsWithZeroDataLoss() throws {
        let dbURL = try Self.makeTempDatabaseURL(prefix: "feed-sub-migration")
        let tempDir = dbURL.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Seed a real on-disk database stopped right at v10_feed_subscriptions (pre-Spec 011 columns).
        do {
            let legacyPool = try DatabasePool(path: dbURL.path)
            try ReaderPodDatabase.migrator.migrate(legacyPool, upTo: "v10_feed_subscriptions")
            try legacyPool.write { db in
                try db.execute(
                    sql: """
                    INSERT INTO local_feed_subscriptions
                        (id, feedURL, title, siteDomain, status, lastErrorCode, consecutiveFailures, unreadInboxCount, sourceKind, authorID, feedID, authorAvatarURL)
                    VALUES
                        (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?),
                        (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
                        "sub-1", "https://sspai.com/feed", "少数派", "sspai.com", "active", nil, 0, 5, "feed", nil, "feed:sspai", nil,
                        "sub-2", "rsshub://sspai/index", "少数派 RSSHub", "sspai.com", "error", "upstream_502", 3, 2, "feed", nil, "feed:sspai-rsshub", nil
                    ]
                )
            }
        }

        // 2. Open with production ReaderPodDatabase.atPath (runs v11_feed_subscription_cloud_sync_metadata).
        let upgraded = try ReaderPodDatabase.atPath(dbURL.path)
        let rows = try upgraded.fetchFeedSubscriptions()
        #expect(rows.count == 2)
        #expect(rows[0].id == "sub-1")
        #expect(rows[0].title == "少数派")
        #expect(rows[0].unreadInboxCount == 5)
        #expect(rows[0].feedSourceID == nil)
        #expect(rows[0].routeKind == nil)
        #expect(rows[0].pollCadenceTier == nil)
        #expect(rows[0].pollIntervalMinutes == nil)
        #expect(rows[0].lastPolledAt == nil)
        #expect(rows[0].nextPollAt == nil)

        #expect(rows[1].id == "sub-2")
        #expect(rows[1].status == "error")
        #expect(rows[1].lastErrorCode == "upstream_502")
        #expect(rows[1].consecutiveFailures == 3)

        // 3. Verify newly added Spec 011 columns persist and round-trip cleanly.
        let polledAt = Date(timeIntervalSince1970: 1_766_200_000)
        let nextPollAt = Date(timeIntervalSince1970: 1_766_207_200)
        var updatedSub = rows[1]
        updatedSub.status = "active"
        updatedSub.lastErrorCode = nil
        updatedSub.consecutiveFailures = 0
        updatedSub.feedSourceID = "550e8400-e29b-41d4-a716-446655440000"
        updatedSub.siteURL = "https://sspai.com"
        updatedSub.routeKind = "rsshub"
        updatedSub.pollCadenceTier = "pro"
        updatedSub.pollIntervalMinutes = 120
        updatedSub.lastPolledAt = polledAt
        updatedSub.nextPollAt = nextPollAt
        try upgraded.upsertFeedSubscription(updatedSub)

        let reloaded = try upgraded.fetchFeedSubscriptions()
        let reloadedSub2 = try #require(reloaded.first(where: { $0.id == "sub-2" }))
        #expect(reloadedSub2.status == "active")
        #expect(reloadedSub2.consecutiveFailures == 0)
        #expect(reloadedSub2.feedSourceID == "550e8400-e29b-41d4-a716-446655440000")
        #expect(reloadedSub2.siteURL == "https://sspai.com")
        #expect(reloadedSub2.routeKind == "rsshub")
        #expect(reloadedSub2.pollCadenceTier == "pro")
        #expect(reloadedSub2.pollIntervalMinutes == 120)
        #expect(abs((reloadedSub2.lastPolledAt?.timeIntervalSince1970 ?? 0) - polledAt.timeIntervalSince1970) < 0.01)
        #expect(abs((reloadedSub2.nextPollAt?.timeIntervalSince1970 ?? 0) - nextPollAt.timeIntervalSince1970) < 0.01)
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
                                plainText: "Paragraph \(idx) verifying SQLite WAL durability.",
                                richSpans: [RichSpan(start: 0, end: 9, kind: "bold", href: nil)]
                            )
                        ]
                    )
                    try database.saveArticleDocument(
                        articleID: articleID,
                        contentVersion: 1,
                        contentFormat: "markdown_v1",
                        markdownBody: "**Paragraph** \(idx) verifying SQLite WAL durability.",
                        contentSha256: LocatorBuilder.sha256Hex("stress-\(idx)"),
                        sidecar: nil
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
                    _ = try database.fetchArticleDocument(articleID: "stress-art-\(idx % writerCount)")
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
            #expect(blocks[0].richSpans?.count == 1)
            let doc = try database.fetchArticleDocument(articleID: "stress-art-\(idx)")
            #expect(doc?.contentFormat == "markdown_v1")
        }

        let allPending = try database.fetchPendingImports()
        #expect(allPending.count == writerCount)

        let searchHits = try database.searchOffline(query: "durability")
        #expect(searchHits.count == writerCount)
    }
}

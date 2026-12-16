import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

@Suite("Library: guest, signed principal and unverified history stay distinct")
struct LibraryScopeTests: Sendable {
    private let alpha = String(repeating: "a", count: 64)
    private let beta = String(repeating: "b", count: 64)

    private func row(_ id: String, _ owner: String?) -> LocalLibraryRecord {
        LocalLibraryRecord(
            id: id, articleID: "story-" + id, canonicalURL: "https://example.org/" + id,
            title: "Archive " + id, isFavorite: true, tagsJSON: "[\"\(id)\"]", note: "Note " + id,
            accessState: "authorized_full", readOwnerKey: owner, savedVia: "authorized_web",
            bodyCompleteness: "full"
        )
    }

    private func seed(_ db: ReaderPodDatabase, _ id: String, _ owner: String?) throws {
        let scope = owner.map(LibraryScope.account) ?? .device
        try db.setShareRecipient(scope.recipient)
        let record = row(id, owner)
        let block = ContentBlock(locatorID: "a", position: 0, blockType: "paragraph",
                                 plainText: "SensitiveContent " + id)
        try LibraryStore(database: db).cacheLibraryBody(for: record, blocks: [block], transcript: [])
        try db.storeAnnotations(Data(id.utf8), scope: scope)
        let operation = PendingImportRecord(idempotencyKey: "fixture-" + id, submittedURL: record.canonicalURL)
        let receipt = try #require(try db.captureSharedImport(operation, expected: nil))
        #expect(receipt.recipient == scope.recipient)
        #expect(receipt.exists)
        #expect(receipt.tags == [id])
    }

    @Test func currentScopeOwnsFTSPrivateBodyTagsRecipientAndAnnotations() throws {
        let db = try ReaderPodDatabase.inMemory()
        try seed(db, "guest", nil)
        try seed(db, "alpha", alpha)
        try seed(db, "beta", beta)
        let transitions: [(String, LibraryScope)] = [
            ("guest", .device), ("alpha", .account(alpha)), ("guest", .device),
            ("beta", .account(beta)), ("alpha", .account(alpha))
        ]
        for (id, scope) in transitions {
            try db.setShareRecipient(scope.recipient)
            let inventory = try db.scopedLibrary(scope)
            #expect(!inventory.hasUnverifiedDeviceSaves)
            #expect(inventory.rows.map(\.id) == [id])
            #expect(inventory.rows.first?.isFavorite == true)
            let metadata = try db.searchOffline(query: "Archive", owner: scope.owner)
            let body = try db.searchOffline(query: "SensitiveContent", owner: scope.owner)
            #expect(metadata.map(\.id) == [id])
            #expect(body.map(\.id) == [id])
            #expect(try db.scopedAnnotations(scope) == Data(id.utf8))
            #expect(try db.fetchAllDistinctTags(owner: scope.owner) == [id])
            for (peer, other) in transitions where scope != other {
                #expect(try db.searchOffline(query: "Archive", owner: other.owner).isEmpty)
                #expect(try db.fetchAllDistinctTags(owner: other.owner).isEmpty)
                #expect(try !db.containsLibraryURL(row(peer, other.owner).canonicalURL, owner: scope.owner))
                #expect(throws: LibrarySyncError.staleCommit) { try db.scopedLibrary(other) }
                #expect(throws: LibrarySyncError.staleCommit) { try db.scopedAnnotations(other) }
                #expect(throws: LibrarySyncError.staleCommit) {
                    try db.storeAnnotations(Data("late".utf8), scope: other)
                }
                #expect(throws: LibrarySyncError.staleCommit) { try db.upsert(row(peer, other.owner)) }
            }
        }
        #expect(try db.fetchPendingImports().count == 3)
    }

    @Test func staleBulkAndSortCannotInspectOrEditAnotherLibrary() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)
        try seed(db, "guest", nil)
        try seed(db, "beta", beta)
        try seed(db, "alpha", alpha)
        #expect(try store.fetchItems().map(\.id) == ["alpha"])
        #expect(try store.undoRows(for: ["alpha", "guest", "beta"]).map(\.id) == ["alpha"])
        #expect(throws: LibrarySyncError.staleCommit) {
            try store.reorderItem(id: "alpha", before: "guest", after: nil)
        }
        #expect(throws: LibrarySyncError.staleCommit) {
            try store.performBulkAction(.archive, itemIDs: ["alpha", "beta"])
        }
        #expect(try store.fetchItem(id: "beta") == nil)
        #expect(try db.fetchItem(id: "beta")?.state == "queue") // Raw DB assertion only: the peer was not mutated.
        #expect(try store.fetchItem(id: "alpha")?.state == "queue")
        try db.setShareRecipient(nil)
        #expect(try store.fetchItems().isEmpty)
        #expect(try store.undoRows(for: ["guest", "alpha"]).isEmpty)
    }

    @Test func closingSessionCannotBecomeAnUnboundStoreOrANewGuest() throws {
        let db = try ReaderPodDatabase.inMemory()
        try seed(db, "guest", nil)
        try seed(db, "alpha", alpha)
        try db.setShareRecipient(nil)
        #expect(try db.searchOffline(query: "Archive").isEmpty)
        #expect(try db.searchOffline(query: "Archive", owner: alpha).isEmpty)
        #expect(throws: LibrarySyncError.staleCommit) { try db.scopedLibrary(.device) }
        #expect(throws: LibrarySyncError.staleCommit) { try db.upsert(row("late", nil)) }
        #expect(throws: LibrarySyncError.staleCommit) { try db.upsert(row("later", alpha)) }
        #expect(throws: LibrarySyncError.staleCommit) { try db.eraseVerifiedLibrary(owner: alpha) }
        try db.setShareRecipient("guest-v1")
        #expect(throws: LibrarySyncError.staleCommit) { try db.scopedAnnotations(.account("guest-v1")) }
        #expect(throws: LibrarySyncError.staleCommit) { try db.eraseVerifiedLibrary(owner: alpha) }
        #expect(try db.scopedLibrary(.device).rows.map(\.id) == ["guest"])
    }

    @Test func upgradePreservesUnprovenCopiesButCannotAdoptByMatchingURLOrRetry() throws {
        let queue = try DatabaseQueue()
        try ReaderPodDatabase.migrator.migrate(queue, upTo: "v15_verified_share_handoff")
        let unknown = row("unknown", nil), owned = row("alpha", alpha), other = row("beta", beta)
        let old = PendingImportRecord(idempotencyKey: "old-unbound", submittedURL: unknown.canonicalURL)
        try queue.write { db in
            try unknown.insert(db)
            try owned.insert(db)
            try other.insert(db)
            try old.insert(db)
        }
        let db = try ReaderPodDatabase(dbWriter: queue)
        let store = LibraryStore(database: db)
        #expect(try store.fetchItems().isEmpty)
        #expect(try store.fetchItem(id: owned.id) == nil)
        #expect(try store.fetchItem(id: other.id) == nil)
        #expect(try db.searchOffline(query: "Archive", owner: alpha).isEmpty)
        #expect(throws: LibrarySyncError.staleCommit) { try db.scopedLibrary(.account(alpha)) }
        #expect(throws: LibrarySyncError.staleCommit) { try db.upsert(row("not-signed-in", alpha)) }
        try db.setShareRecipient("guest-v1")
        let guest = try db.scopedLibrary(.device)
        #expect(guest.hasUnverifiedDeviceSaves && guest.rows.isEmpty)
        #expect(try db.searchOffline(query: "unknown").isEmpty)
        #expect(try db.legacyAnnotationOwners(.device).isEmpty)
        #expect(try !db.containsLibraryURL(unknown.canonicalURL))
        #expect(throws: LibrarySyncError.staleCommit) { try db.upsert(unknown) }
        var explicit = row("new", nil)
        explicit.canonicalURL = unknown.canonicalURL
        try db.upsert(explicit)
        #expect(try db.scopedLibrary(.device).rows.map(\.id) == ["new"])
        try db.setShareRecipient(alpha)
        let signed = try db.scopedLibrary(.account(alpha))
        #expect(!signed.hasUnverifiedDeviceSaves && signed.rows.map(\.id) == ["alpha"])
        #expect(try store.fetchItem(id: owned.id)?.id == owned.id)
        #expect(try store.fetchItem(id: other.id) == nil)
        #expect(try db.fetchItem(id: other.id)?.id == other.id)
        #expect(try db.legacyAnnotationOwners(.account(alpha)) == [owned.id: owned.articleID])
        #expect(try db.searchOffline(query: "unknown", owner: alpha).isEmpty)
        #expect(try db.fetchItem(id: unknown.id)?.note == unknown.note)
        #expect(try db.fetchPendingImports().first?.idempotencyKey == old.idempotencyKey)
        #expect(try db.fetchPendingImports().first?.ownerKey == nil)
    }

    @Test func verifiedErasureRollsBackAsOneUnitAndThenRemovesOnlyThatAccount() throws {
        let db = try ReaderPodDatabase.inMemory()
        try seed(db, "guest", nil)
        try seed(db, "alpha", alpha)
        try seed(db, "beta", beta)
        #expect(throws: LibrarySyncError.staleCommit) { try db.eraseVerifiedLibrary(owner: alpha) }
        try db.setShareRecipient(alpha)
        try db.dbWriter.write { connection in
            try connection.execute(sql: """
                CREATE TRIGGER stop_cleanup BEFORE DELETE ON local_library_items
                WHEN OLD.id='alpha' BEGIN SELECT RAISE(ABORT,'fixture rollback'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try db.eraseVerifiedLibrary(owner: alpha) }
        #expect(try db.scopedAnnotations(.account(alpha)) == Data("alpha".utf8))
        #expect(try db.searchOffline(query: "SensitiveContent", owner: alpha).map(\.id) == ["alpha"])
        #expect(try db.fetchPendingImports().count == 3)
        try db.dbWriter.write { connection in try connection.execute(sql: "DROP TRIGGER stop_cleanup") }
        try db.eraseVerifiedLibrary(owner: alpha)
        #expect(try db.fetchItem(id: "alpha") == nil)
        #expect(try db.fetchPendingImports().count == 2)
        try db.setShareRecipient(alpha)
        #expect(try db.scopedAnnotations(.account(alpha)) == nil)
        #expect(try db.scopedLibrary(.account(alpha)).rows.isEmpty)
        try db.setShareRecipient("guest-v1")
        #expect(try db.scopedAnnotations(.device) == Data("guest".utf8))
        #expect(try db.searchOffline(query: "SensitiveContent").map(\.id) == ["guest"])
        try db.setShareRecipient(beta)
        #expect(try db.scopedAnnotations(.account(beta)) == Data("beta".utf8))
        #expect(try db.searchOffline(query: "SensitiveContent", owner: beta).map(\.id) == ["beta"])
    }
}

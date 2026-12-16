import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

private enum FeedFixture {
    static let first = String(repeating: "a", count: 64)
    static let second = String(repeating: "b", count: 64)
    static let a = LibraryScope.account(first)
    static let b = LibraryScope.account(second)
    static let active = Data(#"{"subscriptions":[{"id":"a"},{"id":"b"}]}"#.utf8)
    static let retained = Data(#"{"subscriptions":[{"id":"b"}]}"#.utf8)
    static let empty = Data(#"{"subscriptions":[]}"#.utf8)

    static func seed(_ db: ReaderPodDatabase, _ scope: LibraryScope) throws -> String {
        try db.setShareRecipient(scope.recipient)
        return try db.commitFeedSnapshot(active, scope: scope, expected: nil).generation
    }

    static func item(_ id: String, owner: String? = first) -> LocalLibraryRecord {
        LocalLibraryRecord(
            id: id, articleID: "art-" + id, canonicalURL: "https://example.org/" + id,
            sourceDomain: "example.org", title: "Story " + id, state: "inbox",
            readOwnerKey: owner, savedVia: "rss", importStatus: "queued"
        )
    }
}

@Test("A feed callback requires both the current account and the exact committed subscription generation")
func feedLeaseAndMembershipArePositive() throws {
    let db = try ReaderPodDatabase.inMemory()
    let store = LibraryStore(database: db)
    let generation = try FeedFixture.seed(db, FeedFixture.a)
    let pending = FeedEntryOrigin(scope: FeedFixture.a, generation: generation, subscriptionID: "a")
    let item = FeedFixture.item("late")
    let replacement = try db.commitFeedSnapshot(FeedFixture.retained, scope: FeedFixture.a, expected: generation)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cacheLibraryBody(for: item, blocks: [], transcript: [], feedOrigin: pending)
    }
    let unknown = FeedEntryOrigin(scope: FeedFixture.a, generation: replacement.generation, subscriptionID: "a")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cacheLibraryBody(for: item, blocks: [], transcript: [], feedOrigin: unknown)
    }
    #expect(try db.fetchItem(id: item.id) == nil)
    try db.setShareRecipient(FeedFixture.second)
    #expect(throws: LibrarySyncError.staleCommit) { try db.feedSnapshot(FeedFixture.a) }
    #expect(throws: LibrarySyncError.staleCommit) {
        try db.commitFeedSnapshot(FeedFixture.active, scope: FeedFixture.a, expected: replacement.generation)
    }
    #expect(try db.feedSnapshot(FeedFixture.b).payload == nil)
    try db.setShareRecipient(nil)
    #expect(throws: LibrarySyncError.staleCommit) { try db.feedSnapshot(.device) }
    try db.setShareRecipient(FeedFixture.first)
    #expect(try db.feedSnapshot(FeedFixture.a).payload == FeedFixture.retained)
}

@Test("Only pristine local rows with a receipt for the retired subscription may be cleared")
func unsubscribeCannotDeleteSameDomainOrUserActivity() throws {
    let db = try ReaderPodDatabase.inMemory()
    let store = LibraryStore(database: db)
    let generation = try FeedFixture.seed(db, FeedFixture.a)
    let origin = FeedEntryOrigin(scope: FeedFixture.a, generation: generation, subscriptionID: "a")
    let other = FeedEntryOrigin(scope: FeedFixture.a, generation: generation, subscriptionID: "b")
    var rows: [LocalLibraryRecord] = []
    for key in ["plain", "sibling", "legacy", "annotated", "note", "pinned", "tagged", "starred",
                "manual-unread", "progress", "archived", "queued", "stale", "pending-note"] {
        var item = FeedFixture.item(key)
        if key == "legacy" {
            try db.upsert(item)
        } else {
            try store.cacheLibraryBody(
                for: item, blocks: [], transcript: [], feedOrigin: key == "sibling" ? other : origin
            )
        }
        switch key {
        case "note": item.note = "keep"
        case "pinned": item.isPinned = true
        case "tagged": item.tags = ["Keep"]
        case "starred": item.isFavorite = true
        case "manual-unread": item.readCompleted = false
        case "progress": item.progressLocatorID = "P1"
        case "archived": item.state = "archive"
        case "queued": item.state = "queue"
        case "pending-note": item.notePending = true
        default: break
        }
        rows.append(item)
        if key == "stale" { item.note = "From the other window" }
        try db.upsert(item)
    }
    try db.storeAnnotations(Data(#"[{"itemID":"annotated"}]"#.utf8), scope: FeedFixture.a)
    #expect(try db.unreadFeedCount(other) == 1)
    let retired = try db.commitFeedSnapshot(
        FeedFixture.retained, scope: FeedFixture.a, expected: generation,
        clearSubscription: "a", candidates: rows
    )
    #expect(retired.removed == Set(["plain"]))
    for item in rows where item.id != "plain" {
        #expect(try db.fetchItem(id: item.id) != nil)
    }
    #expect(try db.fetchItem(id: "plain") == nil)
    #expect(try db.fetchItem(id: "stale")?.note == "From the other window")
}

@Test("A failed feed commit rolls back both item deletion and the ownership receipt, then retries exactly")
func feedCommitFailureRollsBack() throws {
    let db = try ReaderPodDatabase.inMemory()
    let generation = try FeedFixture.seed(db, .device)
    let record = FeedFixture.item("guest", owner: nil)
    let source = FeedEntryOrigin(scope: .device, generation: generation, subscriptionID: "a")
    try LibraryStore(database: db).cacheLibraryBody(for: record, blocks: [], transcript: [], feedOrigin: source)
    try db.dbWriter.write { conn in
        try conn.execute(sql: """
            CREATE TRIGGER reject_follow BEFORE UPDATE ON library_feed_catalog
            BEGIN SELECT RAISE(ABORT, 'synthetic write failure'); END
            """)
    }
    #expect(throws: (any Error).self) {
        try db.commitFeedSnapshot(
            FeedFixture.empty, scope: .device, expected: generation,
            clearSubscription: "a", candidates: [record]
        )
    }
    #expect(try db.feedSnapshot(.device).generation == generation)
    #expect(try db.unreadFeedCount(source) == 1)
    #expect(try db.fetchItem(id: record.id) != nil)
    try db.dbWriter.write { conn in try conn.execute(sql: "DROP TRIGGER reject_follow") }
    let retry = try db.commitFeedSnapshot(
        FeedFixture.empty, scope: .device, expected: generation, clearSubscription: "a", candidates: [record]
    )
    #expect(retry.removed == Set([record.id]))
}

@Test("Verified erasure affects only that account’s follows and preserves the guest catalog and inbox")
func feedAccountErasureIsScoped() throws {
    let db = try ReaderPodDatabase.inMemory()
    let store = LibraryStore(database: db)
    for scope in [LibraryScope.device, FeedFixture.a, FeedFixture.b] {
        let generation = try FeedFixture.seed(db, scope)
        let source = FeedEntryOrigin(scope: scope, generation: generation, subscriptionID: "a")
        try store.cacheLibraryBody(
            for: FeedFixture.item(scope.recipient, owner: scope.owner), blocks: [], transcript: [], feedOrigin: source
        )
    }
    try db.setShareRecipient(FeedFixture.first)
    try db.eraseVerifiedLibrary(owner: FeedFixture.first)
    try db.setShareRecipient(FeedFixture.first)
    #expect(try db.feedSnapshot(FeedFixture.a).payload == nil)
    for scope in [LibraryScope.device, FeedFixture.b] {
        try db.setShareRecipient(scope.recipient)
        #expect(try db.feedSnapshot(scope).payload == FeedFixture.active)
        #expect(try db.scopedLibrary(scope).rows.map(\.id) == [scope.recipient])
    }
}

@Test("Unfollowing with no authority never fabricates a remote ID or reposts a removed subscription")
func feedUnacknowledgedCancellationAndLateResponse() throws {
    var journal = FeedSyncJournal()
    journal.follow(id: "a", url: "https://example.org/a")
    journal.reconcile(active: [])
    #expect(journal.next(active: []) == nil)
    #expect(!journal.hasUnconfirmedRemoval(active: []))

    journal.follow(id: "a", url: "https://example.org/a")
    let follow = try #require(journal.next(active: ["a"]))
    try journal.markIssued(follow, active: ["a"])
    journal.reconcile(active: [])
    journal = try JSONDecoder().decode(FeedSyncJournal.self, from: JSONEncoder().encode(journal))
    #expect(journal.next(active: []) == nil)
    #expect(journal.hasUnconfirmedRemoval(active: []))
    #expect(throws: LibrarySyncError.staleCommit) {
        try journal.acknowledge(follow, receiptID: "example.org", active: [])
    }
    let remote = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    try journal.acknowledge(follow, receiptID: remote, active: [])
    let remove = try #require(journal.next(active: []))
    #expect(remove == .unfollow(localID: "a", receiptID: remote))
    try journal.markIssued(remove, active: [])
    try journal.acknowledge(remove, active: ["a"])
    #expect(journal.next(active: ["a"]) == follow)
}

@Test("Different local aliases of one server feed cannot remove each other")
func feedAliasReceiptDeduplication() throws {
    var journal = FeedSyncJournal()
    let active: Set<String> = ["a", "b"]
    for id in active { journal.follow(id: id, url: "https://example.org/" + id) }
    for _ in active {
        let operation = try #require(journal.next(active: active))
        try journal.markIssued(operation, active: active)
        try journal.acknowledge(operation, receiptID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", active: active)
    }
    journal.reconcile(active: ["b"])
    #expect(journal.next(active: ["b"]) == nil)
    journal.reconcile(active: [])
    #expect(journal.next(active: []) == .unfollow(localID: "b", receiptID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"))
}

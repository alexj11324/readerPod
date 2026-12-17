import Foundation
import Testing
@testable import ReaderPodCore

@Test func ordinaryImportOutboxNeverAdoptsLegacyOrReconcilesByURL() throws {
    let db = try ReaderPodDatabase.inMemory()
    let queue = OwnedOrdinaryImportOutbox(database: db)
    let ownerA = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "issuer-a/subject-a"))
    let ownerB = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "issuer-a/subject-b"))
    let sameURL = "https://example.org/same"
    let legacy = PendingImportRecord(idempotencyKey: "legacy-key", submittedURL: sameURL, savedVia: "manual")
    try db.enqueuePendingImport(legacy)
    let a = PendingImportRecord(idempotencyKey: "original-a-key", submittedURL: sameURL, savedVia: "manual", note: "A")
    let b = PendingImportRecord(idempotencyKey: "original-b-key", submittedURL: sameURL, savedVia: "manual", note: "B")
    try queue.enqueue(a, owner: ownerA)
    #expect(try queue.pending(owner: ownerB).isEmpty)
    try queue.enqueue(b, owner: ownerB)
    #expect(try !queue.acknowledge(a.idempotencyKey, owner: ownerB))
    #expect(try queue.pending(owner: ownerA) == [a])
    #expect(try queue.pending(owner: ownerB) == [b])
    #expect(try queue.acknowledge(a.idempotencyKey, owner: ownerA))
    #expect(try queue.pending(owner: ownerA).isEmpty)
    #expect(try queue.pending(owner: ownerB) == [b])
    #expect(try db.fetchPendingImports() == [legacy])
}

@Test func ordinaryImportIdentityIsOwnerPlusKeyAndAnIntentCannotBeReplaced() throws {
    let db = try ReaderPodDatabase.inMemory()
    let queue = OwnedOrdinaryImportOutbox(database: db)
    let a = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/a"))
    let b = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/b"))
    let key = "same-stable-key"
    let original = PendingImportRecord(idempotencyKey: key, submittedURL: "https://example.org/a", note: "first A")
    let other = PendingImportRecord(idempotencyKey: key, submittedURL: "https://example.org/a", note: "first B")
    let attemptedReplacement = PendingImportRecord(idempotencyKey: key, submittedURL: "https://example.org/changed")
    try queue.enqueue(original, owner: a)
    try queue.enqueue(other, owner: b)
    #expect(throws: (any Error).self) { try queue.enqueue(attemptedReplacement, owner: a) }
    #expect(try queue.pending(owner: a) == [original])
    #expect(try queue.acknowledge(key, owner: a))
    #expect(try queue.pending(owner: b) == [other])
}

@Test func ordinaryReceiptPreservesExactAccountAndNeverMatchesAnotherPendingURL() throws {
    let db = try ReaderPodDatabase.inMemory()
    let queue = OwnedOrdinaryImportOutbox(database: db)
    let a = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/a"))
    let b = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/b"))
    let row = PendingImportRecord(idempotencyKey: "original-key", submittedURL: "https://example.org/same", note: "Private")
    try queue.enqueue(row, owner: a)
    try queue.enqueue(row, owner: b)
    #expect(try queue.recordReceipt("remote-a", for: row.idempotencyKey, owner: a))
    #expect(try queue.pending(owner: a).isEmpty)
    #expect(try queue.receiptItemIDs(owner: a) == ["remote-a"])
    #expect(try queue.receiptItemIDs(owner: b).isEmpty)
    #expect(try queue.pending(owner: b) == [row])
    #expect(try !queue.recordReceipt("other-item", for: row.idempotencyKey, owner: a))
}

@Test func ordinaryIntentAndUnassignedRowsSurviveSignOutAndDatabaseReopen() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("outbox.sqlite").path
    let a = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/a"))
    let b = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/b"))
    let one = PendingImportRecord(idempotencyKey: "alice-original", submittedURL: "https://example.org/same", savedVia: "manual")
    let two = PendingImportRecord(idempotencyKey: "bob-original", submittedURL: one.submittedURL, savedVia: "manual")
    let legacy = PendingImportRecord(idempotencyKey: "legacy-original", submittedURL: one.submittedURL, savedVia: "manual")
    do {
        let db = try ReaderPodDatabase.atPath(path)
        let queue = OwnedOrdinaryImportOutbox(database: db)
        try queue.enqueue(one, owner: a)
        try queue.enqueue(two, owner: b)
        try db.enqueuePendingImport(legacy)
        try db.wipeAllTables(preservingUnassignedOrdinaryImports: true)
    }
    let reopened = try ReaderPodDatabase.atPath(path)
    let queue = OwnedOrdinaryImportOutbox(database: reopened)
    #expect(try queue.pending(owner: a) == [one])
    #expect(try queue.pending(owner: b) == [two])
    #expect(try reopened.fetchPendingImports() == [legacy])
}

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

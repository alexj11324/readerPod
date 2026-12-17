import Foundation
import Testing
@testable import ReaderPodCore

private let inFlightFixtureDate = Date(timeIntervalSince1970: 1_765_000_000)

private actor SwitchingAccount {
    var current: String? = "alice-session-1"
    var executed: [String] = []
    func lease() -> String? { current }
    func switchTo(_ next: String) { current = next }
    func send(_ key: String, switchAccount: Bool = true) throws -> ImportResponseDTO {
        executed.append(key)
        if switchAccount { current = "bob-session-1" }
        throw FixtureTimeout()
    }
    func acknowledgeFromTransport(_ key: String, switchAccount: Bool) -> ImportResponseDTO {
        executed.append(key)
        if switchAccount { current = "bob-session-1" }
        let date = Date(timeIntervalSince1970: 1_765_000_000)
        let article = ArticleSummaryDTO(
            id: "article-a", sourceType: .web, canonicalURL: "https://fixture.example/same",
            sourceDomain: "fixture.example", title: "Synthetic receipt", authors: ["Author"],
            publishedAt: date, detectedLanguage: "en", accessState: .publicFull,
            fallbackReason: nil, wordCount: 500, durationSeconds: nil, contentVersion: 1
        )
        let item = LibraryItemDTO(
            id: "remote-a", articleID: article.id, state: .queue, queueOrder: 1024,
            isPinned: false, isFavorite: false, tags: [], note: "", progressLocatorID: nil,
            progressRatio: 0, savedVia: .manual, importStatus: .ready, savedAt: date, article: article
        )
        return ImportResponseDTO(deduplicated: false, importJobID: "synthetic-job", libraryItem: item)
    }

    func keys() -> [String] { executed }
}
private struct FixtureTimeout: Error {}

struct SignedOfflineInFlightTests {
    @Test("In-flight A never becomes B's failure, and stale A does not start transport")
    func switchingDuringPinnedRequest() async throws {
        let accounts = SwitchingAccount()
        let captured = LeaseBoundOfflineImport(
            lease: "alice-session-1", current: { await accounts.lease() },
            submitPinned: { _, key in try await accounts.send(key) }
        )
        let payload = ImportContentRequest(url: "https://fixture.example/same", savedVia: .manual)
        await #expect(throws: LeaseBoundOfflineImport<String>.StaleLease.self) {
            try await captured.submit(payload, idempotencyKey: "alice-intent-01")
        }
        await #expect(throws: LeaseBoundOfflineImport<String>.StaleLease.self) {
            try await captured.submit(payload, idempotencyKey: "alice-intent-01")
        }
        #expect(await accounts.keys() == ["alice-intent-01"])

        // Returning to A uses a new lease but resumes exactly the same durable intent.
        let db = try ReaderPodDatabase.inMemory()
        let owner = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/alice"))
        do {
            let queue = OwnedOrdinaryImportOutbox(database: db)
            let row = PendingImportRecord(idempotencyKey: "alice-intent-01", submittedURL: "https://fixture.example/same", createdAt: inFlightFixtureDate)
            try queue.enqueue(row, owner: owner)
            await accounts.switchTo("alice-session-2")
            let resumed = LeaseBoundOfflineImport(
                lease: "alice-session-2", current: { await accounts.lease() },
                submitPinned: { _, key in try await accounts.send(key, switchAccount: false) }
            )
            let recovered = try #require(queue.pending(owner: owner).first)
            await #expect(throws: FixtureTimeout.self) {
                try await resumed.submit(payload, idempotencyKey: recovered.idempotencyKey)
            }
            #expect(await accounts.keys() == ["alice-intent-01", "alice-intent-01"])
        }
    }
}

@Test("A successful but late response cannot remove A's durable key or overwrite B's same-URL work")
func lateSuccessCannotCrossOrdinaryAccount() async throws {
    let db = try ReaderPodDatabase.inMemory()
    let queue = OwnedOrdinaryImportOutbox(database: db)
    let alice = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/alice"))
    let bob = try #require(OwnedOrdinaryImportOutbox.Owner(accountNamespace: "synthetic/bob"))
    let a = PendingImportRecord(idempotencyKey: "alice-intent-01", submittedURL: "https://fixture.example/same", createdAt: inFlightFixtureDate)
    let b = PendingImportRecord(idempotencyKey: "bob-intent-01", submittedURL: a.submittedURL, note: "Bob note", createdAt: inFlightFixtureDate)
    try queue.enqueue(a, owner: alice)
    try queue.enqueue(b, owner: bob)
    let accounts = SwitchingAccount()
    let old = LeaseBoundOfflineImport(
        lease: "alice-session-1", current: { await accounts.lease() },
        submitPinned: { _, key in await accounts.acknowledgeFromTransport(key, switchAccount: true) }
    )
    let payload = ImportContentRequest(url: a.submittedURL, savedVia: .manual)
    await #expect(throws: LeaseBoundOfflineImport<String>.StaleLease.self) {
        try await old.submit(payload, idempotencyKey: a.idempotencyKey)
    }
    #expect(try queue.pending(owner: alice) == [a])
    #expect(try queue.pending(owner: bob) == [b])
    #expect(try queue.receiptItemIDs(owner: bob).isEmpty)
    await accounts.switchTo("alice-session-2")
    let resumed = LeaseBoundOfflineImport(
        lease: "alice-session-2", current: { await accounts.lease() },
        submitPinned: { _, key in await accounts.acknowledgeFromTransport(key, switchAccount: false) }
    )
    let recovered = try #require(queue.pending(owner: alice).first)
    let receipt = try await resumed.submit(payload, idempotencyKey: recovered.idempotencyKey)
    #expect(try queue.recordReceipt(receipt.libraryItem.id, for: recovered.idempotencyKey, owner: alice))
    #expect(try queue.pending(owner: alice).isEmpty)
    #expect(try queue.receiptItemIDs(owner: alice) == ["remote-a"])
    #expect(try queue.pending(owner: bob) == [b])
    #expect(await accounts.keys() == ["alice-intent-01", "alice-intent-01"])
}

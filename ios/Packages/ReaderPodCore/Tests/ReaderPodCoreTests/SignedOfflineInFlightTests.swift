import Testing
@testable import ReaderPodCore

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
            let row = PendingImportRecord(idempotencyKey: "alice-intent-01", submittedURL: "https://fixture.example/same")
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

import Testing
@testable import ReaderPodCore

private actor SwitchingAccount {
    var current: String? = "alice-session-1"
    var executed: [String] = []
    func lease() -> String? { current }
    func switchTo(_ next: String) { current = next }
    func send(_ key: String) throws -> ImportResponseDTO {
        executed.append(key)
        current = "bob-session-1"
        throw FixtureTimeout()
    }
    func keys() -> [String] { executed }
}
private struct FixtureTimeout: Error {}

struct SignedOfflineInFlightTests {
    @Test("In-flight A never becomes B's failure, and stale A does not start transport")
    func switchingDuringPinnedRequest() async {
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
    }
}

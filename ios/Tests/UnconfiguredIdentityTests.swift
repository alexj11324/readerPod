#if DEBUG
import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

@MainActor
final class UnconfiguredIdentityTests: XCTestCase {
    private func requireUncredentialedHost() throws {
        let key = Bundle.main.object(forInfoDictionaryKey: "CLERK_PUBLISHABLE_KEY") as? String
        guard key?.isEmpty != false, LiveServicesManager.apiBaseURL.absoluteString == "http://127.0.0.1:9" else {
            throw XCTSkip("Requires the isolated unconfigured app host. Never invoke an actual sign-in.")
        }
    }

    func testUnconfiguredClientNeverTouchesClerkShared() async throws {
        try requireUncredentialedHost()
        let result = try await ClerkAuthTokenProvider().bearerToken()
        XCTAssertNil(result)
        for path in ["discover/signals", "discover/feed", "discover/related", "discover/preferences"] {
            let url = LiveServicesManager.apiBaseURL.appendingPathComponent(path)
            let credential = try await LiveServicesManager.discoverCredential(endpoint: url, owner: "synthetic")
            XCTAssertNil(credential)
        }
    }

    func testMissingConfigurationRejectsEverySignInBeforeProviderUse() async throws {
        try requireUncredentialedHost()
        for reauthenticate in [false, true] {
            do {
                _ = try await LiveServicesManager.signInWithApple(reauthenticate: reauthenticate)
                XCTFail("No configured Apple session")
            } catch LiveServicesManager.AccountActionError.notConfigured {}
            do {
                _ = try await LiveServicesManager.signInWithGoogle(reauthenticate: reauthenticate)
                XCTFail("No configured Google session")
            } catch LiveServicesManager.AccountActionError.notConfigured {}
        }
        XCTAssertNil(LiveServicesManager.currentUserID)
    }

    private final class SessionHolder {
        var live: DiscoverSignalSession?
        init(_ live: DiscoverSignalSession) { self.live = live }
    }

    func testSignalDoesNotRetryAfterOwnerSwitchLogoutOrReplacement() async throws {
        let original = DiscoverSignalSession(ownerID: "A", epoch: UUID())
        let replacements: [DiscoverSignalSession?] = [
            .init(ownerID: "B", epoch: UUID()), nil, .init(ownerID: "A", epoch: UUID())
        ]
        for replacement in replacements {
            for status in [503, 429, 0] {
                let holder = SessionHolder(original)
                let transport = SwitchingSignalProbe(status) { holder.live = replacement }
                let client = ResilientHTTPClient(configuration: .init(maxRetries: 1),
                                                 transport: transport, sleeper: { _ in })
                let service = LiveDiscoverService(httpClient: client)
                await service.sendSignal(
                    itemURL: "https://fixture.invalid/work", signal: "open",
                    occurredAt: Date(), expected: original, current: { holder.live },
                    authorize: { "synthetic" }
                )
                let sent = await transport.credentials
                XCTAssertEqual(holder.live, replacement)
                XCTAssertEqual(sent, ["Bearer synthetic"])
            }
        }
    }

    func testResetCancelsUnsentSignalsAndReleasesTheirOwnership() async throws {
        try requireUncredentialedHost()
        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        store.sendDiscoverSignal(itemURL: "https://fixture.invalid/work", signal: "open")
        let task = try XCTUnwrap(store.discoverSignalTasks.values.first)
        store.resetDiscoverSession()
        XCTAssertTrue(task.isCancelled)
        XCTAssertTrue(store.discoverSignalTasks.isEmpty)
        await task.value
        XCTAssertTrue(store.discoverSignalTasks.isEmpty)
    }

    func testSignalFromRetiredOwnerCannotDowngradeOrUseUnconfiguredSDK() async throws {
        try requireUncredentialedHost()
        let lease = DiscoverSignalSession(ownerID: "synthetic-owner", epoch: UUID())
        let transport = OfflineProbe()
        let service = LiveDiscoverService(httpClient: ResilientHTTPClient(transport: transport))
        await service.sendSignal(itemURL: "https://fixture.invalid/story", signal: "open",
                                 occurredAt: Date(), expected: lease, current: { lease })
        let sent = await transport.calls
        XCTAssertEqual(sent, 0)
    }
}

private actor OfflineProbe: HTTPTransport {
    private(set) var calls = 0
    func data(for request: URLRequest) throws -> (Data, URLResponse) {
        calls += 1
        throw URLError(.notConnectedToInternet)
    }
}

private actor SwitchingSignalProbe: HTTPTransport {
    let status: Int
    let change: @MainActor @Sendable () -> Void
    private(set) var credentials: [String] = []

    init(_ status: Int, _ change: @escaping @MainActor @Sendable () -> Void) {
        self.status = status
        self.change = change
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        credentials.append(request.value(forHTTPHeaderField: "Authorization") ?? "guest")
        if credentials.count == 1 {
            await change()
            if status == 0 { throw URLError(.networkConnectionLost) }
        }
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: url, statusCode: credentials.count == 1 ? status : 200, httpVersion: nil, headerFields: nil
        ))
        return (Data(), response)
    }
}
#endif

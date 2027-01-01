import Foundation
import os
@testable import ReaderPod
import ReaderPodCore
import XCTest

@MainActor
final class HonestErrorsAndFastRefreshTests: XCTestCase {
    func testFolioOfflineContextDoesNotDuplicateAnActualOfflineRefusal() {
        XCTAssertTrue(FolioSheetView.showsOfflineContextBanner(isOffline: true, displayedFailure: nil))
        XCTAssertFalse(FolioSheetView.showsOfflineContextBanner(isOffline: true, displayedFailure: .offline))
        // A distinct refusal still communicates a different problem while offline.
        XCTAssertTrue(FolioSheetView.showsOfflineContextBanner(isOffline: true, displayedFailure: .requestDeclined))
        XCTAssertFalse(FolioSheetView.showsOfflineContextBanner(isOffline: false, displayedFailure: nil))
        XCTAssertFalse(FolioSheetView.showsOfflineContextBanner(isOffline: false, displayedFailure: .offline))
        XCTAssertFalse(FolioSheetView.showsOfflineContextBanner(isOffline: false, displayedFailure: .connectivityRestored))
        XCTAssertNil(FolioError.offline.recoveryAction(at: Date(), isOffline: true))
        XCTAssertNil(FolioError.connectivityRestored.recoveryAction(at: Date(), isOffline: true))
        XCTAssertEqual(FolioError.connectivityRestored.recoveryAction(at: Date(), isOffline: false), .retry)
    }

    func testFolioAdmissionRefusalUsesOneRequestAndNoAlternateThread() async throws {
        let item = LibraryItemViewModel(
            id: UUID().uuidString, articleID: "folio-fixture", sourceType: .web,
            canonicalURL: "https://example.com/essay", sourceDomain: "example.com",
            title: "Fixture essay", authors: ["Fixture"], summary: "Fixture", state: .queue,
            queueOrder: 1, isPinned: false, isFavorite: false, tags: [], note: "",
            accessState: .publicFull, fallbackReason: nil, importStatus: "ready", estimatedMinutes: 1,
            publishedAt: nil, savedAt: Date(), progressLocatorID: nil, progressRatio: 0,
            blocks: [ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: "A genuine readable synthetic paragraph.")],
            transcriptMetadata: nil, transcriptSegments: [], authorAvatarURL: nil
        )
        let base = try XCTUnwrap(URL(string: "https://readerpod.invalid"))
        let cases: [(Int, String, [String: String])] = [
            (402, #"{"code":"QUOTA_EXCEEDED","reason":"FOLIO_LIMIT_EXCEEDED","current_tier":"pro","message":"opaque diagnostic"}"#, [:]),
            (402, #"{"code":"TIER_REQUIRED","required_tier":"plus","current_tier":"free"}"#, [:]),
            (402, "not JSON", [:]),
            (401, #"{"code":"TOKEN_EXPIRED"}"#, [:]),
            (403, #"{"code":"UNKNOWN_SKU"}"#, [:]),
            (429, #"{"code":"RATE_LIMIT_EXCEEDED"}"#, ["Retry-After": "30"]),
            (503, #"{"code":"MEMBERSHIP_UNAVAILABLE"}"#, [:]),
            (503, "", ["X-ReaderPod-Error-Code": "MEMBERSHIP_UNAVAILABLE"]),
            (503, #"{"code":"ACCOUNT_ACCESS_UNAVAILABLE"}"#, [:]),
            (503, #"{"code":"QUOTA_LEDGER_UNAVAILABLE"}"#, [:])
        ]
        for (status, body, headers) in cases {
            FolioAdmissionURLProtocol.prepare(status: status, body: body, headers: headers)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [FolioAdmissionURLProtocol.self]
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let transport = ResilientHTTPClient(configuration: .init(maxRetries: 2, circuitBreakerFailureThreshold: 1),
                                                 transport: session, streamingSession: session, sleeper: { _ in })
            for mode in [nil, "summary"] as [String?] {
                let result = await FolioLiveClient.sendPrompt(
                    prompt: "Explain this", item: item, selectedBlock: nil, allowExternalContext: false,
                    responseLanguage: .en, existingThreadID: nil, mode: mode,
                    transport: transport, tokenProvider: StaticAuthTokenProvider(token: "fixture"), baseURL: base
                )
                guard case .failure(let error) = result else { XCTFail("Expected refusal"); continue }
                XCTAssertFalse(error.allowsAlternateThread)
                XCTAssertFalse(error.userFacingMessage.contains("opaque diagnostic"))
                if status == 401 { XCTAssertEqual(error.recoveryAction(at: Date(), isOffline: false), .signIn(again: true)) }
                if status == 403 || body == "not JSON" { XCTAssertNil(error.recoveryAction(at: Date(), isOffline: false)) }
                if status == 503 { XCTAssertEqual(error.recoveryAction(at: Date(), isOffline: false), .retry) }
                XCTAssertNil(error.recoveryAction(at: Date(), isOffline: true))
            }
            XCTAssertEqual(FolioAdmissionURLProtocol.paths, ["/co-reader/co-reader/ask", "/co-reader/co-reader/summary"])
        }
    }

    func testReaderAIRecoveryUsesActualDeadlineAndOnlyExplicitTier() throws {
        let received = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = received.addingTimeInterval(600)
        let exhausted = FolioError.fromQuota(.quotaExceeded(
            currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: reset,
            retryAfterSeconds: nil, code: "FOLIO_LIMIT_EXCEEDED", serverMessage: "diagnostic"), now: received)
        XCTAssertNil(exhausted.recoveryAction(at: received, isOffline: false))
        XCTAssertEqual(exhausted.confirmedResetAt, reset)
        XCTAssertEqual(exhausted.recoveryAction(at: reset, isOffline: false), .retry)
        XCTAssertNil(exhausted.recoveryAction(at: reset, isOffline: true))
        for elapsed in [received, received.addingTimeInterval(-1)] {
            let boundary = FolioError.fromQuota(.quotaExceeded(
                currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: elapsed, retryAfterSeconds: nil,
                code: "FOLIO_LIMIT_EXCEEDED", serverMessage: nil), now: received)
            XCTAssertEqual(boundary.confirmedResetAt, elapsed)
            XCTAssertEqual(boundary.recoveryAction(at: received, isOffline: false), .retry)
        }
        let paced = FolioError.fromQuota(.quotaExceeded(
            currentTier: .plus, recommendedUpgradeTier: nil, resetAt: received.addingTimeInterval(-1), retryAfterSeconds: 30,
            code: "DAILY_QUOTA_EXCEEDED", serverMessage: nil), now: received)
        XCTAssertNil(paced.recoveryAction(at: received, isOffline: false))
        XCTAssertEqual(paced.recoveryAction(at: received.addingTimeInterval(30), isOffline: false), .retry)
        let trueOffline = FolioLiveClient.mapError(URLError(.notConnectedToInternet))
        XCTAssertEqual(trueOffline, .offline)
        XCTAssertNil(trueOffline.recoveryAction(at: received, isOffline: false))
        XCTAssertNil(FolioLiveClient.mapError(URLError(.dataNotAllowed)).recoveryAction(at: received, isOffline: false))
        XCTAssertEqual(FolioError.connectivityRestored.recoveryAction(at: received, isOffline: false), .retry)
        XCTAssertNil(FolioError.connectivityRestored.recoveryAction(at: received, isOffline: true))
        let explicit = FolioError.fromQuota(.tierRequired(requiredTier: .plus, currentTier: .free,
                                                          code: "TIER_REQUIRED", serverMessage: nil))
        XCTAssertEqual(explicit.recoveryAction(at: received, isOffline: false), .viewPlans(.plus))
    }

    private func makeSampleDirectoryPayload() throws -> Data {
        let item = FeedDirectoryItemDTO(
            id: "test-feed-1",
            title: "Systems Dispatch",
            subtitle: "Distributed systems essays",
            feedURL: "https://systems.example.org/feed.xml",
            siteURL: "https://systems.example.org",
            siteDomain: "systems.example.org",
            language: "en",
            categories: ["popular", "engineering"],
            sourceKind: "feed"
        )
        let response = FeedDirectoryResponseDTO(
            contractVersion: 1,
            capabilities: FeedDirectoryCapabilitiesDTO(rsshubEnabled: false),
            availableLanguages: [FeedDirectoryLanguageCountDTO(code: "en", count: 1)],
            availableCategories: ["popular", "engineering"],
            items: [item],
            writers: [],
            routeBuilders: [],
            starterPacks: [],
            generatedAt: "2026-12-20T00:00:00Z"
        )
        return try JSONEncoder().encode(response)
    }

    private func seedDiskCache(at cacheURL: URL) async throws {
        let payload = try makeSampleDirectoryPayload()
        let primer = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { req in
                let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (payload, http)
            }
        )
        await primer.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: cacheURL.path) && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    private func assertHonestNonOfflineCategory(
        _ category: AppNetworkErrorCategory?,
        expected: AppNetworkErrorCategory,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let resolved = try XCTUnwrap(category, "Expected non-nil error category", file: file, line: line)
        XCTAssertEqual(resolved, expected, file: file, line: line)
        XCTAssertNotEqual(resolved, .offline, file: file, line: line)
        let presentation = resolved.presentation(context: .directory)
        XCTAssertTrue(presentation.shouldPresent, file: file, line: line)
        XCTAssertFalse(presentation.systemImage.isEmpty, file: file, line: line)
        XCTAssertNotEqual(presentation.systemImage, "wifi.slash", "Non-offline failure must never display offline wifi.slash icon", file: file, line: line)
        XCTAssertFalse(presentation.systemImage.localizedCaseInsensitiveContains("wifi"), file: file, line: line)
        XCTAssertFalse(presentation.title.localizedCaseInsensitiveContains("offline"), file: file, line: line)
        XCTAssertFalse(presentation.message.localizedCaseInsensitiveContains("offline"), file: file, line: line)
        XCTAssertFalse(presentation.cachedNotice.localizedCaseInsensitiveContains("offline"), file: file, line: line)
    }

    func testFeedDirectoryHTTP503WithCacheNeverClaimsOffline() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-honest-503-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)
        try await seedDiskCache(at: cacheURL)

        let service = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { req in
                let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                let http = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"code":"SERVICE_UNAVAILABLE"}"#.utf8), http)
            }
        )

        await service.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        XCTAssertTrue(service.hasLoadedDiskCache)
        try assertHonestNonOfflineCategory(service.staleNoticeCategory, expected: .serverUnavailable(statusCode: 503))
        try assertHonestNonOfflineCategory(service.lastErrorCategory, expected: .serverUnavailable(statusCode: 503))
    }

    func testFeedDirectoryTimeoutAndUnauthorizedAndConnectionLostAreHonestNonOffline() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-honest-cold-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)

        // 1. Timeout
        let timeoutService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { _ in throw URLError(.timedOut) }
        )
        await timeoutService.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        XCTAssertTrue(timeoutService.isColdStartUnavailable)
        try assertHonestNonOfflineCategory(timeoutService.lastErrorCategory, expected: .timedOut)

        // 2. HTTP 401
        let authService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { req in
                let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                let http = HTTPURLResponse(url: url, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(), http)
            }
        )
        await authService.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        try assertHonestNonOfflineCategory(authService.lastErrorCategory, expected: .unauthorized)

        // 3. Raw -1005 networkConnectionLost while online -> .connectionInterrupted, NEVER .offline
        let lostOnlineService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { _ in throw URLError(.networkConnectionLost) }
        )
        await lostOnlineService.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        try assertHonestNonOfflineCategory(lostOnlineService.lastErrorCategory, expected: .connectionInterrupted)
    }

    func testFeedDirectoryIgnoresURLAndTaskCancellationSilently() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-honest-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)
        try await seedDiskCache(at: cacheURL)

        let cancelService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { _ in throw URLError(.cancelled) }
        )
        await cancelService.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        XCTAssertNil(cancelService.staleNoticeCategory)
        XCTAssertNil(cancelService.lastErrorCategory)
        XCTAssertFalse(cancelService.isColdStartUnavailable)
    }

    func testAppErrorCategorizableExtensionsMapDomainErrorsHonestly() {
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(IntegrationsError.serverError(statusCode: 503, message: "Backend down"), isDeviceOffline: false),
            .serverUnavailable(statusCode: 503)
        )
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(IntegrationsError.readerPodSignInRequired("Sign in"), isDeviceOffline: false),
            .unauthorized
        )
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(ExtractionError.httpStatus(429), isDeviceOffline: false),
            .rateLimited(retryAfter: nil)
        )
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(RSSFeedFetcherError.httpError(502), isDeviceOffline: false),
            .serverUnavailable(statusCode: 502)
        )
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(FolioError.timedOut, isDeviceOffline: true),
            .timedOut
        )
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(FolioError.networkUnavailable, isDeviceOffline: false),
            .connectionInterrupted
        )
        XCTAssertEqual(
            AppNetworkErrorCategory.classify(FolioError.networkUnavailable, isDeviceOffline: true),
            .offline
        )
    }

    func testStarterPackCoordinatorIgnoresURLErrorCancelledWithoutCountingFailure() async {
        let item = FeedDirectoryItemDTO(
            id: "cancel-source-1",
            title: "Cancel Test Feed",
            subtitle: "Test",
            feedURL: "https://cancel.example.org/feed",
            siteURL: "https://cancel.example.org",
            siteDomain: "cancel.example.org",
            language: "en",
            categories: ["popular"],
            sourceKind: "feed"
        )
        let pack = FeedStarterPackDTO(
            id: "pack-cancel",
            slug: "pack-cancel",
            title: ["en": "Pack"],
            subtitle: ["en": "Sub"],
            icon: "books.vertical",
            accentToken: "slate",
            languages: ["en"],
            itemIDs: [item.id],
            items: [item]
        )
        let coordinator = StarterPackBatchCoordinator(
            pack: pack,
            rsshubEnabled: false,
            isAlreadyFollowed: { _ in false }
        )
        let outcome = await coordinator.followSelected { _ -> Result<Void, Error> in
            .failure(URLError(.cancelled))
        }
        XCTAssertEqual(outcome.failedCount, 0)
        XCTAssertEqual(outcome.succeededCount, 0)
        XCTAssertEqual(coordinator.state(for: item.id), StarterPackRowState.idle(selected: true))
    }
}

private final class FolioAdmissionURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Fixture { var status = 402; var body = ""; var headers: [String: String] = [:]; var paths: [String] = [] }
    private static let fixture = OSAllocatedUnfairLock(initialState: Fixture())
    static var paths: [String] { fixture.withLock { $0.paths } }
    static func prepare(status: Int, body: String, headers: [String: String]) {
        fixture.withLock { $0 = Fixture(status: status, body: body, headers: headers) }
    }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "readerpod.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let value = Self.fixture.withLock { state in state.paths.append(url.path); return state }
        guard let response = HTTPURLResponse(url: url, statusCode: value.status, httpVersion: nil, headerFields: value.headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(value.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

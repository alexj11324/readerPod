import Foundation
@testable import ReaderPod
import ReaderPodCore
import XCTest

@MainActor
final class HonestErrorsAndFastRefreshTests: XCTestCase {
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

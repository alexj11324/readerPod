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
        for _ in 0..<40 where !FileManager.default.fileExists(atPath: cacheURL.path) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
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
        XCTAssertEqual(service.staleNoticeCategory, .serverUnavailable(statusCode: 503))
        XCTAssertEqual(service.lastErrorCategory, .serverUnavailable(statusCode: 503))
        XCTAssertNotEqual(service.staleNoticeCategory, .offline)
        let presentation = service.staleNoticeCategory?.presentation(context: .directory)
        XCTAssertEqual(presentation?.systemImage, "exclamationmark.icloud")
        XCTAssertFalse(presentation?.cachedNotice.lowercased().contains("offline") ?? true)
    }

    func testFeedDirectoryTimeoutAndUnauthorizedAndConnectionLostAreHonestNonOffline() async {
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
        XCTAssertEqual(timeoutService.lastErrorCategory, .timedOut)
        XCTAssertEqual(timeoutService.lastErrorCategory?.systemImage, "clock.badge.exclamationmark")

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
        XCTAssertEqual(authService.lastErrorCategory, .unauthorized)
        XCTAssertEqual(authService.lastErrorCategory?.systemImage, "person.crop.circle.badge.exclamationmark")

        // 3. Raw -1005 networkConnectionLost while online -> .connectionInterrupted, NEVER .offline
        let lostOnlineService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { _ in throw URLError(.networkConnectionLost) }
        )
        await lostOnlineService.loadDirectoryIfNeeded(languages: ["en"], isDeviceOffline: false)
        XCTAssertEqual(lostOnlineService.lastErrorCategory, .connectionInterrupted)
        XCTAssertEqual(lostOnlineService.lastErrorCategory?.systemImage, "exclamationmark.icloud")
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

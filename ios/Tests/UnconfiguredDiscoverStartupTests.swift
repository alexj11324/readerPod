#if DEBUG
import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

@MainActor
final class UnconfiguredDiscoverStartupTests: XCTestCase {
    func testUnconfiguredClerkNeverTouchesSDKOrDispatchesDiscover() async throws {
        let vendorKeys = ["CLERK_PUBLISHABLE_KEY", "REVENUECAT_PUBLIC_API_KEY", "POSTHOG_PROJECT_TOKEN"]
        guard LiveServicesManager.apiBaseURL.absoluteString == "http://127.0.0.1:9",
              vendorKeys.allSatisfy({ (Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "").isEmpty }) else {
            throw XCTSkip("Requires the actual blank-key offline app host.")
        }

        LiveServicesManager.configureIfNeeded()
        let token = try await ClerkAuthTokenProvider().bearerToken()
        XCTAssertNil(token, "An unconfigured host has no Clerk session")
        XCTAssertNil(LiveDiscoverService.loadCachedFeedSnapshot(), "Signed-out startup must not hydrate a prior feed")

        let transport = NoDiscoverHTTPTransport()
        let service = LiveDiscoverService(httpClient: ResilientHTTPClient(transport: transport))
        let feed = await service.fetchFeed()
        let refreshed = await service.fetchFeed(forceRefresh: true)
        XCTAssertEqual(feed, .unavailable)
        XCTAssertEqual(refreshed, .unavailable)
        await service.sendSignal(itemURL: "https://fixture.invalid/example", signal: "open")
        let related = await service.fetchRelated(url: "https://fixture.invalid/example", title: "Fixture")
        XCTAssertTrue(related.isEmpty)

        let calls = await transport.calls
        XCTAssertEqual(calls, 0, "No protected Discover operation may fall through to anonymous HTTP")
    }

    func testDiskFeedRequiresExactOwnerScopeAndIgnoresUnownedLegacyBytes() throws {
        XCTAssertEqual(LiveDiscoverService.cacheFileURL?.lastPathComponent, "discover_feed_owner_v2.json")
        let endpoint = try XCTUnwrap(URL(string: "https://fixture.invalid/v1"))
        let scopeA = LiveDiscoverService.cacheOwnerKey(for: "owner-a", endpoint: endpoint)
        let scopeB = LiveDiscoverService.cacheOwnerKey(for: "owner-b", endpoint: endpoint)
        let otherEndpoint = try XCTUnwrap(URL(string: "https://other-fixture.invalid/v1"))
        let scopeOtherEndpoint = LiveDiscoverService.cacheOwnerKey(for: "owner-a", endpoint: otherEndpoint)
        XCTAssertNotEqual(scopeA, scopeB)
        XCTAssertNotEqual(scopeA, scopeOtherEndpoint)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let clock = Date(timeIntervalSince1970: 1_700_000_000)
        let cacheTime = clock.addingTimeInterval(-30)
        let card = LiveDiscoverCard(catalogItemID: "fixture-owner-a", articleID: "fixture-work",
                                    canonicalURL: "https://fixture.invalid/reader", title: "Owner A offline fixture",
                                    summary: "Synthetic local data", sourceName: "Fixture", sourceDomain: "fixture.invalid")
        let section = LiveDiscoverSection(sectionKey: "top_picks", title: "Owner A offline section", cards: [card])
        let response = LiveDiscoverFeedResponse(personalizationState: "fixture", sections: [section])
        let old = CachedDiscoverFeedEnvelope(cachedAt: cacheTime, topicsKey: "science", response: response, ownerKey: nil)
        let legacyBytes = try encoder.encode(old)
        XCTAssertNil(try CachedDiscoverFeedEnvelope.decodeOwned(from: legacyBytes, ownerKey: scopeA))

        let ownedByA = CachedDiscoverFeedEnvelope(cachedAt: cacheTime, topicsKey: "science", response: response, ownerKey: scopeA)
        let ownedBytes = try encoder.encode(ownedByA)
        let restored = try XCTUnwrap(CachedDiscoverFeedEnvelope.decodeOwned(from: ownedBytes, ownerKey: scopeA))
        let freshHit = restored.freshResponse(topicsKey: "science", now: clock, ttl: 1800, forceRefresh: false)
        XCTAssertEqual(freshHit?.sections.first?.title, section.title)
        XCTAssertEqual(freshHit?.sections.first?.cards.first?.title, card.title)
        XCTAssertNil(restored.freshResponse(topicsKey: "science", now: clock, ttl: 1800, forceRefresh: true))
        XCTAssertNil(restored.freshResponse(topicsKey: "history", now: clock, ttl: 1800, forceRefresh: false))
        XCTAssertNil(restored.freshResponse(topicsKey: "science", now: clock.addingTimeInterval(1800), ttl: 1800, forceRefresh: false))
        XCTAssertNil(try CachedDiscoverFeedEnvelope.decodeOwned(from: ownedBytes, ownerKey: scopeB))
        XCTAssertNil(try CachedDiscoverFeedEnvelope.decodeOwned(from: ownedBytes, ownerKey: scopeOtherEndpoint))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let ownerCache = root.appendingPathComponent("discover_feed_owner_v2.json")
        let legacyCache = root.appendingPathComponent("discover_feed_v1.json")
        try legacyBytes.write(to: legacyCache)
        try ownedBytes.write(to: ownerCache)
        XCTAssertFalse(try LiveDiscoverService.removeMatchingFeedCache(ownerKey: scopeB, at: ownerCache))
        XCTAssertEqual(try Data(contentsOf: ownerCache), ownedBytes)
        XCTAssertTrue(try LiveDiscoverService.removeMatchingFeedCache(ownerKey: scopeA, at: ownerCache))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ownerCache.path))
        XCTAssertEqual(try Data(contentsOf: legacyCache), legacyBytes)
    }

    func testLateCachedOrLiveResultCannotResurrectANewerDenial() {
        var order = DiscoverRequestOrdering()
        let earlier = order.begin()
        let denied = order.begin()

        XCTAssertTrue(order.accept(.authorizationDenied, for: denied))
        XCTAssertFalse(order.accept(.cached, for: earlier))
        XCTAssertFalse(order.accept(.live, for: earlier))
        let laterCached = order.begin()
        XCTAssertFalse(order.accept(.cached, for: laterCached))
        XCTAssertTrue(order.cacheDenied)

        let laterLive = order.begin()
        XCTAssertTrue(order.accept(.live, for: laterLive))
        XCTAssertFalse(order.accept(.authorizationDenied, for: denied))
        XCTAssertFalse(order.cacheDenied)
    }

    func testAnActualDenialAlsoClearsNewerCacheOnlyPresentation() {
        var order = DiscoverRequestOrdering()
        let actualNetwork = order.begin()
        let cacheOnly = order.begin()
        XCTAssertTrue(order.accept(.cached, for: cacheOnly))
        XCTAssertTrue(order.accept(.authorizationDenied, for: actualNetwork))
        XCTAssertTrue(order.cacheDenied)

        var replacement = DiscoverRequestOrdering()
        let new = replacement.begin()
        XCTAssertFalse(replacement.accept(.live, for: actualNetwork))
        XCTAssertTrue(replacement.accept(.live, for: new))
    }

    func testAuthorizationDenialIsNotAnOfflineOrOrdinaryServerFailure() {
        XCTAssertTrue(LiveDiscoverService.isAuthorizationDenial(401))
        XCTAssertTrue(LiveDiscoverService.isAuthorizationDenial(403))
        XCTAssertFalse(LiveDiscoverService.isAuthorizationDenial(503))
        XCTAssertFalse(LiveDiscoverService.isAuthorizationDenial(429))
        XCTAssertFalse(LiveDiscoverService.isAuthorizationDenial(200))
    }
}

private actor NoDiscoverHTTPTransport: HTTPTransport {
    private(set) var calls = 0

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        calls += 1
        throw URLError(.notConnectedToInternet)
    }
}
#endif

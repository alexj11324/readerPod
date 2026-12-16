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
        XCTAssertNil(DiscoverRequestOrdering().cachedFeed, "A new process must not hydrate a prior Discover feed")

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

    private func makeFeed() throws -> CachedDiscoverFeed {
        let endpoint = try XCTUnwrap(URL(string: "https://fixture.invalid/v1"))
        let ownerA = LiveServicesManager.ClerkSessionLease(owner: "owner-a", sessionID: "session-a")
        let card = LiveDiscoverCard(catalogItemID: "fixture-owner-a", articleID: "fixture-work",
                                    canonicalURL: "https://fixture.invalid/reader", title: "Owner A offline fixture",
                                    summary: "Synthetic local data", sourceName: "Fixture", sourceDomain: "fixture.invalid")
        let section = LiveDiscoverSection(sectionKey: "top_picks", title: "Owner A offline section", cards: [card])
        let response = LiveDiscoverFeedResponse(personalizationState: "fixture", sections: [section])
        let captured = Date(timeIntervalSince1970: 1_700_000_000)
        return CachedDiscoverFeed(cachedAt: captured, topicsKey: "science", response: response,
                                  lease: ownerA, apiBase: endpoint)
    }

    func testInMemoryFeedRequiresExactLeaseAndBackend() throws {
        let feed = try makeFeed()
        let endpoint = feed.apiBase
        let clock = feed.cachedAt.addingTimeInterval(30)
        let ownerB = LiveServicesManager.ClerkSessionLease(owner: "owner-b", sessionID: "session-b")
        let newSessionA = LiveServicesManager.ClerkSessionLease(owner: "owner-a", sessionID: "new-session-a")
        let otherEndpoint = try XCTUnwrap(URL(string: "https://other-fixture.invalid/v1"))

        var order = DiscoverRequestOrdering()
        XCTAssertNil(order.cachedFeed)
        let signed = order.begin()
        XCTAssertTrue(order.accept(.live(feed), for: signed))
        let accepted = try XCTUnwrap(order.cachedFeed)
        XCTAssertTrue(accepted.matches(lease: feed.lease, apiBase: endpoint))
        XCTAssertFalse(accepted.matches(lease: ownerB, apiBase: endpoint))
        XCTAssertFalse(accepted.matches(lease: newSessionA, apiBase: endpoint))
        XCTAssertFalse(accepted.matches(lease: feed.lease, apiBase: otherEndpoint))

        let fresh = accepted.freshResponse(topicsKey: "science", now: clock, ttl: 1800, forceRefresh: false)
        XCTAssertEqual(fresh?.sections.first?.title, "Owner A offline section")
        XCTAssertEqual(fresh?.sections.first?.cards.first?.title, "Owner A offline fixture")
        XCTAssertNil(accepted.freshResponse(topicsKey: "science", now: clock, ttl: 1800, forceRefresh: true))
        XCTAssertNil(accepted.freshResponse(topicsKey: "history", now: clock, ttl: 1800, forceRefresh: false))
        XCTAssertNil(accepted.freshResponse(topicsKey: "science", now: clock.addingTimeInterval(1800), ttl: 1800, forceRefresh: false))
        XCTAssertNil(DiscoverRequestOrdering().cachedFeed, "A replacement process or lease cannot rehydrate the feed")
    }

    func testLateCachedOrLiveResultCannotResurrectANewerDenial() throws {
        let feed = try makeFeed()
        var order = DiscoverRequestOrdering()
        let accepted = order.begin()
        XCTAssertTrue(order.accept(.live(feed), for: accepted))
        XCTAssertEqual(order.cachedFeed, feed)
        let earlier = order.begin()
        let denied = order.begin()

        XCTAssertTrue(order.accept(.authorizationDenied, for: denied))
        XCTAssertFalse(order.accept(.cached, for: earlier))
        XCTAssertFalse(order.accept(.live(feed), for: earlier))
        let laterCached = order.begin()
        XCTAssertFalse(order.accept(.cached, for: laterCached))
        XCTAssertTrue(order.cacheDenied)
        XCTAssertNil(order.cachedFeed)

        let laterLive = order.begin()
        XCTAssertTrue(order.accept(.live(feed), for: laterLive))
        XCTAssertFalse(order.accept(.authorizationDenied, for: denied))
        XCTAssertFalse(order.cacheDenied)
        XCTAssertEqual(order.cachedFeed, feed)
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
        XCTAssertFalse(replacement.accept(.live(nil), for: actualNetwork))
        XCTAssertTrue(replacement.accept(.live(nil), for: new))
        XCTAssertNil(replacement.cachedFeed)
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

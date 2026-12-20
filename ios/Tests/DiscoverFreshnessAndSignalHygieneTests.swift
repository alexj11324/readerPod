import Foundation
import os
@testable import ReaderPod
import ReaderPodCore
import Testing

@Suite("Discover Freshness, Exposure-Signal & Offline Cache Hygiene")
@MainActor
struct DiscoverFreshnessAndSignalHygieneTests {
    // MARK: - Deterministic Test Doubles (Zero sleep(), Zero Real Network)

    private final class MockClock: Sendable {
        private let currentDate: OSAllocatedUnfairLock<Date>

        init(_ initial: Date = Date(timeIntervalSince1970: 1_770_000_000)) {
            self.currentDate = OSAllocatedUnfairLock(initialState: initial)
        }

        func now() -> Date {
            currentDate.withLock { $0 }
        }

        func advance(by seconds: TimeInterval) {
            currentDate.withLock { $0 = $0.addingTimeInterval(seconds) }
        }
    }

    private struct CapturedRequest: Sendable {
        let url: URL
        let method: String
        let cachePolicy: URLRequest.CachePolicy
        let bodyData: Data?
    }

    private final class StubHTTPTransport: HTTPTransport, Sendable {
        private struct State: Sendable {
            var requests: [CapturedRequest] = []
            var feedResponses: [Result<(Data, Int), Error>] = []
            var signalStatusCode: Int = 202
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func enqueueFeedResponse(_ response: LiveDiscoverFeedResponse, statusCode: Int = 200) throws {
            let data = try JSONEncoder().encode(response)
            state.withLock { $0.feedResponses.append(.success((data, statusCode))) }
        }

        func enqueueFeedError(_ error: Error) {
            state.withLock { $0.feedResponses.append(.failure(error)) }
        }

        func allRequests() -> [CapturedRequest] {
            state.withLock { $0.requests }
        }

        func feedRequests() -> [CapturedRequest] {
            allRequests().filter { $0.url.path.hasSuffix("/discover/feed") }
        }

        func signalRequests() -> [CapturedRequest] {
            allRequests().filter { $0.url.path.hasSuffix("/discover/signals") }
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            guard let url = request.url else {
                throw URLError(.badURL)
            }
            let captured = CapturedRequest(
                url: url,
                method: request.httpMethod ?? "GET",
                cachePolicy: request.cachePolicy,
                bodyData: request.httpBody
            )
            if url.path.hasSuffix("/discover/signals") {
                let status = state.withLock { s -> Int in
                    s.requests.append(captured)
                    return s.signalStatusCode
                }
                let http = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data(#"{"ok":true,"accepted":true}"#.utf8), http)
            }

            let nextResult: Result<(Data, Int), Error> = state.withLock { s in
                s.requests.append(captured)
                if !s.feedResponses.isEmpty {
                    return s.feedResponses.removeFirst()
                }
                return .failure(URLError(.notConnectedToInternet))
            }

            switch nextResult {
            case .success(let (data, statusCode)):
                let http = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (data, http)
            case .failure(let error):
                throw error
            }
        }
    }

    private func makeCard(
        id: String,
        url: String,
        title: String,
        domain: String = "essays.example.com",
        topics: [String] = ["history", "medicine"]
    ) -> LiveDiscoverCard {
        LiveDiscoverCard(
            catalogItemID: id,
            articleID: "art-\(id)",
            canonicalURL: url,
            title: title,
            summary: "Summary for \(title)",
            authors: ["Author \(id)"],
            sourceName: domain,
            sourceDomain: domain,
            coverImageURL: "https://cdn.example.com/covers/\(id).jpg",
            topics: topics,
            readingTimeMinutes: 8,
            publishedAt: "2026-12-19T12:00:00Z"
        )
    }

    private func makeMultiSectionFeed(
        topCard: LiveDiscoverCard,
        secondCard: LiveDiscoverCard,
        thirdCard: LiveDiscoverCard
    ) -> LiveDiscoverFeedResponse {
        LiveDiscoverFeedResponse(
            personalizationState: "personalized",
            rankingEngine: "sql_rules_hybrid",
            generatedAt: "2026-12-20T10:00:00Z",
            sections: [
                LiveDiscoverSection(sectionKey: "top_picks", title: "Top Stories", cards: [topCard, secondCard]),
                LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: [topCard, thirdCard]),
                LiveDiscoverSection(sectionKey: "deep_reads", title: "Deep Reads", cards: [topCard, secondCard, thirdCard])
            ]
        )
    }

    private func makeService(
        transport: StubHTTPTransport,
        cacheFileURL: URL,
        clock: MockClock
    ) -> LiveDiscoverService {
        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(defaultTimeout: 5, maxRetries: 0),
            transport: transport,
            sleeper: { _ in },
            nowProvider: { clock.now() }
        )
        return LiveDiscoverService(
            httpClient: client,
            interactiveHTTPClient: client,
            cacheFileURL: cacheFileURL,
            apiBaseURLProvider: { URL(string: "https://api.example.com/v1")! },
            userIDProvider: { "user-discover-test" },
            authTokenProvider: { "tok-discover-test" },
            nowProvider: { clock.now() }
        )
    }

    private func makeTempCacheURL() -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-discover-hygiene-\(UUID().uuidString)", isDirectory: true)
        return (dir, dir.appendingPathComponent("discover_feed_v1.json"))
    }

    private func makeIsolatedStore(discoverService: LiveDiscoverService) throws -> ReaderPodAppStore {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            apiBaseURL: nil,
            overrideOnboardingCompleted: true,
            discoverService: discoverService
        )
        store.dismissedDiscoverTargets = []
        return store
    }

    // MARK: - 1. Passive Cache TTL == 600s (10 min, not 1800s)

    @Test("Passive cache TTL is 600s (not 1800s) and refreshes once expired while preserving offline fallback")
    func passiveCacheTTLIs600Seconds() async throws {
        #expect(LiveDiscoverService.cacheTTLSeconds == 600)
        #expect(LiveDiscoverService.cacheTTLSeconds != 1800)

        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let feedV1 = makeMultiSectionFeed(
            topCard: makeCard(id: "c1", url: "https://example.com/madman", title: "The Madman Who Saved Mothers"),
            secondCard: makeCard(id: "c2", url: "https://example.com/second", title: "Second Essay"),
            thirdCard: makeCard(id: "c3", url: "https://example.com/third", title: "Third Essay")
        )
        let feedV2 = makeMultiSectionFeed(
            topCard: makeCard(id: "c4", url: "https://example.com/fresh", title: "Fresh Rotated Story"),
            secondCard: makeCard(id: "c2", url: "https://example.com/second", title: "Second Essay"),
            thirdCard: makeCard(id: "c3", url: "https://example.com/third", title: "Third Essay")
        )
        try transport.enqueueFeedResponse(feedV1)
        try transport.enqueueFeedResponse(feedV2)

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)

        // Initial fetch caches Feed V1.
        let initial = await service.fetchFeedResult(forceRefresh: false)
        guard case .success(let initialFeed) = initial else {
            Issue.record("Expected initial fetch to succeed")
            return
        }
        #expect(initialFeed.sections.first?.cards.first?.id == "c1")
        #expect(transport.feedRequests().count == 1)

        // Repeated passive reads cannot slide the original ten-minute deadline.
        var elapsed: TimeInterval = 0
        let readTimes: [TimeInterval] = [0, 1, 90, 300, 598, 599, 600]
        for instant in readTimes {
            clock.advance(by: instant - elapsed)
            elapsed = instant
            #expect(!service.isFeedCacheStaleOrExpired())
            let withinTTL = await service.fetchFeedResult(forceRefresh: false)
            guard case .success(let cachedFeed) = withinTTL else {
                Issue.record("Expected cached fetch within TTL to succeed")
                return
            }
            #expect(cachedFeed.sections.first?.cards.first?.id == "c1")
            #expect(transport.feedRequests().count == 1)
        }

        // At 601s (> 600s TTL, well under old 1800s TTL), cache is expired for online refresh
        // yet offline fallback snapshot remains intact.
        clock.advance(by: 601 - elapsed)
        #expect(service.isFeedCacheStaleOrExpired())
        #expect(service.loadCachedFeedSnapshot(allowExpired: false) == nil)
        #expect(service.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.id == "c1")

        let afterTTL = await service.fetchFeedResult(forceRefresh: false)
        guard case .success(let rotatedFeed) = afterTTL else {
            Issue.record("Expected post-TTL fetch to succeed")
            return
        }
        #expect(rotatedFeed.sections.first?.cards.first?.id == "c4")
        #expect(transport.feedRequests().count == 2)
    }

    // MARK: - 2. .open / .save / .dismiss mark cache stale while preserving offline fallback

    @Test(
        "Recording open, save, or dismiss marks cache stale while preserving the offline fallback snapshot",
        arguments: [DiscoverSignalKind.open, .save, .dismiss, .thumbsDown]
    )
    func recordingSignalMarksCacheStaleWhilePreservingOfflineSnapshot(signal: DiscoverSignalKind) async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let card1 = makeCard(id: "c1", url: "https://example.com/madman", title: "The Madman Who Saved Mothers")
        let card2 = makeCard(id: "c2", url: "https://example.com/second", title: "Second Essay")
        let card3 = makeCard(id: "c3", url: "https://example.com/third", title: "Third Essay")
        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card1, secondCard: card2, thirdCard: card3))

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        _ = await service.fetchFeedResult(forceRefresh: false)
        #expect(!service.isFeedCacheStaleOrExpired())

        await service.recordSignal(
            signal,
            itemURL: card1.canonicalURL,
            section: "top_picks",
            topics: card1.topics,
            sourceDomain: card1.sourceDomain
        )

        // Signal POST was sent with expected contract fields.
        let signalReqs = transport.signalRequests()
        #expect(signalReqs.count == 1)
        let body = try #require(signalReqs.first?.bodyData)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["signal"] as? String == signal.rawValue)
        #expect(json["item_url"] as? String == card1.canonicalURL)
        #expect(json["section"] as? String == "top_picks")
        #expect(json["source_domain"] as? String == card1.sourceDomain)

        // Cache is now stale, yet offline fallback payload is preserved on disk and in memory.
        #expect(service.isFeedCacheStaleOrExpired())
        #expect(service.loadCachedFeedSnapshot(allowExpired: false) == nil)
        let fallback = try #require(service.loadCachedFeedSnapshot(allowExpired: true))
        #expect(!fallback.sections.isEmpty)

        // Cold-reloading from disk (simulating app restart) preserves both staleness AND fallback payload.
        let relaunchedService = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(relaunchedService.isFeedCacheStaleOrExpired())
        let relaunchedFallback = try #require(relaunchedService.loadCachedFeedSnapshot(allowExpired: true))
        #expect(!relaunchedFallback.sections.isEmpty)
        if signal.removesItemFromFeedCache {
            let allIDs = relaunchedFallback.sections.flatMap(\.cards).map(\.catalogItemID)
            #expect(!allIDs.contains("c1"))
            #expect(allIDs.contains("c2"))
        } else {
            let allIDs = relaunchedFallback.sections.flatMap(\.cards).map(\.catalogItemID)
            #expect(allIDs.contains("c1"))
        }
    }

    // MARK: - 3. Next fetch after signal hits network; offline/failure falls back cleanly to last cache

    @Test(
        "Next online fetch after open, save, or dismiss hits network; offline failure falls back to cached snapshot",
        arguments: [DiscoverSignalKind.open, .save, .dismiss]
    )
    func nextFetchAfterSignalHitsNetworkAndOfflineFallsBack(signal: DiscoverSignalKind) async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let card1 = makeCard(id: "c1", url: "https://example.com/madman", title: "The Madman Who Saved Mothers")
        let card2 = makeCard(id: "c2", url: "https://example.com/second", title: "Second Essay")
        let card3 = makeCard(id: "c3", url: "https://example.com/third", title: "Third Essay")
        let card4 = makeCard(id: "c4", url: "https://example.com/rotated", title: "Freshly Rotated Top Story")

        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card1, secondCard: card2, thirdCard: card3))
        // Second attempt fails offline.
        transport.enqueueFeedError(URLError(.notConnectedToInternet))
        // Third attempt succeeds online with rotated feed.
        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card4, secondCard: card2, thirdCard: card3))

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        // 1. Hydrate online with Feed V1.
        await store.fetchDiscoverFromCloud(forceRefresh: false)
        #expect(transport.feedRequests().count == 1)
        #expect(store.liveDiscoverSections.first?.items.first?.id == "c1")

        // 2. Record user signal inside the 600s TTL (at t + 10s).
        clock.advance(by: 10)
        store.recordDiscoverSignal(signal, itemURL: card1.canonicalURL, section: "top_picks")
        await store.waitForPendingDiscoverSignals()
        #expect(service.isFeedCacheStaleOrExpired())

        // 3. Offline refresh attempt hits network (does not silently treat stale cache as fresh),
        // fails, and cleanly falls back to the preserved cached snapshot.
        let offlineFeed = await service.fetchFeed(forceRefresh: false, isDeviceOffline: true)
        #expect(transport.feedRequests().count == 2)
        let preserved = try #require(offlineFeed)
        #expect(!preserved.sections.isEmpty)
        #expect(service.isFeedCacheStaleOrExpired(), "Failed refresh must keep cache stale for next online visit")

        // Store also keeps its visible cards intact when offline refresh fails.
        await store.fetchDiscoverFromCloud(forceRefresh: false)
        #expect(!store.liveDiscoverSections.isEmpty)

        // 4. Online return via refreshDiscoverIfStale() hits network and rotates to Feed V2.
        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card4, secondCard: card2, thirdCard: card3))
        await store.refreshDiscoverIfStale()
        #expect(store.liveDiscoverSections.first?.items.first?.id == "c4")
        #expect(!service.isFeedCacheStaleOrExpired())

        // 5. Immediate subsequent refreshDiscoverIfStale() while fresh does not burn another network call.
        let countBeforeFreshCheck = transport.feedRequests().count
        await store.refreshDiscoverIfStale()
        #expect(transport.feedRequests().count == countBeforeFreshCheck)
    }

    // MARK: - 4. Optimistic .dismiss removes item across EVERY section in live feed & persisted cache

    @Test("Dismiss removes the article across every section in the live feed and persisted cache without resurfacing offline")
    func dismissRemovesAcrossAllSectionsInLiveAndPersistedCache() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let repeated = makeCard(id: "c1", url: "https://www.example.com/madman/?utm_source=test", title: "The Madman Who Saved Mothers")
        let duplicateVariant = makeCard(id: "c1-dup", url: "https://example.com/madman", title: "The Madman Who Saved Mothers")
        let keeper1 = makeCard(id: "c2", url: "https://other.example.org/essay-b", title: "Keeper B", domain: "other.example.org")
        let keeper2 = makeCard(id: "c3", url: "https://third.example.org/essay-c", title: "Keeper C", domain: "third.example.org")

        let initialFeed = LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "top_picks", title: "Top Stories", cards: [repeated, keeper1]),
            LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: [duplicateVariant, keeper2]),
            LiveDiscoverSection(sectionKey: "deep_reads", title: "Deep Reads", cards: [repeated])
        ])
        try transport.enqueueFeedResponse(initialFeed)

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        await store.fetchDiscoverFromCloud(forceRefresh: false)
        #expect(store.liveDiscoverSections.count == 3)

        let dismissedCard = try #require(store.liveDiscoverSections.first?.items.first)
        store.markNotInterested(.article(dismissedCard.id), card: dismissedCard, section: "top_picks")

        // Immediately removed from ALL sections in live in-memory feed (including duplicate URL variant & emptying deep_reads).
        let liveIDs = store.liveDiscoverSections.flatMap(\.items).map(\.id)
        let catalogIDs = store.discoverCatalog.flatMap(\.items).map(\.id)
        #expect(!liveIDs.contains("c1"))
        #expect(!liveIDs.contains("c1-dup"))
        #expect(!catalogIDs.contains("c1"))
        #expect(!catalogIDs.contains("c1-dup"))
        #expect(liveIDs.contains("c2"))
        #expect(liveIDs.contains("c3"))
        #expect(!store.liveDiscoverSections.contains(where: { $0.slug == "deep_reads" }))

        await store.waitForPendingDiscoverSignals()

        // Persisted disk cache loaded cold (offline reopen) never resurfaces dismissed article.
        let offlineReopenService = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let persisted = try #require(offlineReopenService.loadCachedFeedSnapshot(allowExpired: true))
        let persistedIDs = persisted.sections.flatMap(\.cards).map(\.catalogItemID)
        #expect(!persistedIDs.contains("c1"))
        #expect(!persistedIDs.contains("c1-dup"))
        #expect(persistedIDs.contains("c2"))
        #expect(persistedIDs.contains("c3"))

        // Undo immediately restores live feed and persisted cache while keeping cache stale.
        store.undoLastNotInterested()
        await store.waitForPendingDiscoverSignals()
        let restoredLiveIDs = store.liveDiscoverSections.flatMap(\.items).map(\.id)
        #expect(restoredLiveIDs.contains("c1"))
        #expect(service.isFeedCacheStaleOrExpired())

        let afterUndoService = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let afterUndoPersistedIDs = try #require(afterUndoService.loadCachedFeedSnapshot(allowExpired: true))
            .sections.flatMap(\.cards).map(\.catalogItemID)
        #expect(afterUndoPersistedIDs.contains("c1"))
    }

    // MARK: - 5. Pull-to-refresh always fetches refresh=1 bypassing local TTL and URLCache

    @Test("Pull-to-refresh always triggers a fresh network fetch with refresh=1 and reloadIgnoringLocalCacheData")
    func pullToRefreshAlwaysHitsNetworkWithRefresh1() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let card1 = makeCard(id: "c1", url: "https://example.com/v1", title: "Edition 1")
        let card2 = makeCard(id: "c2", url: "https://example.com/v2", title: "Edition 2")
        let card3 = makeCard(id: "c3", url: "https://example.com/v3", title: "Edition 3")

        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card1, secondCard: card2, thirdCard: card3))
        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card2, secondCard: card3, thirdCard: card1))

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        await store.fetchDiscoverFromCloud(forceRefresh: false)
        #expect(store.liveDiscoverSections.first?.items.first?.id == "c1")
        #expect(transport.feedRequests().count == 1)

        // Only 1 second later (cache is completely fresh), explicit pull-to-refresh MUST bypass TTL.
        clock.advance(by: 1)
        await store.fetchDiscoverFromCloud(forceRefresh: true)

        let feedReqs = transport.feedRequests()
        #expect(feedReqs.count == 2)
        let refreshReq = try #require(feedReqs.last)
        let queryItems = URLComponents(url: refreshReq.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(queryItems.contains(URLQueryItem(name: "refresh", value: "1")))
        #expect(refreshReq.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(store.liveDiscoverSections.first?.items.first?.id == "c2")

        // Persisted offline cache is updated to the fresh pull-to-refresh snapshot.
        let reloaded = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(reloaded.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.id == "c2")
    }

    // MARK: - 6. Whole-family canonical open/save handlers & zero half-wired viewport flags

    @Test("Canonical Discover open & Reader preview save handlers fire signals and mark cache stale without misfiring on non-Discover items")
    func canonicalOpenAndReaderPreviewSaveFireSignals() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let card1 = makeCard(id: "c1", url: "https://example.com/discover-story", title: "Discover Story")
        let card2 = makeCard(id: "c2", url: "https://example.com/second", title: "Second Story")
        let card3 = makeCard(id: "c3", url: "https://example.com/third", title: "Third Story")
        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card1, secondCard: card2, thirdCard: card3))

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)
        await store.fetchDiscoverFromCloud(forceRefresh: false)
        #expect(!service.isFeedCacheStaleOrExpired())

        // Opening via canonical handler (used by DiscoverView, SimilarArticlesSheet, and Reader Next-Similar).
        let discoverCard = try #require(store.liveDiscoverSections.first?.items.first)
        let preview = store.openDiscoverCardPreview(discoverCard, section: "related")
        await store.waitForPendingDiscoverSignals()
        #expect(service.isFeedCacheStaleOrExpired())

        // Saving that Discover preview from inside ArticleReaderView fires `.save`.
        _ = store.savePreviewItemToQueue(preview, suppressBanner: true)
        await store.waitForPendingDiscoverSignals()

        // Saving an unrelated non-Discover preview item does NOT fire a spurious Discover signal.
        let unrelatedPreview = LibraryItemViewModel(
            id: "preview-feed-local-1",
            articleID: "local-rss-1",
            sourceType: .web,
            canonicalURL: "https://private-blog.example.org/post-1",
            sourceDomain: "private-blog.example.org",
            title: "Private RSS Entry",
            authors: ["Writer"],
            summary: "Summary",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 4,
            publishedAt: nil,
            savedAt: clock.now(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        _ = store.savePreviewItemToQueue(unrelatedPreview, suppressBanner: true)
        await store.waitForPendingDiscoverSignals()

        let signals = try transport.signalRequests().compactMap { req -> (String, String?)? in
            guard let data = req.bodyData,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sig = obj["signal"] as? String else { return nil }
            return (sig, obj["section"] as? String)
        }
        #expect(signals.count == 2)
        #expect(signals[0].0 == "open")
        #expect(signals[0].1 == "related")
        #expect(signals[1].0 == "save")
        #expect(signals[1].1 == "related")
    }

    @Test("Source dismissal removes every card from that domain across all sections in live feed and persisted cache")
    func sourceDismissalPrunesAllMatchingCardsAcrossSectionsAndOfflineCache() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let noisy1 = makeCard(id: "n1", url: "https://noisy.example.com/a", title: "Noisy A", domain: "noisy.example.com")
        let noisy2 = makeCard(id: "n2", url: "https://www.noisy.example.com/b", title: "Noisy B", domain: "www.noisy.example.com")
        let keeper = makeCard(id: "k1", url: "https://signal.example.org/story", title: "Keeper Story", domain: "signal.example.org")

        let initialFeed = LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "top_picks", title: "Top Stories", cards: [noisy1, keeper]),
            LiveDiscoverSection(sectionKey: "rising", title: "Rising", cards: [noisy2, keeper])
        ])
        try transport.enqueueFeedResponse(initialFeed)

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)
        await store.fetchDiscoverFromCloud(forceRefresh: false)

        let noisyCard = try #require(store.liveDiscoverSections.first?.items.first)
        store.markNotInterested(.source("noisy.example.com"), card: noisyCard, section: "top_picks")
        await store.waitForPendingDiscoverSignals()

        let remainingLiveIDs = store.liveDiscoverSections.flatMap(\.items).map(\.id)
        #expect(!remainingLiveIDs.contains("n1"))
        #expect(!remainingLiveIDs.contains("n2"))
        #expect(remainingLiveIDs.contains("k1"))

        let offlineReopen = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let persistedIDs = try #require(offlineReopen.loadCachedFeedSnapshot(allowExpired: true))
            .sections.flatMap(\.cards).map(\.catalogItemID)
        #expect(!persistedIDs.contains("n1"))
        #expect(!persistedIDs.contains("n2"))
        #expect(persistedIDs.contains("k1"))
    }

    @Test("Legacy discover_feed_v1.json without isStale field decodes cleanly and obeys tightened 600s TTL")
    func legacyDiskCacheEnvelopeDecodesCleanlyAndRespects600sTTL() throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let baseTime = Date(timeIntervalSince1970: 1_770_000_000)
        let clock = MockClock(baseTime.addingTimeInterval(300))
        let legacyJSON = """
        {
          "cachedAt": "\(baseTime.formatted(.iso8601))",
          "topicsKey": "",
          "response": {
            "personalization_state": "personalized",
            "ranking_engine": "sql_rules_hybrid",
            "sections": [
              {
                "section_key": "top_picks",
                "title": "Top Stories",
                "cards": [
                  {
                    "catalog_item_id": "legacy-1",
                    "article_id": "art-legacy-1",
                    "canonical_url": "https://example.com/legacy",
                    "title": "Legacy Cached Story",
                    "summary": "Cached before isStale existed",
                    "source_name": "Example",
                    "source_domain": "example.com"
                  }
                ]
              }
            ]
          }
        }
        """
        try Data(legacyJSON.utf8).write(to: cacheURL, options: [.atomic])

        let service = makeService(transport: StubHTTPTransport(), cacheFileURL: cacheURL, clock: clock)
        // At +300s (within 600s), legacy envelope is fresh.
        #expect(!service.isFeedCacheStaleOrExpired())
        #expect(service.loadCachedFeedSnapshot(allowExpired: false)?.sections.first?.cards.first?.id == "legacy-1")

        // At +601s (> 600s), legacy envelope expires for online refresh yet remains available offline.
        clock.advance(by: 301)
        #expect(service.isFeedCacheStaleOrExpired())
        #expect(service.loadCachedFeedSnapshot(allowExpired: false) == nil)
        #expect(service.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.id == "legacy-1")
    }
}

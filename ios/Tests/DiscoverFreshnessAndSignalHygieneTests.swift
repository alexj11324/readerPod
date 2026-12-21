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
        let timeout: TimeInterval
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
            try enqueueFeedData(JSONEncoder().encode(response), statusCode: statusCode)
        }

        func enqueueFeedData(_ data: Data, statusCode: Int = 200) {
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
                timeout: request.timeoutInterval,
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
        authors: [String]? = nil,
        topics: [String] = ["history", "medicine"]
    ) -> LiveDiscoverCard {
        LiveDiscoverCard(
            catalogItemID: id,
            articleID: "art-\(id)",
            canonicalURL: url,
            title: title,
            summary: "Summary for \(title)",
            authors: authors ?? ["Author \(id)"],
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
        clock: MockClock,
        interactiveClient: ResilientHTTPClient? = nil
    ) -> LiveDiscoverService {
        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(defaultTimeout: 5, maxRetries: 0),
            transport: transport,
            sleeper: { _ in },
            nowProvider: { clock.now() }
        )
        return LiveDiscoverService(
            httpClient: client,
            interactiveHTTPClient: interactiveClient ?? client,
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

    // MARK: - 2. .open / .save / .thumbsUp / .dismiss mark cache stale while preserving offline fallback

    @Test(
        "Recording open, save, recommendation, or dismissal marks cache stale while preserving the offline fallback snapshot",
        arguments: [DiscoverSignalKind.open, .save, .thumbsUp, .dismiss, .thumbsDown]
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
        "Next online fetch after open, save, recommendation, or dismissal hits network; offline failure falls back to cached snapshot",
        arguments: [DiscoverSignalKind.open, .save, .thumbsUp, .dismiss]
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

    // MARK: - 7. Pull-to-refresh resilience, empty-cards cache guard & lossy card decoding

    @Test("Only explicit refreshes use the interactive retry budget and replace the cache on success", arguments: [
        ([502, 200], nil as AppNetworkErrorCategory?), ([503, 200], nil), ([504, 200], nil), ([429, 200], nil),
        ([503, 503], .serverUnavailable(statusCode: 503)), ([502, 504], .timedOut),
        ([401], .unauthorized), ([403], .unauthorized)
    ])
    func refreshUsesSeparateTransportAndPreservesLastSuccess(statuses: [Int], error: AppNetworkErrorCategory?) async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let clock = MockClock()
        let passive = StubHTTPTransport()
        let interactive = StubHTTPTransport()
        let client = ResilientHTTPClient(
            configuration: LiveDiscoverService.defaultInteractiveHTTPClient.configuration,
            transport: interactive, sleeper: { _ in }, nowProvider: { clock.now() }
        )
        let service = makeService(transport: passive, cacheFileURL: cacheURL, clock: clock, interactiveClient: client)
        let old = makeCard(id: "old", url: "https://example.com/old", title: "Previous essay")
        let new = makeCard(id: "new", url: "https://example.com/new", title: "New essay")
        let initial = LiveDiscoverFeedResponse(sections: [.init(sectionKey: "top_picks", title: "Picks", cards: [old])])
        let refreshed = LiveDiscoverFeedResponse(sections: [.init(sectionKey: "top_picks", title: "Picks", cards: [new])])
        try passive.enqueueFeedResponse(initial)
        for status in statuses {
            try interactive.enqueueFeedResponse(refreshed, statusCode: status)
        }

        let cold = try await service.fetchFeedResult(forceRefresh: false).get()
        #expect(cold == initial)
        let result = await service.fetchFeedResult(forceRefresh: true)
        if let error {
            #expect(result == .failure(error))
        } else {
            #expect(result == .success(refreshed))
        }
        #expect(passive.feedRequests().count == 1)
        let first = try #require(passive.feedRequests().first)
        let query = URLComponents(url: first.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(query.filter { $0.name == "refresh" }.isEmpty)
        #expect(interactive.feedRequests().count == statuses.count)
        for request in interactive.feedRequests() {
            let items = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.filter { $0.name == "refresh" } == [URLQueryItem(name: "refresh", value: "1")])
            #expect(request.timeout == 15)
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        }
        let reopened = makeService(transport: passive, cacheFileURL: cacheURL, clock: clock)
        #expect(reopened.loadCachedFeedSnapshot(allowExpired: true) == (error == nil ? refreshed : initial))
    }

    @Test("Interactive pull-to-refresh config allows 1 retry on transient 502/503 within 15s timeout")
    func interactivePullToRefreshConfigAllowsSingleRetryAnd15sTimeout() async throws {
        let config = LiveDiscoverService.defaultInteractiveHTTPClient.configuration
        #expect(config.defaultTimeout == 15)
        #expect(config.maxRetries == 1)
        #expect(config.retryableStatusCodes.contains(502))
        #expect(config.retryableStatusCodes.contains(503))

        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let feed = makeMultiSectionFeed(
            topCard: makeCard(id: "r1", url: "https://example.com/r1", title: "Recovered Story"),
            secondCard: makeCard(id: "r2", url: "https://example.com/r2", title: "Second"),
            thirdCard: makeCard(id: "r3", url: "https://example.com/r3", title: "Third")
        )
        try transport.enqueueFeedResponse(LiveDiscoverFeedResponse(sections: []), statusCode: 503)
        try transport.enqueueFeedResponse(feed, statusCode: 200)

        let resilientInteractive = ResilientHTTPClient(
            configuration: LiveDiscoverService.defaultInteractiveHTTPClient.configuration,
            transport: transport,
            sleeper: { _ in },
            nowProvider: { clock.now() }
        )
        let service = LiveDiscoverService(
            httpClient: resilientInteractive,
            interactiveHTTPClient: resilientInteractive,
            cacheFileURL: cacheURL,
            apiBaseURLProvider: { URL(string: "https://api.example.com/v1")! },
            userIDProvider: { "user-retry-test" },
            authTokenProvider: { "tok-retry" },
            nowProvider: { clock.now() }
        )

        let result = await service.fetchFeedResult(forceRefresh: true)
        guard case .success(let recovered) = result else {
            Issue.record("Expected transient 503 to recover via 1 interactive retry")
            return
        }
        #expect(recovered.sections.first?.cards.first?.id == "r1")
        #expect(transport.feedRequests().count == 2)
    }

    @Test("HTTP 200 OK with empty sections or zero cards does not poison cached feed and does not report fake serverUnavailable")
    func emptyCards200DoesNotPoisonCacheOrReportServerUnavailable() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let populated = makeMultiSectionFeed(
            topCard: makeCard(id: "good-1", url: "https://example.com/good-1", title: "Valid Story"),
            secondCard: makeCard(id: "good-2", url: "https://example.com/good-2", title: "Second Story"),
            thirdCard: makeCard(id: "good-3", url: "https://example.com/good-3", title: "Third Story")
        )
        let emptySections = LiveDiscoverFeedResponse(sections: [])
        let emptyCardsSection = LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "top_picks", title: "Top Stories", hasMore: false, cards: [])
        ])

        try transport.enqueueFeedResponse(populated, statusCode: 200)
        try transport.enqueueFeedResponse(emptySections, statusCode: 200)
        try transport.enqueueFeedResponse(emptyCardsSection, statusCode: 200)

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let initial = await service.fetchFeedResult(forceRefresh: false)
        guard case .success = initial else {
            Issue.record("Expected initial populated fetch to succeed")
            return
        }

        // Empty sections 200 OK returns .success (never fake .serverUnavailable) and preserves cached feed!
        let emptyResult1 = await service.fetchFeedResult(forceRefresh: true)
        guard case .success(let emptyResp1) = emptyResult1 else {
            Issue.record("Expected HTTP 200 empty sections to return .success, not .serverUnavailable")
            return
        }
        #expect(emptyResp1.sections.isEmpty)

        // Section with empty cards array also returns .success and does not poison disk cache!
        let emptyResult2 = await service.fetchFeedResult(forceRefresh: true)
        guard case .success = emptyResult2 else {
            Issue.record("Expected HTTP 200 empty-cards section to return .success")
            return
        }

        let reloaded = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let cached = try #require(reloaded.loadCachedFeedSnapshot(allowExpired: true))
        #expect(cached.sections.first?.cards.first?.id == "good-1")
    }

    @Test("Single malformed card in a Discover section is skipped safely without wiping valid cards, and has_more decodes")
    func malformedSingleCardDoesNotWipeSectionAndHasMoreDecodes() throws {
        let json = """
        {
          "section_key": "top_picks",
          "title": "Top Stories",
          "has_more": true,
          "cards": [
            {
              "catalog_item_id": "valid-1",
              "canonical_url": "https://example.com/valid-1",
              "title": "Valid First Story",
              "source_domain": "example.com"
            },
            "not-a-card-object",
            42,
            {
              "catalog_item_id": "valid-2",
              "canonical_url": "https://example.com/valid-2",
              "title": "Valid Second Story",
              "source_domain": "example.com"
            }
          ]
        }
        """
        let section = try JSONDecoder().decode(LiveDiscoverSection.self, from: Data(json.utf8))
        #expect(section.hasMore == true)
        #expect(section.cards.map(\.catalogItemID) == ["valid-1", "valid-2"])

        let mapped = LiveDiscoverService.mapSections(
            from: LiveDiscoverFeedResponse(sections: [section])
        )
        #expect(mapped.liveSections.first?.hasMore == true)
        #expect(mapped.liveSections.first?.items.map(\.id) == ["valid-1", "valid-2"])
    }

    @Test("Malformed runs preserve neighboring stories and pagination, even after reopening", arguments: ["cards", "items"], [false, true])
    func malformedCardRunsPreserveOrderAndOfflineCopy(field: String, hasMore: Bool) async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let clock = MockClock()
        let transport = StubHTTPTransport()
        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let damaged: [Any] = ["broken", 42, false, ["nested"]]
        let stories = ["first", "second", "third"]
        for position in 0...stories.count {
            let ids = stories.map { "\($0)-\(position)" }
            var rows: [Any] = ids.map { ["catalog_item_id": $0, "canonical_url": "https://example.com/\($0)", "title": $0] }
            rows.insert(contentsOf: damaged, at: position)
            for (input, expected) in [(rows, ids), (damaged, [])] {
                let section: [String: Any] = ["section_key": "top_picks", "has_more": hasMore, field: input]
                transport.enqueueFeedData(try JSONSerialization.data(withJSONObject: ["sections": [section]]))
                let feed = try await service.fetchFeedResult(forceRefresh: true).get()
                let mapped = LiveDiscoverService.mapSections(from: feed).liveSections
                #expect(mapped.flatMap(\.items).map(\.id) == expected, "Insertion at \(position)")
                if expected.isEmpty == false {
                    #expect(mapped.first?.hasMore == hasMore)
                }
                let reopened = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
                let cached = try #require(reopened.loadCachedFeedSnapshot(allowExpired: true)?.sections.first)
                #expect(cached.cards.map(\.id) == ids)
                #expect(cached.hasMore == hasMore)
            }
        }
    }

    @Test("authTokenProvider errors propagate honestly instead of being swallowed by try?")
    func authTokenProviderErrorsPropagateHonestly() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(defaultTimeout: 5, maxRetries: 0),
            transport: transport,
            sleeper: { _ in },
            nowProvider: { clock.now() }
        )
        let service = LiveDiscoverService(
            httpClient: client,
            interactiveHTTPClient: client,
            cacheFileURL: cacheURL,
            apiBaseURLProvider: { URL(string: "https://api.example.com/v1")! },
            userIDProvider: { "user-auth-fail" },
            authTokenProvider: { throw URLError(.userAuthenticationRequired) },
            nowProvider: { clock.now() }
        )

        let result = await service.fetchFeedResult(forceRefresh: true)
        guard case .failure(let category) = result else {
            Issue.record("Expected auth token failure to return .failure(.unauthorized)")
            return
        }
        #expect(category == .unauthorized)
        #expect(transport.feedRequests().isEmpty)
    }

    // MARK: - 8. Layout-aware coverless routing, top_picks partition, five_min_reads & localized titles

    @Test("Coverless articles are retained and routed to full-width .editorialText rows while visual cards keep photo slots")
    func coverlessArticlesRouteToEditorialTextAndRemainVisible() {
        let visualHero = makeCard(id: "vis-1", url: "https://example.com/v1", title: "Visual Hero").toDiscoverCardItem(index: 0)
        let visualTileA = makeCard(id: "vis-2", url: "https://example.com/v2", title: "Visual Tile A").toDiscoverCardItem(index: 1)
        let visualTileB = makeCard(id: "vis-3", url: "https://example.com/v3", title: "Visual Tile B").toDiscoverCardItem(index: 2)
        let coverless = LiveDiscoverCard(
            catalogItemID: "text-1",
            articleID: "art-text-1",
            canonicalURL: "https://example.com/no-cover",
            title: "Long-Form Text-Only Essay",
            summary: "A deeply reported essay without a hero image.",
            authors: ["Editorial Writer"],
            sourceName: "Text Journal",
            sourceDomain: "textjournal.example.com",
            coverImageURL: nil,
            readingTimeMinutes: 9
        ).toDiscoverCardItem(index: 3)

        let rows = DiscoverAdaptiveLayoutPlanner.planRows(
            cards: [coverless, visualHero, visualTileA, visualTileB],
            sectionSlug: "top_picks",
            isRegularWidth: false
        )

        // Lead hero MUST be a visual card, photo pair contains only visual cards, coverless routes to .editorialText.
        #expect(rows.count == 3)
        if case .wideFeature(let hero, _, let isLead) = rows[0] {
            #expect(isLead)
            #expect(hero.id == "vis-1")
            #expect(hero.hasValidCoverImageURL)
        } else {
            Issue.record("Expected first row to be visual lead hero")
        }
        if case .editorialPair(let left, let right, _) = rows[1] {
            #expect(left.id == "vis-2")
            #expect(right.id == "vis-3")
        } else {
            Issue.record("Expected second row to be visual editorialPair")
        }
        if case .editorialText(let textCard) = rows[2] {
            #expect(textCard.id == "text-1")
            #expect(!textCard.hasValidCoverImageURL)
        } else {
            Issue.record("Expected third row to be full-width .editorialText for coverless card")
        }
    }

    @Test("Absent or empty top_picks does NOT swallow secondary sections into visibleTopPicks")
    func absentTopPicksDoesNotCollapseSecondarySections() {
        let deepCard = makeCard(id: "d1", url: "https://example.com/d1", title: "Deep Essay").toDiscoverCardItem(index: 0)
        let risingCard = makeCard(id: "r1", url: "https://example.com/r1", title: "Rising Essay").toDiscoverCardItem(index: 1)
        let sections = [
            LiveDiscoverSectionModel(slug: "deep_reads", title: "Deep Reads", items: [deepCard]),
            LiveDiscoverSectionModel(slug: "rising", title: "Rising", items: [risingCard])
        ]

        let partitioned = DiscoverView.partitionSections(
            from: sections,
            isCardDismissed: { _ in false },
            becauseYouReadTitle: "Inspired by Your Queue"
        )

        #expect(partitioned.topPicks.isEmpty)
        #expect(partitioned.secondarySections.map(\.slug) == ["deep_reads", "rising"])
        #expect(partitioned.secondarySections.flatMap(\.items).map(\.id) == ["d1", "r1"])
    }

    @Test("five_min_reads requires measured 1...5 minute reading time and excludes unknown (0) and > 5 min")
    func fiveMinReadsRequiresMeasuredOneToFiveMinuteReadingTime() {
        let unknownDuration = LiveDiscoverCard(
            catalogItemID: "zero-min",
            articleID: "art-zero",
            canonicalURL: "https://example.com/zero",
            title: "Unknown Duration Piece",
            summary: "",
            sourceName: "Example",
            sourceDomain: "example.com",
            readingTimeMinutes: 0
        )
        let shortRead = LiveDiscoverCard(
            catalogItemID: "four-min",
            articleID: "art-four",
            canonicalURL: "https://example.com/four",
            title: "Four Min Piece",
            summary: "",
            sourceName: "Example",
            sourceDomain: "example.com",
            readingTimeMinutes: 4
        )
        let longRead = LiveDiscoverCard(
            catalogItemID: "ten-min",
            articleID: "art-ten",
            canonicalURL: "https://example.com/ten",
            title: "Ten Min Piece",
            summary: "",
            sourceName: "Example",
            sourceDomain: "example.com",
            readingTimeMinutes: 10
        )

        let mapped = LiveDiscoverService.mapSections(
            from: LiveDiscoverFeedResponse(sections: [
                LiveDiscoverSection(
                    sectionKey: "five_min_reads",
                    title: "5-Min Reads",
                    cards: [unknownDuration, shortRead, longRead]
                )
            ])
        )
        let ids = mapped.liveSections.first?.items.map(\.id) ?? []
        #expect(ids == ["four-min"])
    }

    @Test("Known Discover section slugs resolve through localizedTitle instead of leaking raw custom server strings")
    func knownSectionSlugsUseLocalizedTitles() {
        for slug in LiveDiscoverSection.knownLocalizedSlugs {
            let resolved = LiveDiscoverSection.localizedTitle(for: slug, serverTitle: "RAW_ENGLISH_SERVER_TITLE")
            #expect(resolved == LiveDiscoverSection.defaultTitle(for: slug))
            #expect(resolved != "RAW_ENGLISH_SERVER_TITLE")
        }
        #expect(
            LiveDiscoverSection.localizedTitle(for: "custom_curated", serverTitle: "Weekend Special") == "Weekend Special"
        )
    }

    // MARK: - 9. Undo-vs-in-flight dismiss race, cachedNotice guard, resetPersonalization & signOut cleanup

    @Test("Undo restores the exact feed and sends one correction for the original story", arguments: [
        (NotInterestedTarget.article("lead"), ["peer", "coauthor"], "thumbs_down", "www.news.example.com"),
        (.source("news.example.com"), ["coauthor"], "dismiss", "news.example.com"),
        (.author("RIVER LEE"), ["peer"], "dismiss", "www.news.example.com")
    ])
    func undoRestoresDismissedScopeOnce(target: NotInterestedTarget, remaining: [String], signal: String, domain: String) async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let clock = MockClock()
        let transport = StubHTTPTransport()
        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)
        let lead = makeCard(id: "lead", url: "https://www.news.example.com/lead", title: "Lead",
                            domain: "www.news.example.com", authors: ["River Lee"])
        let peer = makeCard(id: "peer", url: "https://news.example.com/peer", title: "Peer", domain: "news.example.com")
        let coauthor = makeCard(id: "coauthor", url: "https://essays.example.com/essay", title: "Joint work",
                                authors: ["Sam Reed", "River Lee"])
        let original = LiveDiscoverFeedResponse(sections: [
            .init(sectionKey: "top_picks", title: "Picks", hasMore: true, cards: [lead, peer]),
            .init(sectionKey: "rising", title: "Rising", hasMore: false, cards: [coauthor, lead])
        ])
        try transport.enqueueFeedResponse(original)
        await store.fetchDiscoverFromCloud()
        let live = store.liveDiscoverSections
        let catalog = store.discoverCatalog
        let selected = try #require(live.first?.items.first)
        store.markNotInterested(target, card: selected, section: "top_picks")
        #expect(store.liveDiscoverSections.flatMap(\.items).map(\.id) == remaining)
        #expect(store.discoverCatalog.flatMap(\.items).map(\.id) == remaining)
        await store.waitForPendingDiscoverSignals()
        let dismissed = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(dismissed.loadCachedFeedSnapshot(allowExpired: true)?.sections.flatMap(\.cards).map(\.id) == remaining)

        store.undoLastNotInterested()
        store.undoLastNotInterested()
        await store.waitForPendingDiscoverSignals()
        #expect(store.dismissedDiscoverTargets.isEmpty)
        #expect(store.liveDiscoverSections == live)
        #expect(store.discoverCatalog == catalog)
        let restored = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(restored.loadCachedFeedSnapshot(allowExpired: true) == original)
        #expect(restored.isFeedCacheStaleOrExpired())
        let payloads = try transport.signalRequests().map { request in
            let body = try #require(request.bodyData)
            return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
        #expect(payloads.map { $0["signal"] as? String } == [signal, "undo_not_interested"])
        #expect(payloads.map { $0["item_url"] as? String } == [lead.canonicalURL, lead.canonicalURL])
        #expect(payloads.map { $0["source_domain"] as? String } == [lead.sourceDomain, domain])
    }

    @Test("Stale in-flight dismiss actor call cannot re-prune a card restored by Undo, and Undo sends server signal for source/author")
    func undoVsInFlightDismissRaceAndSourceAuthorUndoSignal() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let card1 = makeCard(id: "race-1", url: "https://www.noisy.example.com/a", title: "Race Story", domain: "www.noisy.example.com")
        let card2 = makeCard(id: "race-2", url: "https://signal.example.org/b", title: "Keeper Story", domain: "signal.example.org")
        let card3 = makeCard(id: "race-3", url: "https://third.example.org/c", title: "Third Story", domain: "third.example.org")
        try transport.enqueueFeedResponse(makeMultiSectionFeed(topCard: card1, secondCard: card2, thirdCard: card3))

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)
        await store.fetchDiscoverFromCloud(forceRefresh: false)

        // Simulate dismiss -> capture stale generation -> Undo immediately restores cache -> stale actor call arrives late.
        let dismissedCard = try #require(store.liveDiscoverSections.first?.items.first)
        let previousSnapshot = try #require(service.loadCachedFeedSnapshot(allowExpired: true))
        _ = service.pruneCachedFeedImmediately { $0.catalogItemID == dismissedCard.id }
        let staleGeneration = service.currentCacheGeneration()

        // User taps Undo before in-flight actor call runs.
        service.restoreCachedFeedImmediately(previousSnapshot)
        await service.persistCurrentCacheEnvelope()

        // Late in-flight dismiss arrives with staleGeneration -> MUST NOT re-prune restored card!
        await service.recordSignal(
            .thumbsDown,
            itemURL: dismissedCard.canonicalURL,
            section: "top_picks",
            expectedCacheGeneration: staleGeneration
        )
        let afterLateCall = try #require(service.loadCachedFeedSnapshot(allowExpired: true))
        #expect(afterLateCall.sections.flatMap(\.cards).contains(where: { $0.catalogItemID == "race-1" }))

        // Undo for .source and .author must also fire undo_not_interested to server.
        store.markNotInterested(.source("noisy.example.com"), card: dismissedCard, section: "top_picks")
        #expect(store.isCardDismissed(dismissedCard), "Domain normalization must match www.noisy.example.com against noisy.example.com")
        store.undoLastNotInterested()
        await store.waitForPendingDiscoverSignals()

        let signals = try transport.signalRequests().compactMap { req -> String? in
            guard let data = req.bodyData,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj["signal"] as? String
        }
        #expect(signals.contains("undo_not_interested"))
    }

    @Test("resetPersonalization re-enables personalizationEnabled, onboarding preferredTopics take precedence, cachedNotice guards empty visible cards, and signOut cleans up defaults")
    func personalizationResetOnboardingTopicsCachedNoticeAndSignOutCleanup() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let defaults = UserDefaults.standard
        let priorTopics = defaults.object(forKey: ReaderPodAppStore.preferredDiscoverTopicsDefaultsKey)
        let priorPersonalization = defaults.object(forKey: "readerpod.discover.personalizationEnabled")
        defer {
            if let priorTopics {
                defaults.set(priorTopics, forKey: ReaderPodAppStore.preferredDiscoverTopicsDefaultsKey)
            } else {
                defaults.removeObject(forKey: ReaderPodAppStore.preferredDiscoverTopicsDefaultsKey)
            }
            if let priorPersonalization {
                defaults.set(priorPersonalization, forKey: "readerpod.discover.personalizationEnabled")
            } else {
                defaults.removeObject(forKey: "readerpod.discover.personalizationEnabled")
            }
            defaults.removeObject(forKey: "readerpod.discover.feedback.legacy-card-1")
        }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let onlyCard = makeCard(id: "only-1", url: "https://example.com/only", title: "Only Personalized Story")
        try transport.enqueueFeedResponse(LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: [onlyCard])
        ]))
        transport.enqueueFeedError(URLError(.timedOut))

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        // Onboarding preferred topics take precedence over Library tags.
        defaults.set(["Systems", "AI", "systems"], forKey: ReaderPodAppStore.preferredDiscoverTopicsDefaultsKey)
        #expect(store.preferredDiscoverTopics() == ["systems", "ai"])

        await store.fetchDiscoverFromCloud(forceRefresh: false)
        #expect(store.visibleLiveDiscoverSections.count == 1)

        // Disable personalization -> visibleLiveDiscoverSections is now empty, so a failed forceRefresh
        // MUST NOT emit cachedNotice ("Showing cached feed") when zero cards are visible!
        store.personalizationEnabled = false
        #expect(store.visibleLiveDiscoverSections.isEmpty)
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        #expect(store.discoverErrorMessage == AppNetworkErrorCategory.timedOut.presentation(context: .discover).message)
        #expect(store.discoverErrorMessage != AppNetworkErrorCategory.timedOut.presentation(context: .discover).cachedNotice)

        // resetPersonalization() must re-enable personalizationEnabled = true and clear stale error.
        store.dismissedDiscoverTargets = [.source("example.com")]
        store.resetPersonalization()
        #expect(store.personalizationEnabled == true)
        #expect(store.dismissedDiscoverTargets.isEmpty)
        #expect(store.discoverErrorMessage == nil)

        // signOut() clears preferredTopics, personalizationEnabled, and legacy feedback keys.
        defaults.set(["history"], forKey: ReaderPodAppStore.preferredDiscoverTopicsDefaultsKey)
        defaults.set("like", forKey: "readerpod.discover.feedback.legacy-card-1")
        store.personalizationEnabled = false
        await store.signOut()
        #expect(defaults.object(forKey: ReaderPodAppStore.preferredDiscoverTopicsDefaultsKey) == nil)
        #expect(defaults.object(forKey: "readerpod.discover.personalizationEnabled") == nil)
        #expect(defaults.object(forKey: "readerpod.discover.feedback.legacy-card-1") == nil)
        #expect(store.personalizationEnabled == true)
    }
}

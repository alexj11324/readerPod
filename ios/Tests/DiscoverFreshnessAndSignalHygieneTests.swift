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

    // MARK: - 10. Pull-to-refresh cancellation decoupling, coalescing & account-isolation

    private final class GatedHTTPTransport: HTTPTransport, Sendable {
        struct PendingRequest: Sendable {
            let index: Int
            let url: URL
        }

        private struct Entry {
            let url: URL
            var continuation: CheckedContinuation<Result<(Data, Int), Error>, Never>?
            var wasCancelled: Bool = false
            var cancelledObserver: CheckedContinuation<Void, Never>?
        }

        private struct State {
            var requests: [CapturedRequest] = []
            var entries: [Int: Entry] = [:]
            var arrivalWaiters: [Int: CheckedContinuation<PendingRequest, Never>] = [:]
            var nextIndex: Int = 0
            var cancelledCount: Int = 0
            var ignoreCancellationForRaceTest: Bool = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func setIgnoreCancellationForRaceTest(_ ignore: Bool) {
            state.withLock { $0.ignoreCancellationForRaceTest = ignore }
        }

        func feedRequests() -> [CapturedRequest] {
            state.withLock { $0.requests.filter { $0.url.path.hasSuffix("/discover/feed") } }
        }

        func cancelledRequestCount() -> Int {
            state.withLock { $0.cancelledCount }
        }

        func wasRequestCancelled(at index: Int) -> Bool {
            state.withLock { $0.entries[index]?.wasCancelled ?? false }
        }

        func waitForRequest(at index: Int) async -> PendingRequest {
            await withCheckedContinuation { continuation in
                let existing: PendingRequest? = state.withLock { s in
                    if let entry = s.entries[index] {
                        return PendingRequest(index: index, url: entry.url)
                    }
                    s.arrivalWaiters[index] = continuation
                    return nil
                }
                if let existing {
                    continuation.resume(returning: existing)
                }
            }
        }

        func waitForCancellation(at index: Int) async {
            await withCheckedContinuation { continuation in
                let alreadyCancelled: Bool = state.withLock { s in
                    if s.entries[index]?.wasCancelled == true {
                        return true
                    }
                    s.entries[index]?.cancelledObserver = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume()
                }
            }
        }

        func resolve(at index: Int, response: LiveDiscoverFeedResponse, statusCode: Int = 200) throws {
            let data = try JSONEncoder().encode(response)
            let continuation: CheckedContinuation<Result<(Data, Int), Error>, Never>? = state.withLock { s in
                let cont = s.entries[index]?.continuation
                s.entries[index]?.continuation = nil
                return cont
            }
            continuation?.resume(returning: .success((data, statusCode)))
        }

        func fail(at index: Int, error: Error) {
            let continuation: CheckedContinuation<Result<(Data, Int), Error>, Never>? = state.withLock { s in
                let cont = s.entries[index]?.continuation
                s.entries[index]?.continuation = nil
                return cont
            }
            continuation?.resume(returning: .failure(error))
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
            let (index, arrivalWaiter): (Int, CheckedContinuation<PendingRequest, Never>?) = state.withLock { s in
                let idx = s.nextIndex
                s.nextIndex += 1
                s.requests.append(captured)
                s.entries[idx] = Entry(url: url)
                let waiter = s.arrivalWaiters.removeValue(forKey: idx)
                return (idx, waiter)
            }
            arrivalWaiter?.resume(returning: PendingRequest(index: index, url: url))

            let result: Result<(Data, Int), Error> = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let immediateResult: Result<(Data, Int), Error>? = state.withLock { s in
                        if Task.isCancelled {
                            if s.entries[index]?.wasCancelled == false {
                                s.entries[index]?.wasCancelled = true
                                s.cancelledCount += 1
                            }
                            if !s.ignoreCancellationForRaceTest {
                                return .failure(URLError(.cancelled))
                            }
                        }
                        s.entries[index]?.continuation = continuation
                        return nil
                    }
                    if let immediateResult {
                        continuation.resume(returning: immediateResult)
                    }
                }
            } onCancel: {
                let (continuation, cancelObserver, shouldFailImmediately): (
                    CheckedContinuation<Result<(Data, Int), Error>, Never>?,
                    CheckedContinuation<Void, Never>?,
                    Bool
                ) = state.withLock { s in
                    if s.entries[index]?.wasCancelled == false {
                        s.entries[index]?.wasCancelled = true
                        s.cancelledCount += 1
                    }
                    let obs = s.entries[index]?.cancelledObserver
                    s.entries[index]?.cancelledObserver = nil
                    if s.ignoreCancellationForRaceTest {
                        return (nil, obs, false)
                    }
                    let cont = s.entries[index]?.continuation
                    s.entries[index]?.continuation = nil
                    return (cont, obs, true)
                }
                cancelObserver?.resume()
                if shouldFailImmediately {
                    continuation?.resume(returning: .failure(URLError(.cancelled)))
                }
            }

            switch result {
            case .success(let (data, statusCode)):
                let http = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (data, http)
            case .failure(let error):
                throw error
            }
        }
    }

    private func makeGatedService(
        transport: GatedHTTPTransport,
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

    @Test("Cancelling a forceRefresh caller does not cancel the underlying network request and still updates liveDiscoverSections")
    func cancelledForceRefreshCallerDoesNotAbortUnderlyingNetworkRequest() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = GatedHTTPTransport()
        let service = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let freshFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "fresh-after-cancel", url: "https://example.com/fresh", title: "Fresh After Cancel"),
            secondCard: makeCard(id: "c2", url: "https://example.com/2", title: "Second"),
            thirdCard: makeCard(id: "c3", url: "https://example.com/3", title: "Third")
        )

        let callerTask = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        let req = await transport.waitForRequest(at: 0)
        #expect(URLComponents(url: req.url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "refresh", value: "1")) == true)

        // Simulate SwiftUI .refreshable cancelling the caller task mid-flight.
        callerTask.cancel()
        await callerTask.value

        try #require(transport.cancelledRequestCount() == 0, "Cancelling caller must NOT cancel underlying network request")
        #expect(!transport.wasRequestCancelled(at: 0))

        // Underlying network request completes with HTTP 200 and must still apply to the store + disk cache.
        try transport.resolve(at: 0, response: freshFeed)
        await store.waitForActiveDiscoverFetches()

        #expect(transport.feedRequests().count == 1, "No duplicate request should be needed")
        #expect(store.liveDiscoverSections.first?.items.first?.id == "fresh-after-cancel")
        #expect(store.discoverErrorMessage == nil)
        #expect(store.discoverErrorCategory == nil)
        #expect(store.isLoadingDiscover == false)

        let reloaded = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(reloaded.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.catalogItemID == "fresh-after-cancel")
    }

    @Test("Cancelling a forceRefresh caller does not invalidate an already in-flight valid passive load and preserves newer force results")
    func cancelledForceRefreshCallerDoesNotInvalidateInFlightPassiveLoad() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = GatedHTTPTransport()
        let service = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let passiveFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "passive-v1", url: "https://example.com/passive", title: "Passive V1"),
            secondCard: makeCard(id: "p2", url: "https://example.com/p2", title: "Passive 2"),
            thirdCard: makeCard(id: "p3", url: "https://example.com/p3", title: "Passive 3")
        )
        let forceFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "force-v2", url: "https://example.com/force", title: "Force V2"),
            secondCard: makeCard(id: "f2", url: "https://example.com/f2", title: "Force 2"),
            thirdCard: makeCard(id: "f3", url: "https://example.com/f3", title: "Force 3")
        )

        // 1. Startup passive load is in flight.
        let passiveCaller = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: false)
        }
        let passiveReq = await transport.waitForRequest(at: 0)
        #expect(URLComponents(url: passiveReq.url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "refresh", value: "1")) != true)

        // 2. Pull-to-refresh starts while passive load is still in flight, then SwiftUI cancels .refreshable.
        let forceCaller = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        let forceReq = await transport.waitForRequest(at: 1)
        #expect(URLComponents(url: forceReq.url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "refresh", value: "1")) == true)

        forceCaller.cancel()
        await forceCaller.value

        // 3. Passive load returns HTTP 200 FIRST -> MUST apply (never discarded by the cancelled forceRefresh caller).
        try transport.resolve(at: 0, response: passiveFeed)
        await passiveCaller.value
        try #require(store.liveDiscoverSections.first?.items.first?.id == "passive-v1")

        // 4. Decoupled forceRefresh completes SECOND -> upgrades feed to force-v2.
        try transport.resolve(at: 1, response: forceFeed)
        await store.waitForActiveDiscoverFetches()
        #expect(store.liveDiscoverSections.first?.items.first?.id == "force-v2")

        // 5. Reverse ordering: when a newer forceRefresh completes FIRST, a slower older passive load must NOT overwrite it.
        service.markFeedCacheStaleImmediately()
        let olderPassive = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: false)
        }
        _ = await transport.waitForRequest(at: 2)

        let newerForce = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 3)

        let newerForceFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "force-v3", url: "https://example.com/force-v3", title: "Force V3"),
            secondCard: makeCard(id: "f2", url: "https://example.com/f2", title: "Force 2"),
            thirdCard: makeCard(id: "f3", url: "https://example.com/f3", title: "Force 3")
        )
        try transport.resolve(at: 3, response: newerForceFeed)
        await newerForce.value
        #expect(store.liveDiscoverSections.first?.items.first?.id == "force-v3")

        try transport.resolve(at: 2, response: passiveFeed)
        await olderPassive.value
        await store.waitForActiveDiscoverFetches()
        #expect(store.liveDiscoverSections.first?.items.first?.id == "force-v3")
        // Verify slower older passive response did NOT overwrite newer force-v3 in memory OR disk cache!
        #expect(service.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.catalogItemID == "force-v3")
        let diskReloaded = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(diskReloaded.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.catalogItemID == "force-v3")
    }

    @Test("Concurrent forceRefresh calls coalesce to a single network request and survive one caller cancelling")
    func concurrentForceRefreshCallsCoalesceToSingleNetworkRequest() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = GatedHTTPTransport()
        let service = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let refreshedFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "coalesced-v2", url: "https://example.com/coalesced", title: "Coalesced V2"),
            secondCard: makeCard(id: "c2", url: "https://example.com/2", title: "Second"),
            thirdCard: makeCard(id: "c3", url: "https://example.com/3", title: "Third")
        )

        let caller1 = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 0)

        let caller2 = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        await Task.yield()
        await Task.yield()

        try #require(transport.feedRequests().count == 1, "Concurrent forceRefresh calls must coalesce into one request")

        try transport.resolve(at: 0, response: refreshedFeed)
        await caller1.value
        await caller2.value

        #expect(transport.feedRequests().count == 1)
        #expect(store.liveDiscoverSections.first?.items.first?.id == "coalesced-v2")

        // Second wave: callerA cancels while callerB keeps awaiting -> single request stays alive and updates for callerB.
        let wave2Feed = makeMultiSectionFeed(
            topCard: makeCard(id: "coalesced-v3", url: "https://example.com/coalesced-v3", title: "Coalesced V3"),
            secondCard: makeCard(id: "c2", url: "https://example.com/2", title: "Second"),
            thirdCard: makeCard(id: "c3", url: "https://example.com/3", title: "Third")
        )
        let callerA = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 1)

        let callerB = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        await Task.yield()
        await Task.yield()

        callerA.cancel()
        await callerA.value
        #expect(transport.cancelledRequestCount() == 0)
        #expect(transport.feedRequests().count == 2)

        try transport.resolve(at: 1, response: wave2Feed)
        await callerB.value
        #expect(store.liveDiscoverSections.first?.items.first?.id == "coalesced-v3")
        #expect(transport.feedRequests().count == 2)
    }

    @Test("Decoupled forceRefresh records honest user-facing error revision even if caller was cancelled early")
    func decoupledForceRefreshErrorStillSurfacesAfterCallerCancellation() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = GatedHTTPTransport()
        let service = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let initialFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "cached-v1", url: "https://example.com/cached", title: "Cached V1"),
            secondCard: makeCard(id: "c2", url: "https://example.com/2", title: "Second"),
            thirdCard: makeCard(id: "c3", url: "https://example.com/3", title: "Third")
        )

        let initialTask = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: false)
        }
        _ = await transport.waitForRequest(at: 0)
        try transport.resolve(at: 0, response: initialFeed)
        await initialTask.value
        #expect(store.discoverInteractiveErrorRevision == 0)

        let refreshCaller = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 1)
        refreshCaller.cancel()
        await refreshCaller.value

        transport.fail(at: 1, error: URLError(.timedOut))
        await store.waitForActiveDiscoverFetches()

        #expect(store.discoverErrorCategory == .timedOut)
        #expect(store.discoverErrorMessage == AppNetworkErrorCategory.timedOut.presentation(context: .discover).cachedNotice)
        #expect(store.discoverInteractiveErrorRevision == 1)
        #expect(store.liveDiscoverSections.first?.items.first?.id == "cached-v1")
    }

    @Test("Sign-out, cache wipe, and account lease switch cancel and invalidate in-flight Discover fetches so stale-account data cannot leak")
    func signOutCacheWipeAndAccountSwitchInvalidateInFlightDiscoverFetches() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = GatedHTTPTransport()
        let service = makeGatedService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let accountAFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "acct-a-private", url: "https://example.com/a", title: "Account A Pick"),
            secondCard: makeCard(id: "a2", url: "https://example.com/a2", title: "Account A 2"),
            thirdCard: makeCard(id: "a3", url: "https://example.com/a3", title: "Account A 3")
        )
        let accountBFeed = makeMultiSectionFeed(
            topCard: makeCard(id: "acct-b-fresh", url: "https://example.com/b", title: "Account B Pick"),
            secondCard: makeCard(id: "b2", url: "https://example.com/b2", title: "Account B 2"),
            thirdCard: makeCard(id: "b3", url: "https://example.com/b3", title: "Account B 3")
        )

        // Part 1: Sign-out cancels in-flight fetch AND blocks late boundary response from leaking into memory or disk cache.
        transport.setIgnoreCancellationForRaceTest(true)
        let signOutFetch = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 0)

        await store.signOut()
        await signOutFetch.value
        #expect(transport.wasRequestCancelled(at: 0), "signOut must cancel in-flight Discover fetch task")

        // Even if the HTTP response returned at the cancellation boundary, it must NOT apply or persist to cache.
        try transport.resolve(at: 0, response: accountAFeed)
        await store.waitForActiveDiscoverFetches()
        await Task.yield()
        #expect(store.liveDiscoverSections.isEmpty)
        #expect(service.loadCachedFeedSnapshot(allowExpired: true) == nil)
        #expect(store.discoverInteractiveErrorRevision == 0)

        // Part 2: Account lease switch (Account A -> Account B) cancels Account A's fetch and prevents Account A leak.
        let leaseA = LiveServicesManager.ProductReadLease(subject: "user-a", session: "sess-a", generation: 1)
        let leaseB = LiveServicesManager.ProductReadLease(subject: "user-b", session: "sess-b", generation: 1)

        // Establish Account A lease (reconcile triggers a passive refresh for Account A).
        store.reconcileDiscoverAuthenticationLease(leaseA, isSignedIn: true)
        _ = await transport.waitForRequest(at: 1)

        // Also start an explicit force-refresh under Account A.
        let accountAForce = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 2)

        // Switch lease to Account B while BOTH Account A fetches are in flight.
        store.reconcileDiscoverAuthenticationLease(leaseB, isSignedIn: true)
        await accountAForce.value
        #expect(transport.wasRequestCancelled(at: 1), "Account switch must cancel previous account passive fetch")
        #expect(transport.wasRequestCancelled(at: 2), "Account switch must cancel previous account force fetch")

        // Wait for Account B's fresh fetch to start, then resolve Account A's stale requests first!
        _ = await transport.waitForRequest(at: 3)
        try transport.resolve(at: 1, response: accountAFeed)
        try transport.resolve(at: 2, response: accountAFeed)
        await Task.yield()
        #expect(store.liveDiscoverSections.isEmpty, "Stale Account A responses must never leak into Account B")
        #expect(service.loadCachedFeedSnapshot(allowExpired: true) == nil)

        // Resolve Account B's request -> ONLY Account B's cards appear.
        try transport.resolve(at: 3, response: accountBFeed)
        await store.waitForActiveDiscoverFetches()
        #expect(store.liveDiscoverSections.first?.items.first?.id == "acct-b-fresh")
        #expect(service.loadCachedFeedSnapshot(allowExpired: true)?.sections.first?.cards.first?.catalogItemID == "acct-b-fresh")

        // Part 3: Cache wipe cancels/invalidates in-flight fetch so stale response cannot repopulate memory or disk cache.
        let cacheWipeFetch = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true)
        }
        _ = await transport.waitForRequest(at: 4)
        store.clearLocalCachesAndNotifications()
        store.liveDiscoverSections.removeAll()
        await cacheWipeFetch.value
        #expect(transport.wasRequestCancelled(at: 4), "Cache wipe must cancel in-flight Discover fetch")

        try transport.resolve(at: 4, response: accountAFeed)
        await store.waitForActiveDiscoverFetches()
        await Task.yield()
        #expect(store.liveDiscoverSections.isEmpty)
        #expect(service.loadCachedFeedSnapshot(allowExpired: true) == nil)
    }

    @Test("Pre-clear cache persistence calls cannot rewrite cleared Account A snapshot back onto disk")
    func preClearCachePersistenceCannotRewriteClearedAccountSnapshot() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let accountACard = makeCard(id: "acct-a-only", url: "https://example.com/a-only", title: "Account A Secret")
        let secondCard = makeCard(id: "acct-a-2", url: "https://example.com/a-2", title: "Account A 2")
        let thirdCard = makeCard(id: "acct-a-3", url: "https://example.com/a-3", title: "Account A 3")
        let accountAFeed = makeMultiSectionFeed(topCard: accountACard, secondCard: secondCard, thirdCard: thirdCard)
        try transport.enqueueFeedResponse(accountAFeed)

        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        _ = await service.fetchFeedResult(forceRefresh: false)
        try #require(FileManager.default.fileExists(atPath: cacheURL.path))

        // Capture generation & clearGeneration BEFORE sign-out / cache wipe.
        let preClearMutationGen = service.currentCacheGeneration()
        let preClearGeneration = service.currentCacheClearGeneration()

        // Sign-out / account switch / cache wipe clears memory + disk cache and bumps clearGeneration.
        service.clearCachedFeed()
        #expect(!FileManager.default.fileExists(atPath: cacheURL.path))
        #expect(service.loadCachedFeedSnapshot(allowExpired: true) == nil)

        // Queued non-fetch persistence calls captured before clearAll() MUST NOT resurrect discover_feed_v1.json!
        await service.persistEnvelopeSnapshotForClearBoundaryTest(accountAFeed, expectedClearGeneration: preClearGeneration)
        await service.persistCurrentCacheEnvelope(expectedGeneration: preClearMutationGen)
        await service.markFeedCacheStale()
        await service.pruneCachedFeed(removingURL: accountACard.canonicalURL, expectedGeneration: preClearMutationGen)

        #expect(!FileManager.default.fileExists(atPath: cacheURL.path))
        #expect(service.loadCachedFeedSnapshot(allowExpired: true) == nil)
        let coldReload = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        #expect(coldReload.loadCachedFeedSnapshot(allowExpired: true) == nil)
    }

    @Test("DiscoverView error-revision deduplication prevents duplicate error toasts after restoreHiddenPicks")
    func discoverViewInteractiveErrorRevisionPreventsDuplicateToastAfterRestoreHiddenPicks() {
        // Interleaving A: restoreHiddenPicks handles revision 1 directly and syncs lastHandledRevision = 1,
        // then SwiftUI's async .onChange delivers revision 1 on the next render pass -> must NOT re-present!
        var lastHandled = 0
        lastHandled = 1 // synced inside restoreHiddenPicks() after await fetchDiscoverFromCloud
        let shouldShowOnAsyncOnChange = DiscoverView.consumeInteractiveErrorRevision(
            1,
            lastHandledRevision: &lastHandled,
            isDiscoverVisible: true,
            isRestoringHiddenPicks: false
        )
        #expect(shouldShowOnAsyncOnChange == false)
        #expect(lastHandled == 1)

        // Subsequent pull-to-refresh error (revision 2) while visible -> MUST present once!
        let shouldShowNextError = DiscoverView.consumeInteractiveErrorRevision(
            2,
            lastHandledRevision: &lastHandled,
            isDiscoverVisible: true,
            isRestoringHiddenPicks: false
        )
        #expect(shouldShowNextError == true)
        #expect(lastHandled == 2)

        // Duplicate delivery of revision 2 -> suppressed!
        #expect(
            DiscoverView.consumeInteractiveErrorRevision(
                2,
                lastHandledRevision: &lastHandled,
                isDiscoverVisible: true,
                isRestoringHiddenPicks: false
            ) == false
        )

        // Interleaving B: .onChange fires while isRestoringHiddenPicks == true -> consumes revision without double-toasting.
        let shouldShowWhileRestoring = DiscoverView.consumeInteractiveErrorRevision(
            3,
            lastHandledRevision: &lastHandled,
            isDiscoverVisible: true,
            isRestoringHiddenPicks: true
        )
        #expect(shouldShowWhileRestoring == false)
        #expect(lastHandled == 3)
    }

    @Test("LiveDiscoverService emits discover_refresh_completed on success, failure, and cancellation without cache-hit spam")
    func liveDiscoverServiceEmitsDiscoverRefreshCompletedForSuccessFailureAndCancellation() async throws {
        final class RecordingSink: ReliabilityTelemetrySink {
            private let lock = OSAllocatedUnfairLock<[(String, [String: ReliabilityPropertyValue])]>(initialState: [])
            func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
                lock.withLock { $0.append((event, properties)) }
            }
            var events: [(String, [String: ReliabilityPropertyValue])] {
                lock.withLock { $0 }
            }
        }

        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let feed = makeMultiSectionFeed(
            topCard: makeCard(id: "t1", url: "https://example.com/one", title: "Story One"),
            secondCard: makeCard(id: "t2", url: "https://example.com/two", title: "Story Two"),
            thirdCard: makeCard(id: "t3", url: "https://example.com/three", title: "Story Three")
        )
        try transport.enqueueFeedResponse(feed)
        try transport.enqueueFeedResponse(LiveDiscoverFeedResponse(sections: []), statusCode: 503)
        transport.enqueueFeedError(CancellationError())

        let sink = RecordingSink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )
        let client = ResilientHTTPClient(
            configuration: ResilientHTTPClientConfiguration(
                defaultTimeout: 5,
                maxRetries: 0,
                baseBackoffSeconds: 0.01,
                maxBackoffSeconds: 0.02,
                jitterFactor: 0,
                circuitBreakerFailureThreshold: 10,
                circuitBreakerCooldownSeconds: 30
            ),
            transport: transport
        )
        let service = LiveDiscoverService(
            httpClient: client,
            interactiveHTTPClient: client,
            cacheFileURL: cacheURL,
            apiBaseURLProvider: { URL(string: "https://api.example.com/v1")! },
            userIDProvider: { "test-user" },
            authTokenProvider: { "test-token" },
            nowProvider: { clock.now() },
            telemetry: emitter
        )

        // 1. Live success emits discover_refresh_completed (outcome: success)
        let successResult = await service.fetchFeedResult(forceRefresh: false)
        guard case .success = successResult else {
            Issue.record("Expected live discover refresh to succeed")
            return
        }
        // 2. Fresh cache hit must NOT emit a redundant network refresh event
        let cachedResult = await service.fetchFeedResult(forceRefresh: false)
        guard case .success = cachedResult else {
            Issue.record("Expected cached discover read to succeed")
            return
        }
        // 3. Forced HTTP 503 failure emits discover_refresh_completed (outcome: failed, error_category: http_5xx)
        let failedResult = await service.fetchFeedResult(forceRefresh: true)
        guard case .failure = failedResult else {
            Issue.record("Expected forced 503 refresh to fail")
            return
        }
        // 4. Forced cancellation emits discover_refresh_completed (outcome: cancelled, error_category: cancelled)
        let cancelledResult = await service.fetchFeedResult(forceRefresh: true)
        guard case .failure(.cancelled) = cancelledResult else {
            Issue.record("Expected forced cancelled refresh to return .cancelled")
            return
        }

        let events = sink.events
        #expect(events.count == 3)
        #expect(events.map(\.0) == [
            "discover_refresh_completed",
            "discover_refresh_completed",
            "discover_refresh_completed"
        ])

        #expect(events[0].1["outcome"] == .string("success"))
        #expect(events[0].1["is_forced"] == .bool(false))
        #expect(events[0].1["trigger"] == .string("background_refresh"))
        #expect(events[0].1["item_count"] == .int(7))
        #expect(events[0].1["error_category"] == .string("none"))

        #expect(events[1].1["outcome"] == .string("failed"))
        #expect(events[1].1["is_forced"] == .bool(true))
        #expect(events[1].1["trigger"] == .string("pull_to_refresh"))
        #expect(events[1].1["error_category"] == .string("http_5xx"))
        #expect(events[1].1["http_status_bucket"] == .string("5xx"))

        #expect(events[2].1["outcome"] == .string("cancelled"))
        #expect(events[2].1["is_forced"] == .bool(true))
        #expect(events[2].1["error_category"] == .string("cancelled"))
    }

    @Test("LiveDiscoverService fails closed across all Discover routes when requireAuthToken is true and token is nil or blank")
    func liveDiscoverServiceFailsClosedAcrossAllRoutesWithoutToken() async {
        for rawToken in [String?.none, .some("   \n  ")] {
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
                userIDProvider: { nil },
                authTokenProvider: { rawToken },
                nowProvider: { clock.now() }
            )

            let feedResult = await service.fetchFeedResult(forceRefresh: true)
            guard case .failure(let category) = feedResult else {
                Issue.record("Expected missing bearer token to fail closed with .unauthorized")
                return
            }
            #expect(category == .unauthorized)

            await service.recordSignal(
                .dismiss,
                itemURL: "https://example.com/story",
                section: "top_picks"
            )
            let related = await service.fetchRelated(url: "https://example.com/story", title: "Story")
            let updatedTopics = await service.updatePreferredTopics(["technology"])
            let resetOK = await service.resetHiddenPreferences()

            #expect(related.isEmpty)
            #expect(!updatedTopics)
            #expect(!resetOK)
            #expect(transport.allRequests().isEmpty)
        }
    }

    @Test("LiveDiscoverService still supports explicit requireAuthToken = false for local acceptance stub transports")
    func liveDiscoverServiceAllowsExplicitAuthOptOutForLocalAcceptanceTransport() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let feed = makeMultiSectionFeed(
            topCard: makeCard(id: "opt1", url: "https://example.com/opt1", title: "Local Acceptance Story"),
            secondCard: makeCard(id: "opt2", url: "https://example.com/opt2", title: "Second Story"),
            thirdCard: makeCard(id: "opt3", url: "https://example.com/opt3", title: "Third Story")
        )
        try transport.enqueueFeedResponse(feed, statusCode: 200)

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
            apiBaseURLProvider: { URL(string: "https://discover.invalid/v1")! },
            userIDProvider: { nil },
            authTokenProvider: { nil },
            requireAuthToken: false,
            nowProvider: { clock.now() }
        )

        let result = await service.fetchFeedResult(forceRefresh: false)
        guard case .success(let response) = result else {
            Issue.record("Expected requireAuthToken = false stub service to succeed")
            return
        }
        #expect(response.sections.first?.cards.first?.id == "opt1")
        #expect(transport.feedRequests().count == 1)
    }

    @Test("ReaderPodAppStore skips passive Discover network fetches and failure telemetry when signed out, while explicit force refresh fails closed")
    func readerPodAppStoreSkipsPassiveDiscoverRefreshWhenSignedOut() async throws {
        final class RecordingSink: ReliabilityTelemetrySink {
            private let lock = OSAllocatedUnfairLock<[(String, [String: ReliabilityPropertyValue])]>(initialState: [])
            func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
                lock.withLock { $0.append((event, properties)) }
            }
            var events: [(String, [String: ReliabilityPropertyValue])] {
                lock.withLock { $0 }
            }
        }

        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let sink = RecordingSink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )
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
            userIDProvider: { nil },
            authTokenProvider: { nil },
            nowProvider: { clock.now() },
            telemetry: emitter
        )
        let store = try makeIsolatedStore(discoverService: service)
        store.discoverAdmissionOverride = { false }

        await store.fetchDiscoverFromCloud(forceRefresh: false)
        await store.refreshDiscoverIfStale()

        #expect(transport.allRequests().isEmpty)
        #expect(sink.events.isEmpty)
        #expect(store.discoverErrorCategory == nil)
        #expect(store.discoverErrorMessage == nil)

        // Explicit manual force-refresh while unauthenticated still fails closed locally without hitting the network.
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        #expect(transport.allRequests().isEmpty)
        #expect(store.discoverErrorCategory == .unauthorized)
    }

    // MARK: - 14. Shadow Paywall Removal & 16:9 Grid Artwork Invariants

    @Test("isWideBannerArtwork keeps 16:9 thumbnails in 2-column grids and promotes only >= 1.9 ultrawide banners")
    func wideBannerArtworkThresholdKeepsSixteenByNineInGridAndPromotesUltrawide() {
        func makeArtworkCard(
            id: String,
            domain: String = "e360.yale.edu",
            width: Int? = nil,
            height: Int? = nil,
            aspectRatio: Double? = nil
        ) -> DiscoverCardItem {
            DiscoverCardItem(
                id: id,
                articleID: "art-\(id)",
                canonicalURL: "https://\(domain)/\(id)",
                sourceName: domain,
                sourceDomain: domain,
                authors: ["Editorial Writer"],
                title: "Story \(id)",
                summary: "Detailed environmental reporting.",
                detectedLanguage: "en",
                translatedTitle: nil,
                translatedSummary: nil,
                readingTimeMinutes: 11,
                coverImageURL: "https://cdn.\(domain)/\(id).jpg",
                coverImageWidth: width,
                coverImageHeight: height,
                coverImageAspectRatio: aspectRatio,
                editorialTone: .slate,
                topics: ["climate"],
                reasonKind: .editorialPick,
                reasonLabel: "Deep Reads",
                publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
                blocks: []
            )
        }

        // Standard 16:9 (1.778) and sub-1.9 landscape thumbnails must NOT break out into full-width hero cards.
        let yaleSixteenByNineRatio = makeArtworkCard(id: "yale-16x9-ratio", aspectRatio: 16.0 / 9.0)
        let yaleSixteenByNineDims = makeArtworkCard(id: "yale-16x9-dims", width: 1600, height: 900)
        let oldThresholdCard = makeArtworkCard(id: "ratio-175", aspectRatio: 1.75)
        let justBelowThreshold = makeArtworkCard(id: "ratio-189", aspectRatio: 1.89)
        #expect(!yaleSixteenByNineRatio.isWideBannerArtwork)
        #expect(!yaleSixteenByNineDims.isWideBannerArtwork)
        #expect(!oldThresholdCard.isWideBannerArtwork)
        #expect(!justBelowThreshold.isWideBannerArtwork)

        // Genuine ultrawide banners (>= 1.9, e.g. 1.9, 2.0, X Article 2.2) MUST still promote to wide banners.
        let exactThreshold = makeArtworkCard(id: "ratio-190", aspectRatio: 1.9)
        let twoToOneBanner = makeArtworkCard(id: "ratio-200", width: 1600, height: 800)
        let xArticleBanner = makeArtworkCard(id: "x-article", domain: "x.com")
        #expect(exactThreshold.isWideBannerArtwork)
        #expect(twoToOneBanner.isWideBannerArtwork)
        #expect(xArticleBanner.isWideBannerArtwork)

        // Two 16:9 thumbnails in Deep Reads pair cleanly into a 2-column .editorialPair row;
        // a 2.0 ultrawide banner promotes cleanly to a full-width .wideFeature row.
        let rows = DiscoverAdaptiveLayoutPlanner.planRows(
            cards: [yaleSixteenByNineRatio, yaleSixteenByNineDims, twoToOneBanner],
            sectionSlug: "deep_reads",
            isRegularWidth: false
        )
        #expect(rows.count == 2)
        if case .editorialPair(let left, let right, _) = rows[0] {
            #expect(left.id == yaleSixteenByNineRatio.id)
            #expect(right.id == yaleSixteenByNineDims.id)
        } else {
            Issue.record("Expected two 16:9 thumbnails to pair cleanly in .editorialPair, got \(rows[0])")
        }
        if case .wideFeature(let banner, let aspect, let isLead) = rows[1] {
            #expect(banner.id == twoToOneBanner.id)
            #expect(!isLead)
            #expect(aspect >= 1.9)
        } else {
            Issue.record("Expected 2.0 ultrawide banner to promote into .wideFeature, got \(rows[1])")
        }

        // Accessibility Dynamic Type (AX1–AX5) collapses compact multi-column grids to single-column
        // and caps regular-width iPad grids at 2-up (zero .editorialTrio).
        let axCompactRows = DiscoverAdaptiveLayoutPlanner.planRows(
            cards: [yaleSixteenByNineRatio, yaleSixteenByNineDims, twoToOneBanner],
            sectionSlug: "deep_reads",
            isRegularWidth: false,
            isAccessibilitySize: true
        )
        #expect(axCompactRows.count == 3)
        #expect(axCompactRows.allSatisfy {
            if case .wideFeature = $0 { return true }
            return false
        })

        let thirdSixteenByNine = makeArtworkCard(id: "yale-16x9-third", aspectRatio: 16.0 / 9.0)
        let axRegularRows = DiscoverAdaptiveLayoutPlanner.planRows(
            cards: [yaleSixteenByNineRatio, yaleSixteenByNineDims, thirdSixteenByNine],
            sectionSlug: "deep_reads",
            isRegularWidth: true,
            isAccessibilitySize: true
        )
        #expect(axRegularRows.allSatisfy {
            if case .editorialTrio = $0 { return false }
            return true
        })
    }

    @Test("Non-owner-held major publishers with server access_state public_full render full blocks and are never overridden to paywall_preview")
    func majorPublishersWithPublicFullRenderFullBlocksAcrossExtractorAndStore() throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let publishers: [(domain: String, url: String, publisherName: String)] = [
            ("bloomberg.com", "https://www.bloomberg.com/news/articles/2026-12-23/global-grid-modernization", "Bloomberg"),
            ("economist.com", "https://www.economist.com/science-and-technology/2026/12/23/fusion-magnets", "The Economist"),
            ("barrons.com", "https://www.barrons.com/articles/semiconductor-supply-chains-2026", "Barron's"),
            ("scmp.com", "https://www.scmp.com/tech/big-tech/article/3299999/open-weights-research", "South China Morning Post")
        ]

        for (index, pub) in publishers.enumerated() {
            let url = try #require(URL(string: pub.url))
            let payload: [String: Any] = [
                "title": "Full Public Report from \(pub.publisherName)",
                "authors": ["Staff Reporter"],
                "site_name": pub.publisherName,
                "summary": "A complete public article verified by the extraction service.",
                "access_state": "public_full",
                "paywall_policy": "open_web",
                "estimated_reading_minutes": 6,
                "canonical_url": pub.url,
                "blocks": [
                    [
                        "locator_id": "blk_0",
                        "position": 0,
                        "block_type": "paragraph",
                        "plain_text": "First full paragraph of reported journalism from \(pub.publisherName) covering infrastructure investment trends across major regions."
                    ],
                    [
                        "locator_id": "blk_1",
                        "position": 1,
                        "block_type": "paragraph",
                        "plain_text": "Second full paragraph detailing empirical benchmarks, supply chain metrics, and independent engineering audits published this week."
                    ],
                    [
                        "locator_id": "blk_2",
                        "position": 2,
                        "block_type": "paragraph",
                        "plain_text": "Third full paragraph concluding the report with policy outlook and long-term capital allocation forecasts for readers."
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let decoded = try LiveWebArticleExtractor.decodeEdgeExtractResponse(data: data, requestedURL: url)
            let extracted = try #require(decoded)
            #expect(extracted.accessState == .publicFull, "Expected .publicFull for \(pub.domain)")
            #expect(extracted.blocks.count == 3, "Expected all 3 full blocks preserved for \(pub.domain)")
            #expect(extracted.estimatedReadingMinutes == 6)

            // Verify ReaderPodAppStore.applyExtractedWebArticle keeps full blocks and .publicFull state.
            let queuedItem = LibraryItemViewModel(
                id: "queued-\(index)",
                articleID: "art-queued-\(index)",
                sourceType: .web,
                canonicalURL: pub.url,
                sourceDomain: pub.domain,
                title: "Queued Title",
                authors: [],
                summary: "Queued for extraction from \(pub.domain).",
                state: .queue,
                queueOrder: Double(index),
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "queued",
                estimatedMinutes: 0,
                publishedAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_770_000_000),
                progressLocatorID: nil,
                progressRatio: 0,
                blocks: [
                    ContentBlock(
                        locatorID: "blk_placeholder",
                        position: 0,
                        blockType: "paragraph",
                        plainText: "Queued for extraction from \(pub.domain). Offline copy will sync automatically."
                    )
                ],
                transcriptMetadata: nil,
                transcriptSegments: []
            )
            store.items.append(queuedItem)
            store.applyExtractedWebArticle(extracted, targetID: queuedItem.id, fallbackLocalID: queuedItem.id)
            let updatedInStore = try #require(store.items.first(where: { $0.id == queuedItem.id }))
            #expect(updatedInStore.accessState == .publicFull, "Store must not override \(pub.domain) to paywall_preview")
            #expect(updatedInStore.importStatus == "ready")
            #expect(updatedInStore.blocks.count == 3)
            #expect(updatedInStore.fallbackReason == nil)

            // Verify ReaderPodAppStore+Features preview extraction also keeps full blocks and .publicFull.
            let previewItem = LibraryItemViewModel(
                id: "preview-\(index)",
                articleID: "art-preview-\(index)",
                sourceType: .web,
                canonicalURL: pub.url,
                sourceDomain: pub.domain,
                title: "Preview Title",
                authors: [],
                summary: "",
                state: .queue,
                queueOrder: 0,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "queued",
                estimatedMinutes: 0,
                publishedAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_770_000_000),
                progressLocatorID: nil,
                progressRatio: 0,
                blocks: [],
                transcriptMetadata: nil,
                transcriptSegments: []
            )
            let appliedPreview = store.applyPreviewExtractionResult(extracted, to: previewItem)
            #expect(appliedPreview.accessState == .publicFull)
            #expect(appliedPreview.importStatus == "ready")
            #expect(appliedPreview.blocks.count == 3)
            #expect(appliedPreview.fallbackReason == nil, "Healthy public_full preview must not stamp paywallPolicy into fallbackReason")
        }

        // Verify Zone C authorized_full preserves .authorizedFull end-to-end (never downgraded to .publicFull).
        let authorizedURL = try #require(URL(string: "https://www.wsj.com/tech/authorized-subscriber-capture"))
        let authorizedPayload: [String: Any] = [
            "title": "Authorized Subscriber Briefing",
            "authors": ["Markets Desk"],
            "summary": "Authorized Zone C copy.",
            "access_state": "authorized_full",
            "paywall_policy": "authorized_web",
            "estimated_reading_minutes": 5,
            "canonical_url": authorizedURL.absoluteString,
            "blocks": [
                [
                    "locator_id": "blk_auth_0",
                    "position": 0,
                    "block_type": "paragraph",
                    "plain_text": "First full authorized paragraph captured with explicit user session permission for private reading."
                ],
                [
                    "locator_id": "blk_auth_1",
                    "position": 1,
                    "block_type": "paragraph",
                    "plain_text": "Second full authorized paragraph remaining strictly inside Zone C isolation without downgrading access state."
                ]
            ]
        ]
        let authorizedData = try JSONSerialization.data(withJSONObject: authorizedPayload)
        let decodedAuthorized = try LiveWebArticleExtractor.decodeEdgeExtractResponse(
            data: authorizedData,
            requestedURL: authorizedURL
        )
        let authorizedExtracted = try #require(decodedAuthorized)
        #expect(authorizedExtracted.accessState == .authorizedFull)
        #expect(authorizedExtracted.blocks.count == 2)

        let authItem = LibraryItemViewModel(
            id: "queued-auth",
            articleID: "art-queued-auth",
            sourceType: .web,
            canonicalURL: authorizedURL.absoluteString,
            sourceDomain: "wsj.com",
            title: "Queued Authorized",
            authors: [],
            summary: "",
            state: .queue,
            queueOrder: 99,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        store.items.append(authItem)
        store.applyExtractedWebArticle(authorizedExtracted, targetID: authItem.id, fallbackLocalID: authItem.id)
        let updatedAuth = try #require(store.items.first(where: { $0.id == authItem.id }))
        #expect(updatedAuth.accessState == .authorizedFull)
        #expect(updatedAuth.importStatus == "ready")
        #expect(updatedAuth.fallbackReason == nil)

        let previewAuth = store.applyPreviewExtractionResult(authorizedExtracted, to: authItem)
        #expect(previewAuth.accessState == .authorizedFull)
        #expect(previewAuth.importStatus == "ready")
        #expect(previewAuth.fallbackReason == nil)

        // Zone C protection: existing .authorizedFull items with real prose MUST NEVER be downgraded or
        // stripped by anonymous .paywallPreview, .fetchFailed, or anonymous .publicFull extractions.
        let zoneCItem = LibraryItemViewModel(
            id: "zone-c-protected",
            articleID: "art-zone-c-protected",
            sourceType: .web,
            canonicalURL: authorizedURL.absoluteString,
            sourceDomain: "wsj.com",
            title: "Authorized Subscriber Briefing",
            authors: ["Markets Desk"],
            summary: "Authorized Zone C copy.",
            state: .queue,
            queueOrder: 100,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .authorizedFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 5,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(locatorID: "zc_0", position: 0, blockType: "paragraph", plainText: "Authorized paragraph one with full subscriber journalism preserved locally in Zone C."),
                ContentBlock(locatorID: "zc_1", position: 1, blockType: "paragraph", plainText: "Authorized paragraph two detailing private institutional market structure."),
                ContentBlock(locatorID: "zc_2", position: 2, blockType: "paragraph", plainText: "Authorized paragraph three concluding the exclusive report.")
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )
        store.items.append(zoneCItem)

        let anonymousPaywall = ExtractedWebArticle(
            title: "Paywall Teaser",
            authors: ["The Wall Street Journal"],
            summary: "Preview only",
            heroImageURL: nil,
            blocks: [ContentBlock(locatorID: "pw_0", position: 0, blockType: "paragraph", plainText: "Preview only")],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .paywallPreview,
            paywallPolicy: "html_paywall_handoff",
            fallbackReason: "paywall_teaser_detected"
        )
        let anonymousFetchFailed = ExtractedWebArticle(
            title: "Authorized Subscriber Capture",
            authors: ["The Wall Street Journal"],
            summary: "",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .fetchFailed,
            fallbackReason: "http_403_waf_challenge"
        )
        let anonymousPublicOverwrite = ExtractedWebArticle(
            title: "Anonymous Public Scrape",
            authors: ["The Wall Street Journal"],
            summary: "Short scrape",
            heroImageURL: nil,
            blocks: [ContentBlock(locatorID: "pub_0", position: 0, blockType: "paragraph", plainText: "Anonymous scrape paragraph.")],
            estimatedReadingMinutes: 1,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .publicFull
        )

        for incoming in [anonymousPaywall, anonymousFetchFailed, anonymousPublicOverwrite] {
            store.applyExtractedWebArticle(incoming, targetID: zoneCItem.id, fallbackLocalID: zoneCItem.id)
            let preservedInStore = try #require(store.items.first(where: { $0.id == zoneCItem.id }))
            #expect(preservedInStore.accessState == .authorizedFull)
            #expect(preservedInStore.blocks.count == 3)
            #expect(preservedInStore.blocks.first?.locatorID == "zc_0")

            let preservedPreview = store.applyPreviewExtractionResult(incoming, to: zoneCItem)
            #expect(preservedPreview.accessState == .authorizedFull)
            #expect(preservedPreview.blocks.count == 3)
            #expect(preservedPreview.blocks.first?.locatorID == "zc_0")
        }

        // Valid short (< 2 blocks, < 240 chars) .publicFull / .authorizedFull still updates accessState
        // and clears stale fallbackReason on a previously paywalled/queued item.
        let stalePaywallItem = LibraryItemViewModel(
            id: "stale-short-heal",
            articleID: "art-stale-short-heal",
            sourceType: .web,
            canonicalURL: "https://www.bloomberg.com/news/articles/2026-12-23/short-brief",
            sourceDomain: "bloomberg.com",
            title: "Short Brief",
            authors: [],
            summary: "",
            state: .queue,
            queueOrder: 101,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "stale_reason",
            importStatus: "fallback",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
        store.items.append(stalePaywallItem)
        let shortPublic = ExtractedWebArticle(
            title: "Short Market Brief",
            authors: ["Bloomberg"],
            summary: "Concise market update.",
            heroImageURL: nil,
            blocks: [ContentBlock(locatorID: "short_0", position: 0, blockType: "paragraph", plainText: "Central bank held rates steady at today's scheduled policy meeting.")],
            estimatedReadingMinutes: 1,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .publicFull
        )
        store.applyExtractedWebArticle(shortPublic, targetID: stalePaywallItem.id, fallbackLocalID: stalePaywallItem.id)
        let healedShort = try #require(store.items.first(where: { $0.id == stalePaywallItem.id }))
        #expect(healedShort.accessState == .publicFull)
        #expect(healedShort.fallbackReason == nil)
        #expect(healedShort.importStatus == "ready")
    }

    @Test("Factual paywall_preview, paywall_direct, HTTP 401/402/403, and paywalled HTML cleanly render Safari paywall handoff")
    func factualPaywallsAndHTTPAuthWallsRenderSafariHandoffCleanly() throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        // 1. Server factual access_state == "paywall_preview" and "paywall_direct" on any publisher.
        let edgePaywallCases: [(accessState: String, url: String, domain: String)] = [
            ("paywall_preview", "https://www.bloomberg.com/news/articles/2026-12-23/subscriber-story", "bloomberg.com"),
            ("paywall_direct", "https://www.wsj.com/markets/hard-paywall-story", "wsj.com"),
            ("paywall_preview", "https://regional-journal.example.com/subscribers/investigation", "regional-journal.example.com")
        ]

        for (index, testCase) in edgePaywallCases.enumerated() {
            let url = try #require(URL(string: testCase.url))
            let payload: [String: Any] = [
                "title": "Subscriber Investigation \(index)",
                "authors": ["Investigative Desk"],
                "lead_excerpt": "An authorized summary preview before the publisher paywall.",
                "hero_image_url": "https://cdn.example.com/hero-\(index).jpg",
                "access_state": testCase.accessState,
                "fallback_reason": "publisher_paywall",
                "canonical_url": testCase.url,
                "blocks": []
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let decoded = try LiveWebArticleExtractor.decodeEdgeExtractResponse(data: data, requestedURL: url)
            let extracted = try #require(decoded)
            #expect(extracted.accessState == .paywallPreview)
            #expect(extracted.estimatedReadingMinutes == 0)
            #expect(extracted.blocks.contains(where: { $0.blockType == "cover" }))
            #expect(extracted.blocks.contains(where: { $0.plainText.contains("authorized summary preview") }))

            let item = LibraryItemViewModel(
                id: "pw-\(index)",
                articleID: "art-pw-\(index)",
                sourceType: .web,
                canonicalURL: testCase.url,
                sourceDomain: testCase.domain,
                title: "Queued Story",
                authors: [],
                summary: "",
                state: .queue,
                queueOrder: Double(index),
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "queued",
                estimatedMinutes: 0,
                publishedAt: nil,
                savedAt: Date(timeIntervalSince1970: 1_770_000_000),
                progressLocatorID: nil,
                progressRatio: 0,
                blocks: [],
                transcriptMetadata: nil,
                transcriptSegments: []
            )
            store.items.append(item)
            store.applyExtractedWebArticle(extracted, targetID: item.id, fallbackLocalID: item.id)
            let updated = try #require(store.items.first(where: { $0.id == item.id }))
            #expect(updated.accessState == .paywallPreview)
            #expect(updated.importStatus == "fallback")
            let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
                accessState: updated.accessState,
                bodyCompleteness: updated.bodyCompleteness,
                importStatus: updated.importStatus,
                proseBlockCount: 1,
                isTranscriptOrMedia: false,
                transcriptSegmentCount: 0
            )
            #expect(openAction == .showPaywallHandoff)

            let previewApplied = store.applyPreviewExtractionResult(extracted, to: item)
            #expect(previewApplied.accessState == .paywallPreview)
            #expect(previewApplied.importStatus == "fallback")
        }

        // 2. Direct/offline HTTP 401, 402, 403 produce clean Safari paywall handoff (not a failure error);
        //    HTTP 404 and 429 continue to return .failure(.httpStatus(...)).
        let wallURL = try #require(URL(string: "https://www.economist.com/finance/2026/12/23/central-bank-outlook"))
        let deniedHTML = Data(
            """
            <html><head>
            <title>403 Forbidden</title>
            <meta property="og:title" content="Central Bank Outlook for 2027" />
            <meta property="og:description" content="Subscribers can read the full macroeconomic forecast." />
            <meta property="og:image" content="https://cdn.economist.com/cover.jpg" />
            </head><body><p>Access denied.</p></body></html>
            """.utf8
        )
        for statusCode in [401, 402, 403] {
            let result = LiveWebArticleExtractor.classifyDirectHTTPResponse(
                statusCode: statusCode,
                data: deniedHTML,
                contentType: "text/html; charset=utf-8",
                effectiveURL: wallURL
            )
            guard case .success(let handoff) = result else {
                Issue.record("Expected HTTP \(statusCode) to produce clean Safari paywall handoff, got \(result)")
                continue
            }
            #expect(handoff.accessState == .paywallPreview)
            #expect(handoff.fallbackReason == "http_\(statusCode)_paywall")
            #expect(handoff.estimatedReadingMinutes == 0)
            #expect(handoff.title == "Central Bank Outlook for 2027")
            #expect(handoff.heroImageURL?.absoluteString == "https://cdn.economist.com/cover.jpg")
        }

        for nonPaywallStatus in [404, 429, 503] {
            let result = LiveWebArticleExtractor.classifyDirectHTTPResponse(
                statusCode: nonPaywallStatus,
                data: Data("error".utf8),
                contentType: "text/html",
                effectiveURL: wallURL
            )
            #expect(result == .failure(.httpStatus(nonPaywallStatus)))
        }

        // 2b. Cloudflare/WAF HTTP 403 challenge classifies as .fetchFailed (NOT .paywallPreview)
        //     and strips generic WAF/Access Denied titles in favor of the URL slug fallback.
        let wafURL = try #require(URL(string: "https://public-magazine.example.com/2026/grid-architecture-deep-dive"))
        let cloudflareChallengeHTML = Data(
            """
            <html><head><title>Attention Required! | Cloudflare</title></head>
            <body><div class="cf-error-details"><p>Please enable cookies.</p>
            <script src="/cdn-cgi/challenge-platform/h/g/orchestrate/chl_page/v1"></script>
            <span>Cloudflare Ray ID: 987654321</span></div></body></html>
            """.utf8
        )
        let wafResult = LiveWebArticleExtractor.classifyDirectHTTPResponse(
            statusCode: 403,
            data: cloudflareChallengeHTML,
            contentType: "text/html; charset=utf-8",
            effectiveURL: wafURL
        )
        guard case .success(let wafArticle) = wafResult else {
            Issue.record("Expected WAF 403 challenge to return clean .fetchFailed article, got \(wafResult)")
            return
        }
        #expect(wafArticle.accessState == .fetchFailed)
        #expect(wafArticle.fallbackReason == "http_403_waf_challenge")
        #expect(wafArticle.blocks.isEmpty)
        #expect(wafArticle.title == "Grid Architecture Deep Dive")
        #expect(!wafArticle.title.localizedCaseInsensitiveContains("cloudflare"))
        #expect(!wafArticle.title.localizedCaseInsensitiveContains("attention required"))

        let prefixedDeniedHTML = Data(
            "<html><head><title>Access Denied | The Economist</title></head><body><p>Sign in</p></body></html>".utf8
        )
        let prefixedDeniedResult = LiveWebArticleExtractor.classifyDirectHTTPResponse(
            statusCode: 403,
            data: prefixedDeniedHTML,
            contentType: "text/html",
            effectiveURL: wallURL
        )
        guard case .success(let prefixedPaywall) = prefixedDeniedResult else {
            Issue.record("Expected non-WAF 403 to return .paywallPreview, got \(prefixedDeniedResult)")
            return
        }
        #expect(prefixedPaywall.accessState == .paywallPreview)
        #expect(prefixedPaywall.title == "Central Bank Outlook")
        #expect(!prefixedPaywall.title.localizedCaseInsensitiveContains("access denied"))

        // 3. Offline HTML paywall/teaser detection honors Constitution IV while allowing full public articles.
        let paywalledJSONLDHTML = """
        <html><head>
        <title>Subscriber Deep Dive</title>
        <meta property="og:description" content="Lead preview paragraph for readers." />
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"NewsArticle","isAccessibleForFree":false,"wordCount":1200}
        </script>
        </head><body><article>
        <p>Lead preview paragraph for readers.</p>
        <p>Subscribe to continue reading the full analysis.</p>
        </article></body></html>
        """
        let lockedArticle = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: paywalledJSONLDHTML, baseURL: wallURL)
        )
        #expect(lockedArticle.accessState == .paywallPreview)
        #expect(lockedArticle.fallbackReason == "jsonld_not_accessible_for_free")
        #expect(lockedArticle.estimatedReadingMinutes == 0)

        // 3b. Paid meta tags without JSON-LD/English CTA fail closed to .paywallPreview on anonymous extraction.
        let paidMetaOnlyHTML = """
        <html><head>
        <title>Locked Non-English Investigation</title>
        <meta property="article:content_tier" content="locked" />
        </head><body><article>
        <p>Une courte introduction avant le mur payant rendu en JavaScript.</p>
        </article></body></html>
        """
        let paidMetaArticle = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: paidMetaOnlyHTML, baseURL: wallURL)
        )
        #expect(paidMetaArticle.accessState == .paywallPreview)
        #expect(paidMetaArticle.fallbackReason == "publisher_paid_metadata")

        // 3c. Nested JSON-LD mainEntity isAccessibleForFree: false + comma-formatted wordCount.
        let nestedMainEntityHTML = """
        <html><head>
        <title>Nested Schema Paywall</title>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"WebPage","mainEntity":{"@type":"NewsArticle","isAccessibleForFree":false,"wordCount":"1,200"}}
        </script>
        </head><body><article>
        <p>Opening teaser paragraph for the nested schema article.</p>
        </article></body></html>
        """
        let nestedLocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: nestedMainEntityHTML, baseURL: wallURL)
        )
        #expect(nestedLocked.accessState == .paywallPreview)
        #expect(nestedLocked.fallbackReason == "jsonld_not_accessible_for_free")

        let commaWordCountHTML = """
        <html><head>
        <title>Comma Word Count Truncated</title>
        <meta name="lp.article:access" content="subscriber" />
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"NewsArticle","wordCount":"1,200"}
        </script>
        </head><body><article>
        <p>Short subscriber teaser paragraph covering only a small fraction of the full declared article length.</p>
        </article></body></html>
        """
        let commaTruncated = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: commaWordCountHTML, baseURL: wallURL)
        )
        #expect(commaTruncated.accessState == .paywallPreview)
        #expect(commaTruncated.fallbackReason == "metadata_preview_truncated")

        // 3d. Explicit authorized Safari DOM capture preserves full blocks as .authorizedFull.
        let authorizedCaptured = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(
                html: paywalledJSONLDHTML,
                baseURL: wallURL,
                isAuthorizedCapture: true
            )
        )
        #expect(authorizedCaptured.accessState == .authorizedFull)
        #expect(authorizedCaptured.blocks.count >= 2)

        let teaserOnlyHTML = """
        <html><head><title>Teaser Article</title></head>
        <body><article>
        <p>Short opening paragraph introducing the investigation into regional transit budgets.</p>
        <p>Subscribe to continue reading this article.</p>
        </article></body></html>
        """
        let teaserURL = try #require(URL(string: "https://local-paper.example.com/transit-budget"))
        let teaserArticle = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(
                html: teaserOnlyHTML,
                baseURL: teaserURL
            )
        )
        #expect(teaserArticle.accessState == .paywallPreview)
        #expect(teaserArticle.fallbackReason == "paywall_teaser_detected")

        let publicMajorPublisherHTML = """
        <html><head>
        <title>Open Public Briefing on Grid Batteries</title>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"NewsArticle","isAccessibleForFree":true,"author":{"@type":"Person","name":"Jane Reporter"}}
        </script>
        </head><body><article>
        <p>Utility-scale grid batteries deployed across three continents reached record installation capacity this quarter, according to verified public filings and energy market operators.</p>
        <p>Analysts note that falling lithium iron phosphate cell prices and faster interconnection queues enabled regional utilities to replace peaking gas turbines ahead of schedule.</p>
        <p>Independent grid reliability reviews show evening ramp stability improved significantly during winter demand peaks without raising wholesale consumer tariffs.</p>
        </article></body></html>
        """
        let publicBloombergURL = try #require(URL(string: "https://www.bloomberg.com/news/articles/2026-12-23/grid-batteries"))
        let publicExtracted = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: publicMajorPublisherHTML, baseURL: publicBloombergURL)
        )
        #expect(publicExtracted.accessState == .publicFull)
        #expect(publicExtracted.blocks.count >= 3)
        #expect(publicExtracted.estimatedReadingMinutes >= 1)

        // 4. Offline HTML Constitution IV hardening: visible paywall banners/CTAs outside <article>,
        //    short <20-char CTAs, boilerplate-filtered CTAs, metered >=220-word previews, paid meta/microdata,
        //    and zero false positives from inert <script>/<template> blocks.
        let longMeteredProse = Array(repeating: "Global manufacturing supply chains adjusted rapidly across industrial ports and energy corridors during the fourth quarter.", count: 16).joined(separator: " ")

        let bannerOutsideArticleHTML = """
        <html><head><title>Metered Feature With Paywall Div</title></head>
        <body>
        <article><p>\(longMeteredProse)</p></article>
        <div class="paywall"><h2>Subscribe to continue reading</h2></div>
        </body></html>
        """
        let bannerLocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: bannerOutsideArticleHTML, baseURL: publicBloombergURL)
        )
        #expect(bannerLocked.accessState == .paywallPreview)
        #expect(bannerLocked.fallbackReason == "paywall_teaser_detected")

        let boilerplateSubscriberCTAHTML = """
        <html><head><title>Subscriber CTA Inside Article</title></head>
        <body><article>
        <p>\(longMeteredProse)</p>
        <p>Already a subscriber? Log in</p>
        </article></body></html>
        """
        let subscriberCTALocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: boilerplateSubscriberCTAHTML, baseURL: publicBloombergURL)
        )
        #expect(subscriberCTALocked.accessState == .paywallPreview)

        let shortSignInCTAHTML = """
        <html><head><title>Short Sign In Gate</title></head>
        <body><article>
        <p>\(longMeteredProse)</p>
        <p>Sign in to read</p>
        </article></body></html>
        """
        let shortSignInLocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: shortSignInCTAHTML, baseURL: publicBloombergURL)
        )
        #expect(shortSignInLocked.accessState == .paywallPreview)

        let premiumMetaHTML = """
        <html><head>
        <title>Premium Meta Article</title>
        <meta name="article.access" content="premium" />
        </head><body><article><p>\(longMeteredProse)</p></article></body></html>
        """
        let premiumMetaLocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: premiumMetaHTML, baseURL: publicBloombergURL)
        )
        #expect(premiumMetaLocked.accessState == .paywallPreview)
        #expect(premiumMetaLocked.fallbackReason == "publisher_paid_metadata")

        let compoundTierMetaHTML = """
        <html><head>
        <title>Compound Paid Tier</title>
        <meta property="article.content_tier" content="paid_subscriber" />
        </head><body><article><p>\(longMeteredProse)</p></article></body></html>
        """
        let compoundTierLocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: compoundTierMetaHTML, baseURL: publicBloombergURL)
        )
        #expect(compoundTierLocked.accessState == .paywallPreview)

        let microdataLockedHTML = """
        <html><head><title>Microdata Locked Story</title></head>
        <body><article>
        <meta itemprop="isAccessibleForFree" content=" false " />
        <p>\(longMeteredProse)</p>
        </article></body></html>
        """
        let microdataLocked = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: microdataLockedHTML, baseURL: publicBloombergURL)
        )
        #expect(microdataLocked.accessState == .paywallPreview)
        #expect(microdataLocked.fallbackReason == "microdata_not_accessible_for_free")

        let authorizedFromPaywallBanner = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(
                html: bannerOutsideArticleHTML,
                baseURL: publicBloombergURL,
                isAuthorizedCapture: true
            )
        )
        #expect(authorizedFromPaywallBanner.accessState == .authorizedFull)

        let inertTemplatePublicHTML = """
        <html><head><title>Public Article With Inert Template</title></head>
        <body>
        <template><div class="paywall"><h2>Subscribe to continue reading</h2></div></template>
        <script>const wall = '<div data-paywall="true">Sign in to read</div>';</script>
        <article>
        <p>First full paragraph of an open public engineering post describing distributed consensus benchmarks.</p>
        <p>Second full paragraph showing real throughput metrics across multi-region clusters without any paywall.</p>
        <p>Third full paragraph concluding the open-access study with reproducible latency charts.</p>
        </article></body></html>
        """
        let inertTemplatePublic = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: inertTemplatePublicHTML, baseURL: publicBloombergURL)
        )
        #expect(inertTemplatePublic.accessState == .publicFull)

        // 4b. False-positive hardening & paid article:template parity (blind-review #3 repros):
        //     - Global site chrome (<header>/<nav>/<aside>) with "Already a subscriber?", adjacent
        //       "Sign in" + "To Read" links, and related-story "Subscribers Only" badges never downgrade
        //       a full free public article.
        //     - Inert <template> paywall markup placed INSIDE <article> never leaks into blocks.
        //     - Code examples (<code/pre>) and normal prose ("sign in with their passkey to continue...")
        //       never false-positive paywall banners or action phrases.
        //     - Paid article:template values (premium/subscriber/paid_preview) fail closed while
        //       commented-out / <template> meta tags never trigger isPaidMeta.
        let freeLongArticle = Array(repeating: "Open scientific datasets from coastal observatories confirm steady improvements in grid storage efficiency across regional transmission networks.", count: 18).joined(separator: " ")

        let freemiumNavChromeHTML = """
        <html><head>
        <title>Open Policy Analysis</title>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"NewsArticle","isAccessibleForFree":true}
        </script>
        </head><body>
        <header><nav><span>Already a subscriber?</span><a href="/login">Sign in</a></nav></header>
        <article><p>\(freeLongArticle)</p></article>
        </body></html>
        """
        let freemiumNavResult = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: freemiumNavChromeHTML, baseURL: publicBloombergURL)
        )
        #expect(freemiumNavResult.accessState == .publicFull)

        let adjacentNavLinksHTML = """
        <html><head><title>Open Engineering Essay</title></head><body>
        <header><a href="/login">Sign in</a><a href="/saved">To Read</a></header>
        <div><a href="/login">Sign in</a><a href="/saved">To Read</a></div>
        <article><p>\(freeLongArticle)</p></article>
        </body></html>
        """
        let adjacentNavResult = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: adjacentNavLinksHTML, baseURL: publicBloombergURL)
        )
        #expect(adjacentNavResult.accessState == .publicFull)

        let asideRelatedSubscribersOnlyHTML = """
        <html><head>
        <title>Open Climate Report</title>
        <script type="application/ld+json">
        {"@context":"https://schema.org","@type":"NewsArticle","isAccessibleForFree":true}
        </script>
        </head><body>
        <article><p>\(freeLongArticle)</p></article>
        <aside><h3>Related Stories</h3><span>Subscribers Only</span></aside>
        </body></html>
        """
        let asideRelatedResult = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: asideRelatedSubscribersOnlyHTML, baseURL: publicBloombergURL)
        )
        #expect(asideRelatedResult.accessState == .publicFull)

        let templateInsideArticleHTML = """
        <html><head><title>Open Article With Nested Template</title></head><body>
        <article>
        <p>\(freeLongArticle)</p>
        <template><div class="paywall"><h2>Subscribe to continue reading</h2></div></template>
        </article>
        </body></html>
        """
        let templateInsideArticleResult = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: templateInsideArticleHTML, baseURL: publicBloombergURL)
        )
        #expect(templateInsideArticleResult.accessState == .publicFull)
        #expect(!templateInsideArticleResult.blocks.contains { $0.plainText.lowercased().contains("subscribe to continue reading") })

        let techCodeAndNormalProseHTML = """
        <html><head><title>Authentication &amp; Webhooks Engineering Guide</title></head><body>
        <article>
        <p>Users sign in with their passkey to continue the setup flow across enterprise identity providers.</p>
        <p>Developers register an application to read webhook events, and team members sign in to read webhook events in the audit console.</p>
        <p>When auditing third-party markup, parsers ignore code snippets such as <code>&lt;div class="paywall"&gt;</code> and block samples below.</p>
        <pre>data-paywall="true"</pre>
        <p>Sign in to continue the discussion in the open community forum.</p>
        </article>
        </body></html>
        """
        let techProseResult = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: techCodeAndNormalProseHTML, baseURL: publicBloombergURL)
        )
        #expect(techProseResult.accessState == .publicFull)

        for paidTemplateValue in ["premium", "subscriber", "paid_preview"] {
            let paidTemplateHTML = """
            <html><head>
            <title>Paid Template Story</title>
            <meta name="article:template" content="\(paidTemplateValue)" />
            </head><body><article><p>\(freeLongArticle)</p></article></body></html>
            """
            let paidTemplateResult = try #require(
                LiveWebArticleExtractor.extractFromCapturedHTML(html: paidTemplateHTML, baseURL: publicBloombergURL)
            )
            #expect(paidTemplateResult.accessState == .paywallPreview)
            #expect(paidTemplateResult.fallbackReason == "publisher_paid_metadata")
        }

        let commentedPaidMetaHTML = """
        <html><head>
        <title>Commented Meta Public Article</title>
        <!-- <meta name="article:access" content="paid" /> -->
        <template><meta name="article:template" content="premium" /></template>
        </head><body><article><p>\(freeLongArticle)</p></article></body></html>
        """
        let commentedPaidMetaResult = try #require(
            LiveWebArticleExtractor.extractFromCapturedHTML(html: commentedPaidMetaHTML, baseURL: publicBloombergURL)
        )
        #expect(commentedPaidMetaResult.accessState == .publicFull)

        // 5. WAF 403 .fetchFailed state & cache integrity in applyPreviewExtractionResult,
        //    legacy allowlist_handoff + fetch_failed isolation, Zone C saveURL / AuthorDirectory
        //    protection, and showSavedBanner suppression.
        let fetchFailedLegacyPayload: [String: Any] = [
            "title": "Blocked Public Essay",
            "access_state": "fetch_failed",
            "paywall_policy": "allowlist_handoff",
            "fallback_reason": "http_403_waf_challenge",
            "blocks": []
        ]
        let fetchFailedLegacyData = try JSONSerialization.data(withJSONObject: fetchFailedLegacyPayload)
        let decodedFetchFailed = try LiveWebArticleExtractor.decodeEdgeExtractResponse(
            data: fetchFailedLegacyData,
            requestedURL: wafURL
        )
        let unwrappedFetchFailed = try #require(decodedFetchFailed)
        #expect(unwrappedFetchFailed.accessState == .fetchFailed, "fetch_failed must never be misclassified as paywallPreview")

        let wafAuthorDomain = "waf-author-integrity-\(UUID().uuidString.lowercased()).example.com"
        let wafAuthorURL = try #require(URL(string: "https://\(wafAuthorDomain)/2026/grid-architecture"))
        let wafWithPublisherAuthor = try LiveWebArticleExtractor.classifyDirectHTTPResponse(
            statusCode: 403,
            data: Data("<html><head><title>Just a moment...</title></head><body><script src=\"/cdn-cgi/challenge-platform/h/g/orchestrate/chl_page/v1\"></script><span>Cloudflare Ray ID: 987654321</span></body></html>".utf8),
            contentType: "text/html",
            effectiveURL: wafAuthorURL
        ).get()
        #expect(wafWithPublisherAuthor.accessState == .fetchFailed)

        let summaryPreviewItem = LibraryItemViewModel(
            id: "discover-waf-preview",
            articleID: "art-discover-waf-preview",
            sourceType: .web,
            canonicalURL: wafAuthorURL.absoluteString,
            sourceDomain: wafAuthorDomain,
            title: "Original Discover Headline",
            authors: ["Elena Vasquez"],
            summary: "Original summary from Discover feed.",
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 8,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .summaryOnly
        )
        let sentinelBlock = ContentBlock(locatorID: "sentinel_0", position: 0, blockType: "paragraph", plainText: "Existing cached projection.")
        ArticleDocumentProjectionCache.shared.cacheExtracted(
            articleID: summaryPreviewItem.articleID,
            blocks: [sentinelBlock],
            markdownBody: nil,
            contentSha256: nil,
            tables: [:],
            codeLanguages: [:],
            locatorAliases: [:]
        )
        let failedPreview = store.applyPreviewExtractionResult(wafWithPublisherAuthor, to: summaryPreviewItem)
        #expect(failedPreview.accessState == .fetchFailed)
        #expect(failedPreview.bodyCompleteness == .empty)
        #expect(failedPreview.importStatus == "failed")
        #expect(failedPreview.fallbackReason == "http_403_waf_challenge")
        #expect(failedPreview.blocks.isEmpty)
        #expect(failedPreview.title == "Original Discover Headline")
        #expect(failedPreview.authors == ["Elena Vasquez"])
        #expect(ArticleDocumentProjectionCache.shared.cachedDocument(for: summaryPreviewItem.articleID)?.blocks.count == 1)

        store.bannerMessage = nil
        store.items.append(summaryPreviewItem)
        store.applyExtractedWebArticle(wafWithPublisherAuthor, targetID: summaryPreviewItem.id, fallbackLocalID: summaryPreviewItem.id, showSavedBanner: true)
        let savedAfterWAF = try #require(store.items.first { $0.id == summaryPreviewItem.id })
        #expect(store.bannerMessage == nil, "showSavedBanner must not display 'Saved:' when accessState is .fetchFailed")
        #expect(savedAfterWAF.accessState == .fetchFailed)
        #expect(savedAfterWAF.bodyCompleteness == .empty)
        #expect(savedAfterWAF.importStatus == "failed")
        #expect(savedAfterWAF.title == "Original Discover Headline")
        #expect(savedAfterWAF.authors == ["Elena Vasquez"], "WAF 403 .fetchFailed must preserve existing real authors")
        #expect(savedAfterWAF.summary == "Original summary from Discover feed.")
        if let wafFallbackAuthor = wafWithPublisherAuthor.authors.first {
            #expect(
                AuthorDirectory.profile(forAuthorName: wafFallbackAuthor, domain: wafAuthorDomain) == nil,
                "WAF 403 .fetchFailed must never pollute AuthorDirectory with publisher fallback author"
            )
        }

        // 5b. Zone C .authorizedFull items (including 1-block or coverless web items) skip anonymous
        //     re-extraction in both saveURL paths and never pollute AuthorDirectory on rejected anonymous payloads.
        let zoneCDomain = "zonec-integrity-\(UUID().uuidString.lowercased()).example.com"
        let zoneCURL = try #require(URL(string: "https://\(zoneCDomain)/2026/subscriber-dispatch"))
        let oneBlockZoneCItem = LibraryItemViewModel(
            id: "zonec-one-block",
            articleID: "art-zonec-one-block",
            sourceType: .web,
            canonicalURL: zoneCURL.absoluteString,
            sourceDomain: zoneCDomain,
            title: "Subscriber Dispatch",
            authors: ["Claire Moreau"],
            summary: "Authorized dispatch captured in Safari.",
            state: .queue,
            queueOrder: -10,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .authorizedFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: nil,
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(
                    locatorID: "blk_zonec_0",
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Complete single-paragraph subscriber note authorized via Safari session capture."
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )
        #expect(!ReaderPodAppStore.shouldAnonymouslyReExtractDuplicate(oneBlockZoneCItem))
        #expect(!ReaderPodAppStore.shouldAnonymouslySupplementSyncedItem(oneBlockZoneCItem, backendTextCount: 0, backendHasCover: false))
        #expect(!ReaderPodAppStore.shouldAnonymouslySupplementSyncedItem(oneBlockZoneCItem, backendTextCount: 1, backendHasCover: false))
        #expect(!ReaderPodAppStore.shouldAnonymouslySupplementSyncedItem(oneBlockZoneCItem, backendTextCount: 5, backendHasCover: false))
        #expect(ReaderPodAppStore.shouldAnonymouslySupplementSyncedItem(summaryPreviewItem, backendTextCount: 5, backendHasCover: false))

        store.items.append(oneBlockZoneCItem)
        store.bannerMessage = nil
        let duplicateSaveResult = store.saveURL(zoneCURL.absoluteString)
        #expect(duplicateSaveResult?.deduplicated == true)
        #expect(duplicateSaveResult?.item.accessState == .authorizedFull)
        #expect(store.bannerMessage == String(localized: "Already in your Queue."))

        let rogueAuthorName = "Rogue Anonymous Bot \(UUID().uuidString.prefix(6))"
        let anonymousPaywallOverZoneC = ExtractedWebArticle(
            title: "Subscribe to continue",
            authors: [rogueAuthorName],
            summary: "Paywall summary",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .paywallPreview,
            paywallPolicy: "html_paywall_handoff",
            fallbackReason: "paywall_teaser_detected"
        )
        store.applyExtractedWebArticle(
            anonymousPaywallOverZoneC,
            targetID: oneBlockZoneCItem.id,
            fallbackLocalID: oneBlockZoneCItem.id,
            showSavedBanner: true
        )
        let preservedZoneC = try #require(store.items.first { $0.id == oneBlockZoneCItem.id })
        #expect(preservedZoneC.accessState == .authorizedFull)
        #expect(preservedZoneC.authors == ["Claire Moreau"])
        #expect(preservedZoneC.blocks.count == 1)
        #expect(
            AuthorDirectory.profile(forAuthorName: rogueAuthorName, domain: zoneCDomain) == nil,
            "Rejected anonymous extraction over Zone C .authorizedFull must never pollute AuthorDirectory"
        )
    }

    @Test("Readable preview items with unknown stored completeness never refetch or bump contentVersion")
    func extractPreviewItemAndApplyPreviewPreserveEquivalentFullBodyWithoutUnexpectedReplace() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let clock = MockClock()
        let transport = StubHTTPTransport()
        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = try makeIsolatedStore(discoverService: service)

        let fullBlocks = (0..<49).map { idx in
            ContentBlock(
                locatorID: "blk_x_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "X article paragraph \(idx) with substantial narrative detail for readability checks."
            )
        }
        let previewURL = "https://x.com/examplewriter/article/2127067108588618169"
        let previewXItem = LibraryItemViewModel(
            id: "preview-x-49",
            articleID: "art-x-49",
            sourceType: .xArticle,
            canonicalURL: previewURL,
            sourceDomain: "x.com",
            title: "Long-Form X Essay",
            authors: ["Example Writer"],
            summary: "Full preview body already hydrated.",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 8,
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: fullBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .unknown,
            contentVersion: 1
        )

        // 1. extractPreviewItem must resolve effective completeness -> .renderCachedFull without refetching.
        let extractedPreview = await store.extractPreviewItem(previewXItem)
        #expect(extractedPreview.accessState == .publicFull)
        #expect(extractedPreview.importStatus == "ready")
        #expect(extractedPreview.blocks.count == 49)
        #expect(extractedPreview.contentVersion == 1)

        // 2. applyPreviewExtractionResult with equivalent full blocks must preserve locators & contentVersion.
        let equivalentExtraction = ExtractedWebArticle(
            title: "Long-Form X Essay",
            authors: ["Example Writer"],
            summary: "Full preview body already hydrated.",
            heroImageURL: nil,
            blocks: fullBlocks,
            estimatedReadingMinutes: 8,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .publicFull,
            paywallPolicy: "open_web"
        )
        let applied = store.applyPreviewExtractionResult(equivalentExtraction, to: previewXItem)
        #expect(applied.contentVersion == 1, "Equivalent full preview extraction must not bump contentVersion")
        #expect(applied.bodyCompleteness == .full)
        #expect(applied.blocks.map(\.locatorID) == fullBlocks.map(\.locatorID))

        // 3. makePreviewItem, savePreviewItemToQueue, and saveDiscoverCard infer .full for ready full-block items.
        let discoverCard = DiscoverCardItem(
            id: "disc-x-49",
            articleID: "art-disc-x-49",
            canonicalURL: previewURL,
            sourceName: "x.com",
            sourceDomain: "x.com",
            authors: ["Example Writer"],
            title: "Long-Form X Essay",
            summary: "Full preview body already hydrated.",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 8,
            coverImageURL: nil,
            editorialTone: .deepInk,
            topics: ["ai"],
            reasonKind: .editorialPick,
            reasonLabel: "Top Pick",
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            blocks: fullBlocks,
            bodyCompleteness: .unknown
        )
        let generatedPreview = store.makePreviewItem(from: discoverCard)
        #expect(generatedPreview.bodyCompleteness == .full)
        #expect(generatedPreview.accessState == .publicFull)
        #expect(generatedPreview.importStatus == "ready")
        #expect(generatedPreview.blocks.count == 49)

        let queuedFromUnknownPreview = store.savePreviewItemToQueue(previewXItem, suppressBanner: true)
        #expect(queuedFromUnknownPreview.bodyCompleteness == .full)
        #expect(store.provisionalLocalItemIDs.contains(queuedFromUnknownPreview.id))
        store.deleteItem(queuedFromUnknownPreview.id)

        let savedCardItem = store.saveDiscoverCard(discoverCard, recordSaveSignal: false, suppressBanner: true)
        #expect(savedCardItem.bodyCompleteness == .full)
        #expect(store.provisionalLocalItemIDs.contains(savedCardItem.id))

        // 4. applyPreviewExtractionResult must refuse empty-block or .fetchFailed overwrites on full items.
        let emptyExtraction = ExtractedWebArticle(
            title: "Empty Response",
            authors: [],
            summary: "",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .publicFull,
            paywallPolicy: "open_web"
        )
        let preservedOnEmpty = store.applyPreviewExtractionResult(emptyExtraction, to: previewXItem)
        #expect(preservedOnEmpty.blocks.count == 49)
        #expect(preservedOnEmpty.contentVersion == 1)

        let shortFullBlocks = (0..<3).map { idx in
            ContentBlock(locatorID: "short_\(idx)", position: idx, blockType: "paragraph", plainText: "Short full \(idx).")
        }
        let shortFullPreview = LibraryItemViewModel(
            id: "preview-short-full",
            articleID: "art-short-full",
            sourceType: .web,
            canonicalURL: "https://example.com/short-full",
            sourceDomain: "example.com",
            title: "Short Full",
            authors: ["Author"],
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
            estimatedMinutes: 1,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: shortFullBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full,
            contentVersion: 1
        )
        let failedExtraction = ExtractedWebArticle(
            title: "Failed",
            authors: [],
            summary: "",
            heroImageURL: nil,
            blocks: [],
            estimatedReadingMinutes: 0,
            audioStreamURL: nil,
            isPodcast: false,
            accessState: .fetchFailed,
            paywallPolicy: "open_web",
            fallbackReason: "http_502"
        )
        let preservedShortFull = store.applyPreviewExtractionResult(failedExtraction, to: shortFullPreview)
        #expect(preservedShortFull.blocks.count == 3)
        #expect(preservedShortFull.accessState == .publicFull)
    }

    @Test("Provisional local UUID items suppress doomed cloud PATCH/DELETE 404 mutations across undo, bulk actions, imports, and cold restart")
    func provisionalLocalUUIDItemsSuppressCloudMutationsAndDeletesWhileSyncedCloudItemsSync() async throws {
        let (tempDir, cacheURL) = makeTempCacheURL()
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbPath = tempDir.appendingPathComponent("provisional-sync.sqlite").path
        let persistentDB = try ReaderPodDatabase.atPath(dbPath)
        let clock = MockClock()
        let transport = StubHTTPTransport()
        let service = makeService(transport: transport, cacheFileURL: cacheURL, clock: clock)
        let store = ReaderPodAppStore(
            database: persistentDB,
            apiBaseURL: nil,
            overrideOnboardingCompleted: true,
            discoverService: service
        )
        store.cloudLibraryAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.com/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "tok-cloud-test"),
            transport: transport
        )

        let blocks = (0..<4).map { idx in
            ContentBlock(
                locatorID: "blk_prov_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Provisional local item paragraph \(idx) with enough narrative text to pass completeness checks."
            )
        }
        let sharedURL = "https://example.com/provisional-local-article"
        let previewA = LibraryItemViewModel(
            id: "preview-prov-a",
            articleID: "art-prov-a",
            sourceType: .web,
            canonicalURL: sharedURL,
            sourceDomain: "example.com",
            title: "Provisional Test Article",
            authors: ["Author A"],
            summary: "Summary A",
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
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )

        // 1. Exercise savePreviewItemToQueue, saveDiscoverCard, move/pin/favorite/tag/readStatus/reorder/bulk, delete -> undo -> delete.
        let savedFirst = store.savePreviewItemToQueue(previewA, suppressBanner: true)
        let discoverDup = DiscoverCardItem(
            id: "disc-dup-b",
            articleID: "art-prov-b",
            canonicalURL: "https://example.com/second-provisional-article",
            sourceName: "example.com",
            sourceDomain: "example.com",
            authors: ["Author A"],
            title: "Provisional Duplicate Card",
            summary: "Second provisional article",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 4,
            coverImageURL: nil,
            editorialTone: .deepInk,
            topics: ["reading"],
            reasonKind: .editorialPick,
            reasonLabel: "Top Pick",
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            blocks: blocks
        )
        let savedSecond = store.saveDiscoverCard(discoverDup, recordSaveSignal: false, suppressBanner: true)

        #expect(store.provisionalLocalItemIDs.contains(savedFirst.id))
        #expect(store.provisionalLocalItemIDs.contains(savedSecond.id))
        #expect(!store.isSyncedCloudLibraryItemID(savedFirst.id))
        #expect(!store.isSyncedCloudLibraryItemID(savedSecond.id))

        store.moveItem(savedFirst.id, to: .archive)
        store.togglePin(savedFirst.id)
        store.toggleFavorite(savedFirst.id)
        store.setTags(["swift"], for: savedFirst.id)
        store.setReadStatus(itemID: savedFirst.id, isRead: true)
        store.updateReadingProgress(itemID: savedFirst.id, locatorID: "blk_prov_2", ratio: 1.0)
        store.reorderQueueItems(visibleIDs: [savedSecond.id], from: IndexSet(integer: 0), to: 0)
        store.bulkArchive([savedSecond.id])
        store.bulkAddTag("queued", to: [savedSecond.id])

        // Dedup of provisional duplicate UUID must not fire DELETE.
        let duplicateUUID = UUID().uuidString
        let duplicateRow = LibraryItemViewModel(
            id: duplicateUUID,
            articleID: "art-prov-dup",
            sourceType: .web,
            canonicalURL: sharedURL,
            sourceDomain: "example.com",
            title: "Provisional Test Article",
            authors: ["Author A"],
            summary: "Summary A",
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
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )
        store.markProvisionalLocalItem(duplicateUUID)
        store.items.append(duplicateRow)
        store.deduplicateLibraryItems(trigger: "article_save")

        // deleteItem -> performUndo must restore provisional membership and suppress re-delete / post-undo mutations.
        store.deleteItem(savedFirst.id)
        #expect(!store.provisionalLocalItemIDs.contains(savedFirst.id))
        store.performUndo()
        #expect(store.provisionalLocalItemIDs.contains(savedFirst.id))
        #expect(!store.isSyncedCloudLibraryItemID(savedFirst.id))
        store.toggleFavorite(savedFirst.id)
        store.deleteItem(savedFirst.id)

        // bulkDelete cleans up provisionalLocalItemIDs after suppression.
        store.bulkDelete([savedSecond.id])
        #expect(!store.provisionalLocalItemIDs.contains(savedSecond.id))

        // 2. Cold restart durability + importParsedEntries + mergeCloudInboxItems reconciliation.
        let coldCard = DiscoverCardItem(
            id: "disc-cold-persist",
            articleID: "art-cold-persist",
            canonicalURL: "https://example.com/cold-restart-provisional",
            sourceName: "example.com",
            sourceDomain: "example.com",
            authors: ["Author Cold"],
            title: "Cold Restart Essay",
            summary: "Persisted across launch",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 4,
            coverImageURL: nil,
            editorialTone: .deepInk,
            topics: ["swift"],
            reasonKind: .editorialPick,
            reasonLabel: "Pick",
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            blocks: blocks
        )
        let savedForColdRestart = store.saveDiscoverCard(coldCard, recordSaveSignal: false, suppressBanner: true)
        let localArchiveEntry = ImportedLibraryEntry(
            title: "Omnivore Local Entry",
            author: "Local Author",
            domain: "example.com",
            sourceURL: "https://example.com/omnivore-local-entry",
            tags: ["export"],
            note: "",
            blocks: blocks,
            highlights: [],
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            isArchived: false,
            isStarred: false
        )
        store.importParsedEntries([localArchiveEntry])
        let importedEntryItem = try #require(store.items.first(where: { $0.canonicalURL == "https://example.com/omnivore-local-entry" }))
        #expect(store.provisionalLocalItemIDs.contains(importedEntryItem.id))

        let relaunchedDB = try ReaderPodDatabase.atPath(dbPath)
        let relaunchedStore = ReaderPodAppStore(
            database: relaunchedDB,
            apiBaseURL: nil,
            overrideOnboardingCompleted: true,
            discoverService: service
        )
        relaunchedStore.cloudLibraryAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.com/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "tok-cloud-test"),
            transport: transport
        )
        #expect(relaunchedStore.provisionalLocalItemIDs.contains(savedForColdRestart.id))
        #expect(relaunchedStore.provisionalLocalItemIDs.contains(importedEntryItem.id))
        relaunchedStore.moveItem(savedForColdRestart.id, to: .archive)
        relaunchedStore.deleteItem(importedEntryItem.id)

        // When mergeCloudInboxItems reconciles a local provisional row against a cloud DTO,
        // the promoted server ID becomes synced and old provisional ID is cleared.
        let serverPromotedID = UUID().uuidString
        let cloudInboxDTO = LibraryItemDTO(
            id: serverPromotedID,
            articleID: "srv-art-cold-1",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            progressLocatorID: nil,
            progressRatio: 0,
            savedVia: .manual,
            importStatus: .ready,
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            article: ArticleSummaryDTO(
                id: "srv-art-cold-1",
                sourceType: .web,
                canonicalURL: "https://example.com/cold-restart-provisional",
                sourceDomain: "example.com",
                title: "Cold Restart Essay",
                authors: ["Author Cold"],
                publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
                detectedLanguage: "en",
                accessState: .publicFull,
                fallbackReason: nil,
                wordCount: 300,
                durationSeconds: nil,
                contentVersion: 1
            )
        )
        _ = relaunchedStore.mergeCloudInboxItems([cloudInboxDTO])
        #expect(!relaunchedStore.provisionalLocalItemIDs.contains(savedForColdRestart.id))
        #expect(!relaunchedStore.provisionalLocalItemIDs.contains(serverPromotedID))
        #expect(relaunchedStore.isSyncedCloudLibraryItemID(serverPromotedID))

        await Task.yield()
        try await Task.sleep(for: .milliseconds(50))

        let mutationRequests = transport.allRequests().filter { $0.url.path.contains("/library/items") }
        #expect(mutationRequests.isEmpty, "Provisional local UUIDs must never emit cloud PATCH/DELETE/bulk 404 requests")

        // Positive control: a synced cloud UUID item (not provisional) must emit DELETE when deleted.
        let syncedUUID = UUID().uuidString
        let syncedItem = LibraryItemViewModel(
            id: syncedUUID,
            articleID: "art-synced-1",
            sourceType: .web,
            canonicalURL: "https://example.com/synced-cloud-article",
            sourceDomain: "example.com",
            title: "Synced Test Article",
            authors: ["Author B"],
            summary: "Summary B",
            state: .queue,
            queueOrder: 1,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 4,
            publishedAt: Date(timeIntervalSince1970: 1_770_000_000),
            savedAt: Date(timeIntervalSince1970: 1_770_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )
        relaunchedStore.items.append(syncedItem)
        #expect(relaunchedStore.isSyncedCloudLibraryItemID(syncedUUID))
        relaunchedStore.deleteItem(syncedUUID)

        for _ in 0..<20 {
            if transport.allRequests().contains(where: { $0.method == "DELETE" && $0.url.path.hasSuffix("/library/items/\(syncedUUID)") }) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(
            transport.allRequests().contains(where: { $0.method == "DELETE" && $0.url.path.hasSuffix("/library/items/\(syncedUUID)") }),
            "Synced cloud library item must still emit DELETE /library/items/<uuid>"
        )
    }
}

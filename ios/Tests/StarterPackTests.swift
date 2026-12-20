import Foundation
import os
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class StarterPackTests: XCTestCase {
    private func makeItem(
        id: String,
        title: String? = nil,
        feedURL: String? = nil,
        fallbackFeedURL: String? = nil,
        language: String = "en",
        transport: String = "direct_rss"
    ) -> FeedDirectoryItemDTO {
        FeedDirectoryItemDTO(
            id: id,
            title: title ?? "Feed \(id)",
            subtitle: "Curated feed \(id)",
            feedURL: feedURL ?? "https://\(id).example.com/feed.xml",
            fallbackFeedURL: fallbackFeedURL,
            siteURL: "https://\(id).example.com",
            siteDomain: "\(id).example.com",
            language: language,
            categories: ["popular"],
            sourceKind: "feed",
            transport: transport,
            featuredRank: 1,
            subscriberCount: nil
        )
    }

    private func makePack(id: String = "test-pack", items: [FeedDirectoryItemDTO]) -> FeedStarterPackDTO {
        FeedStarterPackDTO(
            id: id,
            slug: id,
            title: [
                "en": "Test Pack",
                "zh-Hans": "测试合集",
                "zh-Hant": "測試合集",
                "fr": "Pack test",
                "ja": "テストパック",
                "es": "Paquete de prueba",
                "ko": "테스트 팩",
            ],
            subtitle: [
                "en": "Test pack description",
                "zh-Hans": "测试合集说明",
                "zh-Hant": "測試合集說明",
                "fr": "Description du pack",
                "ja": "テストパックの説明",
                "es": "Descripción del paquete",
                "ko": "테스트 팩 설명",
            ],
            icon: "cpu",
            accentToken: "indigo",
            languages: Array(Set(items.map(\.language))).sorted(),
            itemIDs: items.map(\.id),
            items: items
        )
    }

    func testAppBundleShipsPureStructuralConfigWithoutHardcodedStaticDirectory() throws {
        // Legacy hardcoded publication directory must NEVER be bundled in ReaderPodApp
        XCTAssertNil(
            Bundle.main.url(forResource: "feed-directory-v1", withExtension: "json")
                ?? Bundle.main.url(forResource: "feed-directory-v1", withExtension: "json", subdirectory: "Resources"),
            "Bundled static feed-directory-v1.json must be permanently removed (D9)"
        )

        let configURL = try XCTUnwrap(
            Bundle.main.url(forResource: "feed-directory-config", withExtension: "json")
                ?? Bundle.main.url(forResource: "feed-directory-config", withExtension: "json", subdirectory: "Resources"),
            "Pure structural feed-directory-config.json must exist in ReaderPodApp bundle"
        )
        let data = try Data(contentsOf: configURL)
        let rawText = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(rawText.contains("sparkles"), "feed-directory-config.json must contain ZERO sparkles icons")
        XCTAssertFalse(rawText.contains("\"items\""), "feed-directory-config.json must contain ZERO hardcoded items")
        XCTAssertFalse(rawText.contains("\"writers\""), "feed-directory-config.json must contain ZERO hardcoded writers")
        XCTAssertFalse(rawText.contains("\"item_ids\""), "feed-directory-config.json must contain ZERO hardcoded starter pack item_ids")
        XCTAssertFalse(rawText.contains("\"feed_url\""), "feed-directory-config.json must contain ZERO hardcoded feed_url entries")

        let config = try JSONDecoder().decode(FeedDirectoryConfigDTO.self, from: data)
        XCTAssertGreaterThanOrEqual(config.routeBuilders.count, 6)
        for builder in config.routeBuilders {
            XCTAssertTrue(builder.routeTemplate.contains("{input}"), "Route builder \(builder.id) must contain {input}")
        }
    }

    func testLastRefreshDiskCachePersistsAndRestoresOfflineStateA() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-dir-state-a-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)

        let liveItem = FeedDirectoryItemDTO(
            id: "live-hn-1",
            title: "Systems Dispatch",
            subtitle: "Distributed engineering notes",
            feedURL: "https://systems.example.org/rss.xml",
            siteURL: "https://systems.example.org",
            siteDomain: "systems.example.org",
            language: "en",
            categories: ["popular", "engineering"],
            sourceKind: "feed",
            transport: "direct_rss",
            rank: 1,
            authorityScore: 95.0,
            sourceBadge: "HN Top",
            recentPosts7d: 4
        )
        let liveWriter = FeedDirectoryItemDTO(
            id: "live-writer-1",
            title: "Ada Example",
            subtitle: "Deep essays",
            feedURL: "https://ada.example.org/feed.xml",
            siteURL: "https://ada.example.org",
            siteDomain: "ada.example.org",
            language: "en",
            categories: ["writers", "engineering"],
            sourceKind: "writer",
            transport: "direct_rss",
            authorID: "11111111-2222-5333-8444-555555555555",
            rank: 1,
            authorityScore: 92.0,
            sourceBadge: "Discover Verified",
            recentPosts7d: 2
        )
        let livePack = makePack(id: "engineering", items: [liveItem, makeItem(id: "eng-2"), makeItem(id: "eng-3")])
        let liveResponse = FeedDirectoryResponseDTO(
            contractVersion: 1,
            capabilities: FeedDirectoryCapabilitiesDTO(rsshubEnabled: false),
            availableLanguages: [FeedDirectoryLanguageCountDTO(code: "en", count: 3)],
            availableCategories: ["popular", "engineering", "writers"],
            items: [liveItem, makeItem(id: "eng-2"), makeItem(id: "eng-3")],
            writers: [liveWriter],
            routeBuilders: [],
            starterPacks: [livePack],
            generatedAt: "2026-12-20T00:00:00Z"
        )
        let payload = try JSONEncoder().encode(liveResponse)

        let onlineService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { req in
                let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (payload, http)
            }
        )

        await onlineService.loadDirectoryIfNeeded(languages: ["en"])
        XCTAssertTrue(onlineService.isLoadedFromEdge)
        XCTAssertNil(onlineService.staleNoticeCategory)
        XCTAssertFalse(onlineService.isColdStartUnavailable)
        XCTAssertEqual(onlineService.items.first?.id, "live-hn-1")
        XCTAssertEqual(onlineService.items.first?.sourceBadge, "HN Top")
        XCTAssertEqual(onlineService.items.first?.recentPosts7d, 4)
        XCTAssertEqual(onlineService.writers.map(\.id), ["live-writer-1"])
        XCTAssertEqual(onlineService.starterPacks.map(\.id), ["engineering"])
        XCTAssertEqual(onlineService.generatedAt, "2026-12-20T00:00:00Z")
        XCTAssertTrue(liveItem.provenanceMetadataLine?.contains("HN Top") == true)

        // Wait for detached atomic write using a wall-clock deadline instead of fixed iteration count
        let writeDeadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: cacheURL.path) && ContinuousClock.now < writeDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path), "Last-refresh JSON cache must persist in Application Support path")

        // State A: Cold restart offline restores the exact last-refreshed live results with honest offline indicator
        let offlineService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { _ in
                throw URLError(.notConnectedToInternet)
            }
        )
        await offlineService.loadDirectoryIfNeeded(languages: ["en"])
        XCTAssertTrue(offlineService.hasLoadedDiskCache)
        XCTAssertEqual(offlineService.staleNoticeCategory, .offline)
        XCTAssertFalse(offlineService.isColdStartUnavailable)
        XCTAssertEqual(offlineService.lastErrorCategory, .offline)
        XCTAssertEqual(offlineService.lastLoadError, .offline)
        XCTAssertEqual(offlineService.items.first?.id, "live-hn-1")
        XCTAssertEqual(offlineService.writers.map(\.id), ["live-writer-1"])
        XCTAssertEqual(offlineService.starterPacks.map(\.id), ["engineering"])
    }

    func testColdStartOfflineWithNoCacheReturnsHonestEmptyStateB() async {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-dir-state-b-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)

        let offlineColdService = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { _ in
                throw URLError(.notConnectedToInternet)
            }
        )

        await offlineColdService.loadDirectoryIfNeeded(languages: ["en"])
        XCTAssertTrue(offlineColdService.items.isEmpty, "Cold-start offline must NEVER fabricate or load hardcoded static items")
        XCTAssertTrue(offlineColdService.writers.isEmpty, "Cold-start offline must NEVER fabricate hardcoded static writers")
        XCTAssertTrue(offlineColdService.starterPacks.isEmpty, "Cold-start offline must NEVER fabricate hardcoded starter packs")
        XCTAssertFalse(offlineColdService.hasLoadedDiskCache)
        XCTAssertNil(offlineColdService.staleNoticeCategory)
        XCTAssertTrue(offlineColdService.isColdStartUnavailable)
        XCTAssertEqual(offlineColdService.lastErrorCategory, .offline)
        XCTAssertEqual(offlineColdService.lastLoadError, .offline)
    }

    func testStrictContentLanguageIsolationPreventsForeignLeakage() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-dir-lang-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cacheURL = tempDir.appendingPathComponent(FeedDirectoryService.cacheFileName)

        let enItems = (1...3).map { makeItem(id: "en-\($0)", title: "English Feed \($0)", language: "en") }
        let zhItems = (1...3).map { makeItem(id: "zh-\($0)", title: "中文源 \($0)", language: "zh-Hans") }
        let enWriter = FeedDirectoryItemDTO(
            id: "writer-en",
            title: "English Writer",
            subtitle: "Essays",
            feedURL: "https://en-writer.example.org/feed",
            siteURL: "https://en-writer.example.org",
            siteDomain: "en-writer.example.org",
            language: "en",
            categories: ["writers"],
            sourceKind: "writer"
        )
        let zhWriter = FeedDirectoryItemDTO(
            id: "writer-zh",
            title: "中文作者",
            subtitle: "技术专栏",
            feedURL: "https://zh-writer.example.cn/feed",
            siteURL: "https://zh-writer.example.cn",
            siteDomain: "zh-writer.example.cn",
            language: "zh-Hans",
            categories: ["writers"],
            sourceKind: "writer"
        )
        let mixedPack = makePack(id: "ai-frontier", items: enItems + zhItems)
        let response = FeedDirectoryResponseDTO(
            contractVersion: 1,
            capabilities: FeedDirectoryCapabilitiesDTO(rsshubEnabled: false),
            availableLanguages: [
                FeedDirectoryLanguageCountDTO(code: "en", count: 3),
                FeedDirectoryLanguageCountDTO(code: "zh-Hans", count: 3)
            ],
            availableCategories: ["popular", "writers"],
            items: enItems + zhItems,
            writers: [enWriter, zhWriter],
            routeBuilders: [],
            starterPacks: [mixedPack],
            generatedAt: "2026-12-20T00:00:00Z"
        )
        let data = try JSONEncoder().encode(response)

        let service = FeedDirectoryService(
            cacheFileURL: cacheURL,
            configLoader: { nil },
            customDataLoader: { req in
                let url = req.url ?? URL(string: "https://getreaderpod.app/v1/feeds/directory")!
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (data, http)
            }
        )
        await service.loadDirectoryIfNeeded(languages: nil)

        // Single-language zh-Hans user must receive ZERO English items, writers, or pack items
        let zhPopular = service.popularItems(languages: ["zh-Hans"], limit: 10)
        XCTAssertEqual(zhPopular.count, 3)
        XCTAssertTrue(zhPopular.allSatisfy { $0.language == "zh-Hans" })

        let zhWriters = service.filteredWriters(languages: ["zh-Hans"])
        XCTAssertEqual(zhWriters.map(\.id), ["writer-zh"])

        let zhPacks = service.visibleStarterPacks(languages: ["zh-Hans"])
        XCTAssertEqual(zhPacks.count, 1)
        XCTAssertTrue(zhPacks[0].items.allSatisfy { $0.language == "zh-Hans" })

        // Single-language ja user with 0 matching items must NOT backfill foreign English/Chinese feeds
        XCTAssertTrue(service.popularItems(languages: ["ja"], limit: 10).isEmpty)
        XCTAssertTrue(service.filteredWriters(languages: ["ja"]).isEmpty)
        XCTAssertTrue(service.visibleStarterPacks(languages: ["ja"]).isEmpty)
    }

    func testAlreadyFollowedCountingMatchesCanonicalAndFallbackURLs() throws {
        let sspai = makeItem(
            id: "sspai-index",
            title: "少数派",
            feedURL: "rsshub://sspai/index",
            fallbackFeedURL: "https://sspai.com/feed",
            language: "zh-Hans",
            transport: "rsshub"
        )
        let openai = makeItem(id: "openai-news", title: "OpenAI News")
        let quanta = makeItem(id: "quanta-magazine", title: "Quanta Magazine")
        let pack = makePack(items: [sspai, openai, quanta])

        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            subscriptions: [
                FeedSubscriptionItem(
                    feedURL: "https://sspai.com/feed",
                    title: "少数派",
                    siteDomain: "sspai.com"
                ),
                FeedSubscriptionItem(
                    feedURL: openai.feedURL,
                    title: openai.title,
                    siteDomain: openai.siteDomain
                ),
            ],
            apiBaseURL: nil
        )

        let coordinator = StarterPackBatchCoordinator(
            pack: pack,
            rsshubEnabled: false,
            isAlreadyFollowed: { store.matchingSubscription(for: $0) != nil }
        )

        XCTAssertEqual(coordinator.totalCount, 3)
        XCTAssertEqual(coordinator.followedCount, 2)
        XCTAssertFalse(coordinator.allFollowed)
        XCTAssertEqual(coordinator.state(for: sspai.id), .alreadyFollowed)
        XCTAssertEqual(coordinator.state(for: openai.id), .alreadyFollowed)
        XCTAssertEqual(coordinator.state(for: quanta.id), .idle(selected: true))
        XCTAssertEqual(coordinator.selectedItemsToFollow.map(\.id), [quanta.id])

        // Toggling already-followed item is a no-op; toggling unfollowed item flips selection
        coordinator.toggleSelection(for: sspai.id)
        XCTAssertEqual(coordinator.state(for: sspai.id), .alreadyFollowed)

        coordinator.toggleSelection(for: quanta.id)
        XCTAssertEqual(coordinator.state(for: quanta.id), .idle(selected: false))
        XCTAssertTrue(coordinator.selectedItemsToFollow.isEmpty)

        coordinator.selectAllUnfollowed()
        XCTAssertEqual(coordinator.selectedItemsToFollow.map(\.id), [quanta.id])
    }

    func testBatchSubscribeEnforcesBoundedConcurrencyAndTransitionsToAllFollowed() async {
        let items = (1...7).map { makeItem(id: "source-\($0)") }
        let pack = makePack(items: items)
        let coordinator = StarterPackBatchCoordinator(
            pack: pack,
            rsshubEnabled: true,
            isAlreadyFollowed: { _ in false }
        )

        struct GateState: Sendable {
            var active: Int = 0
            var peak: Int = 0
            var completed: [String] = []
            var gateReleased: Bool = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            var waveReachedContinuation: CheckedContinuation<Bool, Never>?
        }

        let targetConcurrency = 3
        let gate = OSAllocatedUnfairLock(initialState: GateState())

        func releaseAllWaiters() {
            let pending: [CheckedContinuation<Void, Never>] = gate.withLock { s in
                s.gateReleased = true
                let list = s.waiters
                s.waiters.removeAll()
                return list
            }
            for continuation in pending {
                continuation.resume()
            }
        }

        let batchTask = Task {
            await coordinator.followSelected(maxConcurrency: targetConcurrency) { item in
                let waveObserver: CheckedContinuation<Bool, Never>? = gate.withLock { s in
                    s.active += 1
                    s.peak = max(s.peak, s.active)
                    if s.peak >= targetConcurrency, let observer = s.waveReachedContinuation {
                        s.waveReachedContinuation = nil
                        return observer
                    }
                    return nil
                }
                waveObserver?.resume(returning: true)

                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let shouldResume = gate.withLock { s -> Bool in
                        if s.gateReleased { return true }
                        s.waiters.append(continuation)
                        return false
                    }
                    if shouldResume {
                        continuation.resume()
                    }
                }

                gate.withLock { s in
                    s.active -= 1
                    s.completed.append(item.id)
                }
                return .success(())
            }
        }
        defer { releaseAllWaiters() }

        // Deterministically wait until all 3 concurrent slots are occupied (with safety timeout against serial regressions)
        let reachedFullConcurrency = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    let alreadyReached = gate.withLock { s -> Bool in
                        if s.peak >= targetConcurrency { return true }
                        s.waveReachedContinuation = continuation
                        return false
                    }
                    if alreadyReached {
                        continuation.resume(returning: true)
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                let pending = gate.withLock { s -> CheckedContinuation<Bool, Never>? in
                    let waiter = s.waveReachedContinuation
                    s.waveReachedContinuation = nil
                    return waiter
                }
                pending?.resume(returning: false)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        XCTAssertTrue(reachedFullConcurrency, "Batch subscribe should execute concurrently up to maxConcurrency (\(targetConcurrency))")
        let midFlight = gate.withLock { $0 }
        XCTAssertEqual(midFlight.active, targetConcurrency, "Expected exactly \(targetConcurrency) active tasks while gated")
        XCTAssertLessThanOrEqual(midFlight.peak, targetConcurrency, "Batch subscribe concurrency must never exceed \(targetConcurrency)")

        releaseAllWaiters()
        let result = await batchTask.value

        let metrics = gate.withLock { $0 }
        XCTAssertEqual(metrics.peak, targetConcurrency, "Batch subscribe concurrency should reach and remain bounded at \(targetConcurrency)")
        XCTAssertEqual(metrics.completed.count, 7)

        XCTAssertEqual(result, StarterPackBatchResult(attemptedCount: 7, succeededCount: 7, failedCount: 0))
        XCTAssertTrue(result.isCompleteSuccess)
        XCTAssertFalse(coordinator.isSubscribing)
        XCTAssertTrue(coordinator.allFollowed)
        XCTAssertEqual(coordinator.followedCount, 7)
        for item in items {
            XCTAssertEqual(coordinator.state(for: item.id), .followed)
        }
    }

    func testBatchSubscribePartialFailureReportsErrorsAndAllowsOneTapRetry() async {
        let alpha = makeItem(id: "alpha")
        let beta = makeItem(id: "beta")
        let gamma = makeItem(id: "gamma")
        let pack = makePack(items: [alpha, beta, gamma])

        let coordinator = StarterPackBatchCoordinator(
            pack: pack,
            rsshubEnabled: true,
            isAlreadyFollowed: { _ in false }
        )

        // First run: beta fails with HTTP 503 while alpha and gamma succeed
        let firstRun = await coordinator.followSelected(maxConcurrency: 3) { item in
            if item.id == "beta" {
                return .failure(
                    RSSFeedFetcherError.categorized(
                        category: .http5xx,
                        upstreamStatus: 503,
                        retryAfterSeconds: nil,
                        requestID: "req-pack-test"
                    )
                )
            }
            return .success(())
        }

        XCTAssertEqual(
            firstRun,
            StarterPackBatchResult(
                attemptedCount: 3,
                succeededCount: 2,
                failedCount: 1,
                primaryFailureCategory: .serverUnavailable(statusCode: 503)
            )
        )
        XCTAssertTrue(firstRun.isPartialFailure)
        XCTAssertFalse(coordinator.allFollowed)
        XCTAssertEqual(coordinator.followedCount, 2)
        XCTAssertEqual(coordinator.state(for: alpha.id), .followed)
        XCTAssertEqual(coordinator.state(for: gamma.id), .followed)
        XCTAssertTrue(coordinator.state(for: beta.id).isFailed)
        XCTAssertTrue(coordinator.state(for: beta.id).isSelected)
        let betaError = coordinator.state(for: beta.id).errorMessage ?? ""
        XCTAssertFalse(betaError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Failed row must surface a non-empty error message")
        XCTAssertFalse(betaError.localizedCaseInsensitiveContains("offline"), "HTTP 503 failure must never falsely claim offline")
        XCTAssertTrue(coordinator.hasOnlyFailedSelected)
        XCTAssertEqual(coordinator.selectedItemsToFollow.map(\.id), [beta.id])

        // Second run: retrying only attempts beta and completes the pack cleanly
        let attemptedOnRetry = OSAllocatedUnfairLock<[String]>(initialState: [])
        let retryRun = await coordinator.followSelected(maxConcurrency: 3) { item in
            attemptedOnRetry.withLock { $0.append(item.id) }
            return .success(())
        }

        XCTAssertEqual(attemptedOnRetry.withLock { $0 }, [beta.id])
        XCTAssertEqual(retryRun, StarterPackBatchResult(attemptedCount: 1, succeededCount: 1, failedCount: 0))
        XCTAssertTrue(retryRun.isCompleteSuccess)
        XCTAssertTrue(coordinator.allFollowed)
        XCTAssertEqual(coordinator.followedCount, 3)
        XCTAssertEqual(coordinator.state(for: beta.id), .followed)
    }

    func testFollowDirectorySourceFailsHonestlyWhenOffline() async throws {
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            subscriptions: [],
            apiBaseURL: nil
        )
        store.isOfflineMode = true
        let countBefore = store.subscriptions.count

        let item = makeItem(id: "offline-source")
        let outcome = await store.followDirectorySource(item, rsshubEnabled: false)
        switch outcome {
        case .success:
            XCTFail("followDirectorySource must not silently succeed while offline")
        case .failure(let error):
            guard let rssError = error as? RSSFeedFetcherError else {
                XCTFail("Expected RSSFeedFetcherError, got \(error)")
                return
            }
            XCTAssertEqual(rssError.errorCategory, .offline)
        }
        XCTAssertEqual(store.subscriptions.count, countBefore)
        XCTAssertNil(store.matchingSubscription(for: item))
    }
}

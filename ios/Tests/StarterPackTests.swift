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

    func testBundledOfflineFeedDirectoryDecodesAndHydratesAllStarterPacks() throws {
        let bundledURL = try XCTUnwrap(
            Bundle.main.url(forResource: "feed-directory-v1", withExtension: "json")
                ?? Bundle.main.url(forResource: "feed-directory-v1", withExtension: "json", subdirectory: "Resources"),
            "Bundled feed-directory-v1.json must exist in ReaderPodApp bundle"
        )
        let data = try Data(contentsOf: bundledURL)
        let bundle = try JSONDecoder().decode(FeedDirectoryBundleDTO.self, from: data)

        XCTAssertGreaterThanOrEqual(bundle.starterPacks.count, 6)
        XCTAssertLessThanOrEqual(bundle.starterPacks.count, 8)

        let hydrated = bundle.hydratedStarterPacks()
        XCTAssertEqual(hydrated.count, bundle.starterPacks.count)

        let validAccentTokens: Set<String> = ["indigo", "blue", "teal", "orange", "pink", "purple", "green", "mint"]
        let requiredLocales = ["en", "zh-Hans", "zh-Hant", "fr", "ja", "es", "ko"]

        for pack in hydrated {
            XCTAssertEqual(pack.items.count, pack.itemIDs.count, "Zero dangling item_ids allowed in \(pack.id)")
            XCTAssertEqual(pack.items.map(\.id), pack.itemIDs, "Hydrated order must match item_ids in \(pack.id)")
            XCTAssertFalse(pack.icon.contains("sparkles"), "sparkles icon forbidden in \(pack.id)")
            XCTAssertTrue(validAccentTokens.contains(pack.accentToken), "Unknown accent_token in \(pack.id)")
            XCTAssertEqual(
                pack.availableItems(rsshubEnabled: false).count,
                pack.items.count,
                "Every starter pack item must be subscribable even offline/without RSSHub (\(pack.id))"
            )
            for locale in requiredLocales {
                XCTAssertFalse(pack.localizedTitle(for: locale).isEmpty)
                XCTAssertFalse(pack.localizedSubtitle(for: locale).isEmpty)
            }
        }

        // Offline fallback resolution hydrates packs even when an older Edge cache has starter_packs == []
        let resolvedFallback = FeedDirectoryService.resolveStarterPacks(
            from: [],
            fallbackPacks: bundle.starterPacks,
            items: bundle.items
        )
        XCTAssertEqual(resolvedFallback.count, hydrated.count)
        XCTAssertEqual(resolvedFallback.first?.items.count, hydrated.first?.items.count)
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

        let concurrencyTracker = OSAllocatedUnfairLock<(active: Int, peak: Int, completed: [String])>(
            initialState: (active: 0, peak: 0, completed: [])
        )

        let result = await coordinator.followSelected(maxConcurrency: 3) { item in
            concurrencyTracker.withLock { state in
                state.active += 1
                state.peak = max(state.peak, state.active)
            }
            try? await Task.sleep(for: .milliseconds(25))
            concurrencyTracker.withLock { state in
                state.active -= 1
                state.completed.append(item.id)
            }
            return .success(())
        }

        let metrics = concurrencyTracker.withLock { $0 }
        XCTAssertLessThanOrEqual(metrics.peak, 3, "Batch subscribe concurrency must stay bounded to <= 3")
        XCTAssertGreaterThanOrEqual(metrics.peak, 2, "Batch subscribe should execute concurrently up to bound")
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

        XCTAssertEqual(firstRun, StarterPackBatchResult(attemptedCount: 3, succeededCount: 2, failedCount: 1))
        XCTAssertTrue(firstRun.isPartialFailure)
        XCTAssertFalse(coordinator.allFollowed)
        XCTAssertEqual(coordinator.followedCount, 2)
        XCTAssertEqual(coordinator.state(for: alpha.id), .followed)
        XCTAssertEqual(coordinator.state(for: gamma.id), .followed)
        XCTAssertTrue(coordinator.state(for: beta.id).isFailed)
        XCTAssertTrue(coordinator.state(for: beta.id).isSelected)
        XCTAssertNotNil(coordinator.state(for: beta.id).errorMessage)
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

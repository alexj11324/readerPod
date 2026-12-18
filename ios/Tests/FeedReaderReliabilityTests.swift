import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class FeedReaderReliabilityTests: XCTestCase {
    func testRefreshUsesCurrentOwnerDecisionWithoutASecondOpen() async throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        let context = LibraryItemViewModel.BodyContext(
            lease: .init(subject: "owner", session: "current", generation: 1), preferMarkdown: true
        )
        let articleID = UUID().uuidString
        func listed(_ decision: String) -> LibraryItemDTO {
            LibraryItemDTO(
                id: "saved", articleID: articleID, state: .queue,
                article: ArticleSummaryDTO(
                    id: articleID, sourceType: .web, canonicalURL: "https://example.org/item",
                    sourceDomain: "example.org", title: "Title",
                    accessState: decision == "held" ? .paywallPreview : .publicFull,
                    fallbackReason: decision == "held" ? "owner_paywall_policy" : nil,
                    ownerPaywallDecision: decision
                )
            )
        }
        var reads = 0
        func refresh(_ decision: String) async throws -> LibraryItemViewModel {
            let row = try await store.hydrateLibraryRow(listed(decision), context: context) {
                reads += 1
                return ArticleContentPayload(
                    articleID: articleID, contentVersion: 1, ownerPaywallDecision: decision, detectedLanguage: "en",
                    blocks: [ContentBlock(locatorID: "p", position: 0, blockType: "paragraph", plainText: "Public body")]
                )
            }
            store.items = [row]
            return row
        }
        let held = try await refresh("held")
        XCTAssertTrue(held.hasOwnerPaywallBadge)
        let unknown = try await refresh("unknown")
        XCTAssertTrue(unknown.suppressesReaderBody)
        XCTAssertTrue(!unknown.hasOwnerPaywallBadge)
        XCTAssertEqual(reads, 0)
        let allowed = try await refresh("not_listed")
        XCTAssertTrue(allowed.hasVerifiedSavedWebBody)
        XCTAssertEqual(allowed.blocks.first?.plainText, "Public body")
        _ = try await refresh("not_listed")
        XCTAssertEqual(reads, 1)
        let heldAgain = try await refresh("held")
        XCTAssertTrue(heldAgain.hasOwnerPaywallBadge)
        XCTAssertTrue(heldAgain.blocks.isEmpty)
        XCTAssertNil(heldAgain.bodyContext)
        XCTAssertEqual(reads, 1)
    }

    func testLibraryRefreshReusesOnlyTheCurrentSignedBody() async throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        let first = LibraryItemViewModel.BodyContext(
            lease: .init(subject: "alice", session: "session-a", generation: 1), preferMarkdown: true
        )
        let second = LibraryItemViewModel.BodyContext(
            lease: .init(subject: "bob", session: "session-b", generation: 2), preferMarkdown: true
        )
        let articleID = UUID().uuidString
        func listed(_ version: Int, id: String = "item", access: AccessState = .publicFull, title: String = "Title") -> LibraryItemDTO {
            LibraryItemDTO(
                id: id, articleID: articleID, state: .queue,
                article: ArticleSummaryDTO(
                    id: articleID, sourceType: .web, canonicalURL: "https://example.org/article",
                    sourceDomain: "example.org", title: title, accessState: access, contentVersion: version
                )
            )
        }
        var reads = 0
        func refresh(_ dto: LibraryItemDTO, as context: LibraryItemViewModel.BodyContext) async throws -> LibraryItemViewModel {
            try await store.hydrateLibraryRow(dto, context: context) {
                reads += 1
                return ArticleContentPayload(
                    articleID: articleID, contentVersion: dto.article.contentVersion, detectedLanguage: "en",
                    blocks: [ContentBlock(locatorID: "p", position: 0, blockType: "paragraph", plainText: "Body \(reads)")]
                )
            }
        }
        let original = try await refresh(listed(4), as: first)
        store.items = [original]
        let refreshed = try await refresh(listed(4, title: "Edited title"), as: first)
        XCTAssertEqual(refreshed.blocks, original.blocks)
        XCTAssertEqual(refreshed.title, "Edited title")
        XCTAssertEqual(reads, 1, "The second sync must not request the same body")
        let other = try await refresh(listed(4), as: second)
        XCTAssertEqual(other.blocks.first?.plainText, "Body 2", "A different account cannot inherit a same-size projection")
        _ = try await refresh(listed(5), as: first)
        _ = try await refresh(listed(4, id: "other"), as: first)
        let restricted = try await refresh(listed(4, access: .paywallPreview), as: first)
        XCTAssertNil(restricted.bodyContext)
        XCTAssertEqual(reads, 5)
        store.items[0].blocks = []
        _ = try await refresh(listed(4), as: first)
        XCTAssertEqual(reads, 6)
        let stale = try await store.hydrateLibraryRow(listed(5), context: first) {
            ArticleContentPayload(articleID: articleID, contentVersion: 4, detectedLanguage: "en", blocks: original.blocks)
        }
        XCTAssertTrue(stale.blocks.isEmpty)
        XCTAssertNil(stale.bodyContext)
        // A restart drops the transient session lease, not this signed item's saved edition.
        store.persist(original, includeContent: true)
        store.reloadFromDatabase()
        XCTAssertNil(store.item(for: original.id)?.bodyContext)
        let deferred = try await store.hydrateLibraryRow(listed(4), context: first) { nil }
        XCTAssertEqual(deferred.blocks, original.blocks)
        XCTAssertEqual(deferred.bodyContext?.isCacheFallback, true)
        let deferredNewer = try await store.hydrateLibraryRow(listed(5), context: first) { nil }
        XCTAssertTrue(deferredNewer.blocks.isEmpty)
        let unavailable = ReaderPodAPIError.unexpectedStatusCode(statusCode: 503, body: "")
        let offline = try await store.hydrateLibraryRow(listed(4, title: "Latest"), context: first) { throw unavailable }
        XCTAssertEqual(offline.blocks, original.blocks)
        XCTAssertEqual(offline.title, "Latest")
        XCTAssertEqual(offline.bodyContext?.lease, first.lease)
        XCTAssertEqual(offline.bodyContext?.isCacheFallback, true, "An outage is not a fresh content receipt")
        store.items = [offline]
        let timeout = try await store.hydrateLibraryRow(listed(4), context: first) { throw URLError(.timedOut) }
        XCTAssertEqual(timeout.blocks, original.blocks)
        let interrupted = try await store.hydrateLibraryRow(listed(4), context: first) {
            store.reconcileLibraryReads(for: first.lease, with: nil)
            throw unavailable
        }
        XCTAssertTrue(interrupted.blocks.isEmpty)
        XCTAssertNil(interrupted.bodyContext)
        for page: LibraryItemListResponseDTO? in [.init(items: []), nil] {
            store.items = [timeout]
            store.reconcileLibraryReads(for: first.lease, with: page)
            XCTAssertEqual(store.items[0].bodyCompleteness, .empty)
            store.reloadFromDatabase()
            XCTAssertEqual(store.item(for: original.id)?.blocks, [])
        }
        store.items = [offline]
        for mismatch in [listed(5), listed(4, id: "other"), listed(4, access: .paywallPreview)] {
            let missing = try await store.hydrateLibraryRow(mismatch, context: first) { throw unavailable }
            XCTAssertTrue(missing.blocks.isEmpty)
        }
        let denied = try await store.hydrateLibraryRow(listed(4), context: first) {
            throw ReaderPodAPIError.unexpectedStatusCode(statusCode: 403, body: "")
        }
        XCTAssertTrue(denied.blocks.isEmpty)
        store.persist(denied, includeContent: false)
        store.reloadFromDatabase()
        XCTAssertEqual(store.item(for: original.id)?.blocks, [])
        store.items = [original]
        let differentOwner = try await store.hydrateLibraryRow(listed(4), context: second) { throw unavailable }
        XCTAssertTrue(differentOwner.blocks.isEmpty)
        store.items = [original, other]
        store.reconcileLibraryReads(for: first.lease, with: .init(items: [], nextCursor: "more"))
        XCTAssertEqual(store.items[0].bodyContext, first)
        XCTAssertEqual(store.items[0].bodyCompleteness, .full)
        store.reconcileLibraryReads(for: first.lease, with: .init(items: []))
        XCTAssertNil(store.items[0].bodyContext)
        XCTAssertEqual(store.items[0].bodyCompleteness, .empty)
        XCTAssertEqual(store.items[0].blocks, original.blocks, "Do not delete local content")
        XCTAssertEqual(store.items[1].bodyContext, second)
        store.reconcileLibraryReads(for: second.lease, with: nil)
        XCTAssertNil(store.items[1].bodyContext)
        XCTAssertEqual(store.items[1].bodyCompleteness, .empty)
        store.reloadFromDatabase()
        XCTAssertEqual(store.item(for: original.id)?.bodyCompleteness, .empty)
        XCTAssertEqual(store.item(for: original.id)?.blocks, [])
    }

    func testTruncatedSspaiRSSNeverMarkedFullOrReady() throws {
        let sspaiSnippet = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>少数派</title>
            <link>https://sspai.com</link>
            <item>
              <title>大公司怎么用 Mac？聊聊我们在 Apple at Work 看到的新玩法</title>
              <link>https://sspai.com/post/120244</link>
              <author>waychane</author>
              <description><![CDATA[在近期举行的一场 Apple at Work 活动上，咖啡品牌三顿半向我们讲起了一件看似简单的事 ...<a href="https://sspai.com/post/120244">查看全文</a>]]></description>
            </item>
          </channel>
        </rss>
        """
        let fetcher = RSSFeedFetcher()
        let baseURL = try XCTUnwrap(URL(string: "https://sspai.com/feed"))
        let parsed = try fetcher.parse(data: Data(sspaiSnippet.utf8), baseURL: baseURL, maxEntries: 10)
        XCTAssertEqual(parsed.entries.count, 1)

        let entry = try XCTUnwrap(parsed.entries.first)
        XCTAssertEqual(entry.bodyCompleteness, .summaryOnly)
        XCTAssertTrue(entry.contentBlocks(idPrefix: "rss-test").isEmpty)

        // Ingesting into ReaderPodAppStore must queue summary-only entries and clear any prior feed error
        let store = ReaderPodAppStore.previewStore()
        XCTAssertTrue(store.subscribeFeed(urlString: "https://sspai.com/feed", title: "少数派"))
        let sub = try XCTUnwrap(store.subscriptions.first(where: { $0.feedURL == "https://sspai.com/feed" }))

        let inserted = store.ingestAlreadyParsedFeed(parsed, subscriptionID: sub.id, resolvedFeedURL: "https://sspai.com/feed")
        XCTAssertEqual(inserted, 1)

        let updatedSub = try XCTUnwrap(store.subscriptions.first(where: { $0.id == sub.id }))
        XCTAssertNil(updatedSub.lastErrorCode)
        XCTAssertEqual(updatedSub.consecutiveFailures, 0)

        let savedItem = try XCTUnwrap(store.items.first(where: { $0.canonicalURL == "https://sspai.com/post/120244" }))
        XCTAssertEqual(savedItem.bodyCompleteness, .summaryOnly)
        XCTAssertEqual(savedItem.importStatus, "queued")
        XCTAssertTrue(savedItem.blocks.isEmpty)

        // Summary-only article MUST NOT reach 100% completion ratio until verified full
        store.updateReadingProgress(itemID: savedItem.id, locatorID: "blk_0", ratio: 1.0)
        let afterProgress = try XCTUnwrap(store.item(for: savedItem.id))
        XCTAssertLessThan(afterProgress.progressRatio, 0.95)
    }

    func testHonestFeedErrorMessagesNeverSayOfflineOnHTTPFailures() {
        let http403 = RSSFeedFetcherError.categorized(category: .http403, upstreamStatus: 403, retryAfterSeconds: nil, requestID: "req_12345678")
        let msg403 = ReaderPodAppStore.friendlyFeedErrorMessage(for: http403)
        XCTAssertFalse(msg403.lowercased().contains("offline"))
        XCTAssertTrue(msg403.contains("403"))

        let http429 = RSSFeedFetcherError.categorized(category: .http429, upstreamStatus: 429, retryAfterSeconds: 30, requestID: "req_12345679")
        let msg429 = ReaderPodAppStore.friendlyFeedErrorMessage(for: http429)
        XCTAssertFalse(msg429.lowercased().contains("offline"))
        XCTAssertTrue(msg429.lowercased().contains("rate"))

        let offline = RSSFeedFetcherError.categorized(category: .offline, upstreamStatus: nil, retryAfterSeconds: nil, requestID: nil)
        XCTAssertTrue(ReaderPodAppStore.friendlyFeedErrorMessage(for: offline).lowercased().contains("offline"))
    }

    func testRemoteImageCacheMemoryOnlyLookupNeverHitsDiskSynchronously() throws {
        let probeURL = try XCTUnwrap(URL(string: "https://cdnfile.sspai.com/2026/12/09/nonexistent-\(UUID().uuidString).jpg"))
        XCTAssertNil(RemoteImageCache.shared.cachedImage(for: probeURL))
        XCTAssertNil(RemoteImageCache.shared.memoryImage(for: probeURL))
    }
}

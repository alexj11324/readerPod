import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class FeedReaderReliabilityTests: XCTestCase {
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
        XCTAssertEqual(entry.estimatedReadingMinutes, 0)
        XCTAssertEqual(savedItem.estimatedMinutes, 0)
        XCTAssertFalse(savedItem.shouldDisplayReadingTime)
        XCTAssertEqual(savedItem.toLocalRecord.estimatedMinutes, 0)
        XCTAssertEqual(savedItem.importStatus, "queued")
        XCTAssertTrue(savedItem.blocks.isEmpty)

        // Summary-only article MUST NOT reach 100% completion ratio until verified full
        store.updateReadingProgress(itemID: savedItem.id, locatorID: "blk_0", ratio: 1.0)
        let afterProgress = try XCTUnwrap(store.item(for: savedItem.id))
        XCTAssertLessThan(afterProgress.progressRatio, 0.95)
    }

    func testDiscoverTimeIsUnknownUnlessMeasuredOrReported() throws {
        let decoder = JSONDecoder()
        func minutes(_ json: String) throws -> Int {
            let decoded = try decoder.decode(LiveDiscoverCard.self, from: Data(json.utf8))
            let fromCache = try decoder.decode(LiveDiscoverCard.self, from: JSONEncoder().encode(decoded))
            return fromCache.toDiscoverCardItem(index: 0).readingTimeMinutes
        }
        XCTAssertEqual(try minutes(#"{"title":"No timing"}"#), 0)
        XCTAssertEqual(try minutes(#"{"title":"Short","reading_time_minutes":1}"#), 1)
        XCTAssertEqual(try minutes(#"{"title":"Media","duration_seconds":121}"#), 3)

        let cards = try decoder.decode([LiveDiscoverCard].self, from: Data(
            #"[{"id":"unknown"},{"id":"known","reading_time_minutes":5},{"id":"long","reading_time_minutes":12}]"#.utf8
        ))
        let response = LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "five_min_reads", title: "5-Min Reads", cards: cards),
            LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: cards)
        ])
        let sections = LiveDiscoverService.mapSections(from: response).liveSections
        XCTAssertEqual(sections.first?.items.map(\.id), ["known"])
        XCTAssertEqual(sections.last?.items.map(\.id), ["unknown", "known", "long"])

        let words = Array(repeating: "word", count: 441).joined(separator: " ")
        func authorCard(_ completeness: BodyCompleteness) -> DiscoverCardItem {
            let entry = RSSFeedEntry(
                title: "Essay", link: "https://publisher.example/story", summary: words,
                paragraphs: [words], author: nil, publishedAt: nil, bodyCompleteness: completeness
            )
            return AuthorDirectory.makeDiscoverCard(from: entry, index: 1, fallbackAuthor: "Author", fallbackDomain: "publisher.example")
        }
        let teaser = authorCard(.summaryOnly)
        XCTAssertEqual(teaser.readingTimeMinutes, 0)
        XCTAssertEqual(AuthorDirectory.essayMetadataLine(for: teaser, sourceLabel: "Source"), "Source")
        let full = authorCard(.full)
        XCTAssertEqual(full.readingTimeMinutes, 3)
        XCTAssertEqual(AuthorDirectory.essayMetadataLine(for: full, sourceLabel: "Source"), "Source · 3 min")
    }

    func testWebSyncRetryKeepsInstalledEditionAndDoesNotBorrowAnotherArticle() {
        let first = LocalLibraryRecord(
            id: "same-item", articleID: "article", canonicalURL: "https://publisher.example/story", title: "Old",
            note: "Keep this", contentVersion: 1, bodyCompleteness: BodyCompleteness.full.rawValue
        )
        let fresh = LocalLibraryRecord(
            id: "same-item", articleID: "article", canonicalURL: first.canonicalURL, title: "New",
            note: "Keep this", contentVersion: 2
        )
        let cached = ContentBlock(locatorID: "p", position: 0, blockType: "paragraph", plainText: "Installed body.")
        let old = LibraryItemViewModel(from: first, blocks: [cached], transcriptSegments: [])
        var update = LibraryItemViewModel(from: fresh, blocks: [], transcriptSegments: [])
        update.keepPreviousWebBody(old)
        XCTAssertEqual(update.contentVersion, 1)
        XCTAssertEqual(update.blocks, [cached])
        XCTAssertEqual(update.note, "Keep this")
        XCTAssertEqual(update.title, "New")

        var other = fresh
        other.articleID = "other-article"
        var otherUpdate = LibraryItemViewModel(from: other, blocks: [], transcriptSegments: [])
        otherUpdate.keepPreviousWebBody(old)
        XCTAssertTrue(otherUpdate.blocks.isEmpty)
        XCTAssertEqual(otherUpdate.contentVersion, 2)

        var restricted = fresh
        restricted.accessState = AccessState.paywallPreview.rawValue
        var restrictedUpdate = LibraryItemViewModel(from: restricted, blocks: [], transcriptSegments: [])
        restrictedUpdate.keepPreviousWebBody(old)
        XCTAssertTrue(restrictedUpdate.blocks.isEmpty)
        XCTAssertEqual(restrictedUpdate.accessState, .paywallPreview)

        var differentItem = fresh
        differentItem.id = "other-library-item"
        var replaced = LibraryItemViewModel(from: differentItem, blocks: [], transcriptSegments: [])
        replaced.keepPreviousWebBody(old)
        XCTAssertTrue(replaced.blocks.isEmpty)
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

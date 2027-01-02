import Foundation
import os
import ReaderPodCore
@testable import ReaderPod
import XCTest

private struct PodcastLookupTransport: HTTPTransport {
    let responses: [Int: Data]

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let id = try XCTUnwrap(query?.first { $0.name == "id" }?.value.flatMap(Int.init))
        let body = try XCTUnwrap(responses[id], "Unexpected podcast lookup for \(id)")
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        return (body, response)
    }
}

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

        func authorCard(wordCount: Int, completeness: BodyCompleteness) -> DiscoverCardItem {
            let words = Array(repeating: "word", count: wordCount).joined(separator: " ")
            let entry = RSSFeedEntry(
                title: "Essay", link: "https://publisher.example/story", summary: words,
                paragraphs: [words], author: nil, publishedAt: nil, bodyCompleteness: completeness
            )
            return AuthorDirectory.makeDiscoverCard(from: entry, index: 1, fallbackAuthor: "Author", fallbackDomain: "publisher.example")
        }
        let teaser = authorCard(wordCount: 500, completeness: .summaryOnly)
        XCTAssertEqual(teaser.readingTimeMinutes, 0)
        XCTAssertEqual(AuthorDirectory.essayMetadataLine(for: teaser, sourceLabel: "Source"), "Source")

        let shortFull = authorCard(wordCount: 150, completeness: .full)
        let longFull = authorCard(wordCount: 1_500, completeness: .full)
        XCTAssertGreaterThan(shortFull.readingTimeMinutes, 0, "Verified full essay must report a positive reading time")
        XCTAssertGreaterThan(
            longFull.readingTimeMinutes,
            shortFull.readingTimeMinutes,
            "Estimated reading time must increase monotonically with article length"
        )
        let metadataLine = AuthorDirectory.essayMetadataLine(for: longFull, sourceLabel: "Source")
        XCTAssertTrue(metadataLine.hasPrefix("Source · "), "Expected source separator in metadata line: \(metadataLine)")
        XCTAssertTrue(metadataLine.contains("\(longFull.readingTimeMinutes)"), "Expected reading time count in metadata line: \(metadataLine)")
    }

    func testQuickReadsMatchTheServiceAfterCacheReloadInEitherOrder() throws {
        struct Examples: Decodable {
            let cards: [LiveDiscoverCard]
            let quick: [String]
        }
        let url = try XCTUnwrap(Bundle(for: FeedReaderReliabilityTests.self)
            .url(forResource: "DiscoverReadingTime", withExtension: "json"))
        let decoder = JSONDecoder()
        let examples = try decoder.decode(Examples.self, from: Data(contentsOf: url))
        for cards in [examples.cards, Array(examples.cards.reversed())] {
            let data = try JSONEncoder().encode(cards)
            let cached = try decoder.decode([LiveDiscoverCard].self, from: data)
            let response = LiveDiscoverFeedResponse(sections: [
                LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: cached),
                LiveDiscoverSection(sectionKey: "five_min_reads", title: "5-Min Reads", cards: cached)
            ])
            let sections = LiveDiscoverService.mapSections(from: response).liveSections
            let general = try XCTUnwrap(sections.first { $0.slug == "for_you" })
            let quick = try XCTUnwrap(sections.first { $0.slug == "five_min_reads" })
            let allIDs = cards.map(\.id)
            XCTAssertEqual(general.items.map(\.id), allIDs)
            XCTAssertEqual(quick.items.map(\.id), allIDs.filter(examples.quick.contains))
        }
    }

    private func applePodcast(
        episodeID: Int?, listing: [[String: Any]], direct: [[String: Any]]? = nil
    ) async throws -> ExtractedWebArticle {
        // Lookup fixtures omit feedUrl so the separate RSS transcript fetch cannot run.
        let showID = 123_456_789
        var results = [showID: listing]
        if let episodeID, let direct { results[episodeID] = direct }
        let responses = try results.mapValues { try JSONSerialization.data(withJSONObject: ["results": $0]) }
        let client = ResilientHTTPClient(transport: PodcastLookupTransport(responses: responses))
        let query = episodeID.map { "?source=share&i=\($0)" } ?? ""
        let url = try XCTUnwrap(URL(string: "https://podcasts.apple.com/us/podcast/night-sky/id\(showID)\(query)"))
        let article = await LiveWebArticleExtractor.extractApplePodcast(url: url, lookupClient: client)
        return try XCTUnwrap(article)
    }

    func testApplePodcastLookupKeepsRequestedEpisodeAcrossListingOrdersAndDirectLookup() async throws {
        let show: [String: Any] = [
            "wrapperType": "track", "kind": "podcast", "collectionName": "The Observatory",
            "artistName": "Jo Lee", "artworkUrl600": "https://art.invalid/show.jpg"
        ]
        let other: [String: Any] = [
            "wrapperType": "podcastEpisode", "trackId": 10_000_060_002, "trackName": "Another episode",
            "episodeUrl": "https://audio.invalid/other.mp3", "trackTimeMillis": 900_000
        ]
        for (milliseconds, minutes) in [(1, 1), (60_000, 1), (60_001, 2), (3_600_001, 61)] {
            let id = 10_000_000_000 + milliseconds
            let episode: [String: Any] = [
                "wrapperType": "podcastEpisode", "trackId": id, "trackName": "Moon 月亮 \(id)",
                "description": "  Opening \(id)  \n\n  Closing  ", "trackTimeMillis": milliseconds,
                "episodeUrl": "https://audio.invalid/\(id).m4a", "artworkUrl600": "https://art.invalid/\(id).jpg"
            ]
            let cases: [(listing: [[String: Any]], direct: [[String: Any]]?)] = [
                ([show, other, episode], nil), ([episode, show, other], nil), ([other, episode, show], nil),
                ([show, other], [episode])
            ]
            for (offset, input) in cases.enumerated() {
                let article = try await applePodcast(episodeID: id, listing: input.listing, direct: input.direct)
                let context = "episode \(id), case \(offset)"
                XCTAssertTrue(article.isPodcast, context)
                XCTAssertEqual(article.title, "Moon 月亮 \(id)", context)
                XCTAssertEqual(article.authors, ["Jo Lee"], context)
                XCTAssertEqual(article.summary, "Opening \(id)", context)
                XCTAssertEqual(article.blocks.map(\.plainText), ["Opening \(id)", "Closing"], context)
                XCTAssertEqual(article.estimatedReadingMinutes, minutes, context)
                XCTAssertEqual(article.audioStreamURL?.absoluteString, "https://audio.invalid/\(id).m4a", context)
                XCTAssertEqual(article.heroImageURL?.absoluteString, "https://art.invalid/\(id).jpg", context)
            }
        }
    }

    func testApplePodcastLookupNeverBorrowsMissingMediaFromAnotherEpisode() async throws {
        let show: [String: Any] = [
            "kind": "podcast", "collectionName": "The Observatory", "artworkUrl600": "https://art.invalid/show.jpg"
        ]
        let other: [String: Any] = [
            "wrapperType": "podcastEpisode", "trackId": 71, "trackName": "Wrong episode",
            "trackTimeMillis": 300_000, "episodeUrl": "https://audio.invalid/other.mp3",
            "artworkUrl600": "https://art.invalid/other.jpg", "description": "Wrong notes"
        ]
        let partial: [String: Any] = ["wrapperType": "podcastEpisode", "trackId": 72, "trackTimeMillis": 0]
        for listing in [[show, other], [other, show], [show, other, partial], [show], []] {
            let article = try await applePodcast(episodeID: 72, listing: listing, direct: [])
            XCTAssertEqual(article.title, listing.isEmpty ? "Night Sky" : "The Observatory")
            XCTAssertEqual(article.heroImageURL?.absoluteString, listing.isEmpty ? nil : "https://art.invalid/show.jpg")
            XCTAssertNil(article.audioStreamURL)
            XCTAssertEqual(article.estimatedReadingMinutes, 0)
            XCTAssertFalse(article.summary.contains("Wrong notes"))
            XCTAssertFalse(article.blocks.contains { $0.plainText.contains("Wrong notes") })
        }
    }

    func testApplePodcastShowLinkKeepsFirstEpisodeAndFallsBackToShowArtwork() async throws {
        let show: [String: Any] = ["wrapperType": "track", "artworkUrl600": "https://art.invalid/show.jpg"]
        let first: [String: Any] = [
            "wrapperType": "podcastEpisode", "trackId": 73, "trackName": "Mars", "shortDescription": "火星"
        ]
        let second: [String: Any] = [
            "wrapperType": "podcastEpisode", "trackId": 74, "trackName": "Venus", "shortDescription": "金星"
        ]
        for (listing, title, notes) in [([show, first, second], "Mars", "火星"), ([second, first, show], "Venus", "金星")] {
            let article = try await applePodcast(episodeID: nil, listing: listing)
            XCTAssertEqual(article.title, title)
            XCTAssertEqual(article.blocks.map(\.plainText), [notes])
            XCTAssertEqual(article.heroImageURL?.absoluteString, "https://art.invalid/show.jpg")
            XCTAssertNil(article.audioStreamURL)
            XCTAssertEqual(article.estimatedReadingMinutes, 0)
        }
    }

    func testFeedImportKeepsSourceDateSeparateFromSavedTime() throws {
        let subscription = FeedSubscriptionItem(
            feedURL: "https://writer.example/feed", title: "Fixture", siteDomain: "writer.example"
        )
        let dated = Date(timeIntervalSince1970: 1_577_836_800)
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), subscriptions: [subscription], apiBaseURL: nil
        )
        let entries = [("undated", nil as Date?), ("dated", dated)].map { slug, date in
            RSSFeedEntry(
                title: slug, link: "https://writer.example/\(slug)", summary: "Text",
                paragraphs: [], author: nil, publishedAt: date
            )
        }
        let receivedAt = Date()
        XCTAssertEqual(
            store.ingestAlreadyParsedFeed(
                ParsedRSSFeed(feedTitle: nil, siteURL: nil, entries: entries),
                subscriptionID: subscription.id
            ),
            2
        )

        let undated = try XCTUnwrap(store.items.first { $0.title == "undated" })
        let datedItem = try XCTUnwrap(store.items.first { $0.title == "dated" })
        XCTAssertNil(undated.publishedAt)
        XCTAssertGreaterThanOrEqual(undated.savedAt, receivedAt)
        XCTAssertEqual(datedItem.publishedAt, dated)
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
        let http429 = RSSFeedFetcherError.categorized(category: .http429, upstreamStatus: 429, retryAfterSeconds: 30, requestID: "req_12345679")
        let offline = RSSFeedFetcherError.categorized(category: .offline, upstreamStatus: nil, retryAfterSeconds: nil, requestID: nil)

        XCTAssertEqual(http403.errorCategory, .http403)
        XCTAssertEqual(http429.errorCategory, .http429)
        XCTAssertEqual(offline.errorCategory, .offline)

        let msg403 = ReaderPodAppStore.friendlyFeedErrorMessage(for: http403)
        let msg429 = ReaderPodAppStore.friendlyFeedErrorMessage(for: http429)
        let msgOffline = ReaderPodAppStore.friendlyFeedErrorMessage(for: offline)

        XCTAssertFalse(msg403.isEmpty)
        XCTAssertFalse(msg429.isEmpty)
        XCTAssertFalse(msgOffline.isEmpty)
        XCTAssertNotEqual(msg403, msgOffline, "HTTP 403 copy must be distinct from offline copy")
        XCTAssertNotEqual(msg429, msgOffline, "HTTP 429 copy must be distinct from offline copy")
        XCTAssertNotEqual(msg403, msg429, "HTTP 403 and HTTP 429 must surface distinct guidance")
        XCTAssertFalse(msg403.localizedCaseInsensitiveContains("offline"))
        XCTAssertFalse(msg429.localizedCaseInsensitiveContains("offline"))
        XCTAssertTrue(msg403.contains("403"), "HTTP 403 message should preserve numeric status code: \(msg403)")
    }

    func testRemoteImageCacheMemoryOnlyLookupNeverHitsDiskSynchronously() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-img-mem-only-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = RemoteImageCache(diskDirectory: tempDir)

        let probeURL = try XCTUnwrap(URL(string: "https://cdnfile.sspai.com/2026/12/09/nonexistent-\(UUID().uuidString).jpg"))
        XCTAssertNil(cache.cachedImage(for: probeURL))
        XCTAssertNil(cache.memoryImage(for: probeURL))

        // Persist a real PNG image to disk, evict Tier-1 memory, and prove synchronous memory-only lookup
        // returns nil EVEN WHEN the image exists on disk (while async disk read recovers it).
        let pngData = try XCTUnwrap(
            Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAAEElEQVR4nGOQ8iqCIwbiOABWgw1hoPvIxAAAAABJRU5ErkJggg==")
        )
        let domain = "mem-only-probe.example.org"
        let stored = await cache.storePublisherIcon(pngData, for: domain)
        XCTAssertNotNil(stored?.cgImage)
        XCTAssertNotNil(cache.cachedPublisherIcon(for: domain))

        cache.clearMemoryCache()
        XCTAssertNil(cache.cachedPublisherIcon(for: domain), "Synchronous memory lookup must NOT read from disk after memory eviction")

        let recoveredFromDisk = await cache.readPublisherIcon(for: domain)
        XCTAssertNotNil(recoveredFromDisk?.cgImage, "Image must remain persisted on disk for asynchronous recovery")
        XCTAssertNotNil(cache.cachedPublisherIcon(for: domain), "Async disk read should re-warm memory cache")
    }

    func testRssHubFullHtmlDescriptionPromotesToFullBodyAndPersistsCoverArtwork() throws {
        // Golden RSSHub /sspai/index pattern: full article HTML inside <description> (no <content:encoded>)
        // with cover image + inline cdnfile.sspai.com image and NO truncation suffix.
        let rssHubSspaiXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>少数派</title>
            <link>https://sspai.com</link>
            <item>
              <title>少数派完整正文测试：从 RSSHub 提取完整排版与内联配图</title>
              <link>https://sspai.com/post/121048</link>
              <author>少数派编辑部</author>
              <description><![CDATA[
                <img src="https://cdnfile.sspai.com/2026/12/18/cover-hero.jpeg?imageView2/2/w/1120/format/webp" alt="头图" />
                <p>这是一篇通过 RSSHub 路由返回的完整长文正文，不包含任何截断省略号或查看全文提示，涵盖了从内容解析、图片防盗链 Referer 策略到多语言订阅体验的完整工程实践。我们希望每一张正文配图与文章头图在 Feeds 列表和阅读器内部都能一次加载成功。</p>
                <h2>完整正文与图片保留</h2>
                <p>在第二段中我们进一步验证了当 RSS 2.0 源没有提供 content:encoded 标签，但 description 包含完整富文本 HTML 时，本地解析器也会自动将其提升为完整正文并保留全部内联图片块。</p>
                <figure><img data-original="https://cdnfile.sspai.com/2026/12/18/inline-figure.png" alt="配图" /></figure>
              ]]></description>
            </item>
          </channel>
        </rss>
        """
        let fetcher = RSSFeedFetcher()
        let baseURL = try XCTUnwrap(URL(string: "https://sspai.com/"))
        let parsed = try fetcher.parse(data: Data(rssHubSspaiXML.utf8), baseURL: baseURL, maxEntries: 10)
        XCTAssertEqual(parsed.entries.count, 1)

        let entry = try XCTUnwrap(parsed.entries.first)
        XCTAssertEqual(entry.bodyCompleteness, .full)
        XCTAssertEqual(
            entry.coverImageURL,
            "https://cdnfile.sspai.com/2026/12/18/cover-hero.jpeg?imageView2/2/w/1120/format/webp"
        )
        let imageBlocks = entry.blocks.filter { $0.blockType == "image" }
        XCTAssertEqual(imageBlocks.count, 2)
        XCTAssertEqual(imageBlocks.last?.mediaRef, "https://cdnfile.sspai.com/2026/12/18/inline-figure.png")

        // Ingesting into ReaderPodAppStore via rsshub:// subscription must succeed and persist cover artwork
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), subscriptions: [], apiBaseURL: nil)
        XCTAssertTrue(store.subscribeFeed(urlString: "rsshub://sspai/index", title: "少数派", siteDomainOverride: "sspai.com"))
        let sub = try XCTUnwrap(store.subscriptions.first(where: { $0.feedURL == "rsshub://sspai/index" }))
        XCTAssertEqual(sub.siteDomain, "sspai.com")

        let inserted = store.ingestAlreadyParsedFeed(parsed, subscriptionID: sub.id)
        XCTAssertEqual(inserted, 1)

        let savedItem = try XCTUnwrap(store.items.first(where: { $0.canonicalURL == "https://sspai.com/post/121048" }))
        XCTAssertEqual(savedItem.bodyCompleteness, .full)
        XCTAssertEqual(savedItem.importStatus, "ready")
        XCTAssertEqual(
            savedItem.discoveryCoverURL?.absoluteString,
            "https://cdnfile.sspai.com/2026/12/18/cover-hero.jpeg?imageView2/2/w/1120/format/webp"
        )
        XCTAssertEqual(
            PodcastArtworkCache.url(itemID: savedItem.id, canonicalURL: savedItem.canonicalURL, title: savedItem.title)?.absoluteString,
            "https://cdnfile.sspai.com/2026/12/18/cover-hero.jpeg?imageView2/2/w/1120/format/webp"
        )
    }

    func testLanguagePreferencesDiscoveryLanguagesSmartDefaultsAndPersistence() {
        let suiteName = "app.readerpod.tests.lang.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(LanguagePreferences.defaultFeedDiscoveryLanguages(from: ["zh-Hans-CN"]), ["zh-Hans"])
        XCTAssertEqual(LanguagePreferences.defaultFeedDiscoveryLanguages(from: ["en-US", "zh-Hans-CN", "zh-Hant-TW"]), ["en"])
        XCTAssertEqual(LanguagePreferences.defaultFeedDiscoveryLanguages(from: ["ja-JP", "en-US"]), ["ja"])

        // Verify Locale-driven displayName/shortDisplayName and cmn normalization parity with Edge
        XCTAssertEqual(LanguagePreferences.normalizeLanguageCode("cmn"), "zh-Hans")
        XCTAssertEqual(LanguagePreferences.normalizeLanguageCode("cmn-Hant-TW"), "zh-Hant")
        XCTAssertEqual(LanguagePreferences.normalizeLanguageCode("it-IT"), "it")
        XCTAssertEqual(LanguagePreferences.displayName(for: "zh-Hans"), "简体中文")
        XCTAssertEqual(LanguagePreferences.displayName(for: "zh-Hant"), "繁體中文")
        XCTAssertEqual(LanguagePreferences.displayName(for: "en"), "English")
        XCTAssertEqual(LanguagePreferences.displayName(for: "ja"), "日本語")
        XCTAssertEqual(LanguagePreferences.displayName(for: "ko"), "한국어")
        XCTAssertEqual(LanguagePreferences.displayName(for: "es"), "Español")
        XCTAssertEqual(LanguagePreferences.displayName(for: "fr"), "Français")
        XCTAssertEqual(LanguagePreferences.displayName(for: "de"), "Deutsch")
        XCTAssertEqual(LanguagePreferences.displayName(for: "pt"), "Português")
        XCTAssertEqual(LanguagePreferences.displayName(for: "ru"), "Русский")
        XCTAssertEqual(LanguagePreferences.displayName(for: "ar"), "العربية")
        XCTAssertEqual(LanguagePreferences.displayName(for: "it"), "Italiano")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "zh-Hans"), "简体中文")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "zh-Hant"), "繁體中文")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "ja"), "日本語")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "ko"), "한국어")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "ar"), "العربية")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "en"), "EN")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "fr"), "FR")
        XCTAssertEqual(LanguagePreferences.shortDisplayName(for: "ru"), "RU")

        let prefs = LanguagePreferences(defaults: defaults)
        prefs.feedDiscoveryShowAllLanguages = false
        prefs.feedDiscoveryLanguages = ["zh-Hans", "en"]
        XCTAssertEqual(prefs.feedDiscoveryPillLabel, "简体中文 · EN")

        prefs.addFeedDiscoveryLanguage("ja")
        XCTAssertEqual(prefs.feedDiscoveryLanguages, ["zh-Hans", "en", "ja"])
        XCTAssertEqual(prefs.feedDiscoveryPillLabel, "简体中文 · EN +1")

        prefs.feedDiscoveryShowAllLanguages = true
        XCTAssertEqual(prefs.feedDiscoveryPillLabel, "All")
        XCTAssertNil(prefs.activeFeedDiscoveryFilterCodes)

        // Verify persistence across instances
        let reloaded = LanguagePreferences(defaults: defaults)
        XCTAssertEqual(reloaded.feedDiscoveryLanguages, ["zh-Hans", "en", "ja"])
        XCTAssertTrue(reloaded.feedDiscoveryShowAllLanguages)
    }

    func testFeedLanguagesPickerOrderedPrimaryLanguagesPreservesPreferredAndSortsRemaining() {
        let directoryLanguages: [FeedDirectoryLanguageCountDTO] = [
            FeedDirectoryLanguageCountDTO(code: "ko", count: 1),
            FeedDirectoryLanguageCountDTO(code: "en", count: 156),
            FeedDirectoryLanguageCountDTO(code: "fr", count: 3),
            FeedDirectoryLanguageCountDTO(code: "ja", count: 11),
            FeedDirectoryLanguageCountDTO(code: "und", count: 99),
            FeedDirectoryLanguageCountDTO(code: "es", count: 0),
        ]

        // Chinese iPhone: zh-Hans must remain at the top even when directory has 0 zh-Hans feeds.
        let zhPhoneOrder = FeedLanguagesPickerSheet.orderedPrimaryLanguages(
            availableLanguages: directoryLanguages,
            preferredLanguages: ["zh-Hans-CN", "en-US"],
            defaultLanguages: ["zh-Hans"]
        )
        XCTAssertEqual(zhPhoneOrder, ["zh-Hans", "en", "ja", "fr", "ko"])

        // Chinese-only preferred list still surfaces zh-Hans first, followed by directory languages by count desc.
        let zhOnlyOrder = FeedLanguagesPickerSheet.orderedPrimaryLanguages(
            availableLanguages: directoryLanguages + [FeedDirectoryLanguageCountDTO(code: "zh-Hans", count: 0)],
            preferredLanguages: ["zh-Hans-CN"],
            defaultLanguages: ["zh-Hans"]
        )
        XCTAssertEqual(zhOnlyOrder, ["zh-Hans", "en", "ja", "fr", "ko"])

        // Deduplicates aliases, drops invalid/und/zero-count entries, and tie-breaks equal counts ascending by code.
        let tieBreakOrder = FeedLanguagesPickerSheet.orderedPrimaryLanguages(
            availableLanguages: [
                FeedDirectoryLanguageCountDTO(code: "ko", count: 5),
                FeedDirectoryLanguageCountDTO(code: "de", count: 5),
                FeedDirectoryLanguageCountDTO(code: "fr", count: 10),
                FeedDirectoryLanguageCountDTO(code: "en-GB", count: 100),
                FeedDirectoryLanguageCountDTO(code: "und", count: 42),
                FeedDirectoryLanguageCountDTO(code: " ", count: 12),
                FeedDirectoryLanguageCountDTO(code: "it", count: -1),
            ],
            preferredLanguages: ["cmn", "zh-Hans-CN", "en-US"],
            defaultLanguages: ["zh-Hans", "en"]
        )
        XCTAssertEqual(tieBreakOrder, ["zh-Hans", "en", "fr", "de", "ko"])

        // Empty directory still retains sanitized preferred + default languages.
        let emptyDirectoryOrder = FeedLanguagesPickerSheet.orderedPrimaryLanguages(
            availableLanguages: [],
            preferredLanguages: ["zh-Hans-CN"],
            defaultLanguages: ["en"]
        )
        XCTAssertEqual(emptyDirectoryOrder, ["zh-Hans", "en"])

        // Unmasked regression: blank, whitespace, separator-only, and "und" entries must be dropped
        // and must NEVER silently fabricate "en" when "en" is absent from preferred/default/available.
        let noEnglishFabricationOrder = FeedLanguagesPickerSheet.orderedPrimaryLanguages(
            availableLanguages: [
                FeedDirectoryLanguageCountDTO(code: "", count: 25),
                FeedDirectoryLanguageCountDTO(code: "   ", count: 20),
                FeedDirectoryLanguageCountDTO(code: "---", count: 15),
                FeedDirectoryLanguageCountDTO(code: "___", count: 10),
                FeedDirectoryLanguageCountDTO(code: "und", count: 40),
                FeedDirectoryLanguageCountDTO(code: "fr", count: 3),
            ],
            preferredLanguages: ["ja", "", "   ", "---"],
            defaultLanguages: []
        )
        XCTAssertEqual(noEnglishFabricationOrder, ["ja", "fr"])
        XCTAssertFalse(noEnglishFabricationOrder.contains("en"))
    }

    func testFeedLanguagesPickerHidesRawDirectoryCounts() throws {
        let englishLocale = Locale(identifier: "en_US")
        let zhHansLocale = Locale(identifier: "zh_Hans_CN")

        XCTAssertEqual(
            FeedLanguagesPickerSheet.languageRowAccessibilityLabel(code: "en", locale: englishLocale),
            "English"
        )
        XCTAssertEqual(
            FeedLanguagesPickerSheet.languageRowAccessibilityLabel(code: "zh-Hans", locale: zhHansLocale),
            "简体中文"
        )

        let zhLabelInEnglish = FeedLanguagesPickerSheet.languageRowAccessibilityLabel(
            code: "zh-Hans",
            locale: englishLocale
        )
        XCTAssertTrue(zhLabelInEnglish.hasPrefix("简体中文, "), "Expected native + localized label, got \(zhLabelInEnglish)")
        XCTAssertTrue(zhLabelInEnglish.localizedCaseInsensitiveContains("Chinese"))

        for code in ["en", "zh-Hans", "ja", "fr", "ko"] {
            for locale in [englishLocale, zhHansLocale] {
                let label = FeedLanguagesPickerSheet.languageRowAccessibilityLabel(code: code, locale: locale)
                XCTAssertFalse(label.isEmpty)
                XCTAssertNil(
                    label.rangeOfCharacter(from: .decimalDigits),
                    "Language row accessibility label must never contain raw counts: \(label)"
                )
                XCTAssertFalse(
                    label.localizedCaseInsensitiveContains("feed"),
                    "Language row accessibility label must never mention feed counts: \(label)"
                )
            }
        }

        // Static contract guard: FeedLanguagesPickerSheet.swift must never read or render raw directory counts.
        #if targetEnvironment(simulator)
        let pickerURL = try XCTUnwrap(
            resolveRepoFile(relativePath: "ios/Apps/ReaderPodApp/Features/Subscriptions/FeedLanguagesPickerSheet.swift"),
            "Expected to locate FeedLanguagesPickerSheet.swift from simulator test checkout"
        )
        let source = try String(contentsOf: pickerURL, encoding: .utf8)
        XCTAssertFalse(
            source.contains("feedCount("),
            "FeedLanguagesPickerSheet must not query directory.feedCount(forLanguageCode:) for display"
        )
        XCTAssertFalse(
            source.contains(" feeds\")"),
            "FeedLanguagesPickerSheet must not emit raw 'N feeds' accessibility labels"
        )
        #endif
    }

    private func resolveRepoFile(relativePath: String) -> URL? {
        var seeds: [URL] = [
            Bundle(for: Self.self).bundleURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
        ]
        for envKey in [
            "XCTestBundlePath",
            "XCTestConfigurationFilePath",
            "DYLD_FRAMEWORK_PATH",
            "__XPC_DYLD_FRAMEWORK_PATH",
            "DYLD_LIBRARY_PATH",
            "READERPOD_WORKTREE_ROOT",
            "GITHUB_WORKSPACE",
            "SRCROOT",
            "PROJECT_DIR",
        ] {
            if let rawValue = ProcessInfo.processInfo.environment[envKey], !rawValue.isEmpty {
                for segment in rawValue.split(separator: ":").map(String.init) where !segment.isEmpty {
                    seeds.append(URL(fileURLWithPath: segment))
                }
            }
        }
        let rawFile = #filePath
        if !rawFile.hasPrefix("/^") {
            seeds.append(URL(fileURLWithPath: rawFile))
        }
        for seed in seeds {
            var cursor = seed
            for _ in 0..<10 {
                let candidate = cursor.appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    func testBestAvailableMemoryImageReusesInlineCacheForLightboxResolution() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-img-lightbox-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = RemoteImageCache(diskDirectory: tempDir)

        let probeURL = try XCTUnwrap(URL(string: "https://images.example.com/chart-\(UUID().uuidString).png"))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 10))
        let inlineImage = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        }
        cache.seedMemoryCache(
            inlineImage,
            for: probeURL,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize
        )

        // Exact & smaller-thumbnail lookups hit memory immediately.
        XCTAssertEqual(cache.memoryImage(for: probeURL)?.size, inlineImage.size)
        XCTAssertEqual(cache.memoryImage(for: probeURL, maxPixelSize: 400)?.size, inlineImage.size)

        // Exact 2400px lookup stays nil so HD upgrade still runs,
        // while bestAvailableMemoryImage returns the 1600px preview on Frame 0.
        XCTAssertNil(cache.memoryImage(for: probeURL, maxPixelSize: 2400))
        let fallbackPreview = try XCTUnwrap(cache.bestAvailableMemoryImage(for: probeURL, maxPixelSize: 2400))
        XCTAssertEqual(fallbackPreview.size, inlineImage.size)

        cache.clearMemoryCache()
        XCTAssertNil(cache.bestAvailableMemoryImage(for: probeURL, maxPixelSize: 2400))
    }

    func testArticleImagePrefetchPlannerAdvancesLookaheadWindowWithScroll() throws {
        let heroURL = try XCTUnwrap(URL(string: "https://example.com/hero.jpg"))
        var blocks: [ContentBlock] = []
        for idx in 0..<10 {
            blocks.append(ContentBlock(
                locatorID: "p_\(idx)",
                position: idx * 2,
                blockType: "paragraph",
                plainText: "Paragraph \(idx)"
            ))
            blocks.append(ContentBlock(
                locatorID: "img_\(idx)",
                position: idx * 2 + 1,
                blockType: "image",
                plainText: "Caption \(idx)",
                mediaRef: "https://example.com/inline-\(idx).jpg"
            ))
        }

        // Initial open warms hero + first 5 inline images (6 total) with article origin Referer.
        let initial = ImagePrefetchPlanner.articleLookaheadRequests(
            blocks: blocks,
            heroBannerURL: heroURL,
            canonicalURL: "https://example.com/articles/demo",
            visibleLocatorIDs: [],
            aheadCount: 6,
            behindCount: 1
        )
        XCTAssertEqual(initial.count, 6)
        XCTAssertEqual(initial.first?.url, heroURL)
        XCTAssertEqual(initial.first?.refererURL?.absoluteString, "https://example.com/")
        XCTAssertEqual(initial.last?.url.absoluteString, "https://example.com/inline-4.jpg")

        // Scrolled down to p_5/img_5 advances lookahead ahead to inline-9 + retains 1 trailing (inline-4).
        let scrolled = ImagePrefetchPlanner.articleLookaheadRequests(
            blocks: blocks,
            heroBannerURL: heroURL,
            canonicalURL: "https://example.com/articles/demo",
            visibleLocatorIDs: ["p_5", "img_5"],
            aheadCount: 4,
            behindCount: 1
        )
        let scrolledURLs = scrolled.map(\.url.absoluteString)
        XCTAssertTrue(scrolledURLs.contains("https://example.com/inline-5.jpg"))
        XCTAssertTrue(scrolledURLs.contains("https://example.com/inline-6.jpg"))
        XCTAssertTrue(scrolledURLs.contains("https://example.com/inline-9.jpg"))
        XCTAssertTrue(scrolledURLs.contains("https://example.com/inline-4.jpg"))
        XCTAssertFalse(scrolledURLs.contains(heroURL.absoluteString))
    }

    func testZoomableImageMathAspectFitZoomRectAndDismissThresholds() {
        // 1. Aspect-fit invariants across landscape, portrait, and degenerate inputs:
        //    fits inside container, touches at least one edge, and preserves image aspect ratio.
        let container = CGSize(width: 390, height: 844)
        for imageSize in [CGSize(width: 2000, height: 1000), CGSize(width: 900, height: 2400), CGSize(width: 500, height: 500)] {
            let fitted = ZoomableImageMath.aspectFitSize(imageSize: imageSize, containerSize: container)
            XCTAssertGreaterThan(fitted.width, 0)
            XCTAssertGreaterThan(fitted.height, 0)
            XCTAssertLessThanOrEqual(fitted.width, container.width + 0.5)
            XCTAssertLessThanOrEqual(fitted.height, container.height + 0.5)
            XCTAssertTrue(
                abs(fitted.width - container.width) <= 1.0 || abs(fitted.height - container.height) <= 1.0,
                "Aspect-fit size \(fitted) must touch at least one edge of container \(container)"
            )
            XCTAssertEqual(
                fitted.width / fitted.height,
                imageSize.width / imageSize.height,
                accuracy: 0.02,
                "Aspect-fit must preserve source aspect ratio for \(imageSize)"
            )
        }
        XCTAssertEqual(ZoomableImageMath.aspectFitSize(imageSize: .zero, containerSize: container), .zero)
        XCTAssertEqual(ZoomableImageMath.aspectFitSize(imageSize: CGSize(width: 100, height: 100), containerSize: .zero), .zero)

        // 2. Zoom rect exact geometric identity & scale clamping.
        let zoomContainer = CGSize(width: 400, height: 800)
        let zoomRect = ZoomableImageMath.zoomRect(
            forScale: 2.0,
            center: CGPoint(x: 150, y: 100),
            in: zoomContainer
        )
        XCTAssertEqual(zoomRect.width, zoomContainer.width / 2.0, accuracy: 0.01)
        XCTAssertEqual(zoomRect.height, zoomContainer.height / 2.0, accuracy: 0.01)
        XCTAssertEqual(zoomRect.midX, 150, accuracy: 0.01)
        XCTAssertEqual(zoomRect.midY, 100, accuracy: 0.01)

        let clampedMinRect = ZoomableImageMath.zoomRect(forScale: 0.1, center: CGPoint(x: 200, y: 400), in: zoomContainer)
        XCTAssertEqual(clampedMinRect.width, zoomContainer.width / ZoomableImageMath.minimumZoomScale, accuracy: 0.01)
        let clampedMaxRect = ZoomableImageMath.zoomRect(forScale: 99.0, center: CGPoint(x: 200, y: 400), in: zoomContainer)
        XCTAssertEqual(clampedMaxRect.width, zoomContainer.width / ZoomableImageMath.maximumZoomScale, accuracy: 0.01)

        // 3. Dismiss decision invariants: small nudges stay open; large drags or fast flicks dismiss symmetrically.
        XCTAssertFalse(ZoomableImageMath.shouldDismiss(translationY: 0, velocityY: 0))
        XCTAssertFalse(ZoomableImageMath.shouldDismiss(translationY: 40, velocityY: 120))
        XCTAssertTrue(ZoomableImageMath.shouldDismiss(translationY: ZoomableImageMath.dismissDistanceThreshold + 20, velocityY: 0))
        XCTAssertTrue(ZoomableImageMath.shouldDismiss(translationY: -(ZoomableImageMath.dismissDistanceThreshold + 20), velocityY: 0))
        XCTAssertTrue(ZoomableImageMath.shouldDismiss(translationY: 10, velocityY: ZoomableImageMath.dismissVelocityThreshold + 50))
        XCTAssertTrue(ZoomableImageMath.shouldDismiss(translationY: -10, velocityY: -(ZoomableImageMath.dismissVelocityThreshold + 50)))

        // 4. Drag feedback curves: rest identity (1.0), sign symmetry, monotonic non-increase,
        //    visible fade/shrink under drag, and safe readable bounds without locking internal curve constants.
        XCTAssertEqual(ZoomableImageMath.backdropOpacity(forDragOffsetY: 0), 1.0, accuracy: 0.001)
        XCTAssertEqual(ZoomableImageMath.dismissDragScale(forDragOffsetY: 0), 1.0, accuracy: 0.001)

        let offsets: [CGFloat] = [0, 50, 150, 300, 1000]
        var prevOpacity = Double.infinity
        var prevScale = CGFloat.infinity
        for offset in offsets {
            let posOpacity = ZoomableImageMath.backdropOpacity(forDragOffsetY: offset)
            let negOpacity = ZoomableImageMath.backdropOpacity(forDragOffsetY: -offset)
            XCTAssertEqual(posOpacity, negOpacity, accuracy: 0.0001, "Backdrop opacity must be symmetric for ±\(offset)")
            XCTAssertTrue((0.0...1.0).contains(posOpacity), "Backdrop opacity must stay within [0, 1], got \(posOpacity)")
            XCTAssertLessThanOrEqual(posOpacity, prevOpacity + 0.0001, "Backdrop opacity must be monotonically non-increasing")
            prevOpacity = posOpacity

            let posScale = ZoomableImageMath.dismissDragScale(forDragOffsetY: offset)
            let negScale = ZoomableImageMath.dismissDragScale(forDragOffsetY: -offset)
            XCTAssertEqual(posScale, negScale, accuracy: 0.0001, "Dismiss drag scale must be symmetric for ±\(offset)")
            XCTAssertTrue((0.5...1.0).contains(posScale), "Dismiss drag scale must stay within (0.5, 1.0], got \(posScale)")
            XCTAssertLessThanOrEqual(posScale, prevScale + 0.0001, "Dismiss drag scale must be monotonically non-increasing")
            prevScale = posScale
        }
        XCTAssertLessThan(ZoomableImageMath.backdropOpacity(forDragOffsetY: 200), 1.0, "Substantial drag must visibly fade backdrop")
        XCTAssertLessThan(ZoomableImageMath.dismissDragScale(forDragOffsetY: 200), 1.0, "Substantial drag must visibly scale preview")
    }

    // MARK: - RSSHub Timeout Budget, Transient Error Alignment & Cross-Feed Deduplication

    func testEdgeCanonicalFeedClientUses32sTimeoutForRssHub15sForStandardAndClassifiesTimeoutHonestly() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://getreaderpod.app/v1/feeds/fetch"))

        XCTAssertEqual(EdgeCanonicalFeedClient.requestTimeoutInterval(forFeedURL: "rsshub://sspai/index"), 32)
        XCTAssertEqual(EdgeCanonicalFeedClient.requestTimeoutInterval(forFeedURL: "RSSHUB://github/trending/daily"), 32)
        XCTAssertEqual(EdgeCanonicalFeedClient.requestTimeoutInterval(forFeedURL: "https://sspai.com/feed"), 15)
        XCTAssertEqual(EdgeCanonicalFeedClient.requestTimeoutInterval(forFeedURL: "http://example.com/rss.xml"), 15)

        let (rssHubRequest, _) = try EdgeCanonicalFeedClient.makeEdgeFetchRequest(
            endpoint: endpoint,
            feedURL: "rsshub://sspai/index",
            maxEntries: 15,
            etag: nil,
            lastModified: nil,
            discover: true,
            operationID: "op-rsshub-1"
        )
        XCTAssertEqual(rssHubRequest.timeoutInterval, 32)

        let (standardRequest, _) = try EdgeCanonicalFeedClient.makeEdgeFetchRequest(
            endpoint: endpoint,
            feedURL: "https://sspai.com/feed",
            maxEntries: 15,
            etag: nil,
            lastModified: nil,
            discover: true,
            operationID: "op-std-1"
        )
        XCTAssertEqual(standardRequest.timeoutInterval, 15)

        // URLError(.timedOut) must classify as `.timeout` with nil upstreamStatus (NEVER fabricated HTTP 503).
        let timeoutErr = EdgeCanonicalFeedClient.categorizedTransportError(
            for: URLError(.timedOut),
            requestID: "req_timeout_1"
        )
        XCTAssertEqual(timeoutErr.errorCategory, .timeout)
        XCTAssertNil(timeoutErr.upstreamStatus)

        // Unreachable host errors still classify as `.http5xx` (503).
        let unreachableErr = EdgeCanonicalFeedClient.categorizedTransportError(
            for: URLError(.cannotConnectToHost),
            requestID: "req_down_1"
        )
        XCTAssertEqual(unreachableErr.errorCategory, .http5xx)
        XCTAssertEqual(unreachableErr.upstreamStatus, 503)

        // Interactive pull-to-refresh deadline adapts to 32s when any active subscription is rsshub://.
        let standardSubs = [
            FeedSubscriptionItem(feedURL: "https://sspai.com/feed", title: "少数派", siteDomain: "sspai.com"),
        ]
        let mixedSubs = standardSubs + [
            FeedSubscriptionItem(feedURL: "rsshub://sspai/index", title: "少数派 RSSHub", siteDomain: "sspai.com"),
        ]
        XCTAssertEqual(ReaderPodAppStore.refreshDeadlineSeconds(for: standardSubs), 15)
        XCTAssertEqual(ReaderPodAppStore.refreshDeadlineSeconds(for: mixedSubs), 32)
    }

    func testSubscriptionTransientFailureStaysQuietWhilePersistentOrPermanentErrorSurfacesIssueBadge() throws {
        LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: false)
        defer { LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: nil) }

        let singleTransientSub = FeedSubscriptionItem(
            feedURL: "rsshub://sspai/index",
            title: "少数派",
            siteDomain: "sspai.com",
            status: .active,
            lastErrorCode: "This feed took too long to respond.",
            consecutiveFailures: 1
        )
        XCTAssertFalse(singleTransientSub.hasVisibleRefreshIssue)
        XCTAssertFalse(FollowingFeedLinkContent(subscription: singleTransientSub, subtitle: "", unreadCount: 0).hasFeedError)
        let singleSubtitle = SubscriptionsView.subtitleText(for: singleTransientSub, latestItemDate: nil)
        XCTAssertFalse(singleSubtitle.contains("Couldn't refresh"), "Single transient failure must not show Couldn't refresh: \(singleSubtitle)")

        var twoFailuresSub = singleTransientSub
        twoFailuresSub.consecutiveFailures = 2
        XCTAssertFalse(twoFailuresSub.hasVisibleRefreshIssue)

        var persistentSub = singleTransientSub
        persistentSub.consecutiveFailures = 3
        XCTAssertTrue(persistentSub.hasVisibleRefreshIssue)
        XCTAssertTrue(FollowingFeedLinkContent(subscription: persistentSub, subtitle: "", unreadCount: 0).hasFeedError)
        XCTAssertTrue(SubscriptionsView.subtitleText(for: persistentSub, latestItemDate: nil).contains("Couldn't refresh"))

        let erroredSub = FeedSubscriptionItem(
            feedURL: "https://gone.example.com/feed",
            title: "Gone Blog",
            siteDomain: "gone.example.com",
            status: .error,
            lastErrorCode: "This feed address wasn't found on the publisher's site (HTTP 404).",
            consecutiveFailures: 1
        )
        XCTAssertTrue(erroredSub.hasVisibleRefreshIssue)
        XCTAssertTrue(SubscriptionsView.subtitleText(for: erroredSub, latestItemDate: nil).contains("Couldn't refresh"))

        // Verify store failure recording semantics: cancellation & single transient timeout never trigger Issue.
        let rssHubSub = FeedSubscriptionItem(
            feedURL: "rsshub://sspai/index",
            title: "少数派",
            siteDomain: "sspai.com"
        )
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(),
            subscriptions: [rssHubSub],
            apiBaseURL: nil
        )

        // 1. Cancellation never increments failures.
        store.recordFeedRefreshFailure(subscriptionID: rssHubSub.id, error: CancellationError())
        store.recordFeedRefreshFailure(subscriptionID: rssHubSub.id, error: URLError(.cancelled))
        XCTAssertEqual(store.subscriptions[0].consecutiveFailures, 0)
        XCTAssertEqual(store.subscriptions[0].status, .active)
        XCTAssertFalse(store.subscriptions[0].hasVisibleRefreshIssue)

        // 2. Single transient timeout never increments consecutiveFailures or triggers Issue.
        store.recordFeedRefreshFailure(
            subscriptionID: rssHubSub.id,
            error: RSSFeedFetcherError.categorized(category: .timeout, upstreamStatus: nil, retryAfterSeconds: nil, requestID: "req_t1")
        )
        XCTAssertEqual(store.subscriptions[0].consecutiveFailures, 0)
        XCTAssertEqual(store.subscriptions[0].status, .active)
        XCTAssertFalse(store.subscriptions[0].hasVisibleRefreshIssue)

        // 3. Repeated transient 503 failures stay quiet at 1 and 2, then surface `.error` at 3.
        let transient503 = RSSFeedFetcherError.categorized(category: .http5xx, upstreamStatus: 503, retryAfterSeconds: nil, requestID: "req_503")
        store.recordFeedRefreshFailure(subscriptionID: rssHubSub.id, error: transient503)
        XCTAssertEqual(store.subscriptions[0].consecutiveFailures, 1)
        XCTAssertFalse(store.subscriptions[0].hasVisibleRefreshIssue)
        store.recordFeedRefreshFailure(subscriptionID: rssHubSub.id, error: transient503)
        XCTAssertEqual(store.subscriptions[0].consecutiveFailures, 2)
        XCTAssertFalse(store.subscriptions[0].hasVisibleRefreshIssue)
        store.recordFeedRefreshFailure(subscriptionID: rssHubSub.id, error: transient503)
        XCTAssertEqual(store.subscriptions[0].consecutiveFailures, 3)
        XCTAssertEqual(store.subscriptions[0].status, .error)
        XCTAssertTrue(store.subscriptions[0].hasVisibleRefreshIssue)

        // 4. Permanent HTTP 404 surfaces `.error` immediately on first hit.
        let deadSub = FeedSubscriptionItem(
            feedURL: "https://dead.example.com/rss",
            title: "Dead Feed",
            siteDomain: "dead.example.com"
        )
        store.subscriptions.append(deadSub)
        store.recordFeedRefreshFailure(
            subscriptionID: deadSub.id,
            error: RSSFeedFetcherError.categorized(category: .http404, upstreamStatus: 404, retryAfterSeconds: nil, requestID: "req_404")
        )
        let updatedDead = try XCTUnwrap(store.subscriptions.first(where: { $0.id == deadSub.id }))
        XCTAssertEqual(updatedDead.status, .error)
        XCTAssertTrue(updatedDead.hasVisibleRefreshIssue)
    }

    func testOverlappingSspaiFeedAndRssHubIngestDeduplicatesUpgradesInPlaceAndPreservesProgress() throws {
        let db = try ReaderPodDatabase.inMemory()
        let directSub = FeedSubscriptionItem(
            feedURL: "https://sspai.com/feed",
            title: "少数派",
            siteDomain: "sspai.com"
        )
        let rssHubSub = FeedSubscriptionItem(
            feedURL: "rsshub://sspai/index",
            title: "少数派 RSSHub",
            siteDomain: "sspai.com"
        )
        let store = ReaderPodAppStore(
            database: db,
            subscriptions: [directSub, rssHubSub],
            apiBaseURL: nil
        )

        let articleTitle = "大公司怎么用 Mac？聊聊我们在 Apple at Work 看到的新玩法"
        let published = Date(timeIntervalSince1970: 1_766_000_000)

        // 1. Direct RSS feed delivers a summary-only entry with http://, trailing slash, and tracking params.
        let summaryFeed = ParsedRSSFeed(
            feedTitle: "少数派",
            siteURL: "https://sspai.com",
            entries: [
                RSSFeedEntry(
                    title: articleTitle,
                    link: "http://sspai.com/post/120244/?utm_source=rss&spm=1.2",
                    summary: "在近期举行的一场 Apple at Work 活动上，我们聊了大公司如何部署 Mac…",
                    paragraphs: [],
                    blocks: [],
                    author: "waychane",
                    publishedAt: published,
                    bodyCompleteness: .summaryOnly,
                    contentVersion: 1
                ),
            ]
        )
        let firstInserted = store.ingestAlreadyParsedFeed(summaryFeed, subscriptionID: directSub.id)
        XCTAssertEqual(firstInserted, 1)
        XCTAssertEqual(store.items.count, 1)

        // Simulate user saving to Queue, favoriting, tagging, adding a note, and reading partway (e.g. 21 min left).
        let originalItemID = try XCTUnwrap(store.items.first?.id)
        store.moveItem(originalItemID, to: .queue)
        store.toggleFavorite(originalItemID)
        store.setTags(["apple", "workflow"], for: originalItemID)
        store.updateNote("Great enterprise Mac insights", for: originalItemID)
        store.updateReadingProgress(itemID: originalItemID, locatorID: "blk_3", ratio: 0.22)
        if let idx = store.items.firstIndex(where: { $0.id == originalItemID }) {
            store.items[idx].estimatedMinutes = 2
        }

        // 2. RSSHub feed delivers the SAME article with https://www., different tracking params, and verified full 8-min body.
        let longParagraph = Array(repeating: "word", count: 350).joined(separator: " ")
        let fullBlocks = (0..<5).map { idx in
            RSSFeedBlock(blockType: "paragraph", plainText: "Section \(idx + 1): \(longParagraph)")
        }
        let rssHubFeed = ParsedRSSFeed(
            feedTitle: "少数派",
            siteURL: "https://sspai.com",
            entries: [
                RSSFeedEntry(
                    title: articleTitle,
                    link: "https://www.sspai.com/post/120244?utm_campaign=rsshub&ref=rsshub",
                    summary: "完整长文摘要",
                    paragraphs: fullBlocks.map(\.plainText),
                    blocks: fullBlocks,
                    author: "waychane",
                    publishedAt: published,
                    coverImageURL: "https://cdnfile.sspai.com/2026/12/20/mac-cover.jpg",
                    bodyCompleteness: .full,
                    contentVersion: 2
                ),
            ]
        )
        let secondInserted = store.ingestAlreadyParsedFeed(rssHubFeed, subscriptionID: rssHubSub.id)
        XCTAssertEqual(secondInserted, 0, "Overlapping RSSHub entry must upgrade existing item in place, not insert a duplicate")
        XCTAssertEqual(store.items.count, 1, "Library must contain exactly 1 deduplicated item")

        let upgraded = try XCTUnwrap(store.items.first)
        XCTAssertEqual(upgraded.id, originalItemID)
        XCTAssertEqual(upgraded.bodyCompleteness, .full)
        XCTAssertEqual(upgraded.importStatus, "ready")
        XCTAssertEqual(upgraded.blocks.count, 5)
        XCTAssertGreaterThanOrEqual(upgraded.estimatedMinutes, 8)
        XCTAssertEqual(upgraded.state, .queue)
        XCTAssertTrue(upgraded.isFavorite)
        XCTAssertEqual(upgraded.tags, ["apple", "workflow"])
        XCTAssertEqual(upgraded.note, "Great enterprise Mac insights")
        XCTAssertEqual(upgraded.progressRatio, 0.22, accuracy: 0.001)
        XCTAssertEqual(upgraded.progressLocatorID, "blk_3")
        XCTAssertTrue(upgraded.canonicalURL.hasPrefix("https://"))

        // 3. Re-ingesting the summary-only feed afterwards must NEVER downgrade or duplicate the upgraded full item.
        let thirdInserted = store.ingestAlreadyParsedFeed(summaryFeed, subscriptionID: directSub.id)
        XCTAssertEqual(thirdInserted, 0)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.items.first?.bodyCompleteness, .full)
        XCTAssertEqual(store.items.first?.blocks.count, 5)

        // 4. Reloading from GRDB confirms single persisted row with full content blocks.
        let reloaded = ReaderPodAppStore(database: db, subscriptions: [directSub, rssHubSub], apiBaseURL: nil)
        XCTAssertEqual(reloaded.items.count, 1)
        XCTAssertEqual(reloaded.items.first?.blocks.count, 5)
        XCTAssertEqual(reloaded.items.first?.progressRatio ?? 0, 0.22, accuracy: 0.001)
    }

    func testDeduplicateLibraryItemsCollapsesSchemeWwwAndDomainTitleDuplicatesAndDeletesLosersFromGRDB() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, subscriptions: [], apiBaseURL: nil)

        let fullBlocks = (0..<6).map { idx in
            ContentBlock(
                locatorID: "full-blk-\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: String(repeating: "Full content paragraph \(idx) ", count: 20)
            )
        }

        // Pair A: Same URL differing only by http:// vs https://www. + trailing slash + tracking params.
        let summaryItemA = LibraryItemViewModel(
            id: "rss-summary-a",
            articleID: "art-summary-a",
            sourceType: .web,
            canonicalURL: "http://sspai.com/post/99901/?utm_source=rss&spm=1.2",
            sourceDomain: "sspai.com",
            title: "如何用自动化提升 Mac 日常效率",
            authors: ["sspai.com"],
            summary: "短摘要",
            state: .queue,
            queueOrder: 100,
            isPinned: false,
            isFavorite: true,
            tags: ["mac"],
            note: "Must finish reading",
            accessState: .partialExtraction,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 2,
            publishedAt: Date(timeIntervalSince1970: 1_766_100_000),
            savedAt: Date(timeIntervalSince1970: 1_766_100_100),
            progressLocatorID: "blk_2",
            progressRatio: 0.45,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .summaryOnly
        )
        let fullItemA = LibraryItemViewModel(
            id: "rss-full-a",
            articleID: "art-full-a",
            sourceType: .web,
            canonicalURL: "https://www.sspai.com/post/99901?fbclid=xyz",
            sourceDomain: "sspai.com",
            title: "如何用自动化提升 Mac 日常效率",
            authors: ["少数派编辑部"],
            summary: "完整正文",
            state: .inbox,
            queueOrder: 200,
            isPinned: false,
            isFavorite: false,
            tags: ["automation"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 9,
            publishedAt: Date(timeIntervalSince1970: 1_766_100_000),
            savedAt: Date(timeIntervalSince1970: 1_766_100_200),
            progressLocatorID: nil,
            progressRatio: 0.0,
            blocks: fullBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )

        // Pair B: Different URLs on the same domain with identical normalized title.
        let summaryItemB = LibraryItemViewModel(
            id: "rss-summary-b",
            articleID: "art-summary-b",
            sourceType: .web,
            canonicalURL: "https://sspai.com/post/88801",
            sourceDomain: "sspai.com",
            title: "少数派年度效率工具深度评测",
            authors: ["Author B"],
            summary: "Teaser",
            state: .inbox,
            queueOrder: 300,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .partialExtraction,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: Date(timeIntervalSince1970: 1_766_200_000),
            savedAt: Date(timeIntervalSince1970: 1_766_200_100),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .summaryOnly
        )
        let fullItemB = LibraryItemViewModel(
            id: "rss-full-b",
            articleID: "art-full-b",
            sourceType: .web,
            canonicalURL: "https://sspai.com/matrix/post/88801",
            sourceDomain: "sspai.com",
            title: "  少数派年度效率工具深度评测  ",
            authors: ["Author B"],
            summary: "Full summary",
            state: .inbox,
            queueOrder: 400,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 11,
            publishedAt: Date(timeIntervalSince1970: 1_766_200_000),
            savedAt: Date(timeIntervalSince1970: 1_766_200_200),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: fullBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )

        store.items = [summaryItemA, fullItemA, summaryItemB, fullItemB]
        for item in store.items {
            try db.saveLibraryEdition(item.toLocalRecord, blocks: item.blocks, document: nil)
        }

        store.deduplicateLibraryItems()
        XCTAssertEqual(store.items.count, 2, "Both URL-variant and domain+title duplicate pairs must collapse cleanly")

        let mergedA = try XCTUnwrap(store.items.first(where: { $0.id == "rss-full-a" }))
        XCTAssertEqual(mergedA.bodyCompleteness, .full)
        XCTAssertEqual(mergedA.blocks.count, 6)
        XCTAssertEqual(mergedA.state, .queue, "User-curated Queue state must survive dedup against Inbox copy")
        XCTAssertTrue(mergedA.isFavorite)
        XCTAssertEqual(mergedA.note, "Must finish reading")
        XCTAssertEqual(mergedA.progressRatio, 0.45, accuracy: 0.001)
        XCTAssertEqual(mergedA.progressLocatorID, "blk_2")
        XCTAssertEqual(Set(mergedA.tags), Set(["mac", "automation"]))

        let mergedB = try XCTUnwrap(store.items.first(where: { $0.id == "rss-full-b" }))
        XCTAssertEqual(mergedB.bodyCompleteness, .full)
        XCTAssertEqual(mergedB.blocks.count, 6)

        // Confirm losers were deleted from GRDB and winners remain persisted with content.
        let persistedRecords = try LibraryStore(database: db).fetchItems(sort: .manual)
        XCTAssertEqual(Set(persistedRecords.map(\.id)), Set(["rss-full-a", "rss-full-b"]))

        // Also verify FeedDetailView's defensive dedup collapses stale duplicates before rendering.
        let detailMatched = FeedURLMatcher.deduplicatedMatchingItems([summaryItemA, fullItemA, summaryItemB, fullItemB])
        XCTAssertEqual(detailMatched.map(\.id), ["rss-full-a", "rss-full-b"])

        let overlappingPreviews = [
            RSSFeedEntry(
                title: "如何用自动化提升 Mac 日常效率",
                link: "http://www.sspai.com/post/99901/?utm_campaign=weekly",
                summary: "Preview copy",
                paragraphs: [],
                author: "少数派",
                publishedAt: nil
            ),
            RSSFeedEntry(
                title: "全新未收录文章标题测试",
                link: "https://sspai.com/post/77777/",
                summary: "Brand new",
                paragraphs: [],
                author: "少数派",
                publishedAt: nil
            ),
            RSSFeedEntry(
                title: "全新未收录文章标题测试",
                link: "http://www.sspai.com/post/77777?utm_source=dup",
                summary: "Duplicate preview",
                paragraphs: [],
                author: "少数派",
                publishedAt: nil
            ),
        ]
        let filteredPreviews = FeedURLMatcher.deduplicatedPreviewEntries(
            overlappingPreviews,
            excluding: detailMatched,
            targetDomain: "sspai.com"
        )
        XCTAssertEqual(filteredPreviews.count, 1)
        XCTAssertEqual(filteredPreviews.first?.title, "全新未收录文章标题测试")
    }

    func testZoneCAuthorizedContentAndImportedFilesAreNeverOverwrittenDowngradedOrDeletedByDedup() throws {
        let db = try ReaderPodDatabase.inMemory()
        let sub = FeedSubscriptionItem(
            feedURL: "https://paywalled.example.com/feed",
            title: "Paywalled Daily",
            siteDomain: "paywalled.example.com"
        )
        let store = ReaderPodAppStore(database: db, subscriptions: [sub], apiBaseURL: nil)
        let published = Date(timeIntervalSince1970: 1_766_300_000)

        let authorizedBlocks = [
            ContentBlock(locatorID: "auth-0", position: 0, blockType: "paragraph", plainText: "Subscriber-only deep dive paragraph 1."),
            ContentBlock(locatorID: "auth-1", position: 1, blockType: "paragraph", plainText: "Subscriber-only deep dive paragraph 2."),
        ]
        let zoneCItem = LibraryItemViewModel(
            id: "auth-item-1",
            articleID: "art-auth-1",
            sourceType: .web,
            canonicalURL: "https://paywalled.example.com/posts/deep-dive",
            sourceDomain: "paywalled.example.com",
            title: "Subscriber Deep Dive on Distributed Systems",
            authors: ["Alice"],
            summary: "Authorized copy",
            state: .queue,
            queueOrder: 10,
            isPinned: false,
            isFavorite: true,
            tags: ["subscriber"],
            note: "Private note",
            accessState: .authorizedFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 6,
            publishedAt: published,
            savedAt: published,
            progressLocatorID: "auth-1",
            progressRatio: 0.5,
            blocks: authorizedBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .authorizedWeb,
            bodyCompleteness: .full
        )

        let importedPDF = LibraryItemViewModel(
            id: "pdf-item-1",
            articleID: "art-pdf-1",
            sourceType: .pdf,
            canonicalURL: "https://local.getreaderpod.app/art-pdf-1",
            sourceDomain: "paywalled.example.com",
            title: "Annual Architecture Report 2026",
            authors: ["Bob"],
            summary: "PDF copy",
            state: .queue,
            queueOrder: 20,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 15,
            publishedAt: published,
            savedAt: published,
            progressLocatorID: nil,
            progressRatio: 0.0,
            blocks: [ContentBlock(locatorID: "pdf-0", position: 0, blockType: "paragraph", plainText: "PDF text.")],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .fileImport,
            bodyCompleteness: .full
        )

        store.items = [zoneCItem, importedPDF]
        for item in store.items {
            try db.saveLibraryEdition(item.toLocalRecord, blocks: item.blocks, document: nil)
        }

        // 1. Ingesting a public RSS entry with MORE blocks matching the Zone C URL must NOT overwrite or downgrade it.
        let richerPublicBlocks = (0..<8).map { idx in
            RSSFeedBlock(blockType: "paragraph", plainText: String(repeating: "Public RSS text \(idx) ", count: 25))
        }
        let rssFeed = ParsedRSSFeed(
            feedTitle: "Paywalled Daily",
            siteURL: "https://paywalled.example.com",
            entries: [
                RSSFeedEntry(
                    title: "Subscriber Deep Dive on Distributed Systems",
                    link: "http://www.paywalled.example.com/posts/deep-dive/?utm_source=rss",
                    summary: "Public teaser",
                    paragraphs: richerPublicBlocks.map(\.plainText),
                    blocks: richerPublicBlocks,
                    author: "Alice",
                    publishedAt: published,
                    bodyCompleteness: .full
                ),
            ]
        )
        let inserted = store.ingestAlreadyParsedFeed(rssFeed, subscriptionID: sub.id)
        XCTAssertEqual(inserted, 0)

        let keptZoneC = try XCTUnwrap(store.items.first(where: { $0.id == "auth-item-1" }))
        XCTAssertEqual(keptZoneC.accessState, .authorizedFull, "Zone C accessState must never be downgraded to .publicFull")
        XCTAssertEqual(keptZoneC.savedVia, .authorizedWeb)
        XCTAssertEqual(keptZoneC.blocks, authorizedBlocks, "Zone C blocks must never be overwritten by public RSS")

        // 2. Even if a richer public copy already coexists in store.items, deduplicateLibraryItems()
        //    must NEVER delete the Zone C item or imported PDF from memory or GRDB.
        let competingPublic = LibraryItemViewModel(
            id: "rss-public-copy",
            articleID: "art-rss-public-copy",
            sourceType: .web,
            canonicalURL: "https://paywalled.example.com/posts/deep-dive",
            sourceDomain: "paywalled.example.com",
            title: "Subscriber Deep Dive on Distributed Systems",
            authors: ["Alice"],
            summary: "Public copy",
            state: .inbox,
            queueOrder: 30,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 10,
            publishedAt: published,
            savedAt: published,
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: (0..<10).map { ContentBlock(locatorID: "pub-\($0)", position: $0, blockType: "paragraph", plainText: "Public block \($0) with extra text") },
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )
        let competingPDFTitleWeb = LibraryItemViewModel(
            id: "rss-pdf-title-clash",
            articleID: "art-rss-pdf-title-clash",
            sourceType: .web,
            canonicalURL: "https://paywalled.example.com/posts/annual-report",
            sourceDomain: "paywalled.example.com",
            title: "Annual Architecture Report 2026",
            authors: ["Bob"],
            summary: "Web summary",
            state: .inbox,
            queueOrder: 40,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 12,
            publishedAt: published,
            savedAt: published,
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: (0..<10).map { ContentBlock(locatorID: "web-\($0)", position: $0, blockType: "paragraph", plainText: "Web report block \($0)") },
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )
        store.items.append(contentsOf: [competingPublic, competingPDFTitleWeb])
        try db.saveLibraryEdition(competingPublic.toLocalRecord, blocks: competingPublic.blocks, document: nil)
        try db.saveLibraryEdition(competingPDFTitleWeb.toLocalRecord, blocks: competingPDFTitleWeb.blocks, document: nil)

        store.deduplicateLibraryItems()

        XCTAssertNotNil(store.items.first(where: { $0.id == "auth-item-1" && $0.accessState == .authorizedFull }))
        XCTAssertNotNil(store.items.first(where: { $0.id == "pdf-item-1" && $0.sourceType == .pdf }))
        let persistedIDs = Set(try LibraryStore(database: db).fetchItems(sort: .manual).map(\.id))
        XCTAssertTrue(persistedIDs.contains("auth-item-1"), "Zone C authorized item must remain persisted in GRDB")
        XCTAssertTrue(persistedIDs.contains("pdf-item-1"), "Imported PDF must remain persisted in GRDB")
    }

    func testRecurringSeriesTitlesAcrossWeeksAreNeverDroppedWhileSameWeekMirrorsStillDeduplicate() throws {
        let db = try ReaderPodDatabase.inMemory()
        let sub = FeedSubscriptionItem(
            feedURL: "https://sspai.com/feed",
            title: "少数派",
            siteDomain: "sspai.com"
        )
        let store = ReaderPodAppStore(database: db, subscriptions: [sub], apiBaseURL: nil)

        let week1 = Date(timeIntervalSince1970: 1_765_000_000)
        let week3 = week1.addingTimeInterval(14 * 24 * 60 * 60)

        // 1. Recurring CJK ("每日科技早报") & English ("Weekly Roundup") posts 14 days apart at distinct URLs.
        let recurringFeed = ParsedRSSFeed(
            feedTitle: "少数派",
            siteURL: "https://sspai.com",
            entries: [
                RSSFeedEntry(
                    title: "每日科技早报",
                    link: "https://sspai.com/post/week1",
                    summary: "Week 1 digest",
                    paragraphs: [],
                    author: "少数派",
                    publishedAt: week1,
                    bodyCompleteness: .summaryOnly
                ),
                RSSFeedEntry(
                    title: "每日科技早报",
                    link: "https://sspai.com/post/week3",
                    summary: "Week 3 digest",
                    paragraphs: [],
                    author: "少数派",
                    publishedAt: week3,
                    bodyCompleteness: .summaryOnly
                ),
                RSSFeedEntry(
                    title: "Weekly Roundup",
                    link: "https://sspai.com/post/en-week1",
                    summary: "EN week 1",
                    paragraphs: [],
                    author: "Editorial",
                    publishedAt: week1,
                    bodyCompleteness: .summaryOnly
                ),
                RSSFeedEntry(
                    title: "Weekly Roundup",
                    link: "https://sspai.com/post/en-week3",
                    summary: "EN week 3",
                    paragraphs: [],
                    author: "Editorial",
                    publishedAt: week3,
                    bodyCompleteness: .summaryOnly
                ),
            ]
        )
        let inserted = store.ingestAlreadyParsedFeed(recurringFeed, subscriptionID: sub.id)
        XCTAssertEqual(inserted, 4, "Distinct recurring posts published 14 days apart must all be kept")
        XCTAssertEqual(store.items.count, 4)

        // Running deduplicateLibraryItems() must also preserve all 4 recurring items.
        store.deduplicateLibraryItems()
        XCTAssertEqual(store.items.count, 4)

        // 2. A same-day mirror of Week 3 at a different path with a full body MUST still merge into Week 3 without touching Week 1.
        let fullBlocks = (0..<5).map { idx in
            RSSFeedBlock(blockType: "paragraph", plainText: String(repeating: "Week 3 full block \(idx) ", count: 25))
        }
        let mirrorFeed = ParsedRSSFeed(
            feedTitle: "少数派",
            siteURL: "https://sspai.com",
            entries: [
                RSSFeedEntry(
                    title: "每日科技早报",
                    link: "https://sspai.com/matrix/post/week3",
                    summary: "Week 3 full digest",
                    paragraphs: fullBlocks.map(\.plainText),
                    blocks: fullBlocks,
                    author: "少数派",
                    publishedAt: week3,
                    bodyCompleteness: .full
                ),
            ]
        )
        let mirrorInserted = store.ingestAlreadyParsedFeed(mirrorFeed, subscriptionID: sub.id)
        XCTAssertEqual(mirrorInserted, 0, "Same-day mirror should upgrade Week 3 in place")
        XCTAssertEqual(store.items.count, 4)
        let week1Item = try XCTUnwrap(store.items.first(where: { $0.canonicalURL == "https://sspai.com/post/week1" }))
        let week3Item = try XCTUnwrap(store.items.first(where: { $0.canonicalURL == "https://sspai.com/post/week3" }))
        XCTAssertEqual(week1Item.bodyCompleteness, .summaryOnly, "Week 1 must remain untouched")
        XCTAssertEqual(week3Item.bodyCompleteness, .full, "Week 3 must be upgraded to full in place")

        // 3. FeedURLMatcher.deduplicatedMatchingItems keeps recurring items weeks apart.
        XCTAssertEqual(FeedURLMatcher.deduplicatedMatchingItems(store.items).count, 4)

        // 4. FeedURLMatcher.deduplicatedPreviewEntries must NOT hide short titles or recurring titles weeks apart with distinct URLs.
        let shortAndRecurringPreviews = [
            RSSFeedEntry(title: "派早报", link: "https://sspai.com/post/short-1", summary: "A", paragraphs: [], author: "少数派", publishedAt: week1),
            RSSFeedEntry(title: "派早报", link: "https://sspai.com/post/short-2", summary: "B", paragraphs: [], author: "少数派", publishedAt: week1),
            RSSFeedEntry(title: "每日科技早报", link: "https://sspai.com/post/week6", summary: "Week 6", paragraphs: [], author: "少数派", publishedAt: week3.addingTimeInterval(21 * 24 * 60 * 60)),
            // Same-week mirror of week 3 SHOULD still be suppressed:
            RSSFeedEntry(title: "每日科技早报", link: "https://sspai.com/mirror/week3", summary: "Dup", paragraphs: [], author: "少数派", publishedAt: week3),
        ]
        let visiblePreviews = FeedURLMatcher.deduplicatedPreviewEntries(
            shortAndRecurringPreviews,
            excluding: store.items,
            targetDomain: "sspai.com"
        )
        XCTAssertEqual(
            Set(visiblePreviews.map(\.link)),
            Set(["https://sspai.com/post/short-1", "https://sspai.com/post/short-2", "https://sspai.com/post/week6"])
        )
    }

    // MARK: - Publication & RSSHub Feed Matching, Unified Chronology & Preview Thumbnails

    func testFeedDetailUnifiedListForRssHubSspaiShowsAll10RealAuthorEntriesHydratedNewestFirstWithZeroUnrelatedColumns() throws {
        let baseDec19 = Date(timeIntervalSince1970: 1_766_102_400) // 2025-12-19 00:00:00 UTC (reference day 0)
        func dayOffset(_ days: Double, hours: Double = 0) -> Date {
            baseDec19.addingTimeInterval(days * 86_400 + hours * 3_600)
        }

        let dec21 = dayOffset(2, hours: 12)
        // 5 old authorless sspai.com/series/ column landing pages saved on Dec 21 (the exact bug repro!)
        let unrelatedAuthorlessColumns: [LibraryItemViewModel] = [
            ("series-1", "逃离办公室", "https://sspai.com/series/101"),
            ("series-2", "内向的力量", "https://sspai.com/series/102"),
            ("series-3", "今夜无人入睡", "https://sspai.com/series/103"),
            ("series-4", "性感的脊椎", "https://sspai.com/series/104"),
            ("series-5", "职场生存手册", "https://sspai.com/series/105"),
        ].map { id, title, url in
            LibraryItemViewModel(
                id: id,
                articleID: "art-\(id)",
                sourceType: .web,
                canonicalURL: url,
                sourceDomain: "sspai.com",
                title: title,
                authors: [],
                summary: "少数派栏目页",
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
                savedAt: dec21,
                progressLocatorID: nil,
                progressRatio: 0,
                blocks: [],
                transcriptMetadata: nil,
                transcriptSegments: [],
                savedVia: .manual,
                bodyCompleteness: .full
            )
        }

        // 10 live rsshub://sspai/index homepage articles (Dec 19–22) with real human/editorial authors.
        // Intentionally supply them out of order to verify chronological sorting.
        let liveSpecs: [(slug: Int, title: String, author: String, date: Date, cover: String?, inlineImg: String?)] = [
            (121510, "社区速递 171", "Matrix机器人", dayOffset(3, hours: 18), "https://cdnfile.sspai.com/2026/12/22/cover-171.jpg", nil),
            (121509, "App+1｜lil babel", "Ventuss", dayOffset(3, hours: 14), "https://cdnfile.sspai.com/2026/12/22/cover-babel.jpg", nil),
            (121508, "回顾 2026：我的效率工具清单", "PiEgg", dayOffset(2, hours: 20), nil, "https://cdnfile.sspai.com/2026/12/21/inline-2026.png"),
            (121507, "派早报：系统更新与新品速览", "少数派编辑部", dayOffset(2, hours: 9), "https://cdnfile.sspai.com/2026/12/21/cover-zaobao.jpg", nil),
            (121506, "派评｜近期值得关注的效率应用", "manman", dayOffset(1, hours: 18), "https://cdnfile.sspai.com/2026/12/20/cover-paiping.jpg", nil),
            (121505, "桌面改造与人体工学实战", "大大大K", dayOffset(1, hours: 15), "https://cdnfile.sspai.com/2026/12/20/cover-desk.jpg", nil),
            (121504, "用本地模型整理一年读书笔记", "Ventuss", dayOffset(1, hours: 10), nil, "https://cdnfile.sspai.com/2026/12/20/inline-notes.jpg"),
            (121503, "iPad 生产力工作流重构记录", "PiEgg", dayOffset(0, hours: 20), "https://cdnfile.sspai.com/2026/12/19/cover-ipad.jpg", nil),
            (121502, "摄影新手的胶片色彩入门指南", "manman", dayOffset(0, hours: 14), nil, nil),
            (121501, "周末玩什么：独立游戏精选", "少数派编辑部", dayOffset(0, hours: 8), "https://cdnfile.sspai.com/2026/12/19/cover-game.jpg", nil),
        ]

        let liveEntries: [RSSFeedEntry] = liveSpecs.reversed().map { spec in
            let blocks: [RSSFeedBlock] = spec.inlineImg.map {
                [RSSFeedBlock(blockType: "image", plainText: "配图", mediaRef: $0)]
            } ?? []
            return RSSFeedEntry(
                title: spec.title,
                link: "https://sspai.com/post/\(spec.slug)",
                summary: "\(spec.title) 摘要",
                paragraphs: ["正文内容"],
                blocks: blocks,
                author: spec.author,
                publishedAt: spec.date,
                coverImageURL: spec.cover,
                bodyCompleteness: .full
            )
        }

        // 3 of the 10 live articles already exist in store.items (including one with http://www + utm params & progress).
        let hydratedBlocks = [
            ContentBlock(locatorID: "b0", position: 0, blockType: "paragraph", plainText: "完整离线正文第一段"),
            ContentBlock(locatorID: "b1", position: 1, blockType: "paragraph", plainText: "完整离线正文第二段"),
        ]
        let existingHydratedItems: [LibraryItemViewModel] = [
            LibraryItemViewModel(
                id: "lib-121510",
                articleID: "art-121510",
                sourceType: .web,
                canonicalURL: "http://www.sspai.com/post/121510/?utm_source=rsshub",
                sourceDomain: "sspai.com",
                title: "社区速递 171",
                authors: ["Matrix机器人"],
                summary: "社区速递 171 摘要",
                state: .queue,
                queueOrder: 1,
                isPinned: false,
                isFavorite: true,
                tags: ["weekly"],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "ready",
                estimatedMinutes: 7,
                publishedAt: dayOffset(3, hours: 18),
                savedAt: dayOffset(3, hours: 19),
                progressLocatorID: "b1",
                progressRatio: 0.45,
                blocks: hydratedBlocks,
                transcriptMetadata: nil,
                transcriptSegments: [],
                savedVia: .rss,
                bodyCompleteness: .full,
                discoveryCoverURL: URL(string: "https://cdnfile.sspai.com/2026/12/22/cover-171.jpg")
            ),
            LibraryItemViewModel(
                id: "lib-121507",
                articleID: "art-121507",
                sourceType: .web,
                canonicalURL: "https://sspai.com/post/121507",
                sourceDomain: "sspai.com",
                title: "派早报：系统更新与新品速览",
                authors: ["少数派编辑部"],
                summary: "派早报摘要",
                state: .inbox,
                queueOrder: 2,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "ready",
                estimatedMinutes: 5,
                publishedAt: dayOffset(2, hours: 9),
                savedAt: dayOffset(2, hours: 10),
                progressLocatorID: nil,
                progressRatio: 0.0,
                blocks: hydratedBlocks,
                transcriptMetadata: nil,
                transcriptSegments: [],
                savedVia: .rss,
                bodyCompleteness: .full
            ),
        ]

        // Private Gmail newsletter item on sspai.com must NEVER leak into the public RSSHub feed.
        let privateEmailNewsletter = LibraryItemViewModel(
            id: "gmail-sspai-private",
            articleID: "gmail-sspai-private",
            sourceType: .web,
            canonicalURL: "readerpod-mail://digest@sspai.com/private-1",
            sourceDomain: "sspai.com",
            title: "少数派私人邮件通讯",
            authors: ["少数派编辑部"],
            summary: "Private newsletter",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: ["newsletter"],
            note: "",
            accessState: .authorizedFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: dayOffset(4, hours: 0),
            savedAt: dayOffset(4, hours: 0),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .authorizedWeb,
            bodyCompleteness: .full
        )

        let allLibraryItems = unrelatedAuthorlessColumns + existingHydratedItems + [privateEmailNewsletter]
        let sspaiTarget = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "rsshub://sspai/index",
            siteDomain: "sspai.com",
            title: "少数派 sspai · 首页"
        )

        // 1. Live rsshub://sspai/index loaded: MUST display ALL 10 live entries in exact newest-first order,
        //    hydrated with matching library items, with ZERO unrelated authorless promo columns or private emails.
        let builtLive = FeedDetailArticleListBuilder.build(
            target: sspaiTarget,
            libraryItems: allLibraryItems,
            previewEntries: liveEntries
        )
        XCTAssertEqual(builtLive.rows.count, 10)
        XCTAssertEqual(
            builtLive.rows.map(\.title),
            liveSpecs.map(\.title),
            "rsshub://sspai/index must render all 10 live route articles newest-first without unrelated columns"
        )

        // Verify #1 (社区速递 171) hydrated with its LibraryItemViewModel (preserving progress, blocks, favorite, cover).
        let firstHydrated = try XCTUnwrap(builtLive.rows[0].hydratedLibraryItem)
        XCTAssertEqual(firstHydrated.id, "lib-121510")
        XCTAssertEqual(firstHydrated.progressRatio, 0.45, accuracy: 0.001)
        XCTAssertEqual(firstHydrated.blocks.count, 2)
        XCTAssertTrue(firstHydrated.isFavorite)

        // Verify #4 (派早报) hydrated as LibraryItemViewModel.
        XCTAssertEqual(builtLive.rows[3].hydratedLibraryItem?.id, "lib-121507")

        // Verify #2 (App+1｜lil babel) & #3 (回顾 2026) render as preview entries with cover/inline thumbnail + D9 Referer.
        let secondPreview = try XCTUnwrap(builtLive.rows[1].previewFeedEntry)
        XCTAssertEqual(
            FeedDetailArticleListBuilder.resolvedPreviewThumbnailURL(for: secondPreview)?.absoluteString,
            "https://cdnfile.sspai.com/2026/12/22/cover-babel.jpg"
        )
        XCTAssertEqual(
            FeedDetailArticleListBuilder.previewImageRefererURL(for: secondPreview, fallbackFeedURL: sspaiTarget.feedURL)?.absoluteString,
            "https://sspai.com/"
        )

        let thirdPreview = try XCTUnwrap(builtLive.rows[2].previewFeedEntry)
        XCTAssertEqual(
            FeedDetailArticleListBuilder.resolvedPreviewThumbnailURL(for: thirdPreview)?.absoluteString,
            "https://cdnfile.sspai.com/2026/12/21/inline-2026.png",
            "Preview rows without coverImageURL must fall back to the first inline image block mediaRef"
        )

        // Verify ZERO unrelated authorless promo columns or private email newsletters appear.
        let renderedTitles = Set(builtLive.rows.map(\.title))
        for promo in ["逃离办公室", "内向的力量", "今夜无人入睡", "性感的脊椎", "职场生存手册", "少数派私人邮件通讯"] {
            XCTAssertFalse(renderedTitles.contains(promo), "Unexpected unrelated/private item in rsshub://sspai/index: \(promo)")
        }

        // 2. Offline / loading state (`previewEntries.isEmpty`): immediately shows matched library articles
        //    including real-author articles sorted newest-first, still excluding private Gmail newsletters.
        let builtOffline = FeedDetailArticleListBuilder.build(
            target: sspaiTarget,
            libraryItems: allLibraryItems,
            previewEntries: []
        )
        XCTAssertEqual(builtOffline.rows.first?.title, "社区速递 171")
        XCTAssertFalse(builtOffline.rows.map(\.title).contains("少数派私人邮件通讯"))
        XCTAssertTrue(builtOffline.rows.map(\.title).contains("派早报：系统更新与新品速览"))
    }

    func testFeedDetailUnifiedListForStandardHTTPPublicationMergesNewestLiveEntriesChronologicallyAboveOlderLibraryItems() throws {
        let base = Date(timeIntervalSince1970: 1_766_102_400)
        func day(_ offset: Double) -> Date { base.addingTimeInterval(offset * 86_400) }

        let target = FeedSubscriptionMatchTarget(
            sourceKind: .feed,
            feedURL: "https://www.theatlantic.com/feed/all/",
            siteDomain: "theatlantic.com",
            title: "The Atlantic"
        )

        let olderBrooks = LibraryItemViewModel(
            id: "atl-brooks",
            articleID: "art-brooks",
            sourceType: .web,
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/brooks/",
            sourceDomain: "theatlantic.com",
            title: "How Institutions Rebuild Trust",
            authors: ["David Brooks"],
            summary: "Brooks essay",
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
            publishedAt: day(0),
            savedAt: day(0),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )
        let ingestedLowrey = LibraryItemViewModel(
            id: "atl-lowrey",
            articleID: "art-lowrey",
            sourceType: .web,
            canonicalURL: "https://www.theatlantic.com/ideas/archive/2026/12/lowrey/",
            sourceDomain: "theatlantic.com",
            title: "The New Economics of Abundance",
            authors: ["Annie Lowrey"],
            summary: "Lowrey essay",
            state: .queue,
            queueOrder: 1,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 6,
            publishedAt: day(3),
            savedAt: day(3),
            progressLocatorID: nil,
            progressRatio: 0.3,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )

        let liveEntries = [
            RSSFeedEntry(
                title: "The Hidden World of Sensory Biology",
                link: "https://www.theatlantic.com/science/archive/2026/12/ed-yong/",
                summary: "Ed Yong essay",
                paragraphs: [],
                author: "Ed Yong",
                publishedAt: day(4),
                coverImageURL: "https://cdn.theatlantic.com/media/ed-yong.jpg",
                bodyCompleteness: .summaryOnly
            ),
            RSSFeedEntry(
                title: "The New Economics of Abundance",
                link: "https://theatlantic.com/ideas/archive/2026/12/lowrey/?utm_source=rss",
                summary: "Lowrey live copy",
                paragraphs: [],
                author: "Annie Lowrey",
                publishedAt: day(3),
                bodyCompleteness: .summaryOnly
            ),
        ]

        let built = FeedDetailArticleListBuilder.build(
            target: target,
            libraryItems: [olderBrooks, ingestedLowrey],
            previewEntries: liveEntries
        )

        // Merged into ONE deduplicated newest-first list: Dec 23 Ed Yong (preview) -> Dec 22 Lowrey (hydrated) -> Dec 19 Brooks (library).
        XCTAssertEqual(built.rows.map(\.title), [
            "The Hidden World of Sensory Biology",
            "The New Economics of Abundance",
            "How Institutions Rebuild Trust",
        ])
        XCTAssertNotNil(built.rows[0].previewFeedEntry)
        XCTAssertEqual(built.rows[1].hydratedLibraryItem?.id, "atl-lowrey")
        XCTAssertEqual(built.rows[2].hydratedLibraryItem?.id, "atl-brooks")
    }

    func testSubscriptionsViewUnreadCountAndLatestDateAccuratelyCountMultiAuthorArticlesWhileIsolatingWritersAndEmails() throws {
        let base = Date(timeIntervalSince1970: 1_766_102_400)
        func day(_ offset: Double) -> Date { base.addingTimeInterval(offset * 86_400) }

        let sspaiSub = FeedSubscriptionItem(
            id: "sub-sspai",
            feedURL: "rsshub://sspai/index",
            title: "少数派 sspai · 首页",
            siteDomain: "sspai.com",
            sourceKind: .feed
        )
        let davidAuthorID = AuthorIdentityMatcher.deterministicAuthorID(
            domain: "theatlantic.com",
            authorName: "David Brooks"
        )
        let davidWriterSub = FeedSubscriptionItem(
            id: "sub-david",
            feedURL: "https://www.theatlantic.com/author/david-brooks/feed/",
            title: "David Brooks",
            siteDomain: "theatlantic.com",
            sourceKind: .writer,
            authorID: davidAuthorID
        )

        func makeItem(
            id: String,
            url: String,
            domain: String,
            title: String,
            author: String,
            state: LibraryState = .inbox,
            progress: Double = 0,
            publishedAt: Date,
            authorID: String? = nil
        ) -> LibraryItemViewModel {
            LibraryItemViewModel(
                id: id,
                articleID: "art-\(id)",
                sourceType: .web,
                canonicalURL: url,
                sourceDomain: domain,
                title: title,
                authors: [author],
                summary: "Summary",
                state: state,
                queueOrder: 0,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "ready",
                estimatedMinutes: 5,
                publishedAt: publishedAt,
                savedAt: publishedAt,
                progressLocatorID: nil,
                progressRatio: progress,
                blocks: [],
                transcriptMetadata: nil,
                transcriptSegments: [],
                authorID: authorID,
                savedVia: .rss,
                bodyCompleteness: .full
            )
        }

        let latestSspaiDate = day(5)
        let items: [LibraryItemViewModel] = [
            // 4 unread multi-author sspai articles
            makeItem(id: "s1", url: "https://sspai.com/post/1", domain: "sspai.com", title: "社区速递 171", author: "Matrix机器人", publishedAt: latestSspaiDate),
            makeItem(id: "s2", url: "https://sspai.com/post/2", domain: "sspai.com", title: "App+1｜lil babel", author: "Ventuss", publishedAt: day(4)),
            makeItem(id: "s3", url: "https://sspai.com/post/3", domain: "sspai.com", title: "回顾 2026", author: "PiEgg", publishedAt: day(3)),
            makeItem(id: "s4", url: "https://sspai.com/post/4", domain: "sspai.com", title: "派早报", author: "少数派编辑部", state: .queue, progress: 0.4, publishedAt: day(2)),
            // 1 finished & 1 archived sspai article (should not inflate unread count)
            makeItem(id: "s5", url: "https://sspai.com/post/5", domain: "sspai.com", title: "派评", author: "manman", progress: 1.0, publishedAt: day(1)),
            makeItem(id: "s6", url: "https://sspai.com/post/6", domain: "sspai.com", title: "桌面改造", author: "大大大K", state: .archive, publishedAt: day(1)),
            // Private Gmail newsletter on sspai.com (must NOT be counted in public RSS feed!)
            makeItem(id: "gmail-999", url: "readerpod-mail://digest@sspai.com/999", domain: "sspai.com", title: "私人通讯", author: "少数派编辑部", publishedAt: day(9)),
            // Individual writer isolation check on theatlantic.com
            makeItem(id: "a1", url: "https://theatlantic.com/p/david", domain: "theatlantic.com", title: "David Essay", author: "David Brooks", publishedAt: day(3), authorID: davidAuthorID),
            makeItem(id: "a2", url: "https://theatlantic.com/p/derek", domain: "theatlantic.com", title: "Derek Essay", author: "Derek Thompson", publishedAt: day(6)),
        ]

        let metrics = SubscriptionsView.computeMetrics(for: [sspaiSub, davidWriterSub], items: items)

        let sspaiMetrics = try XCTUnwrap(metrics[sspaiSub.id])
        XCTAssertEqual(sspaiMetrics.unreadCount, 4, "Publication feed must count all 4 unread real-author articles instead of returning 0")
        XCTAssertEqual(sspaiMetrics.latestItemDate, latestSspaiDate, "Latest date must come from matched public articles and ignore private Gmail copy")

        let davidMetrics = try XCTUnwrap(metrics[davidWriterSub.id])
        XCTAssertEqual(davidMetrics.unreadCount, 1, "Writer subscription must strictly count only David Brooks and never Derek Thompson")
        XCTAssertEqual(davidMetrics.latestItemDate, day(3))
    }

    // MARK: - Spec 011 Phase 2 & Phase 4: Pure Cloud-Sync, Golden Multi-Author Conservation & Pro Manual Refresh

    private final class Spec011StubTransport: HTTPTransport, Sendable {
        typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

        private let handler: Handler
        private let recorded = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

        init(handler: @escaping Handler) {
            self.handler = handler
        }

        var requests: [URLRequest] {
            recorded.withLock { $0 }
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            recorded.withLock { $0.append(request) }
            return try handler(request)
        }
    }

    func testSyncFeedsFromCloudMakesZeroFeedsFetchCallsUpdatesServerHealthAndFailsClosedOfflineAndSignedOut() async throws {
        LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: true)
        defer { LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: nil) }

        let subUUID = "11111111-1111-1111-1111-111111111111"
        let sourceUUID = "22222222-2222-2222-2222-222222222222"
        let baseDate = Date(timeIntervalSince1970: 1_766_200_000)

        let subscriptionsJSON = """
        {
          "subscriptions": [
            {
              "id": "\(subUUID)",
              "feed_url": "rsshub://sspai/index",
              "title": "少数派",
              "status": "active",
              "last_error_code": null,
              "feed_source_id": "\(sourceUUID)",
              "site_url": "https://sspai.com",
              "route_kind": "rsshub",
              "poll_cadence_tier": "pro",
              "poll_interval_minutes": 120,
              "last_polled_at": "2026-12-22T18:00:00Z",
              "next_poll_at": "2026-12-22T20:00:00Z",
              "consecutive_failures": 0
            }
          ]
        }
        """

        let inboxJSON = """
        {
          "items": [
            {
              "id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1",
              "article_id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1",
              "state": "inbox",
              "queue_order": 0,
              "is_pinned": false,
              "is_favorite": false,
              "tags": ["cloud"],
              "note": "",
              "progress_locator_id": null,
              "progress_ratio": 0.0,
              "saved_via": "rss",
              "import_status": "ready",
              "saved_at": "2026-12-22T18:05:00Z",
              "article": {
                "id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb1",
                "source_type": "web",
                "canonical_url": "https://sspai.com/post/9001",
                "source_domain": "sspai.com",
                "title": "冷启动去重文章",
                "authors": ["Matrix机器人"],
                "published_at": "2026-12-22T17:50:00Z",
                "detected_language": "zh-Hans",
                "access_state": "public_full",
                "fallback_reason": null,
                "word_count": 1100,
                "duration_seconds": null,
                "content_version": 1
              }
            },
            {
              "id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2",
              "article_id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2",
              "state": "inbox",
              "queue_order": 0,
              "is_pinned": false,
              "is_favorite": false,
              "tags": [],
              "note": "",
              "progress_locator_id": null,
              "progress_ratio": 0.0,
              "saved_via": "rss",
              "import_status": "ready",
              "saved_at": "2026-12-22T18:06:00Z",
              "article": {
                "id": "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbb2",
                "source_type": "web",
                "canonical_url": "https://sspai.com/post/9002",
                "source_domain": "sspai.com",
                "title": "云端全新推送文章",
                "authors": ["Ventuss"],
                "published_at": "2026-12-22T18:00:00Z",
                "detected_language": "zh-Hans",
                "access_state": "public_full",
                "fallback_reason": null,
                "word_count": 950,
                "duration_seconds": null,
                "content_version": 1
              }
            }
          ],
          "next_cursor": null
        }
        """

        let transport = Spec011StubTransport { request in
            let path = request.url?.path ?? ""
            let body: String
            if path.hasSuffix("/feeds/subscriptions") {
                body = subscriptionsJSON
            } else if path.hasSuffix("/sync/pull") {
                body = #"{"resync_required":false,"min_valid_cursor":1,"next_cursor":1,"has_more":false,"changes":[]}"#
            } else if path.hasSuffix("/library/items") {
                body = inboxJSON
            } else {
                XCTFail("Unexpected endpoint called during pure cloud sync: \(request.httpMethod ?? "?") \(path)")
                body = "{}"
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(body.utf8), response)
        }

        let db = try ReaderPodDatabase.inMemory()
        let existingLocalColdSub = FeedSubscriptionItem(
            id: "local-cold-sub-1",
            feedURL: "rsshub://sspai/index",
            title: "少数派",
            siteDomain: "sspai.com",
            status: .error,
            lastErrorCode: "old_local_timeout",
            consecutiveFailures: 3,
            sourceKind: .feed
        )
        let localColdItem = LibraryItemViewModel(
            id: "rss-local-9001",
            articleID: "feed-local-9001",
            sourceType: .web,
            canonicalURL: "http://www.sspai.com/post/9001/?utm_source=rss",
            sourceDomain: "sspai.com",
            title: "冷启动去重文章",
            authors: ["Matrix机器人"],
            summary: "Local summary",
            state: .queue,
            queueOrder: 42,
            isPinned: true,
            isFavorite: true,
            tags: ["localtag"],
            note: "Local curated note",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 5,
            publishedAt: baseDate,
            savedAt: baseDate,
            progressLocatorID: "blk_v1_0003",
            progressRatio: 0.72,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .rss,
            bodyCompleteness: .full
        )

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [localColdItem],
            subscriptions: [existingLocalColdSub],
            apiBaseURL: nil
        )
        store.cloudFeedAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "valid-token"),
            transport: transport
        )

        // 1. Fail-closed when signed out (no admission override) -> 0 requests, lastFeedsCloudSyncedAt == nil.
        let signedOutAdded = await store.syncFeedsFromCloud(trigger: "test_signed_out")
        XCTAssertEqual(signedOutAdded, 0)
        XCTAssertNil(store.lastFeedsCloudSyncedAt)
        XCTAssertTrue(transport.requests.isEmpty)

        // 2. Fail-closed when offline -> 0 requests, zero mutation to status/consecutiveFailures.
        store.cloudFeedSessionAdmissionOverride = {
            CloudFeedSessionAdmission(userID: "user_spec011", isStillAdmitted: { true })
        }
        store.isOfflineMode = true
        let offlineAdded = await store.syncFeedsFromCloud(trigger: "test_offline")
        XCTAssertEqual(offlineAdded, 0)
        XCTAssertNil(store.lastFeedsCloudSyncedAt)
        XCTAssertEqual(store.subscriptions[0].status, .error)
        XCTAssertEqual(store.subscriptions[0].consecutiveFailures, 3)
        XCTAssertTrue(transport.requests.isEmpty)

        // 3. Online + admitted under feeds_cloud_sync_only == true -> 0 calls to /feeds/fetch,
        //    updates authoritative server health metadata, deduplicates cold item with 0 duplicates,
        //    preserves local curated state, and updates lastFeedsCloudSyncedAt.
        store.isOfflineMode = false
        let added = await store.syncFeedsFromCloud(trigger: "test_pull_to_refresh")
        XCTAssertEqual(added, 1, "Only post/9002 is brand new; post/9001 must merge into existing local item")
        XCTAssertNotNil(store.lastFeedsCloudSyncedAt)
        XCTAssertFalse(
            transport.requests.contains { ($0.url?.path ?? "").contains("/feeds/fetch") },
            "Pure cloud sync MUST make 0 calls to POST /v1/feeds/fetch"
        )
        XCTAssertTrue(transport.requests.contains { ($0.url?.path ?? "").hasSuffix("/feeds/subscriptions") })
        XCTAssertTrue(transport.requests.contains { ($0.url?.path ?? "").hasSuffix("/library/items") })

        // Verify authoritative server health metadata replaced stale local client error.
        XCTAssertEqual(store.subscriptions.count, 1)
        let syncedSub = store.subscriptions[0]
        XCTAssertEqual(syncedSub.id, subUUID)
        XCTAssertEqual(syncedSub.status, .active)
        XCTAssertNil(syncedSub.lastErrorCode)
        XCTAssertEqual(syncedSub.consecutiveFailures, 0)
        XCTAssertEqual(syncedSub.feedSourceID, sourceUUID)
        XCTAssertEqual(syncedSub.routeKind, .rsshub)
        XCTAssertEqual(syncedSub.pollCadenceTier, .pro)
        XCTAssertEqual(syncedSub.pollIntervalMinutes, 120)
        XCTAssertNotNil(syncedSub.lastPolledAt)
        XCTAssertNotNil(syncedSub.nextPollAt)

        // Verify 0 duplicates and preserved user state on merged post/9001.
        XCTAssertEqual(store.items.count, 2)
        let mergedItem = try XCTUnwrap(store.items.first { $0.id == "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1" })
        XCTAssertEqual(mergedItem.state, .queue)
        XCTAssertEqual(mergedItem.progressRatio, 0.72, accuracy: 0.001)
        XCTAssertEqual(mergedItem.progressLocatorID, "blk_v1_0003")
        XCTAssertEqual(mergedItem.note, "Local curated note")
        XCTAssertTrue(mergedItem.isFavorite)
        XCTAssertTrue(mergedItem.isPinned)
        XCTAssertEqual(Set(mergedItem.tags), Set(["localtag", "cloud"]))

        // Running syncFeedsFromCloud a second time remains idempotent (0 duplicates, 0 added).
        let secondAdded = await store.syncFeedsFromCloud(trigger: "test_second_pull")
        XCTAssertEqual(secondAdded, 0)
        XCTAssertEqual(store.items.count, 2)
    }

    func testGoldenMultiAuthorSspaiEndToEndConservationAcrossSyncFeedDetailAndSubscriptions() async throws {
        LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: true)
        defer { LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: nil) }

        let subUUID = "11111111-1111-1111-1111-111111111111"
        let sourceUUID = "22222222-2222-2222-2222-222222222222"
        let baseDate = Date(timeIntervalSince1970: 1_766_200_000)

        // 10 multi-author sspai entries across 6 distinct real authors.
        let goldenEntries: [(index: Int, title: String, author: String)] = [
            (1, "社区速递 171｜苹果生态效率指南", "Matrix机器人"),
            (2, "App+1｜lil babel 跨语种阅读笔记", "Ventuss"),
            (3, "年度回顾 2026｜工作流与设备演进", "PiEgg"),
            (4, "派早报｜开源阅读器生态新进展", "少数派编辑部"),
            (5, "派评｜近期值得关注的十款独立工具", "manman"),
            (6, "桌面改造计划｜极简双屏阅读角落", "大大大K"),
            (7, "社区速递 172｜RSS 订阅源整理方法", "Matrix机器人"),
            (8, "App+1｜本地优先知识库设计拆解", "Ventuss"),
            (9, "深度体验｜墨水屏与平板协同阅读", "PiEgg"),
            (10, "派早报｜年末效率应用盘点", "少数派编辑部")
        ]
        let expectedAuthors = Set(goldenEntries.map(\.author))
        XCTAssertEqual(expectedAuthors.count, 6)

        let isoFormatter = ISO8601DateFormatter()
        let libraryItemDTOs: [LibraryItemDTO] = goldenEntries.map { entry in
            // Newest-first: entry 10 is newest (base + 10h), entry 1 is oldest (base + 1h).
            let pubDate = baseDate.addingTimeInterval(TimeInterval(entry.index * 3600))
            return LibraryItemDTO(
                id: "10000000-0000-0000-0000-0000000000\(String(format: "%02d", entry.index))",
                articleID: "20000000-0000-0000-0000-0000000000\(String(format: "%02d", entry.index))",
                state: .inbox,
                queueOrder: 0,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                progressLocatorID: nil,
                progressRatio: 0.0,
                savedVia: .rss,
                importStatus: .ready,
                savedAt: pubDate,
                article: ArticleSummaryDTO(
                    id: "20000000-0000-0000-0000-0000000000\(String(format: "%02d", entry.index))",
                    sourceType: .web,
                    canonicalURL: "https://sspai.com/post/\(120_000 + entry.index)",
                    sourceDomain: "sspai.com",
                    title: entry.title,
                    authors: [entry.author],
                    publishedAt: pubDate,
                    detectedLanguage: "zh-Hans",
                    accessState: .publicFull,
                    wordCount: 1400,
                    contentVersion: 1
                )
            )
        }

        let cloudAttributedRows: [FeedSubscriptionArticleDTO] = libraryItemDTOs.map { dto in
            FeedSubscriptionArticleDTO(
                article: dto.article,
                feedSourceID: sourceUUID,
                publishedAt: dto.article.publishedAt,
                discoveredAt: dto.savedAt,
                libraryItemID: dto.id,
                state: .inbox,
                importStatus: .ready,
                savedAt: dto.savedAt,
                isCompleted: false
            )
        }

        let subsResponse = FeedSubscriptionListResponseDTO(subscriptions: [
            FeedSubscriptionDTO(
                id: subUUID,
                feedURL: "rsshub://sspai/index",
                title: "少数派",
                status: .active,
                feedSourceID: sourceUUID,
                siteURL: "https://sspai.com",
                routeKind: .rsshub,
                pollCadenceTier: .pro,
                pollIntervalMinutes: 120,
                lastPolledAt: baseDate.addingTimeInterval(37_000),
                nextPollAt: baseDate.addingTimeInterval(44_200),
                consecutiveFailures: 0
            )
        ])
        let itemsResponse = LibraryItemListResponseDTO(items: libraryItemDTOs, nextCursor: nil)
        let articlesResponse = FeedSubscriptionArticlesResponseDTO(
            subscriptionID: subUUID,
            feedSourceID: sourceUUID,
            feedURL: "rsshub://sspai/index",
            title: "少数派",
            articles: cloudAttributedRows
        )

        let encoder = ReaderPodAPIClient.makeEncoder()
        let subsData = try encoder.encode(subsResponse)
        let itemsData = try encoder.encode(itemsResponse)
        let articlesData = try encoder.encode(articlesResponse)

        let transport = Spec011StubTransport { request in
            let path = request.url?.path ?? ""
            let payload: Data
            if path.hasSuffix("/feeds/subscriptions/\(subUUID)/articles") {
                payload = articlesData
            } else if path.hasSuffix("/feeds/subscriptions") {
                payload = subsData
            } else if path.hasSuffix("/sync/pull") {
                payload = Data(#"{"resync_required":false,"min_valid_cursor":1,"next_cursor":10,"has_more":false,"changes":[]}"#.utf8)
            } else if path.hasSuffix("/library/items") {
                payload = itemsData
            } else {
                XCTFail("Unexpected path: \(path)")
                payload = Data("{}".utf8)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (payload, response)
        }

        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil)
        store.cloudFeedAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "valid-token"),
            transport: transport
        )
        store.cloudFeedSessionAdmissionOverride = {
            CloudFeedSessionAdmission(userID: "user_sspai_golden", isStillAdmitted: { true })
        }

        // 1. Run pure cloud sync twice to confirm 10/10 conservation & 0 duplicates.
        let firstAdded = await store.syncFeedsFromCloud(trigger: "golden_first_sync")
        XCTAssertEqual(firstAdded, 10)
        XCTAssertEqual(store.items.count, 10)
        let repeatAdded = await store.syncFeedsFromCloud(trigger: "golden_repeat_sync")
        XCTAssertEqual(repeatAdded, 0)
        XCTAssertEqual(store.items.count, 10)

        let sspaiSub = try XCTUnwrap(store.subscriptions.first { $0.id == subUUID })

        // 2. Fetch strong Folo/Sip server-attributed FeedDetailView list and verify 10/10 exact parity.
        let attributed = try await store.fetchCloudFeedSubscriptionArticles(subscriptionID: sspaiSub.id, limit: 50)
        let target = FeedSubscriptionMatchTarget(subscription: sspaiSub)
        let built = FeedDetailCloudArticlesConverter.buildUnifiedList(
            target: target,
            libraryItems: store.items,
            cloudArticles: attributed.articles
        )

        XCTAssertEqual(built.rows.count, 10, "FeedDetailView must conserve all 10/10 multi-author sspai articles")
        XCTAssertEqual(built.matchedLibraryItems.count, 10, "All 10 articles must hydrate to their local library items")
        XCTAssertEqual(Set(built.rows.map(\.id)).count, 10, "Zero duplicate rows")

        // Newest-first order check (entry 10 -> entry 1).
        for idx in 0..<(built.rows.count - 1) {
            XCTAssertGreaterThanOrEqual(
                built.rows[idx].sortDate,
                built.rows[idx + 1].sortDate,
                "Rows must be strictly newest-first"
            )
        }
        XCTAssertEqual(built.rows.first?.title, goldenEntries.last?.title)
        XCTAssertEqual(built.rows.last?.title, goldenEntries.first?.title)

        // All 6 distinct authors preserved verbatim (0 lost authors).
        let preservedAuthors = Set(built.matchedLibraryItems.flatMap(\.authors))
        XCTAssertEqual(preservedAuthors, expectedAuthors)

        // 3. SubscriptionsView metrics must report unreadCount == 10 and latest date == entry 10.
        let metrics = SubscriptionsView.computeMetrics(for: [sspaiSub], items: store.items)
        let sspaiMetrics = try XCTUnwrap(metrics[sspaiSub.id])
        XCTAssertEqual(sspaiMetrics.unreadCount, 10)
        XCTAssertEqual(
            isoFormatter.string(from: try XCTUnwrap(sspaiMetrics.latestItemDate)),
            isoFormatter.string(from: baseDate.addingTimeInterval(10 * 3600))
        )
    }

    func testProManualFeedRefreshCooldownAndRetryAfterHandling() async throws {
        let subUUID = "11111111-1111-1111-1111-111111111111"
        let now = Date(timeIntervalSince1970: 1_766_200_000)
        let futureCooldown = now.addingTimeInterval(840) // 14 minutes

        // Verify pure cooldown state formatting and expiration boundary.
        XCTAssertTrue(CloudFeedSyncCopy.isInCooldown(nextAllowedAt: futureCooldown, now: now))
        XCTAssertEqual(CloudFeedSyncCopy.remainingCooldownSeconds(nextAllowedAt: futureCooldown, now: now), 840)
        XCTAssertNotNil(CloudFeedSyncCopy.manualRefreshCooldownLabel(nextAllowedAt: futureCooldown, now: now))
        XCTAssertFalse(CloudFeedSyncCopy.isInCooldown(nextAllowedAt: now.addingTimeInterval(-1), now: now))
        XCTAssertNil(CloudFeedSyncCopy.manualRefreshCooldownLabel(nextAllowedAt: now.addingTimeInterval(-1), now: now))

        // Verify store.triggerManualFeedRefresh decodes 429 RATE_LIMITED + Retry-After cleanly.
        let isoNext = ISO8601DateFormatter().string(from: futureCooldown)
        let transport = Spec011StubTransport { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 429,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "application/json",
                    "Retry-After": "840"
                ]
            )!
            let body = """
            {"code":"RATE_LIMITED","message":"Cooldown active","retry_after_seconds":840,"next_allowed_at":"\(isoNext)"}
            """
            return (Data(body.utf8), response)
        }

        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.cloudFeedAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "valid-token"),
            transport: transport
        )
        store.cloudFeedSessionAdmissionOverride = {
            CloudFeedSessionAdmission(userID: "user_pro", isStillAdmitted: { true })
        }

        let outcome = try await store.triggerManualFeedRefresh(subscriptionID: subUUID)
        guard case .rateLimited(let retryAfter, let nextAllowed, _) = outcome else {
            XCTFail("Expected .rateLimited, got \(outcome)")
            return
        }
        XCTAssertEqual(retryAfter, 840)
        XCTAssertNotNil(nextAllowed)
        XCTAssertTrue(CloudFeedSyncCopy.isInCooldown(nextAllowedAt: nextAllowed, now: now))
        XCTAssertEqual(CloudFeedSyncCopy.timelineTickInterval(nextAllowedAt: nextAllowed, now: now), 1.0)
        XCTAssertEqual(CloudFeedSyncCopy.timelineTickInterval(nextAllowedAt: now.addingTimeInterval(-1), now: now), 30.0)
    }

    func testSyncPullCursorColdStartBootstrapMultiPageHasMoreDrainAndResyncRecovery() async throws {
        LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: true)
        defer { LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: nil) }

        let encoder = ReaderPodAPIClient.makeEncoder()
        let emptySubsData = try encoder.encode(FeedSubscriptionListResponseDTO(subscriptions: []))
        let baseDate = Date(timeIntervalSince1970: 1_766_200_000)

        func makeInboxPayload(articleNum: Int) throws -> Data {
            let item = LibraryItemDTO(
                id: "30000000-0000-0000-0000-0000000000\(String(format: "%02d", articleNum))",
                articleID: "40000000-0000-0000-0000-0000000000\(String(format: "%02d", articleNum))",
                state: .inbox,
                queueOrder: 0,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                progressLocatorID: nil,
                progressRatio: 0,
                savedVia: .rss,
                importStatus: .ready,
                savedAt: baseDate,
                article: ArticleSummaryDTO(
                    id: "40000000-0000-0000-0000-0000000000\(String(format: "%02d", articleNum))",
                    sourceType: .web,
                    canonicalURL: "https://sspai.com/post/cursor-\(articleNum)",
                    sourceDomain: "sspai.com",
                    title: "Cursor Sync Article \(articleNum)",
                    authors: ["Matrix机器人"],
                    publishedAt: baseDate,
                    detectedLanguage: "zh-Hans",
                    accessState: .publicFull,
                    wordCount: 900,
                    contentVersion: 1
                )
            )
            return try encoder.encode(LibraryItemListResponseDTO(items: [item], nextCursor: nil))
        }

        // Scenario state:
        // Phase 1 (Cold start): cursor=0 -> next_cursor=10, has_more=false; inbox returns article 1 -> persists cursor 10.
        // Phase 2 (No-op warm pull): cursor=10 -> empty changes, has_more=false -> 0 calls to /library/items!
        // Phase 3 (Multi-page hasMore): cursor=10 -> page1 (highlight only, next_cursor=11, has_more=true),
        //          page2 (library_item, next_cursor=12, has_more=false) -> fetches inbox (article 2), persists cursor 12!
        // Phase 4 (resyncRequired recovery): stale cursor=2 (< min_valid=50) -> resync_required=true, next_cursor=2;
        //          client resets to cursor=0 -> drains to next_cursor=55 -> fetches inbox (article 3), persists cursor 55!
        let scenario = OSAllocatedUnfairLock<Int>(initialState: 1)
        let inboxData1 = try makeInboxPayload(articleNum: 1)
        let inboxData2 = try makeInboxPayload(articleNum: 2)
        let inboxData3 = try makeInboxPayload(articleNum: 3)

        let transport = Spec011StubTransport { request in
            let path = request.url?.path ?? ""
            let phase = scenario.withLock { $0 }
            let queryItems = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursorParam = Int64(queryItems.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0

            let payload: Data
            if path.hasSuffix("/feeds/subscriptions") {
                payload = emptySubsData
            } else if path.hasSuffix("/sync/pull") {
                let pullResp: SyncPullResponseDTO
                switch phase {
                case 1:
                    pullResp = SyncPullResponseDTO(
                        resyncRequired: false,
                        minValidCursor: 1,
                        nextCursor: 10,
                        hasMore: false,
                        changes: []
                    )
                case 2:
                    pullResp = SyncPullResponseDTO(
                        resyncRequired: false,
                        minValidCursor: 1,
                        nextCursor: 10,
                        hasMore: false,
                        changes: []
                    )
                case 3:
                    if cursorParam == 10 {
                        pullResp = SyncPullResponseDTO(
                            resyncRequired: false,
                            minValidCursor: 1,
                            nextCursor: 11,
                            hasMore: true,
                            changes: [
                                SyncPullChangeDTO(
                                    seq: 11,
                                    entityType: .highlight,
                                    entityID: "hl-11",
                                    operation: .upsert,
                                    entityVersion: 1,
                                    originDeviceID: "other-device"
                                )
                            ]
                        )
                    } else {
                        pullResp = SyncPullResponseDTO(
                            resyncRequired: false,
                            minValidCursor: 1,
                            nextCursor: 12,
                            hasMore: false,
                            changes: [
                                SyncPullChangeDTO(
                                    seq: 12,
                                    entityType: .libraryItem,
                                    entityID: "item-12",
                                    operation: .upsert,
                                    entityVersion: 1,
                                    originDeviceID: "cloud-rss-poller"
                                )
                            ]
                        )
                    }
                default:
                    if cursorParam > 0 && cursorParam < 50 {
                        pullResp = SyncPullResponseDTO(
                            resyncRequired: true,
                            minValidCursor: 50,
                            nextCursor: cursorParam,
                            hasMore: false,
                            changes: []
                        )
                    } else {
                        pullResp = SyncPullResponseDTO(
                            resyncRequired: false,
                            minValidCursor: 50,
                            nextCursor: 55,
                            hasMore: false,
                            changes: [
                                SyncPullChangeDTO(
                                    seq: 55,
                                    entityType: .libraryItem,
                                    entityID: "item-55",
                                    operation: .upsert,
                                    entityVersion: 1,
                                    originDeviceID: "cloud-rss-poller"
                                )
                            ]
                        )
                    }
                }
                payload = try encoder.encode(pullResp)
            } else if path.hasSuffix("/library/items") {
                switch phase {
                case 1: payload = inboxData1
                case 3: payload = inboxData2
                default: payload = inboxData3
                }
            } else {
                XCTFail("Unexpected endpoint: \(path)")
                payload = Data("{}".utf8)
            }

            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (payload, resp)
        }

        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil)
        store.cloudFeedAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "valid-token"),
            transport: transport
        )
        store.cloudFeedSessionAdmissionOverride = {
            CloudFeedSessionAdmission(userID: "user_cursor", isStillAdmitted: { true })
        }

        // Phase 1: Cold start bootstraps cursor to 10 and fetches initial inbox item.
        let r1 = await store.syncFeedsFromCloudDetailed(trigger: "cold_start")
        XCTAssertTrue(r1.succeeded)
        XCTAssertEqual(r1.newItemsCount, 1)
        XCTAssertEqual(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID)?.lastSyncedCursor, 10)
        let inboxCallsAfterPhase1 = transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/library/items") }.count
        XCTAssertEqual(inboxCallsAfterPhase1, 1)

        // Phase 2: Warm pull with 0 changes skips /library/items completely.
        scenario.withLock { $0 = 2 }
        let r2 = await store.syncFeedsFromCloudDetailed(trigger: "warm_noop")
        XCTAssertTrue(r2.succeeded)
        XCTAssertEqual(r2.newItemsCount, 0)
        let inboxCallsAfterPhase2 = transport.requests.filter { ($0.url?.path ?? "").hasSuffix("/library/items") }.count
        XCTAssertEqual(inboxCallsAfterPhase2, 1, "Unchanged /v1/sync/pull must skip re-paginating /v1/library/items")

        // Phase 3: Multi-page hasMore drain finds library_item delta on page 2 and advances cursor to 12.
        scenario.withLock { $0 = 3 }
        let r3 = await store.syncFeedsFromCloudDetailed(trigger: "has_more_drain")
        XCTAssertTrue(r3.succeeded)
        XCTAssertEqual(r3.newItemsCount, 1)
        XCTAssertEqual(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID)?.lastSyncedCursor, 12)
        XCTAssertEqual(store.items.count, 2)

        // Phase 4: Stale cursor (< min_valid_cursor=50) triggers resyncRequired -> resets to cursor=0 -> converges to 55.
        try db.saveSyncCursor(
            LocalSyncCursorRecord(id: ReaderPodAppStore.articleCorrectionSyncCursorID, deviceID: "ios-test-device-1234", lastSyncedCursor: 2, minValidCursor: 1)
        )
        scenario.withLock { $0 = 4 }
        let r4 = await store.syncFeedsFromCloudDetailed(trigger: "resync_recovery")
        XCTAssertTrue(r4.succeeded)
        XCTAssertEqual(r4.newItemsCount, 1)
        let recovered = try XCTUnwrap(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID))
        XCTAssertEqual(recovered.lastSyncedCursor, 55, "Cursor must advance past min_valid_cursor instead of looping on stale cursor")
        XCTAssertEqual(recovered.minValidCursor, 50)
        XCTAssertFalse(recovered.resyncRequired)
    }

    func testSyncFeedsFromCloudDetailedReportsFailureAndNeverAdvancesLastSyncedAtOnInboxFailure() async throws {
        LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: true)
        defer { LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: nil) }

        let encoder = ReaderPodAPIClient.makeEncoder()
        let subsData = try encoder.encode(FeedSubscriptionListResponseDTO(subscriptions: []))
        let pullData = try encoder.encode(
            SyncPullResponseDTO(
                resyncRequired: false,
                minValidCursor: 1,
                nextCursor: 99,
                hasMore: false,
                changes: [
                    SyncPullChangeDTO(
                        seq: 99,
                        entityType: .libraryItem,
                        entityID: "item-99",
                        operation: .upsert,
                        entityVersion: 1,
                        originDeviceID: "cloud-rss-poller"
                    )
                ]
            )
        )

        // Subscriptions succeeds (200) and /sync/pull succeeds (200), but /library/items fails (500).
        let transport = Spec011StubTransport { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/feeds/subscriptions") {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (subsData, resp)
            }
            if path.hasSuffix("/sync/pull") {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (pullData, resp)
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"code":"internal_error","message":"boom"}"#.utf8), resp)
        }

        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil)
        store.cloudFeedAPIClientOverride = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "valid-token"),
            transport: transport
        )
        store.cloudFeedSessionAdmissionOverride = {
            CloudFeedSessionAdmission(userID: "user_fail", isStillAdmitted: { true })
        }

        let outcome = await store.syncFeedsFromCloudDetailed(trigger: "inbox_500")
        XCTAssertTrue(outcome.subscriptionsSucceeded)
        XCTAssertFalse(outcome.inboxSucceeded)
        XCTAssertFalse(outcome.succeeded)
        XCTAssertTrue(outcome.failed, "Partial inbox failure must report failed so UI never claims 'Up to date'")
        XCTAssertNil(store.lastFeedsCloudSyncedAt, "lastFeedsCloudSyncedAt MUST NOT advance when inbox fetch fails")
        XCTAssertNil(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID), "Sync cursor MUST NOT be persisted when inbox fetch fails")
    }

    func testApprovedCorrectionReplaysAcrossLegacyCursorAndWaitsForClosedReaderAndStoredBody() async throws {
        LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: true)
        defer { LiveServicesManager.setFeatureFlagOverride(.feedsCloudSyncOnly, value: nil) }
        let itemID = "30000000-0000-0000-0000-000000000091"
        let articleID = "40000000-0000-0000-0000-000000000091"
        let originalBlock = ContentBlock(locatorID: "retained-anchor", position: 0, blockType: "paragraph",
                                         plainText: "Original retained readable paragraph.")
        let newBlock = ContentBlock(locatorID: "approved-addition", position: 1, blockType: "paragraph",
                                    plainText: "Reviewed correction adds previously missing information.")
        func dto(_ version: Int) -> LibraryItemDTO {
            LibraryItemDTO(id: itemID, articleID: articleID, state: .queue, isFavorite: true,
                           tags: ["keep"], note: "Keep note", progressLocatorID: originalBlock.locatorID,
                           progressRatio: 0.4, savedVia: .manual, importStatus: .ready,
                           article: ArticleSummaryDTO(id: articleID, sourceType: .web,
                            canonicalURL: "https://example.test/approved", sourceDomain: "example.test",
                            title: "Reviewed example", accessState: .publicFull, contentVersion: version))
        }
        let db = try ReaderPodDatabase.inMemory()
        // Use the same typed, atomically persisted row/body owner as ordinary
        // library hydration, not a fabricated view-model completeness flag.
        let initialRecord = LocalLibraryRecord(from: dto(1), cachedContentText: originalBlock.plainText)
        try db.saveLibraryEdition(initialRecord, blocks: [originalBlock], document: nil)
        XCTAssertEqual(try db.fetchItem(id: itemID)?.contentVersion, 1)
        XCTAssertEqual(try db.fetchItem(id: itemID)?.bodyCompleteness, BodyCompleteness.full.rawValue)
        XCTAssertEqual(try db.fetchContentBlocks(articleID: articleID), [originalBlock])
        // An older binary already advanced its opaque singleton cursor past
        // the correction; the upgraded consumer must replay the retained hint.
        try db.saveSyncCursor(LocalSyncCursorRecord(id: "singleton", deviceID: "ios-legacy-fixture",
                                                   lastSyncedCursor: 99))
        let store = ReaderPodAppStore(database: db, seedItems: [], apiBaseURL: nil,
                                      overrideOnboardingCompleted: true)
        let installed = try XCTUnwrap(store.item(for: itemID))
        XCTAssertEqual(installed.bodyCompleteness, .full)
        XCTAssertEqual(installed.contentVersion, 1)
        XCTAssertEqual(installed.blocks, [originalBlock])
        let encoder = ReaderPodAPIClient.makeEncoder()
        let subs = try encoder.encode(FeedSubscriptionListResponseDTO(subscriptions: []))
        let updatedInbox = try encoder.encode(LibraryItemListResponseDTO(items: [dto(2)], nextCursor: nil))
        let metadata = try encoder.encode(dto(2))
        let corrected = try encoder.encode(ArticleContentPayload(articleID: articleID, contentVersion: 2,
                                                                 detectedLanguage: "en", blocks: [originalBlock, newBlock]))
        let earlier = SyncPullChangeDTO(seq: 7, entityType: .highlight, entityID: UUID().uuidString,
                                       operation: .upsert, entityVersion: 1, originDeviceID: "other-device")
        let hint = SyncPullChangeDTO(seq: 9, entityType: .libraryItem, entityID: itemID,
                                    operation: .upsert, entityVersion: 1, originDeviceID: SyncPullChangeDTO.correctionOrigin,
                                    approvedCorrection: ApprovedArticleCorrectionHint(articleID: articleID, contentVersion: 2))
        let phase = OSAllocatedUnfairLock<Int>(initialState: 1)
        let transport = Spec011StubTransport { request in
            let path = request.url?.path ?? ""
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = Int64(query.first(where: { $0.name == "cursor" })?.value ?? "0") ?? 0
            let value: Data
            var status = 200
            switch path {
            case "/v1/feeds/subscriptions": value = subs
            case "/v1/sync/pull":
                XCTAssertEqual(query.first(where: { $0.name == "article_corrections" })?.value, "true")
                let changes = cursor >= 9 ? [] : (cursor >= 7 ? [hint] : [earlier, hint])
                value = try encoder.encode(SyncPullResponseDTO(resyncRequired: false, minValidCursor: 0,
                                                               nextCursor: 9, hasMore: false, changes: changes))
            case "/v1/library/items": value = updatedInbox
            case "/v1/library/items/"+itemID: value = metadata
            case "/v1/library/items/"+itemID+"/content":
                if phase.withLock({ $0 }) == 2 { status = 503; value = Data("{}".utf8) }
                else { value = corrected }
            default: XCTFail("Unexpected endpoint"); value = Data("{}".utf8); status = 404
            }
            return (value, HTTPURLResponse(url: request.url!, statusCode: status,
                                          httpVersion: nil, headerFields: nil)!)
        }
        store.cloudFeedAPIClientOverride = ReaderPodAPIClient(baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "fixture-token"), transport: transport)
        store.cloudFeedSessionAdmissionOverride = {
            CloudFeedSessionAdmission(userID: "fixture-owner", isStillAdmitted: { true })
        }
        store.selectedArticleID = itemID
        // The actual startup library metadata merge cannot initiate an eager
        // stored-body request or stamp the old accepted text with v2.
        var eager: [LibraryItemDTO] = []
        _ = store.applyFetchedCloudLibraryDTOs([dto(2)], dtosNeedingBackgroundContent: &eager)
        XCTAssertTrue(eager.isEmpty)
        XCTAssertEqual(store.item(for: itemID)?.contentVersion, 1)
        XCTAssertEqual(store.item(for: itemID)?.blocks, [originalBlock])
        // The actual no-spinner lifecycle owner used by startup/foreground.
        let startup = await store.syncCloudInboxAutomatically()
        XCTAssertTrue(startup)
        XCTAssertFalse(store.isRefreshingFeeds)
        XCTAssertEqual(store.item(for: itemID)?.contentVersion, 1)
        XCTAssertEqual(try db.fetchItem(id: itemID)?.contentVersion, 1)
        XCTAssertEqual(try db.fetchContentBlocks(articleID: articleID), [originalBlock])
        XCTAssertEqual(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID)?.lastSyncedCursor, 7)
        XCTAssertEqual(try db.fetchSyncCursor()?.lastSyncedCursor, 99, "Old binary's cursor remains separate")
        XCTAssertFalse(transport.requests.contains { $0.url?.path == "/v1/library/items/"+itemID+"/content" })

        store.selectedArticleID = nil
        phase.withLock { $0 = 2 }
        // The root Reader-close callback enters the same owner only after
        // the known deferred hint; a stored GET failure still retains it.
        let closed = await store.syncCloudInboxAutomatically(afterReaderClose: true)
        XCTAssertTrue(closed)
        XCTAssertEqual(store.item(for: itemID)?.contentVersion, 1)
        XCTAssertEqual(try db.fetchItem(id: itemID)?.contentVersion, 1)
        XCTAssertEqual(try db.fetchContentBlocks(articleID: articleID), [originalBlock])
        XCTAssertEqual(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID)?.lastSyncedCursor, 7)

        phase.withLock { $0 = 3 }
        let resumed = await store.syncCloudInboxAutomatically()
        XCTAssertTrue(resumed)
        XCTAssertEqual(store.item(for: itemID)?.contentVersion, 2)
        XCTAssertEqual(store.item(for: itemID)?.blocks, [originalBlock, newBlock])
        XCTAssertEqual(store.item(for: itemID)?.note, "Keep note")
        XCTAssertEqual(store.item(for: itemID)?.progressLocatorID, originalBlock.locatorID)
        let persisted = try XCTUnwrap(db.fetchItem(id: itemID))
        XCTAssertEqual(persisted.contentVersion, 2)
        XCTAssertEqual(persisted.note, "Keep note")
        XCTAssertEqual(persisted.progressLocatorID, originalBlock.locatorID)
        XCTAssertEqual(try db.fetchContentBlocks(articleID: articleID), [originalBlock, newBlock])
        XCTAssertEqual(try db.fetchSyncCursor(id: ReaderPodAppStore.articleCorrectionSyncCursorID)?.lastSyncedCursor, 9)
        let requests = transport.requests.filter { $0.url?.path == "/v1/library/items/"+itemID+"/content" }.count
        let unnecessary = await store.syncCloudInboxAutomatically(afterReaderClose: true)
        XCTAssertFalse(unnecessary, "Close without a pending correction makes no request")
        let replayed = await store.syncCloudInboxAutomatically()
        XCTAssertTrue(replayed)
        XCTAssertFalse(transport.requests.contains { $0.url?.path == "/v1/feeds/subscriptions" })
        XCTAssertEqual(transport.requests.filter { $0.url?.path == "/v1/library/items/"+itemID+"/content" }.count, requests)
        XCTAssertFalse(transport.requests.contains { $0.url?.path.contains("extract") == true })
    }

}

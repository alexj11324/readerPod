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
}

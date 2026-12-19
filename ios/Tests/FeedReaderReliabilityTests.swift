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

    func testBestAvailableMemoryImageReusesInlineCacheForLightboxResolution() throws {
        let probeURL = try XCTUnwrap(URL(string: "https://images.example.com/chart-\(UUID().uuidString).png"))
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 10))
        let inlineImage = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 20, height: 10))
        }
        RemoteImageCache.shared.seedMemoryCache(
            inlineImage,
            for: probeURL,
            maxPixelSize: RemoteImageCache.defaultMaxPixelSize
        )

        // Exact 2400px lookup stays nil so HD upgrade still runs,
        // while bestAvailableMemoryImage returns the 1600px preview on Frame 0.
        XCTAssertNil(RemoteImageCache.shared.memoryImage(for: probeURL, maxPixelSize: 2400))
        XCTAssertNotNil(RemoteImageCache.shared.bestAvailableMemoryImage(for: probeURL, maxPixelSize: 2400))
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
        let fittedLandscape = ZoomableImageMath.aspectFitSize(
            imageSize: CGSize(width: 2000, height: 1000),
            containerSize: CGSize(width: 390, height: 844)
        )
        XCTAssertEqual(fittedLandscape.width, 390)
        XCTAssertEqual(fittedLandscape.height, 195)

        let zoomRect = ZoomableImageMath.zoomRect(
            forScale: 2.0,
            center: CGPoint(x: 150, y: 100),
            in: CGSize(width: 400, height: 800)
        )
        XCTAssertEqual(zoomRect.width, 200, accuracy: 0.01)
        XCTAssertEqual(zoomRect.height, 400, accuracy: 0.01)
        XCTAssertEqual(zoomRect.midX, 150, accuracy: 0.01)
        XCTAssertEqual(zoomRect.midY, 100, accuracy: 0.01)

        XCTAssertFalse(ZoomableImageMath.shouldDismiss(translationY: 40, velocityY: 120))
        XCTAssertTrue(ZoomableImageMath.shouldDismiss(translationY: 120, velocityY: 50))
        XCTAssertTrue(ZoomableImageMath.shouldDismiss(translationY: -25, velocityY: -720))
        XCTAssertEqual(ZoomableImageMath.backdropOpacity(forDragOffsetY: 0), 1.0, accuracy: 0.001)
        XCTAssertLessThan(ZoomableImageMath.backdropOpacity(forDragOffsetY: 200), 0.7)
        XCTAssertEqual(ZoomableImageMath.dismissDragScale(forDragOffsetY: 0), 1.0, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(ZoomableImageMath.dismissDragScale(forDragOffsetY: 1000), 0.86)
    }
}

import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Issue #49 Feed, Body Completeness & Signal-Driven Image Referer Policy")
struct FeedAndBodyReliabilityTests {
    @Test("Truncated sspai summary and truncated content:encoded are NEVER classified as full")
    func truncatedFeedEntriesNeverClassifyFull() {
        // Real sspai.com/feed pattern: truncated description ending with ...查看全文 and nil content_html
        let sspaiCompleteness = BodyCompletenessPolicy.classifyFeedEntry(
            contentHTML: nil,
            contentText: nil,
            summaryText: "在近期举行的一场AppleatWork活动上，咖啡品牌三顿半向我们讲起了一件看似简单的事...查看全文"
        )
        #expect(sspaiCompleteness == .summaryOnly)
        #expect(sspaiCompleteness.isVerifiedFull == false)

        // Long content:encoded that still ends with '... Read more' link MUST NOT be marked full
        let longTeaser = String(repeating: "This preview text looks long enough by byte count. ", count: 6)
        let truncatedContent = BodyCompletenessPolicy.classifyFeedEntry(
            contentHTML: "<p>\(longTeaser)<a href=\"https://example.com/post\">Read more</a></p>",
            contentText: "\(longTeaser)Read more",
            summaryText: "Short teaser"
        )
        #expect(truncatedContent != .full)
        #expect(truncatedContent == .partial)

        // Clean full essay in content:encoded without truncation signals -> .full
        let fullEssay = "Distributed systems rely on idempotent ingestion pipelines, durable object storage, and strict body completeness separation so clients never mistake truncated RSS teasers for complete long-form articles."
        let fullCompleteness = BodyCompletenessPolicy.classifyFeedEntry(
            contentHTML: "<p>\(fullEssay)</p>",
            contentText: fullEssay,
            summaryText: "Short teaser."
        )
        #expect(fullCompleteness == .full)
        #expect(fullCompleteness.isVerifiedFull == true)
    }

    @Test("RSS 2.0 description promotion matches Edge & Django 3-stack thresholds and tag list")
    func rssDescriptionPromotionMatchesCrossStackPolicy() {
        let mediumText = String(repeating: "A", count: 140)
        let longText = String(repeating: "B", count: 250)

        // >= 240 chars without truncation promotes cleanly
        #expect(
            BodyCompletenessPolicy.shouldPromoteRSSDescription(
                summaryHTML: "<div>\(longText)</div>",
                summaryText: longText
            ) == true
        )

        // 120..<240 chars with >= 2 canonical block/image tags promotes
        #expect(
            BodyCompletenessPolicy.shouldPromoteRSSDescription(
                summaryHTML: "<p>\(mediumText)</p><p>Second block.</p>",
                summaryText: "\(mediumText) Second block."
            ) == true
        )

        // Single <img> with 120..<240 chars MUST NOT promote (strict parity with TS/Python >= 2 tags)
        #expect(
            BodyCompletenessPolicy.shouldPromoteRSSDescription(
                summaryHTML: "<img src=\"https://example.com/a.jpg\" />\(mediumText)",
                summaryText: mediumText
            ) == false
        )

        // <table> tags are NOT in the TS/Python rich-description tag list (no table drift)
        #expect(
            BodyCompletenessPolicy.shouldPromoteRSSDescription(
                summaryHTML: "<table><tr><td>\(mediumText)</td></tr></table><table><tr><td>Row</td></tr></table>",
                summaryText: mediumText
            ) == false
        )

        // Any truncation marker blocks promotion regardless of length or block count
        #expect(
            BodyCompletenessPolicy.shouldPromoteRSSDescription(
                summaryHTML: "<p>\(longText)</p><p><a href=\"https://example.com\">查看全文</a></p>",
                summaryText: "\(longText) 查看全文"
            ) == false
        )
    }

    @Test("Legacy partial extraction access state never resolves to verified full")
    func legacyPartialExtractionNeverResolvesFull() {
        let blocks = (0..<3).map {
            ContentBlock(
                locatorID: "blk_v1_000\($0)_abcdef0\($0)",
                position: $0,
                blockType: "paragraph",
                plainText: String(repeating: "Partial preview paragraph. ", count: 8)
            )
        }
        let resolved = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: .unknown,
            accessState: .partialExtraction,
            importStatus: "ready",
            blocks: blocks,
            savedVia: SavedVia.manual.rawValue
        )
        #expect(resolved == .partial)
        #expect(resolved.isVerifiedFull == false)
    }

    @Test("Reader open contract: summary_only shows skeleton+fetch; verified full renders immediately")
    func readerOpenActionContract() {
        // Summary-only sspai entry with 1 block MUST NOT masquerade as full article
        let summaryAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: .publicFull,
            bodyCompleteness: .summaryOnly,
            importStatus: "ready",
            proseBlockCount: 1,
            isTranscriptOrMedia: false
        )
        #expect(summaryAction == .showSkeletonAndFetchFull)

        // Verified full cached article renders immediately with zero refetch
        let cachedFullAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: .publicFull,
            bodyCompleteness: .full,
            importStatus: "ready",
            proseBlockCount: 24,
            isTranscriptOrMedia: false,
            isFromVerifiedFullFeed: false
        )
        #expect(cachedFullAction == .renderCachedFull)

        // Verified full feed renders immediately with zero refetch
        let fullFeedAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: .publicFull,
            bodyCompleteness: .full,
            importStatus: "ready",
            proseBlockCount: 18,
            isTranscriptOrMedia: false,
            isFromVerifiedFullFeed: true
        )
        #expect(fullFeedAction == .renderVerifiedFullFeed)

        // Paywall preview hands off honestly
        let paywallAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: .paywallPreview,
            bodyCompleteness: .partial,
            importStatus: "ready",
            proseBlockCount: 2,
            isTranscriptOrMedia: false
        )
        #expect(paywallAction == .showPaywallHandoff)
    }

    @Test("Verified full cache is NEVER overwritten by a shorter or downgraded payload")
    func fullCacheProtectsAgainstShorterOverwrite() {
        let blocked = BodyCompletenessPolicy.evaluateUpdate(
            currentCompleteness: .full,
            currentBlockCount: 32,
            currentCharCount: 4200,
            currentContentVersion: 2,
            hasRenderedNonPlaceholderBody: true,
            incomingCompleteness: .summaryOnly,
            incomingBlockCount: 1,
            incomingCharCount: 160,
            incomingIsPaywall: false
        )
        #expect(blocked.shouldPublish == false)
        #expect(blocked.blockedShorterOverwrite == true)
        #expect(blocked.nextContentVersion == 2)

        // Even if incoming claims .full, a >30% shorter truncation is blocked
        let shorterBlocked = BodyCompletenessPolicy.evaluateUpdate(
            currentCompleteness: .full,
            currentBlockCount: 32,
            currentCharCount: 4200,
            currentContentVersion: 2,
            hasRenderedNonPlaceholderBody: true,
            incomingCompleteness: .full,
            incomingBlockCount: 4,
            incomingCharCount: 500,
            incomingIsPaywall: false
        )
        #expect(shorterBlocked.shouldPublish == false)
        #expect(shorterBlocked.blockedShorterOverwrite == true)

        // Upgrading summary_only while skeleton was shown publishes atomically with incremented version
        let atomicUpgrade = BodyCompletenessPolicy.evaluateUpdate(
            currentCompleteness: .summaryOnly,
            currentBlockCount: 1,
            currentCharCount: 120,
            currentContentVersion: 1,
            hasRenderedNonPlaceholderBody: false,
            incomingCompleteness: .full,
            incomingBlockCount: 32,
            incomingCharCount: 4200,
            incomingIsPaywall: false
        )
        #expect(atomicUpgrade.shouldPublish == true)
        #expect(atomicUpgrade.blockedShorterOverwrite == false)
        #expect(atomicUpgrade.isUnexpectedReplacement == false)
        #expect(atomicUpgrade.nextCompleteness == .full)
        #expect(atomicUpgrade.nextContentVersion == 2)
    }

    @Test("Summary-only articles NEVER allow completion or auto-archive until bodyCompleteness == .full")
    func completionGatedOnVerifiedFullBody() {
        #expect(
            BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
                bodyCompleteness: .summaryOnly,
                accessState: .publicFull,
                isTranscriptItem: false
            ) == false
        )
        #expect(
            BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
                bodyCompleteness: .partial,
                accessState: .publicFull,
                isTranscriptItem: false
            ) == false
        )
        #expect(
            BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
                bodyCompleteness: .full,
                accessState: .publicFull,
                isTranscriptItem: false
            ) == true
        )
    }

    @Test("Stale-while-revalidate preserves last good entries on error and clears error on 200 or 304")
    func staleWhileRevalidateFeedStateMachine() {
        var state = FeedStaleWhileRevalidateState<String>()
        #expect(state.phase == .idle)

        state.beginRefresh()
        #expect(state.phase == .loading)

        state.applySuccess(
            entries: ["post-120244", "post-120224"],
            etag: "\"v1\"",
            lastModified: nil,
            requestID: "req-1"
        )
        #expect(state.phase == .fresh)
        #expect(state.lastError == nil)
        #expect(state.entries.count == 2)

        // Subsequent 429 rate-limit keeps existing 2 entries visible in `.stale` state with Retry-After backoff
        let t0 = Date(timeIntervalSince1970: 1_765_000_000)
        state.applyFailure(category: .http429, retryAfterSeconds: 45, requestID: "req-2", now: t0)
        #expect(state.phase == .stale)
        #expect(state.entries == ["post-120244", "post-120224"])
        #expect(state.lastError == .http429)
        #expect(state.consecutiveFailures == 1)
        #expect(state.nextAllowedRetryAt == t0.addingTimeInterval(45))

        // Recovery via 304 Not Modified clears old error and restores `.fresh`
        state.applyNotModified(etag: "\"v1\"", lastModified: nil, requestID: "req-3", now: t0.addingTimeInterval(60))
        #expect(state.phase == .fresh)
        #expect(state.lastError == nil)
        #expect(state.consecutiveFailures == 0)
        #expect(state.entries == ["post-120244", "post-120224"])
    }

    @Test("Error messages NEVER say offline for HTTP 403/404/429/timeout/decode failures")
    func honestErrorMessagesNeverMisreportOffline() {
        let nonOfflineCategories: [FeedRefreshErrorCategory] = [
            .http401, .http403, .http404, .http429, .http5xx, .timeout, .parseFailed, .decodeFailed, .invalidMIME
        ]
        for category in nonOfflineCategories {
            let feedMsg = category.feedUserFacingMessage?.lowercased() ?? ""
            let imageMsg = category.imageUserFacingMessage.lowercased()
            #expect(!feedMsg.contains("offline"), "Feed error \(category) must not claim offline")
            #expect(!imageMsg.contains("offline"), "Image error \(category) must not claim offline")
        }
        #expect(FeedRefreshErrorCategory.offline.imageUserFacingMessage == "Image unavailable offline")
        #expect(FeedRefreshErrorCategory.http403.imageUserFacingMessage == "Image blocked by host")
        #expect(FeedRefreshErrorCategory.cancelled.feedUserFacingMessage == nil)
    }

    @Test("Signal-driven ImageRefererPolicy derives origin referer and rejects HTML MIME error pages")
    func signalDrivenImageRefererAndMimeValidation() throws {
        let articleURL = try #require(URL(string: "https://sspai.com/post/120244"))
        let referer = ImageRefererPolicy.originReferer(forArticleURL: articleURL)
        #expect(referer?.absoluteString == "https://sspai.com/")

        // Apex origin fallback works generically for CDN subdomains without hardcoded site lists
        let cdnURL = try #require(URL(string: "https://cdnfile.sspai.com/2026/12/09/53f8487a.jpg"))
        let apexFallback = ImageRefererPolicy.apexOriginFallback(forImageURL: cdnURL)
        #expect(apexFallback?.absoluteString == "https://sspai.com/")

        // On HTTP 403 without referer, retries once with article origin referer
        let retry1 = ImageRefererPolicy.retryRefererCandidate(
            httpStatus: 403,
            imageURL: cdnURL,
            articleReferer: referer,
            alreadySentReferer: nil
        )
        #expect(retry1?.absoluteString == "https://sspai.com/")

        // Does NOT loop if the same referer was already sent
        let retry2 = ImageRefererPolicy.retryRefererCandidate(
            httpStatus: 403,
            imageURL: cdnURL,
            articleReferer: referer,
            alreadySentReferer: referer
        )
        #expect(retry2 == nil)

        // Rejects HTML 403 error bodies while allowing real image MIME types
        #expect(ImageRefererPolicy.isAcceptableImageMIME("image/jpeg") == true)
        #expect(ImageRefererPolicy.isAcceptableImageMIME("image/webp; charset=binary") == true)
        #expect(ImageRefererPolicy.isAcceptableImageMIME("text/html") == false)
        #expect(ImageRefererPolicy.isAcceptableImageMIME("application/json") == false)
    }

    @Test("EdgeFeedFetchResponseDTO decodes canonical POST /v1/feeds/fetch payload accurately")
    func edgeFeedFetchResponseDecoding() throws {
        let json = """
        {
          "contract_version": 1,
          "status": "ok",
          "not_modified": false,
          "parser_version": "feedsmith_v1",
          "content_version": 1,
          "format": "rss",
          "feed_url": "https://sspai.com/feed",
          "resolved_feed_url": "https://sspai.com/feed",
          "site_url": "https://sspai.com",
          "title": "少数派",
          "description": "少数派",
          "avatar_url": null,
          "author_name": "少数派",
          "distinct_authors": ["waychane"],
          "etag": null,
          "last_modified": null,
          "upstream_status": 200,
          "fetched_at": "2026-12-09T18:56:39.000Z",
          "request_id": "req-sspai-001",
          "entries": [
            {
              "guid": null,
              "url": "https://sspai.com/post/120244",
              "canonical_url": "https://sspai.com/post/120244",
              "title": "大公司怎么用 Mac？聊聊我们在 Apple at Work 看到的新玩法",
              "published_at": "2026-12-09T09:30:00.000Z",
              "updated_at": null,
              "authors": ["waychane"],
              "primary_author": "waychane",
              "summary_text": "在近期举行的一场AppleatWork活动上...",
              "content_html": null,
              "content_text": null,
              "has_full_content": false,
              "body_completeness": "summary_only",
              "content_version": 1,
              "source_name": "少数派",
              "cover_image_url": null,
              "media": [],
              "categories": []
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(EdgeFeedFetchResponseDTO.self, from: Data(json.utf8))
        #expect(decoded.status == "ok")
        #expect(decoded.parserVersion == "feedsmith_v1")
        #expect(decoded.requestID == "req-sspai-001")
        #expect(decoded.entries.count == 1)
        #expect(decoded.entries[0].bodyCompleteness == .summaryOnly)
        #expect(decoded.entries[0].hasFullContent == false)
    }

    @Test("FeedDirectoryResponseDTO, FeedDirectoryConfigDTO & FeedStarterPackDTO decode live provenance signals, writers, and strict language isolation")
    func starterPackDecodingHydrationAndOrdering() throws {
        // 1. Live Edge FeedDirectoryResponseDTO with additive provenance fields, dynamic writers, and language-agnostic Topic Starter Packs
        let liveResponseJSON = """
        {
          "contract_version": 1,
          "generated_at": "2026-12-20T00:00:00Z",
          "capabilities": { "rsshub_enabled": false },
          "available_languages": [
            { "code": "en", "count": 42 },
            { "code": "zh-Hans", "count": 28 }
          ],
          "available_categories": ["popular", "ai-tech", "engineering", "writers"],
          "items": [
            {
              "id": "live-ai-feed",
              "title": "Frontier Research Dispatch",
              "subtitle": "Open-weight research notes",
              "feed_url": "https://research.example.org/rss.xml",
              "fallback_feed_url": null,
              "site_url": "https://research.example.org",
              "site_domain": "research.example.org",
              "language": "en",
              "categories": ["popular", "ai-tech"],
              "source_kind": "feed",
              "transport": "direct_rss",
              "rank": 1,
              "authority_score": 94.5,
              "source_badge": "HN Top",
              "provenance_sources": ["hn_algolia", "discover_authority"],
              "recent_posts_7d": 4,
              "last_published_at": "2026-12-19T18:00:00Z",
              "verified_at": "2026-12-19T23:00:00Z",
              "subscriber_count": null
            },
            {
              "id": "live-zh-feed",
              "title": "前沿系统周刊",
              "subtitle": "开源基础设施与工程实践",
              "feed_url": "rsshub://example/systems",
              "fallback_feed_url": "https://systems.example.cn/feed",
              "site_url": "https://systems.example.cn",
              "site_domain": "systems.example.cn",
              "language": "zh-Hans",
              "categories": ["popular", "engineering"],
              "source_kind": "feed",
              "transport": "rsshub",
              "rank": 2,
              "authority_score": 88.0,
              "source_badge": "Discover Verified",
              "provenance_sources": ["discover_authority"],
              "recent_posts_7d": 3,
              "subscriber_count": null
            }
          ],
          "writers": [
            {
              "id": "writer-en-1",
              "title": "Ada Example",
              "subtitle": "Distributed systems essays",
              "feed_url": "https://ada.example.org/atom.xml",
              "fallback_feed_url": null,
              "site_url": "https://ada.example.org",
              "site_domain": "ada.example.org",
              "language": "en",
              "categories": ["engineering", "writers"],
              "source_kind": "writer",
              "transport": "direct_rss",
              "author_id": "11111111-2222-5333-8444-555555555555",
              "rank": 1,
              "authority_score": 91.2,
              "source_badge": "Discover Verified",
              "recent_posts_7d": 2,
              "subscriber_count": null
            }
          ],
          "route_builders": [],
          "starter_packs": [
            {
              "id": "ai-frontier",
              "slug": "ai-frontier",
              "title": {
                "en": "AI & Frontier Tech",
                "zh-Hans": "AI 与前沿科技",
                "zh-Hant": "AI 與前沿科技",
                "fr": "IA et technologies de pointe",
                "ja": "AI・先端テクノロジー",
                "es": "IA y tecnología de frontera",
                "ko": "AI와 프런티어 테크"
              },
              "subtitle": {
                "en": "Research labs and practical LLM engineering",
                "zh-Hans": "前沿实验室与大模型工程笔记"
              },
              "icon": "cpu",
              "accent_token": "indigo",
              "languages": ["en", "zh-Hans"],
              "item_ids": ["live-ai-feed", "live-zh-feed"],
              "generated_at": "2026-12-20T00:00:00Z"
            }
          ]
        }
        """

        let response = try JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: Data(liveResponseJSON.utf8))
        #expect(response.generatedAt == "2026-12-20T00:00:00Z")
        #expect(response.items.count == 2)
        #expect(response.items[0].rank == 1)
        #expect(response.items[0].authorityScore == 94.5)
        #expect(response.items[0].sourceBadge == "HN Top")
        #expect(response.items[0].recentPosts7d == 4)
        #expect(response.items[0].provenanceSources == ["hn_algolia", "discover_authority"])
        #expect(response.writers.count == 1)
        #expect(response.writers[0].canonicalAuthorID == "11111111-2222-5333-8444-555555555555")
        #expect(response.starterPacks.count == 1)
        #expect(response.starterPacks[0].generatedAt == "2026-12-20T00:00:00Z")

        let itemsByID = Dictionary(uniqueKeysWithValues: response.items.map { ($0.id, $0) })
        let hydrated = response.starterPacks[0].hydrated(using: itemsByID)
        #expect(hydrated.items.map(\.id) == ["live-ai-feed", "live-zh-feed"])

        // Strict language isolation ensures single-language users never receive foreign-language items
        let enOnly = hydrated.availableItems(
            rsshubEnabled: false,
            allowedLanguages: Set(["en"]),
            normalizeLanguage: { $0 }
        )
        #expect(enOnly.map(\.id) == ["live-ai-feed"])

        let zhOnly = hydrated.availableItems(
            rsshubEnabled: false,
            allowedLanguages: Set(["zh-Hans"]),
            normalizeLanguage: { $0 }
        )
        #expect(zhOnly.map(\.id) == ["live-zh-feed"])

        // Localized title & subtitle resolution across BCP-47 regional tags
        #expect(hydrated.localizedTitle(for: "en-US") == "AI & Frontier Tech")
        #expect(hydrated.localizedTitle(for: "zh-CN") == "AI 与前沿科技")
        #expect(hydrated.localizedTitle(for: "zh-TW") == "AI 與前沿科技")
        #expect(hydrated.localizedTitle(for: "fr-CA") == "IA et technologies de pointe")
        #expect(hydrated.localizedTitle(for: "ja-JP") == "AI・先端テクノロジー")
        #expect(hydrated.localizedTitle(for: "de-DE") == "AI & Frontier Tech")

        // Authority-score ordering ranks higher authorityScore ahead of lower authorityScore
        let ranked = FeedDirectoryItemDTO.interleavedByLanguage(
            [response.items[1], response.items[0]],
            preferredLanguages: nil,
            normalizeLanguage: { _ in "en" }
        )
        #expect(ranked.map(\.id) == ["live-ai-feed", "live-zh-feed"])

        // Pure structural config decodes route_builders with zero items
        let configJSON = """
        {
          "contract_version": 2,
          "route_builders": [
            {
              "id": "github-releases",
              "platform": "GitHub Releases",
              "icon": "chevron.left.forwardslash.chevron.right",
              "placeholder": "owner/repo",
              "example": "swiftlang/swift",
              "hint": "Repository owner/repo",
              "route_template": "https://github.com/{input}/releases.atom",
              "site_domain": "github.com",
              "languages": ["en"]
            }
          ]
        }
        """
        let config = try JSONDecoder().decode(FeedDirectoryConfigDTO.self, from: Data(configJSON.utf8))
        #expect(config.contractVersion == 2)
        #expect(config.routeBuilders.count == 1)

        // 2. Legacy Edge FeedDirectoryResponseDTO JSON without `starter_packs`, `writers`, or `generated_at` decodes cleanly
        let legacyResponseJSON = """
        {
          "contract_version": 1,
          "capabilities": { "rsshub_enabled": false },
          "available_languages": [{ "code": "en", "count": 1 }],
          "available_categories": ["popular"],
          "items": [],
          "route_builders": []
        }
        """
        let legacyResponse = try JSONDecoder().decode(
            FeedDirectoryResponseDTO.self,
            from: Data(legacyResponseJSON.utf8)
        )
        #expect(legacyResponse.starterPacks.isEmpty)
        #expect(legacyResponse.writers.isEmpty)
        #expect(legacyResponse.generatedAt == nil)
    }

    @Test("FeedDirectoryItemDTO icon_url decoding/encoding, HTTPS-only resolvedIconURL, raw-URL title hygiene & multi-tenant host isolation")
    func directoryItemIconURLAndHygieneContract() throws {
        let podcastJSON = """
        {
          "id": "pod-acquired",
          "title": "Acquired",
          "subtitle": "Deep dives into great companies",
          "feed_url": "https://feeds.transistor.fm/acquired",
          "fallback_feed_url": null,
          "site_url": "https://acquired.fm",
          "site_domain": "acquired.fm",
          "language": "en",
          "categories": ["popular", "podcasts"],
          "source_kind": "podcast",
          "transport": "direct_rss",
          "icon_url": "  https://is1-ssl.mzstatic.com/image/thumb/Podcasts221/v4/aa/bb/600x600bb.jpg  "
        }
        """
        let decoded = try JSONDecoder().decode(FeedDirectoryItemDTO.self, from: Data(podcastJSON.utf8))
        #expect(decoded.iconURL == "  https://is1-ssl.mzstatic.com/image/thumb/Podcasts221/v4/aa/bb/600x600bb.jpg  ")
        #expect(decoded.resolvedIconURL?.absoluteString == "https://is1-ssl.mzstatic.com/image/thumb/Podcasts221/v4/aa/bb/600x600bb.jpg")

        // Round-trip encoding preserves `icon_url`
        let encoded = try JSONEncoder().encode(decoded)
        let encodedJSON = String(decoding: encoded, as: UTF8.self)
        #expect(encodedJSON.contains("\"icon_url\""))
        let roundTripped = try JSONDecoder().decode(FeedDirectoryItemDTO.self, from: encoded)
        #expect(roundTripped.resolvedIconURL == decoded.resolvedIconURL)

        // Legacy payload without `icon_url` decodes with nil
        let legacyJSON = """
        {
          "id": "blog-futseyi",
          "title": "謝懿 Shine",
          "feed_url": "https://futseyi.com/feed/",
          "site_domain": "futseyi.com"
        }
        """
        let legacyDecoded = try JSONDecoder().decode(FeedDirectoryItemDTO.self, from: Data(legacyJSON.utf8))
        #expect(legacyDecoded.iconURL == nil)
        #expect(legacyDecoded.resolvedIconURL == nil)

        // Strictly rejects non-HTTPS, malformed, or hostless icon URLs
        let invalidIcons: [String?] = [
            nil,
            "",
            "   ",
            "http://insecure.example.com/icon.png",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "https://",
            "not a url"
        ]
        for rawIcon in invalidIcons {
            let item = FeedDirectoryItemDTO(
                id: "invalid-icon",
                title: "Test Feed",
                subtitle: "",
                feedURL: "https://example.org/feed.xml",
                siteURL: "https://example.org",
                siteDomain: "example.org",
                language: "en",
                categories: ["popular"],
                iconURL: rawIcon
            )
            #expect(item.resolvedIconURL == nil, "Expected nil resolvedIconURL for '\(rawIcon ?? "nil")'")
        }

        // FeedResolveCandidateDTO forwards `icon_url` cleanly into FeedDirectoryItemDTO
        let candidateJSON = """
        {
          "id": "cand-1",
          "title": "Example Pod",
          "subtitle": "Show",
          "feed_url": "https://example.org/pod.xml",
          "site_url": "https://example.org",
          "site_domain": "example.org",
          "categories": ["podcasts"],
          "source_kind": "podcast",
          "transport": "direct_rss",
          "discovered_via": "directory",
          "icon_url": "https://cdn.example.org/cover.jpg"
        }
        """
        let candidate = try JSONDecoder().decode(FeedResolveCandidateDTO.self, from: Data(candidateJSON.utf8))
        #expect(candidate.toDirectoryItemDTO().resolvedIconURL?.absoluteString == "https://cdn.example.org/cover.jpg")

        // Raw-URL & "Unknown author (" title hygiene
        let rawURLItem = FeedDirectoryItemDTO(
            id: "bad-url-title",
            title: "https://broken.example.com/feed.xml",
            subtitle: "",
            feedURL: "https://broken.example.com/feed.xml",
            siteURL: "https://broken.example.com",
            siteDomain: "broken.example.com",
            language: "en",
            categories: ["popular"]
        )
        #expect(rawURLItem.isRawURLTitle)
        #expect(rawURLItem.safeDisplayTitle(rsshubEnabled: false) == "broken.example.com")
        #expect(!legacyDecoded.isRawURLTitle)
        #expect(legacyDecoded.safeDisplayTitle(rsshubEnabled: false) == "謝懿 Shine")

        // Multi-tenant platform host classification (blocks shared platforms & subdomains, allows standalone personal blogs)
        for shared in [
            "substack.com", "newsletter.substack.com", "medium.com", "user.medium.com",
            "x.com", "twitter.com", "youtube.com", "github.com", "zhihu.com", "zhuanlan.zhihu.com",
            "mp.weixin.qq.com", "wordpress.com", "myblog.wordpress.com", "blogspot.com", "foo.blogspot.com",
            "note.com", "zenn.dev", "qiita.com", "hatenablog.com", "dev.hatenablog.com", "podcasts.apple.com"
        ] {
            #expect(AuthorIdentityMatcher.isMultiTenantPlatformHost(shared), "Expected multi-tenant host: \(shared)")
        }
        for personal in ["futseyi.com", "blog.codingnow.com", "fatbobman.com", "paulgraham.com"] {
            #expect(!AuthorIdentityMatcher.isMultiTenantPlatformHost(personal), "Expected standalone personal host: \(personal)")
        }
    }

    @Test("AuthorRegistryCacheStore.hasMultiAuthorSignal detects non-personal-site and multi-writer domains")
    func registryMultiAuthorSignal() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("rp-multi-sig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = AuthorRegistryCacheStore(cacheDirectory: tempDir)

        #expect(!store.hasMultiAuthorSignal(forDomain: "futseyi.com"))
        #expect(!store.hasMultiAuthorSignal(forDomain: "theguardian.com"))

        let guardianProfile = AuthorEntityProfile(
            authorID: "auth-hannah-wohl",
            domain: "theguardian.com",
            displayName: "Hannah Wohl",
            isPersonalSite: false,
            avatarURL: nil,
            feedURL: "https://www.theguardian.com/profile/hannah-wohl/rss",
            articles: []
        )
        store.recordWriterProfile(
            domain: "theguardian.com",
            authorName: "Hannah Wohl",
            authorID: "auth-hannah-wohl",
            profile: guardianProfile
        )
        #expect(store.hasMultiAuthorSignal(forDomain: "theguardian.com"))
        #expect(!store.hasMultiAuthorSignal(forDomain: "futseyi.com"))
    }

    @Test("Failed extraction and legacy Extraction failed placeholders NEVER resolve as full or summaryOnly")
    func failedExtractionAndPlaceholdersResolveEmptyAndHonestError() {
        let failedPlaceholder = ContentBlock(
            locatorID: "blk_failed_0",
            position: 0,
            blockType: "paragraph",
            plainText: "Extraction failed: HTTP 401. Open the original link in Safari or retry later."
        )
        let longFailedPlaceholder = ContentBlock(
            locatorID: "blk_failed_long",
            position: 0,
            blockType: "paragraph",
            plainText: "Extraction failed: " + String(repeating: "verbose error details ", count: 20)
        )

        #expect(
            BodyCompletenessPolicy.inferLegacyCompleteness(
                accessState: .publicFull,
                importStatus: "failed",
                blocks: [failedPlaceholder]
            ) == .empty
        )
        #expect(
            BodyCompletenessPolicy.inferLegacyCompleteness(
                accessState: .publicFull,
                importStatus: "ready",
                blocks: [longFailedPlaceholder]
            ) == .unknown
        )
        #expect(
            BodyCompletenessPolicy.inferLegacyCompleteness(
                accessState: .fetchFailed,
                importStatus: "ready",
                blocks: [failedPlaceholder]
            ) == .empty
        )
        #expect(
            BodyCompletenessPolicy.decideReaderOpenAction(
                accessState: .fetchFailed,
                bodyCompleteness: .empty,
                importStatus: "ready",
                proseBlockCount: 0,
                isTranscriptOrMedia: false
            ) == .showHonestError
        )
        #expect(
            BodyCompletenessPolicy.decideReaderOpenAction(
                accessState: .fetchFailed,
                bodyCompleteness: .empty,
                importStatus: "failed",
                proseBlockCount: 0,
                isTranscriptOrMedia: false
            ) == .showHonestError
        )

        // AccessStateBannerPolicy fails closed across every AccessState x importStatus pair.
        #expect(AccessStateBannerPolicy.resolvedKind(accessState: .publicFull, importStatus: "failed") == .fetchFailed)
        #expect(AccessStateBannerPolicy.resolvedKind(accessState: .authorizedFull, importStatus: "failed") == .fetchFailed)
        #expect(AccessStateBannerPolicy.resolvedKind(accessState: .publicFull, importStatus: "ready") == .partialExtraction)
        #expect(AccessStateBannerPolicy.resolvedKind(accessState: .authorizedFull, importStatus: "") == .partialExtraction)
        #expect(AccessStateBannerPolicy.resolvedKind(accessState: .fetchFailed, importStatus: "ready") == .fetchFailed)
        #expect(AccessStateBannerPolicy.resolvedKind(accessState: .paywallPreview, importStatus: "fallback") == .paywallPreview)
        #expect(AccessStateBannerPolicy.displayableFallbackReason("fetch_failed") == nil)
        #expect(AccessStateBannerPolicy.displayableFallbackReason("http200_incomplete") == nil)
        #expect(AccessStateBannerPolicy.displayableFallbackReason("Sign in to ReaderPod to load this article.") == "Sign in to ReaderPod to load this article.")
    }
}

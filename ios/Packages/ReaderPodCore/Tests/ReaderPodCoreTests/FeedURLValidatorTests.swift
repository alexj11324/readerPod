import Foundation
import Testing
@testable import ReaderPodCore

@Suite("Dual-Track Feed URL Validator & Directory DTO Contracts")
struct FeedURLValidatorTests {
    @Test("Validates and normalizes standard HTTP/HTTPS feeds and bare domains")
    func validatesStandardHttpFeeds() {
        #expect(
            FeedURLValidator.normalizedFeedURL("https://openai.com/news/rss.xml", allowBareDomain: false)
                == "https://openai.com/news/rss.xml"
        )
        #expect(
            FeedURLValidator.normalizedFeedURL("sspai.com/feed", allowBareDomain: true)
                == "https://sspai.com/feed"
        )
        #expect(
            FeedURLValidator.normalizedFeedURL("sspai.com/feed", allowBareDomain: false) == nil
        )
        #expect(
            FeedURLValidator.normalizedFeedURL("javascript:alert(1)", allowBareDomain: true) == nil
        )
        #expect(
            FeedURLValidator.normalizedFeedURL("mailto:test@example.com", allowBareDomain: true) == nil
        )
        #expect(
            FeedURLValidator.normalizedFeedURL("https://notadomain", allowBareDomain: false) == nil
        )
        #expect(
            FeedURLValidator.siteDomain(forFeedURL: "https://www.theverge.com/rss/index.xml") == "theverge.com"
        )
    }

    @Test("Validates strict rsshub://<namespace>/<path> grammar and blocks unsafe/internal paths")
    func validatesStrictRssHubRoutes() {
        let sspai = FeedURLValidator.parseRssHubRoute("rsshub://sspai/index/")
        #expect(sspai?.namespace == "sspai")
        #expect(sspai?.path == "/index")
        #expect(sspai?.canonicalURL == "rsshub://sspai/index")
        #expect(sspai?.siteDomain == "sspai.com")
        #expect(sspai?.upstreamSiteURL?.absoluteString == "https://sspai.com/")

        let yt = FeedURLValidator.parseRssHubRoute("RSSHUB://YouTube/user/@3blue1brown")
        #expect(yt?.namespace == "youtube")
        #expect(yt?.canonicalURL == "rsshub://youtube/user/@3blue1brown")
        #expect(yt?.siteDomain == "youtube.com")

        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://github/trending/daily/any") == "github.com")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://telegram/channel/durov") == "t.me")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://bilibili/ranking/0/3/1") == "bilibili.com")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://zhihu/hot") == "zhihu.com")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://36kr/newsflashes") == "36kr.com")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://v2ex/topics/hot") == "v2ex.com")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://nasa/apod") == "apod.nasa.gov")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://bsky/profile/bsky.app") == "bsky.app")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://cls/telegraph") == "cls.cn")
        #expect(FeedURLValidator.siteDomain(forFeedURL: "rsshub://ptt/bbs/Tech_Job") == "ptt.cc")
        // Personal blogs are no longer hardcoded in the protocol map (fail-closed siteDomain = nil on ParsedRssHubRoute)
        #expect(FeedURLValidator.parseRssHubRoute("rsshub://ruanyifeng/blog")?.siteDomain == nil)
        #expect(FeedURLValidator.parseRssHubRoute("rsshub://gcores/category/1")?.siteDomain == nil)
        // Nested /api segment under a valid namespace is allowed (matching TS & Python)
        #expect(FeedURLValidator.parseRssHubRoute("rsshub://github/api/changelog")?.canonicalURL == "rsshub://github/api/changelog")

        // Reject traversal, double slashes, admin/internal paths, whitespace, fragments, and invalid namespaces
        let invalidRoutes = [
            "rsshub://",
            "rsshub://sspai",
            "rsshub://sspai/",
            "rsshub://sspai/index?",
            "rsshub://sspai/../admin",
            "rsshub://sspai/%2e%2e/secret",
            "rsshub://sspai//index",
            "rsshub://api/radar/rules",
            "rsshub://__internal/health",
            "rsshub://internal/status",
            "rsshub://healthz/check",
            "rsshub://metrics/prom",
            "rsshub://robots.txt/x",
            "rsshub://favicon.ico/x",
            "rsshub://sspai/__internal/debug",
            "rsshub://-badns/path",
            "rsshub://sspai/index#frag",
            "rsshub://sspai/index with spaces",
            "rsshub://sspai/index<script>"
        ]
        for invalid in invalidRoutes {
            #expect(FeedURLValidator.parseRssHubRoute(invalid) == nil, "Must reject invalid route: \(invalid)")
            #expect(FeedURLValidator.normalizedFeedURL(invalid, allowBareDomain: true) == nil)
        }
    }

    @Test("AuthorIdentityMatcher normalizes rsshub:// URLs and maps domains cleanly")
    func authorIdentityMatcherHandlesRssHub() {
        #expect(
            AuthorIdentityMatcher.normalizedFeedURL("RSSHUB://SSPAI/index/")
                == AuthorIdentityMatcher.normalizedFeedURL("rsshub://sspai/index")
        )
        #expect(
            AuthorIdentityMatcher.canonicalFeedID(for: "rsshub://sspai/index/")
                == AuthorIdentityMatcher.canonicalFeedID(for: "rsshub://sspai/index")
        )
        #expect(AuthorIdentityMatcher.normalizedDomain(from: "rsshub://sspai/index") == "sspai.com")
        #expect(AuthorIdentityMatcher.normalizedDomain(from: "rsshub://telegram/channel/durov") == "t.me")
    }

    @Test("Platform route builder normalizes handles and pasted URLs into valid feed routes")
    func platformRouteBuilderBuildsCleanRoutes() {
        #expect(
            FeedURLValidator.buildRouteURL(
                template: "rsshub://youtube/user/{input}",
                rawInput: "AndrejKarpathy"
            ) == "rsshub://youtube/user/@AndrejKarpathy"
        )
        #expect(
            FeedURLValidator.buildRouteURL(
                template: "rsshub://youtube/user/{input}",
                rawInput: "https://www.youtube.com/@3blue1brown"
            ) == "rsshub://youtube/user/@3blue1brown"
        )
        #expect(
            FeedURLValidator.buildRouteURL(
                template: "rsshub://github/release/{input}",
                rawInput: "https://github.com/apple/swift"
            ) == "rsshub://github/release/apple/swift"
        )
        #expect(
            FeedURLValidator.buildRouteURL(
                template: "rsshub://telegram/channel/{input}",
                rawInput: "@durov"
            ) == "rsshub://telegram/channel/durov"
        )
        #expect(
            FeedURLValidator.buildRouteURL(
                template: "https://{input}.substack.com/feed",
                rawInput: "pragmaticengineer"
            ) == "https://pragmaticengineer.substack.com/feed"
        )
        #expect(
            FeedURLValidator.buildRouteURL(
                template: "rsshub://telegram/channel/{input}",
                rawInput: "../api/secret"
            ) == nil
        )
    }

    @Test("FeedDirectoryResponseDTO and FeedResolveResponseDTO decode shared Edge JSON contract accurately")
    func directoryAndResolveDTODecoding() throws {
        let dirJSON = """
        {
          "contract_version": 1,
          "capabilities": { "rsshub_enabled": false },
          "available_languages": [
            { "code": "zh-Hans", "count": 22 },
            { "code": "en", "count": 37 }
          ],
          "available_categories": ["trending", "ai-tech", "engineering"],
          "items": [
            {
              "id": "sspai-index",
              "title": "少数派",
              "subtitle": "高效工作，品质生活",
              "feed_url": "rsshub://sspai/index",
              "fallback_feed_url": "https://sspai.com/feed",
              "site_url": "https://sspai.com",
              "site_domain": "sspai.com",
              "language": "zh-Hans",
              "categories": ["trending", "ai-tech"],
              "source_kind": "feed",
              "transport": "rsshub",
              "featured_rank": 1,
              "subscriber_count": null
            },
            {
              "id": "zhihu-hot",
              "title": "知乎热榜",
              "subtitle": "热门问题",
              "feed_url": "rsshub://zhihu/hot",
              "fallback_feed_url": null,
              "site_url": "https://www.zhihu.com/hot",
              "site_domain": "zhihu.com",
              "language": "zh-Hans",
              "categories": ["trending"],
              "source_kind": "channel",
              "transport": "rsshub",
              "featured_rank": 2,
              "subscriber_count": null
            }
          ],
          "route_builders": [
            {
              "id": "youtube-handle",
              "platform": "YouTube",
              "icon": "play.rectangle.fill",
              "placeholder": "@3blue1brown",
              "example": "@AndrejKarpathy",
              "hint": "Channel @handle",
              "route_template": "rsshub://youtube/user/{input}",
              "site_domain": "youtube.com",
              "languages": ["en", "zh-Hans"]
            }
          ]
        }
        """
        let decoded = try JSONDecoder().decode(FeedDirectoryResponseDTO.self, from: Data(dirJSON.utf8))
        #expect(decoded.contractVersion == 1)
        #expect(decoded.capabilities.rsshubEnabled == false)
        #expect(decoded.items.count == 2)
        #expect(decoded.items[0].subscriberCount == nil)
        #expect(decoded.items[0].effectiveFeedURL(rsshubEnabled: false) == "https://sspai.com/feed")
        #expect(decoded.items[0].effectiveFeedURL(rsshubEnabled: true) == "rsshub://sspai/index")
        #expect(decoded.items[0].isAvailable(rsshubEnabled: false) == true)
        #expect(decoded.items[1].isAvailable(rsshubEnabled: false) == false)
        #expect(decoded.items[1].isAvailable(rsshubEnabled: true) == true)

        let resolveJSON = """
        {
          "contract_version": 1,
          "query_kind": "url",
          "candidates": [
            {
              "id": "radar-sspai",
              "title": "少数派首页",
              "subtitle": "RSSHub Radar",
              "feed_url": "rsshub://sspai/index",
              "fallback_feed_url": "https://sspai.com/feed",
              "site_url": "https://sspai.com",
              "site_domain": "sspai.com",
              "language": "zh-Hans",
              "categories": ["trending"],
              "source_kind": "feed",
              "transport": "rsshub",
              "discovered_via": "rsshub_radar"
            }
          ],
          "route_builders": []
        }
        """
        let resolved = try JSONDecoder().decode(FeedResolveResponseDTO.self, from: Data(resolveJSON.utf8))
        #expect(resolved.queryKind == "url")
        #expect(resolved.candidates.count == 1)
        #expect(resolved.candidates[0].discoveredVia == "rsshub_radar")
        #expect(resolved.candidates[0].isRssHub == true)
    }
}

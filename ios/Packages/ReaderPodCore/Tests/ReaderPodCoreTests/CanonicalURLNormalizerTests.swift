import Foundation
import ReaderPodCore
import Testing

@Suite("Canonical URL Normalizer & Extended Feed URLSession")
struct CanonicalURLNormalizerTests {
    @Test("Normalizes http/https, www, default ports, trailing slashes, fragments, and universal tracking params identically")
    func schemeWwwTrailingSlashAndTrackingParamsCollapse() {
        let variants = [
            "http://sspai.com/post/120244",
            "https://sspai.com/post/120244/",
            "HTTPS://WWW.SSPAI.COM/post/120244///?utm_source=rss&utm_medium=feed&spm=1.2&fbclid=abc#comments",
            "http://www.sspai.com:80/post/120244/?gclid=99&ref=home&ref_src=twsrc&mc_cid=m1&mc_eid=e2",
            "https://sspai.com:443/post/120244?igshid=xyz&share_id=77",
        ]
        let expected = "sspai.com/post/120244"
        for variant in variants {
            let key = CanonicalURLNormalizer.normalizedKey(variant)
            #expect(key == expected, "Expected \(expected) for \(variant), got \(key)")
            #expect(CanonicalURLNormalizer.normalizedKey(key) == key, "normalizedKey must be idempotent for \(key)")
        }
    }

    @Test("Preserves semantic s/t/from/feature query params on arbitrary hosts while stripping them on known hosts")
    func hostScopedTrackingParamsPreserveGenericSemanticQueries() throws {
        // Generic forum / search / docs URLs MUST NOT collide or lose ?t=, ?s=, ?from=, ?feature=, ?si=.
        let topicA = "https://forum.example.com/viewtopic.php?t=12345"
        let topicB = "https://forum.example.com/viewtopic.php?t=67890"
        #expect(CanonicalURLNormalizer.normalizedKey(topicA) != CanonicalURLNormalizer.normalizedKey(topicB))
        #expect(CanonicalURLNormalizer.normalizedKey(topicA) == "forum.example.com/viewtopic.php?t=12345")
        #expect(CanonicalURLNormalizer.canonicalizedFetchURLString(try #require(URL(string: topicA))) == topicA)

        let searchSwift = "https://blog.example.com/?s=swift"
        let searchRust = "https://blog.example.com/?s=rust"
        #expect(CanonicalURLNormalizer.normalizedKey(searchSwift) != CanonicalURLNormalizer.normalizedKey(searchRust))
        #expect(CanonicalURLNormalizer.normalizedKey(searchSwift) == "blog.example.com?s=swift")
        #expect(CanonicalURLNormalizer.canonicalizedFetchURLString(try #require(URL(string: searchSwift))) == "https://blog.example.com?s=swift")

        let genericFrom = "https://archive.example.com/posts?from=2025&feature=ai"
        #expect(CanonicalURLNormalizer.normalizedKey(genericFrom) == "archive.example.com/posts?feature=ai&from=2025")
        #expect(CanonicalURLNormalizer.canonicalizedFetchURLString(try #require(URL(string: genericFrom))) == genericFrom)

        // Known host-scoped tracking params ARE stripped cleanly.
        #expect(
            CanonicalURLNormalizer.normalizedKey("https://x.com/user/status/123?s=20&t=abc")
                == "x.com/user/status/123"
        )
        #expect(
            CanonicalURLNormalizer.normalizedKey("https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=42s&feature=youtu.be&si=xyz")
                == "youtube.com/watch?v=dqw4w9wgxcq"
        )
        #expect(
            CanonicalURLNormalizer.normalizedKey("https://open.spotify.com/episode/ep123?si=share99")
                == "open.spotify.com/episode/ep123"
        )
        #expect(
            CanonicalURLNormalizer.normalizedKey("https://mp.weixin.qq.com/s?idx=1&__biz=MzA&mid=42&from=timeline&isappinstalled=0")
                == "mp.weixin.qq.com/s?__biz=mza&idx=1&mid=42"
        )
    }

    @Test("Preserves percent-encoding in paths without collisions and remains strictly idempotent")
    func percentEncodedPathsDoNotCollideAndStayIdempotent() throws {
        let encodedSlash = CanonicalURLNormalizer.normalizedKey("https://example.com/a%2Fb")
        let literalSlash = CanonicalURLNormalizer.normalizedKey("https://example.com/a/b")
        #expect(encodedSlash != literalSlash)
        #expect(encodedSlash == "example.com/a%2fb")
        #expect(CanonicalURLNormalizer.normalizedKey(encodedSlash) == encodedSlash)

        let encodedQuestion = CanonicalURLNormalizer.normalizedKey("https://example.com/a%3Fb=1")
        let literalQuery = CanonicalURLNormalizer.normalizedKey("https://example.com/a?b=1")
        #expect(encodedQuestion != literalQuery)
        #expect(encodedQuestion == "example.com/a%3fb=1")
        #expect(CanonicalURLNormalizer.normalizedKey(encodedQuestion) == encodedQuestion)

        let encodedUtm = CanonicalURLNormalizer.normalizedKey("https://example.com/a%3Futm_source=x")
        #expect(encodedUtm == "example.com/a%3futm_source=x")
        #expect(CanonicalURLNormalizer.normalizedKey(encodedUtm) == encodedUtm)

        let fetched = CanonicalURLNormalizer.canonicalizedFetchURLString(
            try #require(URL(string: "https://example.com/a%2Fb/?utm_source=rss"))
        )
        #expect(fetched == "https://example.com/a%2Fb")

        let ipv6 = CanonicalURLNormalizer.normalizedKey("http://[::1]:8080/post/?utm_source=test")
        #expect(ipv6 == "[::1]:8080/post")
        #expect(CanonicalURLNormalizer.normalizedKey(ipv6) == ipv6)
    }

    @Test("Sorts non-tracking query params deterministically while preserving meaningful parameters")
    func sortsNonTrackingQueryParams() {
        let a = CanonicalURLNormalizer.normalizedKey("https://mp.weixin.qq.com/s?idx=1&__biz=MzA&mid=42&from=timeline&isappinstalled=0")
        let b = CanonicalURLNormalizer.normalizedKey("http://www.mp.weixin.qq.com/s/?mid=42&__biz=MzA&idx=1&utm_source=share")
        #expect(a == b)
        #expect(a == "mp.weixin.qq.com/s?__biz=mza&idx=1&mid=42")
        #expect(CanonicalURLNormalizer.normalizedKey(a) == a)
    }

    @Test("Preserves custom non-HTTP schemes so mail and rsshub URLs never collide")
    func preservesNonHTTPSchemes() {
        let gmail = CanonicalURLNormalizer.normalizedKey("readerpod-mail://gmail/abc123")
        let forwarding = CanonicalURLNormalizer.normalizedKey("readerpod-mail://forwarding/abc123")
        let rsshub = CanonicalURLNormalizer.normalizedKey("rsshub://sspai/index/")
        #expect(gmail == "readerpod-mail://gmail/abc123")
        #expect(forwarding == "readerpod-mail://forwarding/abc123")
        #expect(gmail != forwarding)
        #expect(rsshub == "rsshub://sspai/index")
    }

    @Test("ReaderPodURLSessions.extendedFeed permits 32s rsshub requests without relaxing api defaults")
    func extendedFeedSessionHasSufficientTimeoutBudget() {
        let apiConfig = ReaderPodURLSessions.api.configuration
        #expect(apiConfig.timeoutIntervalForRequest == 15)
        #expect(apiConfig.timeoutIntervalForResource == 30)

        let extendedConfig = ReaderPodURLSessions.extendedFeed.configuration
        #expect(extendedConfig.timeoutIntervalForRequest >= 32)
        #expect(extendedConfig.timeoutIntervalForResource >= 35)
        #expect(extendedConfig.httpShouldSetCookies == false)
    }
}

import Foundation
import ReaderPodCore
import Testing

@Suite("Canonical URL Normalizer & Extended Feed URLSession")
struct CanonicalURLNormalizerTests {
    @Test("Normalizes http/https, www, default ports, trailing slashes, fragments, and tracking query params identically")
    func schemeWwwTrailingSlashAndTrackingParamsCollapse() {
        let variants = [
            "http://sspai.com/post/120244",
            "https://sspai.com/post/120244/",
            "HTTPS://WWW.SSPAI.COM/post/120244///?utm_source=rss&utm_medium=feed&spm=1.2&fbclid=abc#comments",
            "http://www.sspai.com:80/post/120244/?gclid=99&ref=home&si=share123&s=20&mc_cid=m1",
            "https://sspai.com:443/post/120244?from=timeline&isappinstalled=0",
        ]
        let expected = "sspai.com/post/120244"
        for variant in variants {
            let key = CanonicalURLNormalizer.normalizedKey(variant)
            #expect(key == expected, "Expected \(expected) for \(variant), got \(key)")
            #expect(CanonicalURLNormalizer.normalizedKey(key) == key, "normalizedKey must be idempotent for \(key)")
        }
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

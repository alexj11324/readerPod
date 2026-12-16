import Foundation
import Testing
@testable import ReaderPodCore

@Suite struct ArtworkTransferTests {
    private func response(
        _ source: URL, directives: String = "public, immutable, max-age=120",
        changes: [String: String] = [:], status: Int = 200
    ) throws -> HTTPURLResponse {
        let fields = ["Cache-Control": directives, "Content-Type": "image/jpeg"].merging(changes) { _, new in new }
        return try #require(HTTPURLResponse(url: source, statusCode: status, httpVersion: nil, headerFields: fields))
    }

    @Test func explicitAnonymousPublicImagesOnly() throws {
        let source = try #require(URL(string: "https://cdn.example/cover.jpg"))
        let plain = URLRequest(url: source)
        let good = try response(source)
        #expect(ArtworkTransfer.eligible(request: plain, response: good))
        for value in ["no-store", "", "public, private", "public, no-cache", "public, no-store",
                      "public, private=\"no\"", "max-age=600"] {
            let result = try response(source, directives: value)
            #expect(!ArtworkTransfer.eligible(request: plain, response: result))
        }
        for changes in [["Set-Cookie": "a=1"], ["Content-Type": "text/html"], ["Vary": "Cookie"],
                        ["Vary": "*"], ["Content-Location": "/alternate"]] {
            let result = try response(source, changes: changes)
            #expect(!ArtworkTransfer.eligible(request: plain, response: result))
        }
        let redirect = try response(source, status: 302)
        #expect(!ArtworkTransfer.eligible(request: plain, response: redirect))
        for header in ["Authorization", "Cookie", "X-ReaderPod-Grant", "Proxy-Authorization"] {
            var privateRequest = plain
            privateRequest.setValue("synthetic", forHTTPHeaderField: header)
            #expect(!ArtworkTransfer.eligible(request: privateRequest, response: good))
        }
    }

    @Test func signedOrRedirectedAddressesCannotBecomeGenericCachedArt() throws {
        let original = try #require(URL(string: "https://cdn.example/cover.jpg"))
        var originalRequest = URLRequest(url: original)
        originalRequest.setValue("https://publication.example/", forHTTPHeaderField: "Referer")
        let transfer = ArtworkTransfer()
        for address in ["http://cdn.example/a", "https://example.test/a?part=1",
                        "https://title@publisher.example/a", "https://cdn.example/c#private"] {
            let other = try #require(URL(string: address))
            let result = try response(other)
            #expect(!ArtworkTransfer.eligible(request: .init(url: other), response: result))
            #expect(!ArtworkTransfer.eligible(request: originalRequest, response: result))
        }
        let target = try #require(URL(string: "https://images.example/a.jpg"))
        let proposed = URLRequest(url: target)
        let safe = try #require(transfer.redirect(original: originalRequest, proposed: proposed))
        #expect(!safe.httpShouldHandleCookies)
        #expect(safe.value(forHTTPHeaderField: "Referer") == nil)
        var toThirdParty = proposed
        toThirdParty.setValue("https://example.invalid/path", forHTTPHeaderField: "Referer")
        let redacted = try #require(transfer.redirect(original: originalRequest, proposed: toThirdParty))
        #expect(redacted.value(forHTTPHeaderField: "Referer") == nil)
        originalRequest.setValue("private", forHTTPHeaderField: "Cookie")
        #expect(transfer.redirect(original: originalRequest, proposed: proposed) == nil)
    }

    @Test func onlyBriefPublicImmutableThumbnailsSurviveTheCurrentLoad() throws {
        let source = try #require(URL(string: "https://cdn.example/cover.jpg"))
        for (directives, age, budget) in [
            ("public, immutable, max-age=600", "1", 60 as Int?),
            ("public, immutable, max-age=30", "29", 1),
            ("public, immutable, max-age=10", "10", nil),
            ("public, max-age=600", "20", nil),
            ("public, immutable, max-age=600, must-revalidate", "1", nil),
            ("public, immutable, max-age=0", "0", nil),
            ("public, immutable, max-age=5, max-age=12", "1", nil),
            ("public, immutable, max-age=600", "-1", nil)
        ] {
            let image = try response(source, directives: directives, changes: ["Age": age])
            #expect(ArtworkTransfer.thumbnailBudget(image) == budget)
            #expect(ArtworkTransfer().thumbnailLifetime(request: URLRequest(url: source), response: image) == nil)
        }
    }

    @Test func noSharedCredentialsOrImplicitGlobalCache() {
        let isolated = PublicArtworkCache(memoryCapacity: 0, diskCapacity: 0)
        let session = ArtworkTransfer.session(cache: isolated)
        defer { session.invalidateAndCancel() }
        let configuration = session.configuration
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(!configuration.httpShouldSetCookies)
        #expect(configuration.urlCache === isolated)
        #expect(configuration.requestCachePolicy == .useProtocolCachePolicy)
    }

    @Test func systemCacheScreensActualRequestAndDataTaskStores() throws {
        let cache = PublicArtworkCache(memoryCapacity: 1024 * 1024, diskCapacity: 0, directory: nil)
        let session = ArtworkTransfer.session(cache: cache)
        defer { session.invalidateAndCancel() }
        for (url, directives, allowed) in [
            ("https://cdn.example/cover.jpg", "public, max-age=300", true),
            ("https://cdn.example/private.jpg", "private, max-age=300", false),
            ("https://cdn.example/cover.jpg?ticket=synthetic", "public, immutable, max-age=300", false),
            ("https://cdn.example/no-cache.jpg", "no-cache", false)
        ] {
            let source = try #require(URL(string: url))
            let request = URLRequest(url: source)
            let proposed = CachedURLResponse(response: try response(source, directives: directives),
                                             data: Data([1, 2, 3]), userInfo: nil, storagePolicy: .allowedInMemoryOnly)
            cache.storeCachedResponse(proposed, for: request)
            #expect((cache.cachedResponse(for: request) != nil) == allowed)
            cache.removeAllCachedResponses()
            let task = session.dataTask(with: request)
            cache.storeCachedResponse(proposed, for: task)
            #expect((cache.cachedResponse(for: request) != nil) == allowed)
            task.cancel()
            cache.removeAllCachedResponses()
        }
    }
}

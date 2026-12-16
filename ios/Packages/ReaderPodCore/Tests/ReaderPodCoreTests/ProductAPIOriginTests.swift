import Foundation
import Testing
@testable import ReaderPodCore

struct ProductAPIOriginTests {
    @Test func currentSessionCanBeAttachedOnlyToTheConfiguredAPIOrigin() throws {
        let base = try #require(URL(string: "https://readerpod.example/v1"))
        for accepted in ["/v1/library/items", "/v1/reader-audio/audio/synthesize", "/v1/discover/feed?refresh=1"] {
            #expect(ProductAPIOrigin.contains(URL(string: "https://readerpod.example" + accepted), base: base))
        }
        for rejected in [
            "http://readerpod.example/v1/library",
            "https://readerpod.example:8443/v1/library",
            "https://readerpod.example.evil.invalid/v1/library",
            "https://readerpod.example@publisher.invalid/v1/library",
            "https://readerpod.example/privacy",
            "https://readerpod.example/v10/library",
            "https://readerpod.example/v1/%2e%2e/privacy",
            "https://readerpod.example/v1/foreign%2frelative",
            "https://readerpod.example/v1/library#fragment",
        ] {
            let url = try #require(URL(string: rejected))
            #expect(!ProductAPIOrigin.contains(url, base: base))
        }
    }

    @Test func signedArtworkUsesOnlyExactFirstPartyContentAddressedRoutes() throws {
        let base = try #require(URL(string: "https://readerpod.example/v1"))
        let key = String(repeating: "a", count: 64) + ".png"
        for path in ["/v1/authors/avatar/" + key, "/v1/publishers/asset/" + key] {
            let artwork = try #require(URL(string: "https://readerpod.example" + path))
            #expect(ProductAPIOrigin.isManagedEditorialArtwork(artwork, base: base))
        }
        for url in [
            "https://cdn.example/v1/authors/avatar/" + key,
            "http://readerpod.example/v1/authors/avatar/" + key,
            "https://readerpod.example/v1/authors/avatar/" + key + "?destination=third-party",
            "https://readerpod.example/v1/authors/avatar/" + key + "/nested",
            "https://readerpod.example/v1/authors/avatar/image.png",
            "https://readerpod.example/v1/authors/avatar/%2e%2e/" + key,
            "https://readerpod.example/v1/library/" + key,
        ] {
            let candidate = try #require(URL(string: url))
            #expect(!ProductAPIOrigin.isManagedEditorialArtwork(candidate, base: base))
        }
    }
}

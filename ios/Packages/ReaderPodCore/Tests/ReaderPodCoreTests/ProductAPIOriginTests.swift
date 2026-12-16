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
}

import Foundation
import Testing
@testable import ReaderPodCore

@Suite struct PublishedReadingTests {
    private enum Variant: CaseIterable, Sendable {
        case verified, absent, stale, serverError, insecure, shared, wrongPath, substituted, denied, invalid, expired
    }

    private actor Sample: HTTPTransport {
        let variant: Variant
        private(set) var requests: [URLRequest] = []
        init(_ variant: Variant) { self.variant = variant }
        func data(for request: URLRequest) throws -> (Data, URLResponse) {
            requests.append(request)
            let url = try #require(variant == .wrongPath ? URL(string: "https://invalid.test/new") : request.url)
            var headers = ["Cache-Control": "no-store, private"]
            if variant != .absent { headers["X-Discover-Reading"] = variant == .stale ? "stale" : "verified" }
            if variant == .insecure { headers["Cache-Control"] = "private" }
            if variant == .shared { headers["Cache-Control"] = "public, private, no-store" }
            let status = variant == .expired ? 404 : variant == .serverError ? 503 : 200
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            let article = variant == .substituted ? "https://other.example/story" : "https://publisher.example/story"
            let access = variant == .denied ? "metadata_only" : "public_full"
            let data = try JSONSerialization.data(withJSONObject: ["canonical_url": article, "access_state": access])
            return (variant == .invalid ? Data() : data, response)
        }
    }

    @Test func guestsAndMembersAskOnlyForPublishedReading() async throws {
        let base = try #require(URL(string: "https://service.example/v1"))
        let url = try #require(URL(string: "https://publisher.example/story"))
        for token: String? in ["synthetic-member", nil] {
            let sample = Sample(.verified)
            let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: token),
                                            transport: sample, requireAuthToken: token != nil)
            let data = try await client.publishedReading(url: url)
            #expect(!data.isEmpty)
            let requests = await sample.requests
            #expect(requests.count == 1)
            let request = try #require(requests.first)
            #expect(request.url?.absoluteString == "https://service.example/v1/extract")
            #expect(request.value(forHTTPHeaderField: "Authorization") == token.map { "Bearer " + $0 })
            #expect(!request.httpShouldHandleCookies)
            #expect(request.httpMethod == "POST")
            #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
            let body = try #require(request.httpBody)
            let json = try JSONDecoder().decode([String: String].self, from: body)
            #expect(json == ["url": url.absoluteString, "context": "discover"])
        }
    }

    @Test func aMissingPublicationDoesNotBecomeAScrape() async throws {
        let base = try #require(URL(string: "https://service.example/v1"))
        let url = try #require(URL(string: "https://publisher.example/story"))
        for variant in Variant.allCases where variant != .verified {
            let sample = Sample(variant)
            let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-member"),
                                            transport: sample)
            await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) { try await client.publishedReading(url: url) }
            let count = await sample.requests.count
            #expect(count == 1)
        }
    }

    @Test func invalidOriginOrMissingSignedSessionNeverFallsBackToAGuest() async throws {
        let sample = Sample(.verified)
        let base = try #require(URL(string: "https://service.example/v1"))
        let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: nil), transport: sample)
        let url = try #require(URL(string: "https://publisher.example/story"))
        await #expect(throws: ReaderPodAPIError.missingAuthToken) { try await client.publishedReading(url: url) }
        for raw in ["https://test@publisher.example/story", "file:///local"] {
            let invalid = try #require(URL(string: raw))
            await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) { try await client.publishedReading(url: invalid) }
        }
        let requests = await sample.requests
        #expect(requests.isEmpty)
    }
}

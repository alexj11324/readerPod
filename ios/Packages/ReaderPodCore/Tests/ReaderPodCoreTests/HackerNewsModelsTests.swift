import Foundation
import os
import Testing
@testable import ReaderPodCore

private final class MockHNTransport: HTTPTransport, Sendable {
    private let capturedRequests = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        capturedRequests.withLock { $0.append(request) }
        return try handler(request)
    }

    var requests: [URLRequest] {
        capturedRequests.withLock { $0 }
    }
}

@Test func hackerNewsURLDetectorExtractsItemIDsAndFiltersIneligibleURLs() {
    #expect(HackerNewsURLDetector.extractItemID(from: "https://news.ycombinator.com/item?id=42001234") == 42001234)
    #expect(HackerNewsURLDetector.extractItemID(from: "http://news.ycombinator.com/item?id=998877&p=2#top") == 998877)
    #expect(HackerNewsURLDetector.extractItemID(from: "https://news.ycombinator.com/newest") == nil)
    #expect(HackerNewsURLDetector.extractItemID(from: "https://example.com/item?id=42001234") == nil)
    #expect(HackerNewsURLDetector.extractItemID(from: "https://news.ycombinator.com/item?id=abc") == nil)

    #expect(HackerNewsURLDetector.isLookupEligibleURL("https://paulgraham.com/superlinear.html"))
    #expect(HackerNewsURLDetector.isLookupEligibleURL("https://news.ycombinator.com/item?id=42001234"))
    #expect(!HackerNewsURLDetector.isLookupEligibleURL("file:///tmp/demo/book.pdf"))
    #expect(!HackerNewsURLDetector.isLookupEligibleURL("http://localhost:8000/article"))
    #expect(!HackerNewsURLDetector.isLookupEligibleURL("http://127.0.0.1/article"))
    #expect(!HackerNewsURLDetector.isLookupEligibleURL(""))
}

@Test func hackerNewsCommentTreeCollapseAndAncestorResolution() {
    let now = Date(timeIntervalSince1970: 1_797_600_000)
    let comments: [HNCommentDTO] = [
        HNCommentDTO(id: 10, parentID: 1, author: "alice", text: "Top A", createdAt: now, depth: 0, childrenCount: 1),
        HNCommentDTO(id: 11, parentID: 10, author: "bob", text: "Reply B", createdAt: now, depth: 1, childrenCount: 1),
        HNCommentDTO(id: 12, parentID: 11, author: "carol", text: "Nested C", createdAt: now, depth: 2, childrenCount: 0),
        HNCommentDTO(id: 20, parentID: 1, author: "dave", text: "Top D", createdAt: now, depth: 0, childrenCount: 0),
    ]

    let collapsedTop = HackerNewsURLDetector.visibleComments(from: comments, collapsedIDs: [10])
    #expect(collapsedTop.map(\.id) == [10, 20])
    #expect(HackerNewsURLDetector.hiddenDescendantCount(for: 10, in: comments) == 2)

    let collapsedMid = HackerNewsURLDetector.visibleComments(from: comments, collapsedIDs: [11])
    #expect(collapsedMid.map(\.id) == [10, 11, 20])
    #expect(HackerNewsURLDetector.hiddenDescendantCount(for: 11, in: comments) == 1)

    #expect(HackerNewsURLDetector.ancestorIDs(for: 12, in: comments) == Set([10, 11]))
    #expect(HackerNewsURLDetector.ancestorIDs(for: 20, in: comments).isEmpty)
}

@Test func hackerNewsDTOsDecodeExactEdgeWorkerWireContracts() throws {
    let decoder = ReaderPodAPIClient.makeDecoder()

    let lookupJSON = """
    {
      "found": true,
      "cached": false,
      "story": {
        "id": 42001234,
        "title": "Why SQLite Scales Further Than You Think",
        "url": "https://example.com/essays/sqlite-scale",
        "hn_url": "https://news.ycombinator.com/item?id=42001234",
        "author": "pg_fan",
        "points": 312,
        "num_comments": 148,
        "created_at": "2026-12-18T14:20:00.000Z"
      },
      "comments": [
        {
          "id": 42001240,
          "parent_id": 42001234,
          "author": "systems_eng",
          "text": "WAL mode scales read throughput cleanly.",
          "created_at": "2026-12-18T14:35:00.000Z",
          "depth": 0,
          "children_count": 1
        }
      ]
    }
    """
    let lookup = try decoder.decode(HNDiscussionLookupResponse.self, from: Data(lookupJSON.utf8))
    #expect(lookup.found)
    #expect(lookup.story?.id == 42001234)
    #expect(lookup.story?.numComments == 148)
    #expect(lookup.comments.count == 1)
    #expect(lookup.comments[0].childrenCount == 1)

    let digestJSON = """
    {
      "hn_id": 42001234,
      "target_lang": "zh-Hans",
      "overview": "社区普遍肯定 SQLite WAL 模式的单机读扩展能力。",
      "consensus": ["WAL 模式是高并发读的关键。"],
      "debates": [
        {
          "topic": "SQLite vs PostgreSQL",
          "pro": "零运维且延迟极低。",
          "con": "多节点写扩展仍需 PostgreSQL。",
          "cited_comment_ids": [42001240]
        }
      ],
      "notable_insights": [
        {
          "text": "单机 NVMe 下 WAL 模式实测 40k reads/sec。",
          "author": "systems_eng",
          "comment_id": 42001240
        }
      ],
      "provider_model": "google-vertex-ai/google/gemini-3.8-flash",
      "prompt_version": "2026-12-19.hn-digest-v1",
      "cached": true,
      "generated_at": "2026-12-18T15:00:00.000Z"
    }
    """
    let digest = try decoder.decode(HNDiscussionDigestDTO.self, from: Data(digestJSON.utf8))
    #expect(digest.hnID == 42001234)
    #expect(digest.cached)
    #expect(digest.debates.first?.citedCommentIDs == [42001240])
    #expect(digest.notableInsights.first?.commentID == 42001240)

    let translationJSON = """
    {
      "hn_id": 42001234,
      "target_lang": "zh-Hans",
      "translations": {
        "42001240": "WAL 模式能够顺畅扩展读吞吐量。"
      },
      "cached_count": 0,
      "translated_count": 1,
      "provider_model": "google-vertex-ai/google/gemini-3.8-flash"
    }
    """
    let translated = try decoder.decode(HNCommentTranslationResponse.self, from: Data(translationJSON.utf8))
    #expect(translated.translatedText(for: 42001240) == "WAL 模式能够顺畅扩展读吞吐量。")
    #expect(translated.translatedText(for: 999) == nil)
}

@Test func apiClientRoutesHackerNewsEndpointsThroughResilientHTTPClient() async throws {
    let base = try #require(URL(string: "https://readerpod.invalid/v1"))
    let transport = MockHNTransport { request in
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        if url.path.hasSuffix("/hn/lookup") {
            let body = #"{"found":false,"story":null,"comments":[],"cached":true}"#
            return (Data(body.utf8), response)
        }
        if url.path.hasSuffix("/hn/digest") {
            let body = #"{"hn_id":42,"target_lang":"zh-Hans","overview":"Brief overview.","consensus":["Point 1"],"debates":[],"notable_insights":[],"cached":false}"#
            return (Data(body.utf8), response)
        }
        let body = #"{"hn_id":42,"target_lang":"zh-Hans","translations":{"101":"你好"},"cached_count":0,"translated_count":1}"#
        return (Data(body.utf8), response)
    }

    let resilient = ResilientHTTPClient(
        configuration: ResilientHTTPClientConfiguration(maxRetries: 0),
        transport: transport
    )
    let client = ReaderPodAPIClient(
        baseURL: base,
        tokenProvider: StaticAuthTokenProvider(token: "test-jwt"),
        transport: resilient,
        requireAuthToken: true
    )

    let lookup = try await client.lookupHNDiscussion(url: "https://example.com/post", hnID: 42)
    #expect(!lookup.found)

    let digest = try await client.fetchHNDiscussionDigest(hnID: 42, targetLang: "zh-Hans")
    #expect(digest.hnID == 42)

    let translated = try await client.translateHNComments(hnID: 42, commentIDs: [101], targetLang: "zh-Hans")
    #expect(translated.translatedText(for: 101) == "你好")

    #expect(transport.requests.count == 3)
    #expect(transport.requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer test-jwt" })
    #expect(transport.requests[0].url?.query?.contains("hn_id=42") == true)
    #expect(transport.requests[1].httpMethod == "POST")
    #expect(transport.requests[2].httpMethod == "POST")
}

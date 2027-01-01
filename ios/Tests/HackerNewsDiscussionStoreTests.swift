import Foundation
import os
import ReaderPodCore
@testable import ReaderPod
import XCTest

private final class StubHNTransport: HTTPTransport, Sendable {
    private let state = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let handler: @Sendable (URLRequest) throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        state.withLock { $0.append(request) }
        return try handler(request)
    }

    var recordedRequests: [URLRequest] {
        state.withLock { $0 }
    }
}

@MainActor
final class HackerNewsDiscussionStoreTests: XCTestCase {
    private func makeStore(
        transport: StubHNTransport
    ) -> HackerNewsDiscussionStore {
        let baseURL = URL(string: "https://readerpod.invalid/v1") ?? URL(fileURLWithPath: "/dev/null")
        return HackerNewsDiscussionStore {
            ReaderPodAPIClient(
                baseURL: baseURL,
                tokenProvider: StaticAuthTokenProvider(token: "test-token"),
                transport: transport,
                requireAuthToken: true
            )
        }
    }

    func testSecondCommentBatchDenialKeepsFirstAndDoesNotReplayOnToggle() async throws {
        HackerNewsDiscussionStore.clearMemoryCacheForTesting()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let transport = StubHNTransport { request in
            let attempt = count.withLock { value in value += 1; return value }
            let url = try XCTUnwrap(request.url)
            XCTAssertTrue(url.path.hasSuffix("/hn/translate-comments"))
            let status = attempt == 1 ? 200 : 402
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            if attempt == 1 {
                let translations = Dictionary(uniqueKeysWithValues: (1...25).map { (String($0), "翻译 \($0)") })
                let data = try JSONSerialization.data(withJSONObject: [
                    "hn_id": 9903381, "target_lang": "zh-Hans", "translations": translations,
                    "cached_count": 0, "translated_count": 25
                ])
                return (data, response)
            }
            return (Data(#"{"code":"QUOTA_EXCEEDED","reason":"TRANSLATION_LIMIT_EXCEEDED","current_tier":"pro","message":"diagnostic"}"#.utf8), response)
        }
        let store = makeStore(transport: transport)
        store.story = HNStoryDTO(id: 9903381, title: "Fixture", url: nil, hnURL: "https://news.ycombinator.com/item?id=9903381",
                                 author: "fixture", points: 1, numComments: 26, createdAt: Date())
        store.comments = (1...26).map { HNCommentDTO(id: $0, parentID: nil, author: "fixture", text: "Original \($0)",
                                                   createdAt: Date(), depth: 0, childrenCount: 0) }
        await store.setCommentLanguageMode(.bilingual, targetLang: "zh-Hans", isOffline: false)
        XCTAssertEqual(store.translationsByCommentID.count, 25)
        XCTAssertEqual(store.comments.count, 26)
        XCTAssertEqual(store.translationFailure?.userFacingMessage, String(localized: "Monthly translation limit reached"))
        XCTAssertNil(store.translationFailure?.recoveryAction(at: Date(), isOffline: false))
        await store.setCommentLanguageMode(.original, targetLang: "zh-Hans", isOffline: false)
        await store.setCommentLanguageMode(.bilingual, targetLang: "zh-Hans", isOffline: false)
        await store.translateLoadedCommentsIfNeeded(targetLang: "zh-Hans", isOffline: false, retry: true)
        XCTAssertEqual(transport.recordedRequests.count, 2)
        XCTAssertEqual(store.translationsByCommentID[25], "翻译 25")
        XCTAssertNil(store.translationsByCommentID[26])
        XCTAssertEqual(store.translationErrorMessage, String(localized: "Monthly translation limit reached"))
        // Changing target language has its own admission context; stale errors do not block it.
        await store.translateLoadedCommentsIfNeeded(targetLang: "ja", isOffline: false)
        XCTAssertEqual(transport.recordedRequests.count, 3)
    }

    func testDigestQuotaNeverBecomesUpgradeOrAutomaticReplay() async {
        let transport = StubHNTransport { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 402, httpVersion: nil, headerFields: nil))
            return (Data(#"{"code":"QUOTA_EXCEEDED","reason":"FOLIO_LIMIT_EXCEEDED","current_tier":"plus","required_tier":"pro"}"#.utf8), response)
        }
        let store = makeStore(transport: transport)
        store.story = HNStoryDTO(id: 9903382, title: "Fixture", url: nil, hnURL: "https://news.ycombinator.com/item?id=9903382",
                                 author: "fixture", points: 1, numComments: 1, createdAt: Date())
        await store.loadDigestIfNeeded(targetLang: "en", isOffline: false)
        await store.loadDigestIfNeeded(targetLang: "en", isOffline: false)
        await store.loadDigestIfNeeded(targetLang: "en", force: true, isOffline: false)
        XCTAssertEqual(transport.recordedRequests.count, 1)
        XCTAssertEqual(store.digestFailure?.userFacingMessage, String(localized: "Monthly Folio limit reached"))
        XCTAssertNil(store.digestFailure?.recoveryAction(at: Date(), isOffline: false))
        store.resetForNewArticle()
        XCTAssertNil(store.digestFailure)
    }

    func testOldManualDigestRefusalCannotOverwriteNewLanguage() async throws {
        HackerNewsDiscussionStore.clearMemoryCacheForTesting()
        let transport = HNLanguageRaceTransport()
        let base = try XCTUnwrap(URL(string: "https://readerpod.invalid/v1"))
        let store = HackerNewsDiscussionStore {
            ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport)
        }
        store.story = HNStoryDTO(id: 9903389, title: "Fixture", url: nil, hnURL: "https://news.ycombinator.com/item?id=9903389",
                                 author: "fixture", points: 1, numComments: 1, createdAt: Date())
        let older = Task { await store.loadDigestIfNeeded(targetLang: "en", force: true, isOffline: false) }
        await transport.waitForOldRequest()
        await store.loadDigestIfNeeded(targetLang: "ja", isOffline: false)
        XCTAssertEqual(store.digestErrorMessage, String(localized: "Can’t verify your membership"))
        await transport.releaseOldRequest()
        await older.value
        XCTAssertEqual(store.digestErrorMessage, String(localized: "Can’t verify your membership"))
        XCTAssertFalse(store.isLoadingDigest)
        let requests = await transport.languages
        XCTAssertEqual(requests, ["en", "ja"])
    }

    func testLookupIsSilentNoOpWhenOfflineOrPrivateDocument() async {
        let transport = StubHNTransport { request in
            XCTFail("Network should not be touched when offline or private: \(request)")
            throw URLError(.notConnectedToInternet)
        }
        let store = makeStore(transport: transport)

        await store.lookupIfEligible(
            url: "https://example.com/offline-article",
            isOffline: true,
            isPrivateLocalDocument: false
        )
        await store.lookupIfEligible(
            url: "https://example.com/private.pdf",
            isOffline: false,
            isPrivateLocalDocument: true
        )

        XCTAssertFalse(store.hasDiscussion)
        XCTAssertNil(store.story)
        XCTAssertTrue(transport.recordedRequests.isEmpty)
    }

    func testLookupDigestBilingualBatchAndCitationJumpFlow() async throws {
        let transport = StubHNTransport { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            if url.path.hasSuffix("/hn/lookup") {
                let json = """
                {
                  "found": true,
                  "cached": false,
                  "story": {
                    "id": 9100001,
                    "title": "Dual Core HN Test Story",
                    "url": "https://example.com/dual-core-test-unique-1",
                    "hn_url": "https://news.ycombinator.com/item?id=9100001",
                    "author": "op_dev",
                    "points": 240,
                    "num_comments": 52,
                    "created_at": "2026-12-18T14:00:00.000Z"
                  },
                  "comments": [
                    {
                      "id": 9100010,
                      "parent_id": 9100001,
                      "author": "parent_user",
                      "text": "Top level technical comment.",
                      "created_at": "2026-12-18T14:10:00.000Z",
                      "depth": 0,
                      "children_count": 1
                    },
                    {
                      "id": 9100011,
                      "parent_id": 9100010,
                      "author": "child_user",
                      "text": "Nested cited insight reply.",
                      "created_at": "2026-12-18T14:15:00.000Z",
                      "depth": 1,
                      "children_count": 0
                    }
                  ]
                }
                """
                return (Data(json.utf8), response)
            }
            if url.path.hasSuffix("/hn/digest") {
                let json = """
                {
                  "hn_id": 9100001,
                  "target_lang": "zh-Hans",
                  "overview": "社区讨论聚焦于架构简洁性与扩展边界。",
                  "consensus": ["简洁架构降低运维复杂度。"],
                  "debates": [
                    {
                      "topic": "单机 vs 分布式",
                      "pro": "开发迭代更快。",
                      "con": "写并发存在上限。",
                      "cited_comment_ids": [9100011]
                    }
                  ],
                  "notable_insights": [
                    {
                      "text": "嵌套评论给出了一线实测数据。",
                      "author": "child_user",
                      "comment_id": 9100011
                    }
                  ],
                  "provider_model": "google-vertex-ai/google/gemini-3.8-flash",
                  "prompt_version": "2026-12-19.hn-digest-v1",
                  "cached": false,
                  "generated_at": "2026-12-18T15:00:00.000Z"
                }
                """
                return (Data(json.utf8), response)
            }
            let json = """
            {
              "hn_id": 9100001,
              "target_lang": "zh-Hans",
              "translations": {
                "9100010": "顶层技术评论。",
                "9100011": "嵌套引用的洞见回复。"
              },
              "cached_count": 0,
              "translated_count": 2
            }
            """
            return (Data(json.utf8), response)
        }

        let store = makeStore(transport: transport)

        // 1. Lookup
        await store.lookupIfEligible(
            url: "https://example.com/dual-core-test-unique-1",
            isOffline: false,
            isPrivateLocalDocument: false
        )
        XCTAssertTrue(store.hasDiscussion)
        XCTAssertEqual(store.story?.id, 9100001)
        XCTAssertEqual(store.displayedCommentCount, 52)
        XCTAssertEqual(store.comments.count, 2)

        // 2. Digest loads on demand and caches in memory
        await store.loadDigestIfNeeded(targetLang: "zh-Hans", force: false, isOffline: false)
        XCTAssertEqual(store.digest?.hnID, 9100001)
        XCTAssertEqual(store.digest?.debates.first?.citedCommentIDs, [9100011])

        // 3. Collapse parent comment, then jump to nested cited comment -> auto-expands parent!
        store.toggleCollapse(commentID: 9100010)
        XCTAssertTrue(store.collapsedCommentIDs.contains(9100010))
        store.jumpToComment(9100011)
        XCTAssertFalse(store.collapsedCommentIDs.contains(9100010))
        XCTAssertEqual(store.activeTab, .comments)
        XCTAssertEqual(store.pendingScrollCommentID, 9100011)
        XCTAssertEqual(store.highlightedCommentID, 9100011)

        // 4. Enable bilingual comments -> translates and caches
        await store.setCommentLanguageMode(.bilingual, targetLang: "zh-Hans", isOffline: false)
        XCTAssertEqual(store.translationsByCommentID[9100010], "顶层技术评论。")
        XCTAssertEqual(store.translationsByCommentID[9100011], "嵌套引用的洞见回复。")
        XCTAssertEqual(transport.recordedRequests.count, 3)

        // Toggling back to Original and back to Bilingual hits in-memory cache with zero extra requests
        await store.setCommentLanguageMode(.original, targetLang: "zh-Hans", isOffline: false)
        await store.setCommentLanguageMode(.bilingual, targetLang: "zh-Hans", isOffline: false)
        XCTAssertEqual(transport.recordedRequests.count, 3)
    }

    func testInitWithCanonicalURLSynchronouslyHydratesFrameZeroFromMemoryCache() async throws {
        HackerNewsDiscussionStore.clearMemoryCacheForTesting()
        let articleURL = "https://example.com/frame-zero-hn-hydration-\(UUID().uuidString)"

        // Cold Frame 0 before lookup: hasDiscussion is false
        let coldCheck = HackerNewsDiscussionStore(canonicalURL: articleURL)
        XCTAssertFalse(coldCheck.hasDiscussion)
        XCTAssertNil(coldCheck.story)

        let transport = StubHNTransport { request in
            let url = try XCTUnwrap(request.url)
            let response = try XCTUnwrap(
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
            )
            let json = """
            {
              "found": true,
              "cached": true,
              "story": {
                "id": 9200042,
                "title": "Frame Zero Synchronous Hydration Story",
                "url": "\(articleURL)",
                "hn_url": "https://news.ycombinator.com/item?id=9200042",
                "author": "hn_author",
                "points": 312,
                "num_comments": 87,
                "created_at": "2026-12-20T18:00:00.000Z"
              },
              "comments": [
                {
                  "id": 9200099,
                  "parent_id": 9200042,
                  "author": "commenter",
                  "text": "Instant Frame-0 HN availability.",
                  "created_at": "2026-12-20T18:05:00.000Z",
                  "depth": 0,
                  "children_count": 0
                }
              ]
            }
            """
            return (Data(json.utf8), response)
        }

        let firstStore = makeStore(transport: transport)
        await firstStore.lookupIfEligible(url: articleURL, isOffline: false, isPrivateLocalDocument: false)
        XCTAssertTrue(firstStore.hasDiscussion)
        XCTAssertEqual(transport.recordedRequests.count, 1)

        // Second store created with init(canonicalURL:) knows hasDiscussion == true synchronously on Frame 0!
        let baseURL = URL(string: "https://readerpod.invalid/v1") ?? URL(fileURLWithPath: "/dev/null")
        let hydratedStore = HackerNewsDiscussionStore(canonicalURL: "  \(articleURL.uppercased())  ") {
            ReaderPodAPIClient(
                baseURL: baseURL,
                tokenProvider: StaticAuthTokenProvider(token: "test-token"),
                transport: transport,
                requireAuthToken: true
            )
        }
        XCTAssertTrue(hydratedStore.hasDiscussion)
        XCTAssertEqual(hydratedStore.story?.id, 9200042)
        XCTAssertEqual(hydratedStore.displayedCommentCount, 87)
        XCTAssertEqual(hydratedStore.comments.count, 1)

        // Subsequent .task lookupIfEligible is an immediate no-op with zero extra network calls
        await hydratedStore.lookupIfEligible(url: articleURL, isOffline: false, isPrivateLocalDocument: false)
        XCTAssertEqual(transport.recordedRequests.count, 1)
    }
}

private actor HNLanguageRaceTransport: HTTPTransport {
    private var oldRequest: CheckedContinuation<(Data, URLResponse), any Error>?
    private var oldResponse: HTTPURLResponse?
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private(set) var languages: [String] = []

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body = try XCTUnwrap(request.httpBody)
        let payload = try JSONDecoder().decode(HNDiscussionDigestRequest.self, from: body)
        let language = try XCTUnwrap(payload.targetLang)
        languages.append(language)
        if language == "en" {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 402, httpVersion: nil, headerFields: nil))
            return try await withCheckedThrowingContinuation { continuation in
                oldResponse = response
                oldRequest = continuation
                for arrival in arrivals { arrival.resume() }
                arrivals.removeAll()
            }
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil))
        return (Data(#"{"code":"MEMBERSHIP_UNAVAILABLE"}"#.utf8), response)
    }

    func waitForOldRequest() async {
        if oldRequest != nil { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func releaseOldRequest() {
        guard let continuation = oldRequest, let response = oldResponse else { return }
        oldRequest = nil
        oldResponse = nil
        continuation.resume(returning: (Data(#"{"code":"QUOTA_EXCEEDED","reason":"FOLIO_LIMIT_EXCEEDED","current_tier":"plus"}"#.utf8), response))
    }
}

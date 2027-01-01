import Foundation
import Synchronization
import Testing
@testable import ReaderPodCore

private final class StubHTTPTransport: HTTPTransport, Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    private let handler: Handler
    private let recordedRequests = Mutex<[URLRequest]>([])

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [URLRequest] {
        recordedRequests.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        recordedRequests.withLock { $0.append(request) }
        return try handler(request)
    }
}

@Suite("Spec 011 Cloud Feed Sync Core DTOs, APIs & Deterministic Dedup")
struct CloudFeedSyncCoreTests {

    @Test("Approved correction payload is decoded only from the reserved server origin")
    func approvedCorrectionWire() throws {
        let item = "30000000-0000-0000-0000-000000000091"
        let article = "40000000-0000-0000-0000-000000000091"
        let decoder = ReaderPodAPIClient.makeDecoder()
        func wire(origin: String, version: Int) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "seq": 7, "entity_type": "library_item", "entity_id": item,
                "operation": "upsert", "entity_version": 1,
                "origin_device_id": origin, "created_at": "2026-01-01T00:00:00Z",
                "payload": ["article_id": article, "approved_article_version": version]
            ])
        }
        let approved = try decoder.decode(SyncPullChangeDTO.self, from: wire(origin: SyncPullChangeDTO.correctionOrigin, version: 2))
        #expect(approved.approvedCorrection == ApprovedArticleCorrectionHint(articleID: article, contentVersion: 2))
        let ordinary = try decoder.decode(SyncPullChangeDTO.self, from: wire(origin: "ios-client", version: 2))
        #expect(ordinary.approvedCorrection == nil)
        #expect(throws: DecodingError.self) {
            try decoder.decode(SyncPullChangeDTO.self, from: wire(origin: SyncPullChangeDTO.correctionOrigin, version: 1))
        }
    }

    // MARK: - FeedSubscriptionDTO Decoding (Spec 011 & Legacy Pre-1A Compatibility)

    @Test("Decodes Spec 011 FeedSubscriptionDTO with all server health/sync fields and optional subscription_limit")
    func decodesFullSpec011FeedSubscriptionList() throws {
        let json = """
        {
          "subscription_limit": 25,
          "subscriptions": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "feed_url": "https://sspai.com/feed",
              "title": "少数派",
              "status": "active",
              "last_error_code": null,
              "feed_source_id": "22222222-2222-2222-2222-222222222222",
              "site_url": "https://sspai.com",
              "route_kind": "direct",
              "poll_cadence_tier": "pro",
              "poll_interval_minutes": 60,
              "last_polled_at": "2026-12-22T18:00:00Z",
              "next_poll_at": "2026-12-22T19:00:00Z",
              "consecutive_failures": 0
            },
            {
              "id": "33333333-3333-3333-3333-333333333333",
              "feed_url": "rsshub://sspai/index",
              "title": "少数派 RSSHub",
              "status": "error",
              "last_error_code": "upstream_502",
              "feed_source_id": "44444444-4444-4444-4444-444444444444",
              "site_url": "https://sspai.com",
              "route_kind": "rsshub",
              "poll_cadence_tier": "free",
              "poll_interval_minutes": 720,
              "last_polled_at": "2026-12-22T06:00:00.123Z",
              "next_poll_at": "2026-12-22T18:00:00.123Z",
              "consecutive_failures": 4
            }
          ]
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            FeedSubscriptionListResponseDTO.self,
            from: Data(json.utf8)
        )

        #expect(decoded.subscriptionLimit == 25)
        #expect(decoded.subscriptions.count == 2)

        let first = decoded.subscriptions[0]
        #expect(first.id == "11111111-1111-1111-1111-111111111111")
        #expect(first.feedSourceID == "22222222-2222-2222-2222-222222222222")
        #expect(first.siteURL == "https://sspai.com")
        #expect(first.routeKind == .direct)
        #expect(first.pollCadenceTier == .pro)
        #expect(first.pollIntervalMinutes == 60)
        #expect(first.lastPolledAt != nil)
        #expect(first.nextPollAt != nil)
        #expect(first.consecutiveFailures == 0)

        let second = decoded.subscriptions[1]
        #expect(second.status == .error)
        #expect(second.lastErrorCode == "upstream_502")
        #expect(second.routeKind == .rsshub)
        #expect(second.pollCadenceTier == .free)
        #expect(second.pollIntervalMinutes == 720)
        #expect(second.consecutiveFailures == 4)
        #expect(second.lastPolledAt != nil)
    }

    @Test("Decodes legacy pre-1A FeedSubscriptionDTO payload omitting all Spec 011 fields cleanly")
    func decodesLegacyPre1AFeedSubscriptionPayload() throws {
        let legacyJSON = """
        {
          "subscriptions": [
            {
              "id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
              "feed_url": "https://daringfireball.net/feeds/main",
              "title": "Daring Fireball",
              "status": "active",
              "last_error_code": null
            }
          ]
        }
        """

        let decoded = try ReaderPodAPIClient.makeDecoder().decode(
            FeedSubscriptionListResponseDTO.self,
            from: Data(legacyJSON.utf8)
        )
        #expect(decoded.subscriptionLimit == nil)
        #expect(decoded.subscriptions.count == 1)

        let sub = decoded.subscriptions[0]
        #expect(sub.id == "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")
        #expect(sub.feedSourceID == nil)
        #expect(sub.siteURL == nil)
        #expect(sub.routeKind == nil)
        #expect(sub.pollCadenceTier == nil)
        #expect(sub.pollIntervalMinutes == nil)
        #expect(sub.lastPolledAt == nil)
        #expect(sub.nextPollAt == nil)
        #expect(sub.consecutiveFailures == 0)
    }

    // MARK: - API Client: fetchFeedSubscriptionArticles & triggerManualFeedRefresh

    @Test("fetchFeedSubscriptionArticles calls /feeds/subscriptions/{id}/articles with clamped limit and decodes attribution")
    func fetchesFeedSubscriptionArticles() async throws {
        let subID = "11111111-1111-1111-1111-111111111111"
        let responseJSON = """
        {
          "subscription_id": "\(subID)",
          "feed_source_id": "22222222-2222-2222-2222-222222222222",
          "feed_url": "rsshub://sspai/index",
          "title": "少数派",
          "articles": [
            {
              "article": {
                "id": "art-1",
                "source_type": "web",
                "canonical_url": "https://sspai.com/post/1001",
                "source_domain": "sspai.com",
                "title": "社区速递 171",
                "authors": ["Matrix机器人"],
                "access_state": "public_full",
                "fallback_reason": null,
                "word_count": 1200,
                "duration_seconds": null,
                "detected_language": "zh-Hans",
                "content_version": 1,
                "published_at": "2026-12-22T10:00:00Z"
              },
              "feed_source_id": "22222222-2222-2222-2222-222222222222",
              "published_at": "2026-12-22T10:00:00Z",
              "discovered_at": "2026-12-22T10:05:00Z",
              "library_item_id": "lib-item-1",
              "state": "inbox",
              "import_status": "ready",
              "saved_at": "2026-12-22T10:05:00Z",
              "is_completed": false
            }
          ]
        }
        """

        let transport = StubHTTPTransport { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (Data(responseJSON.utf8), response)
        }
        let client = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.example.test/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "test-token"),
            transport: transport
        )

        let result = try await client.fetchFeedSubscriptionArticles(subscriptionID: subID, limit: 250)
        #expect(result.subscriptionID == subID)
        #expect(result.feedSourceID == "22222222-2222-2222-2222-222222222222")
        #expect(result.articles.count == 1)
        #expect(result.articles[0].article.authors == ["Matrix机器人"])
        #expect(result.articles[0].libraryItemID == "lib-item-1")
        #expect(result.articles[0].state == .inbox)

        let recorded = try #require(transport.requests.first)
        #expect(recorded.httpMethod == "GET")
        #expect(recorded.url?.path == "/v1/feeds/subscriptions/\(subID)/articles")
        #expect(recorded.url?.query == "limit=100")
    }

    @Test("triggerManualFeedRefresh decodes 202 Accepted, 429 RATE_LIMITED + Retry-After, 402 TIER_REQUIRED, and 404 FEATURE_DISABLED")
    func decodesManualFeedRefreshOutcomes() async throws {
        let subID = "11111111-1111-1111-1111-111111111111"

        func makeClient(status: Int, headers: [String: String] = [:], body: String) -> ReaderPodAPIClient {
            let transport = StubHTTPTransport { request in
                var allHeaders = ["Content-Type": "application/json"]
                for (k, v) in headers { allHeaders[k] = v }
                let resp = HTTPURLResponse(
                    url: request.url!,
                    statusCode: status,
                    httpVersion: nil,
                    headerFields: allHeaders
                )!
                return (Data(body.utf8), resp)
            }
            return ReaderPodAPIClient(
                baseURL: URL(string: "https://api.example.test/v1")!,
                tokenProvider: StaticAuthTokenProvider(token: "test-token"),
                transport: transport
            )
        }

        // 202 Accepted
        let acceptedClient = makeClient(
            status: 202,
            body: """
            {"status":"queued","subscription_id":"\(subID)","feed_source_id":"src-1","next_allowed_at":"2026-12-22T20:15:00Z"}
            """
        )
        let accepted = try await acceptedClient.triggerManualFeedRefresh(subscriptionID: subID)
        guard case .queued(let dto) = accepted else {
            Issue.record("Expected .queued, got \(accepted)")
            return
        }
        #expect(dto.status == "queued")
        #expect(dto.feedSourceID == "src-1")
        #expect(dto.nextAllowedAt != nil)

        // 429 RATE_LIMITED with Retry-After + next_allowed_at
        let rateLimitedClient = makeClient(
            status: 429,
            headers: ["Retry-After": "420"],
            body: """
            {"code":"RATE_LIMITED","message":"Cooldown active","retry_after_seconds":420,"next_allowed_at":"2026-12-22T20:07:00Z"}
            """
        )
        let rateLimited = try await rateLimitedClient.triggerManualFeedRefresh(subscriptionID: subID)
        guard case .rateLimited(let retryAfter, let nextAt, let msg) = rateLimited else {
            Issue.record("Expected .rateLimited, got \(rateLimited)")
            return
        }
        #expect(retryAfter == 420)
        #expect(nextAt != nil)
        #expect(msg == "Cooldown active")

        // 402 TIER_REQUIRED
        let tierClient = makeClient(
            status: 402,
            body: #"{"code":"TIER_REQUIRED","message":"Pro required"}"#
        )
        let tierResult = try await tierClient.triggerManualFeedRefresh(subscriptionID: subID)
        #expect(tierResult == .tierRequired(message: "Pro required"))

        // 404 FEATURE_DISABLED
        let disabledClient = makeClient(
            status: 404,
            body: #"{"code":"FEATURE_DISABLED","message":"Manual source refresh is currently disabled."}"#
        )
        let disabledResult = try await disabledClient.triggerManualFeedRefresh(subscriptionID: subID)
        #expect(disabledResult == .featureDisabled(message: "Manual source refresh is currently disabled."))

        // 429 RATE_LIMITED with RFC 9110 HTTP-date Retry-After header and NO JSON retry_after_seconds
        let futureDate = Date().addingTimeInterval(300)
        let httpDateFormatter = DateFormatter()
        httpDateFormatter.locale = Locale(identifier: "en_US_POSIX")
        httpDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        httpDateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let httpDateHeader = httpDateFormatter.string(from: futureDate)
        let httpDateClient = makeClient(
            status: 429,
            headers: ["Retry-After": httpDateHeader],
            body: #"{"code":"RATE_LIMITED","message":"Cooldown via HTTP-date"}"#
        )
        let httpDateResult = try await httpDateClient.triggerManualFeedRefresh(subscriptionID: subID)
        guard case .rateLimited(let parsedSecs, let parsedNextAt, let parsedMsg) = httpDateResult else {
            Issue.record("Expected .rateLimited for HTTP-date Retry-After, got \(httpDateResult)")
            return
        }
        #expect(parsedSecs >= 280 && parsedSecs <= 305)
        #expect(parsedNextAt != nil)
        #expect(parsedMsg == "Cooldown via HTTP-date")
    }

    @Test("parseRetryAfterHeader handles delay-seconds, IMF-fixdate, RFC 850, and clamps non-positive deltas safely")
    func parsesRetryAfterDelaySecondsAndHTTPDates() throws {
        let now = try Date("2026-12-22T20:00:00Z", strategy: .iso8601)

        // Integer delay-seconds
        let delay = try #require(ReaderPodAPIClient.parseRetryAfterHeader("420", now: now))
        #expect(delay.seconds == 420)

        // Zero / negative delay clamps safely to 1
        let zeroDelay = try #require(ReaderPodAPIClient.parseRetryAfterHeader("0", now: now))
        #expect(zeroDelay.seconds == 1)
        let negDelay = try #require(ReaderPodAPIClient.parseRetryAfterHeader("-15", now: now))
        #expect(negDelay.seconds == 1)

        // RFC 9110 IMF-fixdate (+15 minutes)
        let imf = try #require(
            ReaderPodAPIClient.parseRetryAfterHeader("Tue, 22 Dec 2026 20:15:00 GMT", now: now)
        )
        #expect(imf.seconds == 900)
        #expect(abs((imf.targetDate?.timeIntervalSince(now) ?? 0) - 900) < 1)

        // Obsolete RFC 850 date (+10 minutes)
        let rfc850 = try #require(
            ReaderPodAPIClient.parseRetryAfterHeader("Tuesday, 22-Dec-26 20:10:00 GMT", now: now)
        )
        #expect(rfc850.seconds == 600)

        // Past HTTP-date clamps safely to 1s
        let past = try #require(
            ReaderPodAPIClient.parseRetryAfterHeader("Tue, 22 Dec 2026 19:50:00 GMT", now: now)
        )
        #expect(past.seconds == 1)

        // Invalid / empty returns nil
        #expect(ReaderPodAPIClient.parseRetryAfterHeader("", now: now) == nil)
        #expect(ReaderPodAPIClient.parseRetryAfterHeader("not-a-date", now: now) == nil)
    }

    // MARK: - Deterministic Cloud-vs-Local Inbox Deduplication

    @Test("Reconciles cold-subscribe local entries with cloud LibraryItemDTOs producing 0 duplicates and preserving user state")
    func reconcilesCloudVsLocalInboxWithZeroDuplicates() {
        let baseDate = Date(timeIntervalSince1970: 1_766_100_000)
        let localItems: [CloudLocalInboxItemSnapshot] = [
            // Cold-subscribe local RSS item with tracking params, local ID, user progress + tags + note + moved to Queue
            CloudLocalInboxItemSnapshot(
                id: "rss-local-1",
                articleID: "feed-local-1",
                canonicalURL: "http://www.sspai.com/post/1001/?utm_source=rss&fbclid=xyz#top",
                state: .queue,
                progressRatio: 0.65,
                progressLocatorID: "blk_v1_0005",
                isFavorite: true,
                isPinned: true,
                tags: ["Reading", "Tech"],
                note: "Important insight from local read",
                queueOrder: 512,
                savedAt: baseDate
            ),
            // Already-synced item matched by server ID
            CloudLocalInboxItemSnapshot(
                id: "server-item-2",
                articleID: "server-art-2",
                canonicalURL: "https://sspai.com/post/1002",
                state: .archive,
                progressRatio: 1.0,
                tags: ["done"],
                savedAt: baseDate
            ),
            // Protected Zone C private newsletter sharing a URL must NOT be collided with public RSS
            CloudLocalInboxItemSnapshot(
                id: "gmail-private-3",
                articleID: "gmail-art-3",
                canonicalURL: "https://sspai.com/post/1003",
                state: .inbox,
                isProtectedPrivateOrAuthorized: true
            )
        ]

        func makeCloudDTO(
            id: String,
            articleID: String,
            url: String,
            title: String,
            state: LibraryState = .inbox,
            progress: Double = 0,
            tags: [String] = []
        ) -> LibraryItemDTO {
            LibraryItemDTO(
                id: id,
                articleID: articleID,
                state: state,
                queueOrder: 0,
                isPinned: false,
                isFavorite: false,
                tags: tags,
                note: "",
                progressLocatorID: nil,
                progressRatio: progress,
                savedVia: .rss,
                importStatus: .ready,
                savedAt: baseDate.addingTimeInterval(600),
                article: ArticleSummaryDTO(
                    id: articleID,
                    sourceType: .web,
                    canonicalURL: url,
                    sourceDomain: "sspai.com",
                    title: title,
                    authors: ["Matrix机器人"],
                    publishedAt: baseDate,
                    detectedLanguage: "zh-Hans",
                    accessState: .publicFull,
                    wordCount: 800,
                    contentVersion: 1
                )
            )
        }

        let cloudItems: [LibraryItemDTO] = [
            // Matches local[0] by normalized canonical URL
            makeCloudDTO(
                id: "server-uuid-1",
                articleID: "server-art-1",
                url: "https://sspai.com/post/1001",
                title: "Post 1001",
                state: .inbox,
                progress: 0.1,
                tags: ["tech", "cloud-tag"]
            ),
            // Duplicate of the same URL in the same batch — must be skipped!
            makeCloudDTO(
                id: "server-uuid-1-dup",
                articleID: "server-art-1-dup",
                url: "https://sspai.com/post/1001/",
                title: "Post 1001 Duplicate"
            ),
            // Matches local[1] by server ID
            makeCloudDTO(
                id: "server-item-2",
                articleID: "server-art-2",
                url: "https://sspai.com/post/1002",
                title: "Post 1002",
                state: .inbox
            ),
            // Public RSS item with same URL as protected Zone C item -> stays separate (fresh)
            makeCloudDTO(
                id: "server-item-3",
                articleID: "server-art-3",
                url: "https://sspai.com/post/1003",
                title: "Post 1003 Public"
            ),
            // Brand-new cloud item
            makeCloudDTO(
                id: "server-item-4",
                articleID: "server-art-4",
                url: "https://sspai.com/post/1004",
                title: "Post 1004 Fresh"
            )
        ]

        let plan = CloudLocalInboxDeduplicator.reconcile(localItems: localItems, cloudItems: cloudItems)

        #expect(plan.matchedUpdates.count == 2)
        #expect(plan.duplicateCloudIndicesSkipped == [1])
        #expect(plan.freshCloudIndices == [3, 4])

        let firstMatch = plan.matchedUpdates[0]
        #expect(firstMatch.localIndex == 0)
        #expect(firstMatch.cloudIndex == 0)
        #expect(firstMatch.matchedBy == .canonicalURL)
        #expect(firstMatch.preservedUserState.state == .queue)
        #expect(firstMatch.preservedUserState.progressRatio == 0.65)
        #expect(firstMatch.preservedUserState.progressLocatorID == "blk_v1_0005")
        #expect(firstMatch.preservedUserState.isFavorite == true)
        #expect(firstMatch.preservedUserState.isPinned == true)
        #expect(firstMatch.preservedUserState.tags == ["reading", "tech", "cloud-tag"])
        #expect(firstMatch.preservedUserState.note == "Important insight from local read")
        #expect(firstMatch.preservedUserState.queueOrder == 512)

        let secondMatch = plan.matchedUpdates[1]
        #expect(secondMatch.localIndex == 1)
        #expect(secondMatch.cloudIndex == 2)
        #expect(secondMatch.matchedBy == .serverID)
        #expect(secondMatch.preservedUserState.state == .archive)
        #expect(secondMatch.preservedUserState.progressRatio == 1.0)
    }
}

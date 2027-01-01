import Foundation

public protocol AuthTokenProvider: Sendable {
    func bearerToken() async throws -> String?
}

public struct StaticAuthTokenProvider: AuthTokenProvider {
    private let token: String?

    public init(token: String?) {
        self.token = token
    }

    public func bearerToken() async throws -> String? {
        token
    }
}

public struct ClosureAuthTokenProvider: AuthTokenProvider {
    private let provider: @Sendable () async throws -> String?

    public init(_ provider: @escaping @Sendable () async throws -> String?) {
        self.provider = provider
    }

    public func bearerToken() async throws -> String? {
        try await provider()
    }
}

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPTransport {}

public enum ReaderPodAPIError: Error, Equatable, Sendable {
    case invalidURL(String)
    case invalidIdempotencyKey(String)
    case missingAuthToken
    case invalidHTTPResponse
    case serverError(statusCode: Int, error: APIErrorResponse)
    case unexpectedStatusCode(statusCode: Int, body: String)
    case decodingFailed(String)
}

public struct ImportContentRequest: Codable, Equatable, Sendable {
    public let url: String
    public let savedVia: SavedVia
    public let tags: [String]?
    public let note: String?
    public let xSaveMode: XSaveMode?

    enum CodingKeys: String, CodingKey {
        case url
        case savedVia = "saved_via"
        case tags
        case note
        case xSaveMode = "x_save_mode"
    }

    public init(
        url: String,
        savedVia: SavedVia = .manual,
        tags: [String]? = nil,
        note: String? = nil,
        xSaveMode: XSaveMode? = nil
    ) {
        self.url = url
        self.savedVia = savedVia
        self.tags = tags
        self.note = note
        self.xSaveMode = xSaveMode
    }
}

public struct LibraryItemsQuery: Equatable, Sendable {
    public var state: LibraryState?
    public var sourceType: SourceType?
    public var readStatus: ReadStatus?
    public var maxMinutes: Int?
    public var favorite: Bool?
    public var tag: String?
    public var sort: LibrarySortOrder
    public var query: String?
    public var cursor: String?

    public init(
        state: LibraryState? = nil,
        sourceType: SourceType? = nil,
        readStatus: ReadStatus? = nil,
        maxMinutes: Int? = nil,
        favorite: Bool? = nil,
        tag: String? = nil,
        sort: LibrarySortOrder = .manual,
        query: String? = nil,
        cursor: String? = nil
    ) {
        self.state = state
        self.sourceType = sourceType
        self.readStatus = readStatus
        self.maxMinutes = maxMinutes
        self.favorite = favorite
        self.tag = tag
        self.sort = sort
        self.query = query
        self.cursor = cursor
    }
}

public struct BulkUpdateLibraryItemsRequest: Codable, Equatable, Sendable {
    public let itemIDs: [String]
    public let action: BulkActionKind
    public let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case itemIDs = "item_ids"
        case action
        case tags
    }

    public init(itemIDs: [String], action: BulkActionKind, tags: [String]? = nil) {
        self.itemIDs = itemIDs
        self.action = action
        self.tags = tags
    }
}

public struct UpdateLibraryItemPatch: Codable, Equatable, Sendable {
    public var state: LibraryState?
    public var queueOrder: Double?
    public var isPinned: Bool?
    public var isFavorite: Bool?
    public var tags: [String]?
    public var note: String?
    public var progressLocatorID: String?
    public var clearProgressLocator: Bool
    public var progressRatio: Double?

    enum CodingKeys: String, CodingKey {
        case state
        case queueOrder = "queue_order"
        case isPinned = "is_pinned"
        case isFavorite = "is_favorite"
        case tags
        case note
        case progressLocatorID = "progress_locator_id"
        case progressRatio = "progress_ratio"
    }

    public init(
        state: LibraryState? = nil,
        queueOrder: Double? = nil,
        isPinned: Bool? = nil,
        isFavorite: Bool? = nil,
        tags: [String]? = nil,
        note: String? = nil,
        progressLocatorID: String? = nil,
        clearProgressLocator: Bool = false,
        progressRatio: Double? = nil
    ) {
        self.state = state
        self.queueOrder = queueOrder
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.tags = tags
        self.note = note
        self.progressLocatorID = progressLocatorID
        self.clearProgressLocator = clearProgressLocator
        self.progressRatio = progressRatio
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(state, forKey: .state)
        try container.encodeIfPresent(queueOrder, forKey: .queueOrder)
        try container.encodeIfPresent(isPinned, forKey: .isPinned)
        try container.encodeIfPresent(isFavorite, forKey: .isFavorite)
        try container.encodeIfPresent(tags, forKey: .tags)
        try container.encodeIfPresent(note, forKey: .note)
        if clearProgressLocator {
            try container.encodeNil(forKey: .progressLocatorID)
        } else {
            try container.encodeIfPresent(progressLocatorID, forKey: .progressLocatorID)
        }
        try container.encodeIfPresent(progressRatio, forKey: .progressRatio)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.state = try container.decodeIfPresent(LibraryState.self, forKey: .state)
        self.queueOrder = try container.decodeIfPresent(Double.self, forKey: .queueOrder)
        self.isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned)
        self.isFavorite = try container.decodeIfPresent(Bool.self, forKey: .isFavorite)
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags)
        self.note = try container.decodeIfPresent(String.self, forKey: .note)
        self.progressLocatorID = try container.decodeIfPresent(String.self, forKey: .progressLocatorID)
        self.clearProgressLocator = false
        self.progressRatio = try container.decodeIfPresent(Double.self, forKey: .progressRatio)
    }
}

private struct SubscribeFeedRequest: Codable, Sendable {
    let feedURL: String

    enum CodingKeys: String, CodingKey {
        case feedURL = "feed_url"
    }
}

public protocol ImportSubmitting: Sendable {
    func importContentUrl(
        _ request: ImportContentRequest,
        idempotencyKey: String
    ) async throws -> ImportResponseDTO
}

public final class ReaderPodAPIClient: ImportSubmitting, Sendable {
    public let baseURL: URL
    private let tokenProvider: any AuthTokenProvider
    private let transport: any HTTPTransport
    private let requireAuthToken: Bool

    public init(
        baseURL: URL,
        tokenProvider: any AuthTokenProvider,
        transport: any HTTPTransport = ReaderPodURLSessions.api,
        requireAuthToken: Bool = true
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.transport = transport
        self.requireAuthToken = requireAuthToken
    }

    /// Explicit first-use setup with the verified Clerk session and no client-proposed identity.
    public func initializeProductAccount() async throws {
        struct Receipt: Decodable {
            let policy: String
            let ready: Bool
        }
        var request = try await buildRequest(
            method: "POST", path: "/users/session/initialize", body: Data("{}".utf8)
        )
        guard request.value(forHTTPHeaderField: "Authorization") != nil else {
            throw ReaderPodAPIError.missingAuthToken
        }
        request.setValue("account-v1", forHTTPHeaderField: "X-ReaderPod-Onboarding")
        request.timeoutInterval = 8
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        try Task.checkCancellation()
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              data.count <= 1_024 else { throw ReaderPodAPIError.invalidHTTPResponse }
        let cache = Set((http.value(forHTTPHeaderField: "Cache-Control") ?? "")
            .lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        let vary = (http.value(forHTTPHeaderField: "Vary") ?? "")
            .lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard cache.contains("private"), cache.contains("no-store"), !cache.contains("public"),
              vary.contains("authorization") else { throw ReaderPodAPIError.invalidHTTPResponse }
        guard http.statusCode == 200 else {
            throw ReaderPodAPIError.unexpectedStatusCode(statusCode: http.statusCode, body: "")
        }
        guard let value = try? Self.makeDecoder().decode(Receipt.self, from: data),
              value.policy == "readerpod-account-v1", value.ready else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
    }

    // MARK: - Imports

    public func importContentUrl(
        _ payload: ImportContentRequest,
        idempotencyKey: String = UUID().uuidString
    ) async throws -> ImportResponseDTO {
        guard (8...128).contains(idempotencyKey.count) else {
            throw ReaderPodAPIError.invalidIdempotencyKey(idempotencyKey)
        }
        let body = try Self.makeEncoder().encode(payload)
        return try await sendJSON(
            method: "POST",
            path: "/library/imports",
            body: body,
            extraHeaders: ["Idempotency-Key": idempotencyKey],
            expectedStatuses: [200, 201]
        )
    }

    public func getImportJobStatus(jobID: String) async throws -> ImportJobDTO {
        let escaped = Self.escapePathComponent(jobID)
        return try await sendJSON(
            method: "GET",
            path: "/library/imports/\(escaped)",
            expectedStatuses: [200]
        )
    }

    // MARK: - Library Items

    public func listLibraryItems(query: LibraryItemsQuery = LibraryItemsQuery()) async throws -> LibraryItemListResponseDTO {
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "sort", value: query.sort.rawValue)
        ]
        if let state = query.state {
            queryItems.append(URLQueryItem(name: "state", value: state.rawValue))
        }
        if let sourceType = query.sourceType {
            queryItems.append(URLQueryItem(name: "source_type", value: sourceType.rawValue))
        }
        if let readStatus = query.readStatus {
            queryItems.append(URLQueryItem(name: "read_status", value: readStatus.rawValue))
        }
        if let maxMinutes = query.maxMinutes {
            queryItems.append(URLQueryItem(name: "max_minutes", value: String(maxMinutes)))
        }
        if let favorite = query.favorite {
            queryItems.append(URLQueryItem(name: "favorite", value: favorite ? "true" : "false"))
        }
        if let tag = query.tag, !tag.isEmpty {
            queryItems.append(URLQueryItem(name: "tag", value: tag))
        }
        if let q = query.query, !q.isEmpty {
            queryItems.append(URLQueryItem(name: "q", value: q))
        }
        if let cursor = query.cursor, !cursor.isEmpty {
            queryItems.append(URLQueryItem(name: "cursor", value: cursor))
        }

        return try await sendJSON(
            method: "GET",
            path: "/library/items",
            queryItems: queryItems,
            expectedStatuses: [200]
        )
    }

    public func bulkUpdateLibraryItems(_ payload: BulkUpdateLibraryItemsRequest) async throws -> BulkUpdateResponseDTO {
        let body = try Self.makeEncoder().encode(payload)
        return try await sendJSON(
            method: "POST",
            path: "/library/items/bulk",
            body: body,
            expectedStatuses: [200]
        )
    }

    public func updateLibraryItem(itemID: String, patch: UpdateLibraryItemPatch) async throws -> LibraryItemDTO {
        let escaped = Self.escapePathComponent(itemID)
        let body = try Self.makeEncoder().encode(patch)
        return try await sendJSON(
            method: "PATCH",
            path: "/library/items/\(escaped)",
            body: body,
            expectedStatuses: [200]
        )
    }

    public func deleteLibraryItem(itemID: String) async throws {
        let escaped = Self.escapePathComponent(itemID)
        try await sendEmpty(
            method: "DELETE",
            path: "/library/items/\(escaped)",
            expectedStatuses: [204]
        )
    }

    /// Exact owner-scoped metadata for a server-approved stored-edition hint.
    public func getLibraryItem(itemID: String) async throws -> LibraryItemDTO {
        let escaped = Self.escapePathComponent(itemID)
        return try await sendJSON(method: "GET", path: "/library/items/\(escaped)", expectedStatuses: [200])
    }

    public func getArticleContent(
        itemID: String,
        preferMarkdown: Bool = true
    ) async throws -> ArticleContentPayload {
        let escaped = Self.escapePathComponent(itemID)
        let extraHeaders: [String: String] = preferMarkdown
            ? ["X-ReaderPod-Content-Format": "markdown_v1"]
            : [:]
        return try await sendJSON(
            method: "GET",
            path: "/library/items/\(escaped)/content",
            extraHeaders: extraHeaders,
            expectedStatuses: [200]
        )
    }

    // MARK: - RSS/Atom Feeds

    public func listFeedSubscriptions() async throws -> [FeedSubscriptionDTO] {
        let response: FeedSubscriptionListResponseDTO = try await sendJSON(
            method: "GET",
            path: "/feeds/subscriptions",
            expectedStatuses: [200]
        )
        return response.subscriptions
    }

    public func subscribeFeed(feedURL: String) async throws -> FeedSubscriptionDTO {
        let body = try Self.makeEncoder().encode(SubscribeFeedRequest(feedURL: feedURL))
        return try await sendJSON(
            method: "POST",
            path: "/feeds/subscriptions",
            body: body,
            expectedStatuses: [201]
        )
    }

    public func unsubscribeFeed(subscriptionID: String) async throws {
        let escaped = Self.escapePathComponent(subscriptionID)
        try await sendEmpty(
            method: "DELETE",
            path: "/feeds/subscriptions/\(escaped)",
            expectedStatuses: [204]
        )
    }

    /// Fetches authoritative articles attributed to a followed `FeedSubscription` via server-side
    /// `FeedSourceArticle` foreign-key links (`GET /v1/feeds/subscriptions/{subscription_id}/articles`).
    public func fetchFeedSubscriptionArticles(
        subscriptionID: String,
        limit: Int = 50
    ) async throws -> FeedSubscriptionArticlesResponseDTO {
        let escaped = Self.escapePathComponent(subscriptionID)
        let clampedLimit = min(max(limit, 1), 100)
        return try await sendJSON(
            method: "GET",
            path: "/feeds/subscriptions/\(escaped)/articles",
            queryItems: [URLQueryItem(name: "limit", value: String(clampedLimit))],
            expectedStatuses: [200]
        )
    }

    /// Triggers an optional Pro single-source manual feed refresh (`POST /v1/feeds/subscriptions/{subscription_id}/refresh`),
    /// decoding `202 Accepted`, `429 RATE_LIMITED` (with `Retry-After` / `next_allowed_at`),
    /// `402 TIER_REQUIRED`, `404 FEATURE_DISABLED` / `NOT_FOUND`, and `503 SERVICE_UNAVAILABLE`.
    public func triggerManualFeedRefresh(
        subscriptionID: String
    ) async throws -> ManualFeedRefreshOutcome {
        struct ManualRefreshErrorPayload: Decodable {
            let code: String?
            let message: String?
            let retryAfterSeconds: Int?
            let nextAllowedAt: Date?

            enum CodingKeys: String, CodingKey {
                case code
                case message
                case retryAfterSeconds = "retry_after_seconds"
                case nextAllowedAt = "next_allowed_at"
            }
        }

        let escaped = Self.escapePathComponent(subscriptionID)
        let request = try await buildRequest(
            method: "POST",
            path: "/feeds/subscriptions/\(escaped)/refresh"
        )
        let (data, response) = try await transport.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }

        let decoder = Self.makeDecoder()
        switch http.statusCode {
        case 202:
            do {
                let accepted = try decoder.decode(ManualFeedRefreshAcceptedDTO.self, from: data)
                return .queued(accepted)
            } catch {
                throw ReaderPodAPIError.decodingFailed(String(describing: error))
            }
        case 429:
            let payload = try? decoder.decode(ManualRefreshErrorPayload.self, from: data)
            let now = Date()
            let parsedHeader = Self.parseRetryAfterHeader(
                http.value(forHTTPHeaderField: "Retry-After"),
                now: now
            )
            let retryAfter = max(1, payload?.retryAfterSeconds ?? parsedHeader?.seconds ?? 900)
            let nextAllowedAt = payload?.nextAllowedAt
                ?? parsedHeader?.targetDate
                ?? now.addingTimeInterval(TimeInterval(retryAfter))
            let message = payload?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "This source was refreshed recently. Please try again later."
            return .rateLimited(
                retryAfterSeconds: retryAfter,
                nextAllowedAt: nextAllowedAt,
                message: message
            )
        case 402:
            let payload = try? decoder.decode(ManualRefreshErrorPayload.self, from: data)
            let message = payload?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "Manual source refresh requires an active Pro plan."
            return .tierRequired(message: message)
        case 404:
            let payload = try? decoder.decode(ManualRefreshErrorPayload.self, from: data)
            let code = payload?.code?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            let message = payload?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "Feed subscription not found."
            if code == "FEATURE_DISABLED" {
                return .featureDisabled(message: message)
            }
            return .notFound(message: message)
        case 503:
            let payload = try? decoder.decode(ManualRefreshErrorPayload.self, from: data)
            let message = payload?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "Manual refresh is temporarily unavailable."
            return .serviceUnavailable(message: message)
        default:
            _ = try validateStatus(data: data, response: response, expectedStatuses: [202])
            throw ReaderPodAPIError.unexpectedStatusCode(
                statusCode: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }
    }

    // MARK: - Delta Sync

    /// Pulls incremental cloud sync deltas (`GET /v1/sync/pull`).
    public func pullSyncChanges(
        cursor: Int64,
        deviceID: String,
        limit: Int = 100,
        articleCorrections: Bool = false
    ) async throws -> SyncPullResponseDTO {
        let clampedLimit = min(max(limit, 1), 200)
        var query = [
            URLQueryItem(name: "cursor", value: String(max(0, cursor))),
            URLQueryItem(name: "device_id", value: deviceID),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        if articleCorrections { query.append(URLQueryItem(name: "article_corrections", value: "true")) }
        return try await sendJSON(
            method: "GET",
            path: "/sync/pull",
            queryItems: query,
            expectedStatuses: [200]
        )
    }

    // MARK: - Folio Reading Memory (`MEMORY.md`)

    public func getFolioMemory() async throws -> FolioMemoryDocumentDTO {
        try await sendJSON(
            method: "GET",
            path: "/folio/memory",
            expectedStatuses: [200]
        )
    }

    public func updateFolioMemory(_ payload: FolioMemoryUpdateRequest) async throws -> FolioMemoryDocumentDTO {
        let body = try Self.makeEncoder().encode(payload)
        return try await sendJSON(
            method: "PUT",
            path: "/folio/memory",
            body: body,
            expectedStatuses: [200]
        )
    }

    public func distillFolioMemory(
        _ payload: FolioMemoryDistillRequest = FolioMemoryDistillRequest()
    ) async throws -> FolioMemoryDistillResponseDTO {
        let body = try Self.makeEncoder().encode(payload)
        return try await sendJSON(
            method: "POST",
            path: "/folio/memory/distill",
            body: body,
            expectedStatuses: [200]
        )
    }

    // MARK: - Hacker News Dual-Core Discussion

    /// Creates a `ReaderPodAPIClient` backed by `ResilientHTTPClient` over the private redirect-rejecting session.
    public static func resilient(
        baseURL: URL,
        tokenProvider: any AuthTokenProvider,
        configuration: ResilientHTTPClientConfiguration = ResilientHTTPClientConfiguration(
            defaultTimeout: 30,
            maxRetries: 1,
            baseBackoffSeconds: 0.4,
            maxBackoffSeconds: 3.0
        ),
        requireAuthToken: Bool = true
    ) -> ReaderPodAPIClient {
        let resilientTransport = ResilientHTTPClient(
            configuration: configuration,
            transport: ReaderPodURLSessions.api,
            streamingSession: ReaderPodURLSessions.api
        )
        return ReaderPodAPIClient(
            baseURL: baseURL,
            tokenProvider: tokenProvider,
            transport: resilientTransport,
            requireAuthToken: requireAuthToken
        )
    }

    public func lookupHNDiscussion(
        url: String? = nil,
        hnID: Int? = nil
    ) async throws -> HNDiscussionLookupResponse {
        var queryItems: [URLQueryItem] = []
        if let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            queryItems.append(URLQueryItem(name: "url", value: url))
        }
        if let hnID, hnID > 0 {
            queryItems.append(URLQueryItem(name: "hn_id", value: String(hnID)))
        }
        return try await sendJSON(
            method: "GET",
            path: "/hn/lookup",
            queryItems: queryItems,
            expectedStatuses: [200]
        )
    }

    public func fetchHNDiscussionDigest(
        hnID: Int,
        targetLang: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> HNDiscussionDigestDTO {
        let payload = HNDiscussionDigestRequest(
            hnID: hnID,
            targetLang: targetLang,
            forceRefresh: forceRefresh ? true : nil
        )
        let body = try Self.makeEncoder().encode(payload)
        return try await sendJSON(
            method: "POST",
            path: "/hn/digest",
            body: body,
            expectedStatuses: [200],
            handlesReaderAIAdmission: true
        )
    }

    public func translateHNComments(
        hnID: Int,
        commentIDs: [Int],
        targetLang: String
    ) async throws -> HNCommentTranslationResponse {
        let payload = HNTranslateCommentsRequest(
            hnID: hnID,
            commentIDs: commentIDs,
            targetLang: targetLang
        )
        let body = try Self.makeEncoder().encode(payload)
        return try await sendJSON(
            method: "POST",
            path: "/hn/translate-comments",
            body: body,
            expectedStatuses: [200],
            handlesReaderAIAdmission: true
        )
    }

    // MARK: - Request Execution

    private func buildRequest(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> URLRequest {
        let cleanBase = baseURL.absoluteString.hasSuffix("/")
            ? String(baseURL.absoluteString.dropLast())
            : baseURL.absoluteString
        let cleanPath = path.hasPrefix("/") ? path : "/\(path)"

        guard var components = URLComponents(string: cleanBase + cleanPath) else {
            throw ReaderPodAPIError.invalidURL(cleanBase + cleanPath)
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let finalURL = components.url else {
            throw ReaderPodAPIError.invalidURL(cleanBase + cleanPath)
        }

        var request = URLRequest(url: finalURL)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let token = try await tokenProvider.bearerToken()
        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else if requireAuthToken {
            throw ReaderPodAPIError.missingAuthToken
        }

        for (header, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: header)
        }
        return request
    }

    private func sendJSON<T: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        extraHeaders: [String: String] = [:],
        expectedStatuses: Set<Int>,
        handlesReaderAIAdmission: Bool = false
    ) async throws -> T {
        let request = try await buildRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            body: body,
            extraHeaders: extraHeaders
        )
        let data: Data
        let response: URLResponse
        if handlesReaderAIAdmission, let resilient = transport as? ResilientHTTPClient {
            (data, response) = try await resilient.data(for: request, handlingTranslationAdmission: true)
        } else {
            (data, response) = try await transport.data(for: request)
        }
        if handlesReaderAIAdmission, let http = response as? HTTPURLResponse,
           let quota = EdgeQuotaError.parseReaderAIAdmission(response: http, data: data) {
            throw quota
        }
        let statusCode = try validateStatus(data: data, response: response, expectedStatuses: expectedStatuses)
        _ = statusCode
        do {
            return try Self.makeDecoder().decode(T.self, from: data)
        } catch {
            throw ReaderPodAPIError.decodingFailed(String(describing: error))
        }
    }

    private func sendEmpty(
        method: String,
        path: String,
        expectedStatuses: Set<Int>
    ) async throws {
        let request = try await buildRequest(method: method, path: path)
        let (data, response) = try await transport.data(for: request)
        _ = try validateStatus(data: data, response: response, expectedStatuses: expectedStatuses)
    }

    private func validateStatus(
        data: Data,
        response: URLResponse,
        expectedStatuses: Set<Int>
    ) throws -> Int {
        guard let http = response as? HTTPURLResponse else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        if expectedStatuses.contains(http.statusCode) {
            return http.statusCode
        }
        if let apiError = try? Self.makeDecoder().decode(APIErrorResponse.self, from: data) {
            throw ReaderPodAPIError.serverError(statusCode: http.statusCode, error: apiError)
        }
        let rawBody = String(data: data, encoding: .utf8) ?? ""
        throw ReaderPodAPIError.unexpectedStatusCode(statusCode: http.statusCode, body: rawBody)
    }

    private static func escapePathComponent(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }

    /// Parses an RFC 9110 `Retry-After` HTTP header supporting both integer delay-seconds
    /// and HTTP-date values (IMF-fixdate, RFC 850, and ANSI C `asctime`).
    /// Clamps non-positive deltas safely to `1` second.
    public static func parseRetryAfterHeader(
        _ rawHeader: String?,
        now: Date = Date()
    ) -> (seconds: Int, targetDate: Date?)? {
        guard let trimmed = rawHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if let delaySeconds = Int(trimmed) {
            let clamped = max(1, delaySeconds)
            return (clamped, now.addingTimeInterval(TimeInterval(clamped)))
        }
        let posixLocale = Locale(identifier: "en_US_POSIX")
        let utc = TimeZone(secondsFromGMT: 0) ?? .gmt
        let normalizedSpaces = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let strategies: [Date.ParseStrategy] = [
            // IMF-fixdate (RFC 9110): "Tue, 22 Dec 2026 12:15:00 GMT"
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .specificName(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .defaultDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .specificName(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated), \(day: .twoDigits) \(month: .abbreviated) \(year: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .iso8601(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            // Obsolete RFC 850: "Tuesday, 22-Dec-26 12:15:00 GMT"
            Date.ParseStrategy(
                format: "\(weekday: .wide), \(day: .twoDigits)-\(month: .abbreviated)-\(year: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(timeZone: .specificName(.short))",
                locale: posixLocale,
                timeZone: utc
            ),
            // ANSI C asctime(): "Tue Dec 22 12:15:00 2026" (also handles double-space single-digit days via normalizedSpaces)
            Date.ParseStrategy(
                format: "\(weekday: .abbreviated) \(month: .abbreviated) \(day: .defaultDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits) \(year: .defaultDigits)",
                locale: posixLocale,
                timeZone: utc
            )
        ]
        for candidate in [trimmed, normalizedSpaces] {
            for strategy in strategies {
                if let date = try? strategy.parse(candidate) {
                    let delta = date.timeIntervalSince(now)
                    let clampedSeconds = delta > 0 ? max(1, Int(ceil(delta))) : 1
                    let resolvedDate = delta > 0 ? date : now.addingTimeInterval(TimeInterval(clampedSeconds))
                    return (clampedSeconds, resolvedDate)
                }
            }
        }
        return nil
    }

    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            if let date = try? fractional.parse(raw) {
                return date
            }
            let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
            if let date = try? standard.parse(raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(raw)"
            )
        }
        return decoder
    }
}

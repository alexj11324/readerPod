import Foundation

public protocol AuthTokenProvider: Sendable {
    func bearerToken() async throws -> String?
}

/// Only attach a session to a first-party HTTPS API request, not a
/// publisher link, object-storage URL, or marketing route.
public enum ProductAPIOrigin {
    public static func contains(_ url: URL?, base: URL) -> Bool {
        guard let url, base.scheme?.lowercased() == "https", url.scheme?.lowercased() == "https",
              let host = base.host?.lowercased(), url.host?.lowercased() == host,
              (base.port ?? 443) == (url.port ?? 443),
              url.user == nil, url.password == nil, url.fragment == nil,
              let encodedPath = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              encodedPath.split(separator: "/").allSatisfy({ piece in
                  guard let segment = String(piece).removingPercentEncoding else { return false }
                  return segment != "." && segment != ".." &&
                      !segment.contains("/") && !segment.contains("\\")
              }) else { return false }
        let path = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { return false }
        let prefix = "/" + path
        return url.path == prefix || url.path.hasPrefix(prefix + "/")
    }

    /// Mirrors the only two protected content-addressed artwork routes.
    /// Normal publisher/CDN URLs do not receive the ReaderPod account token.
    public static func isManagedEditorialArtwork(_ url: URL, base: URL) -> Bool {
        guard contains(url, base: base),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.query == nil else { return false }
        let root = "/" + base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let path = components.percentEncodedPath
        let prefixes = [root + "/authors/avatar/", root + "/publishers/asset/"]
        guard let prefix = prefixes.first(where: { path.hasPrefix($0) }) else { return false }
        let key = path.dropFirst(prefix.count).split(separator: ".", omittingEmptySubsequences: false)
        return key.count == 2 && key[0].utf8.count == 64 &&
            key[0].utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
            ["avif", "gif", "jpg", "png", "svg", "webp"].contains(String(key[1]))
    }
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
        transport: any HTTPTransport = URLSession.shared,
        requireAuthToken: Bool = true
    ) {
        self.baseURL = baseURL
        self.tokenProvider = tokenProvider
        self.transport = transport
        self.requireAuthToken = requireAuthToken
    }

    /// Deliberate first-use setup after a verified Clerk activation. This
    /// sends no proposed actor, session identifier, device name or billing identity.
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
        request.timeoutInterval = 8
        try Task.checkCancellation()
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              Self.headerContains(http, "Cache-Control", "private"),
              Self.headerContains(http, "Cache-Control", "no-store"),
              !Self.headerContains(http, "Cache-Control", "public"),
              Self.headerContains(http, "Vary", "Authorization"),
              data.count <= 1_024 else { throw ReaderPodAPIError.invalidHTTPResponse }
        guard http.statusCode == 200 else {
            throw ReaderPodAPIError.unexpectedStatusCode(statusCode: http.statusCode, body: "")
        }
        guard let value = try? Self.makeDecoder().decode(Receipt.self, from: data),
              value.policy == "readerpod-account-v1", value.ready else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
    }

    private static func headerContains(_ response: HTTPURLResponse, _ field: String, _ expected: String) -> Bool {
        response.value(forHTTPHeaderField: field)?.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expected
        } ?? false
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
        expectedStatuses: Set<Int>
    ) async throws -> T {
        let request = try await buildRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            body: body,
            extraHeaders: extraHeaders
        )
        let (data, response) = try await transport.data(for: request)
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

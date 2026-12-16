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

/// Only minted by a validated, terminal, item-status refusal. Transport
/// failures, malformed responses and unconfirmed history entries do not qualify.
public struct ReadingStatusRejection: Error, Equatable, Sendable {
    let operationID: String
    let acknowledgementID: String
    let ownerKey: String
    public let code: String
}

public enum ReaderPodAPIError: Error, Equatable, Sendable {
    case invalidURL(String)
    case invalidIdempotencyKey(String)
    case missingAuthToken
    case invalidHTTPResponse
    case serverError(statusCode: Int, error: APIErrorResponse)
    case unexpectedStatusCode(statusCode: Int, body: String)
    case decodingFailed(String)
}

/// Actual same-origin verified public-body response. A listing ID, local revision
/// or a later release is not a substitute for this edition.
public struct PublishedReadingReceipt: Sendable {
    public let data: Data
    public let edition: PublishedReadingEdition?
}

public struct PublishedReadingEdition: Codable, Sendable, Equatable, Hashable {
    public let source: String
    public let digest: String

    public static func isValid(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    fileprivate init(source: String, digest: String) {
        self.source = source
        self.digest = digest
    }

    public func matches(_ source: String) -> Bool {
        self.source.utf8.elementsEqual(source.utf8) && Self.isValid(digest)
    }
}

/// A non-authorizing Save precondition. The catalog lists the requested
/// edition, not a body, a visit, a content grant, or a reading receipt. The
/// server independently checks the publisher and the current catalog.
public struct DiscoverSaveCondition: Codable, Equatable, Sendable {
    let source: String
    let requestedVersion: String

    public init?(source: String, advertisedVersion: String) {
        guard PublishedReadingEdition.isValid(advertisedVersion),
              let url = URL(string: source), url.absoluteString.utf8.elementsEqual(source.utf8),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil, url.fragment == nil else { return nil }
        self.source = source
        requestedVersion = advertisedVersion
    }

    func matches(_ url: String) -> Bool {
        source.utf8.elementsEqual(url.utf8) && Self(source: url, advertisedVersion: requestedVersion) != nil
    }
}

/// A positive, typed continuation response invalidated the previous snapshot.
/// This is not a generic service failure or permission to retry a mutation.
public struct RecentReadingWindowChanged: Error, Sendable {
    fileprivate init() {}
}

public struct ImportContentRequest: Codable, Equatable, Sendable {
    public let url: String
    public let savedVia: SavedVia
    public let tags: [String]?
    public let note: String?
    public let xSaveMode: XSaveMode?
    public private(set) var fromDiscover: Bool?
    public private(set) var publicationVersion: String?

    /// Requests a catalog lookup, not a generic import or a request to
    /// re-fetch a potentially redirected resource. Never send client HTML.
    static func discover(
        _ url: String, edition: PublishedReadingEdition? = nil, condition: DiscoverSaveCondition? = nil
    ) -> Self {
        var request = Self(url: url, savedVia: .manual)
        request.fromDiscover = true
        request.publicationVersion = edition?.digest ?? condition?.requestedVersion
        return request
    }

    enum CodingKeys: String, CodingKey {
        case url
        case savedVia = "saved_via"
        case tags
        case note
        case xSaveMode = "x_save_mode"
        case fromDiscover = "from_discover"
        case publicationVersion = "publication_version"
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

/// Private app-owner authority returned by the matched ReaderPod backend.
public struct ReaderPodSessionOwnerReceipt: Decodable, Equatable, Sendable {
    public let policy: String
    public let ownerHandle: String
    public let billingIdentity: String

    private enum CodingKeys: String, CodingKey {
        case policy
        case ownerHandle = "owner_handle"
        case billingIdentity = "billing_identity"
    }

    public var isValid: Bool {
        let ownerPattern = #/^rp_owner_[0-9a-f]{64}$/#
        let legacyPattern = #/^user_[0-9A-Za-z]{1,96}$/#
        return policy == "readerpod-identity-v1" &&
            ownerHandle.wholeMatch(of: ownerPattern) != nil &&
            (billingIdentity == ownerHandle || billingIdentity.wholeMatch(of: legacyPattern) != nil)
    }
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

    /// Bind one previously scoped operation to one bearer. Recheck the
    /// caller's account lease after suspension and before using this client.
    public func authorizedSnapshot() async throws -> ReaderPodAPIClient {
        guard let token = try await tokenProvider.bearerToken(), !token.isEmpty else {
            throw ReaderPodAPIError.missingAuthToken
        }
        return ReaderPodAPIClient(baseURL: baseURL, tokenProvider: StaticAuthTokenProvider(token: token),
                                  transport: transport)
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

    /// Read-only identity lookup. Unknown owners are held; this never registers a user.
    public func sessionOwnerReceipt() async throws -> ReaderPodSessionOwnerReceipt {
        var request = try await buildRequest(method: "GET", path: "/users/session/owner")
        guard request.value(forHTTPHeaderField: "Authorization") != nil else {
            throw ReaderPodAPIError.missingAuthToken
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.timeoutInterval = 8
        let (data, response) = try await transport.data(for: request)
        let privateReceipt = ReaderPodAPIError.decodingFailed("Unverified session owner receipt")
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == request.url, data.count <= 1_024,
              Self.headerContains(http, "Cache-Control", "private"),
              Self.headerContains(http, "Cache-Control", "no-store"),
              Self.headerContains(http, "Vary", "authorization"),
              let receipt = try? Self.makeDecoder().decode(ReaderPodSessionOwnerReceipt.self, from: data),
              receipt.isValid else { throw privateReceipt }
        return receipt
    }

    private static func headerContains(_ response: HTTPURLResponse, _ field: String, _ expected: String) -> Bool {
        response.value(forHTTPHeaderField: field)?.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expected
        } ?? false
    }

    public func recentReading(after token: String? = nil) async throws -> RecentReadPage {
        var query = [URLQueryItem(name: "entity_type", value: "recent_read"),
                     URLQueryItem(name: "limit", value: "50")]
        if let token { query.append(URLQueryItem(name: "page_token", value: token)) }
        let page: RecentReadPage
        do {
            page = try await sendJSON(
                method: "GET", path: "/sync/snapshot", queryItems: query, expectedStatuses: [200]
            )
        } catch ReaderPodAPIError.unexpectedStatusCode(let status, let body) where status == 409 && token != nil {
            guard body.utf8.count <= 512,
                  let reason = try? JSONDecoder().decode([String: String].self, from: Data(body.utf8)),
                  reason == ["detail": "refresh_recent_history"] else {
                throw ReaderPodAPIError.unexpectedStatusCode(statusCode: status, body: body)
            }
            throw RecentReadingWindowChanged()
        }
        guard page.entityType == "recent_read", page.cursor >= 0, page.items.count <= 50,
              page.items.allSatisfy({ UUID(uuidString: $0.id) != nil && UUID(uuidString: $0.articleID) != nil }),
              Set(page.items.map(\.articleID)).count == page.items.count,
              page.next == nil || (page.next != token && !page.items.isEmpty) else {
            throw ReaderPodAPIError.decodingFailed("Unverified recent reading projection")
        }
        return page
    }

    /// Match the instant that was actually sent. Compare whole seconds in UTC
    /// and the exact fractional component, not the spelling or a rounded Date.
    private static func readingMicroseconds(_ stamp: String) -> Int64? {
        let wire = #/([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]{1,6}))?(Z|[+-][0-9]{2}:[0-5][0-9])/#
        guard let match = stamp.wholeMatch(of: wire),
              let second = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false)
                .parse(String(match.1) + String(match.3)) else { return nil }
        let digits = String(match.2 ?? "")
        guard let micros = Int64(digits + String(repeating: "0", count: 6 - digits.count)) else { return nil }
        return Int64(second.timeIntervalSince1970.rounded()) * 1_000_000 + micros
    }

    /// UI session revalidation is required before and after this operation.
    /// An older backend's HTTP success alone is not a positive receipt.
    public func submitReading(
        _ intent: ReadingIntent, deviceID: String, editionAuthority: ReadingEditionAuthority? = nil,
        isCurrent: @MainActor @Sendable () -> Bool
    ) async throws {
        guard await isCurrent(), !Task.isCancelled else { throw CancellationError() }
        let stamp = intent.observationStamp
            ?? Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(intent.occurredAt)
        let mismatch = ReaderPodAPIError.decodingFailed("Unconfirmed reading change")
        guard !intent.isAwaitingStatusRefresh, !intent.isUnboundLegacyStatus else { throw mismatch }
        if intent.requiresReadEdition == true {
            // Older servers can ignore an unknown field and apply the write.
            // Refuse the entire paired status/history batch before transport.
            guard let editionAuthority, editionAuthority.owner == intent.ownerKey,
                  editionAuthority.client === self else { throw mismatch }
        }
        if let url = intent.canonicalURL, let duration = intent.duration {
            struct Receipt: Decodable {
                let accepted: Bool
                let event_type: String
                let session_id: String
                let publication_version: String?
            }
            let kind = intent.desiredCompletion == true ? "completion" : "valid_read"
            guard intent.publicationEdition?.matches(url) != false else { throw mismatch }
            var message: [String: Any] = [
                "item_url": url, "event_type": kind, "dwell_seconds": duration,
                "session_id": intent.id, "occurred_at": stamp
            ]
            if let edition = intent.publicationEdition { message["publication_version"] = edition.digest }
            let receipt: Receipt = try await sendJSON(
                method: "POST", path: "/discover/reading-events",
                body: JSONSerialization.data(
                    withJSONObject: message, options: intent.publicationEdition == nil ? [] : .sortedKeys
                ), expectedStatuses: [202]
            )
            guard receipt.accepted, receipt.event_type == kind, receipt.session_id == intent.id,
                  receipt.publication_version == intent.publicationEdition?.digest else {
                throw mismatch
            }
            return
        }
        guard let item = intent.itemID, let article = intent.articleID,
              let revision = intent.observedRevision, let version = intent.contentVersion else { throw mismatch }
        var mutations: [[String: Any]] = []
        if let duration = intent.duration {
            let payload: [String: Any] = [
                "library_item_id": item, "article_id": article, "content_version": version,
                "reading_evidence": "foreground-v1", "event_type": "read_session",
                "duration_seconds": duration, "occurred_at": stamp
            ]
            mutations.append([
                "mutation_id": intent.id, "entity_type": "history_event", "entity_id": intent.id,
                "operation": "upsert", "client_ts": stamp, "payload": payload
            ])
        }
        if let completed = intent.desiredCompletion {
            // A downgrade between the snapshot and push must be safe: J20
            // ignores extra keys on the old action but rejects a new action.
            var payload: [String: Any] = ["read_revision": revision]
            payload["read_action"] = completed ? "mark_read_edition_v1" : "mark_unread_edition_v1"
            payload["read_content_version"] = version
            if intent.archiveAfter { payload["state"] = "archive" }
            mutations.append([
                "mutation_id": intent.acknowledgementID, "entity_type": "library_item", "entity_id": item,
                "operation": "upsert", "client_ts": stamp, "payload": payload
            ])
        }
        struct Payload: Decodable {
            let id: String
            let article_id: String?
            let library_item_id: String?
            let reading_evidence: String?
            let event_type: String?
            let duration_seconds: Int?
            let occurred_at: String?
            let is_completed: Bool?
            let read_revision: Int?
            let read_content_version: Int?
            let state: String?
        }
        struct Receipt: Decodable {
            let mutationID: String
            let status: String
            let sequence: Int64?
            let merged: Payload?
            let errorCode: String?
            let explicitlyRejected: Bool

            enum Keys: String, CodingKey {
                case mutation_id, status, server_seq, merged_payload, entity_version, error_code
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Keys.self)
                mutationID = try c.decode(String.self, forKey: .mutation_id)
                status = try c.decode(String.self, forKey: .status)
                sequence = try c.decodeIfPresent(Int64.self, forKey: .server_seq)
                merged = try c.decodeIfPresent(Payload.self, forKey: .merged_payload)
                errorCode = try c.decodeIfPresent(String.self, forKey: .error_code)
                if status == "rejected" {
                    explicitlyRejected = try c.decodeNil(forKey: .server_seq)
                        && c.decodeNil(forKey: .entity_version)
                        && c.decodeNil(forKey: .merged_payload)
                } else {
                    explicitlyRejected = false
                }
            }
        }
        struct Batch: Decodable { let results: [Receipt] }
        // Never let an unacknowledged (or older-server ignored) history
        // write be followed by a status change. Both operations carry the
        // same retry-stable UUIDs and retain their independent meanings.
        guard !mutations.isEmpty else { throw mismatch }
        for mutation in mutations {
            guard await isCurrent(), !Task.isCancelled else { throw CancellationError() }
            let body: [String: Any] = ["device_id": deviceID, "app_version": "reader-v1",
                                      "platform": "ios", "mutations": [mutation]]
            let batch: Batch = try await sendJSON(
                method: "POST", path: "/sync/push",
                body: JSONSerialization.data(withJSONObject: body, options: intent.requiresReadEdition == true ? .sortedKeys : []),
                expectedStatuses: [200]
            )
            guard batch.results.count == 1, let result = batch.results.first,
                  result.mutationID == (mutation["mutation_id"] as? String) else { throw mismatch }
            if result.explicitlyRejected, result.mutationID == intent.acknowledgementID,
               intent.desiredCompletion != nil, let code = result.errorCode,
               ["read_revision_conflict", "stale_progress", "stale_edition"].contains(code) {
                guard await isCurrent(), !Task.isCancelled else { throw CancellationError() }
                throw ReadingStatusRejection(
                    operationID: intent.id, acknowledgementID: intent.acknowledgementID,
                    ownerKey: intent.ownerKey, code: code
                )
            }
            guard result.errorCode == nil, result.status == "applied" || result.status == "duplicate_ignored",
                  (result.sequence ?? 0) > 0, let row = result.merged,
                  row.article_id == article else { throw mismatch }
            if result.mutationID == intent.id, let duration = intent.duration {
                guard row.id == intent.id, row.library_item_id == item,
                      row.reading_evidence == "foreground-v1", row.event_type == "read_session",
                      row.duration_seconds == duration,
                      let expected = Self.readingMicroseconds(stamp), let observed = row.occurred_at,
                      Self.readingMicroseconds(observed) == expected else { throw mismatch }
            } else if result.mutationID == intent.acknowledgementID, let completed = intent.desiredCompletion {
                guard row.id == item, row.is_completed == completed,
                      row.read_revision == revision + 1,
                      intent.requiresReadEdition != true || row.read_content_version == version,
                      !intent.archiveAfter || row.state == "archive" else { throw mismatch }
            } else { throw mismatch }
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

    public func getArticleContent(itemID: String, preferMarkdown: Bool = true) async throws -> ArticleContentPayload {
        let header = preferMarkdown ? ["X-ReaderPod-Content-Format": "markdown_v1"] : [:]
        return try await sendJSON(
            method: "GET", path: "/library/items/" + Self.escapePathComponent(itemID) + "/content",
            extraHeaders: header, expectedStatuses: [200]
        )
    }

    /// A guarded saved article is not an offline download. Its current
    /// foreground rendition can supply the existing public-visit condition,
    /// never a generic saved-body or source permission.
    public func openGuardedPublishedArticle(
        itemID: String, canonicalURL: URL
    ) async throws -> (payload: ArticleContentPayload, edition: PublishedReadingEdition) {
        guard ["http", "https"].contains(canonicalURL.scheme?.lowercased() ?? ""),
              canonicalURL.host != nil, canonicalURL.user == nil, canonicalURL.password == nil else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        var request = try await buildRequest(
            method: "GET", path: "/library/items/" + Self.escapePathComponent(itemID) + "/content"
        )
        request.setValue("markdown_v1", forHTTPHeaderField: "X-ReaderPod-Content-Format")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("check", forHTTPHeaderField: "X-ReaderPod-Saved-Copy")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        try Task.checkCancellation()
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              Self.headerContains(http, "Cache-Control", "private"),
              Self.headerContains(http, "Cache-Control", "no-store"),
              !Self.headerContains(http, "Cache-Control", "public"),
              Self.headerContains(http, "Vary", "Authorization") else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        if http.statusCode == 404 || http.statusCode == 410 {
            throw ReaderPodAPIError.unexpectedStatusCode(statusCode: http.statusCode, body: "")
        }
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "X-ReaderPod-Saved-Copy") == "verified",
              let digest = http.value(forHTTPHeaderField: "X-ReaderPod-Discover-Edition"),
              PublishedReadingEdition.isValid(digest) else { throw ReaderPodAPIError.invalidHTTPResponse }
        return (try Self.makeDecoder().decode(ArticleContentPayload.self, from: data),
                PublishedReadingEdition(source: canonicalURL.absoluteString, digest: digest))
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

    /// Uses the same authenticated transport as other ReaderPod operations.
    /// Caller owns the media player and must revalidate its session after await.
    public func narrationRequest(
        text: String, provider: String, voiceID: String, language: String?
    ) async throws -> URLRequest {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NarrationPlan.PlanError.emptyPassage
        }
        guard text.unicodeScalars.count <= NarrationPlan.maxScalars else {
            throw NarrationPlan.PlanError.oversizedPayload
        }
        var fields = ["text": text, "provider": provider, "voice_id": voiceID]
        if let language, !language.isEmpty { fields["language"] = language }
        let body = try JSONEncoder().encode(fields)
        guard body.count <= 64 * 1024 else { throw NarrationPlan.PlanError.oversizedPayload }
        var request = try await buildRequest(
            method: "POST", path: "/reader-audio/audio/synthesize", body: body,
            extraHeaders: ["Accept": "audio/mpeg", "Cache-Control": "no-store"]
        )
        guard let auth = request.value(forHTTPHeaderField: "Authorization"),
              auth.hasPrefix("Bearer "), !auth.dropFirst(7).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw ReaderPodAPIError.missingAuthToken }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 60
        return request
    }

    /// Discover body opens are not arbitrary web extraction. Ask for the
    /// currently published object and require a same-URL, private response.
    /// Absence, stale rights and offline state must never trigger a scrape.
    public func publishedReading(url: URL) async throws -> Data {
        try await publishedReadingReceipt(url: url).data
    }

    public func publishedReadingReceipt(
        url: URL, expectedEdition: String? = nil
    ) async throws -> PublishedReadingReceipt {
        struct Input: Encodable {
            let publication_version: String?
            let url: String
            let context = "discover"
        }
        struct Receipt: Decodable {
            let canonical_url: String
            let access_state: String
        }
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              url.user == nil, url.password == nil else { throw ReaderPodAPIError.invalidHTTPResponse }
        guard expectedEdition.map(PublishedReadingEdition.isValid) != false else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        let body = try JSONEncoder().encode(Input(publication_version: expectedEdition, url: url.absoluteString))
        var request = try await buildRequest(method: "POST", path: "/extract", body: body)
        request.timeoutInterval = 20
        try Task.checkCancellation()
        let (data, response) = try await transport.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url, http.statusCode == 200,
              http.value(forHTTPHeaderField: "X-Discover-Reading") == "verified",
              Self.headerContains(http, "Cache-Control", "private"),
              Self.headerContains(http, "Cache-Control", "no-store"),
              !Self.headerContains(http, "Cache-Control", "public"),
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.canonical_url == url.absoluteString, receipt.access_state == "public_full" else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        let digest = http.value(forHTTPHeaderField: "X-ReaderPod-Discover-Edition")
        guard digest.map(PublishedReadingEdition.isValid) != false,
              expectedEdition == nil || expectedEdition == digest else {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
        return PublishedReadingReceipt(
            data: data, edition: digest.map { PublishedReadingEdition(source: url.absoluteString, digest: $0) }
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
            // The server parses these as form query parameters; preserve “C++” and opaque cursor bytes.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let finalURL = components.url else {
            throw ReaderPodAPIError.invalidURL(cleanBase + cleanPath)
        }

        var request = URLRequest(url: finalURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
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

    func sendJSON<T: Decodable>(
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
        if request.value(forHTTPHeaderField: "Cache-Control") == "no-store", response.url != request.url {
            throw ReaderPodAPIError.invalidHTTPResponse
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
        if request.value(forHTTPHeaderField: "Cache-Control") == "no-store", response.url != request.url {
            throw ReaderPodAPIError.invalidHTTPResponse
        }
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

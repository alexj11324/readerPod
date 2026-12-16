import Foundation

/// The existing sync endpoints return object-valued payloads (not the local
/// DeltaSyncChange.payloadJSON string). A cursor is a per-owner sequence, not
/// an entity version, a library list cursor or a recent-reading page token.
public enum LibrarySyncError: Error, Equatable, Sendable {
    case invalidPage
    case changedSnapshot
    case detachedItem
    case staleCommit
    case invalidReceipt
}

public struct SyncedHighlight: Codable, Equatable, Sendable {
    public let id: String
    public let library_item_id: String
    public let article_id: String
    public let locator_id: String
    public let end_locator_id: String?
    public let start_offset: Int
    public let end_offset: Int
    public let quoted_text: String
    public let color: String
    public let version: Int
    public let content_version: Int?
    public let view_language: String?
    public let view_mode: String?
    public let anchor_version: Int?
    public let start_utf16: Int?
    public let length_utf16: Int?
    public let prefix_context: String?
    public let suffix_context: String?
    public let track: String?
    public let is_legacy_track_inferred: Bool?
    public let presentation_style: String?
    public let client_created_at: String?
    public let client_updated_at: String?
    public var clientCreatedAt: Date? { Self.instant(client_created_at) }
    public var clientUpdatedAt: Date? { Self.instant(client_updated_at) }

    private static func instant(_ text: String?) -> Date? {
        guard let text else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
    public let created_at: Date
    public let updated_at: Date
    public let deleted_at: Date?
}

public struct SyncedNote: Codable, Equatable, Sendable {
    public let id: String
    public let library_item_id: String
    public let article_id: String?
    public let content_version: Int?
    public let anchor_version: Int?
    public let highlight_id: String?
    public let locator_id: String?
    public let body: String
    public let version: Int
    public let created_at: Date
    public let updated_at: Date
    public let deleted_at: Date?
}

public struct LibraryReplica: Codable, Sendable, Equatable {
    public internal(set) var cursor: Int64 = 0
    public internal(set) var minimum: Int64 = 0
    public internal(set) var inventoryDate: Date = .distantPast
    public internal(set) var items: [String: LibraryItemDTO] = [:]
    public internal(set) var highlights: [String: SyncedHighlight] = [:]
    public internal(set) var notes: [String: SyncedNote] = [:]
    // Local-only receipt aliases survive a crash between SQLite commit
    // and UI projection. Never sent in a request or populated from wire data.
    public internal(set) var discoverBindings: [String: DiscoverSaveBinding]?
    var legacy = false
    public internal(set) var ownerKey: String?
    var generation = UUID()
    public internal(set) var capabilities: Set<String> = []

    func checked() throws -> Self {
        for (id, item) in items {
            guard item.id == id, UUID(uuidString: id) != nil, item.articleID == item.article.id,
                  UUID(uuidString: item.articleID) != nil, (item.readRevision ?? -1) >= 0,
                  item.article.contentVersion > 0, item.queueOrder.isFinite,
                  (0...1).contains(item.progressRatio) else { throw LibrarySyncError.invalidPage }
        }
        for (id, row) in highlights {
            guard row.id == id, row.deleted_at == nil, row.version > 0,
                  items[row.library_item_id]?.articleID == row.article_id,
                  row.start_offset >= 0, row.end_offset >= 0 else { throw LibrarySyncError.detachedItem }
            if row.anchor_version == 2 {
                guard UUID(uuidString: id) != nil, let legacy = row.is_legacy_track_inferred,
                      legacy ? row.track == nil : row.track.flatMap(HighlightTrack.init(rawValue:)) != nil,
                      row.presentation_style.flatMap(HighlightPresentationStyle.init(rawValue:)) != nil,
                      HighlightColor(rawValue: row.color) != nil, (row.content_version ?? 0) > 0,
                      row.client_created_at == nil || row.clientCreatedAt != nil,
                      row.client_updated_at == nil || row.clientUpdatedAt != nil,
                      (row.start_utf16 == nil) == (row.length_utf16 == nil) else { throw LibrarySyncError.invalidPage }
                if let start = row.start_utf16, let length = row.length_utf16 {
                    guard start >= 0, length > 0, start <= Int(Int32.max) - length else {
                        throw LibrarySyncError.invalidPage
                    }
                }
            }
        }
        for (id, row) in notes {
            guard row.id == id, row.deleted_at == nil, row.version > 0, items[row.library_item_id] != nil else {
                throw LibrarySyncError.detachedItem
            }
            if let parent = row.highlight_id, highlights[parent]?.library_item_id != row.library_item_id {
                throw LibrarySyncError.detachedItem
            }
            if row.anchor_version == 2 {
                guard let anchorID = row.highlight_id, let h = highlights[anchorID], h.anchor_version == 2,
                      row.article_id == h.article_id, row.content_version == h.content_version,
                      row.locator_id == h.locator_id else { throw LibrarySyncError.detachedItem }
            }
        }
        return self
    }

    mutating func removeItem(_ id: String) {
        items.removeValue(forKey: id)
        highlights = highlights.filter { $0.value.library_item_id != id }
        notes = notes.filter { $0.value.library_item_id != id }
    }
}

private typealias Object = [String: JSONValue]

private extension Dictionary where Key == String, Value == JSONValue {
    func string(_ key: String) throws -> String {
        guard case let .string(value)? = self[key], UUID(uuidString: value) != nil else {
            throw LibrarySyncError.invalidPage
        }
        return value
    }

    func decoded<T: Decodable>(_ type: T.Type) throws -> T {
        try ReaderPodAPIClient.makeDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

private struct ReplicaPage: Decodable, Sendable {
    let snapshot_cursor: Int64
    let entity_type: SyncEntityType
    let next_page_token: String?
    let items: [Object]
    let capabilities: Set<String>

    enum CodingKeys: String, CodingKey { case snapshot_cursor, entity_type, next_page_token, items, capabilities }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        snapshot_cursor = try c.decode(Int64.self, forKey: .snapshot_cursor)
        entity_type = try c.decode(SyncEntityType.self, forKey: .entity_type)
        items = try c.decode([Object].self, forKey: .items)
        capabilities = try c.decodeIfPresent(Set<String>.self, forKey: .capabilities) ?? []
        guard c.contains(.next_page_token) else { throw LibrarySyncError.invalidPage }
        next_page_token = try c.decodeIfPresent(String.self, forKey: .next_page_token)
    }
}

/// Apple Date stores binary seconds. Formatting a parsed .012 directly can
/// truncate to .011, so quantize once and emit the three decimal digits
/// independently of Foundation's fractional time formatter. UTC only.
func libraryWireTimestamp(_ date: Date) -> String {
    guard let stamp = Int64(exactly: (date.timeIntervalSince1970 * 1_000).rounded()),
          stamp > Int64.min + 1_000 else { return "" }
    let fraction = (stamp % 1_000 + 1_000) % 1_000
    let whole = Date(timeIntervalSince1970: Double(stamp - fraction) / 1_000)
    let seconds = Date.ISO8601FormatStyle(includingFractionalSeconds: false).format(whole)
    let digits = String(1_000 + fraction).suffix(3)
    return String(seconds.dropLast()) + "." + String(digits) + "Z"
}

func libraryWireEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .custom { date, encoder in
        var value = encoder.singleValueContainer()
        try value.encode(libraryWireTimestamp(date))
    }
    return encoder
}

private struct ChangePage: Decodable, Sendable {
    struct Change: Decodable, Sendable {
        let seq: Int64
        let entity_type: SyncEntityType
        let entity_id: String
        let operation: SyncOperation
        let entity_version: Int
        let payload: Object
    }
    let resync_required: Bool
    let min_valid_cursor: Int64
    let next_cursor: Int64
    let has_more: Bool
    let changes: [Change]

    func consume(into state: inout LibraryReplica) throws {
        guard !resync_required, min_valid_cursor >= 0, min_valid_cursor <= max(next_cursor, state.cursor),
              state.cursor == 0 || state.cursor >= min_valid_cursor else { throw LibrarySyncError.changedSnapshot }
        guard changes.count <= 200, !has_more || !changes.isEmpty,
              next_cursor == (changes.last?.seq ?? state.cursor) else { throw LibrarySyncError.invalidPage }
        for entry in changes {
            guard entry.seq > state.cursor, entry.entity_version > 0, UUID(uuidString: entry.entity_id) != nil else {
                throw LibrarySyncError.invalidPage
            }
            let id = entry.entity_id
            let object = entry.payload
            switch entry.entity_type {
            case .libraryItem:
                guard try object.string("id") == id else { throw LibrarySyncError.invalidPage }
                if entry.operation == .delete {
                    state.removeItem(id)
                } else {
                    // This projection intentionally contains no body or nested article.
                    // Never manufacture one for an unseen item or a reassigned article.
                    guard let old = state.items[id], try object.string("article_id") == old.articleID else {
                        throw LibrarySyncError.changedSnapshot
                    }
                    var fields = object
                    fields["article"] = try JSONDecoder().decode(
                        JSONValue.self, from: libraryWireEncoder().encode(old.article)
                    )
                    let row = try fields.decoded(LibraryItemDTO.self)
                    guard row.importStatus == old.importStatus,
                          (row.readRevision ?? -1) >= (old.readRevision ?? -1) else {
                        throw LibrarySyncError.changedSnapshot
                    }
                    state.items[id] = row
                }
            case .readingProgress:
                let itemID = try object.string("library_item_id")
                guard entry.operation == .upsert, let prior = state.items[itemID],
                      case let .int(revision)? = object["read_revision"], revision >= (prior.readRevision ?? -1),
                      object["progress_locator_id"] != nil, object["progress_ratio"] != nil,
                      object["is_completed"] != nil else { throw LibrarySyncError.changedSnapshot }
                var fields = try JSONDecoder().decode(Object.self, from: libraryWireEncoder().encode(prior))
                for key in ["progress_ratio", "progress_locator_id", "is_completed", "read_revision"] {
                    fields[key] = object[key]
                }
                state.items[itemID] = try fields.decoded(LibraryItemDTO.self)
            case .highlight:
                guard try object.string("id") == id else { throw LibrarySyncError.invalidPage }
                if entry.operation == .delete && object["deleted_at"] != .null {
                    state.highlights.removeValue(forKey: id)
                } else {
                    let row = try object.decoded(SyncedHighlight.self)
                    guard row.version == entry.entity_version, row.version >= (state.highlights[id]?.version ?? 0)
                    else { throw LibrarySyncError.changedSnapshot }
                    state.highlights[id] = row.deleted_at == nil ? row : nil
                }
            case .note:
                guard try object.string("id") == id else { throw LibrarySyncError.invalidPage }
                if entry.operation == .delete && object["deleted_at"] != .null {
                    state.notes.removeValue(forKey: id)
                } else {
                    let row = try object.decoded(SyncedNote.self)
                    guard row.version == entry.entity_version, row.version >= (state.notes[id]?.version ?? 0)
                    else { throw LibrarySyncError.changedSnapshot }
                    state.notes[id] = row.deleted_at == nil ? row : nil
                }
            case .historyEvent, .listeningProgress:
                // These have independent projections; library.v1 never advances their cursors.
                break
            }
            state.cursor = entry.seq
        }
        state.minimum = min_valid_cursor
    }
}

private struct SnapshotAssembly: Sendable {
    var state = LibraryReplica()
    var started = false
    var kind: SyncEntityType? = .libraryItem
    var token: String?
    var visited: Set<String> = []
    var missingArticles: [String: String] = [:]

    mutating func consume(_ page: ReplicaPage) throws {
        guard page.entity_type == kind, page.snapshot_cursor >= 0, page.items.count <= 200 else {
            throw LibrarySyncError.invalidPage
        }
        if started && page.snapshot_cursor != state.cursor { throw LibrarySyncError.changedSnapshot }
        if started && state.capabilities != page.capabilities { throw LibrarySyncError.changedSnapshot }
        state.capabilities = page.capabilities
        started = true
        state.cursor = page.snapshot_cursor
        for fields in page.items {
            let id = try fields.string("id")
            switch page.entity_type {
            case .libraryItem:
                guard state.items[id] == nil, missingArticles[id] == nil else { throw LibrarySyncError.changedSnapshot }
                if fields["article"] == nil {
                    missingArticles[id] = try fields.string("article_id")
                    state.legacy = true
                } else {
                    state.items[id] = try fields.decoded(LibraryItemDTO.self)
                }
            case .highlight:
                guard state.highlights[id] == nil else { throw LibrarySyncError.changedSnapshot }
                state.highlights[id] = try fields.decoded(SyncedHighlight.self)
            case .note:
                guard state.notes[id] == nil else { throw LibrarySyncError.changedSnapshot }
                state.notes[id] = try fields.decoded(SyncedNote.self)
            default: throw LibrarySyncError.invalidPage
            }
        }
        if let next = page.next_page_token {
            guard !next.isEmpty, !page.items.isEmpty, visited.insert(next).inserted else {
                throw LibrarySyncError.invalidPage
            }
            token = next
            return
        }
        visited.removeAll()
        token = nil
        switch page.entity_type {
        case .libraryItem: kind = .highlight
        case .highlight: kind = .note
        case .note: kind = nil
        default: throw LibrarySyncError.invalidPage
        }
    }

    mutating func consumeLegacy(_ page: LibraryItemListResponseDTO) throws {
        for item in page.items {
            guard missingArticles.removeValue(forKey: item.id) == item.articleID, state.items[item.id] == nil else {
                throw LibrarySyncError.changedSnapshot
            }
            state.items[item.id] = item
        }
        if let next = page.nextCursor {
            guard !next.isEmpty, !page.items.isEmpty, !missingArticles.isEmpty, visited.insert(next).inserted else {
                throw LibrarySyncError.invalidPage
            }
        } else if !missingArticles.isEmpty {
            throw LibrarySyncError.changedSnapshot
        }
        token = page.nextCursor
    }
}

/// A failed page stays private to this exact session. No partial projection or
/// provisional cursor is published. After process death we restart from the
/// last atomic GRDB commit, never from the receipt of a push.
public actor LibraryPullSession {
    private var stage: SnapshotAssembly?
    private var owner: String?
    private var epoch: UUID?
    private var inFlight = false

    public init() {}

    public func restore(
        client: ReaderPodAPIClient, owner: String, epoch: UUID, deviceID: String,
        from previous: LibraryReplica?, forceInventory: Bool = false,
        isCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> LibraryReplica {
        guard !inFlight, !owner.isEmpty, previous == nil || previous?.ownerKey == owner, (8...128).contains(deviceID.count) else {
            throw LibrarySyncError.staleCommit
        }
        inFlight = true
        defer { inFlight = false }
        if self.owner != owner || self.epoch != epoch {
            stage = nil
            self.owner = owner
            self.epoch = epoch
        }
        // Ingestion/version/access changes on older servers may not emit deltas.
        var inventory = forceInventory || stage != nil || previous == nil || previous?.legacy == true
        if let previous, Date().timeIntervalSince(previous.inventoryDate) > 900
            || previous.items.values.contains(where: { $0.importStatus == .queued || $0.importStatus == .processing }) {
            inventory = true
        }
        for attempt in 0..<3 {
            do {
                var result: LibraryReplica
                if let previous, !inventory {
                    result = previous
                } else {
                    result = try await snapshot(client: client, isCurrent: isCurrent)
                    guard result.cursor >= (previous?.cursor ?? 0) else { throw LibrarySyncError.staleCommit }
                }
                while true {
                    guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                    let page: ChangePage = try await client.sendJSON(
                        method: "GET", path: "/sync/pull",
                        queryItems: [URLQueryItem(name: "device_id", value: deviceID),
                                     URLQueryItem(name: "cursor", value: String(result.cursor)),
                                     URLQueryItem(name: "limit", value: "200")],
                        expectedStatuses: [200]
                    )
                    guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                    try page.consume(into: &result)
                    if !page.has_more { break }
                }
                result.ownerKey = owner
                result.generation = UUID()
                return try result.checked()
            } catch LibrarySyncError.changedSnapshot where attempt < 2 {
                stage = nil
                inventory = true
            } catch LibrarySyncError.detachedItem where attempt < 2 {
                stage = nil
                inventory = true
            } catch let error as ReaderPodAPIError {
                // Pinning and decoding errors cannot be repaired by resuming the same token.
                if case .decodingFailed = error { stage = nil }
                throw error
            } catch let error as LibrarySyncError {
                stage = nil
                throw error
            }
        }
        throw LibrarySyncError.changedSnapshot
    }

    private func snapshot(client: ReaderPodAPIClient, isCurrent: @MainActor @Sendable () -> Bool) async throws -> LibraryReplica {
        if stage == nil { stage = SnapshotAssembly() }
        while let kind = stage?.kind {
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            var query = [URLQueryItem(name: "entity_type", value: kind.rawValue),
                         URLQueryItem(name: "limit", value: "200")]
            if let token = stage?.token { query.append(URLQueryItem(name: "page_token", value: token)) }
            let page: ReplicaPage = try await client.sendJSON(
                method: "GET", path: "/sync/snapshot", queryItems: query, expectedStatuses: [200]
            )
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            try stage?.consume(page)
        }
        // Compatibility with d144: only the list carries article metadata. A
        // partial, duplicate or mismatched inventory is never evidence of deletion.
        while stage?.missingArticles.isEmpty == false {
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            let page = try await client.listLibraryItems(query: LibraryItemsQuery(cursor: stage?.token))
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            try stage?.consumeLegacy(page)
        }
        if stage?.state.items.isEmpty == true {
            // The empty set is destructive. Confirm it independently against the
            // library list before considering any local membership a tombstone.
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            let page = try await client.listLibraryItems(query: LibraryItemsQuery())
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            guard page.items.isEmpty, page.nextCursor == nil else { throw LibrarySyncError.changedSnapshot }
        }
        guard var result = stage?.state else { throw LibrarySyncError.invalidPage }
        stage = nil
        result.inventoryDate = Date()
        return result
    }
}

public struct LibrarySearchHit: Decodable, Equatable, Sendable {
    public let hit_type: String
    public let library_item_id: String
    public let article_id: String
    public let locator_id: String?
    public let title: String
    public let authors: [String]
    public let state: LibraryState
    public let snippet: String
    public let score: Double
}

public struct LibrarySearchPage: Decodable, Sendable {
    public let query: String
    public let total: Int
    public let hits: [LibrarySearchHit]
}

// Deliberately not Codable. A persisted capability from an earlier app session
// is not evidence about the server currently handling this pinned request.
public struct ReadingEditionAuthority: Sendable {
    let owner: String
    let client: ReaderPodAPIClient
}

extension ReaderPodAPIClient {
    public func readEditionAuthority(
        owner: String, isCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> ReadingEditionAuthority? {
        guard !owner.isEmpty, !Task.isCancelled, await isCurrent() else { throw CancellationError() }
        let query = [URLQueryItem(name: "entity_type", value: SyncEntityType.libraryItem.rawValue),
                     URLQueryItem(name: "limit", value: "1")]
        let page: ReplicaPage = try await sendJSON(
            method: "GET", path: "/sync/snapshot", queryItems: query,
            extraHeaders: ["Cache-Control": "no-store"], expectedStatuses: [200]
        )
        guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
        guard page.snapshot_cursor >= 0, page.entity_type == .libraryItem, page.items.count <= 1,
              page.capabilities.contains("library_read_edition_v1"),
              page.capabilities.contains("library_read_action_edition_v1") else { return nil }
        return ReadingEditionAuthority(owner: owner, client: self)
    }
}

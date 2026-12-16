import Foundation
import GRDB

/// Immutable retries use their original UUID and timestamp. Never infer a
/// user edit by diffing two devices' snapshots or a placeholder against a save.
struct LibraryEdit: Codable, Equatable, Sendable {
    struct Mutation: Codable, Equatable, Sendable {
        let mutation_id: String
        let entity_type: SyncEntityType
        let entity_id: String
        let operation: SyncOperation
        let client_ts: Date
        let payload: [String: JSONValue]
        var base_version: Int? = nil
    }
    let owner: String
    let articleID: String
    let mutation: Mutation

    var itemID: String { mutation.entity_id }
    var isDelete: Bool { mutation.operation == .delete }
    var isNote: Bool { mutation.payload["base_note"] != nil }
    var isPosition: Bool { mutation.entity_type == .readingProgress }

    static func record(_ db: Database, before: LocalLibraryRecord, after: LocalLibraryRecord?) throws {
        guard let owner = before.readOwnerKey, !owner.isEmpty, before.readRevision != nil,
              UUID(uuidString: before.id) != nil, UUID(uuidString: before.articleID) != nil else { return }
        func append(_ payload: [String: JSONValue], type: SyncEntityType = .libraryItem) throws {
            let command = LibraryEdit(
                owner: owner, articleID: before.articleID,
                mutation: Mutation(
                    mutation_id: UUID().uuidString.lowercased(), entity_type: type, entity_id: before.id,
                    operation: after == nil ? .delete : .upsert, client_ts: Date(), payload: payload
                )
            )
            // A moving scroll position supersedes only the previous observation.
            // Each observation has a fresh ID, so an in-flight receipt cannot
            // accidentally acknowledge its replacement.
            let plane = command.isPosition ? "position" : "edit"
            if command.isPosition {
                try db.execute(sql: """
                    DELETE FROM library_delivery WHERE ownerKey=? AND itemID=? AND plane='position'
                    """, arguments: [owner, before.id])
            }
            try db.execute(sql: """
                INSERT INTO library_delivery(operationID, ownerKey, itemID, plane, payload) VALUES(?,?,?,?,?)
                """, arguments: [command.mutation.mutation_id, owner, before.id, plane, try JSONEncoder().encode(command)])
        }
        guard let row = after else {
            try append([:])
            return
        }
        guard row.id == before.id, row.readOwnerKey == owner, row.articleID == before.articleID else {
            throw LibrarySyncError.staleCommit
        }
        var fields = [String: JSONValue]()
        if before.state != row.state { fields["state"] = .string(row.state) }
        if before.queueOrder != row.queueOrder { fields["queue_order"] = .double(row.queueOrder) }
        if before.isPinned != row.isPinned { fields["is_pinned"] = .bool(row.isPinned) }
        if before.isFavorite != row.isFavorite { fields["is_favorite"] = .bool(row.isFavorite) }
        let old = Set(before.tags), new = Set(row.tags)
        if old != new {
            fields["added_tags"] = .array(new.subtracting(old).sorted().map(JSONValue.string))
            fields["removed_tags"] = .array(old.subtracting(new).sorted().map(JSONValue.string))
        }
        if !fields.isEmpty { try append(fields) }
        if row.note != before.note, row.noteLineage.other == nil, before.otherNote == nil,
           NoteLineage.canSynchronize(row.note), NoteLineage.canSynchronize(before.note),
           before.noteLineage.baseDigest != nil || before.note.isEmpty {
            try append(["base_note": .string(before.note), "note": .string(row.note)])
        }
        // Geometry cannot become an explicit completion, revision or seek.
        if let revision = before.readRevision, revision == row.readRevision,
           row.progressRatio < 1, row.progressRatio >= 0, (row.progressLocatorID?.count ?? 0) <= 48,
           before.progressRatio != row.progressRatio || before.progressLocatorID != row.progressLocatorID {
            try append([
                "library_item_id": .string(row.id), "read_revision": .int(revision),
                "progress_ratio": .double(row.progressRatio),
                "progress_locator_id": row.progressLocatorID.map(JSONValue.string) ?? .null
            ], type: .readingProgress)
        }
    }

    static func pending(_ db: Database, owner: String) throws -> [Self] {
        try Row.fetchAll(db, sql: """
            SELECT itemID, operationID, payload FROM library_delivery
            WHERE ownerKey = ? AND plane != 'discoverSave' ORDER BY seq
            """, arguments: [owner]).map { row in
                let edit = try JSONDecoder().decode(Self.self, from: row["payload"] as Data)
                guard edit.owner == owner, edit.itemID == (row["itemID"] as String),
                      edit.mutation.mutation_id == (row["operationID"] as String) else {
                    throw LibrarySyncError.invalidReceipt
                }
                return edit
            }
    }

    func project(into record: inout LocalLibraryRecord) {
        let fields = mutation.payload
        if let state = fields["state"]?.stringValue {
            record.state = state
            record.archivedAt = state == LibraryState.archive.rawValue ? mutation.client_ts : nil
        }
        if let order = fields["queue_order"]?.doubleValue { record.queueOrder = order }
        if let pin = fields["is_pinned"]?.boolValue { record.isPinned = pin }
        if let favorite = fields["is_favorite"]?.boolValue { record.isFavorite = favorite }
        if let tags = fields["added_tags"]?.arrayValue {
            let removed = Set(fields["removed_tags"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            var existing = record.tags.filter { !removed.contains($0) }
            for tag in tags.compactMap(\.stringValue) where !existing.contains(tag) { existing.append(tag) }
            record.tags = existing
        }
        if isPosition, fields["read_revision"]?.intValue == record.readRevision,
           let ratio = fields["progress_ratio"]?.doubleValue {
            record.progressRatio = ratio
            record.progressLocatorID = fields["progress_locator_id"]?.stringValue
        }
        // NoteLineage is reconciled separately against the current text, not an
        // older queued draft. Applying an acknowledgement never replays the UI.
    }
}

public struct LibraryDelivery: Sendable {
    var acknowledged = Set<String>()
    var through: Int64 = 0
    var anchors: [String: LibraryAnchorReceipt] = [:]
    public internal(set) var hasLocalAnchors = false
    public internal(set) var recheck = false
    var discoverReceipts: [DiscoverSaveReceipt] = []
    public internal(set) var hasDeferredSaves = false
    public internal(set) var nextDiscoverRetry: Date?
    public internal(set) var discoverRetryRequired = false
    public internal(set) var discoverUnavailable = false
    public internal(set) var discoverServerUnsupported = false
    public var requiresPull: Bool { recheck || through != 0 || !discoverReceipts.isEmpty }
    public internal(set) var hasConflict = false
    public init() {}
}

struct LibraryBatch: Encodable, Sendable {
    let device_id: String
    let platform = "ios"
    let app_version = "library-v1"
    let mutations: [LibraryEdit.Mutation]
}

struct LibraryReceipts: Decodable, Sendable {
    struct Receipt: Decodable, Sendable {
        let mutation_id: String
        let status: String
        let server_seq: Int64?
        let entity_version: Int?
        let error_code: String?
    }
    let server_cursor: Int64
    let results: [Receipt]
}

extension LibraryStore {
    private func readLibraryEdits(owner: String) throws -> [LibraryEdit] {
        try database.dbWriter.read { db in
            guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner else {
                throw LibrarySyncError.staleCommit
            }
            return try LibraryEdit.pending(db, owner: owner)
        }
    }

    /// A push receipt is not a pull watermark. Do not remove even one outbox
    /// row until the same-owner projection through that sequence commits.
    public func deliverLibraryEdits(
        client: ReaderPodAPIClient, owner: String, deviceID: String, replica: LibraryReplica,
        holdingDeletes: Set<String>, retryDiscoverSaves: Bool = false, acceptingLink: DiscoverLinkChoice? = nil,
        isCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> LibraryDelivery {
        guard replica.ownerKey == owner, !Task.isCancelled, await isCurrent() else { throw CancellationError() }
        let edits = try readLibraryEdits(owner: owner)
        var delivery = LibraryDelivery()
        let deleting = Set(edits.filter(\.isDelete).map(\.itemID))
        var pending: [LibraryEdit] = []
        for edit in edits {
            if deleting.contains(edit.itemID) {
                guard !holdingDeletes.contains(edit.itemID) else { continue }
                if !edit.isDelete {
                    // Retire a superseded edit only in the same commit that
                    // confirms absence of its explicitly deleted parent.
                    continue
                }
            }
            if edit.isNote && !replica.capabilities.contains("library_note_cas_v1") { continue }
            if edit.isNote, let value = edit.mutation.payload["note"]?.stringValue,
               !NoteLineage.canSynchronize(value) {
                // Pre-upgrade drafts must not poison an unrelated sync batch.
                // Retire only the undeliverable envelope in a verified pull;
                // NoteLineage continues to hold the complete local text.
                delivery.acknowledged.insert(edit.mutation.mutation_id)
                delivery.hasConflict = true
                delivery.recheck = true
                continue
            }
            guard let remote = replica.items[edit.itemID] else {
                // A prior accepted deletion may already have arrived by pull.
                // Keep unresolved local edits if the owner lost membership.
                if edit.isDelete { delivery.acknowledged.insert(edit.mutation.mutation_id) }
                continue
            }
            guard remote.articleID == edit.articleID else { throw LibrarySyncError.staleCommit }
            pending.append(edit)
        }
        for start in stride(from: 0, to: pending.count, by: 100) {
            try Task.checkCancellation()
            guard await isCurrent() else { throw CancellationError() }
            let chunk = pending[start..<min(pending.count, start + 100)]
            let body = LibraryBatch(device_id: deviceID, mutations: chunk.map(\.mutation))
            let receipts: LibraryReceipts = try await client.sendJSON(
                method: "POST", path: "/sync/push", body: try libraryWireEncoder().encode(body), expectedStatuses: [200]
            )
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            guard receipts.results.count == chunk.count else { throw LibrarySyncError.invalidReceipt }
            for (edit, receipt) in zip(chunk, receipts.results) {
                guard receipt.mutation_id == edit.mutation.mutation_id else { throw LibrarySyncError.invalidReceipt }
                switch receipt.status {
                case "applied", "duplicate_ignored":
                    guard let seq = receipt.server_seq, seq > 0, seq <= receipts.server_cursor,
                          (receipt.entity_version ?? 0) > 0, receipt.error_code == nil else {
                        throw LibrarySyncError.invalidReceipt
                    }
                    delivery.through = max(delivery.through, seq)
                case "rejected":
                    let code = receipt.error_code
                    if edit.isNote && (code == "note_conflict" || code == "invalid_note") {
                        delivery.hasConflict = true
                    } else if edit.isPosition && (code == "read_revision_conflict" || code == "stale_progress") {
                        // Honor a newer peer seek or explicit reset, not delivery order.
                    } else if code == "library_item_not_found" {
                        // Confirm absence before retiring a deletion; do not
                        // silently discard a private edit after revocation.
                        delivery.recheck = true
                        if !edit.isDelete {
                            delivery.hasConflict = true
                            continue
                        }
                    } else {
                        throw LibrarySyncError.invalidReceipt
                    }
                    delivery.recheck = true
                default: throw LibrarySyncError.invalidReceipt
                }
                delivery.acknowledged.insert(receipt.mutation_id)
            }
        }
        let anchors = try await deliverLibraryAnchors(
            client: client, owner: owner, deviceID: deviceID, replica: replica,
            holdingDeletes: holdingDeletes.union(deleting), in: delivery, isCurrent: isCurrent
        )
        return try await deliverDiscoverSaves(
            client: client, owner: owner, replica: replica,
            holdingDeletes: holdingDeletes, in: anchors, retryManually: retryDiscoverSaves,
            acceptingLink: acceptingLink, isCurrent: isCurrent
        )
    }
}

import Foundation
import GRDB

extension LibraryStore {
    /// Only the head of an anchor's immutable chain can be sent. Its successor
    /// receives versions from verified receipts, never from optimistic arithmetic.
    func deliverLibraryAnchors(
        client: ReaderPodAPIClient, owner: String, deviceID: String, replica: LibraryReplica,
        holdingDeletes: Set<String>, in progress: LibraryDelivery,
        isCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> LibraryDelivery {
        guard replica.ownerKey == owner, await isCurrent(), !Task.isCancelled else { throw CancellationError() }
        var delivery = progress
        let rows = try await database.dbWriter.read { db in
            guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner else {
                throw LibrarySyncError.staleCommit
            }
            return try LibraryAnchorDraft.pending(db, owner: owner)
        }
        guard replica.capabilities.contains("reader_anchors_v2") else {
            delivery.hasLocalAnchors = !rows.isEmpty
            return delivery
        }
        for row in rows where row.after == nil && !row.conflict {
            guard !holdingDeletes.contains(row.record.libraryItemID),
                  row.holdUntil.map({ $0 <= Date() }) ?? true else { continue }
            let blocked = LibraryAnchorReceipt(version: row.version, noteVersions: row.noteVersions, conflict: true)
            guard let save = replica.items[row.record.libraryItemID], save.articleID == row.record.articleID,
                  save.article.contentVersion == row.record.contentVersion, row.validShape(),
                  !row.noteChanged || row.noteVersions.count <= 1 else {
                delivery.anchors[row.id] = blocked
                continue
            }
            let anchor = try await pushLibraryAnchor(
                row.highlightMutation(), client: client, deviceID: deviceID, isCurrent: isCurrent
            )
            guard let ack = anchor else {
                delivery.anchors[row.id] = blocked
                delivery.recheck = true
                continue
            }
            delivery.through = max(delivery.through, ack.sequence)
            var linked = row.noteVersions
            if let note = row.noteMutation(confirmedHighlightVersion: ack.version) {
                // A note can never target an assumed future parent revision.
                let result = try await pushLibraryAnchor(note, client: client, deviceID: deviceID, isCurrent: isCurrent)
                guard let receipt = result else {
                    delivery.anchors[row.id] = blocked
                    delivery.recheck = true
                    continue
                }
                delivery.through = max(delivery.through, receipt.sequence)
                linked[note.entity_id] = note.operation == .delete ? nil : receipt.version
            }
            delivery.anchors[row.id] = LibraryAnchorReceipt(
                version: ack.version, noteVersions: row.isDeletion ? [:] : linked, conflict: false
            )
        }
        return delivery
    }

    private func pushLibraryAnchor(
        _ mutation: LibraryEdit.Mutation, client: ReaderPodAPIClient, deviceID: String,
        isCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> (sequence: Int64, version: Int)? {
        guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
        let batch = LibraryBatch(device_id: deviceID, mutations: [mutation])
        let receipt: LibraryReceipts = try await client.sendJSON(
            method: "POST", path: "/sync/push", body: try libraryWireEncoder().encode(batch), expectedStatuses: [200]
        )
        guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
        guard receipt.results.count == 1, let result = receipt.results.first,
              result.mutation_id == mutation.mutation_id else { throw LibrarySyncError.invalidReceipt }
        if result.status == "rejected", result.error_code != nil { return nil }
        guard result.status == "applied" || result.status == "duplicate_ignored", result.error_code == nil,
              let version = result.entity_version, version > 0,
              let seq = result.server_seq, seq > 0, seq <= receipt.server_cursor else {
            throw LibrarySyncError.invalidReceipt
        }
        return (seq, version)
    }
}

struct AnchorProjection {
    var pending: [LibraryAnchorDraft] = []
    var resolved = Set<String>()
    var more = false

    static func commit(_ db: Database, state: LibraryReplica, owner: String, delivery: LibraryDelivery,
                       deletedItems: Set<String>) throws -> Self {
        let rows = try LibraryAnchorDraft.pending(db, owner: owner)
        var result = Self()
        for row in rows {
            if deletedItems.contains(row.record.libraryItemID) {
                // Explicit library deletion won and is visible in the final
                // projection. Only now is it safe to retire that save's drafts.
                try row.remove(db)
                continue
            }
            guard let ack = delivery.anchors[row.id], row.after == nil else { continue }
            guard ack.verified(row, in: state) else {
                var blocked = row
                blocked.conflict = true
                try blocked.update(db)
                continue
            }
            result.resolved.insert(row.anchorID)
            try row.remove(db)
            if var next = rows.first(where: { $0.after == row.id }) {
                guard next.anchorID == row.anchorID, next.record.libraryItemID == row.record.libraryItemID,
                      next.record.articleID == row.record.articleID else { throw LibrarySyncError.staleCommit }
                next.after = nil
                next.version = ack.version
                next.noteVersions = ack.noteVersions
                try next.update(db)
                result.more = !next.conflict || result.more
            }
        }
        result.pending = LibraryAnchorDraft.latest(try LibraryAnchorDraft.pending(db, owner: owner))
        return result
    }
}

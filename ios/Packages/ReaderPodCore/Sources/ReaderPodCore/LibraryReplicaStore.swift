import Foundation
import GRDB

public struct LibraryProjection: Sendable {
    public let records: [LocalLibraryRecord]
    public let removed: Set<String>
    public let invalidated: Set<String>
    public let changed: Set<String>
    public let hasPrivateDrafts: Bool
    public let anchors: [LibraryAnchorDraft]
    public let resolvedAnchors: Set<String>
    public let hasMoreAnchors: Bool
    public let discoverBindings: [String: DiscoverSaveBinding]
    public let hasSaveEdits: Bool
    public internal(set) var pendingLinks: [DiscoverLinkChoice] = []
}

extension LibraryStore {
    public func libraryReplica(owner: String) throws -> LibraryReplica? {
        try database.dbWriter.read { db in
            guard let blob = try Data.fetchOne(db, sql: "SELECT payload FROM library_replica WHERE ownerKey = ?",
                                              arguments: [owner]) else { return nil }
            let state = try JSONDecoder().decode(LibraryReplica.self, from: blob)
            guard let cursor = try LocalSyncCursorRecord.fetchOne(db, key: "library.v1." + owner),
                  state.ownerKey == owner, !cursor.resyncRequired,
                  state.cursor == cursor.lastSyncedCursor, state.minimum == cursor.minValidCursor else {
                throw LibrarySyncError.staleCommit
            }
            return try state.checked()
        }
    }

    public func saveLibraryOrders(
        _ orders: [String: Double], owner: String?, expected: [LocalLibraryRecord]? = nil
    ) throws {
        try database.dbWriter.write { db in
            let visible = Dictionary((expected ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if let expected, expected.count != visible.count || Set(visible.keys) != Set(orders.keys) {
                throw LibrarySyncError.staleCommit
            }
            for (id, order) in orders {
                let before = try Self.selected(db, id: id, expected: visible[id], field: .placement)
                guard before.state == LibraryState.queue.rawValue, order.isFinite,
                      before.readOwnerKey == owner else {
                    throw LibrarySyncError.staleCommit
                }
                if before.queueOrder == order { continue }
                var row = before
                row.queueOrder = order
                try row.update(db)
                try LibraryEdit.record(db, before: before, after: row)
            }
        }
    }

    /// Metadata, access revocations, delivery receipts, baseline and local
    /// cursor either all commit together or remain at the previous generation.
    public func commitLibrary(
        _ state: LibraryReplica, owner: String, deviceID: String, replacing previous: LibraryReplica?,
        delivery: LibraryDelivery = LibraryDelivery(), confirmedBeforeRestore: Set<String> = [],
        reconcilingReadStatuses: [ReadingIntent] = []
    ) throws -> LibraryProjection {
        guard !owner.isEmpty, state.ownerKey == owner, previous == nil || previous?.ownerKey == owner,
              state.cursor >= (previous?.cursor ?? 0), state.cursor >= delivery.through else {
            throw LibrarySyncError.staleCommit
        }
        _ = try state.checked()
        let key = "library.v1." + owner
        return try database.dbWriter.write { db in
            let recipient = try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1")
            let stored = try LocalSyncCursorRecord.fetchOne(db, key: key)
            let generation = try String.fetchOne(db, sql: "SELECT generation FROM library_replica WHERE ownerKey=?",
                                                 arguments: [owner])
            guard recipient == owner, stored?.lastSyncedCursor == previous?.cursor,
                  generation == previous?.generation.uuidString else { throw LibrarySyncError.staleCommit }

            let edits = try LibraryEdit.pending(db, owner: owner)
            let latestNotes = Dictionary(
                edits.filter(\.isNote).map { ($0.itemID, $0) }, uniquingKeysWith: { _, newer in newer }
            )
            var pending: [String: [LibraryEdit]] = [:]
            let deletedItems = Set(edits.compactMap { edit in
                edit.isDelete && delivery.acknowledged.contains(edit.mutation.mutation_id) ? edit.itemID : nil
            })
            guard deletedItems.allSatisfy({ state.items[$0] == nil }) else { throw LibrarySyncError.invalidReceipt }
            for edit in edits {
                if delivery.acknowledged.contains(edit.mutation.mutation_id) || deletedItems.contains(edit.itemID) {
                    try db.execute(sql: "DELETE FROM library_delivery WHERE ownerKey=? AND operationID=?",
                                   arguments: [owner, edit.mutation.mutation_id])
                } else {
                    pending[edit.itemID, default: []].append(edit)
                }
            }
            let deleting = Set(pending.compactMap { id, rows in rows.contains(where: \.isDelete) ? id : nil })
            let anchors = try AnchorProjection.commit(
                db, state: state, owner: owner, delivery: delivery, deletedItems: deletedItems
            )
            let drafts = Set(anchors.pending.map { $0.record.libraryItemID })
            // Only the forced inventory requested *after* the terminal response
            // may supply these IDs. A prior pull cannot retire them. The removal,
            // current edition and cursor commit together, or all roll back.
            if !reconcilingReadStatuses.isEmpty, state.generation != previous?.generation {
                for command in reconcilingReadStatuses {
                    guard command.ownerKey == owner, command.rejectedStatusID == command.acknowledgementID,
                          let id = command.itemID, let remote = state.items[id],
                          remote.articleID == command.articleID, let version = command.contentVersion,
                          let revision = command.observedRevision, let current = remote.readRevision,
                          remote.article.contentVersion > version ||
                              (remote.article.contentVersion == version && current >= revision),
                          let data = try Data.fetchOne(db, sql: """
                            SELECT payload FROM reading_delivery WHERE ownerKey=? AND operationID=? AND statusItem=?
                            """, arguments: [owner, command.id, id]),
                          try JSONDecoder().decode(ReadingIntent.self, from: data) == command else { continue }
                    try db.execute(sql: """
                        DELETE FROM reading_delivery WHERE ownerKey=? AND operationID=? AND statusItem=?
                        """, arguments: [owner, command.id, id])
                }
            }
            let statuses = Set(try String.fetchAll(db, sql: """
                SELECT statusItem FROM reading_delivery WHERE ownerKey=? AND statusItem IS NOT NULL
                """, arguments: [owner]))
            let existing = try LocalLibraryRecord.fetchAll(db)
            let byID = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
            var removed = deletedItems
            var invalidated = Set(deletedItems.compactMap { previous?.items[$0]?.articleID })
            var changed = Set<String>()
            for id in deletedItems {
                if let remote = previous?.items[id] {
                    var row = LocalLibraryRecord(from: remote)
                    row.readOwnerKey = owner
                    try Self.invalidateBody(db, key: row.bodyStorageKey)
                }
            }
            var held = false
            for row in existing where row.readOwnerKey == owner && state.items[row.id] == nil {
                // Offline placeholders and provisional imports have no confirmed
                // server identity. A URL, title or article id cannot adopt them.
                guard previous?.items[row.id]?.articleID == row.articleID ||
                        (confirmedBeforeRestore.contains(row.id) && row.readRevision != nil && UUID(uuidString: row.id) != nil)
                else { continue }
                try Self.invalidateBody(db, key: row.bodyStorageKey)
                if row.noteLineage.pending || row.otherNote != nil || pending[row.id] != nil
                    || statuses.contains(row.id) || drafts.contains(row.id) {
                    // Leave private edits available locally. Never recreate a
                    // deleted save or infer a new remote row to attach them to.
                    held = true
                    var draft = row
                    draft.accessState = AccessState.metadataOnly.rawValue
                    draft.bodyCompleteness = BodyCompleteness.empty.rawValue
                    draft.cachedContentText = ""
                    draft.audioEnclosureURL = nil
                    draft.transcriptSource = nil
                    if draft != row {
                        try draft.update(db)
                        changed.insert(row.id)
                    }
                    invalidated.insert(row.articleID)
                    continue
                }
                _ = try row.delete(db)
                removed.insert(row.id)
                invalidated.insert(row.articleID)
            }

            for (id, remote) in state.items where !deleting.contains(id) {
                var row = LocalLibraryRecord(from: remote)
                row.readOwnerKey = owner
                row.bodyCompleteness = BodyCompleteness.empty.rawValue
                if let local = byID[id] {
                    guard local.readOwnerKey == owner, local.articleID == remote.articleID else {
                        throw LibrarySyncError.staleCommit
                    }
                    if local.state == row.state { row.archivedAt = local.archivedAt }
                    let reuse = local.bodyStorageKey == row.bodyStorageKey && local.importStatus == row.importStatus
                        && (remote.article.accessState == .publicFull || remote.article.accessState == .authorizedFull)
                    if remote.guardedPublishedBody {
                        // The signed inventory retains identity and note state,
                        // never an offline authorization for this body.
                        if previous?.items[id]?.guardedPublishedBody != true || !reuse {
                            try Self.invalidateBody(db, key: local.bodyStorageKey)
                            invalidated.insert(local.articleID)
                        }
                    } else if reuse {
                        row.cachedContentText = local.cachedContentText
                        row.transcriptSource = local.transcriptSource
                        row.bodyCompleteness = local.bodyCompleteness
                    } else {
                        try Self.retainPodcastTranscript(db, from: local, into: &row)
                        try Self.invalidateBody(db, key: local.bodyStorageKey)
                        invalidated.insert(local.articleID)
                    }
                    // Returning to the original text (including "") is still a
                    // newer edit if an earlier command is already in flight.
                    // A matching old digest cannot authorize erasing that undo.
                    if let latest = latestNotes[id], latest.articleID == row.articleID,
                       latest.mutation.payload["note"] == .string(local.note), local.note != row.note {
                        let peer = row.note
                        let predecessor = pending[id]?.contains {
                            $0.isNote && $0.mutation.payload["base_note"] == .string(peer)
                        } == true
                        row.note = local.note
                        row.noteLineage = predecessor
                            ? NoteLineage.confirmed(peer).editing(local.note)
                            : NoteLineage(pending: true, other: peer)
                    } else {
                        let joined = local.noteLineage.reconcile(local: local.note, remote: row.note)
                        row.note = joined.text
                        row.noteLineage = joined.lineage
                    }
                    held = held || row.otherNote != nil
                    let localRevision = local.readRevision ?? -1
                    let remoteRevision = row.readRevision ?? -1
                    let sameEdition = local.contentVersion == row.contentVersion && local.accessState == row.accessState
                    if sameEdition && (localRevision > remoteRevision || (localRevision == remoteRevision && statuses.contains(id))) {
                        row.readCompleted = local.readCompleted
                        row.readRevision = local.readRevision
                        if local.contentVersion == row.contentVersion && local.accessState == row.accessState {
                            row.progressRatio = local.progressRatio
                            row.progressLocatorID = local.progressLocatorID
                            if localRevision > remoteRevision {
                                // The independent reading delivery already
                                // committed newer state. An older inventory
                                // cannot undo its combined read-and-archive.
                                // Pending placement edits project below.
                                row.state = local.state
                                row.archivedAt = local.archivedAt
                            }
                        }
                    } else if sameEdition && localRevision == remoteRevision && local.isCompleted {
                        row.readCompleted = true
                    }
                }
                for edit in pending[id] ?? [] {
                    guard edit.articleID == row.articleID else { throw LibrarySyncError.staleCommit }
                    edit.project(into: &row)
                }
                if row != byID[id] {
                    try row.save(db)
                    changed.insert(id)
                }
            }

            let saves = try DiscoverSaveProjection.commit(
                db, owner: owner, state: state, previous: previous,
                receipts: delivery.discoverReceipts, deleting: deleting
            )
            changed.formUnion(saves.unavailable.keys)
            invalidated.formUnion(saves.unavailable.values)
            removed.formUnion(saves.joined)
            for id in saves.joined {
                guard let binding = saves.bindings[id] else { throw LibrarySyncError.invalidReceipt }
                changed.insert(binding.itemID)
                invalidated.insert(binding.provisionalArticleID)
            }
            var committed = state
            committed.discoverBindings = saves.bindings.isEmpty ? nil : saves.bindings
            let data = try JSONEncoder().encode(committed)
            held = held || saves.conflict

            // The document store is keyed by article, not by save. Do not
            // delete caches belonging to an independent remaining save.
            for article in invalidated {
                let retained = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM local_library_items WHERE articleID = ?
                         AND (readOwnerKey IS NULL OR readOwnerKey != ? OR
                              (accessState IN ('public_full','authorized_full') AND bodyCompleteness != 'empty')))
                    """, arguments: [article, owner]) ?? false
                if retained { continue }
                for table in ["local_content_blocks", "local_transcript_segments", "local_article_documents", "local_translations"] {
                    try db.execute(sql: "DELETE FROM \(table) WHERE articleID=?", arguments: [article])
                }
            }
            try db.execute(sql: """
                INSERT INTO library_replica(ownerKey,generation,payload) VALUES(?,?,?)
                ON CONFLICT(ownerKey) DO UPDATE SET generation=excluded.generation,payload=excluded.payload
                """, arguments: [owner, state.generation.uuidString, data])
            let cursor = LocalSyncCursorRecord(
                id: key, deviceID: deviceID, lastSyncedCursor: state.cursor,
                minValidCursor: state.minimum, lastSyncedAt: Date()
            )
            try cursor.save(db)
            let records = try LocalLibraryRecord.fetchAll(db, sql: """
                SELECT * FROM local_library_items WHERE readOwnerKey=? ORDER BY savedAt DESC, id
                """, arguments: [owner])
            return LibraryProjection(records: records, removed: removed, invalidated: invalidated,
                                     changed: changed, hasPrivateDrafts: held, anchors: anchors.pending,
                                     resolvedAnchors: anchors.resolved, hasMoreAnchors: anchors.more,
                                     discoverBindings: saves.bindings, hasSaveEdits: saves.needsDelivery,
                                     pendingLinks: try DiscoverSaveIntent.pending(db, owner: owner).compactMap(\.linkChoice))
        }
    }
}

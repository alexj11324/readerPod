import Foundation
import GRDB
import Synchronization

public enum FractionalQueueOrder {
    public static let defaultStep: Double = 1024.0
    public static let minimumGap: Double = 1e-6

    /// Computes a fractional `queueOrder` value strictly between `before` and `after`.
    /// Returns `nil` when the gap is too narrow and callers should rebalance the list.
    public static func between(_ before: Double?, _ after: Double?) -> Double? {
        switch (before, after) {
        case (nil, nil):
            return defaultStep
        case (nil, let upper?):
            return upper - defaultStep
        case (let lower?, nil):
            return lower + defaultStep
        case (let lower?, let upper?):
            let gap = upper - lower
            guard gap > minimumGap else { return nil }
            return lower + gap / 2.0
        }
    }
}

public enum BulkLibraryAction: Equatable, Sendable {
    case archive
    case queue
    case delete
    case addTags([String])
    case removeTags([String])

    public var kind: BulkActionKind {
        switch self {
        case .archive: return .archive
        case .queue: return .queue
        case .delete: return .delete
        case .addTags: return .addTags
        case .removeTags: return .removeTags
        }
    }

    public var tags: [String]? {
        switch self {
        case .addTags(let tags), .removeTags(let tags):
            return LocalLibraryRecord.normalizeTags(tags)
        case .archive, .queue, .delete:
            return nil
        }
    }
}

public struct BulkUndoSnapshot: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let action: BulkLibraryAction
    public let previousRecords: [LocalLibraryRecord]
    public let createdAt: Date
    public internal(set) var cancelledLinks = CancelledLinkImports()

    public init(
        id: UUID = UUID(),
        action: BulkLibraryAction,
        previousRecords: [LocalLibraryRecord],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.action = action
        self.previousRecords = previousRecords
        self.createdAt = createdAt
    }
}

public struct BulkActionResult: Equatable, Sendable {
    public let updatedCount: Int
    public let undoSnapshot: BulkUndoSnapshot

    public init(updatedCount: Int, undoSnapshot: BulkUndoSnapshot) {
        self.updatedCount = updatedCount
        self.undoSnapshot = undoSnapshot
    }
}

public final class LibraryStore: Sendable {
    public let database: ReaderPodDatabase
    private let undoStack = Mutex<[BulkUndoSnapshot]>([])
    private let maxUndoHistory: Int

    public init(database: ReaderPodDatabase, maxUndoHistory: Int = 20) {
        self.database = database
        self.maxUndoHistory = max(1, maxUndoHistory)
    }

    // MARK: - Queries

    public func upsert(_ item: LocalLibraryRecord) throws {
        try database.upsert(item)
    }

    public func fetchItem(id: String) throws -> LocalLibraryRecord? {
        try database.dbWriter.read { db in
            try LocalLibraryRecord.fetchOne(db, sql:
                "SELECT l.* FROM local_library_items l WHERE l.id=? AND \(LibraryScope.active)", arguments: [id])
        }
    }

    public func fetchItems(
        state: LibraryState? = nil,
        sourceType: SourceType? = nil,
        favoriteOnly: Bool = false,
        tag: String? = nil,
        readStatus: ReadStatus? = nil,
        maxMinutes: Int? = nil,
        sort: LibrarySortOrder = .manual
    ) throws -> [LocalLibraryRecord] {
        var clauses: [String] = [LibraryScope.active]
        var arguments: [any DatabaseValueConvertible] = []

        if let state {
            clauses.append("state = ?")
            arguments.append(state.rawValue)
        }
        if let sourceType {
            clauses.append("sourceType = ?")
            arguments.append(sourceType.rawValue)
        }
        if favoriteOnly {
            clauses.append("isFavorite = 1")
        }
        if let readStatus {
            switch readStatus {
            case .unread:
                clauses.append("COALESCE(readCompleted, progressRatio = 1) = 0 AND progressRatio <= 0")
            case .inProgress:
                clauses.append("COALESCE(readCompleted, progressRatio = 1) = 0 AND progressRatio > 0")
            case .read:
                clauses.append("COALESCE(readCompleted, progressRatio = 1) = 1")
            }
        }

        let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let orderSQL: String
        switch sort {
        case .manual:
            orderSQL = "ORDER BY isPinned DESC, queueOrder ASC, savedAt DESC"
        case .dateAdded:
            orderSQL = "ORDER BY isPinned DESC, savedAt DESC"
        case .length:
            orderSQL = "ORDER BY isPinned DESC, COALESCE(durationSeconds, wordCount) ASC, savedAt DESC"
        case .publishDate:
            orderSQL = "ORDER BY isPinned DESC, publishedAt DESC, savedAt DESC"
        }

        let sql = "SELECT l.* FROM local_library_items l \(whereSQL) \(orderSQL)"
        var records = try database.dbWriter.read { db in
            try LocalLibraryRecord.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
        }

        if let tag {
            let normalizedTag = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedTag.isEmpty {
                records = records.filter { $0.tags.contains(normalizedTag) }
            }
        }

        if let maxMinutes {
            records = records.filter { $0.estimatedMinutes <= maxMinutes }
        }

        return records
    }

    public func searchOffline(
        query: String, state: LibraryState? = nil, owner: String? = nil
    ) throws -> [LocalLibraryRecord] {
        try database.searchOffline(query: query, state: state, owner: owner)
    }

    // MARK: - Triage & Single-Item Mutations

    enum ChangeField: Sendable {
        case placement, tags, pinned, favorite, progress, note, delete

        func accepts(_ row: LocalLibraryRecord, expected: LocalLibraryRecord) -> Bool {
            guard row.id == expected.id, row.articleID == expected.articleID,
                  row.readOwnerKey == expected.readOwnerKey, row.readRevision == expected.readRevision,
                  row.contentVersion == expected.contentVersion else { return false }
            switch self {
            case .placement: return UndoField.placement.matches(row, expected)
            case .tags: return UndoField.tags.matches(row, expected)
            case .pinned: return row.isPinned == expected.isPinned
            case .favorite: return row.isFavorite == expected.isFavorite
            case .progress: return UndoField.progress.matches(row, expected)
            case .note: return row.note == expected.note && row.noteLineage == expected.noteLineage
            case .delete:
                // A destructive action affects all fields, not just placement.
                return UndoField.progressWithPlacement.matches(row, expected)
                    && row.isPinned == expected.isPinned && row.isFavorite == expected.isFavorite
                    && row.tags == expected.tags && row.note == expected.note && row.noteLineage == expected.noteLineage
            }
        }
    }

    /// The selection, prior field, edit and outbox write share one transaction.
    /// No URL- or article-based fallback can authorize another saved copy.
    static func selected(
        _ db: Database, id: String, expected: LocalLibraryRecord?, field: ChangeField
    ) throws -> LocalLibraryRecord {
        if let expected, try !LibraryScope.authorized(db, owner: expected.readOwnerKey) {
            throw LibrarySyncError.staleCommit
        }
        if let current = expected, let owner = current.readOwnerKey, current.readRevision != nil {
            guard try LibraryScope.recipient(db) == owner else { throw LibrarySyncError.staleCommit }
        }
        if let row = try LocalLibraryRecord.fetchOne(db, key: id) {
            if let expected, !field.accepts(row, expected: expected) { throw LibrarySyncError.staleCommit }
            guard try LibraryScope.authorized(db, owner: row.readOwnerKey) else { throw LibrarySyncError.staleCommit }
            if row.readOwnerKey == nil {
                guard row.readRevision == nil,
                      try LibraryScope.deviceReceipt(db, itemID: row.id, articleID: row.articleID) else {
                    throw LibrarySyncError.staleCommit
                }
            }
            return row
        }
        // A freshly imported item can appear before its first local write.
        // Do not resurrect a missing remote save, preview or deletion.
        guard let expected, expected.id == id, expected.readRevision == nil,
              field != .delete, !id.hasPrefix("preview-") else {
            throw ReaderPodDatabaseError.itemNotFound(id: id)
        }
        if let owner = expected.readOwnerKey, let baseline = try Data.fetchOne(
            db, sql: "SELECT payload FROM library_replica WHERE ownerKey=?", arguments: [owner]
        ) {
            let state = try JSONDecoder().decode(LibraryReplica.self, from: baseline)
            guard state.ownerKey == owner, state.items[id] == nil else { throw LibrarySyncError.staleCommit }
        }
        try expected.insert(db)
        try LibraryScope.recordInsertion(db, row: expected)
        return expected
    }

    @discardableResult
    public func triage(
        itemID: String, to newState: LibraryState, queueOrder: Double? = nil,
        expected: LocalLibraryRecord? = nil
    ) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            var record = try Self.selected(db, id: itemID, expected: expected, field: .placement)
            let before = record
            record.state = newState.rawValue
            if newState == .archive {
                record.archivedAt = Date()
            } else {
                record.archivedAt = nil
            }
            if let queueOrder, queueOrder.isFinite {
                record.queueOrder = queueOrder
            } else if newState == .queue && record.queueOrder == 0 {
                let minOrder = try Double.fetchOne(
                    db,
                    sql: "SELECT MIN(queueOrder) FROM local_library_items l WHERE state=? AND \(LibraryScope.eligible)",
                    arguments: [LibraryState.queue.rawValue, record.readOwnerKey]
                )
                record.queueOrder = FractionalQueueOrder.between(nil, minOrder) ?? FractionalQueueOrder.defaultStep
            }
            try record.update(db)
            try LibraryEdit.record(db, before: before, after: record)
            return record
        }
    }

    @discardableResult
    public func setPinned(
        itemID: String, isPinned: Bool, expected: LocalLibraryRecord? = nil
    ) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID, expected: expected, field: .pinned) { record in
            record.isPinned = isPinned
        }
    }

    @discardableResult
    public func setFavorite(
        itemID: String, isFavorite: Bool, expected: LocalLibraryRecord? = nil
    ) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID, expected: expected, field: .favorite) { record in
            record.isFavorite = isFavorite
        }
    }

    @discardableResult
    public func setTags(
        itemID: String, tags: [String], expected: LocalLibraryRecord? = nil
    ) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID, expected: expected, field: .tags) { record in
            record.tags = tags
        }
    }

    @discardableResult
    public func setNote(
        itemID: String, note: String, expected: LocalLibraryRecord? = nil
    ) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            var row = try Self.selected(db, id: itemID, expected: expected, field: .note)
            let before = row
            row.noteLineage = before.lineageAfterEditing(note)
            row.note = note
            try row.update(db)
            try LibraryEdit.record(db, before: before, after: row)
            return row
        }
    }

    @discardableResult
    public func updateProgress(
        itemID: String,
        locatorID: String?,
        ratio: Double,
        expected: LocalLibraryRecord? = nil
    ) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID, expected: expected, field: .progress) { record in
            let wasComplete = record.isCompleted
            record.progressLocatorID = locatorID
            record.progressRatio = min(max(ratio, 0), 1)
            record.readCompleted = wasComplete // geometry/seek is not a read command
        }
    }

    /// Apply an explicit UI action to precisely the selected records. An
    /// archive selection is all-or-nothing with its local status mutation.
    /// No synthetic server generation, timestamp or reading duration.
    @discardableResult
    public func setLocalReadStatus(
        targets: [LocalLibraryRecord], isRead: Bool, archiveAfter: Bool
    ) throws -> [LocalLibraryRecord] {
        try database.dbWriter.write { db in
            var changed: [LocalLibraryRecord] = []
            for expected in targets {
                guard try LibraryScope.authorized(db, owner: expected.readOwnerKey),
                      var row = try LocalLibraryRecord.fetchOne(db, key: expected.id),
                      row.contentVersion == expected.contentVersion,
                      UndoField.progress.matches(row, expected),
                      !archiveAfter || UndoField.placement.matches(row, expected) else {
                    throw ReaderPodDatabaseError.invalidStateTransition("Library item changed")
                }
                if row.readOwnerKey == nil {
                    guard row.readRevision == nil,
                          try LibraryScope.deviceReceipt(db, itemID: row.id, articleID: row.articleID) else {
                        throw ReaderPodDatabaseError.invalidStateTransition("Library item changed")
                    }
                }
                row.readCompleted = isRead
                if !isRead {
                    row.progressRatio = 0
                    row.progressLocatorID = nil
                }
                if archiveAfter {
                    row.state = LibraryState.archive.rawValue
                    row.archivedAt = Date()
                }
                try row.update(db)
                changed.append(row)
            }
            return changed
        }
    }

    /// This additional local-only member does not change the immutable wire
    /// command or its IDs. Older processes can still decode ReadingIntent.
    private struct ReadingWriteContext: Decodable {
        struct Placement: Codable {
            let state: String
            let order: Double
            let archivedAt: Date?

            init(_ item: LocalLibraryRecord) {
                state = item.state
                order = item.queueOrder
                archivedAt = item.archivedAt
            }

            func matches(_ item: LocalLibraryRecord) -> Bool {
                item.state == state && item.queueOrder == order && item.archivedAt == archivedAt
            }
        }
        let archivePlacement: Placement?

        static func encode(_ intent: ReadingIntent, placement: Placement?) throws -> Data {
            let command = try JSONEncoder().encode(intent)
            guard let placement else { return command }
            guard var payload = try JSONSerialization.jsonObject(with: command) as? [String: Any] else {
                throw ReaderPodDatabaseError.invalidStateTransition("Unknown reading intent")
            }
            payload["archivePlacement"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(placement))
            return try JSONSerialization.data(withJSONObject: payload)
        }
    }

    /// The share extension's pending imports are not reading events. A status
    /// change is a single outstanding compare-and-set per owner and save;
    /// observations are separate immutable events and may be retried.
    public func enqueueReading(_ intents: [ReadingIntent]) throws {
        try database.dbWriter.write { db in
            for intent in intents {
                guard !intent.isAwaitingStatusRefresh, try LibraryScope.authorized(db, owner: intent.ownerKey) else {
                    throw ReaderPodDatabaseError.invalidStateTransition("Reading item changed")
                }
                var placement: ReadingWriteContext.Placement?
                if let id = intent.itemID {
                    guard let row = try LocalLibraryRecord.fetchOne(db, key: id),
                          row.readOwnerKey == intent.ownerKey, row.articleID == intent.articleID,
                          row.contentVersion == intent.contentVersion,
                          row.readRevision == intent.observedRevision else {
                        throw ReaderPodDatabaseError.invalidStateTransition("Reading item changed")
                    }
                    if intent.archiveAfter { placement = .init(row) }
                }
                let key = intent.desiredCompletion == nil ? nil : intent.itemID
                if let key, intent.requiresReadEdition == true, intent.duration == nil,
                   let pending = try Row.fetchOne(db, sql: """
                    SELECT operationID,payload FROM reading_delivery WHERE ownerKey=? AND statusItem=?
                    """, arguments: [intent.ownerKey, key]) {
                    let bytes: Data = pending["payload"]
                    let prior = try JSONDecoder().decode(ReadingIntent.self, from: bytes)
                    let priorID: String = pending["operationID"]
                    if prior.isUnboundLegacyStatus, prior.ownerKey == intent.ownerKey,
                       prior.itemID == key, prior.articleID == intent.articleID, prior.id == priorID {
                        // Only a new explicit choice may free this slot.
                        // Do not delete, edit, or retry the original envelope.
                        try db.execute(sql: """
                            UPDATE reading_delivery SET statusItem=NULL WHERE ownerKey=? AND statusItem=? AND operationID=?
                            """, arguments: [intent.ownerKey, key, priorID])
                    }
                }
                let encoded = try ReadingWriteContext.encode(intent, placement: placement)
                try db.execute(
                    sql: "INSERT INTO reading_delivery(operationID, ownerKey, statusItem, payload) VALUES(?,?,?,?)",
                    arguments: [intent.id, intent.ownerKey, key, encoded]
                )
            }
        }
    }

    public func readingDeviceID(owner: String) throws -> String {
        try database.dbWriter.write { db in
            let key = "recent.v1." + owner
            if let old = try LocalSyncCursorRecord.fetchOne(db, key: key) { return old.deviceID }
            let record = LocalSyncCursorRecord(id: key, deviceID: UUID().uuidString.lowercased())
            try record.insert(db)
            return record.deviceID
        }
    }

    public func pendingReading(owner: String, after: Int64) throws -> [(Int64, ReadingIntent)] {
        try database.dbWriter.read { db in
            var boundary = after
            while true {
                let rows = try Row.fetchAll(db, sql: """
                    SELECT seq, operationID, statusItem, payload FROM reading_delivery
                    WHERE ownerKey = ? AND seq > ? ORDER BY seq LIMIT 16
                    """, arguments: [owner, boundary])
                let next: [(Int64, ReadingIntent)] = try rows.compactMap { row in
                    let payload: Data = row["payload"]
                    let intent = try JSONDecoder().decode(ReadingIntent.self, from: payload)
                    let operationID: String = row["operationID"]
                    guard intent.ownerKey == owner, intent.id == operationID else {
                        throw ReaderPodDatabaseError.invalidStateTransition("Unknown reading intent")
                    }
                    let statusItem: String? = row["statusItem"]
                    guard !intent.isUnboundLegacyStatus || statusItem != nil else { return nil }
                    return (row["seq"] as Int64, intent)
                }
                if !next.isEmpty || rows.count < 16 { return next }
                guard let lastRow = rows.last else { return [] }
                let last: Int64 = lastRow["seq"]
                guard last > boundary else { return [] }

                boundary = last
            }
        }
    }

    /// Mark a single, positively rejected status as non-retryable while
    /// keeping the outstanding-operation fence until an authorized refresh.
    public func holdRejectedReading(
        _ intent: ReadingIntent, receipt: ReadingStatusRejection
    ) throws -> ReadingIntent {
        try database.dbWriter.write { db in
            guard receipt.ownerKey == intent.ownerKey,
                  receipt.operationID == intent.id, receipt.acknowledgementID == intent.acknowledgementID,
                  !intent.isAwaitingStatusRefresh, intent.desiredCompletion != nil, let id = intent.itemID,
                  try LibraryScope.authorized(db, owner: intent.ownerKey),
                  let data = try Data.fetchOne(db, sql: """
                    SELECT payload FROM reading_delivery WHERE ownerKey=? AND operationID=? AND statusItem=?
                    """, arguments: [intent.ownerKey, intent.id, id]),
                  try JSONDecoder().decode(ReadingIntent.self, from: data) == intent
            else { throw LibrarySyncError.staleCommit }
            var held = intent
            held.rejectedStatusID = receipt.acknowledgementID
            let context = try JSONDecoder().decode(ReadingWriteContext.self, from: data)
            let encoded = try ReadingWriteContext.encode(held, placement: context.archivePlacement)
            try db.execute(sql: """
                UPDATE reading_delivery SET payload=? WHERE ownerKey=? AND operationID=? AND statusItem=?
                """, arguments: [encoded, intent.ownerKey, intent.id, id])
            return held
        }
    }

    /// Commit only after validating the positive reply. Replayed acknowledgements
    /// are historical; never copy old tags, notes or status over a newer read.
    public func acceptReading(_ intent: ReadingIntent) throws -> LocalLibraryRecord? {
        try database.dbWriter.write { db in
            guard !intent.isAwaitingStatusRefresh, try LibraryScope.authorized(db, owner: intent.ownerKey) else { return nil }
            guard let data = try Data.fetchOne(db, sql: """
                SELECT payload FROM reading_delivery WHERE ownerKey = ? AND operationID = ?
                """, arguments: [intent.ownerKey, intent.id]),
                try JSONDecoder().decode(ReadingIntent.self, from: data) == intent else { return nil }
            var changed: LocalLibraryRecord?
            if let id = intent.itemID, let revision = intent.observedRevision, let completed = intent.desiredCompletion,
               var row = try LocalLibraryRecord.fetchOne(db, key: id),
               row.articleID == intent.articleID, row.readOwnerKey == intent.ownerKey,
               row.contentVersion == intent.contentVersion, row.readRevision == revision {
                row.readRevision = revision + 1
                row.readCompleted = completed
                if !completed {
                    row.progressRatio = 0
                    row.progressLocatorID = nil
                }
                if intent.archiveAfter,
                   let receipt = try? JSONDecoder().decode(ReadingWriteContext.self, from: data),
                   receipt.archivePlacement?.matches(row) == true {
                    // A later local move is not part of this acknowledgement.
                    // Older journals had no placement proof; the pull resolves it.
                    row.state = LibraryState.archive.rawValue
                    row.archivedAt = intent.occurredAt
                }
                try row.update(db)
                changed = row
            }
            try db.execute(
                sql: "DELETE FROM reading_delivery WHERE ownerKey = ? AND operationID = ?",
                arguments: [intent.ownerKey, intent.id]
            )
            return changed
        }
    }

    /// Commit a still-pristine placeholder for this exact save. A refresh
    /// may have installed a newer receipt while the import awaited its body.
    /// Never delete edited, highlighted, or otherwise unconfirmed records.
    public func acceptImportReceipt(
        placeholder: LocalLibraryRecord, receipt: LocalLibraryRecord,
        alreadyPresent: LocalLibraryRecord?
    ) throws {
        try database.dbWriter.write { db in
            guard let owner = placeholder.readOwnerKey, owner == receipt.readOwnerKey,
                  !receipt.id.isEmpty, !receipt.articleID.isEmpty,
                  placeholder.id != receipt.id, placeholder.articleID != receipt.articleID,
                  let current = try LocalLibraryRecord.fetchOne(db, key: placeholder.id),
                  current.readOwnerKey == owner, current.articleID == placeholder.articleID,
                  current.canonicalURL == placeholder.canonicalURL,
                  current.importStatus == "queued", current.state == placeholder.state,
                  current.queueOrder == placeholder.queueOrder,
                  current.isPinned == placeholder.isPinned, current.isFavorite == placeholder.isFavorite,
                  current.note == placeholder.note, current.noteLineage == placeholder.noteLineage,
                  current.tags == placeholder.tags,
                  UndoField.progress.matches(current, placeholder),
                  try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_highlights WHERE libraryItemID = ?",
                                  arguments: [placeholder.id]) == 0 else {
                throw ReaderPodDatabaseError.invalidStateTransition("Save changed before acknowledgement")
            }
            let target: LocalLibraryRecord
            if let latest = try LocalLibraryRecord.fetchOne(db, key: receipt.id) {
                guard let alreadyPresent, latest.id == alreadyPresent.id,
                      latest.articleID == receipt.articleID, latest.articleID == alreadyPresent.articleID,
                      latest.readOwnerKey == owner, alreadyPresent.readOwnerKey == owner,
                      latest.note == alreadyPresent.note, latest.noteLineage == alreadyPresent.noteLineage,
                      UndoField.progress.matches(latest, alreadyPresent) else {
                    throw ReaderPodDatabaseError.invalidStateTransition("Different save already materialized")
                }
                target = latest
            } else {
                guard alreadyPresent == nil else {
                    throw ReaderPodDatabaseError.invalidStateTransition("Receipt was removed during import")
                }
                target = receipt
                try receipt.insert(db)
            }
            guard (current.note.isEmpty || current.note == target.note),
                  Set(current.tags).isSubset(of: Set(target.tags)),
                  (!current.isFavorite || target.isFavorite), (!current.isPinned || target.isPinned),
                  try LocalLibraryRecord.deleteOne(db, key: current.id) else {
                throw ReaderPodDatabaseError.invalidStateTransition("Keep independent local edits")
            }
        }
    }

    @discardableResult
    public func deleteItem(
        id: String, enqueueDeletion: Bool = false, expected: LocalLibraryRecord? = nil
    ) throws -> CancelledLinkImports {
        try database.dbWriter.write { db in
            var cancelled = CancelledLinkImports()
            if expected == nil, try LocalLibraryRecord.fetchOne(db, key: id) == nil { return cancelled }
            let row = try Self.selected(db, id: id, expected: expected, field: .delete)
            try cancelled.remove(db, row: row)
            if enqueueDeletion { try LibraryEdit.record(db, before: row, after: nil) }
            guard try LocalLibraryRecord.deleteOne(db, key: id) else { throw LibrarySyncError.staleCommit }
            return cancelled
        }
    }

    // MARK: - Fractional Queue Reordering

    /// Moves `itemID` between `beforeID` (predecessor) and `afterID` (successor) in `state`.
    /// Automatically rebalances fractional `queueOrder` indices if the floating-point gap collapses.
    @discardableResult
    public func reorderItem(
        id itemID: String,
        in state: LibraryState = .queue,
        before beforeID: String?,
        after afterID: String?
    ) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            var target = try Self.selected(db, id: itemID, expected: nil, field: .placement)
            guard target.state == state.rawValue else { throw LibrarySyncError.staleCommit }
            func neighborOrder(_ neighbor: String?) throws -> Double? {
                guard let neighbor else { return nil }
                let row = try Self.selected(db, id: neighbor, expected: nil, field: .placement)
                guard row.readOwnerKey == target.readOwnerKey, row.state == state.rawValue else {
                    throw LibrarySyncError.staleCommit
                }
                return row.queueOrder
            }
            let beforeOrder = try neighborOrder(beforeID)
            let afterOrder = try neighborOrder(afterID)

            if let newOrder = FractionalQueueOrder.between(beforeOrder, afterOrder) {
                target.queueOrder = newOrder
                try target.update(db)
                return target
            }

            // Gap collapsed (or equal keys): rebalance the entire state slice cleanly.
            var ordered = try LocalLibraryRecord.fetchAll(
                db,
                sql: "SELECT l.* FROM local_library_items l WHERE state = ? AND \(LibraryScope.eligible) ORDER BY isPinned DESC, queueOrder ASC, savedAt DESC",
                arguments: [state.rawValue, target.readOwnerKey]
            )
            ordered.removeAll { $0.id == itemID }

            let insertIndex: Int
            if let beforeID, let idx = ordered.firstIndex(where: { $0.id == beforeID }) {
                insertIndex = idx + 1
            } else if let afterID, let idx = ordered.firstIndex(where: { $0.id == afterID }) {
                insertIndex = idx
            } else {
                insertIndex = ordered.count
            }
            ordered.insert(target, at: min(max(insertIndex, 0), ordered.count))

            for (idx, var rec) in ordered.enumerated() {
                rec.queueOrder = Double(idx + 1) * FractionalQueueOrder.defaultStep
                try rec.update(db)
                if rec.id == itemID {
                    target = rec
                }
            }
            return target
        }
    }

    /// Convenience drag-to-reorder helper by destination index within `state`.
    @discardableResult
    public func moveItem(
        id itemID: String,
        toIndex destinationIndex: Int,
        in state: LibraryState = .queue
    ) throws -> LocalLibraryRecord {
        let items = try fetchItems(state: state, sort: .manual).filter { $0.id != itemID }
        let clamped = min(max(destinationIndex, 0), items.count)
        let beforeID = clamped > 0 ? items[clamped - 1].id : nil
        let afterID = clamped < items.count ? items[clamped].id : nil
        return try reorderItem(id: itemID, in: state, before: beforeID, after: afterID)
    }

    // MARK: - Bulk Actions + In-Memory Undo

    @discardableResult
    public func performBulkAction(
        _ action: BulkLibraryAction,
        itemIDs: [String],
        expected: [LocalLibraryRecord]? = nil
    ) throws -> BulkActionResult {
        guard !itemIDs.isEmpty else {
            let emptySnapshot = BulkUndoSnapshot(action: action, previousRecords: [])
            return BulkActionResult(updatedCount: 0, undoSnapshot: emptySnapshot)
        }

        var seenIDs = Set<String>()
        let uniqueIDs = itemIDs.filter { seenIDs.insert($0).inserted }

        let result: BulkActionResult = try database.dbWriter.write { db in
            var previousRecords: [LocalLibraryRecord] = []
            if let expected {
                guard expected.count == uniqueIDs.count, Set(expected.map(\.id)) == Set(uniqueIDs) else {
                    throw LibrarySyncError.staleCommit
                }
                let field: ChangeField
                switch action {
                case .archive, .queue: field = .placement
                case .addTags, .removeTags: field = .tags
                case .delete: field = .delete
                }
                previousRecords = try expected.map { try Self.selected(db, id: $0.id, expected: $0, field: field) }
            } else {
                for offset in stride(from: 0, to: uniqueIDs.count, by: 400) {
                    let slice = Array(uniqueIDs[offset..<min(offset + 400, uniqueIDs.count)])
                    let placeholders = slice.map { _ in "?" }.joined(separator: ", ")
                    previousRecords += try LocalLibraryRecord.fetchAll(
                        db, sql: "SELECT l.* FROM local_library_items l WHERE \(LibraryScope.active) AND id IN (\(placeholders))",
                        arguments: StatementArguments(slice)
                    )
                }
                guard previousRecords.count == uniqueIDs.count else { throw LibrarySyncError.staleCommit }
            }

            var cancelled = CancelledLinkImports()
            var updatedCount = 0
            for var record in previousRecords {
                let before = record
                switch action {
                case .archive:
                    record.state = LibraryState.archive.rawValue
                    record.archivedAt = Date()
                    try record.update(db)
                    updatedCount += 1
                case .queue:
                    record.state = LibraryState.queue.rawValue
                    record.archivedAt = nil
                    try record.update(db)
                    updatedCount += 1
                case .delete:
                    try cancelled.remove(db, row: record)
                    if try record.delete(db) {
                        updatedCount += 1
                    }
                case .addTags(let tagsToAdd):
                    let merged = LocalLibraryRecord.normalizeTags(record.tags + tagsToAdd)
                    record.tags = merged
                    try record.update(db)
                    updatedCount += 1
                case .removeTags(let tagsToRemove):
                    let removalSet = Set(LocalLibraryRecord.normalizeTags(tagsToRemove))
                    record.tags = record.tags.filter { !removalSet.contains($0) }
                    try record.update(db)
                    updatedCount += 1
                }
                if case .delete = action {
                    try LibraryEdit.record(db, before: before, after: nil)
                } else {
                    try LibraryEdit.record(db, before: before, after: record)
                }
            }

            if expected != nil && updatedCount != uniqueIDs.count { throw LibrarySyncError.staleCommit }
            var snapshot = BulkUndoSnapshot(action: action, previousRecords: previousRecords)
            snapshot.cancelledLinks = cancelled
            return BulkActionResult(updatedCount: updatedCount, undoSnapshot: snapshot)
        }

        // A scoped caller has its own conditional, field-specific inverse.
        // Do not expose a second full-row rollback for the same transaction.
        if expected == nil && !result.undoSnapshot.previousRecords.isEmpty {
            pushUndoSnapshot(result.undoSnapshot)
        }
        return result
    }

    public var canUndoBulkAction: Bool {
        undoStack.withLock { !$0.isEmpty }
    }

    @discardableResult
    public func undoLastBulkAction() throws -> BulkUndoSnapshot? {
        let snapshot = undoStack.withLock { stack -> BulkUndoSnapshot? in
            stack.popLast()
        }
        guard let snapshot else { return nil }
        try undo(snapshot)
        return snapshot
    }

    public func undo(_ snapshot: BulkUndoSnapshot) throws {
        try database.dbWriter.write { db in
            for record in snapshot.previousRecords {
                let current = try LocalLibraryRecord.fetchOne(db, key: record.id)
                guard try LibraryScope.authorized(db, owner: record.readOwnerKey) else { throw LibrarySyncError.staleCommit }
                if case .delete = snapshot.action, current != nil { throw LibrarySyncError.staleCommit }
                try record.save(db)
                try LibraryScope.recordInsertion(db, row: record, previous: current)
                try snapshot.cancelledLinks.restore(db, row: record)
            }
        }
    }

    // An app-level Undo is a conditional inverse, not a library rollback.
    public enum UndoField: Equatable, Sendable {
        case placement, tags, progress, progressWithPlacement, deletion

        public func matches(_ current: LocalLibraryRecord, _ applied: LocalLibraryRecord) -> Bool {
            guard current.id == applied.id, current.articleID == applied.articleID,
                  current.readOwnerKey == applied.readOwnerKey else { return false }
            switch self {
            case .placement: return current.state == applied.state && current.queueOrder == applied.queueOrder
            case .tags: return current.tags == applied.tags
            case .progressWithPlacement:
                return Self.progress.matches(current, applied) && Self.placement.matches(current, applied)
            case .progress:
                return current.progressRatio == applied.progressRatio
                    && current.progressLocatorID == applied.progressLocatorID
                    && current.readCompleted == applied.readCompleted
                    && current.readRevision == applied.readRevision
                    && current.readOwnerKey == applied.readOwnerKey
            case .deletion: return false
            }
        }
    }

    public func undoRows(for ids: Set<String>) throws -> [LocalLibraryRecord] {
        guard !ids.isEmpty else { return [] }
        let keys = Array(ids)
        return try database.dbWriter.read { db in
            var rows: [LocalLibraryRecord] = []
            for start in stride(from: 0, to: keys.count, by: 400) {
                let window = Array(keys[start..<min(start + 400, keys.count)])
                let placeholders = window.map { _ in "?" }.joined(separator: ",")
                rows += try LocalLibraryRecord.fetchAll(
                    db, sql: "SELECT l.* FROM local_library_items l WHERE \(LibraryScope.active) AND id IN (\(placeholders))",
                    arguments: StatementArguments(window)
                )
            }
            return rows
        }
    }

    /// Preserve concurrent saves and edits not covered by this action. A missing
    /// item can only be inserted for a deletion, never for a placement or edit.
    public func restoreLocalChange(
        field: UndoField, before: [LocalLibraryRecord], applied: [String: LocalLibraryRecord],
        cancelledLinks: CancelledLinkImports = CancelledLinkImports()
    ) throws -> Set<String> {
        try database.dbWriter.write { db in
            var restored = Set<String>()
            let active = try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1")
            for previous in before {
                guard try LibraryScope.authorized(db, owner: previous.readOwnerKey) else { continue }
                if let owner = previous.readOwnerKey, previous.readRevision != nil, owner != active { continue }
                if field == .deletion {
                    guard try LocalLibraryRecord.fetchOne(db, key: previous.id) == nil else { continue }
                    if let owner = previous.readOwnerKey {
                        for edit in try LibraryEdit.pending(db, owner: owner)
                            where edit.itemID == previous.id && edit.articleID == previous.articleID && edit.isDelete {
                            try db.execute(sql: "DELETE FROM library_delivery WHERE operationID=? AND ownerKey=?",
                                           arguments: [edit.mutation.mutation_id, owner])
                        }
                    }
                    try previous.insert(db)
                    try LibraryScope.recordInsertion(db, row: previous)
                    try cancelledLinks.restore(db, row: previous)
                } else {
                    guard var row = try LocalLibraryRecord.fetchOne(db, key: previous.id),
                          let expected = applied[row.id], row.articleID == previous.articleID,
                          field.matches(row, expected) else { continue }
                    let beforeUndo = row
                    switch field {
                    case .placement:
                        row.state = previous.state
                        row.queueOrder = previous.queueOrder
                        row.archivedAt = previous.archivedAt
                    case .tags:
                        row.tags = previous.tags
                    case .progress, .progressWithPlacement:
                        row.progressRatio = previous.progressRatio
                        row.progressLocatorID = previous.progressLocatorID
                        row.readCompleted = previous.readCompleted
                        if field == .progressWithPlacement {
                            row.state = previous.state
                            row.queueOrder = previous.queueOrder
                            row.archivedAt = previous.archivedAt
                        }
                        // Revisions are confirmed server facts, never local undo metadata.
                    case .deletion: continue
                    }
                    try row.update(db)
                    if field == .placement || field == .tags {
                        try LibraryEdit.record(db, before: beforeUndo, after: row)
                    }
                }
                restored.insert(previous.id)
            }
            return restored
        }
    }

    // MARK: - Content & Transcript Caching

    public func saveContentBlocks(
        articleID: String,
        blocks: [ContentBlock],
        localMediaPaths: [String: String] = [:]
    ) throws {
        try database.saveContentBlocks(articleID: articleID, blocks: blocks, localMediaPaths: localMediaPaths)
    }

    public func fetchContentBlocks(articleID: String) throws -> [ContentBlock] {
        try database.fetchContentBlocks(articleID: articleID)
    }

    public func saveTranscriptSegments(articleID: String, segments: [TranscriptSegment]) throws {
        try database.saveTranscriptSegments(articleID: articleID, segments: segments)
    }

    public func fetchTranscriptSegments(articleID: String) throws -> [TranscriptSegment] {
        try database.fetchTranscriptSegments(articleID: articleID)
    }

    public func saveArticleDocument(_ document: LocalArticleDocumentRecord) throws {
        try database.saveArticleDocument(document)
    }

    public func saveArticleDocument(
        articleID: String,
        contentVersion: Int,
        contentFormat: String,
        markdownBody: String?,
        contentSha256: String?,
        sidecar: MarkdownSidecar?
    ) throws {
        try database.saveArticleDocument(
            articleID: articleID,
            contentVersion: contentVersion,
            contentFormat: contentFormat,
            markdownBody: markdownBody,
            contentSha256: contentSha256,
            sidecar: sidecar
        )
    }

    public func fetchArticleDocument(articleID: String) throws -> LocalArticleDocumentRecord? {
        try database.fetchArticleDocument(articleID: articleID)
    }

    // MARK: - Private Helpers

    private func mutateItem(
        id: String, expected: LocalLibraryRecord?, field: ChangeField,
        _ transform: (inout LocalLibraryRecord) -> Void
    ) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            var record = try Self.selected(db, id: id, expected: expected, field: field)
            let before = record
            transform(&record)
            try record.update(db)
            try LibraryEdit.record(db, before: before, after: record)
            return record
        }
    }

    private func pushUndoSnapshot(_ snapshot: BulkUndoSnapshot) {
        undoStack.withLock { stack in
            stack.append(snapshot)
            if stack.count > maxUndoHistory {
                stack.removeFirst(stack.count - maxUndoHistory)
            }
        }
    }
}

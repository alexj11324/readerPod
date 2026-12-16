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

    /// Read-only check for the already-rendered ordinary saved web article.
    /// This suppresses a heuristic refetch; it never grants display or storage access.
    public func hasVerifiedStoredWebMarkdown(
        itemID: String, articleID: String, canonicalURL: String, contentVersion: Int
    ) throws -> Bool {
        try database.dbWriter.read { db in
            guard contentVersion > 0,
                  let item = try LocalLibraryRecord.fetchOne(db, key: itemID),
                  item.articleID == articleID, item.canonicalURL == canonicalURL,
                  item.contentVersion == contentVersion, item.sourceType == SourceType.web.rawValue,
                  item.accessState == AccessState.publicFull.rawValue,
                  item.importStatus == ImportStatus.ready.rawValue,
                  item.bodyCompleteness == BodyCompleteness.full.rawValue,
                  [SavedVia.manual.rawValue, SavedVia.shareExtension.rawValue].contains(item.savedVia),
                  let doc = try LocalArticleDocumentRecord.fetchOne(db, key: articleID),
                  doc.contentVersion == contentVersion,
                  doc.contentFormat == MarkdownBlockProjector.canonicalContentFormat,
                  let markdown = doc.markdownBody,
                  !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let digest = doc.contentSha256, digest == LocatorBuilder.sha256Hex(markdown)
            else { return false }
            return true
        }
    }

    public func fetchItem(id: String) throws -> LocalLibraryRecord? {
        try database.fetchItem(id: id)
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
        var clauses: [String] = []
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
                clauses.append("progressRatio <= 0")
            case .inProgress:
                clauses.append("progressRatio > 0 AND progressRatio < 0.95")
            case .read:
                clauses.append("progressRatio >= 0.95")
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

        let sql = "SELECT * FROM local_library_items \(whereSQL) \(orderSQL)"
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

    public func searchOffline(query: String, state: LibraryState? = nil) throws -> [LocalLibraryRecord] {
        try database.searchOffline(query: query, state: state)
    }

    // MARK: - Triage & Single-Item Mutations

    @discardableResult
    public func triage(itemID: String, to newState: LibraryState) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            guard var record = try LocalLibraryRecord.fetchOne(db, key: itemID) else {
                throw ReaderPodDatabaseError.itemNotFound(id: itemID)
            }
            record.state = newState.rawValue
            if newState == .archive {
                record.archivedAt = Date()
            } else {
                record.archivedAt = nil
            }
            if newState == .queue && record.queueOrder == 0 {
                let minOrder = try Double.fetchOne(
                    db,
                    sql: "SELECT MIN(queueOrder) FROM local_library_items WHERE state = ?",
                    arguments: [LibraryState.queue.rawValue]
                )
                record.queueOrder = FractionalQueueOrder.between(nil, minOrder) ?? FractionalQueueOrder.defaultStep
            }
            try record.update(db)
            return record
        }
    }

    @discardableResult
    public func setPinned(itemID: String, isPinned: Bool) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID) { record in
            record.isPinned = isPinned
        }
    }

    @discardableResult
    public func setFavorite(itemID: String, isFavorite: Bool) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID) { record in
            record.isFavorite = isFavorite
        }
    }

    @discardableResult
    public func setTags(itemID: String, tags: [String]) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID) { record in
            record.tags = tags
        }
    }

    @discardableResult
    public func setNote(itemID: String, note: String) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID) { record in
            record.note = note
        }
    }

    @discardableResult
    public func updateProgress(
        itemID: String,
        locatorID: String?,
        ratio: Double
    ) throws -> LocalLibraryRecord {
        try mutateItem(id: itemID) { record in
            record.progressLocatorID = locatorID
            record.progressRatio = min(max(ratio, 0), 1)
        }
    }

    public func deleteItem(id: String) throws {
        try database.dbWriter.write { db in
            _ = try LocalLibraryRecord.deleteOne(db, key: id)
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
            guard var target = try LocalLibraryRecord.fetchOne(db, key: itemID) else {
                throw ReaderPodDatabaseError.itemNotFound(id: itemID)
            }

            let beforeOrder: Double? = try beforeID.flatMap {
                try LocalLibraryRecord.fetchOne(db, key: $0)?.queueOrder
            }
            let afterOrder: Double? = try afterID.flatMap {
                try LocalLibraryRecord.fetchOne(db, key: $0)?.queueOrder
            }

            if let newOrder = FractionalQueueOrder.between(beforeOrder, afterOrder) {
                target.queueOrder = newOrder
                try target.update(db)
                return target
            }

            // Gap collapsed (or equal keys): rebalance the entire state slice cleanly.
            var ordered = try LocalLibraryRecord.fetchAll(
                db,
                sql: "SELECT * FROM local_library_items WHERE state = ? ORDER BY isPinned DESC, queueOrder ASC, savedAt DESC",
                arguments: [state.rawValue]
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
        itemIDs: [String]
    ) throws -> BulkActionResult {
        guard !itemIDs.isEmpty else {
            let emptySnapshot = BulkUndoSnapshot(action: action, previousRecords: [])
            return BulkActionResult(updatedCount: 0, undoSnapshot: emptySnapshot)
        }

        var seenIDs = Set<String>()
        let uniqueIDs = itemIDs.filter { seenIDs.insert($0).inserted }

        let result: BulkActionResult = try database.dbWriter.write { db in
            let placeholders = uniqueIDs.map { _ in "?" }.joined(separator: ", ")
            let previousRecords = try LocalLibraryRecord.fetchAll(
                db,
                sql: "SELECT * FROM local_library_items WHERE id IN (\(placeholders))",
                arguments: StatementArguments(uniqueIDs)
            )

            var updatedCount = 0
            for var record in previousRecords {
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
            }

            let snapshot = BulkUndoSnapshot(action: action, previousRecords: previousRecords)
            return BulkActionResult(updatedCount: updatedCount, undoSnapshot: snapshot)
        }

        if !result.undoSnapshot.previousRecords.isEmpty {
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
                try record.save(db)
            }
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
        id: String,
        _ transform: (inout LocalLibraryRecord) -> Void
    ) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            guard var record = try LocalLibraryRecord.fetchOne(db, key: id) else {
                throw ReaderPodDatabaseError.itemNotFound(id: id)
            }
            transform(&record)
            try record.update(db)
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

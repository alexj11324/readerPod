import Foundation
import GRDB

/// An in-memory, same-action undo ticket, not a persistent queue and not a
/// grant to delete anything on the server. Only the exact local receipt
/// removed by this transaction can be restored.
public struct CancelledLinkImports: Equatable, Sendable {
    private var operations: [String: PendingImportRecord] = [:]

    public init() {}

    public var isEmpty: Bool { operations.isEmpty }

    private static func key(for row: LocalLibraryRecord) -> String? {
        guard row.readRevision == nil, row.readOwnerKey != nil,
              row.importStatus == ImportStatus.queued.rawValue else { return nil }
        switch SavedVia(rawValue: row.savedVia) {
        case .manual: return "ios-save-" + row.id
        case .shareExtension: return "ios-share-" + row.id
        default: return nil
        }
    }

    private static func owns(_ operation: PendingImportRecord, _ row: LocalLibraryRecord) -> Bool {
        operation.shareCapture == false && operation.ownerKey == row.readOwnerKey &&
            operation.shareItemID == row.id && operation.shareArticleID == row.articleID &&
            operation.savedVia == row.savedVia && operation.submittedURL == row.canonicalURL &&
            operation.idempotencyKey == key(for: row)
    }

    mutating func remove(_ db: Database, row: LocalLibraryRecord) throws {
        guard let key = Self.key(for: row),
              let operation = try PendingImportRecord.fetchOne(db, key: key) else { return }
        // Legacy records without an exact binding stay quarantined. Do
        // not cancel another operation merely because it shares the URL.
        guard operation.isShareDelivery else { return }
        guard let owner = row.readOwnerKey, try LibraryScope.recipient(db) == owner,
              Self.owns(operation, row), operations[row.id] == nil,
              try PendingImportRecord.deleteOne(db, key: key) else { throw LibrarySyncError.staleCommit }
        operations[row.id] = operation
    }

    func restore(_ db: Database, row: LocalLibraryRecord) throws {
        guard let operation = operations[row.id] else { return }
        guard let owner = row.readOwnerKey, try LibraryScope.recipient(db) == owner,
              Self.owns(operation, row),
              try PendingImportRecord.fetchOne(db, key: operation.idempotencyKey) == nil else {
            throw LibrarySyncError.staleCommit
        }
        // A deliberate new save while the undo toast was visible wins.
        // Do not revive an older upload into a second cloud operation.
        guard try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM local_library_items
            WHERE id!=? AND readOwnerKey=? AND canonicalURL=? AND savedVia=? AND readRevision IS NULL
            """, arguments: [row.id, owner, row.canonicalURL, row.savedVia]) == 0 else {
            throw LibrarySyncError.staleCommit
        }
        try operation.insert(db)
    }
}

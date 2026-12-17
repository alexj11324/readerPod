import Foundation
import GRDB

/// The ordinary in-app import outbox. Unowned legacy work and Share delivery are stored
/// elsewhere and are never read or assigned here. The caller supplies the verified
/// account namespace; this repository is not an authentication authority.
public struct OwnedOrdinaryImportOutbox: Sendable {
    public struct Owner: Hashable, Sendable {
        fileprivate let value: String

        public init?(accountNamespace: String) {
            guard !accountNamespace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            value = accountNamespace
        }
    }

    private let database: ReaderPodDatabase

    public init(database: ReaderPodDatabase) {
        self.database = database
    }

    public func enqueue(_ record: PendingImportRecord, owner: Owner) throws {
        try database.dbWriter.write { db in
            try db.execute(sql: """
                INSERT INTO owned_ordinary_import_outbox
                    (owner, idempotencyKey, submittedURL, savedVia, tagsJSON, note, xSaveMode,
                     isFavorite, isArchived, createdAt, retryCount, lastError)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    owner.value, record.idempotencyKey, record.submittedURL, record.savedVia,
                    record.tagsJSON, record.note, record.xSaveMode, record.isFavorite, record.isArchived,
                    record.createdAt, record.retryCount, record.lastError
                ])
        }
    }

    public func pending(owner: Owner) throws -> [PendingImportRecord] {
        try database.dbWriter.read { db in
            try PendingImportRecord.fetchAll(db, sql: """
                SELECT idempotencyKey, submittedURL, savedVia, tagsJSON, note, xSaveMode,
                       isFavorite, isArchived, createdAt, retryCount, lastError
                FROM owned_ordinary_import_outbox
                WHERE owner = ? AND remoteItemID IS NULL ORDER BY createdAt, idempotencyKey
                """, arguments: [owner.value])
        }
    }

    @discardableResult
    public func acknowledge(_ idempotencyKey: String, owner: Owner) throws -> Bool {
        try database.dbWriter.write { db in
            try db.execute(sql: """
                DELETE FROM owned_ordinary_import_outbox WHERE owner = ? AND idempotencyKey = ? AND remoteItemID IS NULL
                """, arguments: [owner.value, idempotencyKey])
            return db.changesCount == 1
        }
    }

    /// Discards unfinished work for the exact account after a verified server erasure.
    /// Never call on sign-out. Confirmed receipt identities still fence local Library
    /// projections and must stay until their corresponding rows can be safely retired.
    @discardableResult
    public func discardPendingAfterVerifiedErasure(owner: Owner) throws -> Int {
        try database.dbWriter.write { db in
            try db.execute(sql: """
                DELETE FROM owned_ordinary_import_outbox WHERE owner = ? AND remoteItemID IS NULL
                """, arguments: [owner.value])
            return db.changesCount
        }
    }

    /// Records the backend item observed on the same lease and removes the pending
    /// payload from projection. The exact item identity, not URL, is the handoff.
    @discardableResult
    public func recordReceipt(_ itemID: String, for idempotencyKey: String, owner: Owner) throws -> Bool {
        guard !itemID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return try database.dbWriter.write { db in
            try db.execute(sql: """
                UPDATE owned_ordinary_import_outbox
                SET remoteItemID = ?, submittedURL = '', note = '', tagsJSON = '[]', lastError = NULL
                WHERE owner = ? AND idempotencyKey = ? AND remoteItemID IS NULL
                """, arguments: [itemID, owner.value, idempotencyKey])
            return db.changesCount == 1
        }
    }

    public func receiptItemIDs(owner: Owner) throws -> Set<String> {
        try database.dbWriter.read { db in
            let ids = try String.fetchAll(db, sql: """
                SELECT remoteItemID FROM owned_ordinary_import_outbox
                WHERE owner = ? AND remoteItemID IS NOT NULL
                """, arguments: [owner.value])
            return Set(ids)
        }
    }

    /// Only item identities, never another owner's pending requests or content.
    public func managedReceiptItemIDs() throws -> Set<String> {
        try database.dbWriter.read { db in
            Set(try String.fetchAll(db, sql: """
                SELECT DISTINCT remoteItemID FROM owned_ordinary_import_outbox WHERE remoteItemID IS NOT NULL
                """))
        }
    }

    @discardableResult
    public func markRejected(_ idempotencyKey: String, owner: Owner) throws -> Bool {
        try database.dbWriter.write { db in
            try db.execute(sql: """
                UPDATE owned_ordinary_import_outbox SET lastError = 'server_rejected'
                WHERE owner = ? AND idempotencyKey = ? AND remoteItemID IS NULL
                """, arguments: [owner.value, idempotencyKey])
            return db.changesCount == 1
        }
    }
}

import Foundation
import GRDB

/// A signed account, a device library, and an unknown pre-upgrade owner
/// are three distinct states. In particular SQL NULL is not a wildcard.
public enum LibraryScope: Equatable, Sendable {
    case device
    case account(String)

    public var owner: String? {
        if case .account(let key) = self { return key }
        return nil
    }

    public var recipient: String { owner ?? "guest-v1" }

    public func permits(_ key: String?, revision: Int?) -> Bool {
        switch self {
        case .device: return key == nil && revision == nil
        case .account(let expected):
            return !expected.isEmpty && expected != "guest-v1" && key == expected
        }
    }

    static func recipient(_ db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1")
    }

    /// The table alias is deliberately fixed in every query (including the
    /// metadata-only FTS fallback and share extension's suggestions).
    private static let proven = """
        CASE WHEN l.readOwnerKey IS NULL THEN
          l.readRevision IS NULL AND EXISTS (
            SELECT 1 FROM library_device_receipts d
            WHERE d.itemID=l.id AND d.articleID=l.articleID)
        ELSE l.readOwnerKey!='' AND l.readOwnerKey!='guest-v1' END
        """

    static let eligible = "l.readOwnerKey IS ? AND (\(proven))"
    /// Store-level convenience methods also operate in standalone test or
    /// maintenance databases, where no application session has ever existed.
    /// Once bound, a missing/closing slot is never an anonymous guest session.
    static let active = """
        (\(proven)) AND (
            NOT EXISTS (SELECT 1 FROM library_session_guard)
            OR EXISTS (SELECT 1 FROM share_recipient r WHERE r.slot=1
                AND l.readOwnerKey IS NULLIF(r.ownerKey,'guest-v1'))
        )
        """

    static func authorized(_ db: Database, owner: String?) throws -> Bool {
        if let owner, owner.isEmpty || owner == "guest-v1" { return false }
        guard let current = try recipient(db) else {
            // A standalone LibraryStore has no App Group recipient. It still
            // must prove ownership for each row; no API authority follows.
            return try Int.fetchOne(db, sql: "SELECT singleton FROM library_session_guard") == nil
        }
        return current == (owner ?? "guest-v1")
    }

    static func deviceReceipt(_ db: Database, itemID: String, articleID: String) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM library_device_receipts WHERE itemID=? AND articleID=?)
            """, arguments: [itemID, articleID]) == true
    }

    /// Called inside the inserting transaction, never during migration, a
    /// cloud restore, or a URL/title match. Updating an unproven old row
    /// cannot mint a receipt.
    static func recordInsertion(
        _ db: Database, row: LocalLibraryRecord, previous: LocalLibraryRecord? = nil
    ) throws {
        guard try authorized(db, owner: row.readOwnerKey) else { throw LibrarySyncError.staleCommit }
        if let previous {
            guard previous.readOwnerKey == row.readOwnerKey, previous.articleID == row.articleID else {
                throw LibrarySyncError.staleCommit
            }
            if row.readOwnerKey == nil,
               (row.readRevision != nil || previous.readRevision != nil) {
                throw LibrarySyncError.staleCommit
            }
            if row.readOwnerKey == nil, try !deviceReceipt(db, itemID: row.id, articleID: row.articleID) {
                throw LibrarySyncError.staleCommit
            }
            return
        }
        guard row.readOwnerKey == nil, row.readRevision == nil, !row.id.isEmpty,
              !row.articleID.isEmpty, !row.id.hasPrefix("preview-") else { return }
        try db.execute(sql: "INSERT INTO library_device_receipts(itemID,articleID) VALUES(?,?)",
                       arguments: [row.id, row.articleID])
    }
}

public struct ScopedLibrary: Sendable {
    public let rows: [LocalLibraryRecord]
    public let hasUnverifiedDeviceSaves: Bool
}

extension ReaderPodDatabase {
    public func scopedLibrary(_ scope: LibraryScope) throws -> ScopedLibrary {
        try dbWriter.read { db in
            guard try LibraryScope.authorized(db, owner: scope.owner) else { throw LibrarySyncError.staleCommit }
            let rows = try LocalLibraryRecord.fetchAll(db, sql: """
                SELECT l.* FROM local_library_items l WHERE \(LibraryScope.eligible)
                ORDER BY isPinned DESC, queueOrder ASC, savedAt DESC, id
                """, arguments: [scope.owner])
            let unresolved: Bool
            if scope == .device {
                unresolved = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM local_library_items l
                      WHERE l.readOwnerKey IS NULL AND NOT (\(LibraryScope.eligible)))
                    """, arguments: [scope.owner]) ?? false
            } else {
                unresolved = false
            }
            return ScopedLibrary(rows: rows, hasUnverifiedDeviceSaves: unresolved)
        }
    }

    public func scopedAnnotations(_ scope: LibraryScope) throws -> Data? {
        try dbWriter.read { db in
            guard try LibraryScope.authorized(db, owner: scope.owner) else { throw LibrarySyncError.staleCommit }
            return try Data.fetchOne(db, sql: "SELECT payload FROM library_scoped_annotations WHERE ownerKey=?",
                                     arguments: [scope.recipient])
        }
    }

    public func storeAnnotations(_ payload: Data, scope: LibraryScope) throws {
        try dbWriter.write { db in
            guard try LibraryScope.authorized(db, owner: scope.owner) else { throw LibrarySyncError.staleCommit }
            try db.execute(sql: """
                INSERT INTO library_scoped_annotations(ownerKey,payload) VALUES(?,?)
                ON CONFLICT(ownerKey) DO UPDATE SET payload=excluded.payload
                """, arguments: [scope.recipient, payload])
        }
    }

    public func legacyAnnotationOwners(_ scope: LibraryScope) throws -> [String: String] {
        guard case .account(let owner) = scope else { return [:] }
        return try dbWriter.read { db in
            guard try LibraryScope.authorized(db, owner: owner) else { throw LibrarySyncError.staleCommit }
            let rows = try Row.fetchAll(db, sql: """
                SELECT itemID, articleID FROM library_legacy_annotation_owners WHERE ownerKey=?
                """, arguments: [owner])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["itemID"] as String, $0["articleID"] as String) })
        }
    }

    /// The app calls this ONLY on verified terminal deletion, with the
    /// exact digest captured from the original signed identity. A device
    /// transition, including a guest receipt check, is never erasure.
    public func eraseVerifiedLibrary(owner: String, eraseOwnedOriginals: () throws -> Void = {}) throws {
        guard owner.utf8.count == 64, owner.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw LibrarySyncError.staleCommit }
        try dbWriter.write { db in
            guard try LibraryScope.recipient(db) == owner else {
                throw LibrarySyncError.staleCommit
            }
            try eraseOwnedOriginals()
            let records = try LocalLibraryRecord.fetchAll(db, sql: """
                SELECT * FROM local_library_items WHERE readOwnerKey=?
                """, arguments: [owner])
            for row in records {
                // Do not erase a shared legacy articleID. Signed material
                // lives at an owner/identity/edition-scoped digest instead.
                try LibraryStore.invalidateBody(db, key: row.bodyStorageKey)
                try db.execute(sql: "DELETE FROM local_translations WHERE articleID=?", arguments: [row.bodyStorageKey])
                try db.execute(sql: "DELETE FROM local_highlights WHERE libraryItemID=? AND articleID=?",
                               arguments: [row.id, row.articleID])
            }
            for table in ["pending_share_handoffs", "pending_import_queue", "reading_delivery",
                          "library_anchor_delivery", "library_delivery", "library_replica", "share_recipient",
                          "library_feed_origins", "library_feed_catalog",
                          "library_scoped_annotations", "library_legacy_annotation_owners"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE ownerKey=?", arguments: [owner])
            }
            try db.execute(sql: "DELETE FROM local_sync_cursor WHERE id=?", arguments: ["library.v1." + owner])
            try db.execute(sql: "DELETE FROM local_library_items WHERE readOwnerKey=?", arguments: [owner])
        }
    }
}

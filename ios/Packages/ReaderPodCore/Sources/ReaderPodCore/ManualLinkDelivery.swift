import Foundation
import GRDB

/// Authenticated import response only. These bindings detect a reply for
/// the wrong operation; a public hash is never a substitute for an active
/// server-verified session or a valid same-account local receipt.
public struct ImportReceiptDTO: Codable, Sendable, Equatable {
    let version: Int
    let submittedURLDigest: String
    let canonicalURLDigest: String
    let idempotencyKeyDigest: String
    let libraryItemID: String
    let articleID: String
    let contentVersion: Int
    let operation: String
    let issuedAt: Date
    let expiresAt: Date

    enum CodingKeys: String, CodingKey {
        case version, operation
        case submittedURLDigest = "submitted_url_sha256"
        case canonicalURLDigest = "canonical_url_sha256"
        case idempotencyKeyDigest = "idempotency_key_sha256"
        case libraryItemID = "library_item_id"
        case articleID = "article_id"
        case contentVersion = "content_version"
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
    }

    func matches(_ pending: PendingImportRecord, _ item: LibraryItemDTO, now: Date) -> Bool {
        version == 1 && operation == pending.savedVia
            && libraryItemID == item.id && articleID == item.articleID
            && item.article.id == articleID && contentVersion > 0
            && contentVersion == item.article.contentVersion
            && issuedAt <= now.addingTimeInterval(60) && expiresAt > now && expiresAt > issuedAt
            && expiresAt.timeIntervalSince(issuedAt) <= 900
            && submittedURLDigest == LocatorBuilder.sha256Hex(pending.submittedURL)
            && canonicalURLDigest == LocatorBuilder.sha256Hex(item.article.canonicalURL)
            && idempotencyKeyDigest == LocatorBuilder.sha256Hex(pending.idempotencyKey)
    }
}

extension LibraryStore {
    /// The provisional row and immutable operation either both exist or
    /// neither does. Mutable flags, tags and notes stay on the device until
    /// the server assigns an authoritative article and library item.
    public func queueManualLink(_ item: LocalLibraryRecord, xSaveMode: XSaveMode? = nil) throws {
        try database.dbWriter.write { db in
            guard let owner = item.readOwnerKey, !owner.isEmpty, owner != "guest-v1",
                  try LibraryScope.recipient(db) == owner, item.readRevision == nil,
                  item.savedVia == SavedVia.manual.rawValue, item.libraryState == .queue,
                  !item.isFavorite, !item.isPinned, item.queueOrder.isFinite,
                  item.importStatus == ImportStatus.queued.rawValue,
                  UUID(uuidString: item.id) != nil, UUID(uuidString: item.articleID) != nil,
                  let url = ShareHandoff.webURL(item.canonicalURL),
                  ShareHandoff.libraryURL(url) == item.canonicalURL,
                  try Int.fetchOne(db, sql: """
                  SELECT COUNT(*) FROM local_library_items
                  WHERE readOwnerKey=? AND canonicalURL=? AND savedVia='manual' AND readRevision IS NULL
                  """, arguments: [owner, item.canonicalURL]) == 0
            else { throw LibrarySyncError.staleCommit }
            var local = item
            local.cachedContentText = ""
            local.bodyCompleteness = "empty"
            try local.insert(db)
            try LibraryScope.recordInsertion(db, row: local)
            var pending = PendingImportRecord(
                idempotencyKey: "ios-save-" + local.id, submittedURL: local.canonicalURL,
                savedVia: SavedVia.manual.rawValue, xSaveMode: xSaveMode?.rawValue, createdAt: local.savedAt
            )
            pending.ownerKey = owner
            pending.shareCapture = false
            pending.shareItemID = local.id
            pending.shareArticleID = local.articleID
            pending.shareOrder = local.queueOrder
            try pending.insert(db)
            // GRDB persists Date at database precision; compare read-back values.
            guard let stored = try PendingImportRecord.fetchOne(db, key: pending.idempotencyKey),
                  try stored.authorizedShareTarget(db, owner: owner) != nil
            else { throw LibrarySyncError.staleCommit }
        }
    }

    /// Explicitly saving the same item retries only transient failures.
    /// Never adopt a pre-receipt link by URL or bypass a conflict.
    public func retryManualLink(itemID: String, owner: String) throws -> Bool {
        try database.dbWriter.write { db in
            guard let row = try PendingImportRecord.fetchOne(db, key: "ios-save-" + itemID),
                  row.isManualLink, row.shareItemID == itemID,
                  try row.authorizedShareTarget(db, owner: owner) != nil else { return false }
            switch row.lastError {
            case nil: return true
            case "import_transport_failed", "import_request_failed":
                try db.execute(
                    sql: "UPDATE pending_import_queue SET retryCount=0, lastError=NULL WHERE idempotencyKey=?",
                    arguments: [row.idempotencyKey]
                )
                return true
            default: return false
            }
        }
    }
}

extension PendingImportRecord {
    var isManualLink: Bool { savedVia == SavedVia.manual.rawValue && isShareDelivery }

    /// A mutable local draft is merged once, at the canonical ID, without
    /// overwriting a peer note or reviving an independently archived item.
    func mergeManualDraft(
        _ source: LocalLibraryRecord, into target: inout LocalLibraryRecord, materialized: Bool
    ) -> Bool {
        guard UUID(uuidString: target.id) != nil, UUID(uuidString: target.articleID) != nil,
              source.otherNote == nil else { return false }
        target.tags = target.tags + source.tags
        if source.isFavorite { target.isFavorite = true }
        if source.isPinned { target.isPinned = true }
        if source.libraryState == .archive {
            target.libraryState = .archive
            target.archivedAt = target.archivedAt ?? source.archivedAt ?? createdAt
        } else if source.libraryState == .inbox, target.libraryState == .queue {
            target.libraryState = .inbox
        }
        if !materialized, source.queueOrder != shareOrder, target.libraryState == .queue {
            target.queueOrder = source.queueOrder
        }
        if !source.note.isEmpty, source.note != target.note {
            guard target.otherNote == nil, !target.noteLineage.pending else { return false }
            target.noteLineage = target.note.isEmpty
                ? target.lineageAfterEditing(source.note)
                : NoteLineage(pending: true, other: target.note)
            target.note = source.note
        }
        return true
    }
}

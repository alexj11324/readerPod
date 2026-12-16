import Foundation
import GRDB

extension PendingImportRecord {
    private static func isLinkSource(_ via: SavedVia?, _ type: SourceType?) -> Bool {
        guard let via, let type else { return false }
        return [.shareExtension, .manual, .rss, .browserExtension].contains(via)
            && ![.newsletter, .pdf, .epub].contains(type)
    }

    var isShareDelivery: Bool {
        shareItemID != nil || shareArticleID != nil || shareOrder != nil
    }

    /// Both before dispatch and in the receipt transaction. A URL match
    /// alone is neither identity nor authority to move a reader's changes.
    func authorizedShareTarget(_ db: Database, owner: String?) throws -> LocalLibraryRecord? {
        guard let owner, !owner.isEmpty, owner == ownerKey, owner != "guest-v1",
              let shareItemID, let shareArticleID, let shareOrder,
              shareCapture == false, shareOrder.isFinite,
              savedVia == SavedVia.shareExtension.rawValue || isManualLink,
              idempotencyKey == (isManualLink ? "ios-save-" : "ios-share-") + shareItemID,
              let validated = ShareHandoff.webURL(submittedURL), ShareHandoff.libraryURL(validated) == submittedURL,
              try LibraryScope.recipient(db) == owner,
              try PendingImportRecord.fetchOne(db, key: idempotencyKey) == self,
              let current = try LocalLibraryRecord.fetchOne(db, key: shareItemID),
              current.readOwnerKey == owner, current.readRevision == nil, current.articleID == shareArticleID,
              current.canonicalURL == submittedURL, current.savedVia == savedVia,
              current.importStatus == ImportStatus.queued.rawValue, current.queueOrder.isFinite,
              Self.isLinkSource(SavedVia(rawValue: savedVia), SourceType(rawValue: current.sourceType)),
              current.accessState != AccessState.authorizedFull.rawValue,
              current.progressRatio == 0, current.progressLocatorID == nil, current.readCompleted == nil,
              try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM local_highlights WHERE libraryItemID = ?",
                               arguments: [shareItemID]) == 0 else { return nil }
        if isManualLink {
            guard UUID(uuidString: shareItemID) != nil, UUID(uuidString: shareArticleID) != nil,
                  note.isEmpty, tags.isEmpty, !isFavorite, !isArchived,
                  xSaveMode == nil || xSaveMode.flatMap(XSaveMode.init(rawValue:)) != nil,
                  LibraryState(rawValue: current.state) != nil else { return nil }
        } else {
            guard current.queueOrder == shareOrder, current.note == note, Set(current.tags) == Set(tags),
                  current.isFavorite == isFavorite, !current.isPinned,
                  current.libraryState == (isArchived ? .archive : .queue) else { return nil }
        }
        return current
    }

    func confirmShare(
        _ db: Database, owner: String?, receipt: LibraryItemDTO,
        proof: ImportReceiptDTO? = nil
    ) throws -> Bool {
        guard let source = try authorizedShareTarget(db, owner: owner), let owner,
              source.id != receipt.id, source.articleID != receipt.articleID,
              receipt.article.id == receipt.articleID,
              let canonical = ShareHandoff.webURL(receipt.article.canonicalURL),
              Self.isLinkSource(receipt.savedVia, receipt.article.sourceType),
              receipt.article.accessState != .authorizedFull else { return false }
        if let proof {
            guard proof.matches(self, receipt, now: Date()) else { return false }
        } else {
            guard ShareHandoff.libraryURL(canonical) == submittedURL else { return false }
        }
        let existing = try LocalLibraryRecord.fetchOne(db, key: receipt.id)
        var before = existing ?? LocalLibraryRecord(from: receipt)
        if existing == nil { before.readOwnerKey = owner }
        guard before.articleID == receipt.articleID, before.readOwnerKey == owner, before.readRevision != nil,
              let storedURL = ShareHandoff.webURL(before.canonicalURL),
              ShareHandoff.libraryURL(storedURL) == ShareHandoff.libraryURL(canonical),
              Self.isLinkSource(SavedVia(rawValue: before.savedVia), SourceType(rawValue: before.sourceType)),
              before.accessState != AccessState.authorizedFull.rawValue,
              note.isEmpty || note == before.note, Set(tags).isSubset(of: Set(before.tags))
        else { return false }
        // Never replace an independently materialized (possibly newer) edit
        // with an older import response. Only replay flags explicitly set by
        // this extension, and log them with the canonical library outbox.
        var target = before
        if isManualLink {
            guard mergeManualDraft(source, into: &target, materialized: existing != nil) else { return false }
        }
        if isFavorite { target.isFavorite = true }
        if isArchived {
            target.state = LibraryState.archive.rawValue
            target.archivedAt = target.archivedAt ?? createdAt
        }
        try target.save(db)
        try LibraryEdit.record(db, before: before, after: target)
        try LibraryStore.invalidateBody(db, key: source.bodyStorageKey)
        guard try LocalLibraryRecord.deleteOne(db, key: source.id),
              try PendingImportRecord.deleteOne(db, key: idempotencyKey) else { throw LibrarySyncError.staleCommit }
        return true
    }
}

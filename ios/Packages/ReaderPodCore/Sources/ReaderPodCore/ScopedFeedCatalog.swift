import Foundation
import GRDB

/// Only an insert in the same transaction as a new local RSS row can
/// confer feed provenance. Legacy, cloud, and same-domain rows have none.
public struct FeedEntryOrigin: Sendable {
    public let scope: LibraryScope
    public let generation: String
    public let subscriptionID: String

    public init(scope: LibraryScope, generation: String, subscriptionID: String) {
        self.scope = scope
        self.generation = generation
        self.subscriptionID = subscriptionID
    }

    func pin(_ db: Database, record: LocalLibraryRecord) throws {
        let catalog = try ScopedFeedSnapshot.current(db, scope: scope)
        guard generation == catalog.generation,
              try catalog.members().contains(subscriptionID),
              record.readOwnerKey == scope.owner, record.readRevision == nil,
              record.state == "inbox", record.savedVia == SavedVia.rss.rawValue,
              !record.articleID.isEmpty, !record.id.isEmpty else { throw LibrarySyncError.staleCommit }
        try db.execute(sql: """
            INSERT INTO library_feed_origins(itemID, articleID, ownerKey, subscriptionID)
            VALUES(?, ?, ?, ?)
            """, arguments: [record.id, record.articleID, scope.recipient, subscriptionID])
    }
}

public struct ScopedFeedSnapshot: Sendable {
    public let generation: String?
    public let payload: Data?

    fileprivate static func current(_ db: Database, scope: LibraryScope) throws -> ScopedFeedSnapshot {
        guard try LibraryScope.authorized(db, owner: scope.owner) else { throw LibrarySyncError.staleCommit }
        let value = try Row.fetchOne(db, sql: """
            SELECT generation, payload FROM library_feed_catalog WHERE ownerKey=?
            """, arguments: [scope.recipient])
        guard let value else { return ScopedFeedSnapshot(generation: nil, payload: nil) }
        return ScopedFeedSnapshot(generation: value["generation"], payload: value["payload"])
    }

    private struct Catalog: Decodable {
        struct Member: Decodable { let id: String }
        let subscriptions: [Member]
    }

    fileprivate func members() throws -> Set<String> {
        guard let payload else { return [] }
        let values = try JSONDecoder().decode(Catalog.self, from: payload).subscriptions
        let ids = Set(values.map(\.id))
        guard !ids.contains(""), ids.count == values.count else { throw LibrarySyncError.staleCommit }
        return ids
    }
}

public struct FeedCommit: Sendable {
    public let generation: String
    public let removed: Set<String>
}

extension ReaderPodDatabase {
    public func feedSnapshot(_ scope: LibraryScope) throws -> ScopedFeedSnapshot {
        try dbWriter.read { db in try ScopedFeedSnapshot.current(db, scope: scope) }
    }

    public func unreadFeedCount(_ origin: FeedEntryOrigin) throws -> Int {
        try dbWriter.read { db in
            let current = try ScopedFeedSnapshot.current(db, scope: origin.scope)
            guard current.generation == origin.generation, try current.members().contains(origin.subscriptionID)
            else { throw LibrarySyncError.staleCommit }
            return try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM library_feed_origins f
                JOIN local_library_items l ON f.itemID=l.id AND f.articleID=l.articleID
                WHERE f.ownerKey=? AND f.subscriptionID=? AND \(LibraryScope.eligible)
                AND l.state='inbox' AND l.savedVia='rss' AND l.readRevision IS NULL
                AND l.progressRatio=0 AND COALESCE(l.readCompleted,0)=0
                """, arguments: [origin.scope.recipient, origin.subscriptionID, origin.scope.owner]) ?? 0
        }
    }

    /// Update the owner catalog and retire only proven, still untouched local
    /// rows in one transaction. A stale generation may not change either.
    public func commitFeedSnapshot(
        _ payload: Data, scope: LibraryScope, expected: String?,
        clearSubscription: String? = nil, candidates: [LocalLibraryRecord] = []
    ) throws -> FeedCommit {
        try dbWriter.write { db in
            let current = try ScopedFeedSnapshot.current(db, scope: scope)
            guard expected == current.generation else { throw LibrarySyncError.staleCommit }
            let generation = UUID().uuidString
            let next = try ScopedFeedSnapshot(generation: generation, payload: payload).members()
            var removed = Set<String>()
            if let id = clearSubscription {
                guard !next.contains(id), try current.members().contains(id) else {
                    throw LibrarySyncError.staleCommit
                }
                removed = try Self.retireFeedEntries(db, scope: scope, id: id, candidates: candidates)
            }
            try db.execute(sql: """
                INSERT INTO library_feed_catalog(ownerKey, generation, payload) VALUES(?, ?, ?)
                ON CONFLICT(ownerKey) DO UPDATE SET generation=excluded.generation, payload=excluded.payload
                """, arguments: [scope.recipient, generation, payload])
            return FeedCommit(generation: generation, removed: removed)
        }
    }

    private struct AnnotationLink: Decodable { let itemID: String }

    private static func retireFeedEntries(
        _ db: Database, scope: LibraryScope, id: String, candidates: [LocalLibraryRecord]
    ) throws -> Set<String> {
        let annotations = try Data.fetchOne(db, sql: """
            SELECT payload FROM library_scoped_annotations WHERE ownerKey=?
            """, arguments: [scope.recipient])
        let protected: Set<String>
        if let annotations {
            guard let links = try? JSONDecoder().decode([AnnotationLink].self, from: annotations) else { return [] }
            protected = Set(links.map(\.itemID))
        } else { protected = [] }
        // Local RSS items have no remote anchor identity. Preserve every row
        // if an outstanding owner anchor cannot be tied to a particular item.
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM library_anchor_delivery WHERE ownerKey=?)
            """, arguments: [scope.recipient]) == false else { return [] }
        var removed = Set<String>()
        for item in candidates where !protected.contains(item.id) {
            guard item.readOwnerKey == scope.owner, item.readRevision == nil,
                  item.state == "inbox", item.savedVia == SavedVia.rss.rawValue,
                  let row = try LocalLibraryRecord.fetchOne(db, key: item.id),
                  LibraryStore.ChangeField.delete.accepts(row, expected: item),
                  row.canonicalURL == item.canonicalURL, row.savedVia == item.savedVia,
                  row.archivedAt == nil, row.progressLocatorID == nil, row.progressRatio == 0,
                  row.readCompleted == nil, row.note.isEmpty, row.notePending != true,
                  row.noteBaseDigest == nil, row.otherNote == nil, !row.isFavorite, !row.isPinned,
                  row.tagsText.isEmpty, LocalLibraryRecord.decodeTagsJSON(row.tagsJSON) == [],
                  try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM library_feed_origins f JOIN local_library_items l
                        ON f.itemID=l.id AND f.articleID=l.articleID
                        WHERE f.ownerKey=? AND f.subscriptionID=? AND l.id=? AND \(LibraryScope.eligible)
                        AND NOT EXISTS (SELECT 1 FROM local_highlights WHERE libraryItemID=l.id)
                        AND NOT EXISTS (SELECT 1 FROM library_delivery WHERE itemID=l.id)
                        AND NOT EXISTS (SELECT 1 FROM pending_import_queue WHERE shareItemID=l.id)
                        AND NOT EXISTS (SELECT 1 FROM reading_delivery WHERE statusItem=l.id)
                        AND NOT EXISTS (SELECT 1 FROM local_library_items x WHERE x.articleID=l.articleID AND x.id!=l.id)
                    )
                    """, arguments: [scope.recipient, id, item.id, scope.owner]) == true else { continue }
            try LibraryStore.invalidateBody(db, key: row.bodyStorageKey)
            try db.execute(sql: "DELETE FROM local_translations WHERE articleID=?", arguments: [row.bodyStorageKey])
            guard try LocalLibraryRecord.deleteOne(db, key: row.id) else { throw LibrarySyncError.staleCommit }
            removed.insert(row.id)
        }
        return removed
    }
}

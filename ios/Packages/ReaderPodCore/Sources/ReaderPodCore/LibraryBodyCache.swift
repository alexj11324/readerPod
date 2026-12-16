import Foundation
import GRDB

extension LocalLibraryRecord {
    /// A document is not a grant. Distinct saves can point at the same article
    /// while belonging to different readers, editions, or access tiers.
    public var acceptsLibraryBody: Bool {
        guard !articleID.isEmpty, contentVersion > 0,
              let access = AccessState(rawValue: accessState),
              access != .metadataOnly, access != .unsupportedFormat else { return false }
        if readOwnerKey != nil && readRevision != nil {
            return importStatus == ImportStatus.ready.rawValue &&
                (access == .publicFull || access == .authorizedFull) &&
                bodyCompleteness != BodyCompleteness.empty.rawValue
        }
        return true // local previews, captures and downloads retain their own semantics
    }

    var bodyStorageKey: String {
        guard let owner = readOwnerKey else { return articleID }
        let fields = [owner, id, articleID, String(contentVersion), accessState,
                      readRevision == nil ? "local" : "server"]
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return "saved.v1:" + LocatorBuilder.sha256Hex(key)
    }
}

public struct LibraryCachedBody: Sendable {
    public var blocks: [ContentBlock] = []
    public var transcript: [TranscriptSegment] = []
    public var document: LocalArticleDocumentRecord?
}

extension LibraryStore {
    /// Replace a complete representation together with its scoped document
    /// receipt and search text. Never create a missing server save, mutate
    /// another edition, or write back stale read state when a body arrives.
    public func cacheLibraryBody(
        for record: LocalLibraryRecord, blocks: [ContentBlock],
        transcript: [TranscriptSegment], document: LocalArticleDocumentRecord? = nil,
        consumingShare: PendingShare? = nil, feedOrigin: FeedEntryOrigin? = nil
    ) throws {
        try database.dbWriter.write { db in
            try DiscoverSaveIntent.checkProvisionalWrite(db, record: record)
            let before = try LocalLibraryRecord.fetchOne(db, key: record.id)
            if let feedOrigin {
                guard before == nil, consumingShare == nil else { throw LibrarySyncError.staleCommit }
                if blocks.isEmpty && transcript.isEmpty {
                    guard document == nil, record.cachedContentText.isEmpty,
                          !record.articleID.hasPrefix("saved.v1:"),
                          try Bool.fetchOne(db, sql: """
                            SELECT EXISTS(SELECT 1 FROM local_library_items WHERE articleID=?)
                            """, arguments: [record.articleID]) == false else {
                        throw LibrarySyncError.staleCommit
                    }
                    try record.insert(db)
                    try LibraryScope.recordInsertion(db, row: record)
                    try feedOrigin.pin(db, record: record)
                    return
                }
            }
            if let consumingShare {
                guard before == nil else { throw LibrarySyncError.staleCommit }
                try consumingShare.consume(db, target: record, inserting: true)
            }
            guard record.acceptsLibraryBody, consumingShare != nil || !blocks.isEmpty || !transcript.isEmpty,
                  before == nil || (before?.readOwnerKey == record.readOwnerKey && before?.articleID == record.articleID)
            else { throw LibrarySyncError.staleCommit }
            if let owner = record.readOwnerKey {
                let active = try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1")
                guard !owner.isEmpty, active == owner || (active == nil && record.readRevision == nil)
                else { throw LibrarySyncError.staleCommit }
            }
            if record.readOwnerKey == nil {
                let occupied = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM local_library_items WHERE articleID=? AND id!=?)
                    """, arguments: [record.articleID, record.id]) ?? true
                guard !occupied, !record.articleID.hasPrefix("saved.v1:"), record.readRevision == nil
                else { throw LibrarySyncError.staleCommit }
            }
            var target = record
            if record.readOwnerKey != nil && record.readRevision != nil {
                guard let before, before.readRevision != nil, before.bodyStorageKey == record.bodyStorageKey,
                      before.importStatus == record.importStatus else { throw LibrarySyncError.staleCommit }
                target = before
                target.bodyCompleteness = record.bodyCompleteness
            } else if let before, before.readRevision != nil || before.contentVersion > record.contentVersion {
                throw LibrarySyncError.staleCommit
            }
            let key = target.bodyStorageKey
            if let document, document.articleID != record.articleID || document.contentVersion != target.contentVersion {
                throw LibrarySyncError.staleCommit
            }
            if let previousKey = before?.bodyStorageKey, previousKey != key, before?.readOwnerKey != nil {
                try Self.invalidateBody(db, key: previousKey)
            }
            try Self.invalidateBody(db, key: key)
            for block in blocks {
                try LocalContentBlockRecord(articleID: key, block: block).insert(db)
            }
            for (i, segment) in transcript.enumerated() {
                try LocalTranscriptSegmentRecord(articleID: key, position: i, segment: segment).insert(db)
            }
            var receipt = document ?? LocalArticleDocumentRecord(articleID: key, contentVersion: target.contentVersion)
            receipt.articleID = key
            try receipt.insert(db)
            target.transcriptSource = transcript.isEmpty ? nil : record.transcriptSource
            target.cachedContentText = (blocks.map(\.plainText) + transcript.map(\.text))
                .filter { !$0.isEmpty }.joined(separator: "\n")
            try target.save(db)
            try LibraryScope.recordInsertion(db, row: target, previous: before)
            try feedOrigin?.pin(db, record: target)
        }
    }

    /// The normal article snapshot may move a cache key. Reuse only already-stored
    /// timestamped text for the exact same authorized owner, save and podcast.
    /// This performs no origin lookup and does not bring forward article blocks.
    static func retainPodcastTranscript(
        _ db: Database, from old: LocalLibraryRecord, into new: inout LocalLibraryRecord
    ) throws {
        guard let owner = old.readOwnerKey, owner == new.readOwnerKey,
              old.readRevision != nil, new.readRevision != nil,
              old.id == new.id, old.articleID == new.articleID,
              old.sourceType == SourceType.podcast.rawValue, new.sourceType == old.sourceType,
              old.acceptsLibraryBody, new.importStatus == ImportStatus.ready.rawValue,
              new.accessState == AccessState.publicFull.rawValue || new.accessState == AccessState.authorizedFull.rawValue,
              old.bodyStorageKey != new.bodyStorageKey,
              let receipt = try LocalArticleDocumentRecord.fetchOne(db, key: old.bodyStorageKey),
              receipt.contentVersion == old.contentVersion else { return }
        let cues = try LocalTranscriptSegmentRecord.fetchAll(db, sql: """
            SELECT * FROM local_transcript_segments WHERE articleID=? ORDER BY position,startMS
            """, arguments: [old.bodyStorageKey])
        guard !cues.isEmpty else { return }
        let key = new.bodyStorageKey
        try invalidateBody(db, key: key)
        for var cue in cues {
            cue.articleID = key
            try cue.insert(db)
        }
        try LocalArticleDocumentRecord(articleID: key, contentVersion: new.contentVersion).insert(db)
        new.transcriptSource = old.transcriptSource
        new.cachedContentText = cues.map(\.text).joined(separator: "\n")
        new.bodyCompleteness = BodyCompleteness.full.rawValue
    }

    static func invalidateBody(_ db: Database, key: String) throws {
        for table in ["local_content_blocks", "local_transcript_segments", "local_article_documents"] {
            try db.execute(sql: "DELETE FROM \(table) WHERE articleID=?", arguments: [key])
        }
    }

    /// The caller supplies an already owner-filtered view. Recheck current
    /// identity, edition and grant from the same read snapshot as the body.
    /// Require an explicit creation receipt for device-only bodies;
    /// unverified server caches are never adopted by a different save.
    static func bodyKeys(
        _ db: Database, records: [LocalLibraryRecord], owner: String?
    ) throws -> [String: String] {
        guard try LibraryScope.authorized(db, owner: owner) else { throw LibrarySyncError.staleCommit }
        let visible = records.filter {
            $0.acceptsLibraryBody && $0.readOwnerKey == owner
        }
        var keys = [String: String]()
        for start in stride(from: 0, to: visible.count, by: 300) {
            let page = Array(visible[start..<min(start + 300, visible.count)])
            let slots = Array(repeating: "?", count: page.count).joined(separator: ",")
            let scope = Dictionary(page.map { ($0.id, $0.bodyStorageKey) }, uniquingKeysWith: { first, _ in first })
            let versions = try Row.fetchAll(db, sql: """
                SELECT articleID, contentVersion FROM local_article_documents WHERE articleID IN (\(slots))
                """, arguments: StatementArguments(page.map(\.bodyStorageKey)))
            let verified = Dictionary(uniqueKeysWithValues: versions.map { ($0["articleID"] as String, $0["contentVersion"] as Int) })
            let siblings = try Row.fetchAll(db, sql: """
                SELECT l.id, l.articleID, l.readOwnerKey, l.accessState, l.contentVersion,
                       l.readRevision, l.bodyCompleteness, l.importStatus, d.itemID AS deviceReceipt,
                       a.itemID AS verifiedLegacy
                FROM local_library_items l
                LEFT JOIN library_device_receipts d ON d.itemID=l.id AND d.articleID=l.articleID
                LEFT JOIN library_legacy_annotation_owners a ON a.itemID=l.id AND a.ownerKey=l.readOwnerKey
                    AND a.articleID=l.articleID AND a.contentVersion=l.contentVersion
                    AND a.accessState=l.accessState AND a.uniqueBody=1
                WHERE l.articleID IN (\(slots))
                """, arguments: StatementArguments(page.map(\.articleID)))
            let known = Dictionary(uniqueKeysWithValues: siblings.map { ($0["id"] as String, $0) })
            let grouped = Dictionary(grouping: siblings, by: { $0["articleID"] as String })
            for row in page {
                guard let key = scope[row.id], let current = known[row.id],
                      (current["readOwnerKey"] as String?) == row.readOwnerKey,
                      (current["articleID"] as String) == row.articleID,
                      (current["accessState"] as String) == row.accessState,
                      (current["contentVersion"] as Int) == row.contentVersion,
                      (current["readRevision"] as Int?) == row.readRevision,
                      (current["importStatus"] as String) == row.importStatus,
                      (current["bodyCompleteness"] as String) == row.bodyCompleteness else { continue }
                if row.readOwnerKey != nil && verified[key] == row.contentVersion {
                    keys[row.id] = key
                } else if row.readOwnerKey != nil && row.readRevision == nil &&
                            (current["verifiedLegacy"] as String?) == row.id &&
                            grouped[row.articleID]?.count == 1 && !row.articleID.hasPrefix("saved.v1:") {
                    keys[row.id] = row.articleID
                } else if row.readOwnerKey == nil && row.readRevision == nil &&
                            (current["deviceReceipt"] as String?) == row.id &&
                            grouped[row.articleID]?.filter({ ($0["readOwnerKey"] as String?) == nil }).count == 1 &&
                            !row.articleID.hasPrefix("saved.v1:") {
                    keys[row.id] = row.articleID
                }
            }
        }
        return keys
    }

    public func cachedLibraryBodies(
        for records: [LocalLibraryRecord], owner: String?, includeMarkdown: Bool
    ) throws -> [String: LibraryCachedBody] {
        try database.dbWriter.read { db in
            let keys = try Self.bodyKeys(db, records: records, owner: owner)
            let ids = Dictionary(keys.map { (id, key) in (key, id) }, uniquingKeysWith: { first, _ in first })
            let versions = Dictionary(records.map { ($0.id, $0.contentVersion) }, uniquingKeysWith: { first, _ in first })
            var bodies = [String: LibraryCachedBody]()
            let available = Array(ids.keys)
            for start in stride(from: 0, to: available.count, by: 300) {
                let batch = Array(available[start..<min(start + 300, available.count)])
                let slots = Array(repeating: "?", count: batch.count).joined(separator: ",")
                let arguments = StatementArguments(batch)
                let blocks = try LocalContentBlockRecord.fetchAll(db, sql: """
                    SELECT * FROM local_content_blocks WHERE articleID IN (\(slots)) ORDER BY articleID, position
                    """, arguments: arguments)
                let segments = try LocalTranscriptSegmentRecord.fetchAll(db, sql: """
                    SELECT * FROM local_transcript_segments WHERE articleID IN (\(slots)) ORDER BY articleID, position, startMS
                    """, arguments: arguments)
                for block in blocks {
                    guard let id = ids[block.articleID] else { continue }
                    bodies[id, default: LibraryCachedBody()].blocks.append(block.toContentBlock())
                }
                for segment in segments {
                    guard let id = ids[segment.articleID] else { continue }
                    bodies[id, default: LibraryCachedBody()].transcript.append(segment.toTranscriptSegment())
                }
                if includeMarkdown {
                    let docs = try LocalArticleDocumentRecord.fetchAll(db, sql: """
                        SELECT * FROM local_article_documents WHERE articleID IN (\(slots)) AND markdownBody IS NOT NULL
                        """, arguments: arguments)
                    for doc in docs {
                        guard let id = ids[doc.articleID], versions[id] == doc.contentVersion else { continue }
                        bodies[id, default: LibraryCachedBody()].document = doc
                    }
                }
            }
            return bodies
        }
    }
}

extension LibraryStore {
    /// Re-saving a library entry and accepting a Share Extension edit use
    /// the same prior-state and outbox fence as the individual controls.
    public func amendLibrarySave(
        expected: LocalLibraryRecord, proposed: LocalLibraryRecord, consumingShare: PendingShare? = nil
    ) throws {
        try database.dbWriter.write { db in
            let before = try Self.selected(db, id: expected.id, expected: expected, field: .delete)
            guard before.bodyStorageKey == proposed.bodyStorageKey, before.id == proposed.id,
                  before.readOwnerKey == proposed.readOwnerKey, before.articleID == proposed.articleID,
                  before.readRevision == proposed.readRevision, proposed.queueOrder.isFinite,
                  let state = LibraryState(rawValue: proposed.state) else { throw LibrarySyncError.staleCommit }
            var row = before
            row.state = state.rawValue
            row.queueOrder = proposed.queueOrder
            row.savedAt = proposed.savedAt
            if before.state != row.state { row.archivedAt = state == .archive ? Date() : nil }
            row.isFavorite = proposed.isFavorite
            row.tags = proposed.tags
            if before.note != proposed.note {
                row.note = proposed.note
                row.noteLineage = before.lineageAfterEditing(proposed.note)
            }
            try consumingShare?.consume(db, target: row, inserting: false)
            try row.update(db)
            try LibraryEdit.record(db, before: before, after: row)
        }
    }
}

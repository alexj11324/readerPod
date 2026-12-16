import Foundation
import GRDB

/// An explicit editor action. This is not a guessed diff of the current
/// collection against a remote snapshot. Its two wire IDs never change on retry.
public struct LibraryAnchorDraft: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let owner: String
    public let record: HighlightRecord
    public let explicitRange: Bool
    public let inferredTrack: Bool
    public var isDeletion: Bool { record.deletedAt != nil }
    public internal(set) var conflict: Bool
    let noteChanged: Bool
    let noteOperationID: String
    let newNoteID: String
    var after: String?
    var version: Int
    var noteVersions: [String: Int]
    let holdUntil: Date?
    let creationStamp: String?

    var anchorID: String { record.id.lowercased() }

    func validShape() -> Bool {
        guard UUID(uuidString: anchorID) != nil, record.contentVersion > 0,
              (1...48).contains(record.startLocatorID.unicodeScalars.count),
              record.startLocatorID == record.endLocatorID,
              (1...8000).contains(record.quotedText.unicodeScalars.count),
              (record.prefixContext?.unicodeScalars.count ?? 0) <= 512,
              (record.suffixContext?.unicodeScalars.count ?? 0) <= 512,
              (1...16).contains(record.viewLanguage.unicodeScalars.count),
              !record.viewLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              record.noteBody.unicodeScalars.count <= 16000,
              HighlightTrack(rawValue: record.track) != nil,
              HighlightPresentationStyle(rawValue: record.presentationStyle) != nil,
              HighlightColor(rawValue: record.color) != nil,
              record.kind == AnnotationKind.highlight.rawValue else { return false }
        if explicitRange {
            return record.startOffset >= 0 && record.endOffset > record.startOffset && record.endOffset <= Int(Int32.max)
        }
        return record.startOffset == 0 && record.endOffset == 0
    }

    func matches(_ remote: SyncedHighlight) -> Bool {
        guard remote.anchor_version == 2, remote.id == anchorID, remote.library_item_id == record.libraryItemID,
              remote.article_id == record.articleID, remote.content_version == record.contentVersion,
              remote.locator_id == record.startLocatorID, remote.quoted_text == record.quotedText,
              remote.start_utf16 == (explicitRange ? record.startOffset : nil),
              remote.length_utf16 == (explicitRange ? record.endOffset - record.startOffset : nil),
              remote.prefix_context == record.prefixContext, remote.suffix_context == record.suffixContext,
              remote.track == (inferredTrack ? nil : record.track), remote.is_legacy_track_inferred == inferredTrack,
              remote.presentation_style == record.presentationStyle, remote.color == record.color,
              remote.view_language == record.viewLanguage, remote.client_created_at == creationStamp,
              let edited = remote.clientUpdatedAt else { return false }
        // The device serializes dates to milliseconds. Do not treat a transport
        // precision difference as an edit, nor accept unrelated timestamps.
        return abs(edited.timeIntervalSince(record.updatedAt)) < 0.0011
    }

    func highlightMutation() -> LibraryEdit.Mutation {
        var fields: [String: JSONValue] = [
            "anchor_version": .int(2), "library_item_id": .string(record.libraryItemID),
            "article_id": .string(record.articleID), "locator_id": .string(record.startLocatorID),
            "content_version": .int(record.contentVersion),
            "base_note_versions": .object(noteVersions.mapValues(JSONValue.int))
        ]
        if !isDeletion {
            fields["kind"] = .string("highlight")
            fields["quoted_text"] = .string(record.quotedText)
            fields["start_utf16"] = explicitRange ? .int(record.startOffset) : .null
            fields["length_utf16"] = explicitRange ? .int(record.endOffset - record.startOffset) : .null
            fields["prefix_context"] = record.prefixContext.map(JSONValue.string) ?? .null
            fields["suffix_context"] = record.suffixContext.map(JSONValue.string) ?? .null
            fields["track"] = inferredTrack ? .null : .string(record.track)
            fields["is_legacy_track_inferred"] = .bool(inferredTrack)
            fields["presentation_style"] = .string(record.presentationStyle)
            fields["color"] = .string(record.color)
            fields["view_language"] = .string(record.viewLanguage)
            fields["client_created_at"] = creationStamp.map(JSONValue.string) ?? .null
            fields["client_updated_at"] = .string(libraryWireTimestamp(record.updatedAt))
        }
        return LibraryEdit.Mutation(
            mutation_id: id, entity_type: .highlight, entity_id: anchorID,
            operation: isDeletion ? .delete : .upsert, client_ts: record.deletedAt ?? record.updatedAt,
            payload: fields, base_version: version
        )
    }

    func noteMutation(confirmedHighlightVersion: Int) -> LibraryEdit.Mutation? {
        guard !isDeletion, noteChanged, noteVersions.count <= 1,
              !record.noteBody.isEmpty || !noteVersions.isEmpty else { return nil }
        let noteID = noteVersions.keys.first ?? newNoteID
        var fields: [String: JSONValue] = [
            "anchor_version": .int(2), "library_item_id": .string(record.libraryItemID),
            "article_id": .string(record.articleID), "locator_id": .string(record.startLocatorID),
            "highlight_id": .string(anchorID), "content_version": .int(record.contentVersion),
            "base_highlight_version": .int(confirmedHighlightVersion)
        ]
        if !record.noteBody.isEmpty { fields["body"] = .string(record.noteBody) }
        return LibraryEdit.Mutation(
            mutation_id: noteOperationID, entity_type: .note, entity_id: noteID,
            operation: record.noteBody.isEmpty ? .delete : .upsert, client_ts: record.updatedAt,
            payload: fields, base_version: noteVersions[noteID] ?? 0
        )
    }

    static func pending(_ db: Database, owner: String) throws -> [Self] {
        try Row.fetchAll(db, sql: """
            SELECT operationID, anchorID, payload FROM library_anchor_delivery WHERE ownerKey=? ORDER BY seq
            """, arguments: [owner]).map { row in
                let draft = try JSONDecoder().decode(Self.self, from: row["payload"] as Data)
                guard draft.owner == owner, draft.id == (row["operationID"] as String),
                      draft.anchorID == (row["anchorID"] as String) else { throw LibrarySyncError.invalidReceipt }
                return draft
            }
    }

    func insert(_ db: Database) throws {
        try db.execute(sql: """
            INSERT INTO library_anchor_delivery(ownerKey,anchorID,operationID,payload) VALUES(?,?,?,?)
            """, arguments: [owner, anchorID, id, try JSONEncoder().encode(self)])
    }

    func update(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE library_anchor_delivery SET payload=? WHERE ownerKey=? AND anchorID=? AND operationID=?
            """, arguments: [try JSONEncoder().encode(self), owner, anchorID, id])
    }

    func remove(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM library_anchor_delivery WHERE ownerKey=? AND anchorID=? AND operationID=?
            """, arguments: [owner, anchorID, id])
    }

    static func latest(_ rows: [Self]) -> [Self] {
        Dictionary(grouping: rows, by: \.anchorID).values.compactMap { chain -> Self? in
            guard var newest = chain.last else { return nil }
            newest.conflict = chain.contains(where: \.conflict)
            return newest
        }.sorted { $0.record.updatedAt > $1.record.updatedAt }
    }
}

struct LibraryAnchorReceipt: Sendable {
    let version: Int
    let noteVersions: [String: Int]
    let conflict: Bool

    func verified(_ draft: LibraryAnchorDraft, in state: LibraryReplica) -> Bool {
        guard !conflict else { return false }
        let linked = state.linkedNotes(for: draft.anchorID)
        if draft.isDeletion { return state.highlights[draft.anchorID] == nil && linked.isEmpty }
        guard let h = state.highlights[draft.anchorID], h.version == version,
              draft.matches(h), linked.mapValues(\.version) == noteVersions else { return false }
        if draft.noteChanged { return (linked.values.first?.body ?? "") == draft.record.noteBody }
        return true
    }
}

extension LibraryReplica {
    func linkedNotes(for id: String) -> [String: SyncedNote] {
        notes.filter { $0.value.highlight_id == id && $0.value.deleted_at == nil }
    }
}

extension LibraryStore {
    public func pendingLibraryAnchors(owner: String) throws -> [LibraryAnchorDraft] {
        try database.dbWriter.read { db in
            LibraryAnchorDraft.latest(try LibraryAnchorDraft.pending(db, owner: owner))
        }
    }

    /// Queue only an explicit user action for the exact signed-in, saved row.
    /// An offline write is never rebound to a new account via URL or title.
    @discardableResult
    public func stageLibraryAnchor(
        _ record: HighlightRecord, owner: String, explicitRange: Bool, inferredTrack: Bool,
        noteChanged: Bool, undoUntil: Date? = nil
    ) throws -> LibraryAnchorDraft {
        let anchorID = record.id.lowercased()
        return try database.dbWriter.write { db in
            guard !owner.isEmpty, UUID(uuidString: anchorID) != nil,
                  try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner,
                  let item = try LocalLibraryRecord.fetchOne(db, key: record.libraryItemID),
                  item.readOwnerKey == owner, item.readRevision != nil,
                  item.articleID == record.articleID, UUID(uuidString: item.id) != nil,
                  UUID(uuidString: item.articleID) != nil else { throw LibrarySyncError.staleCommit }
            let predecessor = try LibraryAnchorDraft.pending(db, owner: owner).last { $0.anchorID == anchorID }
            guard predecessor == nil || (predecessor?.record.libraryItemID == item.id
                                           && predecessor?.record.articleID == item.articleID
                                           && predecessor?.isDeletion == false) else { throw LibrarySyncError.staleCommit }
            let base = try Data.fetchOne(db, sql: "SELECT payload FROM library_replica WHERE ownerKey=?",
                                         arguments: [owner]).map { try JSONDecoder().decode(LibraryReplica.self, from: $0) }
            guard base == nil || base?.ownerKey == owner else { throw LibrarySyncError.staleCommit }
            let previous = base?.highlights[anchorID]
            let linked = base?.linkedNotes(for: anchorID).mapValues(\.version) ?? [:]
            let unsupported = previous.map {
                $0.anchor_version != 2 || $0.library_item_id != item.id || $0.article_id != item.articleID
            } ?? false
            var draft = LibraryAnchorDraft(
                id: UUID().uuidString.lowercased(), owner: owner, record: record, explicitRange: explicitRange,
                inferredTrack: inferredTrack, conflict: unsupported || item.contentVersion != record.contentVersion
                    || (noteChanged && linked.count > 1) || predecessor?.conflict == true,
                noteChanged: noteChanged, noteOperationID: UUID().uuidString.lowercased(),
                newNoteID: UUID().uuidString.lowercased(), after: predecessor?.id, version: previous?.version ?? 0,
                noteVersions: linked, holdUntil: record.deletedAt == nil ? nil : undoUntil,
                creationStamp: previous != nil ? previous?.client_created_at :
                    (predecessor?.creationStamp ?? libraryWireTimestamp(record.createdAt))
            )
            if !draft.validShape() { draft.conflict = true }
            try draft.insert(db)
            return draft
        }
    }

    public func undoLibraryAnchorDeletion(id: String, owner: String, now: Date = Date()) throws {
        try database.dbWriter.write { db in
            guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner,
                  let draft = try LibraryAnchorDraft.pending(db, owner: owner).last(where: { $0.anchorID == id.lowercased() }),
                  draft.isDeletion, let until = draft.holdUntil, until > now else {
                throw LibrarySyncError.staleCommit
            }
            try draft.remove(db)
        }
    }

    /// A conflict is a private local branch, not a new server version. The
    /// editor can discard only the exact draft generation it actually displayed.
    public func resolveLibraryAnchorConflict(
        _ draft: LibraryAnchorDraft, owner: String, keepingCopy: Bool
    ) throws {
        try database.dbWriter.write { db in
            let chain = try LibraryAnchorDraft.pending(db, owner: owner).filter { $0.anchorID == draft.anchorID }
            guard owner == draft.owner, chain.last?.id == draft.id, chain.contains(where: \.conflict),
                  try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner else {
                throw LibrarySyncError.staleCommit
            }
            if keepingCopy {
                guard !draft.isDeletion, draft.validShape(), let current = try LocalLibraryRecord.fetchOne(
                    db, key: draft.record.libraryItemID
                ), current.readOwnerKey == owner, current.articleID == draft.record.articleID,
                   current.contentVersion == draft.record.contentVersion,
                   current.accessState == "public_full" || current.accessState == "authorized_full" else {
                    throw LibrarySyncError.staleCommit
                }
                var copy = draft.record
                copy.id = UUID().uuidString.lowercased()
                copy.createdAt = Date()
                copy.updatedAt = copy.createdAt
                let next = LibraryAnchorDraft(
                    id: UUID().uuidString.lowercased(), owner: owner, record: copy, explicitRange: draft.explicitRange,
                    inferredTrack: draft.inferredTrack, conflict: false, noteChanged: !copy.noteBody.isEmpty,
                    noteOperationID: UUID().uuidString.lowercased(), newNoteID: UUID().uuidString.lowercased(),
                    after: nil, version: 0, noteVersions: [:], holdUntil: nil,
                    creationStamp: libraryWireTimestamp(copy.createdAt)
                )
                try next.insert(db)
            }
            for entry in chain { try entry.remove(db) }
        }
    }

    public func hasPendingLibraryChanges(owner: String) throws -> Bool {
        try database.dbWriter.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM library_delivery WHERE ownerKey=?)
                    OR EXISTS(SELECT 1 FROM library_anchor_delivery WHERE ownerKey=?)
                    OR EXISTS(SELECT 1 FROM reading_delivery WHERE ownerKey=?)
                    OR EXISTS(SELECT 1 FROM pending_import_queue WHERE ownerKey=?)
                    OR EXISTS(SELECT 1 FROM local_library_items WHERE readOwnerKey=? AND
                              (notePending = 1 OR otherNote IS NOT NULL))
                """, arguments: [owner, owner, owner, owner, owner]) ?? true
        }
    }
}

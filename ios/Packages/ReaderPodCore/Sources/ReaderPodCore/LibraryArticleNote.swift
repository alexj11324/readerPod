import Foundation
import GRDB

public enum LibraryNoteResolution: Sendable {
    case thisDevice, synced, both
}

extension NoteLineage {
    /// The sync service counts Unicode scalars, not graphemes or UTF-16
    /// offsets. Oversized text stays editable on the device, never truncated.
    public static func canSynchronize(_ value: String) -> Bool {
        value.unicodeScalars.count <= 4_000 && !value.utf8.contains(0)
    }
}

extension LocalLibraryRecord {
    public func lineageAfterEditing(_ value: String) -> NoteLineage {
        if readOwnerKey != nil && readRevision != nil && !NoteLineage.canSynchronize(value) {
            // No command is emitted for this value, so a later shorter draft
            // must compare with the actual peer text, not this unsent text.
            return NoteLineage(baseDigest: nil, pending: true, other: otherNote)
        }
        return noteLineage.editing(value)
    }
}

extension LibraryStore {
    /// The displayed pair and the latest authorized cloud projection must
    /// still agree before a resolution. A subsequent peer edit is protected
    /// separately by the service's exact base_note CAS.
    public func resolveLibraryNote(
        expected: LocalLibraryRecord, choice: LibraryNoteResolution
    ) throws -> LocalLibraryRecord {
        try database.dbWriter.write { db in
            guard let owner = expected.readOwnerKey, expected.readRevision != nil,
                  let other = expected.otherNote else { throw LibrarySyncError.staleCommit }
            var row = try Self.selected(db, id: expected.id, expected: expected, field: .note)
            guard let blob = try Data.fetchOne(db, sql: "SELECT payload FROM library_replica WHERE ownerKey=?",
                                               arguments: [owner]) else { throw LibrarySyncError.staleCommit }
            let snapshot = try JSONDecoder().decode(LibraryReplica.self, from: blob).checked()
            let edits = try LibraryEdit.pending(db, owner: owner)
            guard snapshot.ownerKey == owner, let peer = snapshot.items[row.id],
                  peer.articleID == row.articleID, peer.note == other,
                  !edits.contains(where: { $0.itemID == row.id && ($0.isNote || $0.isDelete) }) else {
                throw LibrarySyncError.staleCommit
            }
            var base = row
            base.note = other
            base.noteLineage = .confirmed(other)
            switch choice {
            case .synced: row = base
            case .thisDevice, .both:
                if case .both = choice {
                    guard !row.note.isEmpty && !other.isEmpty else { throw LibrarySyncError.staleCommit }
                    row.note = row.note + "\n\n" + other
                }
                guard snapshot.capabilities.contains("library_note_cas_v1"),
                      NoteLineage.canSynchronize(row.note) else { throw LibrarySyncError.staleCommit }
                row.noteLineage = base.noteLineage.editing(row.note)
                try LibraryEdit.record(db, before: base, after: row)
            }
            try row.update(db)
            return row
        }
    }
}

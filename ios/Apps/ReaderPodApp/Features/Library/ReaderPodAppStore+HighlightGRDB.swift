import Foundation
import OSLog
import ReaderPodCore

// MARK: - ReaderAnnotation <-> GRDB NotebookHighlightRecord Conversion

public extension ReaderAnnotation {
    /// Converts a UI `ReaderAnnotation` into a GRDB `NotebookHighlightRecord` backed by the `highlights` table.
    func toNotebookHighlightRecord(isDeleted: Bool = false) -> NotebookHighlightRecord {
        let resolvedEnd: Int? = {
            guard let start = utf16Start, let length = utf16Length, start >= 0, length > 0 else {
                return nil
            }
            return start + length
        }()
        return NotebookHighlightRecord(
            id: id,
            articleID: articleID,
            locatorID: locatorID,
            quote: quotedText,
            note: noteBody,
            color: ReaderPodCore.HighlightColor(rawValue: color.rawValue) ?? .yellow,
            createdAt: createdAt,
            updatedAt: updatedAt,
            utf16Start: resolvedEnd != nil ? utf16Start : nil,
            utf16End: resolvedEnd,
            isDeleted: isDeleted,
            itemID: itemID,
            articleTitle: articleTitle,
            sourceDomain: sourceDomain,
            prefixContext: prefixContext,
            suffixContext: suffixContext,
            track: isLegacyTrackInferred ? nil : track,
            contentVersion: contentVersion,
            presentationStyle: presentationStyle,
            viewLanguage: viewLanguage
        )
    }

    /// Reconstructs a UI `ReaderAnnotation` from a GRDB `NotebookHighlightRecord`.
    init(from record: NotebookHighlightRecord) {
        self.init(
            id: record.id,
            itemID: record.itemID,
            articleID: record.articleID,
            articleTitle: record.articleTitle,
            sourceDomain: record.sourceDomain,
            locatorID: record.locatorID,
            utf16Start: record.utf16Start,
            utf16Length: record.utf16Length,
            quotedText: record.quote,
            prefixContext: record.prefixContext,
            suffixContext: record.suffixContext,
            track: record.highlightTrack,
            isLegacyTrackInferred: record.isLegacyTrackInferred,
            contentVersion: record.contentVersion,
            presentationStyle: record.highlightPresentationStyle,
            noteBody: record.note,
            color: HighlightColor(rawValue: record.highlightColor.rawValue) ?? .yellow,
            viewLanguage: record.viewLanguage,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt
        )
    }
}

// MARK: - GRDB Persistence Bridge (Rule D3)

@MainActor
private enum HighlightGRDBBridge {
    static let logger = Logger(subsystem: "app.readerpod.ios", category: "HighlightGRDB")
    static let legacyAnnotationsDefaultsKey = "readerpod.persisted.annotations.v1"
    static let migrationCompletedDefaultsKey = "readerpod.highlights.grdbMigrated.v1"

    private static var cachedDatabase: ReaderPodDatabase?

    static func resolveDatabase(_ override: ReaderPodDatabase?) -> ReaderPodDatabase? {
        if let override {
            return override
        }
        if let cachedDatabase {
            return cachedDatabase
        }
        let env = ProcessInfo.processInfo.environment
        let isEphemeralHost = env["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
            || env["XCTestConfigurationFilePath"] != nil
        let opened = isEphemeralHost
            ? (try? ReaderPodDatabase.inMemory())
            : ReaderPodAppStore.openPersistentDatabase()
        cachedDatabase = opened
        return opened
    }
}

@MainActor
public extension ReaderPodAppStore {
    /// Idempotently migrates any legacy `UserDefaults` JSON highlight blob into the GRDB `highlights` table.
    /// When `purgeLegacyDefaults` is `true`, removes the legacy unbounded `UserDefaults` blob after a successful import.
    @discardableResult
    func migrateLegacyUserDefaultsHighlightsToGRDB(
        database: ReaderPodDatabase? = nil,
        defaults: UserDefaults = .standard,
        purgeLegacyDefaults: Bool = true
    ) -> Int {
        guard let db = HighlightGRDBBridge.resolveDatabase(database) else {
            HighlightGRDBBridge.logger.error("GRDB unavailable during legacy highlight migration")
            return 0
        }
        guard let legacyData = defaults.data(forKey: HighlightGRDBBridge.legacyAnnotationsDefaultsKey),
              !legacyData.isEmpty else {
            if purgeLegacyDefaults {
                defaults.set(true, forKey: HighlightGRDBBridge.migrationCompletedDefaultsKey)
            }
            return 0
        }
        do {
            let inserted = try db.importLegacyHighlightsIfNeeded(jsonData: legacyData)
            defaults.set(true, forKey: HighlightGRDBBridge.migrationCompletedDefaultsKey)
            if purgeLegacyDefaults {
                defaults.removeObject(forKey: HighlightGRDBBridge.legacyAnnotationsDefaultsKey)
            }
            return inserted
        } catch {
            HighlightGRDBBridge.logger.error(
                "Failed to migrate legacy UserDefaults highlights to GRDB: \(error.localizedDescription, privacy: .public)"
            )
            return 0
        }
    }

    /// Reconciles highlights between legacy `UserDefaults`, in-memory session edits, and the GRDB `highlights` table.
    /// Preserves soft-deleted tombstones in GRDB while ensuring newly created session highlights persist to SQLite.
    func hydrateHighlightsFromGRDB(
        database: ReaderPodDatabase? = nil,
        defaults: UserDefaults = .standard,
        purgeLegacyDefaults: Bool = false
    ) {
        guard let db = HighlightGRDBBridge.resolveDatabase(database) else {
            HighlightGRDBBridge.logger.error("GRDB unavailable during highlight hydration")
            return
        }

        migrateLegacyUserDefaultsHighlightsToGRDB(
            database: db,
            defaults: defaults,
            purgeLegacyDefaults: purgeLegacyDefaults
        )

        do {
            let existingRecords = try db.fetchAllHighlights(includeDeleted: true)
            let existingByID = Dictionary(uniqueKeysWithValues: existingRecords.map { ($0.id, $0) })

            for ann in annotations {
                if let existing = existingByID[ann.id] {
                    if !existing.isDeleted && ann.updatedAt > existing.updatedAt {
                        try db.upsertHighlight(ann.toNotebookHighlightRecord())
                    }
                } else {
                    try db.upsertHighlight(ann.toNotebookHighlightRecord())
                }
            }

            let activeRecords = try db.fetchAllHighlights()
            let hydrated = activeRecords.map(ReaderAnnotation.init(from:))
            if hydrated != annotations {
                annotations = hydrated
            }
            if purgeLegacyDefaults {
                defaults.removeObject(forKey: HighlightGRDBBridge.legacyAnnotationsDefaultsKey)
            }
        } catch {
            HighlightGRDBBridge.logger.error(
                "Failed to hydrate highlights from GRDB: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Persists a highlight to the GRDB `highlights` table.
    func persistHighlightToGRDB(
        _ annotation: ReaderAnnotation,
        database: ReaderPodDatabase? = nil
    ) {
        guard let db = HighlightGRDBBridge.resolveDatabase(database) else {
            HighlightGRDBBridge.logger.error("GRDB unavailable when persisting highlight \(annotation.id, privacy: .public)")
            return
        }
        do {
            try db.upsertHighlight(annotation.toNotebookHighlightRecord())
        } catch {
            HighlightGRDBBridge.logger.error(
                "Failed to upsert highlight \(annotation.id, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Fetches all active GRDB-backed highlights for a given article.
    func fetchHighlightsFromGRDB(
        articleID: String,
        database: ReaderPodDatabase? = nil
    ) -> [ReaderAnnotation] {
        guard let db = HighlightGRDBBridge.resolveDatabase(database) else {
            return annotations.filter { $0.articleID == articleID }
        }
        do {
            return try db.fetchHighlights(articleID: articleID).map(ReaderAnnotation.init(from:))
        } catch {
            HighlightGRDBBridge.logger.error(
                "Failed to fetch highlights for article \(articleID, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return annotations.filter { $0.articleID == articleID }
        }
    }

    /// Fetches all active GRDB-backed highlights across the user's library.
    func fetchAllHighlightsFromGRDB(
        database: ReaderPodDatabase? = nil
    ) -> [ReaderAnnotation] {
        guard let db = HighlightGRDBBridge.resolveDatabase(database) else {
            return annotations
        }
        do {
            return try db.fetchAllHighlights().map(ReaderAnnotation.init(from:))
        } catch {
            HighlightGRDBBridge.logger.error(
                "Failed to fetch all highlights from GRDB: \(error.localizedDescription, privacy: .public)"
            )
            return annotations
        }
    }

    /// Updates a highlight note in memory and persists the updated record to GRDB.
    func updateHighlightNotePersisted(
        id: String,
        noteBody: String,
        database: ReaderPodDatabase? = nil
    ) {
        updateAnnotationNote(id: id, noteBody: noteBody)
        guard let updated = annotations.first(where: { $0.id == id }) else { return }
        persistHighlightToGRDB(updated, database: database)
    }

    /// Deletes a highlight from in-memory state and soft-deletes it in GRDB (`is_deleted = 1`).
    func deleteHighlightPersisted(
        id: String,
        database: ReaderPodDatabase? = nil
    ) {
        deleteAnnotation(id: id)
        guard let db = HighlightGRDBBridge.resolveDatabase(database) else {
            HighlightGRDBBridge.logger.error("GRDB unavailable when deleting highlight \(id, privacy: .public)")
            return
        }
        do {
            try db.deleteHighlight(id: id)
        } catch {
            HighlightGRDBBridge.logger.error(
                "Failed to delete highlight \(id, privacy: .public) in GRDB: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    /// Restores a deleted highlight (e.g. from Notebook Undo) into memory and GRDB (`is_deleted = 0`).
    func restoreHighlightPersisted(
        _ annotation: ReaderAnnotation,
        database: ReaderPodDatabase? = nil
    ) {
        var restored = annotation
        restored.updatedAt = Date()
        if !annotations.contains(where: { $0.id == restored.id }) {
            annotations.insert(restored, at: 0)
        }
        persistHighlightToGRDB(restored, database: database)
    }
}

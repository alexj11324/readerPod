import Foundation
import GRDB

public enum OfflineImportError: Error, Equatable, Sendable {
    case unownedShare
    case emptyURL
    case invalidIdempotencyKey(String)
}

public struct OfflineFlushReport: Equatable, Sendable {
    public let succeeded: [ImportResponseDTO]
    public let deferredKeys: [String]
    public let permanentlyFailedKeys: [String]
    public let skippedMaxRetriesKeys: [String]

    public init(
        succeeded: [ImportResponseDTO] = [],
        deferredKeys: [String] = [],
        permanentlyFailedKeys: [String] = [],
        skippedMaxRetriesKeys: [String] = []
    ) {
        self.succeeded = succeeded
        self.deferredKeys = deferredKeys
        self.permanentlyFailedKeys = permanentlyFailedKeys
        self.skippedMaxRetriesKeys = skippedMaxRetriesKeys
    }
}

public actor OfflineImportSyncEngine {
    public let database: ReaderPodDatabase
    private let apiClient: any ImportSubmitting

    public init(database: ReaderPodDatabase, apiClient: any ImportSubmitting) {
        self.database = database
        self.apiClient = apiClient
    }

    /// Synchronously enqueues a main-app offline save. External Share must go through the signed handoff.
    @discardableResult
    public nonisolated func enqueueSave(
        url: String,
        savedVia: SavedVia = .manual,
        tags: [String] = [],
        note: String = "",
        xSaveMode: XSaveMode? = nil,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        idempotencyKey: String? = nil,
        createdAt: Date = Date()
    ) throws -> PendingImportRecord {
        guard savedVia != .shareExtension else { throw OfflineImportError.unownedShare }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw OfflineImportError.emptyURL
        }

        let key = idempotencyKey ?? "imp_\(UUID().uuidString.lowercased())"
        guard (8...128).contains(key.count) else {
            throw OfflineImportError.invalidIdempotencyKey(key)
        }

        let record = PendingImportRecord(
            idempotencyKey: key,
            submittedURL: trimmedURL,
            savedVia: savedVia.rawValue,
            tags: tags,
            note: note,
            xSaveMode: xSaveMode?.rawValue,
            isFavorite: isFavorite,
            isArchived: isArchived,
            createdAt: createdAt
        )
        try database.enqueuePendingImport(record)
        return record
    }

    public nonisolated func pendingCount() throws -> Int {
        try database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_import_queue WHERE savedVia != ?",
                             arguments: [SavedVia.shareExtension.rawValue]) ?? 0
        }
    }

    /// Flushes queued offline saves idempotently when connectivity resumes.
    /// Actor isolation guarantees only one flush runs at a time.
    public func flushPendingImports(maxRetries: Int = 5) async -> OfflineFlushReport {
        let pending: [PendingImportRecord]
        do {
            pending = try await database.dbWriter.read { db in
                try PendingImportRecord.fetchAll(
                    db,
                    sql: "SELECT * FROM pending_import_queue WHERE savedVia != ? ORDER BY createdAt ASC",
                    arguments: [SavedVia.shareExtension.rawValue]
                )
            }
        } catch {
            return OfflineFlushReport()
        }

        var succeeded: [ImportResponseDTO] = []
        var deferredKeys: [String] = []
        var permanentlyFailedKeys: [String] = []
        var skippedMaxRetriesKeys: [String] = []

        for item in pending {
            if item.retryCount >= maxRetries {
                skippedMaxRetriesKeys.append(item.idempotencyKey)
                continue
            }

            let savedVia = SavedVia(rawValue: item.savedVia) ?? .manual
            let effectiveSavedVia: SavedVia = (savedVia == .rss) ? .manual : savedVia
            let request = ImportContentRequest(
                url: item.submittedURL,
                savedVia: effectiveSavedVia,
                tags: item.tags.isEmpty ? nil : item.tags,
                note: item.note.isEmpty ? nil : item.note,
                xSaveMode: item.xSaveMode.flatMap(XSaveMode.init(rawValue:))
            )

            do {
                let response = try await apiClient.importContentUrl(
                    request,
                    idempotencyKey: item.idempotencyKey
                )
                let localRecord = LocalLibraryRecord(from: response.libraryItem)
                try await database.dbWriter.write { db in
                    var record = localRecord
                    if item.isFavorite {
                        record.isFavorite = true
                    }
                    if item.isArchived {
                        record.state = LibraryState.archive.rawValue
                        record.archivedAt = record.archivedAt ?? Date()
                    }
                    if let existing = try LocalLibraryRecord.fetchOne(db, key: record.id),
                       record.cachedContentText.isEmpty {
                        record.cachedContentText = existing.cachedContentText
                    }
                    let duplicates = try LocalLibraryRecord.fetchAll(
                        db,
                        sql: "SELECT * FROM local_library_items WHERE canonicalURL = ? AND id != ?",
                        arguments: [record.canonicalURL, record.id]
                    )
                    for dupe in duplicates {
                        if record.cachedContentText.isEmpty && !dupe.cachedContentText.isEmpty {
                            record.cachedContentText = dupe.cachedContentText
                        }
                        if dupe.isFavorite {
                            record.isFavorite = true
                        }
                        try db.execute(
                            sql: "DELETE FROM local_library_items WHERE id = ?",
                            arguments: [dupe.id]
                        )
                    }
                    try record.save(db)
                    _ = try PendingImportRecord.deleteOne(db, key: item.idempotencyKey)
                }
                succeeded.append(response)
            } catch let apiError as ReaderPodAPIError {
                if Self.isPermanentFailure(apiError) {
                    _ = try? await database.dbWriter.write { db in
                        try PendingImportRecord.deleteOne(db, key: item.idempotencyKey)
                    }
                    permanentlyFailedKeys.append(item.idempotencyKey)
                } else {
                    let errorDescription = String(describing: apiError)
                    try? await database.dbWriter.write { db in
                        try db.execute(
                            sql: "UPDATE pending_import_queue SET retryCount = retryCount + 1, lastError = ? WHERE idempotencyKey = ?",
                            arguments: [errorDescription, item.idempotencyKey]
                        )
                    }
                    deferredKeys.append(item.idempotencyKey)
                }
            } catch {
                let errorDescription = String(describing: error)
                try? await database.dbWriter.write { db in
                    try db.execute(
                        sql: "UPDATE pending_import_queue SET retryCount = retryCount + 1, lastError = ? WHERE idempotencyKey = ?",
                        arguments: [errorDescription, item.idempotencyKey]
                    )
                }
                deferredKeys.append(item.idempotencyKey)
            }
        }

        return OfflineFlushReport(
            succeeded: succeeded,
            deferredKeys: deferredKeys,
            permanentlyFailedKeys: permanentlyFailedKeys,
            skippedMaxRetriesKeys: skippedMaxRetriesKeys
        )
    }

    private static func isPermanentFailure(_ error: ReaderPodAPIError) -> Bool {
        switch error {
        case .serverError(let statusCode, _), .unexpectedStatusCode(let statusCode, _):
            return statusCode == 400 || statusCode == 422
        case .invalidURL, .invalidIdempotencyKey:
            return true
        case .missingAuthToken, .invalidHTTPResponse, .decodingFailed:
            return false
        }
    }
}

// A just-confirmed Share must not enter the unpartitioned local replica.
public struct SessionBoundShareQueue<Lease: Equatable, Row> {
    private var lease: Lease?
    private var rows: [Row] = []
    private let id: KeyPath<Row, String>
    private var offeredIDs: Set<String> = []

    public init(id: KeyPath<Row, String>) { self.id = id }

    public mutating func record(_ row: Row, for expected: Lease, current: Lease?) -> Bool {
        guard current == expected else { return false }
        discardUnlessCurrent(current)
        lease = expected
        let key = row[keyPath: id]
        offeredIDs.insert(key)
        rows.removeAll { $0[keyPath: id] == key }
        rows.insert(row, at: 0)
        return true
    }

    public mutating func discardUnlessCurrent(_ current: Lease?) {
        guard lease != current else { return }
        rows.removeAll()
        lease = nil
    }

    public func isShareReceipt(_ key: String) -> Bool { offeredIDs.contains(key) }

    public func row(for key: String, current: Lease?) -> Row? {
        guard lease != nil, lease == current else { return nil }
        return rows.first { $0[keyPath: id] == key }
    }

    public func queue(from baseline: [Row], current: Lease?) -> [Row] {
        let ordinary = baseline.filter { !offeredIDs.contains($0[keyPath: id]) }
        guard lease != nil, lease == current else { return ordinary }
        return rows + ordinary
    }
}

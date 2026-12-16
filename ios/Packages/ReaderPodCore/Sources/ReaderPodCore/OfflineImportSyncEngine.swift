import Foundation
import GRDB

public enum OfflineImportError: Error, Equatable, Sendable {
    case emptyURL
    case localOnly
    case invalidIdempotencyKey(String)
}

public struct OfflineFlushReport: Equatable, Sendable {
    public let succeeded: [ImportResponseDTO]
    public let deferredKeys: [String]
    public let permanentlyFailedKeys: [String]
    public let skippedMaxRetriesKeys: [String]
    public let resolvedShareIDs: [String: String]

    public init(
        succeeded: [ImportResponseDTO] = [],
        deferredKeys: [String] = [],
        permanentlyFailedKeys: [String] = [],
        skippedMaxRetriesKeys: [String] = [],
        resolvedShareIDs: [String: String] = [:]
    ) {
        self.succeeded = succeeded
        self.deferredKeys = deferredKeys
        self.permanentlyFailedKeys = permanentlyFailedKeys
        self.skippedMaxRetriesKeys = skippedMaxRetriesKeys
        self.resolvedShareIDs = resolvedShareIDs
    }
}

/// A retry is bound to one unchanged outbox attempt, not to a URL.
/// Nothing in the access token or submitted content is shown to the UI.
public struct RetryableSharedLink: Equatable, Sendable {
    fileprivate let operation: PendingImportRecord
    public let itemID: String
    public let articleID: String

    fileprivate init?(_ row: PendingImportRecord) {
        guard row.savedVia == SavedVia.shareExtension.rawValue,
              let itemID = row.shareItemID, let articleID = row.shareArticleID,
              row.idempotencyKey == "ios-share-" + itemID,
              row.retryCount >= OfflineImportSyncEngine.automaticRetryLimit,
              row.lastError == "import_transport_failed" || row.lastError == "import_request_failed"
        else { return nil }
        operation = row
        self.itemID = itemID
        self.articleID = articleID
    }
}

public actor OfflineImportSyncEngine {
    public static let automaticRetryLimit = 5
    public let database: ReaderPodDatabase
    private let apiClient: any ImportSubmitting
    // Only legacy in-process consumers may round-trip unbound actions
    // enqueued by this very instance. A restarted engine never claims them.
    private nonisolated let transientOwner = "session-" + UUID().uuidString
    private var flushing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    // Actor methods can interleave at every network await. A second
    // just-saved link must not be lost when the previous flush took a
    // snapshot before its transaction committed.
    private func acquireFlush() async {
        if !flushing { flushing = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func releaseFlush() {
        if waiters.isEmpty { flushing = false }
        else { waiters.removeFirst().resume() }
    }

    public init(database: ReaderPodDatabase, apiClient: any ImportSubmitting) {
        self.database = database
        self.apiClient = apiClient
    }

    /// Synchronously enqueues a URL save into `pending_import_queue` (< 1s Share Extension budget).
    /// Marked `nonisolated` so Share Extensions can invoke it synchronously without hopping actors.
    @discardableResult
    public nonisolated func enqueueSave(
        url: String,
        savedVia: SavedVia = .shareExtension,
        tags: [String] = [],
        note: String = "",
        xSaveMode: XSaveMode? = nil,
        isFavorite: Bool = false,
        isArchived: Bool = false,
        idempotencyKey: String? = nil,
        createdAt: Date = Date(),
        ownerKey: String? = nil
    ) throws -> PendingImportRecord {
        guard savedVia != .authorizedWeb else { throw OfflineImportError.localOnly }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            throw OfflineImportError.emptyURL
        }

        let key = idempotencyKey ?? "imp_\(UUID().uuidString.lowercased())"
        guard (8...128).contains(key.count) else {
            throw OfflineImportError.invalidIdempotencyKey(key)
        }

        var record = PendingImportRecord(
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
        record.ownerKey = ownerKey ?? transientOwner
        record.shareCapture = false
        try database.enqueuePendingImport(record)
        return record
    }

    public nonisolated func pendingCount() throws -> Int {
        try database.fetchPendingImports().count
    }

    /// Load only this owner's exhausted transient work. Terminal changes of
    /// destination, user edits and ambiguous membership are not retry buttons.
    public nonisolated func exhaustedShareRetries(owner: String) throws -> [String: RetryableSharedLink] {
        try database.dbWriter.read { db in
            guard try LibraryScope.recipient(db) == owner else { return [:] }
            let candidates = try PendingImportRecord.fetchAll(db, sql: """
                SELECT * FROM pending_import_queue
                WHERE ownerKey = ? AND shareCapture = 0 AND savedVia = ? AND retryCount >= ?
                """, arguments: [owner, SavedVia.shareExtension.rawValue, Self.automaticRetryLimit])
            var result = [String: RetryableSharedLink]()
            for row in candidates {
                guard let token = RetryableSharedLink(row),
                      try row.authorizedShareTarget(db, owner: owner) != nil else { continue }
                result[token.itemID] = token
            }
            return result
        }
    }

    /// Flushes queued offline saves idempotently when connectivity resumes.
    /// Actor isolation guarantees only one flush runs at a time.
    public func flushPendingImports(
        maxRetries: Int = OfflineImportSyncEngine.automaticRetryLimit,
        ownerKey: String? = nil, pinned: ReaderPodAPIClient? = nil,
        retryShare: RetryableSharedLink? = nil,
        manualItemID: String? = nil, active: @MainActor @Sendable () -> Bool = { true }
    ) async -> OfflineFlushReport {
        guard ownerKey == nil || pinned != nil else { return OfflineFlushReport() }
        await acquireFlush()
        defer { releaseFlush() }
        guard !Task.isCancelled, await active() else { return OfflineFlushReport() }
        let principal = ownerKey ?? transientOwner
        let sender: any ImportSubmitting
        if let pinned { sender = pinned } else { sender = apiClient }
        let pending: [PendingImportRecord]
        do {
            pending = try await database.dbWriter.read { db in
                if let retryShare {
                    // Grant exactly one dispatch. Never reset the persisted
                    // counter: another transient error still needs a new tap.
                    guard let ownerKey, manualItemID == nil,
                          let row = try PendingImportRecord.fetchOne(db, key: retryShare.operation.idempotencyKey),
                          row == retryShare.operation, row.ownerKey == ownerKey,
                          try row.authorizedShareTarget(db, owner: ownerKey) != nil else { return [] }
                    return [row]
                }
                if let manualItemID {
                    guard let row = try PendingImportRecord.fetchOne(db, key: "ios-save-" + manualItemID),
                          row.ownerKey == principal, row.shareCapture == false, row.isManualLink,
                          row.shareItemID == manualItemID else { return [] }
                    return [row]
                }
                return try PendingImportRecord.fetchAll(
                    db,
                    sql: """
                        SELECT * FROM pending_import_queue
                        WHERE ownerKey = ? AND shareCapture = 0 AND savedVia != 'authorized_web'
                        ORDER BY createdAt ASC
                        """,
                    arguments: [principal]
                )
            }
        } catch {
            return OfflineFlushReport()
        }

        var succeeded: [ImportResponseDTO] = []
        var deferredKeys: [String] = []
        var permanentlyFailedKeys: [String] = []
        var skippedMaxRetriesKeys: [String] = []
        var resolvedShareIDs = [String: String]()

        for item in pending {
            if ownerKey != nil, item.idempotencyKey.hasPrefix("ios-save-"), !item.isManualLink {
                // Old fallback uploads have no stable provisional binding.
                // Never adopt one by URL, or replay a detached note.
                deferredKeys.append(item.idempotencyKey)
                continue
            }
            // A changed destination cannot become authorized by extending
            // the retry budget. Keep the draft and its original receipt;
            // don't repeat a terminal alert on every foreground transition.
            if item.isShareDelivery && item.lastError == "import_origin_changed" { continue }
            if (item.retryCount >= maxRetries && retryShare == nil) ||
                (item.isManualLink && (item.lastError == "local_import_conflict" ||
                                       item.lastError == "import_request_rejected")) {
                skippedMaxRetriesKeys.append(item.idempotencyKey)
                continue
            }

            let savedVia = SavedVia(rawValue: item.savedVia) ?? .shareExtension
            let effectiveSavedVia: SavedVia = (savedVia == .rss) ? .manual : savedVia
            let request = ImportContentRequest(
                url: item.submittedURL,
                savedVia: effectiveSavedVia,
                tags: item.tags.isEmpty ? nil : item.tags,
                note: item.note.isEmpty ? nil : item.note,
                xSaveMode: item.xSaveMode.flatMap(XSaveMode.init(rawValue:))
            )

            do {
                guard !Task.isCancelled, await active() else { break }
                if item.isShareDelivery {
                    let valid = try await database.dbWriter.read { db in
                        try item.authorizedShareTarget(db, owner: ownerKey) != nil
                    }
                    guard valid, !Task.isCancelled, await active() else {
                        deferredKeys.append(item.idempotencyKey)
                        continue
                    }
                }
                let response = try await sender.importContentUrl(
                    request,
                    idempotencyKey: item.idempotencyKey
                )
                guard !Task.isCancelled, await active() else { break }
                let receipt = response.libraryItem
                let accepted = try await database.dbWriter.write { db -> Bool in
                    if item.isShareDelivery, try LibraryScope.recipient(db) != ownerKey { return false }
                    // The returned item ID is not an instruction to replace every
                    // save of its URL. Old pending records have no provisional ID.
                    guard try PendingImportRecord.fetchOne(db, key: item.idempotencyKey) == item else {
                        return false
                    }
                    func holdConflict() throws -> Bool {
                        try db.execute(
                            sql: "UPDATE pending_import_queue SET retryCount = ?, lastError = ? WHERE idempotencyKey = ?",
                            arguments: [maxRetries, "local_import_conflict", item.idempotencyKey]
                        )
                        return false
                    }
                    guard !receipt.id.isEmpty, !receipt.articleID.isEmpty,
                          receipt.article.id == receipt.articleID else {
                        return try holdConflict()
                    }
                    if item.isShareDelivery {
                        guard try item.confirmShare(
                            db, owner: ownerKey, receipt: receipt, proof: response.importReceipt
                        ) else {
                            return try holdConflict()
                        }
                        return true
                    }
                    if let existing = try LocalLibraryRecord.fetchOne(db, key: receipt.id) {
                        // Existing materialization may include changes made after
                        // submission. An import receipt is not a newer edit.
                        guard existing.articleID == receipt.articleID, existing.readOwnerKey == ownerKey,
                              !item.isFavorite || existing.isFavorite,
                              !item.isArchived || existing.libraryState == .archive,
                              item.note.isEmpty || item.note == existing.note,
                              Set(item.tags).isSubset(of: Set(existing.tags)) else {
                            return try holdConflict()
                        }
                    } else {
                        var record = LocalLibraryRecord(from: receipt)
                        record.readOwnerKey = ownerKey
                        guard item.note.isEmpty || item.note == record.note,
                              Set(item.tags).isSubset(of: Set(record.tags)) else {
                            return try holdConflict()
                        }
                        if item.isFavorite { record.isFavorite = true }
                        if item.isArchived {
                            record.state = LibraryState.archive.rawValue
                            record.archivedAt = record.archivedAt ?? Date()
                        }
                        try record.insert(db)
                    }
                    return try PendingImportRecord.deleteOne(db, key: item.idempotencyKey)
                }
                if accepted {
                    succeeded.append(response)
                    if let id = item.shareItemID { resolvedShareIDs[id] = receipt.id }
                }
                else { deferredKeys.append(item.idempotencyKey) }
            } catch let apiError as ReaderPodAPIError {
                guard !Task.isCancelled, await active() else { break }
                let changed = item.isShareDelivery && Self.isChangedOrigin(apiError)
                if changed || Self.isPermanentFailure(apiError) {
                    let recorded = try? await database.dbWriter.write { db -> Bool in
                        guard try PendingImportRecord.fetchOne(db, key: item.idempotencyKey) == item else { return false }
                        if item.isManualLink || changed {
                            guard try item.authorizedShareTarget(db, owner: ownerKey) != nil else { return false }
                            try db.execute(
                                sql: "UPDATE pending_import_queue SET retryCount=?, lastError=? WHERE idempotencyKey=?",
                                arguments: [
                                    maxRetries, changed ? "import_origin_changed" : "import_request_rejected",
                                    item.idempotencyKey
                                ]
                            )
                            return true
                        }
                        return try PendingImportRecord.deleteOne(db, key: item.idempotencyKey)
                    }
                    if recorded == true { permanentlyFailedKeys.append(item.idempotencyKey) }
                    else { deferredKeys.append(item.idempotencyKey) }
                } else {
                    let errorDescription = "import_request_failed"
                    try? await database.dbWriter.write { db in
                        if item.isShareDelivery, try LibraryScope.recipient(db) != ownerKey { return }
                        guard try PendingImportRecord.fetchOne(db, key: item.idempotencyKey) == item else { return }
                        try db.execute(
                            sql: "UPDATE pending_import_queue SET retryCount = retryCount + 1, lastError = ? WHERE idempotencyKey = ?",
                            arguments: [errorDescription, item.idempotencyKey]
                        )
                    }
                    deferredKeys.append(item.idempotencyKey)
                }
            } catch {
                guard !Task.isCancelled, await active() else { break }
                let errorDescription = "import_transport_failed"
                try? await database.dbWriter.write { db in
                    if item.isShareDelivery, try LibraryScope.recipient(db) != ownerKey { return }
                    guard try PendingImportRecord.fetchOne(db, key: item.idempotencyKey) == item else { return }
                    try db.execute(
                        sql: "UPDATE pending_import_queue SET retryCount = retryCount + 1, lastError = ? WHERE idempotencyKey = ?",
                        arguments: [errorDescription, item.idempotencyKey]
                    )
                }
                deferredKeys.append(item.idempotencyKey)
            }
        }

        // A delete can race a network response. Do not present a pending
        // banner for a cancelled operation, or for an orphan from an older
        // release that cannot be safely rebound to a live local item.
        if let ownerKey, !deferredKeys.isEmpty || !skippedMaxRetriesKeys.isEmpty {
            let links = Set(pending.filter { $0.isShareDelivery }.map(\.idempotencyKey))
            if !links.isEmpty, let live = try? await database.dbWriter.read({ db in
                try Set(String.fetchAll(db, sql: """
                SELECT q.idempotencyKey FROM pending_import_queue q
                JOIN local_library_items l ON l.id=q.shareItemID AND l.articleID=q.shareArticleID
                WHERE q.ownerKey=? AND l.readOwnerKey=q.ownerKey AND l.canonicalURL=q.submittedURL
                  AND q.shareCapture=0 AND l.savedVia=q.savedVia AND l.readRevision IS NULL
                """, arguments: [ownerKey]))
            }) {
                deferredKeys.removeAll { links.contains($0) && !live.contains($0) }
                skippedMaxRetriesKeys.removeAll { links.contains($0) && !live.contains($0) }
            }
        }
        return OfflineFlushReport(
            succeeded: succeeded,
            deferredKeys: deferredKeys,
            permanentlyFailedKeys: permanentlyFailedKeys,
            skippedMaxRetriesKeys: skippedMaxRetriesKeys,
            resolvedShareIDs: resolvedShareIDs
        )
    }

    private static func isChangedOrigin(_ error: ReaderPodAPIError) -> Bool {
        switch error {
        case .serverError(statusCode: 409, error: let response):
            return response.code == "import_origin_changed"
        case .unexpectedStatusCode(statusCode: 409, body: let body):
            // A Worker may omit the human-readable message. Accept only a
            // structured code in the actual 409 envelope, not arbitrary text.
            struct Code: Decodable { let code: String }
            let response = try? JSONDecoder().decode(Code.self, from: Data(body.utf8))
            return response?.code == "import_origin_changed"
        default:
            return false
        }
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

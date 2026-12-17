import Foundation
import ReaderPodCore

/// Keeps account-addressed pending work separate from the shared Library database rows.
@MainActor
struct OrdinaryImportSession {
    let lease: LiveServicesManager.ProductReadLease
    let owner: OwnedOrdinaryImportOutbox.Owner
    let outbox: OwnedOrdinaryImportOutbox

    init?(database: ReaderPodDatabase) {
        guard let lease = LiveServicesManager.productReadLease,
              let owner = LiveServicesManager.ordinaryImportOwner(for: lease)
        else { return nil }
        self.lease = lease
        self.owner = owner
        outbox = OwnedOrdinaryImportOutbox(database: database)
    }

    var isCurrent: Bool { LiveServicesManager.productReadLease == lease && !Task.isCancelled }

    func pending() throws -> [PendingImportRecord] {
        guard isCurrent else { return [] }
        return try outbox.pending(owner: owner)
    }

    func enqueue(url: String, tags: [String], note: String, xSaveMode: ReaderPodCore.XSaveMode?) throws -> PendingImportRecord {
        guard isCurrent else { throw CancellationError() }
        let row = PendingImportRecord(idempotencyKey: "ios-save-\(UUID().uuidString.lowercased())",
                                      submittedURL: url, savedVia: SavedVia.manual.rawValue,
                                      tags: tags, note: note, xSaveMode: xSaveMode?.rawValue)
        try outbox.enqueue(row, owner: owner)
        return row
    }

    /// A lost transport reply or replaced session leaves the original key durable.
    /// Presentation must be applied in the caller's MainActor turn under this same session.
    func submit(_ row: PendingImportRecord) async throws -> ImportResponseDTO {
        guard isCurrent, try pending().contains(where: { $0 == row }) else { throw CancellationError() }
        let client = try await LiveServicesManager.ordinaryImportClient(for: lease)
        let pinned = LeaseBoundOfflineImport(lease: lease, current: { await MainActor.run {
            LiveServicesManager.productReadLease
        } }, submitPinned: { request, key in
            try await client.importContentUrl(request, idempotencyKey: key)
        })
        return try await pinned.submit(ImportContentRequest(
            url: row.submittedURL, savedVia: .manual,
            tags: row.tags.isEmpty ? nil : row.tags,
            note: row.note.isEmpty ? nil : row.note,
            xSaveMode: row.xSaveMode.flatMap(ReaderPodCore.XSaveMode.init(rawValue:))
        ), idempotencyKey: row.idempotencyKey)
    }

    func markRejected(_ row: PendingImportRecord) throws -> Bool {
        guard isCurrent else { return false }
        return try outbox.markRejected(row.idempotencyKey, owner: owner)
    }

    func recordReceipt(_ response: ImportResponseDTO, for row: PendingImportRecord) throws -> Bool {
        guard isCurrent else { return false }
        return try outbox.recordReceipt(response.libraryItem.id, for: row.idempotencyKey, owner: owner)
    }
}

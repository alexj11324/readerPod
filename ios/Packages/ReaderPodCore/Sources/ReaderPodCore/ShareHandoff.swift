import Foundation
import GRDB

/// The custom scheme is public. It only requests navigation, never a write.
/// The URL, tags, note, and any Safari DOM come exclusively from the App Group.
public enum ShareHandoff: Equatable, Sendable {
    case addLink
    case read(String)

    static func validKey(_ key: String) -> Bool {
        key.utf8.count == 36 && UUID(uuidString: key)?.uuidString.lowercased() == key
    }

    public init?(url: URL) {
        let raw = url.absoluteString
        if raw == "readerpod://save" { self = .addLink; return }
        let prefix = "readerpod://save?capture="
        guard raw.hasPrefix(prefix) else { return nil }
        let key = String(raw.dropFirst(prefix.count))
        guard Self.validKey(key) else { return nil }
        self = .read(key)
    }

    public var url: URL? {
        switch self {
        case .addLink: return URL(string: "readerpod://save")
        case .read(let key):
            guard Self.validKey(key) else { return nil }
            return URL(string: "readerpod://save?capture=" + key)
        }
    }

    public static func webURL(_ raw: String) -> URL? {
        guard !raw.contains(where: { $0.isWhitespace || $0.isNewline }),
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let url = URL(string: raw, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              url.user == nil, url.password == nil,
              let host = url.host, host.contains("."), !host.hasPrefix("."), !host.hasSuffix(".")
        else { return nil }
        return url
    }

    // Public URLs use the same stable key as manual saves. A captured
    // document never uses this key: keep its exact URL, including query.
    public static func libraryURL(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        let trackingKeys: Set<String> = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "ref", "fbclid", "gclid"]
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { !trackingKeys.contains($0.name.lowercased()) }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }
}

/// Not Codable: never include browser data in the public import payload.
/// The only producer is an owner-verified read of the shared database.
public struct PendingShare: Sendable, Equatable {
    public let record: PendingImportRecord
    public let capturedHTML: String?
    public let url: URL

    fileprivate init(record: PendingImportRecord, capturedHTML: String?, url: URL) {
        self.record = record
        self.capturedHTML = capturedHTML
        self.url = url
    }

    static func validHTML(_ value: String?) -> Bool {
        guard let value else { return true }
        // Safari's preprocessing script bounds its input at 900k code units.
        return !value.isEmpty && value.utf8.count <= 3_600_000 && !value.utf8.contains(0)
    }

    static func read(_ db: Database, key: String, recipient: String) throws -> Self? {
        guard ShareHandoff.validKey(key), !recipient.isEmpty,
              let row = try Row.fetchOne(db, sql: """
                SELECT q.*, s.capturedHTML FROM pending_import_queue q
                JOIN pending_share_handoffs s ON s.idempotencyKey = q.idempotencyKey
                    AND s.ownerKey = q.ownerKey AND s.submittedURL = q.submittedURL
                JOIN share_recipient r ON r.slot = 1 AND r.ownerKey = q.ownerKey
                WHERE q.idempotencyKey = ? AND q.ownerKey = ? AND q.shareCapture = 1
                """, arguments: [key, recipient]) else { return nil }
        let record = try PendingImportRecord(row: row)
        let html: String? = row["capturedHTML"]
        guard record.savedVia == SavedVia.shareExtension.rawValue, record.xSaveMode == nil,
              let url = ShareHandoff.webURL(record.submittedURL), validHTML(html) else { return nil }
        return PendingShare(record: record, capturedHTML: html, url: url)
    }

    /// Runs inside the same write as the target save. A late edit, switch,
    /// duplicate callback or failed insert leaves the current share untouched.
    func consume(_ db: Database, target: LocalLibraryRecord, inserting: Bool) throws {
        guard let recipient = record.ownerKey,
              target.readOwnerKey == (recipient == "guest-v1" ? nil : recipient),
              try Self.read(db, key: record.idempotencyKey, recipient: recipient) == self,
              record.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                target.note == record.note.trimmingCharacters(in: .whitespacesAndNewlines),
              Set(record.tags).isSubset(of: Set(target.tags)),
              !record.isFavorite || target.isFavorite, !record.isArchived || target.libraryState == .archive
        else { throw LibrarySyncError.staleCommit }
        if capturedHTML != nil {
            guard inserting, target.canonicalURL == record.submittedURL, target.readRevision == nil,
                  target.savedVia == SavedVia.authorizedWeb.rawValue,
                  target.accessState == AccessState.authorizedFull.rawValue ||
                    target.accessState == AccessState.paywallPreview.rawValue else { throw LibrarySyncError.staleCommit }
        } else {
            guard let targetURL = ShareHandoff.webURL(target.canonicalURL),
                  ShareHandoff.libraryURL(targetURL) == ShareHandoff.libraryURL(url),
                  target.savedVia != SavedVia.authorizedWeb.rawValue,
                  target.accessState != AccessState.authorizedFull.rawValue
            else { throw LibrarySyncError.staleCommit }
        }
        guard try PendingImportRecord.deleteOne(db, key: record.idempotencyKey) else {
            throw LibrarySyncError.staleCommit
        }

        // Only a newly inserted, signed URL-only save joins the network
        // outbox. An ownerless copy or a DOM has no retry side channel.
        if inserting, capturedHTML == nil, let owner = target.readOwnerKey {
            guard !owner.isEmpty, target.readRevision == nil, target.queueOrder.isFinite,
                  target.savedVia == SavedVia.shareExtension.rawValue else { throw LibrarySyncError.staleCommit }
            var upload = PendingImportRecord(
                idempotencyKey: "ios-share-" + target.id, submittedURL: target.canonicalURL,
                tags: target.tags, note: target.note, isFavorite: target.isFavorite,
                isArchived: target.libraryState == .archive, createdAt: record.createdAt
            )
            upload.ownerKey = owner
            upload.shareCapture = false
            upload.shareItemID = target.id
            upload.shareArticleID = target.articleID
            upload.shareOrder = target.queueOrder
            try upload.insert(db)
        }
    }
}

extension ReaderPodDatabase {
    public func currentShareRecipient() throws -> String? {
        try dbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1")
        }
    }

    public func sharedImportKeys(recipient: String) throws -> [String] {
        try dbWriter.read { db in
            try String.fetchAll(db, sql: """
                SELECT q.idempotencyKey FROM pending_import_queue q
                JOIN pending_share_handoffs s ON s.idempotencyKey = q.idempotencyKey
                    AND s.ownerKey = q.ownerKey AND s.submittedURL = q.submittedURL
                JOIN share_recipient r ON r.slot = 1 AND r.ownerKey = q.ownerKey
                WHERE q.shareCapture = 1 AND q.ownerKey = ?
                ORDER BY q.createdAt, q.idempotencyKey
                """, arguments: [recipient])
        }
    }

    public func sharedImport(key: String, recipient: String) throws -> PendingShare? {
        try dbWriter.read { db in try PendingShare.read(db, key: key, recipient: recipient) }
    }
}

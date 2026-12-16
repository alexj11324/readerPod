import Foundation
import GRDB

/// A public preview and a Library save have different identities. Only an
/// authenticated import receipt, checked against the same owner's subsequent
/// inventory, can join them. A favorite signal is not a save acknowledgement.
public struct DiscoverSaveBinding: Codable, Equatable, Sendable {
    public let provisionalID: String
    public let provisionalArticleID: String
    public let itemID: String
    public let articleID: String
}

struct DiscoverSaveIntent: Codable, Equatable, Sendable {
    let owner: String
    let provisionalID: String
    let provisionalArticleID: String
    let url: String
    let initialTags: [String]
    var publicationEdition: PublishedReadingEdition? = nil
    var cardCondition: DiscoverSaveCondition? = nil
    var linkOffer: DiscoverLinkOffer? = nil

    var requestedVersion: String? { publicationEdition?.digest ?? cardCondition?.requestedVersion }

    func acceptsInventory(_ item: LibraryItemDTO, matching receipt: LibraryItemDTO) -> Bool {
        guard verifies(item) else { return false }
        if linkOffer != nil {
            return acceptsBookmark(item) && acceptsBookmark(receipt) && item.id == receipt.id &&
                item.articleID == receipt.articleID && item.article.contentVersion == receipt.article.contentVersion
        }
        guard item.saveMode == nil, receipt.saveMode == nil else { return false }
        guard requestedVersion != nil else { return true }
        guard item.article.canonicalURL.utf8.elementsEqual(url.utf8),
              item.article.contentVersion == receipt.article.contentVersion,
              item.guardedPublishedBody == receipt.guardedPublishedBody else { return false }
        if item.guardedPublishedBody {
            // The immediate proof committed the right save, not a device
            // download. Fresh inventory confirms its guarded metadata only.
            return item.importStatus == .fallback && item.article.accessState == .metadataOnly &&
                receipt.importStatus == .ready && receipt.article.accessState == .publicFull
        }
        return item.importStatus == .ready && item.article.accessState == .publicFull
    }

    // Local-only delivery state; nil on previously staged operations. The
    // immutable idempotency key and HTTP body never depend on these values.
    var delay: DiscoverSaveDelay?

    static func publicKey(_ raw: String) -> String? {
        guard var parts = URLComponents(string: raw),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        parts.host = host
        parts.scheme = scheme
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        parts.fragment = nil
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path.isEmpty ? "/" : path
        // The server receives the original canonical URL. Normalize only
        // documented tracking fields, preserving case and distinct query values.
        if let query = parts.percentEncodedQuery {
            parts.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%20")
            let tracking = Set(["fbclid", "gclid", "lrh", "refid", "mc_cid", "mc_eid",
                                "ref", "ref_src", "s", "si", "spm"])
            let fields = (parts.queryItems ?? []).filter { item in
                let key = item.name.lowercased()
                return !(item.value ?? "").isEmpty && !key.hasPrefix("utm_") && !tracking.contains(key)
            }.sorted {
                if $0.name == $1.name { return ($0.value ?? "") < ($1.value ?? "") }
                return $0.name < $1.name
            }
            parts.queryItems = fields.isEmpty ? nil : fields
        }
        return parts.string
    }

    func identifies(_ row: LocalLibraryRecord) -> Bool {
        row.id == provisionalID && row.articleID == provisionalArticleID &&
        row.readOwnerKey == owner && row.readRevision == nil && row.canonicalURL == url &&
        row.savedVia == SavedVia.manual.rawValue && row.accessState != AccessState.authorizedFull.rawValue &&
        ![SourceType.newsletter.rawValue, SourceType.pdf.rawValue, SourceType.epub.rawValue].contains(row.sourceType)
    }

    func verifies(_ item: LibraryItemDTO) -> Bool {
        guard let key = Self.publicKey(url), Self.publicKey(item.article.canonicalURL) == key,
              item.id != provisionalID, UUID(uuidString: item.id) != nil,
              item.articleID == item.article.id, UUID(uuidString: item.articleID) != nil,
              (item.readRevision ?? -1) >= 0, item.article.accessState != .authorizedFull,
              [.manual, .rss, .shareExtension, .browserExtension].contains(item.savedVia),
              ![.newsletter, .epub, .pdf].contains(item.article.sourceType) else { return false }
        // Worker stableArticleId creates a UUID-shaped FNV presentation key.
        // Only a signed import and the server inventory may assert article identity.
        return true
    }

    /// A fetch that started before the catalog receipt must not revive a
    /// superseded or withdrawn preview, even if the user has since signed out.
    static func checkProvisionalWrite(_ db: Database, record: LocalLibraryRecord) throws {
        guard record.id.hasPrefix("discover-pending-") else { return }
        guard let owner = record.readOwnerKey,
              try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner,
              let data = try Data.fetchOne(db, sql: """
                SELECT payload FROM library_delivery
                WHERE operationID=? AND ownerKey=? AND itemID=? AND plane='discoverSave'
                """, arguments: [record.id, owner, record.id]),
              let current = try LocalLibraryRecord.fetchOne(db, key: record.id)
        else { throw LibrarySyncError.staleCommit }
        let intent = try JSONDecoder().decode(Self.self, from: data)
        guard intent.identifies(current), intent.identifies(record),
              intent.delay?.withdrawn != true || record.accessState == AccessState.metadataOnly.rawValue
        else { throw LibrarySyncError.staleCommit }
    }

    static func pending(_ db: Database, owner: String) throws -> [Self] {
        try Row.fetchAll(db, sql: """
            SELECT itemID, operationID, payload FROM library_delivery
            WHERE ownerKey=? AND plane='discoverSave' ORDER BY seq
            """, arguments: [owner]).map { row in
                let intent = try JSONDecoder().decode(Self.self, from: row["payload"] as Data)
                guard intent.owner == owner, intent.provisionalID == (row["itemID"] as String),
                      intent.provisionalID == (row["operationID"] as String) else {
                    throw LibrarySyncError.invalidReceipt
                }
                return intent
            }
    }

    func remove(_ db: Database) throws {
        try db.execute(sql: """
            DELETE FROM library_delivery WHERE ownerKey=? AND operationID=? AND itemID=? AND plane='discoverSave'
            """, arguments: [owner, provisionalID, provisionalID])
    }
}

struct DiscoverSaveDelay: Codable, Sendable, Equatable {
    let attempts: Int
    let retryAfter: Date?
    let unavailable: Bool
    var withdrawn: Bool = false

    static func after(_ error: Error, prior: Self?, now: Date) -> Self? {
        guard case ReaderPodAPIError.serverError(let status, let error) = error else { return nil }
        let attempts = min(3, max(0, prior?.attempts ?? 0) + 1)
        switch (status, error.code) {
        case (409, "discover_sync_pending"):
            // Edge may be ahead of the catalog. Only this specific rejection
            // schedules work; stop after three sends, including across restart.
            let wait: TimeInterval = attempts == 1 ? 15 : 60
            return Self(attempts: attempts, retryAfter: attempts < 3 ? now.addingTimeInterval(wait) : nil,
                        unavailable: false)
        case (409, "discover_link_only"):
            // Stop the original operation even when the alternative proof is malformed.
            return Self(attempts: attempts, retryAfter: nil, unavailable: true, withdrawn: true)
        case (409, "discover_unavailable"), (400, "invalid_discover_request"),
             (400, "idempotency_key_conflict"):
            return Self(attempts: attempts, retryAfter: nil, unavailable: true,
                        withdrawn: status == 409 && error.code == "discover_unavailable")
        default:
            return nil
        }
    }
}

extension LibraryDelivery {
    mutating func deferDiscoverSave(_ delay: DiscoverSaveDelay?) {
        hasDeferredSaves = true
        if delay?.unavailable == true { discoverUnavailable = true }
        else if let date = delay?.retryAfter { nextDiscoverRetry = min(nextDiscoverRetry ?? date, date) }
        else { discoverRetryRequired = true }
    }
}

struct DiscoverSaveReceipt: Sendable {
    let intent: DiscoverSaveIntent
    let item: LibraryItemDTO
}

extension LibraryStore {
    /// Commit the local Queue entry and immutable idempotency key together,
    /// before announcing success. A later optional body cache is independent.
    public func stageDiscoverSave(
        _ local: LocalLibraryRecord, owner: String, edition: PublishedReadingEdition? = nil,
        cardCondition: DiscoverSaveCondition? = nil
    ) throws {
        guard edition?.matches(local.canonicalURL) != false, cardCondition?.matches(local.canonicalURL) != false,
              cardCondition == nil || (edition == nil && local.sourceType != SourceType.podcast.rawValue)
        else { throw LibrarySyncError.staleCommit }
        let intent = DiscoverSaveIntent(
            owner: owner, provisionalID: local.id, provisionalArticleID: local.articleID,
            url: local.canonicalURL, initialTags: local.tags, publicationEdition: edition, cardCondition: cardCondition
        )
        let prefix = "discover-pending-"
        guard local.id.hasPrefix(prefix), UUID(uuidString: String(local.id.dropFirst(prefix.count))) != nil,
              !owner.isEmpty, !local.articleID.isEmpty, local.state == LibraryState.queue.rawValue,
              DiscoverSaveIntent.publicKey(intent.url) != nil, intent.identifies(local) else {
            throw LibrarySyncError.staleCommit
        }
        try database.dbWriter.write { db in
            guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner else {
                throw LibrarySyncError.staleCommit
            }
            var row = local
            row.cachedContentText = ""
            row.bodyCompleteness = BodyCompleteness.empty.rawValue
            try row.insert(db)
            try db.execute(sql: """
                INSERT INTO library_delivery(operationID,ownerKey,itemID,plane,payload)
                VALUES(?,?,?,'discoverSave',?)
                """, arguments: [local.id, owner, local.id, try JSONEncoder().encode(intent)])
        }
    }

    func deliverDiscoverSaves(
        client: ReaderPodAPIClient, owner: String, replica: LibraryReplica, holdingDeletes: Set<String>, in progress: LibraryDelivery,
        retryManually: Bool = false, now: Date? = nil, acceptingLink: DiscoverLinkChoice? = nil,
        isCurrent: @MainActor @Sendable () -> Bool
    ) async throws -> LibraryDelivery {
        guard replica.ownerKey == owner else { throw LibrarySyncError.staleCommit }
        var delivery = progress
        let waiting = try await database.dbWriter.write { db -> [DiscoverSaveIntent] in
            guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner else {
                throw LibrarySyncError.staleCommit
            }
            let intents = try DiscoverSaveIntent.pending(db, owner: owner)
            guard !intents.isEmpty else { return [] }
            // An acknowledged preview becomes Recently read by article identity
            // on the server. Sending its import first would invalidate the visit.
            let observations = try Data.fetchAll(db, sql: """
                SELECT payload FROM reading_delivery WHERE ownerKey=? AND statusItem IS NULL
                """, arguments: [owner])
            let pendingURLs = Set(try observations.compactMap { data -> String? in
                let event = try JSONDecoder().decode(ReadingIntent.self, from: data)
                guard event.ownerKey == owner else { throw LibrarySyncError.staleCommit }
                return event.canonicalURL.flatMap(DiscoverSaveIntent.publicKey)
            })
            return try intents.filter { intent in
                guard !holdingDeletes.contains(intent.provisionalID) else { return false }
                guard let row = try LocalLibraryRecord.fetchOne(db, key: intent.provisionalID) else {
                    // Cancellation before send. Never issue a fresh save on behalf
                    // of a row the user deleted while offline.
                    try intent.remove(db)
                    return false
                }
                guard intent.identifies(row), let key = DiscoverSaveIntent.publicKey(intent.url) else {
                    throw LibrarySyncError.staleCommit
                }
                if !pendingURLs.contains(key) { return true }
                // Another device may already have saved this story. The URL
                // visit can no longer be acknowledged as an unsaved read.
                // Never turn it into a status command for that existing save.
                return replica.items.values.contains { intent.verifies($0) }
            }
        }
        for intent in waiting {
            guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
            if intent.linkOffer != nil {
                // Never process this alternative on a sync, relaunch, a generic
                // Retry or a stale confirm from a different row/account.
                guard let acceptingLink, acceptingLink == intent.linkChoice,
                      replica.capabilities.contains("discover_save_v1") else {
                    if intent.linkChoice == nil { delivery.deferDiscoverSave(intent.delay) }
                    else { delivery.hasDeferredSaves = true }
                    continue
                }
                let authorized = try await database.dbWriter.write { db in
                    try intent.approve(db, choice: acceptingLink)
                }
                guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                do {
                    let receipt = try await client.acceptDiscoverLink(authorized)
                    guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                    delivery.recheck = true
                    delivery.discoverReceipts.append(DiscoverSaveReceipt(intent: authorized, item: receipt))
                } catch {
                    guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                    if case ReaderPodAPIError.serverError(409, let reason) = error,
                       reason.code == "discover_unavailable" {
                        try await database.dbWriter.write { db in
                            guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner,
                                  try DiscoverSaveIntent.pending(db, owner: owner).contains(authorized) else {
                                throw LibrarySyncError.staleCommit
                            }
                            var closed = authorized
                            closed.linkOffer?.retired = true
                            try db.execute(sql: """
                                UPDATE library_delivery SET payload=?
                                WHERE ownerKey=? AND operationID=? AND itemID=? AND plane='discoverSave'
                                """, arguments: [try JSONEncoder().encode(closed), owner,
                                                 authorized.provisionalID, authorized.provisionalID])
                        }
                        delivery.discoverUnavailable = true
                    }
                    delivery.hasDeferredSaves = true
                }
                continue
            }
            if let delay = intent.delay, delay.unavailable ||
                (!retryManually && (delay.retryAfter ?? .distantFuture) > (now ?? Date())) {
                delivery.deferDiscoverSave(delay)
                continue
            }
            guard replica.capabilities.contains("discover_save_v1") else {
                delivery.hasDeferredSaves = true
                delivery.discoverServerUnsupported = true
                continue
            }
            do {
                guard intent.publicationEdition?.matches(intent.url) != false,
                      intent.cardCondition?.matches(intent.url) != false,
                      intent.cardCondition == nil || intent.publicationEdition == nil else {
                    throw LibrarySyncError.invalidReceipt
                }
                let result = try await client.importContentUrl(
                    .discover(intent.url, edition: intent.publicationEdition, condition: intent.cardCondition),
                    idempotencyKey: intent.provisionalID
                )
                guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                let item = result.libraryItem
                guard result.saveMode == nil, item.saveMode == nil, intent.verifies(item),
                      item.article.sourceType == .podcast ||
                        (item.importStatus == .ready && item.article.accessState == .publicFull)
                else { throw LibrarySyncError.invalidReceipt }
                if let version = intent.requestedVersion {
                    guard item.article.sourceType != .podcast, item.article.contentVersion > 0,
                          item.article.canonicalURL.utf8.elementsEqual(intent.url.utf8),
                          item.importStatus == .ready, item.article.accessState == .publicFull,
                          result.publicationVersion == version else {
                        throw LibrarySyncError.invalidReceipt
                    }
                }
                if let known = replica.items[item.id] {
                    guard known.articleID == item.articleID, intent.verifies(known) else {
                        throw LibrarySyncError.invalidReceipt
                    }
                }
                // /pull carries status changes, not a fresh article access grant.
                delivery.recheck = true
                delivery.discoverReceipts.append(DiscoverSaveReceipt(intent: intent, item: result.libraryItem))
            } catch {
                guard !Task.isCancelled, await isCurrent() else { throw CancellationError() }
                // An unrelated pending public save must not block another's
                // receipt, nor invalidate an inbound access revocation.
                let delay = DiscoverSaveDelay.after(error, prior: intent.delay, now: now ?? Date())
                let offer: DiscoverLinkOffer?
                if case ReaderPodAPIError.serverError(409, let response) = error {
                    offer = DiscoverLinkOffer(response: response, intent: intent)
                } else { offer = nil }
                if let delay {
                    try await database.dbWriter.write { db in
                        guard try String.fetchOne(db, sql: "SELECT ownerKey FROM share_recipient WHERE slot=1") == owner,
                              try DiscoverSaveIntent.pending(db, owner: owner).contains(intent),
                              let local = try LocalLibraryRecord.fetchOne(db, key: intent.provisionalID),
                              intent.identifies(local) else { throw LibrarySyncError.staleCommit }
                        var updated = intent
                        updated.delay = delay
                        updated.linkOffer = offer
                        try db.execute(sql: """
                            UPDATE library_delivery SET payload=?
                            WHERE ownerKey=? AND operationID=? AND itemID=? AND plane='discoverSave'
                            """, arguments: [try JSONEncoder().encode(updated), owner,
                                             intent.provisionalID, intent.provisionalID])
                    }
                }
                if offer != nil { delivery.hasDeferredSaves = true }
                else { delivery.deferDiscoverSave(delay) }
            }
        }
        return delivery
    }
}

/// Runs in the same SQLite transaction as the re-pulled inventory. The
/// response alone is not a grant to display a body or to discard a draft.
struct DiscoverSaveProjection {
    var bindings: [String: DiscoverSaveBinding]
    var joined: Set<String> = []
    var unavailable: [String: String] = [:]
    var needsDelivery = false
    var conflict = false

    static func commit(
        _ db: Database, owner: String, state: LibraryReplica, previous: LibraryReplica?,
        receipts: [DiscoverSaveReceipt], deleting: Set<String>
    ) throws -> Self {
        let prior = (previous?.discoverBindings ?? [:]).filter { key, binding in
            key == binding.provisionalID && state.items[binding.itemID]?.articleID == binding.articleID
        }
        var result = Self(bindings: prior)
        let pending = try DiscoverSaveIntent.pending(db, owner: owner)
        // A withdrawn catalog item must not retain its cached body, transcript
        // or FTS terms. Keep the user's save, note and history intact.
        for intent in pending where intent.delay?.withdrawn == true {
            guard var local = try LocalLibraryRecord.fetchOne(db, key: intent.provisionalID),
                  intent.identifies(local) else { continue }
            if local.accessState != AccessState.metadataOnly.rawValue ||
                local.bodyCompleteness != BodyCompleteness.empty.rawValue || !local.cachedContentText.isEmpty {
                try LibraryStore.invalidateBody(db, key: local.bodyStorageKey)
                local.accessState = AccessState.metadataOnly.rawValue
                local.importStatus = ImportStatus.fallback.rawValue
                local.bodyCompleteness = BodyCompleteness.empty.rawValue
                local.cachedContentText = ""
                try local.update(db)
                result.unavailable[local.id] = local.articleID
            }
        }
        for receipt in receipts {
            let intent = receipt.intent
            guard pending.contains(intent), intent.owner == owner, intent.verifies(receipt.item),
                  !deleting.contains(receipt.item.id),
                  let remote = state.items[receipt.item.id], remote.articleID == receipt.item.articleID,
                  intent.acceptsInventory(remote, matching: receipt.item),
                  let row = try LocalLibraryRecord.fetchOne(db, key: intent.provisionalID), intent.identifies(row),
                  let saved = try LocalLibraryRecord.fetchOne(db, key: remote.id),
                  saved.readOwnerKey == owner, saved.articleID == remote.articleID, saved.readRevision != nil else {
                result.conflict = true
                continue
            }
            var next = saved
            // Queue placement is the requested operation, including a later
            // archive while offline. Reused saves retain all independent work.
            next.state = row.state
            next.queueOrder = row.queueOrder
            next.archivedAt = row.archivedAt
            next.isFavorite = saved.isFavorite || row.isFavorite
            next.isPinned = saved.isPinned || row.isPinned
            let explicitTags = row.tags.filter { !intent.initialTags.contains($0) }
            next.tags = saved.tags + explicitTags
            if !row.note.isEmpty && row.note != saved.note {
                guard saved.otherNote == nil, !saved.noteLineage.pending else {
                    result.conflict = true
                    continue
                }
                next.note = row.note
                next.noteLineage = saved.note.isEmpty
                    ? NoteLineage.confirmed("").editing(row.note)
                    : NoteLineage(pending: true, other: saved.note)
            }
            // A preview position is not proof of a completed read. Carry only
            // a matching edition's nonterminal seek into a fresh record.
            if row.articleID == next.articleID, row.contentVersion == next.contentVersion,
               next.accessState == AccessState.publicFull.rawValue, next.readRevision == 0,
               !next.isCompleted, next.progressRatio == 0, row.progressRatio > 0 && row.progressRatio < 1 {
                next.progressRatio = row.progressRatio
                next.progressLocatorID = row.progressLocatorID
            }
            if saved != next {
                try LibraryEdit.record(db, before: saved, after: next)
                try next.update(db)
                result.needsDelivery = true
            }
            let binding = DiscoverSaveBinding(
                provisionalID: row.id, provisionalArticleID: row.articleID,
                itemID: next.id, articleID: next.articleID
            )
            result.bindings[row.id] = binding
            result.joined.insert(row.id)
            try LibraryStore.invalidateBody(db, key: row.bodyStorageKey)
            guard try row.delete(db) else { throw LibrarySyncError.staleCommit }
            try intent.remove(db)
        }
        return result
    }
}

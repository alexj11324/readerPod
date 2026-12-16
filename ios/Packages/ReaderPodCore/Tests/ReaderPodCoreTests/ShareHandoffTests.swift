import Foundation
import Testing
@testable import ReaderPodCore

private struct ShareFixture {
    let nonce = "aaaaaaa1-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    let url = "https://example.org/story?edition=2"
    let owner = "share-owner"
    let guest = "guest-v1"
    let html = "<article><p>Device-only document.</p></article>"

    var pending: PendingImportRecord {
        PendingImportRecord(idempotencyKey: nonce, submittedURL: url)
    }

    func prepare(_ db: ReaderPodDatabase, owner: String, html: String? = nil) throws -> PendingShare {
        try db.setShareRecipient(owner)
        _ = try db.captureSharedImport(pending, expected: nil, openingFor: owner, capturedHTML: html)
        return try #require(try db.sharedImport(key: nonce, recipient: owner))
    }

    func target(_ share: PendingShare) -> LocalLibraryRecord {
        let privateCopy = share.capturedHTML != nil
        let pending = share.record
        return LocalLibraryRecord(
            id: "local-save", articleID: "local-article", canonicalURL: url, title: "Synthetic",
            state: pending.isArchived ? "archive" : "queue", isFavorite: pending.isFavorite,
            note: pending.note, accessState: privateCopy ? "authorized_full" : "public_full",
            readOwnerKey: pending.ownerKey == guest ? nil : pending.ownerKey,
            savedVia: privateCopy ? "authorized_web" : "share_extension",
            importStatus: privateCopy ? "ready" : "queued"
        )
    }

    func store(
        _ db: ReaderPodDatabase, share: PendingShare, target: LocalLibraryRecord? = nil
    ) throws {
        let block = ContentBlock(locatorID: "s", position: 0, blockType: "paragraph", plainText: "DeviceMarker")
        try LibraryStore(database: db).cacheLibraryBody(
            for: target ?? self.target(share), blocks: [block], transcript: [], consumingShare: share
        )
    }

    func response() throws -> (Int, String) {
        let f = ReplicaFixture()
        let item = LibraryItemDTO(
            id: f.id, articleID: f.article, state: .queue, readCompleted: false, readRevision: 0,
            savedVia: .shareExtension,
            article: ArticleSummaryDTO(id: f.article, sourceType: .web, canonicalURL: url,
                                       sourceDomain: "example.org", title: "Public story")
        )
        let data = try ReaderPodAPIClient.makeEncoder().encode(
            ImportResponseDTO(deduplicated: false, libraryItem: item)
        )
        return (201, String(decoding: data, as: UTF8.self))
    }
}

@Test("Read Now is a single opaque nonce and arbitrary external query values are never writes")
func opaqueShareRouteIsStrict() throws {
    let f = ShareFixture()
    let url = try #require(ShareHandoff.read(f.nonce).url)
    #expect(ShareHandoff(url: url) == .read(f.nonce))
    let manual = try #require(ShareHandoff.addLink.url)
    #expect(ShareHandoff(url: manual) == .addLink)
    for raw in [
        "readerpod://save?url=https://example.org/&idempotencyKey=abc",
        "readerpod://save?capture=", url.absoluteString + "&note=leak", url.absoluteString + "#fragment",
        url.absoluteString + "&capture=" + f.nonce, "readerpod://save/path?capture=" + f.nonce,
        "readerpod://bad@save?capture=" + f.nonce, "readerpod://save?capture=" + f.nonce.uppercased(),
        "readerpod://save?capture=%61" + String(f.nonce.dropFirst()), "https://save?capture=" + f.nonce
    ] {
        let malformed = try #require(URL(string: raw))
        #expect(ShareHandoff(url: malformed) == nil)
    }
    for raw in ["file:///path", "data:text/html,test", "https://test@example.org/", "https://example.org/a b", "https://"] {
        #expect(ShareHandoff.webURL(raw) == nil)
    }
}

@Test("A changed recipient, oversized payload and legacy queue record never gain a verified handoff")
func oldAndUnprovenShareRecordsRemainIntact() throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    try db.setShareRecipient(f.guest)
    let rejected = try db.captureSharedImport(f.pending, expected: nil, openingFor: f.owner, capturedHTML: f.html)
    #expect(rejected == nil)
    let huge = try db.captureSharedImport(f.pending, expected: nil, openingFor: f.guest,
                                          capturedHTML: String(repeating: "a", count: 3_600_001))
    #expect(huge == nil)
    #expect(try db.fetchPendingImports().isEmpty)
    _ = try db.captureSharedImport(f.pending, expected: nil)
    let retry = try db.captureSharedImport(f.pending, expected: f.guest, openingFor: f.guest)
    #expect(retry == nil)
    #expect(try db.sharedImportKeys(recipient: f.guest).isEmpty)
    #expect(try db.sharedImport(key: f.nonce, recipient: f.guest) == nil)
    #expect(throws: ReaderPodDatabaseError.self) { try db.deletePendingImport(idempotencyKey: f.nonce) }
    #expect(throws: ReaderPodDatabaseError.self) { try db.enqueuePendingImport(f.pending) }
    #expect(try db.fetchPendingImports().count == 1)
}

@Test("Safari HTML cannot move across recipients or URL variants; metadata edits preserve the exact capture")
func safariDocumentRequiresCurrentRecipientAndExactSnapshot() throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    let original = try f.prepare(db, owner: f.owner, html: f.html)
    try db.setShareRecipient("another")
    #expect(try db.sharedImportKeys(recipient: f.owner).isEmpty)
    #expect(try db.sharedImport(key: f.nonce, recipient: "another") == nil)
    #expect(throws: LibrarySyncError.self) { try f.store(db, share: original) }
    try db.setShareRecipient(f.owner)
    var wrong = f.target(original)
    wrong.canonicalURL = "https://example.org/story?edition=1"
    let badURL = wrong
    #expect(throws: LibrarySyncError.self) { try f.store(db, share: original, target: badURL) }
    var edit = f.pending
    edit.note = "Keep me"
    edit.isFavorite = true
    _ = try db.captureSharedImport(edit, expected: f.owner, openingFor: f.owner)
    let revised = try #require(try db.sharedImport(key: f.nonce, recipient: f.owner))
    #expect(revised.capturedHTML == f.html)
    #expect(throws: LibrarySyncError.self) { try f.store(db, share: original) }
    try f.store(db, share: revised)
    let saved = try #require(try db.fetchItem(id: "local-save"))
    #expect(saved.isFavorite && saved.note == "Keep me")
    #expect(try db.fetchPendingImports().isEmpty)
    let replay = try db.captureSharedImport(edit, expected: f.owner, openingFor: f.owner)
    #expect(replay == nil)
    #expect(throws: LibrarySyncError.self) { try f.store(db, share: revised) }
}

@Test("A failed guest transaction retains its exact pending DOM; retry never joins signed upload")
func guestShareTransactionRollback() async throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    let share = try f.prepare(db, owner: f.guest, html: f.html)
    try await db.dbWriter.write { connection in
        try connection.execute(sql: """
            CREATE TRIGGER interrupt_share BEFORE INSERT ON local_library_items
            BEGIN SELECT RAISE(ABORT, 'save unavailable'); END
            """)
    }
    #expect(throws: (any Error).self) { try f.store(db, share: share) }
    #expect(try db.fetchItem(id: "local-save") == nil)
    #expect(try db.sharedImport(key: f.nonce, recipient: f.guest) == share)
    try await db.dbWriter.write { connection in try connection.execute(sql: "DROP TRIGGER interrupt_share") }
    try f.store(db, share: share)
    let row = try #require(try db.fetchItem(id: "local-save"))
    #expect(row.readOwnerKey == nil && row.savedVia == "authorized_web")
    try db.setShareRecipient(f.owner)
    let transport = ReplicaTransport([])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    _ = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    let requests = await transport.requests()
    #expect(requests.isEmpty)
    #expect(try db.fetchPendingImports().isEmpty)
}

@Test("Signed links survive interruption, stay scoped and map a single retry to the server save")
func signedShareReplayWithArchiveAndFavorite() async throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    _ = try f.prepare(db, owner: f.owner)
    var edit = f.pending
    edit.isFavorite = true
    edit.isArchived = true
    _ = try db.captureSharedImport(edit, expected: f.owner, openingFor: f.owner)
    let share = try #require(try db.sharedImport(key: f.nonce, recipient: f.owner))
    try f.store(db, share: share)
    let transport = ReplicaTransport([(503, "{}"), try f.response()])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    try db.setShareRecipient("another")
    _ = await engine.flushPendingImports(ownerKey: "another", pinned: pinned)
    _ = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    let wrong = await transport.requests()
    #expect(wrong.isEmpty)
    try db.setShareRecipient(f.owner)
    let initial = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    #expect(initial.succeeded.isEmpty)
    #expect(try db.fetchPendingImports().count == 1)
    let restored = OfflineImportSyncEngine(database: db, apiClient: client)
    let report = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    let target = ReplicaFixture().id
    #expect(report.resolvedShareIDs == ["local-save": target])
    let final = try #require(try db.fetchItem(id: target))
    #expect(final.isFavorite && final.state == "archive" && final.readOwnerKey == f.owner)
    #expect(try db.fetchItem(id: "local-save") == nil)
    #expect(try db.fetchPendingImports().isEmpty)
    let outbox = try await db.dbWriter.read { connection in try LibraryEdit.pending(connection, owner: f.owner) }
    #expect(outbox.count == 1)
    let requests = await transport.requests()
    #expect(requests.count == 2)
    for request in requests {
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == "ios-share-local-save")
        let payload = try #require(request.httpBody)
        let body = String(decoding: payload, as: UTF8.self)
        #expect(!body.contains("DeviceMarker") && !body.contains("capturedHTML") && !body.contains(f.owner))
    }
}

@Test("Only a new explicit decision retries one exhausted link, with the same operation")
func explicitShareRetryAfterFiveTransientFailures() async throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    try f.store(db, share: f.prepare(db, owner: f.owner))
    let transport = ReplicaTransport(Array(repeating: (503, "{}"), count: 6) + [try f.response()])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    for _ in 0..<5 {
        #expect(try engine.exhaustedShareRetries(owner: f.owner).isEmpty)
        _ = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    }
    let restored = OfflineImportSyncEngine(database: db, apiClient: client)
    let key = "ios-share-local-save"
    let held = try #require(try restored.exhaustedShareRetries(owner: f.owner)["local-save"])
    let automatic = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    #expect(automatic.skippedMaxRetriesKeys == [key])
    try db.setShareRecipient("other")
    #expect(try restored.exhaustedShareRetries(owner: f.owner).isEmpty)
    _ = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned, retryShare: held)
    try db.setShareRecipient(f.owner)
    _ = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned, retryShare: held, active: { false })
    #expect(await transport.requests().count == 5)
    let failed = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned, retryShare: held)
    #expect(failed.succeeded.isEmpty)
    let renewed = try #require(try restored.exhaustedShareRetries(owner: f.owner)["local-save"])
    #expect(renewed != held)
    _ = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned, retryShare: held)
    _ = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    #expect(await transport.requests().count == 6)
    let accepted = await restored.flushPendingImports(ownerKey: f.owner, pinned: pinned, retryShare: renewed)
    #expect(accepted.resolvedShareIDs == ["local-save": ReplicaFixture().id])
    #expect(try restored.exhaustedShareRetries(owner: f.owner).isEmpty)
    #expect(try db.fetchItem(id: "local-save") == nil)
    #expect(try db.fetchItem(id: ReplicaFixture().id)?.readOwnerKey == f.owner)
    #expect(try db.fetchPendingImports().isEmpty)
    let requests = await transport.requests()
    #expect(requests.count == 7)
    #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key") == key })
    let bodies = try requests.map { try JSONDecoder().decode(ImportContentRequest.self, from: #require($0.httpBody)) }
    #expect(bodies.allSatisfy { $0.url == f.url && $0.savedVia == .shareExtension })
}

@Test("An offline share edited locally cannot silently upload stale link metadata")
func shareLocalMutationStopsReplay() async throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    let share = try f.prepare(db, owner: f.owner)
    try f.store(db, share: share)
    var changed = try #require(try db.fetchItem(id: "local-save"))
    changed.note = "New private note"
    try db.upsert(changed)
    let transport = ReplicaTransport([])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let report = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    #expect(report.deferredKeys.count == 1)
    let requests = await transport.requests()
    #expect(requests.isEmpty)
    #expect(try db.fetchPendingImports().count == 1)
    let saved = try #require(try db.fetchItem(id: "local-save"))
    #expect(saved.note == changed.note)
}

@Test("A code-only changed-origin response cannot discard or repeatedly transmit a deferred Share save")
func shareOriginalDestinationChanged() async throws {
    let db = try ReaderPodDatabase.inMemory()
    let f = ShareFixture()
    let capture = try f.prepare(db, owner: f.owner)
    try f.store(db, share: capture)
    let transport = ReplicaTransport([
        (503, #"{"code":"import_origin_unverified"}"#),
        (409, #"{"code":"import_origin_changed"}"#)
    ])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let key = "ios-share-local-save"
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let transient = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    #expect(transient.deferredKeys == [key])
    let result = await engine.flushPendingImports(ownerKey: f.owner, pinned: pinned)
    #expect(result.permanentlyFailedKeys == [key])
    let pending = try #require(try db.fetchPendingImports().first)
    #expect(pending.idempotencyKey == key && pending.lastError == "import_origin_changed")
    let restarted = OfflineImportSyncEngine(database: db, apiClient: client)
    _ = await restarted.flushPendingImports(maxRetries: 50, ownerKey: f.owner, pinned: pinned)
    let requests = await transport.requests()
    #expect(requests.count == 2)
    for request in requests { #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == key) }
    let local = try #require(try db.fetchItem(id: "local-save"))
    #expect(local.canonicalURL == f.url && local.readOwnerKey == f.owner)
    #expect(local.cachedContentText == "DeviceMarker")
}

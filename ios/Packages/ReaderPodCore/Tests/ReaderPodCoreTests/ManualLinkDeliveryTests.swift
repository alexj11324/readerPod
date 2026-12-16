import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

private struct ManualFixture: Sendable {
    let account = ReplicaFixture().owner
    let id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01"
    let articleID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa02"
    let url = "https://example.org/source?edition=2"
    let canonical = "https://example.org/verified?edition=2"
    var key: String { "ios-save-" + id }

    var item: LocalLibraryRecord {
        var row = LocalLibraryRecord(
            id: id, articleID: articleID, canonicalURL: url, title: "Local link", queueOrder: -42,
            note: "first private draft", readOwnerKey: account, savedVia: "manual", importStatus: "queued",
            cachedContentText: "placeholder must not be searchable"
        )
        row.tags = ["Reading"]
        return row
    }

    func prepare(_ db: ReaderPodDatabase) throws {
        try db.setShareRecipient(account)
        try LibraryStore(database: db).queueManualLink(item)
    }

    func result(url: String? = nil, note: String = "", savedVia: SavedVia = .manual) -> LibraryItemDTO {
        let f = ReplicaFixture()
        return LibraryItemDTO(
            id: f.id, articleID: f.article, state: .queue, tags: ["Peer"], note: note,
            readCompleted: false, readRevision: 0, savedVia: savedVia,
            article: ArticleSummaryDTO(id: f.article, sourceType: .web, canonicalURL: url ?? self.url,
                                       sourceDomain: "example.org", title: "Cloud")
        )
    }

    func proof(
        key: String? = nil, operation: String = "manual", time: Date = Date(),
        source: String? = nil, target: String? = nil, edition: Int = 1,
        saveID: String = ReplicaFixture().id, article: String = ReplicaFixture().article,
        version: Int = 1, duration: Double = 300
    ) -> ImportReceiptDTO {
        ImportReceiptDTO(
            version: version, submittedURLDigest: LocatorBuilder.sha256Hex(source ?? url),
            canonicalURLDigest: LocatorBuilder.sha256Hex(target ?? canonical),
            idempotencyKeyDigest: LocatorBuilder.sha256Hex(key ?? self.key), libraryItemID: saveID,
            articleID: article, contentVersion: edition, operation: operation, issuedAt: time,
            expiresAt: time.addingTimeInterval(duration)
        )
    }

    func response(_ item: LibraryItemDTO, proof: ImportReceiptDTO? = nil) throws -> (Int, String) {
        let data = try ReaderPodAPIClient.makeEncoder().encode(
            ImportResponseDTO(deduplicated: true, libraryItem: item, importReceipt: proof)
        )
        return (200, String(decoding: data, as: UTF8.self))
    }
}

@Test("A manual save commits its scoped metadata and operation together, never adopts a guest or duplicate")
func manualLinkAtomicCapture() throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    let store = LibraryStore(database: db)
    try db.setShareRecipient("guest-v1")
    #expect(throws: (any Error).self) { try store.queueManualLink(f.item) }
    try db.setShareRecipient(f.account)
    try db.dbWriter.write { sql in
        try sql.execute(sql: """
        CREATE TRIGGER fail_import BEFORE INSERT ON pending_import_queue
        BEGIN SELECT RAISE(ABORT,'synthetic full disk'); END
        """)
    }
    #expect(throws: (any Error).self) { try store.queueManualLink(f.item) }
    #expect(try db.fetchItem(id: f.id) == nil)
    #expect(try db.fetchPendingImports().isEmpty)
    try db.dbWriter.write { sql in try sql.execute(sql: "DROP TRIGGER fail_import") }
    try store.queueManualLink(f.item, xSaveMode: .linkedArticle)
    let stored = try #require(try db.fetchItem(id: f.id))
    #expect(stored.cachedContentText.isEmpty && stored.note == f.item.note)
    let op = try #require(try db.fetchPendingImports().first)
    #expect(op.shareItemID == f.id && op.shareArticleID == f.articleID && op.ownerKey == f.account)
    #expect(op.note.isEmpty && op.tags.isEmpty && op.xSaveMode == "linked_article")
    var other = f.item
    other.id = UUID().uuidString
    let duplicate = other
    #expect(throws: (any Error).self) { try store.queueManualLink(duplicate) }
    #expect(try db.fetchPendingImports().count == 1)
}

@Test("Lost response survives restart with one key; only same-owner retry moves current edits")
func manualLinkLostReplyRestart() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let transport = ReplicaTransport([(503, "{}"), try f.response(f.result())])
    let client = try ReplicaFixture().client(transport)
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let first = await engine.flushPendingImports(ownerKey: f.account, pinned: pin, manualItemID: f.id)
    #expect(first.deferredKeys == [f.key])
    try await db.dbWriter.write { sql in
        var draft = try #require(try LocalLibraryRecord.fetchOne(sql, key: f.id))
        draft.note = "second private draft"
        draft.tags = ["Current"]
        draft.isPinned = true
        draft.isFavorite = true
        try draft.update(sql)
    }
    try db.setShareRecipient("someone-else")
    let restored = OfflineImportSyncEngine(database: db, apiClient: client)
    _ = await restored.flushPendingImports(ownerKey: f.account, pinned: pin)
    _ = await restored.flushPendingImports(ownerKey: "someone-else", pinned: pin, manualItemID: f.id)
    let initial = await transport.requests()
    #expect(initial.count == 1)
    try db.setShareRecipient(f.account)
    let report = await restored.flushPendingImports(ownerKey: f.account, pinned: pin)
    #expect(report.resolvedShareIDs[f.id] == ReplicaFixture().id)
    let accepted = try #require(try db.fetchItem(id: ReplicaFixture().id))
    #expect(accepted.isPinned && accepted.isFavorite && accepted.note == "second private draft")
    #expect(Set(accepted.tags) == Set(["peer", "current"]))
    #expect(try db.fetchItem(id: f.id) == nil)
    #expect(try db.fetchPendingImports().isEmpty)
    let edits = try await db.dbWriter.read { sql in try LibraryEdit.pending(sql, owner: f.account) }
    #expect(edits.count == 2)
    #expect(edits.filter(\.isNote).count == 1)
    _ = await restored.flushPendingImports(ownerKey: f.account, pinned: pin)
    let requests = await transport.requests()
    #expect(requests.count == 2)
    for request in requests {
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == f.key)
        let data = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["saved_via"] as? String == "manual")
        #expect(json["url"] as? String == f.url)
        #expect(json["note"] == nil && json["tags"] == nil && json["ownerKey"] == nil)
    }
}

@Test("Verified redirect can remap IDs, never overwrite a peer note; stale and mismatched bindings fail closed")
func manualLinkRedirectProof() async throws {
    let f = ManualFixture()
    let result = f.result(url: f.canonical, note: "independent peer")
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let pending = try #require(try db.fetchPendingImports().first)
    let now = Date()
    let invalid = [
        f.proof(key: "different-key"), f.proof(operation: "share_extension"),
        f.proof(time: now.addingTimeInterval(-301)), f.proof(time: now.addingTimeInterval(61)),
        f.proof(source: f.canonical), f.proof(target: f.url), f.proof(edition: 2),
        f.proof(saveID: f.id), f.proof(article: f.articleID), f.proof(version: 0), f.proof(duration: 901)
    ]
    for bad in invalid { #expect(!bad.matches(pending, result, now: now)) }
    let transport = ReplicaTransport([try f.response(result, proof: f.proof(time: now))])
    let client = try ReplicaFixture().client(transport)
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let accepted = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
    #expect(accepted.succeeded.count == 1)
    let target = try #require(try db.fetchItem(id: result.id))
    #expect(target.canonicalURL == f.canonical && target.note == f.item.note && target.otherNote == "independent peer")
    let edits = try await db.dbWriter.read { sql in try LibraryEdit.pending(sql, owner: f.account) }
    #expect(edits.filter(\.isNote).isEmpty)
}

@Test("No redirect proof or permanent rejection: retain local draft without periodic replay")
func manualLinkUnverifiedReceipt() async throws {
    let f = ManualFixture()
    let rejected: [(Int, String)] = [
        try f.response(f.result(url: f.canonical)), (422, "{}"),
        try f.response(f.result(), proof: f.proof(key: "wrong-key", target: f.url))
    ]
    for response in rejected {
        let db = try ReaderPodDatabase.inMemory()
        try f.prepare(db)
        let transport = ReplicaTransport([response])
        let client = try ReplicaFixture().client(transport)
        let pin = try await client.authorizedSnapshot()
        let engine = OfflineImportSyncEngine(database: db, apiClient: client)
        _ = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
        let pending = try #require(try db.fetchPendingImports().first)
        #expect(pending.retryCount == 5)
        let store = LibraryStore(database: db)
        #expect(try !store.retryManualLink(itemID: f.id, owner: f.account))
        _ = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
        let requests = await transport.requests()
        #expect(requests.count == 1)
        let local = try #require(try db.fetchItem(id: f.id))
        #expect(local.note == f.item.note && local.readOwnerKey == f.account)
        #expect(try db.fetchItem(id: ReplicaFixture().id) == nil)
    }
}

@Test("Failure between authoritative upsert and ACK rolls back; an explicit retry reuses the key")
func manualLinkTransactionReplay() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    try await db.dbWriter.write { sql in
        try sql.execute(sql: """
        CREATE TRIGGER fail_ack BEFORE DELETE ON pending_import_queue
        BEGIN SELECT RAISE(ABORT, 'synthetic ACK interruption'); END
        """)
    }
    let response = try f.response(f.result())
    let transport = ReplicaTransport([response, response])
    let client = try ReplicaFixture().client(transport)
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let failure = await engine.flushPendingImports(maxRetries: 1, ownerKey: f.account, pinned: pin)
    #expect(failure.succeeded.isEmpty && failure.deferredKeys == [f.key])
    #expect(try db.fetchItem(id: f.id) != nil)
    #expect(try db.fetchItem(id: ReplicaFixture().id) == nil)
    let edits = try await db.dbWriter.read { sql in try LibraryEdit.pending(sql, owner: f.account) }
    #expect(edits.isEmpty)
    try await db.dbWriter.write { sql in try sql.execute(sql: "DROP TRIGGER fail_ack") }
    let store = LibraryStore(database: db)
    #expect(try store.retryManualLink(itemID: f.id, owner: f.account))
    let result = await engine.flushPendingImports(maxRetries: 1, ownerKey: f.account, pinned: pin)
    #expect(result.succeeded.count == 1)
    #expect(try db.fetchPendingImports().isEmpty)
    let attempts = await transport.requests()
    #expect(attempts.map { $0.value(forHTTPHeaderField: "Idempotency-Key") ?? "" } == [f.key, f.key])
}

private actor ManualTransport: HTTPTransport {
    let responseByKey: [String: String]
    let switchRecipient: ReaderPodDatabase?
    private var seen: [String] = []

    init(_ responses: [String: String], switching db: ReaderPodDatabase? = nil) {
        responseByKey = responses
        switchRecipient = db
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let key = request.value(forHTTPHeaderField: "Idempotency-Key"),
              let body = responseByKey[key], let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { throw LibrarySyncError.invalidPage }
        seen.append(key)
        if let switchRecipient { try switchRecipient.setShareRecipient("new-owner") }
        await Task.yield()
        return (Data(body.utf8), response)
    }

    func calls() -> [String] { seen }
}

@Test("Ownership can change between network completion and SQLite commit; no adoption or conflict then")
func manualLinkRevocationAtReceipt() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let transport = ManualTransport([f.key: try f.response(f.result()).1], switching: db)
    let base = try #require(URL(string: "https://unit.invalid/v1"))
    let client = ReaderPodAPIClient(
        baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport
    )
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let report = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
    #expect(report.succeeded.isEmpty)
    let pending = try #require(try db.fetchPendingImports().first)
    #expect(pending.lastError == nil && pending.retryCount == 0 && pending.ownerKey == f.account)
    #expect(try db.fetchItem(id: ReplicaFixture().id) == nil)
    #expect(try db.fetchItem(id: f.id) != nil)
}

@Test("Overlapping manual saves do not drop the second link while a prior flush awaits its receipt")
func manualLinkConcurrentJobs() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let replica = ReplicaFixture()
    let secondID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb01"
    let secondKey = "ios-save-" + secondID
    var second = f.item
    second.id = secondID
    second.articleID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb02"
    second.canonicalURL = f.canonical
    try LibraryStore(database: db).queueManualLink(second)
    let receipt = LibraryItemDTO(
        id: replica.other, articleID: replica.otherArticle, state: .queue, readCompleted: false,
        readRevision: 0, savedVia: .manual,
        article: ArticleSummaryDTO(id: replica.otherArticle, sourceType: .web,
                                   canonicalURL: f.canonical, sourceDomain: "example.org", title: "Second")
    )
    let transport = ManualTransport([f.key: try f.response(f.result()).1, secondKey: try f.response(receipt).1])
    let base = try #require(URL(string: "https://unit.invalid/v1"))
    let client = ReaderPodAPIClient(
        baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport
    )
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    async let a = engine.flushPendingImports(ownerKey: f.account, pinned: pin, manualItemID: f.id)
    async let b = engine.flushPendingImports(ownerKey: f.account, pinned: pin, manualItemID: secondID)
    let (left, right) = await (a,b)
    #expect(left.resolvedShareIDs[f.id] == replica.id && right.resolvedShareIDs[secondID] == replica.other)
    #expect(try db.fetchPendingImports().isEmpty)
    let calls = await transport.calls()
    #expect(calls.sorted() == [f.key, secondKey].sorted())
}

@Test("Share Extension verified redirection is bound to its own operation and original URL")
func signedShareRedirectReceipt() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    let nonce = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
    try db.setShareRecipient(f.account)
    let source = PendingImportRecord(idempotencyKey: nonce, submittedURL: f.url)
    _ = try db.captureSharedImport(source, expected: nil, openingFor: f.account)
    let captured = try #require(try db.sharedImport(key: nonce, recipient: f.account))
    var item = f.item
    item.savedVia = "share_extension"
    item.note = ""
    item.tags = []
    try LibraryStore(database: db).cacheLibraryBody(for: item, blocks: [], transcript: [], consumingShare: captured)
    let proof = f.proof(key: "ios-share-" + f.id, operation: "share_extension")
    let reply = f.result(url: f.canonical, savedVia: .shareExtension)
    let transport = ReplicaTransport([try f.response(reply, proof: proof)])
    let client = try ReplicaFixture().client(transport)
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let report = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
    #expect(report.resolvedShareIDs[f.id] == reply.id)
    #expect(try db.fetchPendingImports().isEmpty)
    let remote = try #require(try db.fetchItem(id: reply.id))
    #expect(remote.canonicalURL == f.canonical && remote.readOwnerKey == f.account)
}

@Test("Cancel and undo a provisional save with its original key, but never a sibling or another owner")
func manualLinkCancelUndoRebindsOnlyThisLocalSave() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let store = LibraryStore(database: db)
    var sibling = LocalLibraryRecord(from: f.result())
    sibling.readOwnerKey = f.account
    try db.upsert(sibling)
    let draft = try #require(try db.fetchItem(id: f.id))
    let original = try #require(try db.fetchPendingImports().first)
    let undo = try store.deleteItem(id: f.id, enqueueDeletion: true, expected: draft)
    #expect(!undo.isEmpty)
    #expect(try db.fetchPendingImports().isEmpty)
    #expect(try db.fetchItem(id: f.id) == nil)
    #expect(try db.fetchItem(id: sibling.id) != nil)
    let pending = try await db.dbWriter.read { sql in try LibraryEdit.pending(sql, owner: f.account) }
    #expect(pending.isEmpty)
    let transport = ReplicaTransport([try f.response(f.result())])
    let client = try ReplicaFixture().client(transport)
    let pin = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    let report = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
    let beforeUndo = await transport.requests()
    #expect(beforeUndo.isEmpty && report.deferredKeys.isEmpty)
    try db.setShareRecipient("new-owner")
    let wrong = try store.restoreLocalChange(field: .deletion, before: [draft], applied: [:], cancelledLinks: undo)
    #expect(wrong.isEmpty)
    #expect(try db.fetchPendingImports().isEmpty)
    try db.setShareRecipient(f.account)
    let restored = try store.restoreLocalChange(field: .deletion, before: [draft], applied: [:], cancelledLinks: undo)
    #expect(restored == Set([draft.id]))
    #expect(try db.fetchPendingImports() == [original])
    let accepted = await engine.flushPendingImports(ownerKey: f.account, pinned: pin)
    #expect(accepted.resolvedShareIDs[f.id] == sibling.id)
    let attempts = await transport.requests()
    #expect(attempts.count == 1)
}

@Test("Bulk Delete rolls back all cancelled operations on error; undo cannot overwrite a new link")
func manualLinkCancelBulkRollback() throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let store = LibraryStore(database: db)
    let a = try #require(try db.fetchItem(id: f.id))
    var other = f.item
    other.id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb01"
    other.articleID = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb02"
    other.canonicalURL = f.canonical
    try store.queueManualLink(other)
    let b = try #require(try db.fetchItem(id: other.id))
    try db.dbWriter.write { sql in
        try sql.execute(sql: """
        CREATE TRIGGER cancel_block BEFORE DELETE ON local_library_items
        WHEN old.id='bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb01'
        BEGIN SELECT RAISE(ABORT, 'user-visible deletion must be atomic'); END
        """)
    }
    #expect(throws: (any Error).self) {
        try store.performBulkAction(.delete, itemIDs: [a.id, b.id], expected: [a, b])
    }
    #expect(try db.fetchPendingImports().count == 2)
    #expect(try db.fetchItem(id: a.id) == a)
    #expect(try db.fetchItem(id: b.id) == b)
    try db.dbWriter.write { sql in try sql.execute(sql: "DROP TRIGGER cancel_block") }
    let result = try store.performBulkAction(.delete, itemIDs: [a.id, b.id], expected: [a, b])
    #expect(try db.fetchPendingImports().isEmpty)
    try store.undo(result.undoSnapshot)
    #expect(try db.fetchPendingImports().count == 2)
    let token = try store.deleteItem(id: a.id, enqueueDeletion: true, expected: a)
    var replacement = f.item
    replacement.id = UUID().uuidString
    replacement.articleID = UUID().uuidString
    try store.queueManualLink(replacement)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.restoreLocalChange(field: .deletion, before: [a], applied: [:], cancelledLinks: token)
    }
    #expect(try db.fetchItem(id: a.id) == nil)
    #expect(try db.fetchItem(id: replacement.id) != nil)
    #expect(try db.fetchPendingImports().count == 2)
}

@Test("A cancelled in-flight receipt cannot recreate a link or enqueue deletion of a remote save")
func manualLinkCancelDuringTransport() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let draft = try #require(try db.fetchItem(id: f.id))
    let reply = try f.response(f.result())
    let transport = CancellingLinkTransport(db: db, before: draft, reply: reply.1)
    let base = try #require(URL(string: "https://unit.invalid/v1"))
    let client = ReaderPodAPIClient(
        baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport
    )
    let pin = try await client.authorizedSnapshot()
    let report = await OfflineImportSyncEngine(database: db, apiClient: client)
        .flushPendingImports(ownerKey: f.account, pinned: pin)
    #expect(report.deferredKeys.isEmpty && report.succeeded.isEmpty)
    #expect(try db.fetchPendingImports().isEmpty)
    #expect(try db.fetchItem(id: f.id) == nil)
    #expect(try db.fetchItem(id: ReplicaFixture().id) == nil)
    let pending = try await db.dbWriter.read { sql in try LibraryEdit.pending(sql, owner: f.account) }
    #expect(pending.isEmpty)
}

private struct CancellingLinkTransport: HTTPTransport {
    let db: ReaderPodDatabase
    let before: LocalLibraryRecord
    let reply: String

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: nil, headerFields: nil
        ) else { throw LibrarySyncError.invalidPage }
        try LibraryStore(database: db).deleteItem(id: before.id, enqueueDeletion: true, expected: before)
        return (Data(reply.utf8), response)
    }
}

@Test("J9 transient verification keeps the original key; a confirmed changed origin keeps the local draft only")
func manualOriginalDestinationChanged() async throws {
    let f = ManualFixture()
    let db = try ReaderPodDatabase.inMemory()
    try f.prepare(db)
    let transport = ReplicaTransport([
        (503, #"{"code":"import_origin_unverified","message":"Unavailable"}"#),
        (409, #"{"code":"other","message":"import_origin_changed"}"#),
        (409, #"{"code":"import_origin_changed","message":"Changed"}"#)
    ])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let engine = OfflineImportSyncEngine(database: db, apiClient: client)
    for _ in 0..<2 {
        let deferred = await engine.flushPendingImports(ownerKey: f.account, pinned: pinned)
        #expect(deferred.deferredKeys == [f.key])
        #expect(deferred.permanentlyFailedKeys.isEmpty)
    }
    let result = await engine.flushPendingImports(ownerKey: f.account, pinned: pinned)
    #expect(result.permanentlyFailedKeys == [f.key])
    let pending = try #require(try db.fetchPendingImports().first)
    #expect(pending.idempotencyKey == f.key && pending.lastError == "import_origin_changed")
    let store = LibraryStore(database: db)
    #expect(try !store.retryManualLink(itemID: f.id, owner: f.account))
    let restarted = OfflineImportSyncEngine(database: db, apiClient: client)
    let after = await restarted.flushPendingImports(maxRetries: 20, ownerKey: f.account, pinned: pinned)
    #expect(after.succeeded.isEmpty && after.skippedMaxRetriesKeys.isEmpty && after.deferredKeys.isEmpty)
    let requests = await transport.requests()
    #expect(requests.count == 3)
    for request in requests { #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == f.key) }
    let local = try #require(try db.fetchItem(id: f.id))
    #expect(local.note == f.item.note && local.canonicalURL == f.url && local.readOwnerKey == f.account)
}

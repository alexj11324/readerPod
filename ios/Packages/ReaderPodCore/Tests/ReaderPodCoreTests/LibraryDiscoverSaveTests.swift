import Foundation
import Testing
@testable import ReaderPodCore

private extension ReplicaFixture {
    var publicURL: String { "https://example.org/Story?id=1" }
    func capture() -> LocalLibraryRecord {
        LocalLibraryRecord(
            id: "discover-pending-" + UUID().uuidString.lowercased(), articleID: article,
            canonicalURL: publicURL, title: "Public story", queueOrder: 50,
            tagsText: "Technology", readOwnerKey: owner, bodyCompleteness: "full"
        )
    }

    func publicSave(
        story: String? = nil, state: LibraryState = .queue, access: AccessState = .publicFull,
        note: String = "", revision: Int = 0, read: Bool = false, via: SavedVia = .manual
    ) -> LibraryItemDTO {
        let aid = story ?? article
        return LibraryItemDTO(
            id: id, articleID: aid, state: state, queueOrder: 50, tags: ["Reader"],
            note: note, progressRatio: read ? 1 : 0, readCompleted: read, readRevision: revision,
            savedVia: via, savedAt: Date(timeIntervalSince1970: 1234),
            article: ArticleSummaryDTO(id: aid, sourceType: .web, canonicalURL: publicURL,
                                       sourceDomain: "example.org", title: "Story", accessState: access)
        )
    }

    func receipt(_ dto: LibraryItemDTO, reused: Bool = false) throws -> (Int, String) {
        let value = ImportResponseDTO(deduplicated: reused, libraryItem: dto)
        let body = try libraryWireEncoder().encode(value)
        return (reused ? 200 : 201, String(decoding: body, as: UTF8.self))
    }
}

@Test func signedDiscoverOfflineSaveWaitsForItsVisitAndUsesOneIdempotencyKeyAcrossRetry() async throws {
    let f = ReplicaFixture(), store = try f.store()
    var local = f.capture()
    // infra/workers/discover.ts stableArticleId("https://example.org/Story?id=1").
    local.articleID = "412574f4-cfd4-45eb-8ef1-a11f2c5dfc67"
    let remote = f.publicSave()
    var empty = f.base()
    empty.capabilities.insert("discover_save_v1")
    empty.items = [:]
    _ = try store.commitLibrary(empty, owner: f.owner, deviceID: f.device, replacing: nil)
    let event = try #require(ReadingIntent(ownerKey: f.owner, canonicalURL: f.publicURL, duration: 32))
    try store.enqueueReading([event])
    try store.stageDiscoverSave(local, owner: f.owner)
    #expect(try store.hasPendingLibraryChanges(owner: f.owner))
    #expect(try store.fetchItem(id: local.id)?.readRevision == nil)
    let capture = ReplicaTransport([
        (202, """
        {"accepted":true,"event_type":"valid_read","session_id":"\(event.id)"}
        """), (503, "{}"), try f.receipt(remote, reused: true),
        f.snapshot("library_item", rows: try f.row(remote), cursor: 9),
        f.snapshot("highlight", cursor: 9), f.snapshot("note", cursor: 9), f.pull(9)
    ])
    let client = try f.client(capture)
    func send() async throws -> LibraryDelivery {
        try await store.deliverLibraryEdits(client: client, owner: f.owner, deviceID: f.device,
                                             replica: empty, holdingDeletes: [], isCurrent: { true })
    }
    let pending = try await send()
    #expect(!pending.requiresPull)
    let beforeVisit = await capture.requests()
    #expect(beforeVisit.isEmpty)
    try await client.submitReading(event, deviceID: f.device, isCurrent: { true })
    _ = try store.acceptReading(event)
    let failed = try await send()
    #expect(failed.hasDeferredSaves && !failed.requiresPull)
    try store.database.setShareRecipient("other-owner")
    do {
        _ = try await send()
        Issue.record("A stale principal must not dispatch an offline capture")
    } catch LibrarySyncError.staleCommit {}
    try store.database.setShareRecipient(f.owner)
    let success = try await send()
    #expect(success.requiresPull && !success.hasDeferredSaves)
    #expect(try store.fetchItem(id: f.id) == nil) // HTTP success is not enough.
    let pulled = try await LibraryPullSession().restore(
        client: client, owner: f.owner, epoch: UUID(), deviceID: f.device,
        from: empty, forceInventory: true, isCurrent: { true }
    )
    let projection = try store.commitLibrary(
        pulled, owner: f.owner, deviceID: f.device, replacing: empty, delivery: success
    )
    let save = try #require(try store.fetchItem(id: f.id))
    #expect(save.libraryState == .queue && save.articleID == f.article)
    #expect(save.readRevision == 0 && !save.isCompleted)
    #expect(projection.discoverBindings[local.id]?.itemID == f.id)
    #expect(projection.discoverBindings[local.id]?.provisionalArticleID == local.articleID)
    #expect(projection.discoverBindings[local.id]?.articleID != local.articleID)
    #expect(try store.fetchItem(id: local.id) == nil)
    let freshStore = LibraryStore(database: store.database)
    let reloaded = try #require(try freshStore.libraryReplica(owner: f.owner))
    #expect(reloaded.discoverBindings?[local.id]?.articleID == f.article)
    #expect(try !freshStore.hasPendingLibraryChanges(owner: f.owner))
    #expect(throws: LibrarySyncError.staleCommit) { try freshStore.upsert(local) }
    let calls = await capture.requests()
    let paths = calls.compactMap { $0.url?.path }
    #expect(Array(paths.prefix(3)) == ["/v1/discover/reading-events", "/v1/library/imports", "/v1/library/imports"])
    #expect(!paths.contains("/v1/sync/push"))
    for request in calls.dropFirst().prefix(2) {
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == local.id)
        let bytes = try #require(request.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(Set(body.keys) == Set(["url", "saved_via", "from_discover"]))
        #expect(body["url"] as? String == f.publicURL)
        #expect(body["saved_via"] as? String == "manual")
        #expect(body["from_discover"] as? Bool == true)
    }
    let ordinary = try JSONEncoder().encode(ImportContentRequest(url: f.publicURL))
    let fields = try #require(try JSONSerialization.jsonObject(with: ordinary) as? [String: String])
    #expect(fields == ["url": f.publicURL, "saved_via": "manual"])
}

@Test func signedDiscoverReusesArchiveWithoutClobberingReadStateAndKeepsOtherLocalCopies() async throws {
    let f = ReplicaFixture(), store = try f.store()
    let local = f.capture()
    let remote = f.publicSave(state: .archive, note: "Peer draft", revision: 4, read: true)
    var initial = f.base(remote)
    initial.capabilities.insert("discover_save_v1")
    _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
    var independent = f.capture()
    independent.id = f.other
    independent.articleID = f.otherArticle
    independent.note = "A different save"
    try store.upsert(independent)
    try store.stageDiscoverSave(local, owner: f.owner)
    let capture = ReplicaTransport([try f.receipt(remote, reused: true)])
    let delivery = try await store.deliverLibraryEdits(
        client: f.client(capture), owner: f.owner, deviceID: f.device,
        replica: initial, holdingDeletes: [], isCurrent: { true }
    )
    let next = f.base(remote)
    let projection = try store.commitLibrary(next, owner: f.owner, deviceID: f.device,
                                             replacing: initial, delivery: delivery)
    let target = try #require(try store.fetchItem(id: f.id))
    #expect(target.libraryState == .queue && target.note == "Peer draft")
    #expect(target.isCompleted && target.readRevision == 4 && target.progressRatio == 1)
    #expect(target.tags == ["reader"])
    #expect(try store.fetchItem(id: f.other)?.note == "A different save")
    #expect(projection.hasSaveEdits)
    let remaining = try await store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    #expect(remaining.count == 1)
    let edit = try #require(remaining.first)
    #expect(edit.itemID == f.id && edit.mutation.payload == ["state": .string("queue")])
}

@Test func signedDiscoverRejectsWrongArticleAndPrivateReceiptsAndRollsBackAnInterruptedRekey() async throws {
    let f = ReplicaFixture(), store = try f.store()
    var local = f.capture()
    local.note = "Offline draft"
    try store.stageDiscoverSave(local, owner: f.owner)
    let target = f.publicSave()
    var snapshot = f.base(target)
    snapshot.capabilities.insert("discover_save_v1")
    let capture = ReplicaTransport([
        try f.receipt(f.publicSave(story: f.otherArticle)),
        try f.receipt(f.publicSave(access: .authorizedFull, via: .authorizedWeb)),
        try f.receipt(target)
    ])
    func send() async throws -> LibraryDelivery {
        try await store.deliverLibraryEdits(client: f.client(capture), owner: f.owner, deviceID: f.device,
                                             replica: snapshot, holdingDeletes: [], isCurrent: { true })
    }
    for _ in 0..<2 {
        let response = try await send()
        #expect(response.hasDeferredSaves && response.discoverReceipts.isEmpty)
    }
    let response = try await send()
    try await store.database.dbWriter.write { db in
        try db.execute(sql: """
            CREATE TRIGGER reject_rekey BEFORE DELETE ON library_delivery
            WHEN old.plane='discoverSave' BEGIN SELECT RAISE(ABORT, 'synthetic interruption'); END
            """)
    }
    #expect(throws: (any Error).self) {
        try store.commitLibrary(snapshot, owner: f.owner, deviceID: f.device, replacing: nil, delivery: response)
    }
    #expect(try store.fetchItem(id: local.id)?.note == "Offline draft")
    #expect(try store.fetchItem(id: f.id) == nil)
    #expect(try store.libraryReplica(owner: f.owner) == nil)
    try await store.database.dbWriter.write { db in try db.execute(sql: "DROP TRIGGER reject_rekey") }
    _ = try store.commitLibrary(snapshot, owner: f.owner, deviceID: f.device, replacing: nil, delivery: response)
    #expect(try store.fetchItem(id: f.id)?.note == "Offline draft")
    #expect(try store.fetchItem(id: local.id) == nil)
}

@Test func publicBodyAndFTSRequireNewHydrationAfterEveryAccessDowngrade() throws {
    let f = ReplicaFixture()
    for access in [AccessState.metadataOnly, .fetchFailed, .unsupportedFormat] {
        let store = try f.store()
        let initial = f.base(f.publicSave(note: "My note", revision: 2, read: true))
        _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
        var record = try #require(try store.fetchItem(id: f.id))
        record.bodyCompleteness = "full"
        let block = ContentBlock(locatorID: "P1", position: 0, blockType: "paragraph", plainText: "RareCedar")
        let transcript = TranscriptSegment(locatorID: "S1", startMS: 0, endMS: 100, text: "RareEcho")
        try store.cacheLibraryBody(for: record, blocks: [block], transcript: [transcript])
        #expect(try store.searchOffline(query: "Rare", owner: f.owner).map(\.id) == [f.id])
        let revoked = f.base(f.publicSave(access: access, note: "My note", revision: 2, read: true))
        _ = try store.commitLibrary(revoked, owner: f.owner, deviceID: f.device, replacing: initial)
        let hidden = try #require(try store.fetchItem(id: f.id))
        #expect(hidden.bodyCompleteness == "empty" && hidden.note == "My note" && hidden.isCompleted)
        #expect(try store.cachedLibraryBodies(for: [record], owner: f.owner, includeMarkdown: true).isEmpty)
        #expect(try store.searchOffline(query: "Rare", owner: f.owner).isEmpty)
        #expect(try store.searchOffline(query: "My note", owner: f.owner).map(\.id) == [f.id])
        let restored = f.base(f.publicSave(note: "My note", revision: 2, read: true))
        _ = try store.commitLibrary(restored, owner: f.owner, deviceID: f.device, replacing: revoked)
        #expect(try store.searchOffline(query: "Rare", owner: f.owner).isEmpty)
        #expect(try store.fetchContentBlocks(articleID: record.bodyStorageKey).isEmpty)
        try store.cacheLibraryBody(for: record, blocks: [block], transcript: [transcript])
        #expect(try store.searchOffline(query: "RareEcho", owner: f.owner).map(\.id) == [f.id])
    }
}

@Test func discoverCatalogNeverFallsBackToManualAndRetriesOnlyWhenDueAcrossRestart() async throws {
    let f = ReplicaFixture(), store = try f.store(), local = f.capture()
    var empty = f.base()
    empty.items = [:]
    try store.stageDiscoverSave(local, owner: f.owner)
    let pending = (409, #"{"code":"discover_sync_pending","message":"Catalog not yet synchronized"}"#)
    let capture = ReplicaTransport([pending, pending, pending, try f.receipt(f.publicSave())])
    let client = try f.client(capture)
    let origin = Date(timeIntervalSince1970: 1_800_000_000)
    func send(_ offset: TimeInterval, manual: Bool = false) async throws -> LibraryDelivery {
        // Reconstruct between calls: budget must be stored in SQLite.
        try await LibraryStore(database: store.database).deliverDiscoverSaves(
            client: client, owner: f.owner, replica: empty, holdingDeletes: [], in: LibraryDelivery(),
            retryManually: manual, now: origin.addingTimeInterval(offset), isCurrent: { true }
        )
    }
    let unsupported = try await send(0, manual: true)
    #expect(unsupported.discoverServerUnsupported && unsupported.nextDiscoverRetry == nil)
    let initial = await capture.requests()
    #expect(initial.isEmpty)
    empty.capabilities.insert("discover_save_v1")
    let first = try await send(0)
    #expect(first.nextDiscoverRetry == origin.addingTimeInterval(15))
    let early = try await send(14)
    #expect(early.nextDiscoverRetry == first.nextDiscoverRetry)
    let second = try await send(15)
    #expect(second.nextDiscoverRetry == origin.addingTimeInterval(75))
    let third = try await send(75)
    #expect(third.nextDiscoverRetry == nil && third.discoverRetryRequired)
    try store.database.setShareRecipient("a-different-owner")
    do {
        _ = try await send(76, manual: true)
        Issue.record("An old retry may never send from a different account")
    } catch LibrarySyncError.staleCommit {}
    try store.database.setShareRecipient(f.owner)
    let delayed = try await send(100_000)
    #expect(delayed.nextDiscoverRetry == nil && delayed.discoverRetryRequired)
    let automatic = await capture.requests()
    #expect(automatic.count == 3)
    let approved = try await send(100_001, manual: true)
    #expect(approved.requiresPull && approved.discoverReceipts.count == 1)
    let observed = await capture.requests()
    #expect(observed.count == 4)
    for request in observed {
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == local.id)
    }
    #expect(try store.fetchItem(id: local.id) != nil)
}

@Test func withdrawnDiscoverCaptureRetainsNoteButNotStaleBodyEvenAfterLateWrite() async throws {
    let f = ReplicaFixture(), store = try f.store()
    var local = f.capture()
    local.note = "Private draft"
    try store.stageDiscoverSave(local, owner: f.owner)
    let block = ContentBlock(locatorID: "S1", position: 0, blockType: "paragraph", plainText: "RareCedar")
    try store.cacheLibraryBody(for: local, blocks: [block], transcript: [])
    #expect(try store.searchOffline(query: "Rare", owner: f.owner).map(\.id) == [local.id])
    var empty = f.base()
    empty.items = [:]
    empty.capabilities.insert("discover_save_v1")
    let capture = ReplicaTransport([(409, #"{"code":"discover_unavailable","message":"Withdrawn"}"#)])
    let client = try f.client(capture)
    let delivery = try await store.deliverLibraryEdits(client: client, owner: f.owner, deviceID: f.device,
                                                        replica: empty, holdingDeletes: [], isCurrent: { true })
    #expect(delivery.discoverUnavailable && !delivery.discoverRetryRequired && delivery.nextDiscoverRetry == nil)
    let projection = try store.commitLibrary(empty, owner: f.owner, deviceID: f.device, replacing: nil,
                                             delivery: delivery)
    #expect(projection.invalidated.contains(local.articleID))
    let saved = try #require(try store.fetchItem(id: local.id))
    #expect(saved.accessState == "metadata_only" && saved.note == "Private draft" && saved.cachedContentText.isEmpty)
    #expect(try store.fetchContentBlocks(articleID: local.bodyStorageKey).isEmpty)
    #expect(try store.searchOffline(query: "Rare", owner: f.owner).isEmpty)
    #expect(try store.searchOffline(query: "Private", owner: f.owner).map(\.id) == [local.id])
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cacheLibraryBody(for: local, blocks: [block], transcript: [])
    }
    #expect(throws: LibrarySyncError.staleCommit) { try store.upsert(local) }
    let later = try await store.deliverLibraryEdits(client: client, owner: f.owner, deviceID: f.device,
                                                     replica: empty, holdingDeletes: [], retryDiscoverSaves: true,
                                                     isCurrent: { true })
    #expect(later.discoverUnavailable && !later.discoverRetryRequired)
    let requests = await capture.requests()
    #expect(requests.count == 1)
}

private actor PublishedEditionTransport: HTTPTransport {
    let url: String
    let version: String?
    private var bodies: [Data] = []
    init(_ url: String, _ version: String?) {
        self.url = url
        self.version = version
    }
    func data(for request: URLRequest) throws -> (Data, URLResponse) {
        let endpoint = try #require(request.url)
        #expect(endpoint.path.hasSuffix("/extract"))
        bodies.append(try #require(request.httpBody))
        var headers = ["X-Discover-Reading": "verified", "Cache-Control": "private, no-store"]
        headers["X-ReaderPod-Discover-Edition"] = version
        let body = try JSONSerialization.data(withJSONObject: ["canonical_url": url, "access_state": "public_full"])
        return (body, try #require(HTTPURLResponse(url: endpoint, statusCode: 200, httpVersion: nil, headerFields: headers)))
    }
    func sent() -> [Data] { bodies }
}

@Test func pinFromListingMustMatchBodyReceiptAndNeverMintsItsOwnReading() async throws {
    let f = ReplicaFixture(), url = try #require(URL(string: f.publicURL))
    let v = String(repeating: "ef", count: 32)
    let different = String(repeating: "a1", count: 32)
    let base = try #require(URL(string: "https://service.example/v1"))
    func client(_ transport: PublishedEditionTransport) -> ReaderPodAPIClient {
        ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-a"), transport: transport)
    }
    for header: String? in [nil, different, v.uppercased(), String(v.dropLast()), v + "," + v] {
        let transport = PublishedEditionTransport(f.publicURL, header)
        await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) {
            _ = try await client(transport).publishedReadingReceipt(url: url, expectedEdition: v)
        }
    }
    let positive = PublishedEditionTransport(f.publicURL, v)
    await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) {
        _ = try await client(positive).publishedReadingReceipt(url: url, expectedEdition: v.uppercased())
    }
    let receipt = try await client(positive).publishedReadingReceipt(url: url, expectedEdition: v)
    let edition = try #require(receipt.edition)
    let bodies = await positive.sent()
    #expect(bodies.count == 1)
    let body = try JSONDecoder().decode([String: String].self, from: #require(bodies.first))
    #expect(body == ["context": "discover", "url": f.publicURL, "publication_version": v])
    #expect(edition.matches(f.publicURL))
    #expect(!edition.matches(f.publicURL + "&part=2"))
    let mismatched = ReadingIntent(ownerKey: f.owner, canonicalURL: f.publicURL + "&part=2",
                                   duration: 25, publicationEdition: edition)
    #expect(mismatched == nil)
    let legacy = try await client(PublishedEditionTransport(f.publicURL, nil)).publishedReadingReceipt(url: url)
    #expect(legacy.edition == nil)
}

@Test func verifiedVisitAndSaveRetainOriginalEditionAcrossRestartAndUnknownDelivery() async throws {
    let f = ReplicaFixture(), store = try f.store()
    let version = String(repeating: "cd", count: 32), prior = String(repeating: "ab", count: 32)
    let base = try #require(URL(string: "https://service.example/v1"))
    let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "synthetic-a"),
                                    transport: PublishedEditionTransport(f.publicURL, version))
    let url = try #require(URL(string: f.publicURL))
    let opened = try await client.publishedReadingReceipt(url: url)
    let edition = try #require(opened.edition)
    var empty = f.base()
    empty.capabilities.insert("discover_save_v1")
    empty.items = [:]
    _ = try store.commitLibrary(empty, owner: f.owner, deviceID: f.device, replacing: nil)
    let local = f.capture()
    let eligible = try #require(ReadingIntent(ownerKey: f.owner, canonicalURL: f.publicURL, duration: 32,
                                              publicationEdition: edition))
    try store.enqueueReading([eligible])
    try store.stageDiscoverSave(local, owner: f.owner, edition: edition)
    let restored = try #require(try store.pendingReading(owner: f.owner, after: 0).first?.1)
    #expect(restored.publicationEdition == edition && restored.id == eligible.id)
    func read(_ digest: String?) throws -> (Int, String) {
        var fields: [String: Any] = ["accepted": true, "session_id": restored.id, "event_type": "valid_read"]
        fields["publication_version"] = digest
        return (202, String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self))
    }
    func save(_ digest: String?, access: AccessState = .publicFull) throws -> (Int, String) {
        let result = ImportResponseDTO(deduplicated: false, libraryItem: f.publicSave(access: access),
                                       publicationVersion: digest)
        return (201, String(decoding: try libraryWireEncoder().encode(result), as: UTF8.self))
    }
    let transport = ReplicaTransport([
        try read(nil), try read(prior), try read(version),
        try save(nil), try save(prior), try save(version, access: .metadataOnly), try save(version)
    ])
    let signed = try f.client(transport)
    func send() async throws -> LibraryDelivery {
        try await store.deliverLibraryEdits(client: signed, owner: f.owner, deviceID: f.device,
                                            replica: empty, holdingDeletes: [], isCurrent: { true })
    }
    for _ in 0..<2 {
        do {
            try await signed.submitReading(restored, deviceID: f.device, isCurrent: { true })
            Issue.record("A body receipt cannot be downgraded or substituted")
        } catch ReaderPodAPIError.decodingFailed {}
        let pending = try await send()
        #expect(!pending.requiresPull)
    }
    try await signed.submitReading(restored, deviceID: f.device, isCurrent: { true })
    _ = try store.acceptReading(restored)
    for _ in 0..<3 {
        let pending = try await send()
        #expect(!pending.requiresPull && pending.hasDeferredSaves)
        #expect(try store.fetchItem(id: local.id)?.readRevision == nil)
    }
    let positive = try await send()
    #expect(positive.requiresPull && !positive.hasDeferredSaves)
    let requests = await transport.requests()
    #expect(requests.count == 7)
    for (index, request) in requests.enumerated() {
        let sent = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: sent) as? [String: Any])
        #expect(body["publication_version"] as? String == version)
        if index < 3 {
            #expect(body["session_id"] as? String == eligible.id)
            #expect(body["event_type"] as? String == "valid_read")
        } else {
            #expect(body["from_discover"] as? Bool == true)
            #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == local.id)
        }
    }
}

@Test func onlyAnExplicitStaleContinuationCanRestartRecentReading() async throws {
    let f = ReplicaFixture()
    for (status, body, next, changed): (Int, String, String?, Bool) in [
        (409, #"{"detail":"refresh_recent_history"}"#, "opaque", true),
        (409, #"{"detail":"refresh_recent_history"}"#, nil, false),
        (409, #"{"detail":"refresh_recent_history","reason":"expired"}"#, "opaque", false),
        (409, #"{"detail":"account_changed"}"#, "opaque", false),
        (401, #"{"detail":"refresh_recent_history"}"#, "opaque", false)
    ] {
        let transport = ReplicaTransport([(status, body)])
        do {
            _ = try await f.client(transport).recentReading(after: next)
            Issue.record("No error response should create an empty authorized page")
        } catch is RecentReadingWindowChanged { #expect(changed) }
        catch { #expect(!changed) }
        let requests = await transport.requests()
        #expect(requests.count == 1 && requests.first?.httpMethod == "GET")
    }
}

@Test func directCardSaveOnlyConditionsTheWriteAndWaitsForVerifiedInventory() async throws {
    let f = ReplicaFixture(), database = try f.store().database
    let store = LibraryStore(database: database), local = f.capture()
    let pin = String(repeating: "ab", count: 32), other = String(repeating: "cd", count: 32)
    for invalid in ["", pin.uppercased(), pin + "0", String(pin.dropLast()), String(repeating: "g", count: 64)] {
        #expect(DiscoverSaveCondition(source: f.publicURL, advertisedVersion: invalid) == nil)
    }
    for invalid in ["file:///tmp/example", "https://u:p@example.org/", f.publicURL + "#other"] {
        #expect(DiscoverSaveCondition(source: invalid, advertisedVersion: pin) == nil)
    }
    let mismatched = try #require(DiscoverSaveCondition(source: f.publicURL + "&x=1", advertisedVersion: pin))
    let condition = try #require(DiscoverSaveCondition(source: f.publicURL, advertisedVersion: pin))
    var empty = f.base()
    empty.capabilities.insert("discover_save_v1")
    empty.items = [:]
    _ = try store.commitLibrary(empty, owner: f.owner, deviceID: f.device, replacing: nil)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.stageDiscoverSave(local, owner: f.owner, cardCondition: mismatched)
    }
    try store.stageDiscoverSave(local, owner: f.owner, cardCondition: condition)
    let resumed = LibraryStore(database: database)
    #expect(try resumed.pendingReading(owner: f.owner, after: 0).isEmpty)
    func reply(_ digest: String?, access: AccessState = .publicFull) throws -> (Int, String) {
        let receipt = ImportResponseDTO(deduplicated: true, libraryItem: f.publicSave(access: access),
                                        publicationVersion: digest)
        return (200, String(decoding: try libraryWireEncoder().encode(receipt), as: UTF8.self))
    }
    let remote = f.publicSave()
    let capture = ReplicaTransport([
        (503, "{}"), (409, #"{"code":"discover_sync_pending"}"#), try reply(nil), try reply(other),
        try reply(pin, access: .metadataOnly), try reply(pin),
        f.snapshot("library_item", rows: try f.row(remote), cursor: 9),
        f.snapshot("highlight", cursor: 9), f.snapshot("note", cursor: 9), f.pull(9)
    ])
    let client = try f.client(capture)
    func send() async throws -> LibraryDelivery {
        try await resumed.deliverLibraryEdits(client: client, owner: f.owner, deviceID: f.device, replica: empty,
                                               holdingDeletes: [], isCurrent: { true })
    }
    for _ in 0..<5 {
        let waiting = try await send()
        #expect(!waiting.requiresPull && waiting.hasDeferredSaves)
        #expect(try resumed.fetchItem(id: f.id) == nil)
        #expect(try resumed.fetchItem(id: local.id)?.readRevision == nil)
    }
    let ack = try await send()
    #expect(ack.requiresPull && !ack.hasDeferredSaves)
    #expect(try resumed.fetchItem(id: f.id) == nil)
    let requests = await capture.requests()
    #expect(requests.count == 6)
    for request in requests {
        #expect(request.url?.path == "/v1/library/imports" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == local.id)
        let data = try #require(request.httpBody)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == Set(["url", "publication_version", "saved_via", "from_discover"]))
        #expect(json["url"] as? String == f.publicURL && json["publication_version"] as? String == pin)
        #expect(json["saved_via"] as? String == "manual" && json["from_discover"] as? Bool == true)
    }
    let inventory = try await LibraryPullSession().restore(
        client: client, owner: f.owner, epoch: UUID(), deviceID: f.device, from: empty,
        forceInventory: true, isCurrent: { true }
    )
    _ = try resumed.commitLibrary(inventory, owner: f.owner, deviceID: f.device, replacing: empty, delivery: ack)
    let row = try #require(try resumed.fetchItem(id: f.id))
    #expect(row.libraryState == .queue && !row.isCompleted && row.readRevision == 0)
    #expect(try resumed.fetchItem(id: local.id) == nil)
    #expect(try resumed.pendingReading(owner: f.owner, after: 0).isEmpty)
    let all = await capture.requests()
    #expect(all.dropFirst(6).allSatisfy { $0.httpMethod == "GET" && ($0.url?.path.hasPrefix("/v1/sync/") == true) })
}

private func fixtureGuardedSave(
    _ f: ReplicaFixture, receipt: Bool, includeGuard: Bool = true, imitateLink: Bool = false
) throws -> LibraryItemDTO {
    let sample = f.publicSave(access: receipt ? .publicFull : .metadataOnly, note: "Owned note")
    var body = try #require(try JSONSerialization.jsonObject(
        with: Data(f.row(sample).utf8)
    ) as? [String: Any])
    body["saved_at"] = "1970-01-01T00:20:34Z"
    body["import_status"] = receipt ? "ready" : "fallback"
    if includeGuard { body["guarded_published_body"] = true }
    if imitateLink { body["save_mode"] = "link_only" }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(LibraryItemDTO.self, from: JSONSerialization.data(withJSONObject: body))
}

@Test func confirmedGuardedSaveJoinsMetadataOnlyInventoryAndInvalidatesOldLocalBody() throws {
    let f = ReplicaFixture(), store = try f.store()
    let receipt = try fixtureGuardedSave(f, receipt: true)
    let inventory = try fixtureGuardedSave(f, receipt: false)
    let local = f.capture()
    let request = try #require(DiscoverSaveCondition(source: f.publicURL, advertisedVersion: String(repeating: "a", count: 64)))
    let intent = DiscoverSaveIntent(
        owner: f.owner, provisionalID: local.id, provisionalArticleID: local.articleID,
        url: f.publicURL, initialTags: local.tags, cardCondition: request
    )
    #expect(receipt.guardedPublishedBody && inventory.guardedPublishedBody)
    #expect(intent.acceptsInventory(inventory, matching: receipt))
    #expect(!intent.acceptsInventory(receipt, matching: receipt))
    let unknown = try fixtureGuardedSave(f, receipt: false, includeGuard: false)
    #expect(!intent.acceptsInventory(unknown, matching: receipt))
    #expect(throws: DecodingError.self) { _ = try fixtureGuardedSave(f, receipt: false, imitateLink: true) }

    var existing = f.base(f.publicSave(note: "Owned note"))
    existing.items[f.other] = f.item(second: true)
    _ = try store.commitLibrary(existing, owner: f.owner, deviceID: f.device, replacing: nil)
    var saved = try #require(try store.fetchItem(id: f.id)), book = try #require(try store.fetchItem(id: f.other))
    saved.bodyCompleteness = "full"
    book.bodyCompleteness = "full"
    let privateText = ContentBlock(locatorID: "p", position: 0, blockType: "paragraph", plainText: "formerly cached copy")
    let ordinaryBook = ContentBlock(locatorID: "b", position: 0, blockType: "paragraph", plainText: "an independent local book")
    try store.cacheLibraryBody(for: saved, blocks: [privateText], transcript: [])
    try store.cacheLibraryBody(for: book, blocks: [ordinaryBook], transcript: [])
    #expect(try store.cachedLibraryBodies(for: [saved, book], owner: f.owner, includeMarkdown: true).count == 2)
    var next = existing
    next.items[f.id] = inventory
    next.cursor += 1
    next.generation = UUID()
    let confirmed = try store.commitLibrary(next, owner: f.owner, deviceID: f.device, replacing: existing)
    let shell = try #require(try store.fetchItem(id: f.id))
    #expect(shell.note == "Owned note" && shell.accessState == "metadata_only" && !shell.acceptsLibraryBody)
    #expect(confirmed.invalidated.contains(f.article))
    #expect(try store.cachedLibraryBodies(for: [saved, book], owner: f.owner, includeMarkdown: true)[f.other]?.blocks == [ordinaryBook])
    #expect(try store.cachedLibraryBodies(for: [saved], owner: f.owner, includeMarkdown: true).isEmpty)
    #expect(try store.cachedLibraryBodies(for: [saved], owner: "other-owner", includeMarkdown: true).isEmpty)
    #expect(throws: LibrarySyncError.staleCommit) { try store.cacheLibraryBody(for: saved, blocks: [privateText], transcript: []) }
}

private actor GuardedBodyFixtureTransport: HTTPTransport {
    let code: Int
    let headers: [String: String]
    var calls: [URLRequest] = []
    init(_ code: Int, _ headers: [String: String]) { self.code = code; self.headers = headers }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        calls.append(request)
        let target = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: target, statusCode: code, httpVersion: nil, headerFields: headers))
        return (Data(#"{"schema_version":1,"article_id":"fixture-article","content_version":4,"detected_language":"en","transcript_status":"unavailable"}"#.utf8), response)
    }
}

@Test func oneGuardedOpenRequestRequiresCurrentPrivateResponseAndNeverTriesOrdinaryBody() async throws {
    let base = try #require(URL(string: "https://127.0.0.1.invalid/v1"))
    let stamp = String(repeating: "b", count: 64)
    let receipt = ["Cache-Control": "private, no-store", "Vary": "Authorization",
                   "X-ReaderPod-Saved-Copy": "verified", "X-ReaderPod-Discover-Edition": stamp]
    let source = try #require(URL(string: "https://publisher.example.invalid/story"))
    for (status, headers, expectation) in [
        (200, receipt, "ok"),
        (200, ["Cache-Control": "private, no-store", "Vary": "Authorization"], "unavailable"),
        (200, ["Cache-Control": "private, max-age=600", "Vary": "Authorization", "X-ReaderPod-Saved-Copy": "verified"], "unavailable"),
        (200, ["Cache-Control": "private, no-store", "Vary": "Cookie", "X-ReaderPod-Saved-Copy": "verified"], "unavailable"),
        (404, ["Cache-Control": "private, no-store", "Vary": "Authorization"], "original"),
        (503, ["Cache-Control": "private, no-store", "Vary": "Authorization"], "unavailable"),
    ] {
        let transport = GuardedBodyFixtureTransport(status, headers)
        let api = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport)
        do {
            let doc = try await api.openGuardedPublishedArticle(itemID: "a-save", canonicalURL: source)
            #expect(expectation == "ok" && doc.payload.articleID == "fixture-article" && doc.payload.contentVersion == 4)
            #expect(doc.edition.matches(source.absoluteString) && doc.edition.digest == stamp)
        } catch ReaderPodAPIError.unexpectedStatusCode(let code, _) {
            #expect(expectation == "original" && code == 404)
        } catch ReaderPodAPIError.invalidHTTPResponse {
            #expect(expectation == "unavailable")
        }
        let calls = await transport.calls
        let request = try #require(calls.first)
        #expect(calls.count == 1 && request.url?.path == "/v1/library/items/a-save/content")
        #expect(request.value(forHTTPHeaderField: "X-ReaderPod-Saved-Copy") == "check")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    }
}

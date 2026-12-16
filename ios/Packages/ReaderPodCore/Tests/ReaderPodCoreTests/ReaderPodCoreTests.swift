import Foundation
import GRDB
import os
import Testing
@testable import ReaderPodCore

private final class MockHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let url: String
        let headers: [String: String]
        let body: Data?
    }

    private let lock = OSAllocatedUnfairLock<[RecordedRequest]>(initialState: [])
    private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    var recordedRequests: [RecordedRequest] {
        lock.withLock { $0 }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let recorded = RecordedRequest(
            method: request.httpMethod ?? "GET",
            url: request.url?.absoluteString ?? "",
            headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody
        )
        lock.withLock { $0.append(recorded) }
        return try await handler(request)
    }
}

private func makeHTTPResponse(url: URL, statusCode: Int) -> HTTPURLResponse {
    HTTPURLResponse(
        url: url,
        statusCode: statusCode,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
}

private func sampleLibraryItemDTO(
    id: String = "11111111-1111-1111-1111-111111111111",
    articleID: String = "22222222-2222-2222-2222-222222222222",
    title: String = "How to Do Great Work",
    url: String = "https://paulgraham.com/greatwork.html",
    state: LibraryState = .queue,
    note: String = "Saved from iOS"
) -> LibraryItemDTO {
    LibraryItemDTO(
        id: id,
        articleID: articleID,
        state: state,
        queueOrder: 1024,
        isPinned: false,
        isFavorite: false,
        tags: ["essays", "craft"],
        note: note,
        progressLocatorID: nil,
        progressRatio: 0,
        savedVia: .shareExtension,
        importStatus: .ready,
        savedAt: Date(timeIntervalSince1970: 1_765_000_000),
        article: ArticleSummaryDTO(
            id: articleID,
            sourceType: .web,
            canonicalURL: url,
            sourceDomain: "paulgraham.com",
            title: title,
            authors: ["Paul Graham"],
            publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
            detectedLanguage: "en",
            accessState: .publicFull,
            fallbackReason: nil,
            wordCount: 10_000,
            durationSeconds: nil,
            contentVersion: 1
        )
    )
}

@Suite("ReaderPodCore Foundation & Sync Tests")
struct ReaderPodCoreTests {

    @Test("A link-only library item decodes without promoting stale content or breaking siblings")
    func metadataOnlyWire() throws {
        let encoder = ReaderPodAPIClient.makeEncoder()
        let decoder = ReaderPodAPIClient.makeDecoder()
        let full = sampleLibraryItemDTO()
        let linked = sampleLibraryItemDTO(id: "link", articleID: "link-article", url: "https://example.org/link")
        var wire = try #require(JSONSerialization.jsonObject(with: encoder.encode(linked)) as? [String: Any])
        var article = try #require(wire["article"] as? [String: Any])
        article["access_state"] = "metadata_only"
        wire["article"] = article
        let data = try JSONSerialization.data(withJSONObject: [
            "items": [wire, try JSONSerialization.jsonObject(with: encoder.encode(full))]
        ])
        let list = try decoder.decode(LibraryItemListResponseDTO.self, from: data)
        #expect(list.items.map(\.article.accessState) == [.metadataOnly, .publicFull])
        let state = try #require(list.items.first?.article.accessState)
        #expect(BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: .full, accessState: state, importStatus: "ready", blocks: []
        ) == .empty)
        for media in [true, false] {
            #expect(BodyCompletenessPolicy.decideReaderOpenAction(
                accessState: state, bodyCompleteness: .full, importStatus: "ready",
                proseBlockCount: 7, isTranscriptOrMedia: media
            ) == .showHonestError)
            #expect(!BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
                bodyCompleteness: .full, accessState: state, isTranscriptItem: media
            ))
        }
    }

    @Test("A changed note, including intentional empty, survives a refresh; a clean one follows the server")
    func readingNoteLineage() throws {
        let known = NoteLineage.confirmed("old")
        #expect(known.reconcile(local: "old", remote: "new from cloud").text == "new from cloud")
        let cleared = known.editing("").reconcile(local: "", remote: "old")
        #expect(cleared.text.isEmpty && cleared.lineage.pending && cleared.lineage.other == nil)
        let both = known.editing("local").reconcile(local: "local", remote: "remote")
        #expect(both.text == "local" && both.lineage.pending && both.lineage.other == "remote")
        #expect(both.lineage.editing("remote") == .confirmed("remote"))
        #expect(!both.lineage.reconcile(local: "local", remote: "local").lineage.pending)
        let legacy = NoteLineage().reconcile(local: "legacy", remote: "unrelated")
        #expect(legacy.text == "legacy" && legacy.lineage.other == "unrelated")
    }

    @Test("A save receipt cannot retire a sibling or erase a local edit while import was waiting")
    func readingSaveReceiptIdentity() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)
        let p = LocalLibraryRecord(
            id: "p", articleID: "pending", canonicalURL: "https://example.org/same",
            title: "Import", readOwnerKey: "alpha", importStatus: "queued"
        )
        let sibling = LocalLibraryRecord(
            id: "sibling", articleID: "private", canonicalURL: p.canonicalURL,
            title: "Private", note: "Independent annotation", readOwnerKey: "alpha"
        )
        let original = LocalLibraryRecord(
            id: "receipt", articleID: "public", canonicalURL: p.canonicalURL,
            title: "From import", readOwnerKey: "alpha"
        )
        var arrived = original
        arrived.note = "Changed elsewhere"
        arrived.progressRatio = 0.82
        try store.upsert(p)
        try store.upsert(sibling)
        try store.upsert(arrived)
        do {
            try store.acceptImportReceipt(placeholder: p, receipt: original, alreadyPresent: nil)
            Issue.record("Must compare against the exact arriving receipt")
        } catch ReaderPodDatabaseError.invalidStateTransition {}
        try store.acceptImportReceipt(placeholder: p, receipt: original, alreadyPresent: arrived)
        #expect(try store.fetchItem(id: p.id) == nil)
        #expect(try store.fetchItem(id: arrived.id)?.note == arrived.note)
        #expect(try store.fetchItem(id: sibling.id)?.note == sibling.note)
        try store.upsert(p)
        try store.setNote(itemID: p.id, note: "New local text", expected: p)
        do {
            try store.acceptImportReceipt(placeholder: p, receipt: original, alreadyPresent: arrived)
            Issue.record("An edited provisional save must survive a delayed receipt")
        } catch ReaderPodDatabaseError.invalidStateTransition {}
        #expect(try store.fetchItem(id: p.id)?.note == "New local text")
    }

    @Test("A reading delivery keeps its owner and identity through retry; no stale receipt overwrites newer status")
    func readingOutboxIdentity() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)
        let save = LocalLibraryRecord(
            id: UUID().uuidString.lowercased(), articleID: UUID().uuidString.lowercased(),
            canonicalURL: "https://example.org/s", title: "Saved",
            readCompleted: false, readRevision: 0, readOwnerKey: "alpha"
        )
        try store.upsert(save)
        let reached = try store.updateProgress(itemID: save.id, locatorID: "end", ratio: 1)
        #expect(!reached.isCompleted && reached.progressRatio == 1)
        let saved = try #require(ReadingIntent(
            ownerKey: "alpha", itemID: save.id, articleID: save.articleID, contentVersion: 1,
            observedRevision: 0, desiredCompletion: true, duration: 20
        ))
        let unsaved = try #require(ReadingIntent(
            ownerKey: "alpha", canonicalURL: "https://example.org/not-saved", duration: 15
        ))
        #expect(ReadingIntent(ownerKey: "alpha", canonicalURL: "https://example.org/bounce", duration: 14) == nil)
        try store.enqueueReading([saved, unsaved])
        let other = LibraryStore(database: db)
        #expect(try other.pendingReading(owner: "beta", after: 0).isEmpty)
        let queued = try other.pendingReading(owner: "alpha", after: 0)
        #expect(queued.map { $0.1 } == [saved, unsaved])
        let device = try other.readingDeviceID(owner: "alpha")
        #expect(try store.readingDeviceID(owner: "alpha") == device)
        #expect(try store.readingDeviceID(owner: "beta") != device)
        var newer = reached
        newer.readRevision = 2
        newer.readCompleted = false
        try store.upsert(newer)
        #expect(try other.acceptReading(saved) == nil)
        #expect(try other.acceptReading(unsaved) == nil)
        #expect(try other.acceptReading(saved) == nil)
        #expect(try other.fetchItem(id: save.id)?.readRevision == 2)
        #expect(try other.fetchItem(id: save.id)?.readCompleted == false)
        #expect(try other.fetchItems().count == 1)
        #expect(try other.pendingReading(owner: "alpha", after: 0).isEmpty)
        try store.enqueueReading([unsaved])
        try db.wipeAllTables()
        #expect(try store.pendingReading(owner: "alpha", after: 0).isEmpty)
    }

    @Test("A 200 without an identity-bound receipt does not advance to status; stale leases never send")
    func readingLegacyReceipt() async throws {
        let intent = try #require(ReadingIntent(
            ownerKey: "alpha", itemID: UUID().uuidString.lowercased(), articleID: UUID().uuidString.lowercased(),
            contentVersion: 1, observedRevision: 0, desiredCompletion: true, duration: 22
        ))
        let transport = MockHTTPTransport { request in
            let result = #"{"results":[{"mutation_id":"\#(intent.id)","status":"applied","server_seq":1}]}"#
            return (Data(result.utf8), makeHTTPResponse(url: try #require(request.url), statusCode: 200))
        }
        let client = ReaderPodAPIClient(
            baseURL: try #require(URL(string: "https://fixture.invalid/v1")),
            tokenProvider: StaticAuthTokenProvider(token: "synthetic"), transport: transport
        )
        do {
            try await client.submitReading(intent, deviceID: "stub") { false }
            Issue.record("The abandoned lease must not send")
        } catch is CancellationError {}
        #expect(transport.recordedRequests.isEmpty)
        do {
            try await client.submitReading(intent, deviceID: "stub", editionAuthority: .init(owner: intent.ownerKey, client: client)) { true }
            Issue.record("Legacy success did not prove application")
        } catch ReaderPodAPIError.decodingFailed {}
        #expect(transport.recordedRequests.count == 1)
        let body = try #require(transport.recordedRequests.first?.body)
        let sent = String(decoding: body, as: UTF8.self)
        #expect(sent.contains("history_event") && !sent.contains("mark_read"))
    }

    @Test("Confirmed reading retries require the same instant before any status change")
    func readingReceiptTime() async throws {
        let item = UUID().uuidString.lowercased()
        let article = UUID().uuidString.lowercased()
        let visit = try #require(ReadingIntent(
            ownerKey: "reader", itemID: item, articleID: article,
            contentVersion: 1, observedRevision: 0, desiredCompletion: true, duration: 35,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000.125)
        ))
        let encoded = try JSONEncoder().encode(visit)
        let resumed = try JSONDecoder().decode(ReadingIntent.self, from: encoded)
        #expect(resumed == visit)
        let raw = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let oldBody = try JSONSerialization.data(withJSONObject: raw.filter { $0.key != "observationStamp" })
        let oldVisit = try JSONDecoder().decode(ReadingIntent.self, from: oldBody)
        #expect(oldVisit.observationStamp == nil)
        let cases: [(String?, Bool)] = [
            ("2023-11-14T22:13:20.125000+00:00", true),
            ("2023-11-15T03:43:20.125+05:30", true),
            ("2023-11-14T22:13:21.125Z", false),
            ("2023-11-14T22:13:20.125001Z", false),
            ("2023-11-14T22:13:20.1250001Z", false),
            ("2023-11-14T22:13:20.125", false),
            (nil, false)
        ]
        for (receiptTime, shouldAccept) in cases {
            let transport = MockHTTPTransport { request in
                let requestBody = try #require(request.httpBody)
                let object = try #require(JSONSerialization.jsonObject(with: requestBody) as? [String: Any])
                let list = try #require(object["mutations"] as? [[String: Any]])
                let mutation = try #require(list.first)
                let id = try #require(mutation["mutation_id"] as? String)
                var payload: [String: Any]
                if id == visit.id {
                    payload = [
                        "id": visit.id, "article_id": article, "library_item_id": item,
                        "reading_evidence": "foreground-v1", "event_type": "read_session",
                        "duration_seconds": 35
                    ]
                    if let receiptTime { payload["occurred_at"] = receiptTime }
                } else {
                    #expect(id == visit.acknowledgementID)
                    payload = ["id": item, "article_id": article, "is_completed": true,
                               "read_revision": 1, "read_content_version": 1]
                }
                let reply: [String: Any] = [
                    "mutation_id": id, "status": "duplicate_ignored", "server_seq": 1, "merged_payload": payload
                ]
                let data = try JSONSerialization.data(withJSONObject: ["results": [reply]])
                return (data, makeHTTPResponse(url: try #require(request.url), statusCode: 200))
            }
            let client = ReaderPodAPIClient(
                baseURL: try #require(URL(string: "https://fixture.invalid/v1")),
                tokenProvider: StaticAuthTokenProvider(token: "synthetic"), transport: transport
            )
            for intent in [visit, resumed, oldVisit] {
                do {
                    try await client.submitReading(
                        intent, deviceID: "device-fixture", editionAuthority: .init(owner: intent.ownerKey, client: client)
                    ) { true }
                    #expect(shouldAccept)
                } catch ReaderPodAPIError.decodingFailed {
                    #expect(!shouldAccept)
                }
            }
            #expect(transport.recordedRequests.count == (shouldAccept ? 6 : 3))
            let bodies = try transport.recordedRequests.map { request in
                let data = try #require(request.body)
                let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let entries = try #require(body["mutations"] as? [[String: Any]])
                return try #require(entries.first)
            }
            let visits = bodies.filter { $0["mutation_id"] as? String == visit.id }
            #expect(visits.count == 3)
            for entry in visits {
                let payload = try #require(entry["payload"] as? [String: Any])
                #expect(payload["occurred_at"] as? String == "2023-11-14T22:13:20.125Z")
                #expect(payload["occurred_at"] as? String == entry["client_ts"] as? String)
            }
        }
    }

    @Test("Read status is independent of resume position and reversible only by command")
    func readingCompletionContract() throws {
        let database = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: database)
        let a = LocalLibraryRecord(
            id: "a", articleID: "art-a", canonicalURL: "https://example.org/a",
            title: "An article", progressLocatorID: "para-4", progressRatio: 0.97
        )
        var b = a
        b.id = "b"
        b.articleID = "art-b"
        b.progressRatio = 1
        try store.upsert(a)
        try store.upsert(b)
        #expect(try store.fetchItems(readStatus: .read).map(\.id) == ["b"])
        #expect(try store.fetchItems(readStatus: .inProgress).map(\.id) == ["a"])
        let resumed = try store.updateProgress(itemID: b.id, locatorID: "para-1", ratio: 0.31)
        #expect(resumed.isCompleted)
        #expect(resumed.progressRatio == 0.31)
        try store.setLocalReadStatus(targets: [a], isRead: true, archiveAfter: true)
        let marked = try #require(try store.fetchItem(id: a.id))
        #expect(marked.isCompleted && marked.progressRatio == 0.97 && marked.progressLocatorID == "para-4")
        #expect(marked.readRevision == nil)
        #expect(marked.state == "archive")
        #expect(try store.fetchItems(readStatus: .read).count == 2)
        do {
            try store.setLocalReadStatus(targets: [resumed, a], isRead: false, archiveAfter: false)
            Issue.record("An out-of-date bulk action must not be applied")
        } catch ReaderPodDatabaseError.invalidStateTransition { }
        #expect(try store.fetchItem(id: b.id)?.isCompleted == true)
        try store.setLocalReadStatus(targets: [marked], isRead: false, archiveAfter: false)
        let unread = try #require(try store.fetchItem(id: a.id))
        #expect(!unread.isCompleted && unread.progressRatio == 0 && unread.progressLocatorID == nil)
        #expect(try store.fetchItems(readStatus: .unread).map(\.id) == ["a"])
    }

    @Test("Legacy library rows cannot acknowledge a new read mutation")
    func pairedReadReceipt() throws {
        let sample = sampleLibraryItemDTO()
        let data = try ReaderPodAPIClient.makeEncoder().encode(sample)
        let decoder = ReaderPodAPIClient.makeDecoder()
        let old = try decoder.decode(LibraryItemDTO.self, from: data)
        #expect(old.readCompleted == nil && old.readRevision == nil)
        var wire = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        func decode(_ value: [String: Any]) throws -> LibraryItemDTO {
            try decoder.decode(LibraryItemDTO.self, from: JSONSerialization.data(withJSONObject: value))
        }
        wire["is_completed"] = true
        #expect(throws: DecodingError.self) { try decode(wire) }
        wire["read_revision"] = -1
        #expect(throws: DecodingError.self) { try decode(wire) }
        wire["read_revision"] = 3
        let verified = try decode(wire)
        #expect(verified.readCompleted == true && verified.readRevision == 3)
        #expect(LocalLibraryRecord(from: verified).isCompleted)
        #expect(ReadingProjection.ownerKey("a") != ReadingProjection.ownerKey("b"))
    }

    // MARK: - Locator Parity with Backend

    @Test("Deterministic block and transcript locators match backend Python implementation byte-for-byte")
    func locatorParityWithBackend() {
        #expect(LocatorBuilder.blockLocator(position: 0, plainText: "Hello   World") == "blk_v1_0000_a591a6d4")
        #expect(
            LocatorBuilder.blockLocator(position: 12, plainText: "  Cross-language \n\t reading with  中文  ")
                == "blk_v1_0012_c886c13e"
        )
        #expect(
            LocatorBuilder.transcriptLocator(position: 0, startMS: 0, text: "Welcome to ReaderPod")
                == "trn_v1_0000_9d21e796"
        )
        #expect(
            LocatorBuilder.transcriptLocator(position: 3, startMS: 4200, text: "  Welcome   back\n")
                == "trn_v1_0003_3772818e"
        )
    }

    // MARK: - FTS5 Search Across Metadata, Blocks, and Transcripts

    @Test("GRDB.swift offline FTS5 search matches title, authors, tags, note, cached blocks, and transcripts")
    func grdbOfflineFTS5SearchFullCorpus() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)

        try store.upsert(
            LocalLibraryRecord(
                id: "item-1",
                articleID: "art-1",
                canonicalURL: "https://example.com/machines",
                title: "Should we be kind to machines",
                authorsText: "UX Design",
                state: "queue",
                queueOrder: 2048,
                tagsText: "design ai",
                note: "thoughtful essay on empathy"
            )
        )
        try store.saveContentBlocks(
            articleID: "art-1",
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Anthropomorphism shapes how people speak to assistants."),
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Anthropomorphism shapes how people speak to assistants."
                )
            ]
        )

        try store.upsert(
            LocalLibraryRecord(
                id: "item-2",
                articleID: "art-2",
                sourceType: "podcast",
                canonicalURL: "https://podcasts.example.com/ep42",
                title: "Treat your to-read pile like a river",
                authorsText: "Oliver Burkeman",
                state: "queue",
                queueOrder: 4096,
                isPinned: true
            )
        )
        try store.saveTranscriptSegments(
            articleID: "art-2",
            segments: [
                TranscriptSegment(
                    locatorID: LocatorBuilder.transcriptLocator(position: 0, startMS: 1200, text: "Let articles flow past without guilt."),
                    startMS: 1200,
                    endMS: 4800,
                    speaker: "Host",
                    text: "Let articles flow past without guilt."
                )
            ]
        )

        // Title match
        #expect(try store.searchOffline(query: "machines").map(\.id) == ["item-1"])
        // Author match
        #expect(try store.searchOffline(query: "Burkeman").map(\.id) == ["item-2"])
        // Tag & note match
        #expect(try store.searchOffline(query: "empathy").map(\.id) == ["item-1"])
        // Cached content block match
        #expect(try store.searchOffline(query: "Anthropomorphism").map(\.id) == ["item-1"])
        // Cached transcript segment match
        #expect(try store.searchOffline(query: "guilt").map(\.id) == ["item-2"])

        // Content & transcript round-trip
        let blocks = try store.fetchContentBlocks(articleID: "art-1")
        #expect(blocks.count == 1)
        #expect(blocks.first?.locatorID.hasPrefix("blk_v1_0000_") == true)

        let segments = try store.fetchTranscriptSegments(articleID: "art-2")
        #expect(segments.count == 1)
        #expect(segments.first?.speaker == "Host")
    }

    // MARK: - Triage, Pin, Favorite, Tags, Note, Progress

    @Test("LibraryStore triage, pin, favorite, tags, note, and reading progress mutations")
    func libraryStoreMutationsAndTriage() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)

        try store.upsert(
            LocalLibraryRecord(
                id: "item-a",
                articleID: "art-a",
                canonicalURL: "https://example.com/a",
                title: "RSS Entry A",
                state: "inbox",
                queueOrder: 0,
                savedVia: "rss"
            )
        )

        let queued = try store.triage(itemID: "item-a", to: .queue)
        #expect(queued.libraryState == .queue)
        #expect(queued.archivedAt == nil)

        let pinned = try store.setPinned(itemID: "item-a", isPinned: true)
        #expect(pinned.isPinned == true)

        let favorited = try store.setFavorite(itemID: "item-a", isFavorite: true)
        #expect(favorited.isFavorite == true)

        let tagged = try store.setTags(itemID: "item-a", tags: ["  Swift ", "AI", "swift", ""])
        #expect(tagged.tags == ["swift", "ai"])

        let noted = try store.setNote(itemID: "item-a", note: "Revisit section 3")
        #expect(noted.note == "Revisit section 3")

        let progressed = try store.updateProgress(itemID: "item-a", locatorID: "blk_v1_0005_deadbeef", ratio: 1.4)
        #expect(progressed.progressLocatorID == "blk_v1_0005_deadbeef")
        #expect(progressed.progressRatio == 1.0)

        let archived = try store.triage(itemID: "item-a", to: .archive)
        #expect(archived.libraryState == .archive)
        #expect(archived.archivedAt != nil)
    }

    // MARK: - Fractional Indexing & Reordering

    @Test("Fractional queueOrder drag-to-reorder and precision-collapse rebalancing")
    func fractionalQueueOrderAndRebalancing() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)

        try store.upsert(LocalLibraryRecord(id: "a", articleID: "aa", canonicalURL: "https://e.co/a", title: "A", queueOrder: 1000))
        try store.upsert(LocalLibraryRecord(id: "b", articleID: "bb", canonicalURL: "https://e.co/b", title: "B", queueOrder: 2000))
        try store.upsert(LocalLibraryRecord(id: "c", articleID: "cc", canonicalURL: "https://e.co/c", title: "C", queueOrder: 3000))

        // Move C between A and B -> queueOrder should be 1500
        let moved = try store.reorderItem(id: "c", in: .queue, before: "a", after: "b")
        #expect(moved.queueOrder == 1500)
        #expect(try store.fetchItems(state: .queue, sort: .manual).map(\.id) == ["a", "c", "b"])

        // Pin B -> B floats to top regardless of queueOrder
        try store.setPinned(itemID: "b", isPinned: true)
        #expect(try store.fetchItems(state: .queue, sort: .manual).map(\.id) == ["b", "a", "c"])

        // Force gap collapse (< 1e-6) between two unpinned items to trigger rebalance
        try store.setPinned(itemID: "b", isPinned: false)
        try store.upsert(LocalLibraryRecord(id: "a", articleID: "aa", canonicalURL: "https://e.co/a", title: "A", queueOrder: 1.0))
        try store.upsert(LocalLibraryRecord(id: "b", articleID: "bb", canonicalURL: "https://e.co/b", title: "B", queueOrder: 1.0 + 1e-7))

        _ = try store.reorderItem(id: "c", in: .queue, before: "a", after: "b")
        let rebalanced = try store.fetchItems(state: .queue, sort: .manual)
        #expect(rebalanced.map(\.id) == ["a", "c", "b"])
        #expect(rebalanced[0].queueOrder < rebalanced[1].queueOrder)
        #expect(rebalanced[1].queueOrder < rebalanced[2].queueOrder)
        #expect(rebalanced[1].queueOrder - rebalanced[0].queueOrder >= 1000.0)
    }

    // MARK: - Bulk Actions + Undo

    @Test("Bulk actions (archive, queue, addTags, removeTags, delete) support in-memory undo")
    func bulkActionsAndUndo() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = LibraryStore(database: db)

        try store.upsert(LocalLibraryRecord(id: "1", articleID: "a1", canonicalURL: "https://e.co/1", title: "One", state: "queue", queueOrder: 1))
        try store.upsert(LocalLibraryRecord(id: "2", articleID: "a2", canonicalURL: "https://e.co/2", title: "Two", state: "queue", queueOrder: 2))
        try store.upsert(LocalLibraryRecord(id: "3", articleID: "a3", canonicalURL: "https://e.co/3", title: "Three", state: "queue", queueOrder: 3))

        // Bulk addTags + undo
        let tagRes = try store.performBulkAction(.addTags(["Reading", "Focus"]), itemIDs: ["1", "2"])
        #expect(tagRes.updatedCount == 2)
        #expect(try store.fetchItem(id: "1")?.tags == ["reading", "focus"])
        #expect(store.canUndoBulkAction == true)

        // Bulk removeTags
        let removeTagRes = try store.performBulkAction(.removeTags(["focus"]), itemIDs: ["1"])
        #expect(removeTagRes.updatedCount == 1)
        #expect(try store.fetchItem(id: "1")?.tags == ["reading"])

        // Bulk archive + undo
        let archiveRes = try store.performBulkAction(.archive, itemIDs: ["1", "2"])
        #expect(archiveRes.updatedCount == 2)
        #expect(try store.fetchItems(state: .archive).count == 2)

        _ = try store.undoLastBulkAction()
        #expect(try store.fetchItems(state: .queue).count == 3)
        #expect(try store.fetchItems(state: .archive).isEmpty)

        // Bulk delete + undo restores deleted rows cleanly
        let deleteRes = try store.performBulkAction(.delete, itemIDs: ["2", "3"])
        #expect(deleteRes.updatedCount == 2)
        #expect(try store.fetchItems(state: .queue).map(\.id) == ["1"])

        _ = try store.undoLastBulkAction()
        #expect(try store.fetchItems(state: .queue).map(\.id) == ["1", "2", "3"])
    }

    // MARK: - Pending Import Queue & Offline Sync Engine

    @Test("The app and extension use the same owner boundary; switching cannot replay another account's queue")
    func accountScopedRecovery() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let target = sampleLibraryItemDTO()
        let transport = MockHTTPTransport { request in
            let data = try ReaderPodAPIClient.makeEncoder().encode(
                ImportResponseDTO(deduplicated: false, libraryItem: target)
            )
            return (data, makeHTTPResponse(url: try #require(request.url), statusCode: 200))
        }
        let client = ReaderPodAPIClient(
            baseURL: try #require(URL(string: "https://fixture.invalid/v1")),
            tokenProvider: StaticAuthTokenProvider(token: "synthetic"), transport: transport
        )
        let pinned = try await client.authorizedSnapshot()
        let capture = PendingImportRecord(
            idempotencyKey: "shared_002", submittedURL: "https://example.org/shared", note: "A"
        )
        #expect(try db.captureSharedImport(capture, expected: nil) == nil)
        try db.setShareRecipient("alpha")
        let binding = try #require(try db.captureSharedImport(capture, expected: nil))
        #expect(binding.recipient == "alpha")
        try db.setShareRecipient("beta")
        #expect(try db.captureSharedImport(capture, expected: "alpha") == nil)
        do {
            try db.removeSharedImport(capture.idempotencyKey, recipient: "beta")
            Issue.record("A different share recipient cannot remove a captured link")
        } catch ReaderPodDatabaseError.invalidStateTransition {}
        try db.enqueuePendingImport(PendingImportRecord(
            idempotencyKey: "unknown_003", submittedURL: "https://example.org/old"
        ))
        let engine = OfflineImportSyncEngine(database: db, apiClient: client)
        try engine.enqueueSave(
            url: target.article.canonicalURL, idempotencyKey: "private_001", ownerKey: "alpha"
        )
        _ = await engine.flushPendingImports(ownerKey: "beta", pinned: pinned)
        _ = await engine.flushPendingImports(ownerKey: "alpha", pinned: pinned) { false }
        #expect(transport.recordedRequests.isEmpty)
        let confirmed = await engine.flushPendingImports(ownerKey: "alpha", pinned: pinned) { true }
        #expect(confirmed.succeeded.count == 1)
        #expect(transport.recordedRequests.count == 1)
        #expect(try db.fetchItem(id: target.id)?.readOwnerKey == "alpha")
        #expect(try db.fetchPendingImports().count == 2)
        try db.wipeAllTables()
        #expect(try db.captureSharedImport(capture, expected: nil) == nil)
    }

    @Test("Unsaved activity restores the original time without making a Library item")
    func unsavedRecentReading() async throws {
        let intent = try #require(ReadingIntent(
            ownerKey: "owner", canonicalURL: "https://example.org/current", duration: 31,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
        let work = UUID().uuidString.lowercased()
        let transport = MockHTTPTransport { request in
            let url = try #require(request.url)
            if request.httpMethod == "POST" {
                let result = #"{"session_id":"\#(intent.id)","accepted":true,"event_type":"valid_read"}"#
                return (Data(result.utf8), makeHTTPResponse(url: url, statusCode: 202))
            }
            let result = #"{"entity_type":"recent_read","snapshot_cursor":4,"items":[{"id":"\#(intent.id)","article_id":"\#(work)","library_item_id":null,"canonical_url":"https://example.org/current","title":"A read","occurred_at":"2023-11-14T22:13:20+00:00"}]}"#
            return (Data(result.utf8), makeHTTPResponse(url: url, statusCode: 200))
        }
        let client = ReaderPodAPIClient(
            baseURL: try #require(URL(string: "https://fixture.invalid/v1")),
            tokenProvider: StaticAuthTokenProvider(token: "synthetic"), transport: transport
        )
        try await client.submitReading(intent, deviceID: "stub") { true }
        let page = try await client.recentReading()
        #expect(page.items.count == 1)
        #expect(page.items.first?.libraryItemID == nil)
        #expect(page.items.first?.occurredAt == intent.occurredAt)
        #expect(transport.recordedRequests.count == 2)
        #expect(transport.recordedRequests[0].url.hasSuffix("/discover/reading-events"))
        #expect(transport.recordedRequests[1].url.contains("/sync/snapshot?entity_type=recent_read"))
    }

    @Test("An import receipt is not permission to merge same-URL saves")
    func offlineReceiptPreservesSiblingsAndNewerWrites() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let owner = "signed-owner"
        try db.setShareRecipient(owner)
        let target = sampleLibraryItemDTO(url: "https://example.org/synthetic")
        let mismatch = sampleLibraryItemDTO(articleID: "conflicting-body", url: target.article.canonicalURL)
        let sibling = LocalLibraryRecord(
            id: "independent", articleID: "different-body", canonicalURL: target.article.canonicalURL,
            title: "Other save", isFavorite: true, note: "Private sibling note",
            progressRatio: 0.37, readCompleted: true, readRevision: 3, readOwnerKey: owner, cachedContentText: "Other body"
        )
        try db.upsert(sibling)
        let transport = MockHTTPTransport { request in
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            if key == "replaced_004" {
                try db.enqueuePendingImport(PendingImportRecord(
                    idempotencyKey: key, submittedURL: "https://example.org/replacement", note: "Replacement"
                ))
            }
            let receipt = ImportResponseDTO(
                deduplicated: true, libraryItem: key == "conflict_003" ? mismatch : target
            )
            let data = try ReaderPodAPIClient.makeEncoder().encode(receipt)
            return (data, makeHTTPResponse(url: request.url!, statusCode: 200))
        }
        let client = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.readerpod.example/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport
        )
        let pinned = try await client.authorizedSnapshot()
        let engine = OfflineImportSyncEngine(database: db, apiClient: client)
        try engine.enqueueSave(url: target.article.canonicalURL, idempotencyKey: "accepted_001", ownerKey: owner)
        let first = await engine.flushPendingImports(ownerKey: owner, pinned: pinned)
        #expect(first.succeeded.count == 1)
        #expect(try db.fetchItem(id: sibling.id)?.note == sibling.note)
        var current = try #require(try db.fetchItem(id: target.id))
        #expect(!current.isFavorite && current.cachedContentText.isEmpty)
        current.note = "Later local edit"
        current.readCompleted = true
        current.readRevision = 4
        current.progressRatio = 0.24
        try db.upsert(current)
        try engine.enqueueSave(url: target.article.canonicalURL, idempotencyKey: "no_clobber_002", ownerKey: owner)
        let second = await engine.flushPendingImports(ownerKey: owner, pinned: pinned)
        #expect(second.succeeded.count == 1)
        let after = try #require(try db.fetchItem(id: target.id))
        #expect(after.note == current.note && after.readRevision == 4 && after.isCompleted)
        #expect(after.progressRatio == 0.24)
        // A local identity swap must fail. A conflicting article can
        // still arrive in a transport response; test both guards.
        var rekeyed = current
        rekeyed.articleID = mismatch.articleID
        let invalidIdentity = rekeyed
        #expect(throws: (any Error).self) { try db.upsert(invalidIdentity) }
        try engine.enqueueSave(url: target.article.canonicalURL, idempotencyKey: "conflict_003", ownerKey: owner)
        let conflict = await engine.flushPendingImports(ownerKey: owner, pinned: pinned)
        #expect(conflict.deferredKeys == ["conflict_003"])
        let preserved = try #require(try db.fetchItem(id: current.id))
        #expect(preserved.articleID == target.articleID && preserved.note == current.note)
        #expect(preserved.readRevision == 4 && preserved.progressRatio == 0.24)
        try engine.enqueueSave(url: target.article.canonicalURL, idempotencyKey: "replaced_004", ownerKey: owner)
        let replaced = await engine.flushPendingImports(ownerKey: owner, pinned: pinned)
        #expect(replaced.skippedMaxRetriesKeys == ["conflict_003"])
        #expect(replaced.deferredKeys == ["replaced_004"])
        #expect(try db.fetchPendingImports().contains { $0.note == "Replacement" })
        #expect(try db.fetchItem(id: sibling.id)?.cachedContentText == "Other body")
        let separate = try ReaderPodDatabase.inMemory()
        let conflictEngine = OfflineImportSyncEngine(database: separate, apiClient: client)
        try conflictEngine.enqueueSave(
            url: target.article.canonicalURL, note: "Pending text", idempotencyKey: "new_note_005"
        )
        let pending = await conflictEngine.flushPendingImports()
        #expect(pending.deferredKeys == ["new_note_005"])
        #expect(try separate.fetchPendingImports().first?.note == "Pending text")
        #expect(try separate.fetchItem(id: target.id) == nil)
    }

    @Test("OfflineImportSyncEngine enqueues synchronously under 1s and flushes idempotently with retries")
    func offlineImportQueueEnqueueAndFlush() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let attemptCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

        let transport = MockHTTPTransport { request in
            let url = request.url!
            let key = request.value(forHTTPHeaderField: "Idempotency-Key") ?? ""
            if key == "bad_ssrf_key_001" {
                let err = APIErrorResponse(code: "blocked_url", message: "Private IP not allowed", requestID: "req-1")
                let data = try ReaderPodAPIClient.makeEncoder().encode(err)
                return (data, makeHTTPResponse(url: url, statusCode: 400))
            }

            let attempt = attemptCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                throw URLError(.notConnectedToInternet)
            }

            let dto = sampleLibraryItemDTO(note: "Read on flight")
            let resp = ImportResponseDTO(deduplicated: false, importJobID: "job-1", libraryItem: dto)
            let data = try ReaderPodAPIClient.makeEncoder().encode(resp)
            return (data, makeHTTPResponse(url: url, statusCode: 201))
        }

        let apiClient = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.readerpod.example/v1")!,
            tokenProvider: StaticAuthTokenProvider(token: "clerk_jwt_test_token"),
            transport: transport
        )
        let engine = OfflineImportSyncEngine(database: db, apiClient: apiClient)

        // Measure synchronous enqueue latency (< 1s Share Extension budget)
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            try engine.enqueueSave(
                url: "https://paulgraham.com/greatwork.html",
                savedVia: .shareExtension,
                tags: ["Essays"],
                note: "Read on flight",
                idempotencyKey: "share_ext_key_001"
            )
            try engine.enqueueSave(
                url: "http://127.0.0.1/internal",
                savedVia: .shareExtension,
                idempotencyKey: "bad_ssrf_key_001"
            )
        }
        #expect(elapsed < .seconds(1))
        #expect(try engine.pendingCount() == 2)

        // First flush: first item fails transiently (offline), second fails permanently (400)
        let firstReport = await engine.flushPendingImports()
        #expect(firstReport.succeeded.isEmpty)
        #expect(firstReport.deferredKeys == ["share_ext_key_001"])
        #expect(firstReport.permanentlyFailedKeys == ["bad_ssrf_key_001"])

        let remainingAfterFirst = try db.fetchPendingImports()
        #expect(remainingAfterFirst.count == 1)
        #expect(remainingAfterFirst.first?.idempotencyKey == "share_ext_key_001")
        #expect(remainingAfterFirst.first?.retryCount == 1)

        // Second flush (connectivity restored): succeeds idempotently with exact same Idempotency-Key
        let secondReport = await engine.flushPendingImports()
        #expect(secondReport.succeeded.count == 1)
        #expect(try engine.pendingCount() == 0)

        let stored = try db.fetchItem(id: "11111111-1111-1111-1111-111111111111")
        #expect(stored?.title == "How to Do Great Work")
        #expect(stored?.tags == ["essays", "craft"])

        let sentKeys = transport.recordedRequests
            .compactMap { $0.headers["Idempotency-Key"] }
            .filter { $0 == "share_ext_key_001" }
        #expect(sentKeys.count == 2)
    }

    // MARK: - ReaderPodAPIClient Contract Compliance

    @Test("ReaderPodAPIClient sends Clerk Bearer JWT, Idempotency-Key, and decodes OpenAPI v0.2.0 payloads")
    func apiClientContractCompliance() async throws {
        let transport = MockHTTPTransport { request in
            let url = request.url!
            let path = url.path
            let encoder = ReaderPodAPIClient.makeEncoder()

            if request.httpMethod == "POST", path.hasSuffix("/library/imports") {
                let body = ImportResponseDTO(deduplicated: true, importJobID: nil, libraryItem: sampleLibraryItemDTO())
                return (try encoder.encode(body), makeHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "GET", path.hasSuffix("/library/items") {
                let body = LibraryItemListResponseDTO(items: [sampleLibraryItemDTO()], nextCursor: "cur_2")
                return (try encoder.encode(body), makeHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "POST", path.hasSuffix("/library/items/bulk") {
                let body = BulkUpdateResponseDTO(updatedCount: 2)
                return (try encoder.encode(body), makeHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "GET", path.hasSuffix("/content") {
                let payload = ArticleContentPayload(
                    schemaVersion: 1,
                    articleID: "22222222-2222-2222-2222-222222222222",
                    contentVersion: 1,
                    detectedLanguage: "en",
                    blocks: [
                        ContentBlock(
                            locatorID: "blk_v1_0000_a591a6d4",
                            position: 0,
                            blockType: "paragraph",
                            plainText: "Hello World"
                        )
                    ],
                    transcript: nil
                )
                return (try encoder.encode(payload), makeHTTPResponse(url: url, statusCode: 200))
            }
            if request.httpMethod == "DELETE" {
                return (Data(), makeHTTPResponse(url: url, statusCode: 204))
            }
            let err = APIErrorResponse(code: "not_found", message: "Item not found", requestID: "req-404")
            return (try encoder.encode(err), makeHTTPResponse(url: url, statusCode: 404))
        }

        let client = ReaderPodAPIClient(
            baseURL: URL(string: "https://api.readerpod.example/v1")!,
            tokenProvider: ClosureAuthTokenProvider { "eyJ.clerk.jwt" },
            transport: transport
        )

        let imported = try await client.importContentUrl(
            ImportContentRequest(url: "https://paulgraham.com/greatwork.html", savedVia: .manual, tags: ["essays"]),
            idempotencyKey: "idem_12345678"
        )
        #expect(imported.deduplicated == true)

        let list = try await client.listLibraryItems(
            query: LibraryItemsQuery(state: .queue, favorite: true, tag: "essays", sort: .manual)
        )
        #expect(list.items.count == 1)
        #expect(list.nextCursor == "cur_2")

        let bulk = try await client.bulkUpdateLibraryItems(
            BulkUpdateLibraryItemsRequest(itemIDs: ["id-1", "id-2"], action: .archive)
        )
        #expect(bulk.updatedCount == 2)

        let content = try await client.getArticleContent(itemID: "11111111-1111-1111-1111-111111111111")
        #expect(content.blocks.first?.locatorID == "blk_v1_0000_a591a6d4")

        try await client.deleteLibraryItem(itemID: "11111111-1111-1111-1111-111111111111")

        // Verify Bearer JWT and Idempotency-Key headers were attached
        let firstReq = try #require(transport.recordedRequests.first)
        #expect(firstReq.headers["Authorization"] == "Bearer eyJ.clerk.jwt")
        #expect(firstReq.headers["Idempotency-Key"] == "idem_12345678")
    }

    // MARK: - WAL File-Backed DatabasePool & App Group Factory

    @Test("File-backed ReaderPodDatabase uses WAL mode and App Group factory opens shared container or fails cleanly")
    func walDatabasePoolAndAppGroupFactory() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-wal-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try ReaderPodDatabase.appGroup(
            identifier: "group.com.readerpod.shared",
            containerURLProvider: { _ in tempDir }
        )
        let journalMode = try db.dbWriter.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode")
        }
        #expect(journalMode?.lowercased() == "wal")

        #expect(throws: ReaderPodDatabaseError.appGroupContainerUnavailable(identifier: "group.invalid.nonexistent.test")) {
            _ = try ReaderPodDatabase.appGroup(
                identifier: "group.invalid.nonexistent.test",
                containerURLProvider: { _ in nil }
            )
        }
    }
}


@Test func privateSessionOwnerReceiptRequiresAuthorityAndNeverRegisters() async throws {
    let base = try #require(URL(string: "https://readerpod.example/v1"))
    let owner = "rp_owner_" + String(repeating: "f", count: 64)
    let other = "rp_owner_" + String(repeating: "a", count: 64)
    for (status, cache, vary, policy, billing, accepted) in [
        (200, "private, no-store", "Authorization", "readerpod-identity-v1", "user_OldCase123", true),
        (200, "private, no-store", "Authorization", "readerpod-identity-v1", owner, true),
        (200, "private, no-store", "Authorization", "readerpod-identity-v1", other, false),
        (200, "private, no-store", "Authorization", "readerpod-identity-v1", "reader@example.invalid", false),
        (200, "private, no-store", "Authorization", "old-policy", owner, false),
        (200, "public, max-age=60", "Authorization", "readerpod-identity-v1", owner, false),
        (200, "private, no-store", "Origin", "readerpod-identity-v1", owner, false),
        (404, "private, no-store", "Authorization", "readerpod-identity-v1", owner, false),
        (409, "private, no-store", "Authorization", "readerpod-identity-v1", owner, false),
        (503, "private, no-store", "Authorization", "readerpod-identity-v1", owner, false)
    ] {
        let transport = MockHTTPTransport { request in
            let url = try #require(request.url)
            let head = ["Cache-Control": cache, "Vary": vary]
            let reply = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: head))
            let json = ["policy": policy, "owner_handle": owner, "billing_identity": billing]
            return (try JSONSerialization.data(withJSONObject: json), reply)
        }
        let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"),
                                        transport: transport)
        if accepted {
            let receipt = try await client.sessionOwnerReceipt()
            #expect(receipt.ownerHandle == owner)
            #expect(receipt.billingIdentity == billing)
        } else {
            await #expect(throws: ReaderPodAPIError.self) { try await client.sessionOwnerReceipt() }
        }
        #expect(transport.recordedRequests.count == 1)
        #expect(transport.recordedRequests.first?.method == "GET")
        #expect(transport.recordedRequests.first?.url == "https://readerpod.example/v1/users/session/owner")
        #expect(transport.recordedRequests.first?.headers["Authorization"] == "Bearer fixture")
        #expect(transport.recordedRequests.first?.body == nil)
    }
}

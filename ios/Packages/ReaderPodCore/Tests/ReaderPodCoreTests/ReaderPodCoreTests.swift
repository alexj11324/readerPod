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
    state: LibraryState = .queue
) -> LibraryItemDTO {
    LibraryItemDTO(
        id: id,
        articleID: articleID,
        state: state,
        queueOrder: 1024,
        isPinned: false,
        isFavorite: false,
        tags: ["essays", "craft"],
        note: "Saved from iOS",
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

    @Test("Verified ordinary web Markdown remains reusable after reopening the saved database")
    func verifiedSavedMarkdownSurvivesStoreReopenWithoutChangingSave() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("cache.sqlite").path
        let itemID = "saved"; let articleID = "article"
        let url = "https://example.org/short"
        let body = "This is the genuine article, not an extraction placeholder."
        let item = LocalLibraryRecord(id: itemID, articleID: articleID, canonicalURL: url, title: "ID12345",
                                      note: "Keep note", accessState: "public_full", importStatus: "ready",
                                      contentVersion: 5, bodyCompleteness: "full")
        do {
            let store = LibraryStore(database: try ReaderPodDatabase.atPath(path))
            try store.upsert(item)
            #expect(try !store.hasVerifiedStoredWebMarkdown(itemID: itemID, articleID: articleID,
                                                           canonicalURL: url, contentVersion: 5))
            try store.saveArticleDocument(LocalArticleDocumentRecord(
                articleID: articleID, contentVersion: 5, contentFormat: "markdown_v1",
                markdownBody: body, contentSha256: LocatorBuilder.sha256Hex(body)
            ))
        }
        let reopened = LibraryStore(database: try ReaderPodDatabase.atPath(path))
        #expect(try reopened.hasVerifiedStoredWebMarkdown(itemID: itemID, articleID: articleID,
                                                         canonicalURL: url, contentVersion: 5))
        #expect(try !reopened.hasVerifiedStoredWebMarkdown(itemID: itemID, articleID: articleID,
                                                          canonicalURL: url, contentVersion: 4))
        #expect(try !reopened.hasVerifiedStoredWebMarkdown(itemID: itemID, articleID: articleID,
                                                          canonicalURL: url + "/changed", contentVersion: 5))
        var repairedMetadata = item
        repairedMetadata.title = "Correct publisher title"
        try reopened.upsert(repairedMetadata)
        #expect(try reopened.fetchItem(id: itemID)?.title == "Correct publisher title")
        #expect(try reopened.fetchItem(id: itemID)?.note == "Keep note")
        #expect(try reopened.fetchArticleDocument(articleID: articleID)?.markdownBody == body)
        #expect(try reopened.hasVerifiedStoredWebMarkdown(itemID: itemID, articleID: articleID,
                                                         canonicalURL: url, contentVersion: 5))
        var restricted = repairedMetadata
        restricted.accessState = "paywall_preview"
        try reopened.upsert(restricted)
        #expect(try !reopened.hasVerifiedStoredWebMarkdown(itemID: itemID, articleID: articleID,
                                                          canonicalURL: url, contentVersion: 5))
    }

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

            let dto = sampleLibraryItemDTO()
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

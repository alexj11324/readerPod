import Foundation
import Testing
@testable import ReaderPodCore

private final class LeakTestHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.handler = handler
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await handler(request)
    }
}

/// P1-6: Retain-cycle and memory-leak regression guards asserting `weak` deallocation
/// of core persistence stores, API clients, and sync actors after real workloads.
@Suite("ReaderPodCore Memory Leak & Retain-Cycle Tests")
struct MemoryLeakTests {

    @Test("ReaderPodDatabase and LibraryStore deallocate cleanly after CRUD and bulk-undo workload")
    func databaseAndLibraryStoreDeallocateCleanly() throws {
        weak var weakDatabase: ReaderPodDatabase?
        weak var weakStore: LibraryStore?

        try autoreleasepool {
            let database = try ReaderPodDatabase.inMemory()
            let store = LibraryStore(database: database)
            weakDatabase = database
            weakStore = store

            try store.upsert(
                LocalLibraryRecord(
                    id: "leak-1",
                    articleID: "art-leak-1",
                    canonicalURL: "https://example.com/leak-check-1",
                    title: "Memory Safety in Swift 6",
                    state: "queue",
                    queueOrder: 1000
                )
            )
            try store.upsert(
                LocalLibraryRecord(
                    id: "leak-2",
                    articleID: "art-leak-2",
                    canonicalURL: "https://example.com/leak-check-2",
                    title: "ARC Retain Cycles Explained",
                    state: "queue",
                    queueOrder: 2000
                )
            )

            _ = try store.performBulkAction(.addTags(["swift", "memory"]), itemIDs: ["leak-1", "leak-2"])
            _ = try store.undoLastBulkAction()
            let items = try store.fetchItems(state: .queue, sort: .manual)
            #expect(items.count == 2)
        }

        #expect(weakStore == nil, "LibraryStore retained a strong reference cycle and failed to deallocate.")
        #expect(weakDatabase == nil, "ReaderPodDatabase retained a strong reference cycle and failed to deallocate.")
    }

    @Test("ReaderPodAPIClient and HTTPTransport deallocate cleanly after async request")
    func apiClientAndTransportDeallocateCleanly() async throws {
        weak var weakTransport: LeakTestHTTPTransport?
        weak var weakClient: ReaderPodAPIClient?

        try await {
            let transport = LeakTestHTTPTransport { request in
                let url = request.url ?? URL(string: "https://api.readerpod.example/v1/imports")!
                let dto = LibraryItemDTO(
                    id: "11111111-1111-1111-1111-111111111111",
                    articleID: "22222222-2222-2222-2222-222222222222",
                    state: .queue,
                    queueOrder: 1024,
                    isPinned: false,
                    isFavorite: false,
                    tags: ["swift"],
                    note: "",
                    progressLocatorID: nil,
                    progressRatio: 0,
                    savedVia: .manual,
                    importStatus: .ready,
                    savedAt: Date(timeIntervalSince1970: 1_765_000_000),
                    article: ArticleSummaryDTO(
                        id: "22222222-2222-2222-2222-222222222222",
                        sourceType: .web,
                        canonicalURL: "https://example.com/memory-test",
                        sourceDomain: "example.com",
                        title: "Memory Test Article",
                        authors: ["Author"],
                        publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                        detectedLanguage: "en",
                        accessState: .publicFull,
                        fallbackReason: nil,
                        wordCount: 500,
                        durationSeconds: nil,
                        contentVersion: 1
                    )
                )
                let response = ImportResponseDTO(deduplicated: false, importJobID: "job-leak", libraryItem: dto)
                let data = try ReaderPodAPIClient.makeEncoder().encode(response)
                let httpResponse = HTTPURLResponse(
                    url: url,
                    statusCode: 201,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (data, httpResponse)
            }

            let baseURL = try #require(URL(string: "https://api.readerpod.example/v1"))
            let client = ReaderPodAPIClient(
                baseURL: baseURL,
                tokenProvider: StaticAuthTokenProvider(token: "test_token"),
                transport: transport
            )
            weakTransport = transport
            weakClient = client

            let result = try await client.importContentUrl(
                ImportContentRequest(url: "https://example.com/memory-test", savedVia: .manual),
                idempotencyKey: "leak_test_idem_001"
            )
            #expect(result.libraryItem.article.title == "Memory Test Article")
        }()

        #expect(weakClient == nil, "ReaderPodAPIClient retained a strong reference cycle and failed to deallocate.")
        #expect(weakTransport == nil, "HTTPTransport retained a strong reference cycle and failed to deallocate.")
    }

    @Test("OfflineImportSyncEngine deallocates cleanly after enqueue and flush cycle")
    func offlineImportSyncEngineDeallocatesCleanly() async throws {
        weak var weakDatabase: ReaderPodDatabase?
        weak var weakClient: ReaderPodAPIClient?
        weak var weakEngine: OfflineImportSyncEngine?

        try await {
            let database = try ReaderPodDatabase.inMemory()
            let transport = LeakTestHTTPTransport { request in
                let url = request.url ?? URL(string: "https://api.readerpod.example/v1/imports")!
                let dto = LibraryItemDTO(
                    id: "33333333-3333-3333-3333-333333333333",
                    articleID: "44444444-4444-4444-4444-444444444444",
                    state: .queue,
                    queueOrder: 512,
                    isPinned: false,
                    isFavorite: false,
                    tags: [],
                    note: "",
                    progressLocatorID: nil,
                    progressRatio: 0,
                    savedVia: .shareExtension,
                    importStatus: .ready,
                    savedAt: Date(timeIntervalSince1970: 1_765_000_000),
                    article: ArticleSummaryDTO(
                        id: "44444444-4444-4444-4444-444444444444",
                        sourceType: .web,
                        canonicalURL: "https://example.com/sync-leak-test",
                        sourceDomain: "example.com",
                        title: "Sync Engine Leak Test",
                        authors: ["Author"],
                        publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
                        detectedLanguage: "en",
                        accessState: .publicFull,
                        fallbackReason: nil,
                        wordCount: 300,
                        durationSeconds: nil,
                        contentVersion: 1
                    )
                )
                let response = ImportResponseDTO(deduplicated: false, importJobID: "job-sync-leak", libraryItem: dto)
                let data = try ReaderPodAPIClient.makeEncoder().encode(response)
                let httpResponse = HTTPURLResponse(
                    url: url,
                    statusCode: 201,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                return (data, httpResponse)
            }
            let baseURL = try #require(URL(string: "https://api.readerpod.example/v1"))
            let client = ReaderPodAPIClient(
                baseURL: baseURL,
                tokenProvider: StaticAuthTokenProvider(token: "test_token"),
                transport: transport
            )
            let engine = OfflineImportSyncEngine(database: database, apiClient: client)

            weakDatabase = database
            weakClient = client
            weakEngine = engine

            try engine.enqueueSave(
                url: "https://example.com/sync-leak-test",
                savedVia: .shareExtension,
                idempotencyKey: "sync_leak_key_001"
            )
            let report = await engine.flushPendingImports()
            #expect(report.succeeded.count == 1)
        }()

        #expect(weakEngine == nil, "OfflineImportSyncEngine actor retained a strong reference cycle and failed to deallocate.")
        #expect(weakClient == nil, "ReaderPodAPIClient retained a strong reference cycle via OfflineImportSyncEngine.")
        #expect(weakDatabase == nil, "ReaderPodDatabase retained a strong reference cycle via OfflineImportSyncEngine.")
    }
}

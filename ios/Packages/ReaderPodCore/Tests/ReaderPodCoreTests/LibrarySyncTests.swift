import Foundation
import GRDB
import Testing
@testable import ReaderPodCore

actor ReplicaTransport: HTTPTransport {
    private var script: [(Int, String)]
    private var calls: [URLRequest] = []

    init(_ script: [(Int, String)]) { self.script = script }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        calls.append(request)
        guard !script.isEmpty, let url = request.url else { throw LibrarySyncError.invalidPage }
        let (status, body) = script.removeFirst()
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else {
            throw LibrarySyncError.invalidPage
        }
        return (Data(body.utf8), response)
    }

    func requests() -> [URLRequest] { calls }
}

struct ReplicaFixture {
    let owner = "fixture-owner"
    let device = "device-library-test"
    let id = "11111111-1111-4111-8111-111111111111"
    let article = "22222222-2222-4222-8222-222222222222"
    let other = "33333333-3333-4333-8333-333333333333"
    let otherArticle = "44444444-4444-4444-8444-444444444444"

    func item(second: Bool = false, favorite: Bool = false, note: String = "", access: AccessState = .publicFull,
              revision: Int = 0, ratio: Double = 0) -> LibraryItemDTO {
        let aid = second ? otherArticle : article
        return LibraryItemDTO(
            id: second ? other : id, articleID: aid, state: .queue, isFavorite: favorite, note: note,
            progressRatio: ratio, readCompleted: false, readRevision: revision,
            savedVia: second ? .fileImport : .gmailOAuth, savedAt: Date(timeIntervalSince1970: 1234),
            article: ArticleSummaryDTO(id: aid, sourceType: second ? .epub : .newsletter,
                                       canonicalURL: "https://example.org/" + aid, sourceDomain: "example.org",
                                       title: "Book", accessState: access)
        )
    }

    func row(_ dto: LibraryItemDTO) throws -> String {
        String(decoding: try libraryWireEncoder().encode(dto), as: UTF8.self)
    }

    func snapshot(_ type: String, rows: String = "", next: String = "null", cursor: Int = 5) -> (Int, String) {
        (200, """
        {"snapshot_cursor":\(cursor),"entity_type":"\(type)","items":[\(rows)],"next_page_token":\(next),
         "capabilities":["library_note_cas_v1","reader_anchors_v1"]}
        """)
    }

    func pull(_ cursor: Int, changes: String = "", more: Bool = false) -> (Int, String) {
        (200, """
        {"resync_required":false,"min_valid_cursor":0,"next_cursor":\(cursor),"has_more":\(more),"changes":[\(changes)]}
        """)
    }

    func client(_ transport: ReplicaTransport) throws -> ReaderPodAPIClient {
        let url = try #require(URL(string: "https://unit.invalid/v1"))
        return ReaderPodAPIClient(baseURL: url, tokenProvider: StaticAuthTokenProvider(token: "fixture"), transport: transport)
    }

    func base(_ item: LibraryItemDTO? = nil) -> LibraryReplica {
        var state = LibraryReplica()
        state.ownerKey = owner
        state.cursor = 5
        state.inventoryDate = Date()
        state.items[id] = item ?? self.item()
        state.capabilities = ["library_note_cas_v1"]
        return state
    }

    func store() throws -> LibraryStore {
        let db = try ReaderPodDatabase.inMemory()
        try db.setShareRecipient(owner)
        return LibraryStore(database: db)
    }
}

@Test func libraryPaginationResumesPrivatelyThenCatchesUpAcrossSequenceGaps() async throws {
    let f = ReplicaFixture()
    let transport = ReplicaTransport([
        f.snapshot("library_item", rows: try f.row(f.item()), next: "\"A+B\""), (503, "{}"),
        f.snapshot("library_item", rows: try f.row(f.item(second: true))), f.snapshot("highlight"), f.snapshot("note"),
        f.pull(9, changes: """
            {"seq":9,"entity_type":"reading_progress","entity_id":"\(f.id)","operation":"upsert","entity_version":1,
             "payload":{"library_item_id":"\(f.id)","progress_locator_id":"S2","progress_ratio":0.6,
                        "read_revision":0,"is_completed":false}}
            """, more: true),
        f.pull(16, changes: """
            {"seq":16,"entity_type":"library_item","entity_id":"\(f.other)","operation":"delete","entity_version":1,
             "payload":{"id":"\(f.other)"}}
            """)
    ])
    let pull = LibraryPullSession(), client = try f.client(transport), epoch = UUID()
    do {
        _ = try await pull.restore(client: client, owner: f.owner, epoch: epoch, deviceID: f.device,
                                   from: nil, isCurrent: { true })
        Issue.record("Partial inventory must never reach the caller")
    } catch let error as ReaderPodAPIError {
        guard case .unexpectedStatusCode(503, _) = error else { throw error }
    }
    let actual = try await pull.restore(client: client, owner: f.owner, epoch: epoch, deviceID: f.device,
                                        from: nil, isCurrent: { true })
    #expect(actual.cursor == 16)
    #expect(actual.items.count == 1)
    #expect(actual.items[f.id]?.progressRatio == 0.6)
    #expect(actual.items[f.id]?.progressLocatorID == "S2")
    #expect(actual.items[f.id]?.savedVia == .gmailOAuth)
    #expect(actual.items[f.id]?.article.sourceType == .newsletter)
    let calls = await transport.requests()
    try #require(calls.count == 7)
    #expect(calls[1].url == calls[2].url)
    #expect(calls[1].url?.absoluteString.contains("page_token=A%2BB") == true)
    #expect(calls[5].url?.query?.contains("cursor=5") == true)
    #expect(calls[6].url?.query?.contains("cursor=9") == true)
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "Cache-Control") == "no-store" })
    #expect(calls.allSatisfy { $0.url?.path.hasPrefix("/v1/sync/") == true })
}

@Test func changedSnapshotRestartsBeforeAuthorizingAnEmptyInventory() async throws {
    let f = ReplicaFixture()
    let transport = ReplicaTransport([
        f.snapshot("library_item", rows: try f.row(f.item())), f.snapshot("highlight", cursor: 6),
        f.snapshot("library_item", cursor: 7), f.snapshot("highlight", cursor: 7), f.snapshot("note", cursor: 7),
        (200, "{\"items\":[],\"next_cursor\":null}"), f.pull(7)
    ])
    let restored = try await LibraryPullSession().restore(
        client: f.client(transport), owner: f.owner, epoch: UUID(), deviceID: f.device, from: f.base(),
        forceInventory: true, isCurrent: { true }
    )
    #expect(restored.cursor == 7)
    #expect(restored.items.isEmpty)
    let calls = await transport.requests()
    let paths = calls.compactMap { $0.url?.path }
    #expect(paths.contains("/v1/library/items"))
}

@Test func malformedOrRevokedLibraryPageCannotAdvanceTheCursor() async throws {
    let f = ReplicaFixture(), previous = f.base()
    let transport = ReplicaTransport([f.pull(99)])
    let client = try f.client(transport)
    await #expect(throws: LibrarySyncError.invalidPage) {
        try await LibraryPullSession().restore(client: client, owner: f.owner, epoch: UUID(), deviceID: f.device,
                                               from: previous, isCurrent: { true })
    }
    await #expect(throws: CancellationError.self) {
        try await LibraryPullSession().restore(client: client, owner: f.owner, epoch: UUID(), deviceID: f.device,
                                               from: previous, isCurrent: { false })
    }
    await #expect(throws: LibrarySyncError.staleCommit) {
        try await LibraryPullSession().restore(client: client, owner: "another-owner", epoch: UUID(), deviceID: f.device,
                                               from: previous, isCurrent: { true })
    }
    let calls = await transport.requests()
    #expect(calls.count == 1)
    #expect(previous.cursor == 5)
}

@Test func libraryCommitIsOwnerFencedGenerationCheckedAndPreservesDrafts() throws {
    let f = ReplicaFixture(), store = try f.store()
    let base = f.base(f.item(favorite: true, note: "original"))
    _ = try store.commitLibrary(base, owner: f.owner, deviceID: f.device, replacing: nil)
    try store.setNote(itemID: f.id, note: "local")
    let next = f.base(f.item(note: "peer"))
    try store.database.setShareRecipient("different")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.commitLibrary(next, owner: f.owner, deviceID: f.device, replacing: base)
    }
    #expect(try store.fetchItem(id: f.id)?.isFavorite == true)
    try store.database.setShareRecipient(f.owner)
    let projected = try store.commitLibrary(next, owner: f.owner, deviceID: f.device, replacing: base)
    let row = try #require(projected.records.first)
    #expect(row.note == "local")
    #expect(row.otherNote == "peer")
    #expect(!row.isFavorite)
    #expect(projected.hasPrivateDrafts)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.commitLibrary(f.base(), owner: f.owner, deviceID: f.device, replacing: base)
    }
    var erased = f.base()
    erased.removeItem(f.id)
    let held = try store.commitLibrary(erased, owner: f.owner, deviceID: f.device, replacing: next)
    #expect(held.records.first?.note == "local")
    #expect(held.records.first?.accessState == "metadata_only")
    #expect(held.records.first?.cachedContentText == "")
}

@Test func libraryTombstonesDoNotAdoptOrRemoveIndependentSaves() throws {
    let f = ReplicaFixture(), store = try f.store()
    try store.database.setShareRecipient("guest-v1")
    try store.upsert(LocalLibraryRecord(id: "offline", articleID: "offline-article",
                                       canonicalURL: f.item().article.canonicalURL, title: "Private draft"))
    try store.database.setShareRecipient(f.owner)
    let base = f.base()
    _ = try store.commitLibrary(base, owner: f.owner, deviceID: f.device, replacing: nil)
    var updated = f.base()
    updated.removeItem(f.id)
    updated.cursor = 6
    let result = try store.commitLibrary(updated, owner: f.owner, deviceID: f.device, replacing: base)
    #expect(result.removed == [f.id])
    #expect(try store.fetchItem(id: f.id) == nil)
    #expect(try store.fetchItem(id: "offline")?.title == "Private draft")
    #expect(try store.libraryReplica(owner: f.owner)?.cursor == 6)
}

@Test func libraryCoalescesGeometryWithoutFabricatingCompletionOrDroppingNoteCAS() throws {
    let f = ReplicaFixture(), store = try f.store()
    let state = f.base(f.item(note: "text"))
    _ = try store.commitLibrary(state, owner: f.owner, deviceID: f.device, replacing: nil)
    try store.updateProgress(itemID: f.id, locatorID: "head", ratio: 0.1)
    try store.setNote(itemID: f.id, note: "")
    try store.updateProgress(itemID: f.id, locatorID: "second", ratio: 0.9)
    try store.updateProgress(itemID: f.id, locatorID: "end", ratio: 1)
    let edits = try store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    try #require(edits.count == 2)
    #expect(edits[0].mutation.payload["base_note"] == .string("text"))
    #expect(edits[0].mutation.payload["note"] == .string(""))
    #expect(edits[1].mutation.payload["progress_ratio"] == .double(0.9))
    #expect(edits[1].mutation.payload["read_action"] == nil)
}

@Test func serverSearchPreservesLiteralPlusAndFiltersOnlyWithKnownScopes() async throws {
    let f = ReplicaFixture()
    let transport = ReplicaTransport([(200, """
        {"query":"C++","total":1,"search_continuity":"v1","next_page_token":null,
         "hits":[{"hit_type":"note","library_item_id":"\(f.id)","article_id":"\(f.article)",
           "locator_id":"S2","title":"Notes","authors":[],"state":"queue","snippet":"C++","score":11.5}]}
        """)])
    let result = try await f.client(transport).searchLibraryWindow(
        query: " C++ ", state: .queue, owner: f.owner, epoch: UUID()
    )
    #expect(result.page.hits.first?.locator_id == "S2")
    let calls = await transport.requests()
    #expect(calls.count == 1)
    let call = try #require(calls.first)
    #expect(call.httpMethod == "POST" && call.url?.path == "/v1/search" && call.url?.query == nil)
    let data = try #require(call.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(body["q"] as? String == "C++" && body["state"] as? String == "queue")
}

// Sanitized, synthetic PG17 + Django HTTP capture. Use all verifiable
// fields (including emoji, a linked note, and a deliberately absent range)
// from the real protocol, not a second Swift model used as an oracle.
private enum AnchorCapture {
    static let library = #"""
    {
      "capabilities": [
        "library_note_cas_v1",
        "reader_anchors_v1",
        "reader_anchors_v2"
      ],
      "snapshot_cursor": 5,
      "entity_type": "library_item",
      "next_page_token": null,
      "items": [
        {
          "id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
          "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
          "state": "queue",
          "queue_order": 1000.0,
          "is_pinned": false,
          "is_favorite": false,
          "tags": [
            "suncatcher"
          ],
          "note": "Cobaltbookmark",
          "progress_locator_id": null,
          "progress_ratio": 0.0,
          "is_completed": false,
          "read_revision": 0,
          "saved_via": "share_extension",
          "import_status": "ready",
          "saved_at": "2026-12-15T11:41:19.763882+00:00",
          "archived_at": null,
          "article": {
            "id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
            "source_type": "web",
            "canonical_url": "https://example.org/synthetic-catalog",
            "source_domain": "example.org",
            "title": "First Journey",
            "authors": [
              "Ada Dewfall"
            ],
            "published_at": null,
            "detected_language": "en",
            "access_state": "public_full",
            "fallback_reason": null,
            "word_count": 4,
            "duration_seconds": null,
            "content_version": 1
          }
        }
      ]
    }
    """#
    static let highlights = #"""
    {
      "capabilities": [
        "library_note_cas_v1",
        "reader_anchors_v1",
        "reader_anchors_v2"
      ],
      "snapshot_cursor": 5,
      "entity_type": "highlight",
      "next_page_token": null,
      "items": [
        {
          "kind": "highlight",
          "content_version": 1,
          "start_locator_id": "blk_v1_0000_72e070c7",
          "end_locator_id": "blk_v1_0000_72e070c7",
          "view_language": "zh-Hans",
          "view_mode": "translated",
          "track": "translation",
          "start_utf16": 3,
          "length_utf16": 2,
          "anchor_version": 2,
          "prefix_context": "前文 ",
          "suffix_context": "!",
          "client_created_at": "2026-12-14T07:00:00.000Z",
          "client_updated_at": "2026-12-14T07:00:00.012Z",
          "presentation_style": "underline",
          "is_legacy_track_inferred": false,
          "id": "ef2c67c4-6925-4781-a78d-2f9460ea2f97",
          "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
          "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
          "locator_id": "blk_v1_0000_72e070c7",
          "start_offset": 3,
          "end_offset": 5,
          "quoted_text": "🙂",
          "color": "pink",
          "version": 1,
          "created_at": "2026-12-15T11:41:19.790723+00:00",
          "updated_at": "2026-12-15T11:41:19.790731+00:00",
          "deleted_at": null
        },
        {
          "kind": "highlight",
          "content_version": 1,
          "start_locator_id": "blk_v1_0000_72e070c7",
          "end_locator_id": "blk_v1_0000_72e070c7",
          "view_language": "zh-Hans",
          "view_mode": "original",
          "track": null,
          "start_utf16": null,
          "length_utf16": null,
          "anchor_version": 2,
          "prefix_context": null,
          "suffix_context": null,
          "client_created_at": "2026-12-14T07:00:00.000Z",
          "client_updated_at": "2026-12-14T07:00:00.012Z",
          "presentation_style": "highlight",
          "is_legacy_track_inferred": true,
          "id": "81926901-4832-4098-af55-d159e77ab0f5",
          "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
          "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
          "locator_id": "blk_v1_0000_72e070c7",
          "start_offset": 0,
          "end_offset": 0,
          "quoted_text": "Quiverleaf",
          "color": "pink",
          "version": 1,
          "created_at": "2026-12-15T11:41:19.816570+00:00",
          "updated_at": "2026-12-15T11:41:19.816576+00:00",
          "deleted_at": null
        }
      ]
    }
    """#
    static let notes = #"""
    {
      "capabilities": [
        "library_note_cas_v1",
        "reader_anchors_v1",
        "reader_anchors_v2"
      ],
      "snapshot_cursor": 5,
      "entity_type": "note",
      "next_page_token": null,
      "items": [
        {
          "anchor_version": 2,
          "content_version": 1,
          "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
          "id": "0d1ddaa4-63ff-4370-8360-0cb4ef8e7af8",
          "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
          "highlight_id": "ef2c67c4-6925-4781-a78d-2f9460ea2f97",
          "locator_id": "blk_v1_0000_72e070c7",
          "body": "备注",
          "version": 1,
          "has_conflict": false,
          "conflict_merged_at": null,
          "created_at": "2026-12-15T11:41:19.803443+00:00",
          "updated_at": "2026-12-15T11:41:19.803448+00:00",
          "deleted_at": null
        }
      ]
    }
    """#
    static let pull = #"""
    {
      "resync_required": false,
      "min_valid_cursor": 0,
      "next_cursor": 5,
      "has_more": false,
      "changes": [
        {
          "seq": 3,
          "entity_type": "highlight",
          "entity_id": "ef2c67c4-6925-4781-a78d-2f9460ea2f97",
          "operation": "upsert",
          "entity_version": 1,
          "payload": {
            "id": "ef2c67c4-6925-4781-a78d-2f9460ea2f97",
            "kind": "highlight",
            "color": "pink",
            "track": "translation",
            "version": 1,
            "view_mode": "translated",
            "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
            "created_at": "2026-12-15T11:41:19.790723+00:00",
            "deleted_at": null,
            "end_offset": 5,
            "locator_id": "blk_v1_0000_72e070c7",
            "updated_at": "2026-12-15T11:41:19.790731+00:00",
            "quoted_text": "🙂",
            "start_utf16": 3,
            "length_utf16": 2,
            "start_offset": 3,
            "view_language": "zh-Hans",
            "anchor_version": 2,
            "end_locator_id": "blk_v1_0000_72e070c7",
            "prefix_context": "前文 ",
            "suffix_context": "!",
            "content_version": 1,
            "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
            "start_locator_id": "blk_v1_0000_72e070c7",
            "client_created_at": "2026-12-14T07:00:00.000Z",
            "client_updated_at": "2026-12-14T07:00:00.012Z",
            "presentation_style": "underline",
            "is_legacy_track_inferred": false
          },
          "origin_device_id": "fixturephone",
          "created_at": "2026-12-15T11:41:19.793Z"
        },
        {
          "seq": 4,
          "entity_type": "note",
          "entity_id": "0d1ddaa4-63ff-4370-8360-0cb4ef8e7af8",
          "operation": "upsert",
          "entity_version": 1,
          "payload": {
            "id": "0d1ddaa4-63ff-4370-8360-0cb4ef8e7af8",
            "body": "备注",
            "version": 1,
            "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
            "created_at": "2026-12-15T11:41:19.803443+00:00",
            "deleted_at": null,
            "locator_id": "blk_v1_0000_72e070c7",
            "updated_at": "2026-12-15T11:41:19.803448+00:00",
            "has_conflict": false,
            "highlight_id": "ef2c67c4-6925-4781-a78d-2f9460ea2f97",
            "anchor_version": 2,
            "content_version": 1,
            "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
            "conflict_merged_at": null
          },
          "origin_device_id": "fixturephone",
          "created_at": "2026-12-15T11:41:19.809Z"
        },
        {
          "seq": 5,
          "entity_type": "highlight",
          "entity_id": "81926901-4832-4098-af55-d159e77ab0f5",
          "operation": "upsert",
          "entity_version": 1,
          "payload": {
            "id": "81926901-4832-4098-af55-d159e77ab0f5",
            "kind": "highlight",
            "color": "pink",
            "track": null,
            "version": 1,
            "view_mode": "original",
            "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
            "created_at": "2026-12-15T11:41:19.816570+00:00",
            "deleted_at": null,
            "end_offset": 0,
            "locator_id": "blk_v1_0000_72e070c7",
            "updated_at": "2026-12-15T11:41:19.816576+00:00",
            "quoted_text": "Quiverleaf",
            "start_utf16": null,
            "length_utf16": null,
            "start_offset": 0,
            "view_language": "zh-Hans",
            "anchor_version": 2,
            "end_locator_id": "blk_v1_0000_72e070c7",
            "prefix_context": null,
            "suffix_context": null,
            "content_version": 1,
            "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
            "start_locator_id": "blk_v1_0000_72e070c7",
            "client_created_at": "2026-12-14T07:00:00.000Z",
            "client_updated_at": "2026-12-14T07:00:00.012Z",
            "presentation_style": "highlight",
            "is_legacy_track_inferred": true
          },
          "origin_device_id": "fixturephone",
          "created_at": "2026-12-15T11:41:19.818Z"
        }
      ]
    }
    """#
    static let payloads = #"""
    [
      {
        "anchor_version": 2,
        "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
        "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
        "content_version": 1,
        "locator_id": "blk_v1_0000_72e070c7",
        "kind": "highlight",
        "quoted_text": "🙂",
        "prefix_context": "前文 ",
        "suffix_context": "!",
        "start_utf16": 3,
        "length_utf16": 2,
        "track": "translation",
        "is_legacy_track_inferred": false,
        "presentation_style": "underline",
        "color": "pink",
        "view_language": "zh-Hans",
        "client_created_at": "2026-12-14T07:00:00.000Z",
        "client_updated_at": "2026-12-14T07:00:00.012Z",
        "base_note_versions": {}
      },
      {
        "anchor_version": 2,
        "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
        "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
        "content_version": 1,
        "locator_id": "blk_v1_0000_72e070c7",
        "highlight_id": "ef2c67c4-6925-4781-a78d-2f9460ea2f97",
        "base_highlight_version": 1,
        "body": "备注"
      },
      {
        "anchor_version": 2,
        "library_item_id": "c6ef63a7-39f6-4019-88f4-2c6f734a64d3",
        "article_id": "849faf7a-d5f2-429c-95f6-ee60f3254c8f",
        "content_version": 1,
        "locator_id": "blk_v1_0000_72e070c7",
        "kind": "highlight",
        "quoted_text": "Quiverleaf",
        "prefix_context": null,
        "suffix_context": null,
        "start_utf16": null,
        "length_utf16": null,
        "track": null,
        "is_legacy_track_inferred": true,
        "presentation_style": "highlight",
        "color": "pink",
        "view_language": "zh-Hans",
        "client_created_at": "2026-12-14T07:00:00.000Z",
        "client_updated_at": "2026-12-14T07:00:00.012Z",
        "base_note_versions": {}
      }
    ]
    """#

    static func restored(_ fixture: ReplicaFixture) async throws -> LibraryReplica {
        let transport = ReplicaTransport([(200, library), (200, highlights), (200, notes), fixture.pull(5)])
        return try await LibraryPullSession().restore(
            client: fixture.client(transport), owner: fixture.owner, epoch: UUID(), deviceID: fixture.device,
            from: nil, isCurrent: { true }
        )
    }

    static func translated(_ replica: LibraryReplica) throws -> HighlightRecord {
        let found = replica.highlights.values.first { $0.track == "translation" }
        let h = try #require(found)
        let created = try #require(h.clientCreatedAt)
        let updated = try #require(h.clientUpdatedAt)
        return HighlightRecord(
            id: h.id, libraryItemID: h.library_item_id, articleID: h.article_id, contentVersion: 1,
            startLocatorID: h.locator_id, startOffset: 3, endOffset: 5, quotedText: "🙂",
            prefixContext: "前文 ", suffixContext: "!", track: .translation, presentationStyle: .underline,
            noteBody: "备注", color: .pink, viewLanguage: "zh-Hans", viewMode: .fullTranslation,
            createdAt: created, updatedAt: updated
        )
    }

    static func receipt(_ id: String, seq: Int, duplicate: Bool = false) -> (Int, String) {
        let status = duplicate ? "duplicate_ignored" : "applied"
        return (200, """
        {"server_cursor":5,"results":[{"mutation_id":"\(id)","status":"\(status)",
          "server_seq":\(seq),"entity_version":1,"error_code":null}]}
        """)
    }

    static func decoded(_ request: URLRequest) throws -> LibraryEdit.Mutation {
        let data = try #require(request.httpBody)
        struct Payload: Decodable { let mutations: [LibraryEdit.Mutation] }
        let value = try ReaderPodAPIClient.makeDecoder().decode(Payload.self, from: data)
        try #require(value.mutations.count == 1)
        return value.mutations[0]
    }
}

@Test func pairedAnchorOfflineReplayAndStaleWritePreserveBothVersions() async throws {
    let f = ReplicaFixture(), store = try f.store()
    let paired = try await AnchorCapture.restored(f)
    let capturedNote = try #require(paired.notes.values.first)
    let row = try AnchorCapture.translated(paired)
    var starting = paired
    starting.highlights.removeAll()
    starting.notes.removeAll()
    starting.cursor = 2
    starting.generation = UUID()
    _ = try store.commitLibrary(starting, owner: f.owner, deviceID: f.device, replacing: nil)
    let first = try store.stageLibraryAnchor(row, owner: f.owner, explicitRange: true, inferredTrack: false,
                                             noteChanged: true)
    var later = row
    later.noteBody = "second offline edit"
    later.updatedAt.addTimeInterval(1)
    let second = try store.stageLibraryAnchor(later, owner: f.owner, explicitRange: true, inferredTrack: false,
                                              noteChanged: true)
    #expect(second.after == first.id)
    #expect(try store.hasPendingLibraryChanges(owner: f.owner))
    #expect(try !store.hasPendingLibraryChanges(owner: "other"))
    let reopened = LibraryStore(database: store.database)
    let portal = ReplicaTransport([
        AnchorCapture.receipt(first.id, seq: 3), AnchorCapture.receipt(first.noteOperationID, seq: 4),
        AnchorCapture.receipt(first.id, seq: 3, duplicate: true),
        AnchorCapture.receipt(first.noteOperationID, seq: 4, duplicate: true)
    ])
    let client = try f.client(portal)
    // Receipt received, app suspended before pull: retry the same operations, not new notes.
    _ = try await store.deliverLibraryEdits(client: client, owner: f.owner, deviceID: f.device,
                                             replica: starting, holdingDeletes: [], isCurrent: { true })
    let delivery = try await reopened.deliverLibraryEdits(
        client: client, owner: f.owner, deviceID: f.device,
        replica: starting, holdingDeletes: [], isCurrent: { true }
    )
    let calls = await portal.requests()
    try #require(calls.count == 4)
    #expect(calls.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer fixture" })
    let mutations = try calls.map(AnchorCapture.decoded)
    #expect(mutations[0] == mutations[2])
    #expect(mutations[1] == mutations[3])
    #expect(mutations[0].base_version == 0)
    #expect(mutations[1].entity_id == first.newNoteID)
    let expected = try JSONDecoder().decode([[String: JSONValue]].self, from: Data(AnchorCapture.payloads.utf8))
    #expect(mutations[0].payload == expected[0])
    #expect(mutations[1].payload == expected[1])
    #expect(delivery.through == 4)
    #expect(try reopened.libraryReplica(owner: f.owner)?.cursor == 2)
    let response = AnchorCapture.pull.replacingOccurrences(of: capturedNote.id, with: first.newNoteID)
    let pulled = try await LibraryPullSession().restore(
        client: f.client(ReplicaTransport([(200, response)])), owner: f.owner,
        epoch: UUID(), deviceID: f.device, from: starting, isCurrent: { true }
    )
    #expect(pulled.highlights == paired.highlights)
    #expect(pulled.notes[first.newNoteID]?.body == capturedNote.body)
    let next = try reopened.commitLibrary(pulled, owner: f.owner, deviceID: f.device,
                                          replacing: starting, delivery: delivery)
    #expect(next.hasMoreAnchors)
    let retained = try #require(next.anchors.first)
    #expect(retained.id == second.id)
    #expect(retained.after == nil)
    #expect(retained.version == 1)
    #expect(retained.noteVersions == [first.newNoteID: 1])
    #expect(retained.record.noteBody == later.noteBody)
    let rejected = ReplicaTransport([(200, """
        {"server_cursor":5,"results":[{"mutation_id":"\(retained.id)","status":"rejected","server_seq":null,
         "entity_version":null,"merged_payload":null,"error_code":"anchor_conflict"}]}
        """)])
    let stale = try await reopened.deliverLibraryEdits(
        client: f.client(rejected), owner: f.owner, deviceID: f.device, replica: pulled,
        holdingDeletes: [], isCurrent: { true }
    )
    #expect(stale.recheck)
    let attempts = await rejected.requests()
    try #require(attempts.count == 1)
    let rejectedMutation = try AnchorCapture.decoded(attempts[0])
    #expect(rejectedMutation.base_version == 1)
    #expect(rejectedMutation.payload["base_note_versions"] == .object([first.newNoteID: .int(1)]))
    var current = pulled
    current.generation = UUID()
    let collision = try reopened.commitLibrary(current, owner: f.owner, deviceID: f.device,
                                               replacing: pulled, delivery: stale)
    let held = try #require(collision.anchors.first)
    #expect(held.conflict)
    #expect(held.record.noteBody == later.noteBody)
    #expect(try reopened.libraryReplica(owner: f.owner)?.notes[first.newNoteID]?.body == "备注")
    #expect(throws: LibrarySyncError.staleCommit) {
        try reopened.resolveLibraryAnchorConflict(held, owner: "other", keepingCopy: false)
    }
    try reopened.resolveLibraryAnchorConflict(held, owner: f.owner, keepingCopy: true)
    let pending = try reopened.pendingLibraryAnchors(owner: f.owner)
    let copy = try #require(pending.first)
    #expect(copy.anchorID != first.anchorID)
    #expect(copy.version == 0)
    #expect(copy.record.noteBody == later.noteBody)
    #expect(!copy.conflict)
}

@Test func pairedAnchorMissingRangeRemainsMissingAndDeletesRemainUndoable() async throws {
    let f = ReplicaFixture(), store = try f.store()
    let paired = try await AnchorCapture.restored(f)
    let sparse = paired.highlights.values.first { $0.track == nil }
    let h = try #require(sparse)
    var row = try AnchorCapture.translated(paired)
    row.id = h.id
    row.quotedText = h.quoted_text
    row.presentationStyle = "highlight"
    row.startOffset = 0
    row.endOffset = 0
    row.prefixContext = nil
    row.suffixContext = nil
    row.track = "original"
    row.noteBody = ""
    var base = paired
    base.highlights.removeValue(forKey: row.id)
    _ = try store.commitLibrary(base, owner: f.owner, deviceID: f.device, replacing: nil)
    let pending = try store.stageLibraryAnchor(row, owner: f.owner, explicitRange: false, inferredTrack: true,
                                               noteChanged: false)
    let expected = try JSONDecoder().decode([[String: JSONValue]].self, from: Data(AnchorCapture.payloads.utf8))
    #expect(pending.highlightMutation().payload == expected[2])
    #expect(pending.matches(h))
    var legacy = base
    legacy.capabilities.remove("reader_anchors_v2")
    let transport = ReplicaTransport([])
    let skipped = try await store.deliverLibraryEdits(
        client: f.client(transport), owner: f.owner, deviceID: f.device, replica: legacy,
        holdingDeletes: [], isCurrent: { true }
    )
    #expect(skipped.hasLocalAnchors)
    let calls = await transport.requests()
    #expect(calls.isEmpty)
    let now = Date()
    row.deletedAt = now
    let removal = try store.stageLibraryAnchor(row, owner: f.owner, explicitRange: false, inferredTrack: true,
                                               noteChanged: false, undoUntil: now.addingTimeInterval(6))
    #expect(removal.isDeletion)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.undoLibraryAnchorDeletion(id: h.id, owner: "other", now: now)
    }
    try store.undoLibraryAnchorDeletion(id: h.id, owner: f.owner, now: now)
    let remaining = try store.pendingLibraryAnchors(owner: f.owner)
    #expect(remaining.first?.id == pending.id)
    try store.database.setShareRecipient("other")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.stageLibraryAnchor(row, owner: f.owner, explicitRange: false, inferredTrack: true, noteChanged: false)
    }
}

@Test func triageRejectsStaleScopeAndRollsBackFailedFirstWritesBeforeRetry() throws {
    let f = ReplicaFixture(), store = try f.store()
    let row = LocalLibraryRecord(id: "a", articleID: "article-a", canonicalURL: "https://example.org/Essay",
                                 title: "A", state: "queue", readOwnerKey: f.owner)
    var other = row
    other.id = "b"
    other.articleID = "article-b"
    other.state = "archive"
    try store.upsert(other)
    try store.database.setShareRecipient("another-owner")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.triage(itemID: row.id, to: .archive, expected: row)
    }
    try store.database.setShareRecipient(f.owner)
    try store.database.dbWriter.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_first_move BEFORE UPDATE ON local_library_items
            WHEN NEW.id = 'a' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END
            """)
    }
    #expect(throws: (any Error).self) {
        try store.triage(itemID: row.id, to: .archive, expected: row)
    }
    #expect(try store.fetchItem(id: row.id) == nil)
    #expect(try store.fetchItem(id: other.id)?.state == "archive")
    try store.database.dbWriter.write { db in try db.execute(sql: "DROP TRIGGER fail_first_move") }
    try store.triage(itemID: row.id, to: .archive, expected: row)
    #expect(try store.fetchItem(id: row.id)?.state == "archive")
    #expect(try store.fetchItem(id: other.id)?.state == "archive")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.triage(itemID: row.id, to: .queue, expected: row)
    }
    try store.database.setShareRecipient("another-owner")
    var otherPrincipal = row
    otherPrincipal.state = "archive"
    otherPrincipal.readOwnerKey = "another-owner"
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.triage(itemID: row.id, to: .queue, expected: otherPrincipal)
    }
    #expect(try store.fetchItem(id: row.id)?.readOwnerKey == f.owner)
    #expect(try store.fetchItem(id: row.id)?.state == "archive")
}

@Test func scopedSelectionNeverCommitsAPartialBatchOrWritesAnOldOwnersRow() throws {
    let f = ReplicaFixture(), store = try f.store()
    var state = f.base()
    state.items[f.other] = f.item(second: true)
    _ = try store.commitLibrary(state, owner: f.owner, deviceID: f.device, replacing: nil)
    let current = try store.fetchItem(id: f.id)
    let sibling = try store.fetchItem(id: f.other)
    let first = try #require(current)
    let second = try #require(sibling)
    var missing = second
    missing.id = UUID().uuidString.lowercased()
    #expect(throws: ReaderPodDatabaseError.itemNotFound(id: missing.id)) {
        try store.performBulkAction(.delete, itemIDs: [first.id, missing.id], expected: [first, missing])
    }
    #expect(try store.fetchItem(id: first.id) == first)
    #expect(try store.fetchItem(id: second.id) == second)
    #expect(try !store.hasPendingLibraryChanges(owner: f.owner))
    var changed = second
    changed.state = "archive"
    try store.upsert(changed)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.performBulkAction(.archive, itemIDs: [first.id, second.id], expected: [first, second])
    }
    #expect(try store.fetchItem(id: first.id)?.state == "queue")
    #expect(try !store.hasPendingLibraryChanges(owner: f.owner))
    try store.database.setShareRecipient("other")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.deleteItem(id: first.id, enqueueDeletion: true, expected: first)
    }
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.setFavorite(itemID: first.id, isFavorite: true, expected: first)
    }
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.updateProgress(itemID: first.id, locatorID: "P", ratio: 0.5, expected: first)
    }
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.setTags(itemID: first.id, tags: ["tag"], expected: first)
    }
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.saveLibraryOrders([first.id: 2], owner: f.owner, expected: [first])
    }
    #expect(try store.fetchItem(id: first.id) == first)
    #expect(try !store.hasPendingLibraryChanges(owner: f.owner))
    try store.database.setShareRecipient(f.owner)
    try store.setFavorite(itemID: first.id, isFavorite: true, expected: first)
    // Placement does not rewind the independent newer favorite. Deletion would.
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.deleteItem(id: first.id, enqueueDeletion: true, expected: first)
    }
    let batch = try store.performBulkAction(.archive, itemIDs: [first.id, second.id],
                                             expected: [first, changed])
    #expect(batch.updatedCount == 2)
    #expect(try store.fetchItem(id: first.id)?.isFavorite == true)
    #expect(try store.fetchItem(id: first.id)?.state == "archive")
    #expect(try store.fetchItem(id: second.id)?.state == "archive")
    #expect(!store.canUndoBulkAction)
    #expect(try store.hasPendingLibraryChanges(owner: f.owner))
}

@Test func pendingParentDeletionHoldsAllRelatedEditsUntilConfirmedOrUndone() async throws {
    let f = ReplicaFixture(), store = try f.store()
    let state = f.base()
    _ = try store.commitLibrary(state, owner: f.owner, deviceID: f.device, replacing: nil)
    let before = try store.setPinned(itemID: f.id, isPinned: true)
    try store.deleteItem(id: f.id, enqueueDeletion: true, expected: before)
    let heldTransport = ReplicaTransport([])
    let blocked = try await store.deliverLibraryEdits(client: f.client(heldTransport), owner: f.owner,
        deviceID: f.device, replica: state, holdingDeletes: [f.id], isCurrent: { true })
    #expect(!blocked.requiresPull)
    let calls = await heldTransport.requests()
    #expect(calls.isEmpty)
    let undone = try store.restoreLocalChange(field: .deletion, before: [before], applied: [:])
    #expect(undone == [f.id])
    #expect(try store.fetchItem(id: f.id)?.isPinned == true)
    let pending = try await store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    try #require(pending.count == 1)
    #expect(!pending[0].isDelete)
    #expect(pending[0].mutation.payload["is_pinned"] == .bool(true))
    try store.deleteItem(id: f.id, enqueueDeletion: true, expected: before)
    let removed = try await store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    let deletion = try #require(removed.last)
    #expect(deletion.isDelete)
    let transport = ReplicaTransport([(200, """
        {"server_cursor":6,"results":[{"mutation_id":"\(deletion.mutation.mutation_id)","status":"applied",
          "server_seq":6,"entity_version":2,"error_code":null}]}
        """)])
    let sent = try await store.deliverLibraryEdits(client: f.client(transport), owner: f.owner, deviceID: f.device,
                                                  replica: state, holdingDeletes: [], isCurrent: { true })
    let attempts = await transport.requests()
    try #require(attempts.count == 1)
    let mutation = try AnchorCapture.decoded(attempts[0])
    #expect(mutation.mutation_id == deletion.mutation.mutation_id)
    var absent = f.base()
    absent.removeItem(f.id)
    absent.cursor = 6
    _ = try store.commitLibrary(absent, owner: f.owner, deviceID: f.device, replacing: state, delivery: sent)
    #expect(try !store.hasPendingLibraryChanges(owner: f.owner))
    #expect(try store.fetchItem(id: f.id) == nil)
}

@Test func libraryWireUTCIsStableAcrossRoundTripAndMillisecondCarry() throws {
    let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    for sample in ["2026-12-14T07:00:00.012Z", "2026-12-14T07:00:00.999Z",
                   "1969-12-31T23:59:59.993Z", "1970-01-01T00:00:00.000Z"] {
        let date = try format.parse(sample)
        #expect(libraryWireTimestamp(date) == sample)
        let encoded = try libraryWireEncoder().encode(date)
        let parsed = try ReaderPodAPIClient.makeDecoder().decode(Date.self, from: encoded)
        #expect(libraryWireTimestamp(parsed) == sample)
    }
    let next = Date(timeIntervalSince1970: 0.9999)
    #expect(libraryWireTimestamp(next) == "1970-01-01T00:00:01.000Z")
}

@Test func bodyAndFTSAreIsolatedByOwnerSaveTierAndEdition() throws {
    let f = ReplicaFixture(), store = try f.store()
    let initial = f.base(f.item(note: "my note", access: .authorizedFull))
    _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
    var a = try #require(try store.fetchItem(id: f.id))
    #expect(a.bodyCompleteness == "empty")
    a.bodyCompleteness = "full"
    let block = ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: "ExclusiveCedar")
    let segment = TranscriptSegment(locatorID: "s1", startMS: 0, endMS: 300, text: "ExclusiveVoice")
    let doc = LocalArticleDocumentRecord(articleID: a.articleID, contentVersion: a.contentVersion,
                                         contentFormat: "markdown", markdownBody: "ExclusiveCedar")
    try store.cacheLibraryBody(for: a, blocks: [block], transcript: [segment], document: doc)
    var peer = a
    peer.id = f.other
    peer.readOwnerKey = "other"
    peer.note = "Private peer"
    peer.bodyCompleteness = "empty"
    try store.database.setShareRecipient("other")
    try store.upsert(peer)
    try store.database.setShareRecipient(f.owner)
    let body = try store.cachedLibraryBodies(for: [a, peer], owner: f.owner, includeMarkdown: true)
    #expect(body[f.id]?.blocks == [block])
    #expect(body[f.id]?.transcript == [segment])
    #expect(body[f.id]?.document?.markdownBody == "ExclusiveCedar")
    #expect(body[f.other] == nil)
    #expect(try store.searchOffline(query: "Exclusive", owner: f.owner).map(\.id) == [f.id])
    #expect(try store.searchOffline(query: "Exclusive").isEmpty)
    #expect(try store.searchOffline(query: "peer", owner: f.owner).isEmpty)
    #expect(throws: (any Error).self) {
        try store.cacheLibraryBody(for: a, blocks: [block, block], transcript: [])
    }
    #expect(try store.searchOffline(query: "ExclusiveVoice", owner: f.owner).map(\.id) == [f.id])
    try store.database.setShareRecipient("other")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cacheLibraryBody(for: a, blocks: [block], transcript: [])
    }
    #expect(try store.searchOffline(query: "Exclusive", owner: "other").isEmpty)
    peer.bodyCompleteness = "full"
    let otherBlock = ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: "OtherEdition")
    try store.cacheLibraryBody(for: peer, blocks: [otherBlock], transcript: [])
    #expect(try store.searchOffline(query: "OtherEdition", owner: "other").map(\.id) == [peer.id])
    try store.database.setShareRecipient(f.owner)
    var stale = a
    stale.contentVersion += 1
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cacheLibraryBody(for: stale, blocks: [block], transcript: [])
    }
    let revoked = f.base(f.item(note: "my note", access: .metadataOnly))
    _ = try store.commitLibrary(revoked, owner: f.owner, deviceID: f.device, replacing: initial)
    let hidden = try #require(try store.fetchItem(id: a.id))
    #expect(hidden.accessState == "metadata_only" && hidden.bodyCompleteness == "empty")
    #expect(try store.cachedLibraryBodies(for: [a, hidden], owner: f.owner, includeMarkdown: true).isEmpty)
    #expect(try store.fetchContentBlocks(articleID: a.bodyStorageKey).isEmpty)
    #expect(try store.fetchArticleDocument(articleID: a.bodyStorageKey) == nil)
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cacheLibraryBody(for: a, blocks: [block], transcript: [])
    }
    // Exercise an actual stale text cell from the legacy unscoped index.
    try store.database.dbWriter.write { db in
        try db.execute(sql: "UPDATE local_library_items SET cachedContentText='ExclusiveCedar' WHERE id=?",
                       arguments: [f.id])
    }
    #expect(try store.searchOffline(query: "Exclusive", owner: f.owner).isEmpty)
    let metadata = try store.searchOffline(query: "my note", owner: f.owner)
    #expect(metadata.map(\.id) == [f.id])
    #expect(metadata.first?.cachedContentText == "")
    try store.database.setShareRecipient("other")
    let retained = try store.cachedLibraryBodies(for: [peer], owner: "other", includeMarkdown: true)
    #expect(retained[f.other]?.blocks == [otherBlock])
}

@Test func resavePersistsItsOutboxAndCannotReapplyStaleNoteOrMove() throws {
    let f = ReplicaFixture(), store = try f.store()
    let initial = f.base(f.item(note: "old"))
    _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
    let old = try #require(try store.fetchItem(id: f.id))
    var edited = old
    edited.state = "archive"
    edited.isFavorite = true
    edited.note = "new"
    edited.tags = ["research"]
    try store.amendLibrarySave(expected: old, proposed: edited)
    let row = try #require(try store.fetchItem(id: f.id))
    #expect(row.note == "new" && row.noteLineage.pending && row.state == "archive" && row.isFavorite)
    let edits = try store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    #expect(edits.count == 2)
    #expect(edits.last?.mutation.payload["base_note"] == .string("old"))
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.amendLibrarySave(expected: old, proposed: old)
    }
    #expect(try store.fetchItem(id: f.id)?.note == "new")
}

@Test func legacyUnconfirmedLocalBlocksStayVisibleUntilIdentityIsAmbiguous() throws {
    let f = ReplicaFixture(), queue = try DatabaseQueue()
    try ReaderPodDatabase.migrator.migrate(queue, upTo: "v15_verified_share_handoff")
    let legacy = LocalLibraryRecord(id: "local", articleID: f.article, canonicalURL: "https://example.org/local",
                                    title: "Local", readOwnerKey: f.owner)
    let block = ContentBlock(locatorID: "a", position: 0, blockType: "paragraph", plainText: "LegacyLocal")
    try queue.write { db in
        try legacy.insert(db)
        try LocalContentBlockRecord(articleID: legacy.articleID, block: block).insert(db)
    }
    let store = LibraryStore(database: try ReaderPodDatabase(dbWriter: queue))
    try store.database.setShareRecipient(f.owner)
    var row = legacy
    let first = try store.cachedLibraryBodies(for: [row], owner: f.owner, includeMarkdown: false)
    #expect(first[row.id]?.blocks == [block])
    row.id = "other"
    row.readOwnerKey = "other"
    try store.database.setShareRecipient("other")
    try store.upsert(row)
    #expect(try store.cachedLibraryBodies(for: [row], owner: "other", includeMarkdown: false).isEmpty)
    #expect(try store.fetchContentBlocks(articleID: f.article) == [block])
}

@Test func articleNoteReviewUsesExactPeerBaseWithoutReplacingEitherDraftSilently() throws {
    for resolution in [LibraryNoteResolution.thisDevice, .synced, .both] {
        let f = ReplicaFixture(), store = try f.store()
        let old = f.base(f.item(note: "before"))
        let peer = f.base(f.item(note: "written elsewhere"))
        _ = try store.commitLibrary(old, owner: f.owner, deviceID: f.device, replacing: nil)
        try store.setNote(itemID: f.id, note: "offline")
        let edits = try store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
        var rejected = LibraryDelivery()
        rejected.acknowledged = Set(edits.map { $0.mutation.mutation_id })
        rejected.hasConflict = true
        _ = try store.commitLibrary(peer, owner: f.owner, deviceID: f.device, replacing: old, delivery: rejected)
        let pair = try #require(try store.fetchItem(id: f.id))
        #expect(pair.note == "offline" && pair.otherNote == "written elsewhere")
        try store.database.setShareRecipient("someone else")
        #expect(throws: LibrarySyncError.staleCommit) {
            try store.resolveLibraryNote(expected: pair, choice: resolution)
        }
        try store.database.setShareRecipient(f.owner)
        let resolved = try store.resolveLibraryNote(expected: pair, choice: resolution)
        #expect(resolved.otherNote == nil)
        let outbox = try store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
        switch resolution {
        case .synced:
            #expect(outbox.isEmpty && resolved.note == "written elsewhere" && !resolved.noteLineage.pending)
        case .thisDevice, .both:
            #expect(outbox.count == 1)
            #expect(outbox.first?.mutation.payload["base_note"] == .string("written elsewhere"))
            #expect(outbox.first?.mutation.payload["note"] == .string(resolved.note))
            if case .both = resolution { #expect(resolved.note == "offline\n\nwritten elsewhere") }
            else { #expect(resolved.note == "offline") }
        }
        #expect(throws: LibrarySyncError.staleCommit) {
            try store.resolveLibraryNote(expected: pair, choice: .synced)
        }
    }
}

@Test func oversizedNotesRemainLocalWithoutPreventingOtherDelivery() throws {
    let f = ReplicaFixture(), store = try f.store()
    let initial = f.base(f.item(note: "original"))
    _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
    let text = String(repeating: "👨‍👩‍👦", count: 801)
    #expect(text.count == 801 && !NoteLineage.canSynchronize(text))
    #expect(NoteLineage.canSynchronize(String(repeating: "💡", count: 4_000)))
    try store.setNote(itemID: f.id, note: text)
    try store.setFavorite(itemID: f.id, isFavorite: true)
    let edits = try store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    #expect(edits.count == 1 && edits.first?.mutation.payload["is_favorite"] == .bool(true))
    let next = f.base(f.item(note: "original"))
    _ = try store.commitLibrary(next, owner: f.owner, deviceID: f.device, replacing: initial)
    let held = try #require(try store.fetchItem(id: f.id))
    #expect(held.note == text && held.otherNote == "original")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.resolveLibraryNote(expected: held, choice: .thisDevice)
    }
    try store.setNote(itemID: f.id, note: "shorter")
    let corrected = try #require(try store.fetchItem(id: f.id))
    let resolved = try store.resolveLibraryNote(expected: corrected, choice: .thisDevice)
    #expect(resolved.note == "shorter" && resolved.noteLineage.pending)
    let ready = try store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
    #expect(ready.last?.mutation.payload["base_note"] == .string("original"))
}

@Test func laterArticleNoteUndoSurvivesEarlierReceiptOwnerChangeAndPeerConflict() async throws {
    // A→B, first delivery returns but has not committed yet. The user restores
    // A (including clearing to the original empty text). A is now a newer edit,
    // even though it happens to match a previously acknowledged digest.
    for original in ["", "prior text"] {
        let f = ReplicaFixture(), store = try f.store()
        let old = f.base(f.item(note: original))
        _ = try store.commitLibrary(old, owner: f.owner, deviceID: f.device, replacing: nil)
        try store.setNote(itemID: f.id, note: "middle")
        let queued = try await store.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
        let first = try #require(queued.first)
        let push = ReplicaTransport([(200, """
            {"server_cursor":6,"results":[{"mutation_id":"\(first.mutation.mutation_id)","status":"applied",
             "server_seq":6,"entity_version":2,"error_code":null}]}
            """)])
        let receipt = try await store.deliverLibraryEdits(
            client: f.client(push), owner: f.owner, deviceID: f.device, replica: old,
            holdingDeletes: [], isCurrent: { true }
        )
        try store.setNote(itemID: f.id, note: original)
        var middle = f.base(f.item(note: "middle"))
        middle.cursor = 6
        try store.database.setShareRecipient("other")
        #expect(throws: LibrarySyncError.staleCommit) {
            try store.commitLibrary(middle, owner: f.owner, deviceID: f.device, replacing: old, delivery: receipt)
        }
        try store.database.setShareRecipient(f.owner)
        let accepted = try store.commitLibrary(middle, owner: f.owner, deviceID: f.device, replacing: old, delivery: receipt)
        let local = try #require(accepted.records.first)
        #expect(local.note == original && local.noteLineage.pending)
        #expect(local.otherNote == nil)
        let reopened = LibraryStore(database: store.database)
        let tail = try await reopened.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
        try #require(tail.count == 1)
        let retry = tail[0].mutation
        #expect(retry.payload["base_note"] == .string("middle"))
        #expect(retry.payload["note"] == .string(original))
        let reject = ReplicaTransport([(200, """
            {"server_cursor":7,"results":[{"mutation_id":"\(retry.mutation_id)","status":"rejected",
             "server_seq":null,"entity_version":null,"error_code":"note_conflict"}]}
            """)])
        let conflict = try await reopened.deliverLibraryEdits(
            client: f.client(reject), owner: f.owner, deviceID: f.device, replica: middle,
            holdingDeletes: [], isCurrent: { true }
        )
        #expect(conflict.hasConflict && conflict.recheck)
        var peer = f.base(f.item(note: "changed elsewhere"))
        peer.cursor = 7
        let held = try reopened.commitLibrary(peer, owner: f.owner, deviceID: f.device,
                                               replacing: middle, delivery: conflict)
        let pair = try #require(held.records.first)
        #expect(held.hasPrivateDrafts && pair.note == original && pair.otherNote == "changed elsewhere")
        let resolved = try reopened.resolveLibraryNote(expected: pair, choice: .thisDevice)
        #expect(resolved.note == original && resolved.noteLineage.pending && resolved.otherNote == nil)
        let outbox = try await reopened.database.dbWriter.read { db in try LibraryEdit.pending(db, owner: f.owner) }
        #expect(outbox.first?.mutation.payload["base_note"] == .string("changed elsewhere"))
        #expect(outbox.first?.mutation.payload["note"] == .string(original))
    }
}

@Test func completedPodcastTranscriptSurvivesOrdinarySourceChangeButNotAccessLoss() throws {
    let f = ReplicaFixture(), store = try f.store()
    func episode(version: Int = 1, access: AccessState = .publicFull, media: String? = nil) -> LibraryItemDTO {
        LibraryItemDTO(
            id: f.id, articleID: f.article, state: .queue, note: "Notebook is independent",
            readRevision: 0, savedVia: .manual, importStatus: .ready,
            article: ArticleSummaryDTO(
                id: f.article, sourceType: .podcast, canonicalURL: "https://example.org/podcast",
                audioEnclosureURL: media, sourceDomain: "example.org", title: "Two readers",
                accessState: access, contentVersion: version
            )
        )
    }
    let initial = f.base(episode(media: "https://example.org/original.mp3"))
    _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
    var saved = try #require(try store.fetchItem(id: f.id))
    saved.bodyCompleteness = "full"
    saved.transcriptSource = TranscriptSourceKind.rssTranscript.rawValue
    let cues = [
        TranscriptSegment(locatorID: "speaker-a", startMS: 125, endMS: 1300, speaker: "Sam", text: "Test opening"),
        TranscriptSegment(locatorID: "speaker-b", startMS: 1360, endMS: 2680, speaker: "Jo", text: "Test answer"),
    ]
    let unwanted = ContentBlock(locatorID: "old-summary", position: 0, blockType: "paragraph", plainText: "old")
    try store.cacheLibraryBody(for: saved, blocks: [unwanted], transcript: cues)
    let changed = f.base(episode(version: 2))
    _ = try store.commitLibrary(changed, owner: f.owner, deviceID: f.device, replacing: initial)
    let current = try #require(try store.fetchItem(id: f.id))
    let reused = try store.cachedLibraryBodies(for: [current], owner: f.owner, includeMarkdown: false)
    #expect(reused[f.id]?.transcript == cues)
    #expect(reused[f.id]?.blocks == [])
    #expect(current.transcriptSource == TranscriptSourceKind.rssTranscript.rawValue)
    #expect(current.audioEnclosureURL == nil)
    #expect(current.note == "Notebook is independent")
    try store.database.setShareRecipient("different-owner")
    #expect(throws: LibrarySyncError.staleCommit) {
        try store.cachedLibraryBodies(for: [current], owner: f.owner, includeMarkdown: false)
    }
    try store.database.setShareRecipient(f.owner)
    let legalRestriction = f.base(episode(version: 2, access: .metadataOnly))
    _ = try store.commitLibrary(legalRestriction, owner: f.owner, deviceID: f.device, replacing: changed)
    let hidden = try #require(try store.fetchItem(id: f.id))
    #expect(try store.cachedLibraryBodies(for: [current, hidden], owner: f.owner, includeMarkdown: false).isEmpty)
    #expect(hidden.note == "Notebook is independent")
}

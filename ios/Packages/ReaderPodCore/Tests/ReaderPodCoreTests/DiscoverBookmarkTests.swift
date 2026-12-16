import Foundation
import Testing
@testable import ReaderPodCore

/// Real synthetic matched Worker/PG wire receipts. The original request
/// explicitly failed; no receipt below permits us to import the full article.
private struct BookmarkWire {
    let host = ReplicaFixture()
    let source = "https://example.org/essays/sunflower"
    let version = "719c8968c559104dfd010f363db0982cc0f12f03998855591c21f7d5d29129ca"
    let provisional = "discover-pending-12121212-3434-4343-abcd-111111111111"
    let item = "7d55f9e3-3194-4219-ae73-f88a8d941f54"
    let offer = #"{"canonical_url":"https://example.org/essays/sunflower","code":"discover_link_only","message":"Only the publisher link can be saved. No article copy will be saved.","publication_version":"719c8968c559104dfd010f363db0982cc0f12f03998855591c21f7d5d29129ca","request_id":null,"save_mode":"link_only"}"#
    let accepted = #"{"deduplicated":false,"import_job_id":"6ff12d68-9e9e-433b-868f-818f8e0045f9","library_item":{"article":{"access_state":"metadata_only","audio_enclosure_url":null,"authors":[],"canonical_url":"https://example.org/essays/sunflower","content_version":1,"detected_language":"en","duration_seconds":null,"fallback_reason":null,"id":"00674188-b902-407c-a898-4f97f55312d8","published_at":"2026-10-16T18:58:00.065Z","source_domain":"example.org","source_type":"web","title":"From the archive","word_count":1125},"article_id":"00674188-b902-407c-a898-4f97f55312d8","id":"7d55f9e3-3194-4219-ae73-f88a8d941f54","import_status":"fallback","is_completed":false,"is_favorite":false,"is_pinned":false,"note":"","progress_locator_id":null,"progress_ratio":0,"queue_order":1000,"read_revision":0,"save_mode":"link_only","saved_at":"2026-12-15T18:58:03.397Z","saved_via":"manual","state":"queue","tags":[]},"publication_version":"719c8968c559104dfd010f363db0982cc0f12f03998855591c21f7d5d29129ca","save_mode":"link_only"}"#
    let replay = #"{"deduplicated":true,"import_job_id":"6ff12d68-9e9e-433b-868f-818f8e0045f9","library_item":{"article":{"access_state":"metadata_only","audio_enclosure_url":null,"authors":[],"canonical_url":"https://example.org/essays/sunflower","content_version":1,"detected_language":"en","duration_seconds":null,"fallback_reason":null,"id":"00674188-b902-407c-a898-4f97f55312d8","published_at":"2026-10-16T18:58:00.065Z","source_domain":"example.org","source_type":"web","title":"From the archive","word_count":1125},"article_id":"00674188-b902-407c-a898-4f97f55312d8","id":"7d55f9e3-3194-4219-ae73-f88a8d941f54","import_status":"fallback","is_completed":false,"is_favorite":false,"is_pinned":false,"note":"","progress_locator_id":null,"progress_ratio":0,"queue_order":1000,"read_revision":0,"save_mode":"link_only","saved_at":"2026-12-15T18:58:03.397Z","saved_via":"manual","state":"queue","tags":[]},"publication_version":"719c8968c559104dfd010f363db0982cc0f12f03998855591c21f7d5d29129ca","save_mode":"link_only"}"#
    let inventory = #"{"article":{"access_state":"metadata_only","audio_enclosure_url":null,"authors":[],"canonical_url":"https://example.org/essays/sunflower","content_version":1,"detected_language":"en","duration_seconds":null,"fallback_reason":null,"id":"00674188-b902-407c-a898-4f97f55312d8","published_at":"2026-10-16T18:58:00.065Z","source_domain":"example.org","source_type":"web","title":"From the archive","word_count":1125},"article_id":"00674188-b902-407c-a898-4f97f55312d8","id":"7d55f9e3-3194-4219-ae73-f88a8d941f54","import_status":"fallback","is_completed":false,"is_favorite":false,"is_pinned":false,"note":"","progress_locator_id":null,"progress_ratio":0,"queue_order":1000,"read_revision":0,"save_mode":"link_only","saved_at":"2026-12-15T18:58:03.397Z","saved_via":"manual","state":"queue","tags":[]}"#
    let signed = #"{"archived_at":null,"article":{"access_state":"metadata_only","audio_enclosure_url":null,"authors":[],"canonical_url":"https://example.org/essays/sunflower","content_version":1,"detected_language":"en","duration_seconds":null,"fallback_reason":null,"id":"00674188-b902-407c-a898-4f97f55312d8","published_at":"2026-10-16T18:58:00.065Z","source_domain":"example.org","source_type":"web","title":"From the archive","word_count":1125},"article_id":"00674188-b902-407c-a898-4f97f55312d8","id":"7d55f9e3-3194-4219-ae73-f88a8d941f54","import_status":"fallback","is_completed":false,"is_favorite":false,"is_pinned":false,"note":"","progress_locator_id":null,"progress_ratio":0,"queue_order":1000,"read_revision":0,"save_mode":"link_only","saved_at":"2026-12-15T18:58:03.397520+00:00","saved_via":"manual","state":"queue","tags":[]}"#
    let denied = #"{"code":"discover_unavailable","message":"Cannot verify this edition."}"#

    func setup() throws -> LibraryStore {
        let store = try host.store()
        var empty = host.base()
        empty.items = [:]
        empty.capabilities.insert("discover_save_v1")
        _ = try store.commitLibrary(empty, owner: host.owner, deviceID: host.device, replacing: nil)
        let local = LocalLibraryRecord(
            id: provisional, articleID: host.article, canonicalURL: source, title: "My copy",
            queueOrder: 50, note: "Personal note", readOwnerKey: host.owner, bodyCompleteness: "full"
        )
        let condition = try #require(DiscoverSaveCondition(source: source, advertisedVersion: version))
        try store.stageDiscoverSave(local, owner: host.owner, cardCondition: condition)
        return store
    }

    func deliver(
        _ source: LibraryStore, _ client: ReaderPodAPIClient, _ choice: DiscoverLinkChoice? = nil,
        valid: Bool = true, manual: Bool = false
    ) async throws -> LibraryDelivery {
        let store = LibraryStore(database: source.database)
        let live = try #require(try store.libraryReplica(owner: host.owner))
        return try await store.deliverDiscoverSaves(
            client: client, owner: host.owner, replica: live, holdingDeletes: [], in: LibraryDelivery(),
            retryManually: manual, acceptingLink: choice, isCurrent: { valid }
        )
    }

    func commit(_ store: LibraryStore, _ d: LibraryDelivery, inventory: String? = nil) throws -> LibraryProjection {
        let old = try #require(try store.libraryReplica(owner: host.owner))
        var fresh = old
        if let inventory {
            let record = try ReaderPodAPIClient.makeDecoder().decode(LibraryItemDTO.self, from: Data(inventory.utf8))
            fresh.items[record.id] = record
            fresh.cursor += 1
        }
        return try store.commitLibrary(fresh, owner: host.owner, deviceID: host.device, replacing: old, delivery: d)
    }
}

@Test func approvedDiscoverBookmarkOnlyAfterOneMoreTapRequiresTwoReceiptsAndNeverReads() async throws {
    let f = BookmarkWire()
    for response in [(201, f.accepted), (200, f.replay)] {
        let store = try f.setup()
        let transport = ReplicaTransport([(409,f.offer), response])
        let client = try f.host.client(transport)
        let first = try await f.deliver(store, client)
        #expect(first.hasDeferredSaves && !first.requiresPull && !first.discoverRetryRequired)
        let prompt = try #require(try f.commit(store, first).pendingLinks.first)
        #expect(prompt.id == f.provisional && !prompt.isRetry && !prompt.belongs(to: "other"))
        let held = try #require(try store.fetchItem(id: f.provisional))
        #expect(held.accessState == "metadata_only" && held.cachedContentText.isEmpty && held.note == "Personal note")
        _ = try await f.deliver(store, client)
        _ = try await f.deliver(store, client, manual: true)
        let before = await transport.requests()
        #expect(before.count == 1 && before.first?.value(forHTTPHeaderField: "Idempotency-Key") == f.provisional)
        let proof = try await f.deliver(store, client, prompt)
        #expect(proof.requiresPull && proof.recheck)
        #expect(try store.fetchItem(id: f.item) == nil)
        let requests = await transport.requests()
        #expect(requests.count == 2)
        let follow = try #require(requests.last)
        let key = try #require(follow.value(forHTTPHeaderField: "Idempotency-Key"))
        #expect(key.hasPrefix("discover-link-") && key != f.provisional && key == key.lowercased())
        #expect(follow.url?.path == "/v1/library/imports")
        let json = try #require(try JSONSerialization.jsonObject(with: follow.httpBody ?? Data()) as? [String: Any])
        #expect(Set(json.keys) == Set(["url","saved_via","from_discover","publication_version"]))
        #expect(json["url"] as? String == f.source && json["saved_via"] as? String == "discover_link_v1")
        #expect(json["from_discover"] as? Bool == true && json["publication_version"] as? String == f.version)
        let finished = try f.commit(store, proof, inventory: response.0 == 201 ? f.inventory : f.signed)
        #expect(finished.pendingLinks.isEmpty && finished.discoverBindings[f.provisional]?.itemID == f.item)
        #expect(try store.fetchItem(id: f.provisional) == nil)
        let saved = try #require(try store.fetchItem(id: f.item))
        #expect(saved.readRevision == 0 && !saved.isCompleted && saved.note == "Personal note")
        #expect(saved.importStatus == "fallback" && saved.accessState == "metadata_only" && saved.cachedContentText.isEmpty)
        #expect(try store.pendingReading(owner: f.host.owner, after: 0).isEmpty)
    }
}

@Test func discoverBookmarkRejectsSwappedProofOldFormatAndUnverifiedOffer() async throws {
    let f = BookmarkWire()
    for bad in [f.offer.replacingOccurrences(of: f.version, with: String(repeating: "f", count: 64)),
                f.offer.replacingOccurrences(of: f.source, with: f.source + "?other"),
                f.offer.replacingOccurrences(of: "save_mode", with: "old_save_mode"), f.denied] {
        let store = try f.setup()
        let transport = ReplicaTransport([(409,bad)])
        let client = try f.host.client(transport)
        let d = try await f.deliver(store, client)
        #expect(try f.commit(store, d).pendingLinks.isEmpty)
        _ = try await f.deliver(store, client, manual: true)
        #expect(await transport.requests().count == 1)
    }
}

@Test func discoverBookmarkUnknownDispatchPreservesIDAndRequiresCurrentOwnerAndExplicitRetry() async throws {
    let f = BookmarkWire(), store = try f.setup()
    let transport = ReplicaTransport([(409,f.offer), (503,"{}"), (200,f.replay)])
    let client = try f.host.client(transport)
    let result = try await f.deliver(store, client)
    let first = try #require(try f.commit(store, result).pendingLinks.first)
    await #expect(throws: CancellationError.self) { _ = try await f.deliver(store, client, first, valid: false) }
    try store.database.setShareRecipient("other")
    await #expect(throws: LibrarySyncError.staleCommit) { _ = try await f.deliver(store, client, first) }
    try store.database.setShareRecipient(f.host.owner)
    #expect(await transport.requests().count == 1)
    let failure = try await f.deliver(store, client, first)
    let retry = try #require(try f.commit(store, failure).pendingLinks.first)
    #expect(retry.isRetry && retry != first)
    _ = try await f.deliver(store, client, first)
    _ = try await f.deliver(store, client, manual: true)
    #expect(await transport.requests().count == 2)
    let positive = try await f.deliver(store, client, retry)
    let calls = await transport.requests()
    try #require(calls.count == 3)
    #expect(calls[1].httpBody == calls[2].httpBody)
    #expect(calls[1].value(forHTTPHeaderField: "Idempotency-Key") == calls[2].value(forHTTPHeaderField: "Idempotency-Key"))
    let mismatched = f.signed.replacingOccurrences(of: "save_mode", with: "legacy_mode")
    let notBound = try f.commit(store, positive, inventory: mismatched)
    #expect(notBound.discoverBindings[f.provisional] == nil && !notBound.pendingLinks.isEmpty)
    #expect(try store.fetchItem(id: f.provisional)?.note == "Personal note")
}

@Test func discoverBookmarkNeverClaimsFullReceiptOrSilentlyRearmsAfterWithdrawal() async throws {
    let f = BookmarkWire()
    for bad in [(200,f.accepted.replacingOccurrences(of: "metadata_only", with: "public_full")),
                (200,f.accepted.replacingOccurrences(of: f.source, with: f.source + "/wrong")),
                (201,f.accepted.replacingOccurrences(of: f.version, with: String(repeating: "a", count: 64))),
                (200,f.accepted.replacingOccurrences(of: "save_mode", with: "old_mode")), (409,f.denied)] {
        let store = try f.setup()
        let transport = ReplicaTransport([(409,f.offer), bad])
        let client = try f.host.client(transport)
        let result = try await f.deliver(store, client)
        let choice = try #require(try f.commit(store, result).pendingLinks.first)
        let d = try await f.deliver(store, client, choice)
        #expect(!d.requiresPull)
        let after = try f.commit(store, d)
        #expect(after.discoverBindings[f.provisional] == nil)
        #expect(after.pendingLinks.isEmpty == (bad.0 == 409))
        _ = try await f.deliver(store, client, manual: true)
        #expect(await transport.requests().count == 2)
    }
}

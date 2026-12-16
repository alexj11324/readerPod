import Foundation
import GRDB

import Testing
@testable import ReaderPodCore

private extension ReplicaFixture {
    func readChoice(revision: Int = 7, completed: Bool = true, archive: Bool = false) throws -> ReadingIntent {
        try #require(ReadingIntent(
            ownerKey: owner, itemID: id, articleID: article, contentVersion: 1,
            observedRevision: revision, desiredCompletion: completed, archiveAfter: archive,
            occurredAt: Date(timeIntervalSince1970: 1_700_000_040)
        ))
    }

    func readEdition(
        state: LibraryState = .inbox, version: Int = 1, revision: Int = 7, completed: Bool = false,
        access: AccessState = .publicFull, ratio: Double = 0.42, locator: String? = "first-edition"
    ) -> LibraryItemDTO {
        LibraryItemDTO(
            id: id, articleID: article, state: state, queueOrder: 200,
            note: "Preserve this annotation", progressLocatorID: locator, progressRatio: ratio,
            readCompleted: completed, readRevision: revision,
            savedAt: Date(timeIntervalSince1970: 1234),
            article: ArticleSummaryDTO(
                id: article, sourceType: .web, canonicalURL: "https://example.org/fixture",
                sourceDomain: "example.org", title: "Timed reading example", accessState: access,
                contentVersion: version
            )
        )
    }
}

@Test func staleReadAcknowledgementCannotResetNewEditionProgress() throws {
    let f = ReplicaFixture(), store = try f.store()
    let first = f.base(f.readEdition())
    _ = try store.commitLibrary(first, owner: f.owner, deviceID: f.device, replacing: nil)
    let old = try f.readChoice(completed: false)
    try store.enqueueReading([old])

    // The user still owns the same save/revision, but it has a new edition
    // with different geometry. Two stores exercise the shared database fence.
    var item = try #require(try store.fetchItem(id: f.id))
    item.contentVersion = 2
    item.progressRatio = 0.77
    item.progressLocatorID = "second-edition"
    let other = LibraryStore(database: store.database)
    try other.upsert(item)
    #expect(try store.acceptReading(old) == nil)
    #expect(try store.fetchItem(id: f.id) == item)
    #expect(try store.pendingReading(owner: f.owner, after: 0).isEmpty)
}

@Test func olderInventoryCannotUndoAcknowledgedReadAndArchive() throws {
    let f = ReplicaFixture(), store = try f.store()
    let first = f.base(f.readEdition())
    _ = try store.commitLibrary(first, owner: f.owner, deviceID: f.device, replacing: nil)
    let oldInventory = f.base(f.readEdition())
    let archive = try f.readChoice(archive: true)
    try store.enqueueReading([archive])
    let queued = try store.pendingReading(owner: f.owner, after: 0).map { $0.1 }
    #expect(queued == [archive]) // Storage adds evidence only; the exact command does not change.
    let ack = try #require(try store.acceptReading(archive))
    #expect(ack.libraryState == .archive)
    #expect(ack.readRevision == 8 && ack.isCompleted)
    _ = try store.commitLibrary(oldInventory, owner: f.owner, deviceID: f.device, replacing: first)
    let held = try #require(try store.fetchItem(id: f.id))
    #expect(held.libraryState == .archive && held.archivedAt == ack.archivedAt)
    #expect(held.readRevision == 8 && held.isCompleted)
    #expect(held.note == "Preserve this annotation")
    // Current server placement remains authoritative once it has caught up.
    var current = f.base(f.readEdition(state: .queue, revision: 8, completed: true))
    current.cursor = 9
    _ = try store.commitLibrary(current, owner: f.owner, deviceID: f.device, replacing: oldInventory)
    #expect(try store.fetchItem(id: f.id)?.libraryState == .queue)
}

@Test func delayedArchiveReceiptKeepsIndependentLocalPlacement() throws {
    let f = ReplicaFixture(), store = try f.store()
    let first = f.base(f.readEdition())
    _ = try store.commitLibrary(first, owner: f.owner, deviceID: f.device, replacing: nil)
    let archive = try f.readChoice(archive: true)
    try store.enqueueReading([archive])
    let before = try #require(try store.fetchItem(id: f.id))
    let moved = try LibraryStore(database: store.database).triage(
        itemID: f.id, to: .queue, queueOrder: 385, expected: before
    )
    let ack = try #require(try store.acceptReading(archive))
    #expect(ack.readRevision == 8 && ack.isCompleted)
    #expect(ack.libraryState == .queue && ack.queueOrder == moved.queueOrder)
    let stale = f.base(f.readEdition())
    _ = try store.commitLibrary(stale, owner: f.owner, deviceID: f.device, replacing: first)
    let held = try #require(try store.fetchItem(id: f.id))
    #expect(held.libraryState == .queue && held.queueOrder == 385)
    #expect(held.isCompleted && held.note == "Preserve this annotation")
}

@Test func readWriteAndAcknowledgementDoNotCrossActiveRecipient() throws {
    let f = ReplicaFixture(), store = try f.store()
    let first = f.base(f.readEdition())
    _ = try store.commitLibrary(first, owner: f.owner, deviceID: f.device, replacing: nil)
    let archive = try f.readChoice(archive: true)
    try store.enqueueReading([archive])
    let old = try #require(try store.fetchItem(id: f.id))
    let stale = try f.readChoice()
    try store.database.setShareRecipient("fixture-other")
    #expect(try store.acceptReading(archive) == nil)
    #expect(try store.fetchItem(id: f.id) == old)
    #expect(try store.pendingReading(owner: f.owner, after: 0).count == 1)
    #expect(throws: ReaderPodDatabaseError.invalidStateTransition("Reading item changed")) {
        try store.enqueueReading([stale])
    }
    #expect(throws: LibrarySyncError.staleCommit) {
        _ = try store.commitLibrary(f.base(f.readEdition()), owner: f.owner, deviceID: f.device, replacing: first)
    }
    try store.database.setShareRecipient(f.owner)
    let ack = try #require(try store.acceptReading(archive))
    #expect(ack.isCompleted && ack.libraryState == .archive)
    #expect(try store.pendingReading(owner: f.owner, after: 0).isEmpty)
}

@Test func localReadBatchIsAtomicAcrossEditionChangeAndOwnerSwitch() throws {
    let db = try ReaderPodDatabase.inMemory()
    try db.setShareRecipient("guest-v1")
    let store = LibraryStore(database: db)
    let a = LocalLibraryRecord(
        id: "local-save-a", articleID: "local-article-a",
        canonicalURL: "https://example.org/device/a", title: "First private local fixture", readCompleted: false
    )
    let b = LocalLibraryRecord(
        id: "local-save-b", articleID: "local-article-b",
        canonicalURL: "https://example.org/device/b", title: "Second private local fixture", readCompleted: false
    )
    try store.upsert(a)
    try store.upsert(b)
    var newEdition = b
    newEdition.contentVersion = 2
    try LibraryStore(database: db).upsert(newEdition)
    // Compare the database snapshots, not input Date values rounded by SQLite encoding.
    let originalA = try #require(try store.fetchItem(id: a.id))
    let originalB = try #require(try store.fetchItem(id: b.id))
    #expect(originalB.contentVersion == 2 && originalA.contentVersion == a.contentVersion)
    #expect(!originalA.isCompleted && !originalB.isCompleted)

    #expect(throws: ReaderPodDatabaseError.invalidStateTransition("Library item changed")) {
        _ = try store.setLocalReadStatus(targets: [a, b], isRead: true, archiveAfter: true)
    }
    #expect(try store.fetchItem(id: a.id) == originalA)
    #expect(try store.fetchItem(id: b.id) == originalB)
    try db.setShareRecipient("fixture-other")
    #expect(throws: ReaderPodDatabaseError.invalidStateTransition("Library item changed")) {
        _ = try store.setLocalReadStatus(targets: [a, newEdition], isRead: true, archiveAfter: true)
    }
    try db.setShareRecipient("guest-v1")
    #expect(try store.fetchItems().count == 2)
    #expect(try store.fetchItems().allSatisfy { !$0.isCompleted && $0.libraryState == .queue })
}

@Test func newerEditionOrReducedAccessDoesNotInheritOldLocatorFromNewerReadRevision() throws {
    let f = ReplicaFixture(), store = try f.store()
    let first = f.base(f.readEdition())
    _ = try store.commitLibrary(first, owner: f.owner, deviceID: f.device, replacing: nil)
    let transient = try f.readChoice()
    try store.enqueueReading([transient])
    _ = try #require(try store.acceptReading(transient))
    var replacement = f.base(f.readEdition(version: 2, access: .metadataOnly, ratio: 0, locator: nil))
    replacement.cursor = 8
    let p = try store.commitLibrary(replacement, owner: f.owner, deviceID: f.device, replacing: first)
    let newer = try #require(p.records.first(where: { $0.id == f.id }))
    #expect(newer.accessState == AccessState.metadataOnly.rawValue && newer.contentVersion == 2)
    #expect(newer.progressLocatorID == nil && newer.progressRatio == 0)
    // The remote edition explicitly reports revision 7, incomplete.
    // A superseded edition's revision is not authority for this replacement.
    #expect(newer.readRevision == 7 && !newer.isCompleted)
    #expect(newer.note == "Preserve this annotation")
}

private func terminalPayload(_ ack: String, code: String = "read_revision_conflict") -> String {
    """
    {"results":[{"mutation_id":"\(ack)","status":"rejected","server_seq":null,"entity_version":null,
    "merged_payload":null,"error_code":"\(code)"}]}
    """
}

@Test func rejectedStatusNeedsExactOutcomeAndNoContradictoryProof() async throws {
    let f = ReplicaFixture()
    let command = try f.readChoice()
    let json = terminalPayload(command.acknowledgementID)
    let ambiguous = [
        terminalPayload(command.id),
        terminalPayload(command.acknowledgementID, code: "some_new_code"),
        json.replacingOccurrences(of: "\"server_seq\":null,", with: ""),
        json.replacingOccurrences(of: "\"entity_version\":null,", with: ""),
        json.replacingOccurrences(of: "\"merged_payload\":null,", with: ""),
        json.replacingOccurrences(of: "\"server_seq\":null", with: "\"server_seq\":8"),
        json.replacingOccurrences(of: "\"entity_version\":null", with: "\"entity_version\":3"),
        json.replacingOccurrences(of: "\"merged_payload\":null", with: "\"merged_payload\":{\"id\":\"wrong\"}"),
        json.replacingOccurrences(of: "\"rejected\"", with: "\"unknown\"")
    ]
    for reply in ambiguous {
        let transport = ReplicaTransport([(200, reply)])
        do {
            let client = try f.client(transport)
            try await client.submitReading(command, deviceID: f.device, editionAuthority: .init(owner: f.owner, client: client)) { true }
            Issue.record("Malformed reply acknowledged")
        } catch is ReadingStatusRejection {
            Issue.record("An ambiguous status was treated as terminal")
        } catch is ReaderPodAPIError { }
        #expect(await transport.requests().count == 1)
    }
}

@Test func exactTerminalRejectionBlocksRedispatchAndOldSnapshotButNewUserIntentCanStart() async throws {
    for code in ["read_revision_conflict", "stale_progress", "stale_edition"] {
        let f = ReplicaFixture(), store = try f.store()
        let baseline = f.base(f.readEdition())
        _ = try store.commitLibrary(baseline, owner: f.owner, deviceID: f.device, replacing: nil)
        let original = try f.readChoice()
        try store.enqueueReading([original])
        let transport = ReplicaTransport([(200, terminalPayload(original.acknowledgementID, code: code))])
        let client = try f.client(transport)
        do {
            try await client.submitReading(original, deviceID: f.device, editionAuthority: .init(owner: f.owner, client: client)) { true }
            Issue.record("A terminal refusal must not be success")
        } catch let refusal as ReadingStatusRejection {
            #expect(refusal.code == code)
            let other = try f.readChoice()
            #expect(throws: LibrarySyncError.staleCommit) {
                try store.holdRejectedReading(other, receipt: refusal)
            }
            try store.database.setShareRecipient("another")
            #expect(throws: LibrarySyncError.staleCommit) {
                try store.holdRejectedReading(original, receipt: refusal)
            }
            try store.database.setShareRecipient(f.owner)
            let held = try store.holdRejectedReading(original, receipt: refusal)
            let restored = LibraryStore(database: store.database)
            let stored = try restored.pendingReading(owner: f.owner, after: 0)
            #expect(stored.map(\.1) == [held])
            #expect(held.isAwaitingStatusRefresh && held.id == original.id)
            do {
                try await client.submitReading(held, deviceID: f.device, editionAuthority: .init(owner: f.owner, client: client)) { true }
                Issue.record("Retired mutation was submitted twice")
            } catch is ReaderPodAPIError { }
            #expect(await transport.requests().count == 1)
            #expect(try restored.acceptReading(held) == nil)
            #expect(try restored.acceptReading(original) == nil)
            _ = try restored.commitLibrary(baseline, owner: f.owner, deviceID: f.device,
                replacing: baseline, reconcilingReadStatuses: [held])
            #expect(try restored.pendingReading(owner: f.owner, after: 0).count == 1)
            var fresh = f.base(f.readEdition(revision: 8, completed: true))
            fresh.cursor = 7
            _ = try restored.commitLibrary(fresh, owner: f.owner, deviceID: f.device,
                replacing: baseline, reconcilingReadStatuses: [held])
            #expect(try restored.pendingReading(owner: f.owner, after: 0).isEmpty)
            #expect(try restored.fetchItem(id: f.id)?.readRevision == 8)
            let chosenAgain = try f.readChoice(revision: 8, completed: false)
            try restored.enqueueReading([chosenAgain])
            var late = fresh
            late.generation = UUID()
            _ = try restored.commitLibrary(late, owner: f.owner, deviceID: f.device,
                replacing: fresh, reconcilingReadStatuses: [held])
            #expect(try restored.pendingReading(owner: f.owner, after: 0).map(\.1) == [chosenAgain])
            #expect(chosenAgain.acknowledgementID != original.acknowledgementID)
        }
    }
}

@Test func editionBoundStatusNeedsPairedAuthorityAndLegacyNeverDispatches() async throws {
    let f = ReplicaFixture()
    for (required, responseEdition) in [(true, 1), (true, 2), (true, 0), (false, 0)] {
        var command = try f.readChoice()
        #expect(command.requiresReadEdition == true)
        if !required {
            let data = try JSONEncoder().encode(command)
            var legacy = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            legacy["requiresReadEdition"] = nil
            let old = try JSONDecoder().decode(ReadingIntent.self, from: JSONSerialization.data(withJSONObject: legacy))
            #expect(old.requiresReadEdition == nil)
            #expect(old.acknowledgementID == command.acknowledgementID)
            #expect(old.observationStamp == command.observationStamp)
            command = old
        }
        let extra = responseEdition == 0 ? "" : ",\"read_content_version\":\(responseEdition)"
        let json = """
        {"results":[{"mutation_id":"\(command.acknowledgementID)","status":"applied","server_seq":12,
        "merged_payload":{"id":"\(f.id)","article_id":"\(f.article)","is_completed":true,"read_revision":8\(extra)}}]}
        """
        let transport = ReplicaTransport([(200, json)])
        let client = try f.client(transport)
        do {
            let proof: ReadingEditionAuthority? = required ? .init(owner: f.owner, client: client) : nil
            try await client.submitReading(command, deviceID: f.device, editionAuthority: proof) { true }
            #expect(required && responseEdition == 1)
        } catch is ReaderPodAPIError {
            #expect(!required || responseEdition != 1)
        }
        let requests = await transport.requests()
        if !required {
            #expect(requests.isEmpty)
            continue
        }
        let sent = try #require(requests.first?.httpBody)
        let body = try JSONDecoder().decode(JSONValue.self, from: sent)
        guard case .object(let object) = body, case .array(let mutations) = object["mutations"],
              case .object(let first) = mutations.first, case .object(let payload) = first["payload"] else {
            Issue.record("Unknown allowed request")
            continue
        }
        #expect(payload["read_content_version"] != nil)
        #expect(payload["read_action"] == .string("mark_read_edition_v1"))
    }
}

private let editionSnapshotWire = #"{"entity_type":"library_item","snapshot_cursor":7,"items":[],"next_page_token":null,"capabilities":["library_note_cas_v1","reader_anchors_v1","reader_anchors_v2","discover_save_v1","library_read_edition_v1","library_read_action_edition_v1"]}"#

@Test func absentOrUnrelatedEditionAuthorityNeverDispatchesStatus() async throws {
    let f = ReplicaFixture()
    let command = try f.readChoice()
    let transport = ReplicaTransport([])
    let client = try f.client(transport)
    let old = try f.client(transport)
    let unavailable: [ReadingEditionAuthority?] = [
        nil, .init(owner: "other", client: client), .init(owner: f.owner, client: old)
    ]
    for authority in unavailable {
        do {
            try await client.submitReading(command, deviceID: f.device, editionAuthority: authority) { true }
            Issue.record("A new read action went to an unqualified server")
        } catch is ReaderPodAPIError { }
        #expect(await transport.requests().isEmpty)
    }
}

@Test func freshEditionProbeNeverAcceptsOldServerOrUnrelatedSnapshot() async throws {
    let f = ReplicaFixture()
    for body in [editionSnapshotWire.replacingOccurrences(of: "library_read_edition_v1", with: "old"),
                 editionSnapshotWire.replacingOccurrences(of: "library_read_action_edition_v1", with: "old"),
                 editionSnapshotWire.replacingOccurrences(of: "library_item", with: "highlight")] {
        let transport = ReplicaTransport([(200, body)])
        let client = try f.client(transport)
        let authority = try await client.readEditionAuthority(owner: f.owner) { true }
        #expect(authority == nil)
        let recorded = await transport.requests()
        #expect(recorded.count == 1)
        #expect(recorded.first?.httpMethod == "GET")
        #expect(recorded.first?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    }
}

// Responses from a synthetic, isolated two-edition PostgreSQL run. Neither a
// later content version nor replay may change the receipt for the original UUID.
@Test func mountedReadEditionWireAcceptsExactReplayAndHoldsStaleEdition() async throws {
    let f = ReplicaFixture()
    let item = "878d9625-8fee-4877-97d9-cbdfc47e446a"
    let article = "b61f4ded-9ae7-4c10-9b62-ccda976b628c"
    let cases: [(String, Int, Bool, String)] = [
        ("a21de7ef-4d33-4b50-8456-5466c70930a3", 0, true, #"{"server_cursor":1,"results":[{"mutation_id":"a21de7ef-4d33-4b50-8456-5466c70930a3","status":"applied","server_seq":1,"entity_version":1,"merged_payload":{"id":"878d9625-8fee-4877-97d9-cbdfc47e446a","article_id":"b61f4ded-9ae7-4c10-9b62-ccda976b628c","state":"queue","queue_order":0.0,"is_pinned":false,"is_favorite":false,"tags":["reading"],"note":"","progress_locator_id":null,"progress_ratio":0.0,"is_completed":true,"read_revision":1,"saved_via":"manual","import_status":"ready","saved_at":"2026-12-15T16:41:01.684272+00:00","archived_at":null,"read_content_version":1},"error_code":null}]}"#),
        ("2d07320d-f466-4d73-a817-362608ee37c8", 1, false, #"{"server_cursor":1,"results":[{"mutation_id":"2d07320d-f466-4d73-a817-362608ee37c8","status":"rejected","server_seq":null,"entity_version":null,"merged_payload":null,"error_code":"stale_edition"}]}"#),
        ("a21de7ef-4d33-4b50-8456-5466c70930a3", 0, true, #"{"server_cursor":1,"results":[{"mutation_id":"a21de7ef-4d33-4b50-8456-5466c70930a3","status":"duplicate_ignored","server_seq":1,"entity_version":1,"merged_payload":{"id":"878d9625-8fee-4877-97d9-cbdfc47e446a","note":"","tags":["reading"],"state":"queue","saved_at":"2026-12-15T16:41:01.684272+00:00","is_pinned":false,"saved_via":"manual","article_id":"b61f4ded-9ae7-4c10-9b62-ccda976b628c","archived_at":null,"is_favorite":false,"queue_order":0.0,"is_completed":true,"import_status":"ready","read_revision":1,"progress_ratio":0.0,"progress_locator_id":null,"read_content_version":1},"error_code":null}]}"#)
    ]
    for (id, revision, completed, response) in cases {
        let new = try #require(ReadingIntent(ownerKey: f.owner, itemID: item, articleID: article,
            contentVersion: 1, observedRevision: revision, desiredCompletion: completed))
        var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(new)) as? [String: Any])
        stored["acknowledgementID"] = id
        let restored = try JSONDecoder().decode(ReadingIntent.self, from: JSONSerialization.data(withJSONObject: stored))
        let transport = ReplicaTransport([(200, editionSnapshotWire), (200, response)])
        let client = try f.client(transport)
        let proof = try await client.readEditionAuthority(owner: f.owner) { true }
        do {
            try await client.submitReading(
                restored, deviceID: "synthetic-phone", editionAuthority: proof
            ) { true }
            #expect(completed)
        } catch let refusal as ReadingStatusRejection {
            #expect(!completed && refusal.code == "stale_edition")
        }
        let requests = await transport.requests()
        #expect(requests.count == 2)
        #expect(requests.first?.httpMethod == "GET")
        #expect(requests.last?.httpMethod == "POST")
        let body = try #require(requests.last?.httpBody)
        let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let mutations = try #require(envelope["mutations"] as? [[String: Any]])
        #expect(mutations.count == 1)
        let mutation = try #require(mutations.first)
        #expect(mutation["mutation_id"] as? String == id)
        #expect(mutation["entity_id"] as? String == item)
        let payload = try #require(mutation["payload"] as? [String: Any])
        #expect(payload["read_content_version"] as? Int == 1)
        #expect(payload["read_revision"] as? Int == revision)
        #expect(payload["read_action"] as? String == (completed ? "mark_read_edition_v1" : "mark_unread_edition_v1"))
    }
}

@Test func currentAuthorityThenLegacyServerRejectsWithoutDowngradeOrNewUUID() async throws {
    let f = ReplicaFixture()
    let original = try #require(ReadingIntent(
        ownerKey: f.owner, itemID: "9c94cee9-9e0b-4eea-b1a4-85c4013aa933", articleID: f.article, contentVersion: 1,
        observedRevision: 0, desiredCompletion: true, occurredAt: Date(timeIntervalSince1970: 1_700_000_000.125)
    ))
    var stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
    stored["acknowledgementID"] = "272050ee-d3ab-4b3c-b3a9-09a08b522801"
    let immutable = try JSONSerialization.data(withJSONObject: stored)
    let transport = ReplicaTransport([
        (200, editionSnapshotWire), (200, #"{"server_cursor":0,"results":[{"mutation_id":"272050ee-d3ab-4b3c-b3a9-09a08b522801","status":"rejected","server_seq":null,"entity_version":null,"merged_payload":null,"error_code":"invalid_read_action"}]}"#),
        (200, editionSnapshotWire), (200, #"{"server_cursor":0,"results":[{"mutation_id":"272050ee-d3ab-4b3c-b3a9-09a08b522801","status":"rejected","server_seq":null,"entity_version":null,"merged_payload":null,"error_code":"invalid_read_action"}]}"#)
    ])
    for attempt in 1...2 {
        let intent = try JSONDecoder().decode(ReadingIntent.self, from: immutable)
        let client = try f.client(transport)
        let proof = try await client.readEditionAuthority(owner: f.owner) { true }
        do {
            try await client.submitReading(intent, deviceID: f.device, editionAuthority: proof) { true }
            Issue.record("A downgraded server acknowledged an unqualified read")
        } catch ReaderPodAPIError.decodingFailed { }
        let requests = await transport.requests()
        #expect(requests.count == attempt * 2)
        let body = try #require(requests.last?.httpBody)
        #expect(requests[1].httpBody == body)
        let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let mutations = try #require(envelope["mutations"] as? [[String: Any]])
        #expect(mutations.count == 1)
        let payload = try #require(mutations.first?["payload"] as? [String: Any])
        #expect(payload["read_action"] as? String == "mark_read_edition_v1")
        #expect(mutations.first?["mutation_id"] as? String == intent.acknowledgementID)
    }
}

@Test func pairedStatusArchiveRetainsOriginalVersionAndNoMixedEdits() async throws {
    let f = ReplicaFixture()
    let status = try f.readChoice(archive: true)
    let held = terminalPayload(status.acknowledgementID, code: "mutation_identity_conflict")
    let transport = ReplicaTransport([(200, held)])
    let client = try f.client(transport)
    do {
        try await client.submitReading(status, deviceID: f.device,
            editionAuthority: .init(owner: f.owner, client: client)) { true }
        Issue.record("A conflict confirms no requested archive")
    } catch ReaderPodAPIError.decodingFailed { }
    let requests = await transport.requests()
    #expect(requests.count == 1)
    let body = try #require(requests.first?.httpBody)
    let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
    let mutations = try #require(envelope["mutations"] as? [[String: Any]])
    let payload = try #require(mutations.first?["payload"] as? [String: Any])
    #expect(Set(payload.keys) == ["read_action", "read_revision", "read_content_version", "state"])
    #expect(payload["state"] as? String == "archive")
    #expect(payload["read_action"] as? String == "mark_read_edition_v1")
    #expect(payload["read_content_version"] as? Int == 1)
}

@Test func legacyStatusBytesStayLocalWhileNewExplicitChoiceReleasesTheirSlot() throws {
    let f = ReplicaFixture(), store = try f.store()
    let revision = 7
    let initial = f.base(f.item(revision: revision))
    _ = try store.commitLibrary(initial, owner: f.owner, deviceID: f.device, replacing: nil)
    let current = try f.readChoice(revision: revision, completed: false)
    let historical = try f.readChoice(revision: revision, completed: true)
    var wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(historical)) as? [String: Any])
    wire["requiresReadEdition"] = nil
    let bytes = try JSONSerialization.data(withJSONObject: wire)
    _ = try store.database.dbWriter.write { db in
        try db.execute(sql: "INSERT INTO reading_delivery(operationID,ownerKey,statusItem,payload) VALUES(?,?,?,?)",
                       arguments: [historical.id, f.owner, f.id, bytes])
    }
    #expect(try store.pendingReading(owner: f.owner, after: 0).map(\.1.isUnboundLegacyStatus) == [true])
    let passive = try #require(ReadingIntent(
        ownerKey: f.owner, itemID:f.id, articleID:f.article, contentVersion:1, observedRevision:revision,
        desiredCompletion:true, duration:36
    ))
    #expect(throws: (any Error).self) { try store.enqueueReading([passive]) }
    #expect(try store.pendingReading(owner: f.owner, after: 0).map(\.1.id) == [historical.id])
    try store.enqueueReading([current])
    #expect(try store.pendingReading(owner: f.owner, after: 0).map(\.1) == [current])
    let preserved = try store.database.dbWriter.read { db in
        try Row.fetchOne(db, sql: "SELECT statusItem,payload FROM reading_delivery WHERE operationID=?",
                         arguments: [historical.id])
    }
    let retired = try #require(preserved)
    #expect((retired["statusItem"] as String?) == nil)
    #expect((retired["payload"] as Data) == bytes)
}

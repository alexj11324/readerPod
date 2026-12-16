import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class ShareHandoffAppTests: XCTestCase {
    func testTwoOfflineSharesImportOneLinkAndPreserveUnicodeDeviceCopy() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let recipient = try XCTUnwrap(store.shareRecipient)
        try db.setShareRecipient(recipient)
        let url = "https://example.org/paper?edition=2"
        let linkKeys = ["aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa02"]
        let note = "Cafe\u{301} — 新闻 🙂"
        for key in linkKeys {
            let record = PendingImportRecord(idempotencyKey: key, submittedURL: url, note: note)
            _ = try XCTUnwrap(db.captureSharedImport(record, expected: nil, openingFor: recipient, capturedHTML: nil))
        }
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(Set(try db.sharedImportKeys(recipient: recipient)), Set(linkKeys))
        XCTAssertEqual(store.ingestSharedPendingImports(), 2)
        _ = await store.flushPendingImports()
        let link = try XCTUnwrap(store.items.first)
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(link.canonicalURL, url)
        XCTAssertEqual(Array(link.note.utf8), Array(note.utf8))
        XCTAssertTrue(try db.sharedImportKeys(recipient: recipient).isEmpty)

        let title = "Cafe\u{301} — 独立读物"
        let html = """
        <html><head><title>\(title)</title></head><body><article>
        <p>This is an offline reading sample with enough sentences to preserve its article shape.
        A brief introduction explains why this material belongs in a normal reading queue.</p>
        <p>The test keeps the submitted note and original title intact without asking any external server.
        The saved copy can be selected independently of the plain link above.</p>
        </article></body></html>
        """
        let copyKey = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa03"
        let copy = PendingImportRecord(idempotencyKey: copyKey, submittedURL: url, note: note)
        _ = try XCTUnwrap(db.captureSharedImport(copy, expected: nil, openingFor: recipient, capturedHTML: html))
        XCTAssertEqual(store.items.count, 1)
        XCTAssertEqual(store.ingestSharedPendingImports(read: copyKey), 1)
        _ = await store.flushPendingImports()
        let saved = try XCTUnwrap(store.item(for: store.selectedArticleID))
        XCTAssertNotEqual(saved.id, link.id)
        XCTAssertEqual(saved.title, title)
        XCTAssertEqual(try db.fetchItem(id: saved.id)?.note, note)
        XCTAssertEqual(store.items.count, 2)
    }

    func testReadNowUsesExactLocalDocumentWithoutPublicURLMerge() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let url = "https://example.org/report?edition=2"
        let nonce = UUID().uuidString.lowercased()
        let original = LocalLibraryRecord(
            id: "original", articleID: "public", canonicalURL: url, title: "Original document", note: "Do not overwrite"
        )
        try db.upsert(original)
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let recipient = try XCTUnwrap(store.shareRecipient)
        XCTAssertEqual(recipient, "guest-v1")
        try db.setShareRecipient(recipient)
        let html = """
            <html><head><title>Device document</title></head><body><article>
            <p>UniqueDocumentMarker. This is deliberately a device-only copy from the browser.
            It must never be matched using a shared URL or uploaded by the offline engine.</p>
            <p>A second synthetic paragraph ensures a meaningful reading sample is available
            in this local fixture. The original online story is not this document.</p>
            </article></body></html>
            """
        let record = PendingImportRecord(idempotencyKey: nonce, submittedURL: url, tags: ["Local"],
                                         note: "Only here", isFavorite: true, isArchived: true)
        _ = try XCTUnwrap(db.captureSharedImport(record, expected: nil, openingFor: recipient, capturedHTML: html))
        XCTAssertEqual(store.ingestSharedPendingImports(read: UUID().uuidString.lowercased()), 0)
        XCTAssertNil(store.selectedArticleID)
        XCTAssertEqual(try db.fetchPendingImports().count, 1)
        XCTAssertEqual(store.ingestSharedPendingImports(), 1)
        store.ingestSharedPendingImports(read: nonce)
        _ = await store.flushPendingImports()
        let saved = try XCTUnwrap(store.item(for: store.selectedArticleID))
        XCTAssertNotEqual(saved.id, original.id)
        XCTAssertEqual(saved.readOwnerKey, nil)
        XCTAssertEqual(saved.savedVia, .authorizedWeb)
        XCTAssertEqual(saved.canonicalURL, url)
        XCTAssertTrue(saved.blocks.contains { $0.plainText.contains("UniqueDocumentMarker") })
        XCTAssertTrue(saved.isFavorite)
        XCTAssertEqual(saved.state, .archive)
        XCTAssertEqual(saved.note, "Only here")
        XCTAssertEqual(saved.tags, ["local"])
        XCTAssertFalse(ReaderPodAppStore.permitsAutomaticHydration(saved))
        XCTAssertEqual(try db.fetchItem(id: original.id)?.note, "Do not overwrite")
        XCTAssertTrue(try db.fetchPendingImports().isEmpty)
        store.selectedArticleID = nil
        store.ingestSharedPendingImports(read: nonce)
        XCTAssertNil(store.selectedArticleID)
        XCTAssertEqual(store.items.count, 2)
    }

    func testInvalidOrUnprovenCaptureCannotInitiateSaveOrHydrateAnotherRecipient() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let recipient = try XCTUnwrap(store.shareRecipient)
        let nonce = UUID().uuidString.lowercased()
        let pending = PendingImportRecord(idempotencyKey: nonce, submittedURL: "https://example.org/unproven")
        try db.setShareRecipient(recipient)
        _ = try XCTUnwrap(db.captureSharedImport(pending, expected: nil))
        XCTAssertEqual(store.ingestSharedPendingImports(read: nonce), 0)
        _ = await store.flushPendingImports()
        XCTAssertNil(store.selectedArticleID)
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(try db.fetchPendingImports().count, 1)
        let foreign = LocalLibraryRecord(
            id: "other-save", articleID: "other-article", canonicalURL: "https://example.org/stale",
            title: "Queued", readOwnerKey: "other", importStatus: "queued"
        )
        let row = LibraryItemViewModel(from: foreign, blocks: [], transcriptSegments: [])
        XCTAssertFalse(store.canHydrateOwner(row))
        store.items = [row]
        await store.healIncompleteQueueItems()
        XCTAssertEqual(store.items, [row])
        XCTAssertEqual(try db.fetchPendingImports().count, 1)
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Only the uncredentialed synthetic worker injects five failed POSTs.
/// This tests signed transfer and replay, not the system share-sheet entitlement.
@MainActor
final class ShareRetryLoopbackTests: XCTestCase {
    func testAuthorizedExplicitRetryReusesExhaustedOperationAfterReload() async throws {
        guard let fixture = ReaderPodLoopbackSession.active else {
            throw XCTSkip("Requires the dedicated signed loopback Share failure fixture")
        }
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: db, apiBaseURL: fixture.endpoint,
            authTokenProvider: StaticAuthTokenProvider(token: fixture.fixtureCredential),
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
        let owner = try XCTUnwrap(store.signedReadingOwner)
        XCTAssertEqual(store.shareRecipient, owner)
        XCTAssertNotEqual(owner, "guest-v1")
        try db.setShareRecipient(owner)
        let source = "https://example.org/source?edition=2"
        let canonical = "https://example.org/verified?edition=2"
        let note = "A note · 港口"
        let capture = PendingImportRecord(idempotencyKey: UUID().uuidString.lowercased(), submittedURL: source, note: note)
        _ = try XCTUnwrap(db.captureSharedImport(capture, expected: nil, openingFor: owner, capturedHTML: nil))
        XCTAssertEqual(store.ingestSharedPendingImports(), 1)
        var operation: String?
        for attempt in 1...5 {
            _ = await store.flushPendingImports()
            let pending = try XCTUnwrap(db.fetchPendingImports().first)
            XCTAssertEqual(pending.retryCount, attempt)
            if attempt == 1 { operation = pending.idempotencyKey }
            XCTAssertEqual(pending.idempotencyKey, operation)
            let row = try XCTUnwrap(store.items.first { $0.canonicalURL == source })
            XCTAssertEqual(operation, "ios-share-" + row.id)
            XCTAssertEqual(row.readOwnerKey, owner)
            XCTAssertEqual(row.note, note)
            if attempt < 5 { XCTAssertNil(store.sharedLinkRetry(row)) }
        }
        store.reloadFromDatabase()
        let row = try XCTUnwrap(store.items.first { $0.canonicalURL == source })
        let retry = try XCTUnwrap(store.sharedLinkRetry(row))
        let skipped = await store.flushPendingImports()
        XCTAssertEqual(skipped.skippedMaxRetriesKeys, [try XCTUnwrap(operation)])
        XCTAssertEqual(try db.fetchPendingImports().first?.retryCount, 5)

        await store.retrySharedLink(retry)
        XCTAssertTrue(try db.fetchPendingImports().isEmpty)
        XCTAssertNil(store.sharedLinkRetry(row))
        await store.retrySharedLink(retry)
        store.reloadFromDatabase()
        let replacements = store.items.filter { $0.canonicalURL == canonical }
        XCTAssertEqual(replacements.count, 1)
        let confirmed = try XCTUnwrap(replacements.first)
        XCTAssertNotNil(confirmed.readRevision)
        XCTAssertNotEqual(confirmed.id, row.id)
        XCTAssertEqual(confirmed.note, note)
        XCTAssertEqual(confirmed.readOwnerKey, owner)
        XCTAssertFalse(store.items.contains { $0.canonicalURL == source })
        XCTAssertNil(try db.fetchItem(id: row.id))
    }
}
#endif

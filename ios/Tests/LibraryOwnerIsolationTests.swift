import Foundation
import os
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class LibraryOwnerIsolationTests: XCTestCase {
    func testGuestPrivateSafariCaptureReturnsWithoutLeakingToEitherSignedLibrary() throws {
        let db = try ReaderPodDatabase.inMemory()
        let account = OSAllocatedUnfairLock<String?>(initialState: nil)
        let alpha = try XCTUnwrap(ReadingProjection.ownerKey("primary"))
        let beta = try XCTUnwrap(ReadingProjection.ownerKey("secondary"))
        for (id, owner) in [("guest", nil as String?), ("alpha", alpha), ("beta", beta)] {
            let row = LocalLibraryRecord(
                id: id, articleID: "story-" + id, canonicalURL: "https://example.org/private",
                title: "Original " + id, isFavorite: true, note: "Margin " + id,
                accessState: "authorized_full", readOwnerKey: owner, savedVia: "authorized_web",
                bodyCompleteness: "full"
            )
            let block = ContentBlock(locatorID: "p", position: 0, blockType: "paragraph", plainText: "Secret " + id)
            try LibraryStore(database: db).cacheLibraryBody(for: row, blocks: [block], transcript: [])
        }
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { account.withLock { $0 } })
        func transition(_ subject: String?) throws {
            account.withLock { $0 = subject }
            store.isAuthenticated = subject != nil
            try db.setShareRecipient(ReadingProjection.ownerKey(subject) ?? "guest-v1")
            store.reloadFromDatabase()
        }
        func annotate(_ id: String) {
            store.annotations.append(ReaderAnnotation(
                itemID: id, articleID: "story-" + id, articleTitle: "Original " + id,
                sourceDomain: "example.org", locatorID: "p", quotedText: "Secret " + id,
                noteBody: "Memo " + id
            ))
        }
        func assertVisible(_ id: String, withNote: Bool = true) {
            XCTAssertEqual(store.items.map(\.id), [id])
            XCTAssertEqual(store.items.first?.isFavorite, true)
            XCTAssertEqual(store.items.first?.blocks.first?.plainText, "Secret " + id)
            XCTAssertEqual(store.searchResults(for: "Secret").map(\.id), [id])
            XCTAssertEqual(store.searchResults(for: "Memo").map(\.id), withNote ? [id] : [])
            XCTAssertEqual(store.annotations.map(\.itemID), withNote ? [id] : [])
            for other in ["guest", "alpha", "beta"] where other != id {
                XCTAssertTrue(store.searchResults(for: other).isEmpty)
            }
        }
        try transition(nil)
        annotate("guest")
        assertVisible("guest")
        store.selectedArticleID = "guest"
        store.searchQuery = "Secret guest"
        try transition("primary")
        XCTAssertNil(store.selectedArticleID)
        XCTAssertEqual(store.searchQuery, "")
        assertVisible("alpha", withNote: false)
        annotate("alpha")
        assertVisible("alpha")
        // Old callback while the slot is being retired cannot read or overwrite
        // persisted annotations. No API client is installed in this test.
        try db.setShareRecipient(nil)
        store.reloadFromDatabase()
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertTrue(store.annotations.isEmpty)
        try transition(nil)
        assertVisible("guest")
        try transition("secondary")
        assertVisible("beta", withNote: false)
        annotate("beta")
        assertVisible("beta")
        try transition("primary")
        assertVisible("alpha")
        try transition(nil)
        assertVisible("guest")
        XCTAssertTrue(try db.fetchPendingImports().isEmpty)
    }
}

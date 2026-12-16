import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class LibraryRestoreTests: XCTestCase {
    func testOrphanedServerReceiptsNeverTriggerAnAutomaticWebFetch() throws {
        let row = LocalLibraryRecord(id: "orphan", articleID: "qa-article",
                                     canonicalURL: "https://readerpod.invalid/receipt", title: "Story",
                                     accessState: "public_full", readRevision: 1)
        let item = LibraryItemViewModel(from: row, blocks: [], transcriptSegments: [])
        XCTAssertFalse(ReaderPodAppStore.permitsAutomaticHydration(item))
        let legacy = LocalLibraryRecord(id: "orphan", articleID: "saved.v1:old",
                                        canonicalURL: "https://readerpod.invalid/legacy", title: "Story",
                                        accessState: "public_full")
        let old = LibraryItemViewModel(from: legacy, blocks: [], transcriptSegments: [])
        XCTAssertFalse(ReaderPodAppStore.permitsAutomaticHydration(old))
    }

    func testLocalSearchIncludesBothIndexHitsAndNonIndexedNotesAndAnnotations() throws {
        let db = try ReaderPodDatabase.inMemory()
        for (id, title, note) in [("a", "Matrix", ""), ("b", "Letters", "Matrix 共识"), ("c", "Essay", "")] {
            try db.upsert(LocalLibraryRecord(id: id, articleID: "article-" + id,
                                             canonicalURL: "https://example.org/" + id, title: title, note: note))
        }
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil,
                                      overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
        let original = store.annotations
        defer { store.annotations = original }
        store.annotations.append(ReaderAnnotation(itemID: "c", articleID: "article-c", articleTitle: "Essay",
                                                   sourceDomain: "example.org", locatorID: "S1",
                                                   quotedText: "Matrix", noteBody: "共识"))
        XCTAssertEqual(Set(store.searchResults(for: "Matrix").map(\.id)), ["a", "b", "c"])
        XCTAssertEqual(Set(store.searchResults(for: "共识").map(\.id)), ["b", "c"])
        XCTAssertTrue(store.searchResults(for: "  ").isEmpty)
    }

    func testStaleNavigationCannotResurrectAPreviousOwnersSavedBody() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let row = LocalLibraryRecord(
            id: "removed-save", articleID: "removed-article", canonicalURL: "https://example.org/private",
            title: "Private", note: "private text", accessState: "authorized_full", readCompleted: true,
            readRevision: 2, readOwnerKey: "previous-owner"
        )
        var cached = LibraryItemViewModel(from: row, blocks: [], transcriptSegments: [])
        cached.summary = "private body"
        let masked = store.resolvedLibraryItem(for: cached)
        XCTAssertEqual(masked.accessState, .metadataOnly)
        XCTAssertEqual(masked.bodyCompleteness, .empty)
        XCTAssertTrue(masked.canonicalURL.isEmpty)
        XCTAssertTrue(masked.summary.isEmpty)
        XCTAssertTrue(masked.note.isEmpty)
        XCTAssertTrue(masked.blocks.isEmpty)
    }

    func testPreviousOwnersProvisionalSelectionDoesNotRequireARevisionToBePrivate() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let row = LocalLibraryRecord(
            id: "offline-save", articleID: "pending-article", canonicalURL: "https://example.org/private",
            title: "Pending private capture", note: "local note", accessState: "authorized_full",
            readOwnerKey: "previous-owner", bodyCompleteness: "full"
        )
        let block = ContentBlock(locatorID: "p", position: 0, blockType: "paragraph", plainText: "private body")
        var capture = LibraryItemViewModel(from: row, blocks: [block], transcriptSegments: [])
        capture.noteLineage = NoteLineage(pending: true, other: "peer note")
        capture.progressLocatorID = "private-location"
        capture.originalURL = row.canonicalURL
        capture.discoverPreviewURL = row.canonicalURL
        XCTAssertNil(capture.readRevision)
        XCTAssertEqual(capture.blocks, [block])
        let masked = store.resolvedLibraryItem(for: capture)
        XCTAssertEqual(masked.accessState, .metadataOnly)
        XCTAssertTrue(masked.canonicalURL.isEmpty && masked.summary.isEmpty && masked.note.isEmpty)
        XCTAssertTrue(masked.blocks.isEmpty && masked.transcriptSegments.isEmpty)
        XCTAssertNil(masked.noteLineage.other)
        XCTAssertNil(masked.progressLocatorID)
        XCTAssertNil(masked.originalURL)
        XCTAssertNil(masked.discoverPreviewURL)
        XCTAssertEqual(capture.noteLineage.other, "peer note")
        XCTAssertEqual(capture.blocks, [block])
        let guest = LocalLibraryRecord(id: "preview-open", articleID: "public-story",
            canonicalURL: "https://example.org/public", title: "Open preview")
        let preview = LibraryItemViewModel(from: guest, blocks: [block], transcriptSegments: [])
        XCTAssertEqual(store.resolvedLibraryItem(for: preview).blocks, [block])
    }

    func testMoveMaterializesOnlyTransientSaveAndNeverReplacesAnUnrelatedSave() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        defer { store.dismissUndo() }
        var local = LocalLibraryRecord(id: "pending", articleID: "new", canonicalURL: "https://example.org/new",
                                       title: "Import", state: "queue")
        local.readOwnerKey = ReadingProjection.ownerKey(LiveServicesManager.currentUserID)
        var missing = local
        missing.id = "missing"
        missing.articleID = "older"
        missing.readRevision = 3
        store.items = [local, missing].map { LibraryItemViewModel(from: $0, blocks: [], transcriptSegments: []) }
        store.moveItem(local.id, to: .archive)
        XCTAssertEqual(store.item(for: local.id)?.state, .archive)
        XCTAssertEqual(store.item(for: missing.id)?.state, .queue)
        XCTAssertEqual(try db.fetchItem(id: local.id)?.state, "archive")
        store.performUndo()
        XCTAssertEqual(store.item(for: local.id)?.state, .queue)
        XCTAssertEqual(try db.fetchItem(id: local.id)?.state, "queue")
        store.moveItem(missing.id, to: .archive)
        XCTAssertNil(try db.fetchItem(id: missing.id))
        XCTAssertEqual(store.item(for: missing.id)?.state, .queue)
        XCTAssertEqual(store.item(for: local.id)?.state, .queue)
        XCTAssertNil(store.undoSnapshot)
    }

    func testSameCountDifferentServerBodiesDoNotAliasAndRevokedRowsStayEmpty() {
        let cache = ArticleDocumentProjectionCache()
        func payload(_ text: String) -> ArticleContentPayload {
            ArticleContentPayload(articleID: "same", contentVersion: 7, detectedLanguage: "en", blocks: [
                ContentBlock(locatorID: "same-locator", position: 0, blockType: "paragraph", plainText: text)
            ])
        }
        let first = cache.projectAndCache(payload: payload("Previous body"), preferMarkdown: false)
        let next = cache.projectAndCache(payload: payload("Current body"), preferMarkdown: false)
        XCTAssertEqual(first.blocks.first?.plainText, "Previous body")
        XCTAssertEqual(next.blocks.first?.plainText, "Current body")
        XCTAssertEqual(cache.contentVersion(for: "same"), 7)
        for state in ["metadata_only", "paywall_preview", "public_full", "authorized_full"] {
            let row = LocalLibraryRecord(id: "save", articleID: "same", canonicalURL: "https://example.org/same",
                                         title: "Same", accessState: state, readRevision: 1, readOwnerKey: "owner",
                                         contentVersion: 7, bodyCompleteness: "empty")
            let item = LibraryItemViewModel(from: row, blocks: first.blocks, transcriptSegments: [])
            XCTAssertTrue(item.blocks.isEmpty)
            XCTAssertEqual(item.bodyCompleteness, .empty)
            XCTAssertFalse(ReaderPodAppStore.permitsAutomaticHydration(item))
        }
    }
}

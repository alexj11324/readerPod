import Foundation
import SQLite3
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class LocalImportTruthTests: XCTestCase {
    /// A dedicated disposable WAL database follows the same public open path
    /// as the app + extension. Inject a real SQLite failure from an independent
    /// connection without linking a second copy of the Core storage library.
    private func isolatedWAL() throws -> (ReaderPodDatabase, String) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalImportTruthTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("isolated.sqlite").path
        return (try ReaderPodDatabase.atPath(path), path)
    }

    private func inject(_ path: String, sql: String) throws {
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { if let handle { sqlite3_close(handle) } }
        guard opened == SQLITE_OK, let handle else { throw CocoaError(.fileReadUnknown) }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            XCTFail("Synthetic SQL fixture failed: " + String(cString: sqlite3_errmsg(handle)))
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private func store(_ db: ReaderPodDatabase, owner: String? = nil) -> ReaderPodAppStore {
        ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { owner }
        )
    }

    private func file(
        _ title: String, key: String, text: String = "Verified local text.",
        note: String = "", highlight: Bool = false
    ) -> ImportedLibraryEntry {
        let block = ContentBlock(
            locatorID: LocatorBuilder.blockLocator(position: 0, plainText: text),
            position: 0, blockType: "paragraph", plainText: text
        )
        return ImportedLibraryEntry(
            title: title, domain: "local.md", sourceURL: "readerpod://local/markdown/" + key,
            note: note, blocks: [block],
            highlights: highlight ? [
                ImportedHighlight(quotedText: text, noteBody: "Imported annotation", blockLocatorID: block.locatorID)
            ] : []
        )
    }

    func testOnboardingCountsCommittedNotParsedAndRejectsStalePicker() throws {
        let database = try ReaderPodDatabase.inMemory()
        let app = store(database)
        let callback = app.onboardingImporter
        let entry = file("Onboarding", key: "onboarding-local")
        let initial = try XCTUnwrap(callback([entry]))
        XCTAssertEqual(initial.itemsAdded, 1)
        XCTAssertEqual(initial.importHeading, "Import Complete")
        let repeated = try XCTUnwrap(callback([entry]))
        XCTAssertEqual(repeated.itemsAdded, 0)
        XCTAssertEqual(repeated.itemsAlreadyPresent, 1)
        XCTAssertEqual(repeated.importHeading, "Nothing Added")
        app.resetDiscoverSession()
        XCTAssertNil(callback([file("Not committed", key: "wrong-epoch")]))
        XCTAssertEqual(app.items.count, 1)
    }

    func testPartialBatchWithSQLiteRejectionPublishesOnlyTheDurableNewEntry() throws {
        let (db, path) = try isolatedWAL()
        let app = store(db)
        let rejected = file("Blocked fixture", key: "blocked", highlight: true)
        let accepted = file("Allowed fixture", key: "allowed", highlight: true)
        try inject(path, sql: """
                CREATE TRIGGER reject_file_row BEFORE INSERT ON local_library_items
                WHEN NEW.title='Blocked fixture'
                BEGIN SELECT RAISE(ABORT, 'synthetic local disk error'); END
                """)

        let report = try XCTUnwrap(app.onboardingImporter([rejected, accepted]))
        XCTAssertEqual(report.importHeading, "Import Incomplete")
        XCTAssertTrue(report.importReport.contains("Items not saved: 1."))
        XCTAssertEqual(report.itemsAdded, 1)
        XCTAssertEqual(report.itemsNotSaved, 1)
        XCTAssertEqual(report.itemsAlreadyPresent, 0)
        XCTAssertEqual(report.highlightsAdded, 1)
        XCTAssertEqual(report.highlightsNotSaved, 1)
        XCTAssertEqual(report.itemsWaitingForSync, 0)
        XCTAssertEqual(app.items.map(\.canonicalURL), [accepted.sourceURL])
        XCTAssertEqual(app.annotations.map(\.articleTitle), [accepted.title])
        XCTAssertEqual(try db.scopedLibrary(.device).rows.map(\.canonicalURL), [accepted.sourceURL])
        let reopened = store(db)
        XCTAssertEqual(reopened.items.map(\.id), app.items.map(\.id))
        XCTAssertEqual(reopened.annotations, app.annotations)
        XCTAssertFalse(app.bannerMessage?.localizedCaseInsensitiveContains("already") == true)
    }

    func testValidEmptyAndMalformedAreNotDescribedAsAnExistingSave() throws {
        let app = store(try ReaderPodDatabase.inMemory())
        let empty = app.importParsedEntries([])
        XCTAssertEqual(empty.totalAdded, 0)
        XCTAssertEqual(empty.totalAlreadyPresent, 0)
        XCTAssertFalse(empty.hasUnconfirmed)

        let bad = ImportedLibraryEntry(
            id: "", title: "No proof", domain: "", sourceURL: "",
            blocks: [ContentBlock(locatorID: "synthetic", position: 0, blockType: "paragraph", plainText: "Not durable")]
        )
        let malformed = app.importParsedEntries([bad])
        XCTAssertEqual(malformed.totalAdded, 0)
        XCTAssertEqual(malformed.totalAlreadyPresent, 0)
        XCTAssertEqual(malformed.itemsNotSaved, 1)
        XCTAssertTrue(malformed.hasUnconfirmed)
        XCTAssertTrue(app.items.isEmpty)
        XCTAssertFalse(app.bannerMessage?.localizedCaseInsensitiveContains("already") == true)
    }

    func testPublicWebSourceDoesNotRequireAProviderConnection() throws {
        let db = try ReaderPodDatabase.inMemory()
        let app = store(db)
        let url = "https://example.notion.site/public-article"
        let block = ContentBlock(locatorID: "public-paragraph", position: 0, blockType: "paragraph", plainText: "Ordinary saved text.")
        let entry = ImportedLibraryEntry(title: "Public article", domain: "example.notion.site", sourceURL: url, blocks: [block])
        let result = app.importParsedEntries([entry])
        XCTAssertEqual(result.itemsAdded, 1)
        XCTAssertEqual(result.itemsNotSaved, 0)
        XCTAssertTrue(app.items.contains { $0.canonicalURL == entry.sourceURL })
    }

    func testSameSourceWithoutBodyMatchIsNotDuplicateAndNeverOverwritesTheOriginal() throws {
        let db = try ReaderPodDatabase.inMemory()
        let app = store(db)
        let original = file("Document", key: "same-name", note: "Existing note", highlight: true)
        XCTAssertEqual(app.importParsedEntries([original]).itemsAdded, 1)
        let originalID = try XCTUnwrap(app.items.first?.id)
        let originalAnnotation = try XCTUnwrap(app.annotations.first)
        let exact = file("Renamed import", key: "same-name", note: "Do not overwrite", highlight: true)
        let duplicate = app.importParsedEntries([exact])
        XCTAssertEqual(duplicate.itemsAlreadyPresent, 1)
        XCTAssertEqual(duplicate.totalAdded, 0)
        XCTAssertFalse(duplicate.hasUnconfirmed)
        XCTAssertEqual(app.annotations, [originalAnnotation])

        let collision = file("Document", key: "same-name", text: "Different actual body.")
        let distinctBodySameName = app.importParsedEntries([collision])
        XCTAssertEqual(distinctBodySameName.itemsNotSaved, 1)
        XCTAssertEqual(distinctBodySameName.itemsAlreadyPresent, 0)
        XCTAssertEqual(try db.scopedLibrary(.device).rows.map(\.id), [originalID])
        XCTAssertEqual(try db.scopedLibrary(.device).rows.first?.note, original.note)
        XCTAssertEqual(app.items.first?.title, original.title)
    }

    func testAnnotationWriteFailureIsPartialNotAFalseHighlightOrGhost() throws {
        let (db, path) = try isolatedWAL()
        let app = store(db)
        try inject(path, sql: """
                CREATE TRIGGER reject_annotation_insert BEFORE INSERT ON library_scoped_annotations
                BEGIN SELECT RAISE(ABORT, 'synthetic annotation disk error'); END
                """)
        let entry = file("Imported without unconfirmed highlight", key: "partial", highlight: true)
        let result = app.importParsedEntries([entry])
        XCTAssertEqual(result.itemsAdded, 1)
        XCTAssertEqual(result.itemsNotSaved, 0)
        XCTAssertEqual(result.highlightsAdded, 0)
        XCTAssertEqual(result.highlightsNotSaved, 1)
        XCTAssertTrue(result.hasUnconfirmed)
        XCTAssertTrue(app.annotations.isEmpty)
        XCTAssertEqual(store(db).items.first?.canonicalURL, entry.sourceURL)

        try inject(path, sql: "DROP TRIGGER reject_annotation_insert")
        let retry = app.importParsedEntries([entry])
        XCTAssertEqual(retry.itemsAdded, 0)
        XCTAssertEqual(retry.itemsAlreadyPresent, 1)
        XCTAssertEqual(retry.highlightsAdded, 1)
        XCTAssertEqual(store(db).annotations.map(\.noteBody), ["Imported annotation"])
    }

    func testLocalImportIsBoundToOneOwnerAndHeldWithoutCurrentAuthority() throws {
        let db = try ReaderPodDatabase.inMemory()
        let guest = store(db)
        let fileA = file("First owner only", key: "account-A", highlight: true)
        let guestFile = file("Guest only", key: "guest", highlight: true)
        XCTAssertEqual(guest.importParsedEntries([guestFile]).itemsAdded, 1)
        let a = store(db, owner: "fixture-local-a")
        a.isAuthenticated = true
        let ownerA = try XCTUnwrap(a.localLibraryScope?.owner)
        try db.setShareRecipient(ownerA)
        a.reloadFromDatabase()
        XCTAssertTrue(a.items.isEmpty)
        XCTAssertEqual(a.importParsedEntries([fileA]).itemsAdded, 1)
        XCTAssertEqual(a.annotations.map(\.articleTitle), [fileA.title])
        let rows = try db.scopedLibrary(.account(ownerA)).rows
        XCTAssertEqual(rows.map(\.readOwnerKey), [ownerA])
        XCTAssertEqual(rows.map(\.savedVia), ["file_import"])
        XCTAssertNil(rows.first?.readRevision)
        let pending = try db.fetchPendingImports().count
        XCTAssertEqual(pending, 0)

        let b = store(db, owner: "fixture-local-b")
        b.isAuthenticated = true
        let ownerB = try XCTUnwrap(b.localLibraryScope?.owner)
        try db.setShareRecipient(ownerB)
        b.reloadFromDatabase()
        XCTAssertTrue(b.items.isEmpty)
        XCTAssertTrue(b.annotations.isEmpty)
        let stale = a.importParsedEntries([file("Stale result", key: "late")])
        XCTAssertEqual(stale.itemsNotSaved, 1)
        XCTAssertEqual(stale.totalAdded, 0)
        XCTAssertTrue(try db.scopedLibrary(.account(ownerB)).rows.isEmpty)

        try db.setShareRecipient(LibraryScope.device.recipient)
        guest.reloadFromDatabase()
        XCTAssertEqual(guest.items.map(\.title), [guestFile.title])
        XCTAssertEqual(guest.annotations.map(\.articleTitle), [guestFile.title])
        try db.setShareRecipient(ownerA)
        a.reloadFromDatabase()
        XCTAssertEqual(a.items.map(\.title), [fileA.title])
        XCTAssertEqual(a.annotations.map(\.articleTitle), [fileA.title])
    }
}

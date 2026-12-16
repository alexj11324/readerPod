import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

final class OwnedOriginalPDFErasureTests: XCTestCase {
    enum FixtureFailure: Error { case storageUnavailable }

    func testVerifiedErasureRemovesOnlyTheCurrentOwnersOriginalDocuments() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let source = "readerpod://local-pdf/same-file.pdf"
        let contents = Data("%PDF-1.4 synthetic owner fixture".utf8)
        let legacy = root.appendingPathComponent("same-file.pdf")
        try contents.write(to: legacy)
        try LocalDocumentOriginal(contents, temporaryDirectory: root).commit(canonicalURL: source, owner: a, root: root)
        try LocalDocumentOriginal(contents, temporaryDirectory: root).commit(canonicalURL: source, owner: b, root: root)
        let aURL = try LocalDocumentOriginal.url(for: source, owner: a, root: root)
        let bURL = try LocalDocumentOriginal.url(for: source, owner: b, root: root)
        let book = "readerpod://local/epub/book.epub"
        let bookBytes = Data("synthetic original EPUB bytes".utf8)
        try LocalDocumentOriginal(bookBytes, temporaryDirectory: root).commit(canonicalURL: book, owner: a, root: root)
        try LocalDocumentOriginal(bookBytes, temporaryDirectory: root).commit(canonicalURL: book, owner: b, root: root)
        let aBook = try LocalDocumentOriginal.url(for: book, owner: a, root: root)
        let bBook = try LocalDocumentOriginal.url(for: book, owner: b, root: root)
        XCTAssertEqual(try Data(contentsOf: aBook), bookBytes)
        XCTAssertEqual(try Data(contentsOf: bBook), bookBytes)
        XCTAssertNotEqual(aURL, bURL)
        XCTAssertEqual(try Data(contentsOf: aURL), contents)
        XCTAssertEqual(try Data(contentsOf: bURL), contents)

        let db = try ReaderPodDatabase.inMemory()
        try db.setShareRecipient(a)
        let job = UUID()
        let response = Data("""
        {"policy":"readerpod-erasure-v1","job_id":"\(job.uuidString)","status":"completed","apple_revocation":"revoked"}
        """.utf8)
        // Even a success-looking payload is not a terminal receipt on a 503.
        XCTAssertThrowsError(try ErasureResponse.validated(response, statusCode: 503, expectedJob: job))
        XCTAssertThrowsError(try db.eraseVerifiedLibrary(owner: b) {
            XCTFail("A's active lease must not authorize B's PDF removal")
            try LocalDocumentOriginal.erase(owner: b, root: root)
        })
        XCTAssertThrowsError(try db.eraseVerifiedLibrary(owner: a) {
            throw FixtureFailure.storageUnavailable
        })
        XCTAssertNoThrow(try db.scopedLibrary(.account(a)))
        XCTAssertTrue(files.fileExists(atPath: aURL.path))
        XCTAssertTrue(files.fileExists(atPath: bURL.path))

        // A denied rename must not recursively delete any active originals.
        let parent = aURL.deletingLastPathComponent().deletingLastPathComponent()
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        XCTAssertThrowsError(try db.eraseVerifiedLibrary(owner: a) {
            try LocalDocumentOriginal.erase(owner: a, root: root)
        })
        XCTAssertEqual(try Data(contentsOf: aURL), contents)
        XCTAssertEqual(try Data(contentsOf: bURL), contents)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)

        // A failure after the rename is still a failed erasure. Only A's exact
        // pending directory is retried; the active DB scope hasn't been cleared.
        let ownerDirectory = aURL.deletingLastPathComponent()
        let pending = parent.appendingPathComponent(".erasing-" + a, isDirectory: true)
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ownerDirectory.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pending.path) }
        XCTAssertThrowsError(try db.eraseVerifiedLibrary(owner: a) {
            try LocalDocumentOriginal.erase(owner: a, root: root)
        })
        XCTAssertTrue(files.fileExists(atPath: pending.path))
        XCTAssertFalse(files.fileExists(atPath: aURL.path))
        XCTAssertEqual(try Data(contentsOf: bURL), contents)
        XCTAssertNoThrow(try db.scopedLibrary(.account(a)))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pending.path)

        // Synthetic terminal receipt only; this test never contacts a real issuer.
        let receipt = try ErasureResponse.validated(response, statusCode: 200, expectedJob: job)
        XCTAssertEqual(receipt.status, .completed)
        try db.eraseVerifiedLibrary(owner: a) {
            try LocalDocumentOriginal.erase(owner: a, root: root)
        }
        XCTAssertFalse(files.fileExists(atPath: aURL.path))
        XCTAssertEqual(try Data(contentsOf: bURL), contents)
        XCTAssertEqual(try Data(contentsOf: legacy), contents)
        XCTAssertFalse(files.fileExists(atPath: aBook.path))
        XCTAssertEqual(try Data(contentsOf: bBook), bookBytes)
        XCTAssertThrowsError(try LocalDocumentOriginal.url(
            for: "readerpod://local/epub/book.pdf", owner: a, root: root
        ))
        XCTAssertNoThrow(try LocalDocumentOriginal.erase(owner: a, root: root))
        XCTAssertThrowsError(try LocalDocumentOriginal.erase(owner: "../invalid", root: root))
        XCTAssertEqual(try Data(contentsOf: bURL), contents)
    }

    func testAbandonedFilesSelectionDoesNotKeepAStagedOriginal() throws {
        let files = FileManager.default
        let dir = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: dir) }
        try files.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            let selection = try LocalDocumentOriginal(Data("synthetic abandoned PDF".utf8), temporaryDirectory: dir)
            try withExtendedLifetime(selection) {
                XCTAssertEqual(try files.contentsOfDirectory(atPath: dir.path).count, 1)
            }
        }
        XCTAssertEqual(try files.contentsOfDirectory(atPath: dir.path), [])
    }
}

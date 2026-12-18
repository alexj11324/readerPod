import Foundation
import GRDB
@testable import ReaderPodCore
import Testing

@Suite("Recently Read: device-local history")
struct RecentlyReadTests {
    private func visit(_ id: String, url: String? = nil, at time: TimeInterval, owner: String? = "Reader-A") -> LocalRecentRead {
        LocalRecentRead(
            scope: LocalRecentRead.scope(accountID: owner), articleID: id,
            canonicalURL: url ?? "https://example.org/\(id)", title: "Article \(id)",
            sourceDomain: "example.org", authors: ["Jane Doe"], estimatedMinutes: 12,
            requiresLibrary: false, readAt: time
        )
    }

    @Test("v7 upgrade is additive, repeated visits persist newest first, and late writes cannot rewind history")
    func migrationAndReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appending(path: "history.sqlite").path
        let old = try DatabaseQueue(path: path)
        try ReaderPodDatabase.migrator.migrate(old, upTo: "v7_body_completeness")
        let saved = LocalLibraryRecord(id: "saved", articleID: "A", canonicalURL: "https://example.org/A", title: "A")
        try old.write { db in try saved.insert(db) }
        let db = try ReaderPodDatabase(dbWriter: old)
        #expect(try db.fetchItem(id: "saved")?.title == "A")
        let first = visit("A", at: 1)
        let second = visit("B", at: 2)
        let latest = visit("A", at: 3)
        try db.recordReads([first], scope: first.scope)
        try db.recordReads([second], scope: second.scope)
        try db.recordReads([latest], scope: latest.scope)
        try db.recordReads([first], scope: first.scope)
        let reopened = try ReaderPodDatabase.atPath(path)
        #expect(try reopened.recentReads(scope: first.scope) == [latest, second])
        #expect(try reopened.fetchItem(id: "saved")?.progressRatio == 0)
    }

    @Test("Stable article IDs and canonical tracking variants replace a visit, not other articles")
    func aliases() throws {
        let db = try ReaderPodDatabase.inMemory()
        let a = visit("1", url: "https://www.example.org/news/?utm_medium=mail#p", at: 1)
        let b = visit("2", url: "https://example.org/news", at: 2)
        let c = visit("2", url: "https://example.org/redirected", at: 3)
        let d = visit("3", url: "https://example.org/news?edition=1", at: 4)
        #expect(a.id == b.id)
        #expect(visit("4", url: "https://example.org/News", at: 5).id != b.id)
        #expect(visit("5", url: "https://example.org/news?slug=A", at: 6).id != visit("6", url: "https://example.org/news?slug=a", at: 6).id)
        #expect(d.id != a.id)
        for entry in [a, b, c, d] { try db.recordReads([entry], scope: entry.scope) }
        #expect(try db.recentReads(scope: a.scope) == [d, c])
    }

    @Test("Owners, including anonymous readers, cannot see or clear another owner's reads")
    func isolationAndErasure() throws {
        let db = try ReaderPodDatabase.inMemory()
        let a = visit("item", at: 1)
        let b = visit("item", at: 2, owner: "Reader-B")
        let guest = visit("item", at: 3, owner: nil)
        #expect(!a.scope.contains("Reader-A"))
        #expect(a.scope != LocalRecentRead.scope(accountID: "reader-a"))
        for entry in [a, b, guest] { try db.recordReads([entry], scope: entry.scope) }
        #expect(try db.recentReads(scope: a.scope) == [a])
        try db.deleteRecentReads(scope: a.scope, ids: [a.id])
        #expect(try db.recentReads(scope: a.scope).isEmpty)
        #expect(try db.recentReads(scope: b.scope) == [b])
        try db.deleteRecentReads(scope: b.scope)
        #expect(try db.recentReads(scope: b.scope).isEmpty)
        #expect(try db.recentReads(scope: guest.scope) == [guest])
        try db.wipeAllTables()
        #expect(try db.recentReads(scope: guest.scope).isEmpty)
    }
}

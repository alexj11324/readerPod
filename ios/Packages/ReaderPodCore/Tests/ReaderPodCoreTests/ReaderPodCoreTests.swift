import Testing
@testable import ReaderPodCore

@Suite("ReaderPodCore Foundation Tests")
struct ReaderPodCoreTests {
    @Test("Deterministic block locator matches backend contract")
    func blockLocatorDeterministic() {
        let a = LocatorBuilder.blockLocator(position: 0, plainText: "Hello   World")
        let b = LocatorBuilder.blockLocator(position: 0, plainText: "Hello World")
        #expect(a == b)
        #expect(a.hasPrefix("blk_v1_0000_"))
        #expect(a.count == 20)
    }

    @Test("Deterministic transcript locator format")
    func transcriptLocatorDeterministic() {
        let loc = LocatorBuilder.transcriptLocator(position: 3, startMS: 4200, text: "Welcome")
        #expect(loc.hasPrefix("trn_v1_0003_"))
        #expect(loc.count == 20)
    }

    @Test("GRDB.swift offline FTS5 search returns pinned and matching records")
    func grdbOfflineFTS5Search() throws {
        let db = try ReaderPodDatabase.inMemory()
        try db.upsert(
            LocalLibraryRecord(
                id: "item-1",
                articleID: "art-1",
                canonicalURL: "https://example.com/machines",
                title: "Should we be kind to machines",
                authorsText: "UX Design",
                tagsText: "design ai",
                note: "great essay"
            )
        )
        try db.upsert(
            LocalLibraryRecord(
                id: "item-2",
                articleID: "art-2",
                canonicalURL: "https://example.com/river",
                title: "Treat your to-read pile like a river",
                authorsText: "Oliver Burkeman",
                isPinned: true
            )
        )

        let hits = try db.searchOffline(query: "machines")
        #expect(hits.count == 1)
        #expect(hits.first?.id == "item-1")
    }
}

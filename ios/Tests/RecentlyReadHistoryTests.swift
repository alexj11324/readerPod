import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class RecentlyReadHistoryTests: XCTestCase {
    private final class Account { var id: String? = "fixture-first" }

    private func store(_ db: ReaderPodDatabase, account: Account = Account()) -> ReaderPodAppStore {
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, spotlightAccountIDProvider: { account.id })
        store.liveDiscoverSections = []
        store.discoverCatalog = []
        store.dismissedDiscoverTargets = []
        return store
    }

    private func card(_ id: String, path: String? = nil) -> DiscoverCardItem {
        DiscoverCardItem(
            id: "catalog-\(id)", articleID: "article-\(id)", canonicalURL: "https://example.org/\(path ?? id)",
            sourceName: "Example", sourceDomain: "example.org", authors: ["A. Reader"],
            title: "Reading \(id)", summary: "A short card summary", detectedLanguage: "en",
            translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: 12,
            coverImageURL: "https://example.org/hero.jpg", editorialTone: .slate, topics: [],
            reasonKind: .editorialPick, reasonLabel: "Editorial", publishedAt: .now,
            blocks: [
                ContentBlock(locatorID: "p1", position: 0, blockType: "paragraph", plainText: "A reader opened this article and saw the actual text."),
                ContentBlock(locatorID: "p2", position: 1, blockType: "paragraph", plainText: "The remainder of the article is visible as they scroll.")
            ], bodyCompleteness: .full
        )
    }

    @discardableResult
    private func visit(_ item: LibraryItemViewModel, in store: ReaderPodAppStore, at time: TimeInterval = 1) -> Bool {
        store.recordVisibleArticle(
            item, visibleBlocks: item.blocks, readerScope: store.readHistory.scope,
            at: Date(timeIntervalSince1970: time)
        )
    }

    func testUnsavedVisitFiltersEverySectionAndLateReplacementWithoutSavingOrDismissing() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = store(db)
        let a = card("A"), b = card("B")
        let repeatA = card("new-ID", path: "A/?utm_medium=mail#tag")
        let before = store.items
        store.liveDiscoverSections = [
            LiveDiscoverSectionModel(slug: "top_picks", title: "Top Picks", items: [a, b]),
            LiveDiscoverSectionModel(slug: "rising", title: "Rising", items: [repeatA])
        ]
        store.discoverCatalog = [DiscoverSectionModel(key: .topPicks, items: [a, repeatA, b])]
        let preview = store.makePreviewItem(from: a)
        XCTAssertTrue(store.readHistory.entries.isEmpty)
        XCTAssertTrue(visit(preview, in: store))
        XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items), [b])
        XCTAssertEqual(store.visibleDiscoverSections.flatMap(\.items), [b])
        XCTAssertTrue(store.localSimilarDiscoverCards(for: b).isEmpty)
        store.liveDiscoverSections = [LiveDiscoverSectionModel(slug: "new", title: "New", items: [repeatA])]
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        store.liveDiscoverSections = []
        XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items), [b])
        XCTAssertTrue(store.dismissedDiscoverTargets.isEmpty)
        XCTAssertFalse(store.isCardDismissed(a))
        XCTAssertEqual(store.items, before)
        XCTAssertFalse(store.isDiscoverCardSaved(a))
        let restored = self.store(db)
        let recent = try XCTUnwrap(restored.readHistory.entries.first)
        let replay = try XCTUnwrap(restored.itemForRecentRead(recent))
        XCTAssertEqual(replay.canonicalURL, a.canonicalURL)
        XCTAssertEqual(replay.importStatus, "queued")
        XCTAssertTrue(replay.blocks.isEmpty)
        XCTAssertFalse(restored.isDiscoverCardSaved(a))
    }

    func testReadRequiresVisibleFullProseAndNeverCountsErrorsOrCachedSummary() throws {
        let store = store(try .inMemory())
        let original = store.makePreviewItem(from: card("A"))
        XCTAssertFalse(store.recordVisibleArticle(original, visibleBlocks: [], readerScope: store.readHistory.scope))
        for completeness in [BodyCompleteness.summaryOnly, .partial, .empty] {
            var item = original
            item.bodyCompleteness = completeness
            XCTAssertFalse(visit(item, in: store))
        }
        for state in [AccessState.fetchFailed, .unsupportedFormat, .paywallPreview, .partialExtraction] {
            var item = original
            item.accessState = state
            XCTAssertFalse(visit(item, in: store))
        }
        for status in ["queued", "failed"] {
            var item = original
            item.importStatus = status
            XCTAssertFalse(visit(item, in: store))
        }
        var summary = original
        summary.blocks = [ContentBlock(locatorID: "blk_0001_summary", position: 0, blockType: "paragraph", plainText: "Summary only")]
        XCTAssertFalse(visit(summary, in: store))
        XCTAssertTrue(store.readHistory.entries.isEmpty)
    }

    func testReopenReordersAndResolvesSavedItemWithoutChangingQueueOrProgress() throws {
        let store = store(try .inMemory())
        let a = card("A"), b = card("B")
        let unsaved = store.makePreviewItem(from: a)
        XCTAssertTrue(visit(unsaved, in: store, at: 1))
        let first = try XCTUnwrap(store.readHistory.entries.first)
        var saved = b.toLibraryItemViewModel()
        saved.bodyCompleteness = .full
        store.items = [saved]
        XCTAssertTrue(visit(saved, in: store, at: 2))
        XCTAssertEqual(store.readHistory.entries.map(\.articleID), [b.articleID, a.articleID])
        store.discoverCatalog = [DiscoverSectionModel(key: .topPicks, items: [a])]
        let reopened = try XCTUnwrap(store.itemForRecentRead(first))
        XCTAssertTrue(visit(reopened, in: store, at: 3))
        XCTAssertEqual(store.readHistory.entries.map(\.articleID), [a.articleID, b.articleID])
        XCTAssertEqual(store.items, [saved])
        XCTAssertEqual(store.searchResults(for: "Reading B").map(\.id), [saved.id])
        store.items.append(a.toLibraryItemViewModel())
        XCTAssertEqual(store.itemForRecentRead(first)?.id, a.toLibraryItemViewModel().id)
    }

    func testExplicitReadUnreadAndUndoRespectIndependentFeedback() throws {
        let store = store(try .inMemory())
        let a = card("A")
        let item = a.toLibraryItemViewModel()
        store.items = [item]
        store.discoverCatalog = [DiscoverSectionModel(key: .topPicks, items: [a])]
        store.setReadStatus(itemID: item.id, isRead: true)
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        store.performUndo()
        XCTAssertFalse(store.visibleLiveDiscoverSections.isEmpty)
        store.setReadStatus(itemID: item.id, isRead: true)
        store.setReadStatus(itemID: item.id, isRead: false)
        XCTAssertFalse(store.visibleLiveDiscoverSections.isEmpty)
        store.performUndo()
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        store.dismissedDiscoverTargets = [.article(a.id)]
        store.setReadStatus(itemID: item.id, isRead: false)
        XCTAssertTrue(store.readHistory.entries.isEmpty)
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        store.dismissedDiscoverTargets = []
    }

    func testPrivateHistoryReconcilesAccountsRejectsStaleCallbacksAndExportsOnlyOwnReads() throws {
        let db = try ReaderPodDatabase.inMemory()
        let account = Account()
        let store = store(db, account: account)
        let a = store.makePreviewItem(from: card("A"))
        let oldScope = store.readHistory.scope
        XCTAssertTrue(visit(a, in: store))
        let entry = try XCTUnwrap(store.readHistory.entries.first)
        XCTAssertTrue(store.exportPersonalDataMarkdown().contains("Reading A"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(store.exportPersonalDataJSON().utf8)) as? [String: Any])
        XCTAssertEqual((json["recently_read"] as? [[String: Any]])?.count, 1)
        XCTAssertFalse(store.exportPersonalDataJSON().contains(oldScope))
        account.id = "fixture-second"
        XCTAssertTrue(store.readHistory.entries.isEmpty)
        XCTAssertNil(store.itemForRecentRead(entry))
        XCTAssertFalse(store.exportPersonalDataJSON().contains("Reading A"))
        store.reconcileAuthenticationState()
        XCTAssertTrue(store.readHistory.entries.isEmpty)
        XCTAssertNil(store.itemForRecentRead(entry))
        XCTAssertFalse(store.recordVisibleArticle(a, visibleBlocks: a.blocks, readerScope: oldScope))
        XCTAssertFalse(store.exportPersonalDataJSON().contains("Reading A"))
        account.id = "fixture-first"
        store.reconcileAuthenticationState()
        XCTAssertEqual(store.readHistory.entries, [entry])
        store.readHistory.clear()
        XCTAssertTrue(try db.recentReads(scope: oldScope).isEmpty)
    }

    func testReadHistorySurvivesBeyondLegacyWindowAndKeepsDistinctPathsAndQueryValues() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = store(db)
        let read = card("C", path: "Essay?id=aB")
        let second = card("D")
        let c = store.makePreviewItem(from: read)
        let d = store.makePreviewItem(from: second)
        let a = store.makePreviewItem(from: card("A"))
        var failed = store.makePreviewItem(from: card("B"))
        failed.importStatus = "failed"
        XCTAssertFalse(visit(failed, in: store))
        XCTAssertTrue(visit(c, in: store, at: 1))
        XCTAssertTrue(visit(d, in: store, at: 2))
        XCTAssertTrue(visit(c, in: store, at: 3))
        XCTAssertEqual(store.readHistory.entries.map(\.articleID), [c.articleID, d.articleID])
        XCTAssertFalse(store.readHistory.entries.contains { $0.articleID == a.articleID })
        let rows = (0..<255).map { store.makePreviewItem(from: card("extra-\($0)")) }
        store.readHistory.record(rows, at: Date(timeIntervalSince1970: 4))
        let relaunched = self.store(db)
        let alias = card("C", path: "sourced/from/different/site")
        let trackingVariant = card("tracked", path: "Essay?id=aB&utm_campaign=letter#header")
        let differentPath = card("lower", path: "essay?id=aB")
        let differentQuery = card("query", path: "Essay?id=ab")
        relaunched.liveDiscoverSections = [
            LiveDiscoverSectionModel(slug: "top_picks", title: "Top Picks", items: [read, second, alias]),
            LiveDiscoverSectionModel(slug: "rising", title: "Rising", items: [trackingVariant, differentPath, differentQuery])
        ]
        XCTAssertEqual(relaunched.visibleLiveDiscoverSections.flatMap(\.items), [differentPath, differentQuery])
        XCTAssertEqual(relaunched.readHistory.entries.count, 257)
        XCTAssertFalse(relaunched.isDiscoverCardSaved(read))
        XCTAssertFalse(relaunched.isDiscoverCardSaved(second))
    }

    func testReopenCannotSubstituteSavedLookalikeOrSaveTransientArticle() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = store(db)
        let actual = card("C", path: "Essay?id=aB")
        let lookalike = card("other", path: "essay?id=ab").toLibraryItemViewModel()
        store.items = [lookalike]
        let reading = store.makePreviewItem(from: actual)
        XCTAssertEqual(reading.articleID, actual.articleID)
        XCTAssertTrue(visit(reading, in: store))
        let entry = try XCTUnwrap(store.readHistory.entries.first)
        let replay = try XCTUnwrap(store.itemForRecentRead(entry))
        XCTAssertEqual(store.resolvedLibraryItem(for: replay).canonicalURL, actual.canonicalURL)
        XCTAssertFalse(store.isItemSavedInQueue(replay))
        XCTAssertEqual(store.items, [lookalike])
        let saved = card("from-library", path: "Essay?id=aB&utm_source=test").toLibraryItemViewModel()
        store.items.append(saved)
        XCTAssertEqual(store.itemForRecentRead(entry)?.id, saved.id)
    }

    func testBatchReadUndoAndDeletingPrivateItemLeaveNoOrphan() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = store(db)
        var privateItem = card("private").toLibraryItemViewModel()
        privateItem.accessState = .authorizedFull
        let publicItem = card("public").toLibraryItemViewModel()
        let before = [privateItem, publicItem]
        store.items = before
        store.markInboxItemsRead(Set(before.map(\.id)), archiveAfter: true)
        XCTAssertEqual(store.readHistory.entries.count, 2)
        XCTAssertTrue(store.items.allSatisfy { $0.progressRatio == 1 && $0.state == .archive })
        store.performUndo()
        XCTAssertTrue(store.readHistory.entries.isEmpty)
        XCTAssertEqual(store.items, before)
        store.setReadStatus(itemID: privateItem.id, isRead: true)
        let record = try XCTUnwrap(store.readHistory.entries.first)
        XCTAssertTrue(record.requiresLibrary)
        XCTAssertTrue(record.canonicalURL.isEmpty)
        store.deleteItem(privateItem.id)
        XCTAssertTrue(store.readHistory.entries.isEmpty)
        XCTAssertNil(store.itemForRecentRead(record))
        store.performUndo()
        XCTAssertEqual(store.readHistory.entries, [record])
        XCTAssertEqual(store.itemForRecentRead(record)?.id, privateItem.id)
    }
}

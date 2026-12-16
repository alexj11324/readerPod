#if DEBUG
import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

@MainActor
final class ReadAuthorityTests: XCTestCase {
    private let url = "https://fixture.invalid/story"

    func testLinkLabelNeedsPositiveOwnerMarkerAndMissingBodyGetsNoSyntheticEstimate() throws {
        let (store, original) = try fixture()
        var item = original
        item.estimatedMinutes = 1
        item.importStatus = "fallback"
        item.accessState = .metadataOnly
        XCTAssertFalse(store.isConfirmedLibraryLink(item))
        XCTAssertFalse(item.shouldDisplayReadingTime)
        XCTAssertNil(item.mediaStateLabel(nil))
        XCTAssertEqual(item.mediaStateLabel(nil, confirmedLink: true), "Link only · Unread")
        XCTAssertEqual(AccessStateBannerView(
            accessState: .metadataOnly, onOpenOriginal: {}
        ).titleText, "Article details only")
        XCTAssertEqual(AccessStateBannerView(
            accessState: .metadataOnly, isConfirmedLink: true, onOpenOriginal: {}
        ).titleText, "Link only")
        for state in [AccessState.publicFull, .authorizedFull] {
            item.accessState = state
            item.importStatus = "ready"
            item.bodyCompleteness = .empty
            XCTAssertFalse(item.shouldDisplayReadingTime)
            let banner = AccessStateBannerView(accessState: state, onOpenOriginal: {}, onRetry: {})
            XCTAssertEqual(banner.titleText, "Full text unavailable")
            XCTAssertTrue(banner.detailText.contains("Try again"))
            item.bodyCompleteness = .full
            XCTAssertTrue(item.shouldDisplayReadingTime)
        }
        item.importStatus = "queued"
        XCTAssertFalse(item.shouldDisplayReadingTime)
    }

    private func fixture() throws -> (ReaderPodAppStore, LibraryItemViewModel) {
        let db = try ReaderPodDatabase.inMemory()
        let row = LocalLibraryRecord(
            id: "fixture-item", articleID: "fixture-doc", canonicalURL: url,
            sourceDomain: "fixture", title: "Fixture story", state: "queue", accessState: "public_full"
        )
        try db.upsert(row)
        let store = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        return (store, try XCTUnwrap(store.items.first))
    }

    private func story(_ suffix: String = "") -> LiveDiscoverCard {
        LiveDiscoverCard(catalogItemID: "receipt-\(suffix)", articleID: "edge-\(suffix)",
            canonicalURL: url + suffix, title: "Fixture story " + suffix, summary: "", sourceName: "Fixture",
            sourceDomain: "fixture", publishedAt: "2026-01-02T12:00:00Z")
    }

    private func staleHome() -> DiscoverResult<LiveDiscoverFeedResponse> {
        let section = LiveDiscoverSection(sectionKey: "top_picks", title: "Top Picks", cards: [story(), story("-peer")])
        var feed = LiveDiscoverFeedResponse(sections: [section])
        feed.homeScan = .end
        return .loaded(feed, lifetime: 600)
    }

    func testLateProjectionCannotRestoreCompletedItemAndManualUnreadWinsAcrossAllSections() async throws {
        let (store, item) = try fixture()
        let choice = try XCTUnwrap(store.readSelection(item))
        guard item.accessState == .publicFull else { return XCTFail("Expected public content") }
        let alreadyProjected = staleHome()
        defer { store.discoverFeedProbe = nil; store.dismissUndo() }
        store.discoverFeedProbe = { _ in
            // After ticket capture, before a precomputed HTTP body is applied.
            XCTAssertTrue(store.toggleReadStatus(choice))
            return alreadyProjected
        }
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        let all = store.liveDiscoverSections.flatMap(\.items)
        XCTAssertTrue(all.contains { $0.canonicalURL == self.url }, "Old body must still include the completed story")
        let seed = DiscoverRelatedSeed(card: try XCTUnwrap(all.first(where: { $0.canonicalURL == self.url + "-peer" })))
        let rendered = store.visibleLiveDiscoverSections.flatMap(\.items)
        XCTAssertEqual(rendered.map(\.canonicalURL), [url + "-peer"])
        XCTAssertTrue(store.visibleRelatedCards([story()], seed: seed).isEmpty)
        XCTAssertFalse(store.toggleReadStatus(choice), "Menus opened before a state change cannot overwrite it")
        let completed = try XCTUnwrap(store.items.first)
        XCTAssertTrue(completed.isCompleted)
        XCTAssertTrue(store.toggleReadStatus(store.readSelection(completed)))
        XCTAssertFalse(try XCTUnwrap(store.items.first).isCompleted)
        XCTAssertTrue(store.visibleLiveDiscoverSections.flatMap(\.items).contains { $0.canonicalURL == self.url })
        XCTAssertEqual(store.visibleRelatedCards([story()], seed: seed).map(\.canonicalURL), [url])
    }

    func testBulkInboxConfirmationNeverExpandsOrCrossesSession() throws {
        let db = try ReaderPodDatabase.inMemory()
        for id in ["a", "b", "c"] {
            try db.upsert(LocalLibraryRecord(
                id: id, articleID: "document-" + id, canonicalURL: url + id,
                sourceDomain: "fixture", title: id, state: "inbox", readCompleted: false
            ))
        }
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil,
                                     overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
        defer { store.dismissUndo() }
        let subset = store.items.filter { $0.id != "c" }
        let consent = try XCTUnwrap(store.inboxReadSelection(subset))
        XCTAssertEqual(consent.count, 2)
        XCTAssertFalse(store.confirmInboxRead(consent, visibleUnread: store.items, archiveAfter: true))
        XCTAssertTrue(store.items.allSatisfy { !$0.isCompleted && $0.state == .inbox })
        store.resetDiscoverSession()
        XCTAssertFalse(store.confirmInboxRead(consent, visibleUnread: subset, archiveAfter: true))
        let refreshed = try XCTUnwrap(store.inboxReadSelection(subset))
        XCTAssertTrue(store.confirmInboxRead(refreshed, visibleUnread: Array(subset.reversed()), archiveAfter: true))
        store.reloadFromDatabase()
        let retained = try XCTUnwrap(store.items.first { $0.id == "c" })
        XCTAssertFalse(retained.isCompleted)
        XCTAssertEqual(retained.state, .inbox)
        XCTAssertEqual(store.items.filter { $0.state == .archive && $0.isCompleted }.count, 2)
    }

    func testOldTicketAndOldActionCannotCrossSameOwnerReset() async throws {
        let (store, item) = try fixture()
        let choice = try XCTUnwrap(store.readSelection(item))
        let old = staleHome()
        defer { store.discoverFeedProbe = nil; store.dismissUndo() }
        store.discoverFeedProbe = { _ in
            store.resetDiscoverSession()
            return old
        }
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        XCTAssertTrue(store.liveDiscoverSections.isEmpty)
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        XCTAssertFalse(store.toggleReadStatus(choice))
        XCTAssertFalse(try XCTUnwrap(store.items.first).isCompleted)
        let fresh = try XCTUnwrap(store.readSelection(item))
        XCTAssertNotEqual(fresh.edition, choice.edition)
        XCTAssertTrue(store.toggleReadStatus(fresh))
    }

    func testRenderedPinAndFavoriteDoNotUndoAnAlreadyAchievedIntent() throws {
        let (store, item) = try fixture()
        func snapshot() throws -> ReaderPodAppStore.QueueSelection {
            let current = try XCTUnwrap(store.items.first)
            return try XCTUnwrap(ReaderPodAppStore.QueueSelection(current, epoch: store.relatedSession?.epoch))
        }
        let add = try snapshot()
        store.togglePin(item.id)
        store.performQueueCommand(.pin, on: add)
        XCTAssertTrue(try XCTUnwrap(store.items.first).isPinned)
        // A change to a different flag must not invalidate the requested field.
        store.performQueueCommand(.favorite, on: add)
        store.performQueueCommand(.favorite, on: add)
        store.reloadFromDatabase()
        let updated = try XCTUnwrap(store.items.first)
        XCTAssertTrue(updated.isFavorite && updated.isPinned)
        let remove = try snapshot()
        store.togglePin(item.id)
        store.toggleFavorite(item.id)
        store.performQueueCommand(.pin, on: remove)
        store.performQueueCommand(.favorite, on: remove)
        store.reloadFromDatabase()
        let retained = try XCTUnwrap(store.items.first)
        XCTAssertFalse(retained.isPinned || retained.isFavorite)
    }

    func testQueueActionsRequireCurrentRowAndSessionBeforeMovingOrDeleting() throws {
        let (store, item) = try fixture()
        defer { store.dismissUndo() }
        typealias Choice = ReaderPodAppStore.QueueSelection
        let epoch = try XCTUnwrap(store.relatedSession?.epoch)
        let original = try XCTUnwrap(Choice(item, epoch: epoch))
        XCTAssertNotNil(store.currentQueueItem(original))
        var copy = item
        copy.contentVersion += 1
        XCTAssertNil(store.currentQueueItem(Choice(copy, epoch: epoch)))
        copy = item
        copy.accessState = .metadataOnly
        XCTAssertNil(store.currentQueueItem(Choice(copy, epoch: epoch)))
        copy = item
        copy.readOwnerKey = "different-owner"
        XCTAssertNil(store.currentQueueItem(Choice(copy, epoch: epoch)))
        copy = item
        copy.progressRatio = 0.34
        XCTAssertNotNil(store.currentQueueItem(Choice(copy, epoch: epoch)))
        store.resetDiscoverSession()
        XCTAssertNil(store.currentQueueItem(original))
        store.performQueueCommand(.archive, on: original)
        store.performQueueCommand(.delete, on: original)
        XCTAssertEqual(try XCTUnwrap(store.items.first).state, .queue)
        let fresh = try XCTUnwrap(Choice(item, epoch: store.relatedSession?.epoch))
        store.performQueueCommand(.archive, on: fresh)
        store.performQueueCommand(.delete, on: fresh)
        store.reloadFromDatabase()
        XCTAssertEqual(try XCTUnwrap(store.items.first).state, .archive)
    }
}
#endif

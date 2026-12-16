import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest
import SwiftUI
import UIKit

@MainActor
final class ScopedSubscriptionsTests: XCTestCase {
    private let first = FeedSubscriptionItem(
        id: "first", feedURL: "https://example.org/feed/one", title: "One", siteDomain: "example.org"
    )
    private let second = FeedSubscriptionItem(
        id: "second", feedURL: "https://example.org/feed/two", title: "Two", siteDomain: "example.org"
    )

    private func parsed(_ slug: String) throws -> ParsedRSSFeed {
        let rss = """
        <rss version="2.0"><channel><title>Offline feed</title><link>https://example.org</link>
        <item><title>Local \(slug)</title><link>https://example.org/\(slug)</link>
        <description>Summary only.</description></item></channel></rss>
        """
        let source = try XCTUnwrap(URL(string: "https://example.org/feed"))
        return try RSSFeedFetcher().parse(data: Data(rss.utf8), baseURL: source, maxEntries: 2)
    }

    func testShowingFollowingNeverDeletesBasedOnASubstring() throws {
        let db = try ReaderPodDatabase.inMemory()
        // No domain or writer lookup; URL content must not act as a delete command.
        let source = FeedSubscriptionItem(
            id: "not-a-seed", feedURL: "https://example.org/example-broken-blog/rss",
            title: "Private source", siteDomain: "", sourceKind: .feed
        )
        let store = ReaderPodAppStore(
            database: db, subscriptions: [source], apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        let before = try db.feedSnapshot(.device)
        XCTAssertNotNil(before.generation)
        var appeared = false
        let view = SubscriptionsView(store: store).onAppear { appeared = true }
        let host = UIHostingController(rootView: view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        window.rootViewController = host
        defer { window.isHidden = true; window.rootViewController = nil }
        window.isHidden = false
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(appeared)
        XCTAssertEqual(store.subscriptions, [source])
        XCTAssertEqual(try db.feedSnapshot(.device).generation, before.generation)
        XCTAssertEqual(try db.feedSnapshot(.device).payload, before.payload)
    }

    func testFollowingUndoAndInboxCleanupAreBoundToOneSessionAndSource() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: db, subscriptions: [first, second], apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        let original = try XCTUnwrap(store.currentFeedLease)
        XCTAssertEqual(store.ingestAlreadyParsedFeed(try parsed("one"), subscriptionID: first.id), 1)
        XCTAssertEqual(store.ingestAlreadyParsedFeed(try parsed("two"), subscriptionID: second.id), 1)
        XCTAssertEqual(store.subscriptions.map(\.unreadInboxCount), [1, 1])
        let a = try XCTUnwrap(store.subscriptions.first)
        XCTAssertTrue(store.removeFollow(a.id, clearUnreadInbox: true))
        XCTAssertEqual(store.items.map(\.canonicalURL), ["https://example.org/two"])
        XCTAssertEqual(store.subscriptions.map(\.id), [second.id])
        XCTAssertNil(store.feedWorkspace.journal.next(active: [second.id]))
        store.loadFeedWorkspace(force: true)
        XCTAssertFalse(store.stillFollowing(second.id, url: second.feedURL, lease: original))
        store.restoreSubscription(a)
        XCTAssertEqual(store.subscriptions.map(\.id), [second.id])
        let b = try XCTUnwrap(store.subscriptions.first)
        store.unsubscribeFeed(b.id)
        store.restoreSubscription(b)
        XCTAssertEqual(store.subscriptions.map(\.id), [second.id])
        let restored = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        XCTAssertEqual(restored.subscriptions.map(\.id), [second.id])
        XCTAssertEqual(restored.items.map(\.canonicalURL), ["https://example.org/two"])
    }

    func testGuestThenAThenGuestThenBThenARetainsOnlyEachOwnersCatalog() throws {
        let db = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: db, subscriptions: [first], apiBaseURL: nil,
            overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
        )
        XCTAssertEqual(store.ingestAlreadyParsedFeed(try parsed("device"), subscriptionID: first.id), 1)
        let guest = try XCTUnwrap(store.currentFeedLease)
        let a = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { "scope-rss-a" }
        )
        a.isAuthenticated = true
        let ownerA = try XCTUnwrap(a.localLibraryScope?.owner)
        try db.setShareRecipient(ownerA)
        a.reloadFromDatabase()
        XCTAssertTrue(a.subscriptions.isEmpty)
        XCTAssertTrue(a.items.isEmpty)
        XCTAssertEqual(a.ingestAlreadyParsedFeed(try parsed("leak"), subscriptionID: first.id), 0)
        a.subscriptions = [second]
        XCTAssertEqual(a.ingestAlreadyParsedFeed(try parsed("account"), subscriptionID: second.id), 1)
        XCTAssertEqual(a.items.map(\.readOwnerKey), [ownerA])
        XCTAssertFalse(a.stillFollowing(first.id, url: first.feedURL, lease: guest))
        try db.setShareRecipient(LibraryScope.device.recipient)
        store.reloadFromDatabase()
        XCTAssertEqual(store.subscriptions.map(\.id), [first.id])
        XCTAssertEqual(store.items.map(\.canonicalURL), ["https://example.org/device"])
        let b = ReaderPodAppStore(
            database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { "scope-rss-b" }
        )
        b.isAuthenticated = true
        let ownerB = try XCTUnwrap(b.localLibraryScope?.owner)
        try db.setShareRecipient(ownerB)
        b.reloadFromDatabase()
        XCTAssertTrue(b.subscriptions.isEmpty)
        XCTAssertTrue(b.items.isEmpty)
        b.restoreSubscription(second)
        XCTAssertTrue(b.subscriptions.isEmpty)
        XCTAssertNil(a.updateFeedRows([]))
        try db.setShareRecipient(ownerA)
        a.reloadFromDatabase()
        XCTAssertEqual(a.subscriptions.map(\.id), [second.id])
        XCTAssertEqual(a.items.map(\.canonicalURL), ["https://example.org/account"])
    }
}

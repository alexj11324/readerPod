import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class FollowActionIdentityTests: XCTestCase {
    private func feed(_ id: String, url: String, author: String? = nil) -> FeedSubscriptionItem {
        FeedSubscriptionItem(id: id, feedURL: url, title: "Writer", siteDomain: "example.org",
                             sourceKind: .feed, authorID: author)
    }

    func testNoDomainDisplayNameOrOpaqueURLFallbackForWrites() {
        let source = feed("active", url: "https://example.org/A?key=ABC", author: "writer-a")
        let rows = [source]
        for other in [
            "https://example.org/B", "https://example.org/a?key=ABC",
            "https://example.org/A?key=abc", "https://www.example.org/A?key=ABC",
            "http://example.org/A?key=ABC", "https://example.org/A/?key=ABC", ""
        ] {
            XCTAssertNil(FollowActionIdentity.match(rows, urls: [other]))
        }
        XCTAssertEqual(
            FollowActionIdentity.match(rows, urls: ["https://EXAMPLE.org:443/A?key=ABC#fragment"]),
            source
        )
        XCTAssertNil(FollowActionIdentity.match(rows, urls: [], author: "writer-b"))
        XCTAssertEqual(FollowActionIdentity.match(rows, urls: [], author: "writer-a"), source)
        let alias = feed("other", url: "https://example.org/B", author: "writer-a")
        XCTAssertNil(FollowActionIdentity.match(rows + [alias], urls: [], author: "writer-a"))
        XCTAssertNil(FollowActionIdentity.match(rows + [alias], urls: [source.feedURL, alias.feedURL]))
        XCTAssertEqual(FollowActionIdentity.match(rows + [alias], urls: [alias.feedURL]), alias)
    }

    func testLateDiscoveryResultCannotBindReplacementOrNewLease() throws {
        let db = try ReaderPodDatabase.inMemory()
        let source = feed("first", url: "https://example.org/feed")
        let store = ReaderPodAppStore(
            database: db, subscriptions: [source], apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let original = try XCTUnwrap(store.currentFeedLease)
        XCTAssertTrue(store.acceptsFeedResult(original))
        XCTAssertEqual(store.feedPreviewRecipient(source, lease: original), source)
        XCTAssertNil(store.feedPreviewRecipient(nil, lease: original))
        store.unsubscribeFeed(source.id)
        let replacement = feed("next", url: source.feedURL)
        store.subscriptions = [replacement]
        XCTAssertNil(store.feedPreviewRecipient(source, lease: original))
        XCTAssertEqual(store.feedPreviewRecipient(replacement, lease: original), replacement)
        store.loadFeedWorkspace(force: true)
        XCTAssertFalse(store.acceptsFeedResult(original))
        XCTAssertNil(store.feedPreviewRecipient(replacement, lease: original))
        let active = try XCTUnwrap(store.currentFeedLease)
        XCTAssertEqual(store.feedPreviewRecipient(replacement, lease: active), replacement)
        store.subscriptions = [feed("next", url: "https://example.org/changed")]
        XCTAssertNil(store.feedPreviewRecipient(replacement, lease: active))
    }
}

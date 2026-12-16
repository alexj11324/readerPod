import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class FeedRecoveryTests: XCTestCase {
    private let owner = String(repeating: "a", count: 64)
    private let epoch = UUID()
    private let source = FeedSubscriptionDTO(
        id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01", feedURL: "https://example.org/rss?edition=EN",
        title: "Original", status: .paused
    )

    private var workspace: FeedWorkspace {
        var value = FeedWorkspace()
        value.lease = FeedLease(scope: .account(owner), epoch: UUID())
        value.hasLegacy = true
        return value
    }

    private func ticket(_ initial: FeedWorkspace) throws -> FeedRestoreTicket {
        FeedRestoreTicket(
            lease: try XCTUnwrap(initial.lease), generation: initial.generation, readingEpoch: epoch
        )
    }

    func testRecoveryAddsOnlyMissingReceiptsAndNeverPrunesOrPosts() throws {
        var prior = workspace
        let local = FeedSubscriptionItem(
            id: "local", feedURL: "https://example.org/rss?edition=en",
            title: "Local title", siteDomain: "example.org", sourceKind: .feed
        )
        prior.rows = [local]
        let proof = try ticket(prior)
        let recovered = try FeedRecovery(
            listing: [source], workspace: prior, ticket: proof, owner: owner, epoch: epoch
        )
        XCTAssertEqual(recovered.added, 1)
        XCTAssertEqual(recovered.skipped, 0)
        XCTAssertEqual(recovered.rows.first, local)
        let restored = try XCTUnwrap(recovered.rows.last)
        XCTAssertEqual(restored.feedURL, source.feedURL)
        XCTAssertEqual(restored.status, .paused)
        XCTAssertEqual(restored.sourceKind, .feed)
        XCTAssertNotEqual(restored.id, source.id)
        XCTAssertNil(recovered.journal.next(active: [local.id, restored.id]))
        XCTAssertEqual(recovered.journal.next(active: [local.id]), .unfollow(localID: restored.id, receiptID: source.id))
        prior.rows = recovered.rows
        prior.journal = recovered.journal
        for listing in [[source], []] {
            let next = try FeedRecovery(listing: listing, workspace: prior, ticket: proof, owner: owner, epoch: epoch)
            XCTAssertEqual(next.rows, prior.rows)
            XCTAssertEqual(next.journal, prior.journal)
            XCTAssertEqual(next.added, 0)
        }
    }

    func testNoAdoptionByAddressOrAnonymousRecovery() throws {
        var prior = workspace
        prior.rows = [FeedSubscriptionItem(
            id: "old", feedURL: source.feedURL, title: "Untouched", siteDomain: "example.org"
        )]
        let plan = try FeedRecovery(
            listing: [source], workspace: prior, ticket: ticket(prior), owner: owner, epoch: epoch
        )
        XCTAssertEqual(plan.skipped, 1)
        XCTAssertEqual(plan.rows, prior.rows)
        XCTAssertEqual(plan.journal, FeedSyncJournal())
        prior.lease = FeedLease(scope: .device, epoch: UUID())
        XCTAssertThrowsError(try FeedRecovery(
            listing: [source], workspace: prior, ticket: ticket(prior), owner: nil, epoch: epoch
        ))
    }

    func testRecoveryFencedByLeaseEpochCatalogGenerationAndPendingUnfollow() throws {
        var prior = workspace
        let proof = try ticket(prior)
        func refused(_ value: FeedWorkspace) {
            XCTAssertThrowsError(try FeedRecovery(
                listing: [source], workspace: value, ticket: proof, owner: owner, epoch: epoch
            ))
        }
        let other = String(repeating: "b", count: 64)
        XCTAssertThrowsError(try FeedRecovery(
            listing: [source], workspace: prior, ticket: proof, owner: other, epoch: epoch
        ))
        XCTAssertThrowsError(try FeedRecovery(
            listing: [source], workspace: prior, ticket: proof, owner: owner, epoch: UUID()
        ))
        let switched = workspace
        refused(switched)
        prior.generation = "another-commit"
        refused(prior)
        prior.generation = nil
        try prior.journal.restore(["removed": source])
        refused(prior)
        XCTAssertEqual(prior.journal.next(active: []), .unfollow(localID: "removed", receiptID: source.id))
    }

    func testMalformedListingCannotPartiallyInstallRecords() throws {
        let prior = workspace
        let invalid = FeedSubscriptionDTO(
            id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbb01", feedURL: "file:///private/feed",
            title: "Invalid", status: .active
        )
        for bad in [source, invalid] {
            XCTAssertThrowsError(try FeedRecovery(
                listing: [source, bad], workspace: prior, ticket: ticket(prior), owner: owner, epoch: epoch
            ))
        }
        XCTAssertTrue(prior.rows.isEmpty)
        XCTAssertEqual(prior.journal, FeedSyncJournal())
    }
}

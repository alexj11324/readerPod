import Foundation
import XCTest
@testable import ReaderPod

final class ViewportContractQATests: XCTestCase {
    func testOnlyMatchingIssuedCardAndTypedCursorSurviveDecode() throws {
        let approved = String(repeating: "a", count: 32)
        let card = LiveDiscoverCard(
            catalogItemID: "card-a", articleID: "work-a", canonicalURL: "https://qa.invalid/work-a",
            title: "Synthetic ReaderPod card", summary: "", authors: [], sourceName: "QA", sourceDomain: "qa.invalid",
            topics: ["ai"], contentKind: "article", audioEnclosureURL: nil
        )
        let canonical = LiveDiscoverFeedResponse(
            sections: [LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: [card])]
        )
        func wire(_ tags: [String: String]) throws -> Data {
            let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(canonical))
            var dict = try XCTUnwrap(raw as? [String: Any])
            dict["home_scan"] = ["state": "end", "next_cursor": NSNull()]
            dict["home_read_policy"] = "completed-v3"
            dict["home_history_policy"] = "meaningful-v1"
            dict["home_viewport"] = ["ticket": "fixture-opaque-receipt", "tags": tags]
            return try JSONSerialization.data(withJSONObject: dict)
        }
        let bytes = try wire(["card-a": approved])
        let response = try LiveDiscoverService.decodeFeed(bytes, scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true)
        XCTAssertEqual(response.issuedViewport?.tags, ["card-a": approved])
        XCTAssertEqual(response.homeScan, .end)
        let cache = try JSONEncoder().encode(response)
        let encoded = String(decoding: cache, as: UTF8.self)
        XCTAssertFalse(encoded.contains("fixture-opaque-receipt"))
        XCTAssertFalse(encoded.contains(approved))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(bytes))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(try wire(["card-b": approved]), scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(try wire(["card-a": "bad-tag"]), scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true))
    }

    func testSignedCapabilityOfferMayDeclineOptionalViewportWithoutChangingHomeProtocol() throws {
        let tag = String(repeating: "a", count: 32)
        func wire(includeViewport: Bool, tags: [String: String] = [:], policy: String? = "completed-v3") throws -> Data {
            var body: [String: Any] = [
                "sections": [],
                "home_scan": ["state": "end", "next_cursor": NSNull()],
            ]
            if let policy { body["home_read_policy"] = policy }
            body["home_history_policy"] = "meaningful-v1"
            if includeViewport { body["home_viewport"] = ["ticket": "fixture-opaque-receipt", "tags": tags] }
            return try JSONSerialization.data(withJSONObject: body)
        }
        let ordinary = try wire(includeViewport: false)
        let issuedEmpty = try wire(includeViewport: true)
        XCTAssertNil(try LiveDiscoverService.decodeFeed(ordinary, scanHeader: DiscoverHomeScan.start, acceptsViewportOffer: true, signedLiveTraversal: true).issuedViewport)
        XCTAssertEqual(try LiveDiscoverService.decodeFeed(issuedEmpty, scanHeader: DiscoverHomeScan.start, acceptsViewportOffer: true, signedLiveTraversal: true).issuedViewport?.tags, [:])
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(ordinary, scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(issuedEmpty, scanHeader: DiscoverHomeScan.start))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(
            try wire(includeViewport: false, policy: nil), scanHeader: DiscoverHomeScan.start, acceptsViewportOffer: true, signedLiveTraversal: true))
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(
            try wire(includeViewport: true, policy: "completed-v2"), scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true))
        let invalid = try wire(includeViewport: true, tags: ["off-window": tag])
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(invalid, scanHeader: DiscoverHomeScan.start, acceptsViewportOffer: true, signedLiveTraversal: true))
    }

    func testColdOptOutViewportReceiptRequiresSameOwnerAndConfirmedDerivedScope() {
        let requested = DiscoverScope(ownerID: "fixture-a", personalization: nil)
        let optedOut = DiscoverScope(ownerID: "fixture-a", personalization: false)
        let otherOwner = DiscoverScope(ownerID: "fixture-b", personalization: false)
        let preferenceChanged = DiscoverScope(ownerID: "fixture-a", personalization: true, topics: ["science"])
        let guest = DiscoverScope(ownerID: nil, personalization: nil)
        XCTAssertEqual(requested.viewportReceiptScope(current: optedOut,
            serverPersonalizationDisabled: true, isInitialCohort: true), optedOut)
        XCTAssertNil(requested.viewportReceiptScope(current: optedOut,
            serverPersonalizationDisabled: false, isInitialCohort: true))
        XCTAssertNil(requested.viewportReceiptScope(current: optedOut,
            serverPersonalizationDisabled: true, isInitialCohort: false))
        XCTAssertNil(requested.viewportReceiptScope(current: otherOwner,
            serverPersonalizationDisabled: true, isInitialCohort: true))
        XCTAssertNil(requested.viewportReceiptScope(current: preferenceChanged,
            serverPersonalizationDisabled: true, isInitialCohort: true))
        XCTAssertNil(guest.viewportReceiptScope(current: guest,
            serverPersonalizationDisabled: false, isInitialCohort: true))
        XCTAssertEqual(optedOut.viewportReceiptScope(current: optedOut,
            serverPersonalizationDisabled: true, isInitialCohort: false), optedOut)
    }

    func testOnlyVisibleTagsFromSameAccountAndFilterEnterAcknowledgement() throws {
        let a = DiscoverScope(ownerID: "synthetic-a", personalization: true, topics: ["ai"])
        let b = DiscoverScope(ownerID: "synthetic-b", personalization: true, topics: ["ai"])
        let different = DiscoverScope(ownerID: "synthetic-a", personalization: true, topics: ["science"])
        let tag = String(repeating: "c", count: 32)
        let presented = DiscoverTrialPull(scope: a, ticket: "fixture-receipt", visibleTags: [tag])
        XCTAssertEqual(try presented.header(for: a), "fixture-receipt:" + tag)
        XCTAssertThrowsError(try presented.header(for: b))
        XCTAssertThrowsError(try presented.header(for: different))
        XCTAssertThrowsError(try DiscoverTrialPull(scope: a, ticket: nil, visibleTags: [tag]).header(for: a))
        XCTAssertThrowsError(try DiscoverTrialPull(scope: a, ticket: "fixture-receipt", visibleTags: [tag, tag]).header(for: a))
        XCTAssertEqual(try DiscoverTrialPull(scope: a, ticket: "fixture-receipt", visibleTags: []).header(for: a), "fixture-receipt:")
    }
}

import Foundation
import Testing
@testable import ReaderPodCore

private let restoredSubscription = FeedSubscriptionDTO(
    id: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01", feedURL: "https://example.org/feed",
    title: "Feed", status: .active
)

@Test func accountFeedRecoveryIsAnAuthenticatedUncachedGET() async throws {
    let transport = ReplicaTransport([(200, """
        {"subscriptions":[{"id":"aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaa01",
        "feed_url":"https://example.org/feed","title":"Feed","status":"active","last_error_code":null}]}
        """)])
    let client = try ReplicaFixture().client(transport)
    let pinned = try await client.authorizedSnapshot()
    let rows = try await pinned.listFeedSubscriptions()
    #expect(rows == [restoredSubscription])
    let requests = await transport.requests()
    #expect(requests.count == 1)
    let request = try #require(requests.first)
    #expect(request.url?.absoluteString == "https://unit.invalid/v1/feeds/subscriptions")
    #expect(request.httpMethod == "GET")
    #expect(request.httpBody == nil)
    #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
    #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    let authenticated = request.value(forHTTPHeaderField: "Authorization") != nil
    #expect(authenticated)
}

@Test func restoredFollowReceiptIsAtomicAndNeverCreatesANewSubscription() throws {
    let row = restoredSubscription
    var journal = FeedSyncJournal()
    #expect(throws: LibrarySyncError.staleCommit) {
        try journal.restore(["a": row, "b": row])
    }
    #expect(journal == FeedSyncJournal())
    try journal.restore(["a": row])
    let persisted = try JSONDecoder().decode(FeedSyncJournal.self, from: JSONEncoder().encode(journal))
    #expect(persisted.next(active: ["a"]) == nil)
    #expect(persisted.next(active: []) == .unfollow(localID: "a", receiptID: row.id))
    #expect(throws: LibrarySyncError.staleCommit) { try journal.restore(["other": row]) }
    #expect(journal == persisted)
}

private struct FeedRedirectFixture: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(URL(string: "https://unit.invalid/v1/feeds/subscriptions/other"))
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: request.httpMethod == "DELETE" ? 204 : 200,
            httpVersion: nil, headerFields: nil
        ))
        return (Data(#"{"subscriptions":[]}"#.utf8), response)
    }
}

@Test func wrongURLCannotRestoreOrAcknowledgeAnUnfollow() async throws {
    let base = try #require(URL(string: "https://unit.invalid/v1"))
    let client = ReaderPodAPIClient(
        baseURL: base, tokenProvider: StaticAuthTokenProvider(token: "fixture"),
        transport: FeedRedirectFixture()
    )
    await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) {
        _ = try await client.listFeedSubscriptions()
    }
    await #expect(throws: ReaderPodAPIError.invalidHTTPResponse) {
        try await client.unsubscribeFeed(subscriptionID: restoredSubscription.id)
    }
}

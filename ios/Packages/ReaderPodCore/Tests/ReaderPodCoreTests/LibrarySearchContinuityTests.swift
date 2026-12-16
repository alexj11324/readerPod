import Foundation
import Testing
@testable import ReaderPodCore

private let sampleSearchToken = "YXJ0aWNsZToxMg:1Fo2o3:case-_Sensitive"
private let sampleSearchQuery = "Cafe\u{301} + 清泉小径"

private func searchPayload(
    start: Int = 0, total: Int = 57, count: Int? = nil, next: String? = sampleSearchToken,
    version: String? = "v1", includeNext: Bool = true, state: String = "queue"
) throws -> String {
    let rows = (start..<(start + (count ?? min(50, total - start)))).map { index -> [String: Any] in
        let suffix = String(format: "%012d", index)
        return [
            "hit_type": "note", "library_item_id": "aaaaaaaa-aaaa-4aaa-8aaa-\(suffix)",
            "article_id": "bbbbbbbb-bbbb-4bbb-8bbb-\(suffix)", "locator_id": "B\(index)",
            "title": "Café \(index)", "authors": ["Writer"], "state": state,
            "score": Double(total - index), "snippet": "… Straße am 清泉小径, voilà."
        ]
    }
    var payload: [String: Any] = ["query": sampleSearchQuery, "total": total, "hits": rows]
    if let version { payload["search_continuity"] = version }
    if includeNext { payload["next_page_token"] = next.map { $0 as Any } ?? NSNull() }
    return String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
}

@Test func searchContinuityExactlyConsumesFiftyThenSevenWithoutReconstructingOffset() async throws {
    let f = ReplicaFixture(), epoch = UUID()
    let transport = ReplicaTransport([
        (200, try searchPayload()), (200, try searchPayload(start: 50, next: nil))
    ])
    let api = try f.client(transport)
    let first = try await api.searchLibraryWindow(query: " "+sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch)
    let cursor = try #require(first.next)
    #expect(first.page.hits.count == 50)
    let second = try await api.searchLibraryWindow(query: sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch, after: cursor)
    #expect(second.page.hits.count == 7 && second.next == nil)
    let all = first.page.hits + second.page.hits
    #expect(all.compactMap(\.locator_id) == (0..<57).map { "B\($0)" })
    #expect(all.allSatisfy { $0.snippet.contains("清泉小径") })
    let requests = await transport.requests()
    #expect(requests.count == 2)
    for (index, request) in requests.enumerated() {
        let url = try #require(request.url)
        #expect(request.httpMethod == "POST" && url.path == "/v1/search")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(url.query == nil && url.fragment == nil)
        let data = try #require(request.httpBody)
        let values = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(values["offset"] == nil && values["limit"] as? Int == 50)
        #expect(values["state"] as? String == "queue" && values["scope"] as? String == "all")
        #expect(values["continuity"] as? String == "v1")
        #expect((values["q"] as? String)?.utf8.elementsEqual(sampleSearchQuery.utf8) == true)
        #expect(values["page_token"] as? String == (index == 0 ? nil : sampleSearchToken))
        #expect(values.count == (index == 0 ? 5 : 6))
    }
}

@Test func searchContinuityRejectsChangedOwnerEpochScopeSpellingAndQueryBeforeHTTP() async throws {
    let f = ReplicaFixture(), epoch = UUID()
    let transport = ReplicaTransport([(200, try searchPayload())])
    let api = try f.client(transport)
    let first = try await api.searchLibraryWindow(query: sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch)
    let cursor = try #require(first.next)
    let variants: [(String, LibraryState?, String, UUID)] = [
        (sampleSearchQuery, .queue, "another-owner", epoch), (sampleSearchQuery, .queue, f.owner, UUID()),
        (sampleSearchQuery, nil, f.owner, epoch), (sampleSearchQuery, .archive, f.owner, epoch),
        (sampleSearchQuery.precomposedStringWithCanonicalMapping, .queue, f.owner, epoch),
        ("different", .queue, f.owner, epoch)
    ]
    for (query, state, owner, session) in variants {
        await #expect(throws: LibrarySyncError.invalidPage) {
            try await api.searchLibraryWindow(query: query, state: state, owner: owner, epoch: session, after: cursor)
        }
    }
    #expect(await transport.requests().count == 1)
}

@Test func privateSearchRejectsOldAndUnsupportedEndpointsWithoutQueryStringOrDowngrade() async throws {
    let f = ReplicaFixture(), epoch = UUID()
    let old = try searchPayload(version: nil, includeNext: false)
    let transport = ReplicaTransport([
        (404, "{}"), (405, "{}"), (503, "{}"), (200, old), (200, try searchPayload()),
        (200, try searchPayload(start: 50, version: nil, includeNext: false))
    ])
    let api = try f.client(transport)
    for _ in 0..<4 {
        await #expect(throws: (any Error).self) {
            try await api.searchLibraryWindow(query: sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch)
        }
    }
    let typed = try await api.searchLibraryWindow(query: sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch)
    let cursor = try #require(typed.next)
    await #expect(throws: (any Error).self) {
        try await api.searchLibraryWindow(query: sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch, after: cursor)
    }
    let requests = await transport.requests()
    #expect(requests.count == 6)
    #expect(requests.allSatisfy { $0.httpMethod == "POST" && $0.url?.query == nil && $0.url?.path == "/v1/search" })
}

@Test func searchContinuityRejectsMalformedCountersCyclesAndMissingFinalProof() async throws {
    let f = ReplicaFixture(), epoch = UUID()
    let malformed = try [
        searchPayload(total: 1, next: nil, includeNext: false),
        searchPayload(total: 1, next: nil, version: nil),
        searchPayload(count: 49), searchPayload(version: "v2"), searchPayload(next: nil),
        searchPayload(next: ""), searchPayload(next: "not a token"), searchPayload(next: "é"),
        searchPayload(next: String(repeating: "x", count: 257)), searchPayload(total: 0),
        searchPayload(total: 1, next: nil, state: "archive")
    ]
    for row in malformed {
        let api = try f.client(ReplicaTransport([(200, row)]))
        await #expect(throws: (any Error).self) {
            try await api.searchLibraryWindow(query: sampleSearchQuery, state: .queue, owner: f.owner, epoch: epoch)
        }
    }
    let transport = ReplicaTransport([
        (200, try searchPayload(total: 103)), (200, try searchPayload(start: 50, total: 103)),
        (200, try searchPayload(start: 50, total: 104, next: "newtoken"))
    ])
    let api = try f.client(transport)
    let first = try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch)
    let cursor = try #require(first.next)
    for _ in 0..<2 {
        await #expect(throws: LibrarySyncError.invalidPage) {
            try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch, after: cursor)
        }
    }
}

@Test func searchContinuityOnlyExactProjectedConflictCanRequestRestart() async throws {
    let f = ReplicaFixture(), epoch = UUID()
    let rewind = #"{"detail":"refresh_library_search"}"#
    let unknown = #"{"detail":"other"}"#
    let transport = ReplicaTransport([
        (409, rewind), (200, try searchPayload()), (409, unknown), (503, rewind), (409, rewind),
        (200, try searchPayload(total: 0, next: nil))
    ])
    let api = try f.client(transport)
    await #expect(throws: ReaderPodAPIError.unexpectedStatusCode(statusCode: 409, body: rewind)) {
        try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch)
    }
    let first = try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch)
    let next = try #require(first.next)
    for (code, body) in [(409, unknown), (503, rewind)] {
        await #expect(throws: ReaderPodAPIError.unexpectedStatusCode(statusCode: code, body: body)) {
            try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch, after: next)
        }
    }
    await #expect(throws: LibrarySearchChanged.self) {
        try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch, after: next)
    }
    #expect(await transport.requests().count == 5)
    let updated = try await api.searchLibraryWindow(query: sampleSearchQuery, state: nil, owner: f.owner, epoch: epoch)
    #expect(updated.page.hits.isEmpty && updated.next == nil)
    let restart = try #require(await transport.requests().last)
    #expect(restart.url?.query == nil && restart.httpMethod == "POST")
    let data = try #require(restart.httpBody)
    let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(body["page_token"] == nil && body["offset"] == nil)
    #expect(body["continuity"] as? String == "v1")
    #expect((body["q"] as? String)?.utf8.elementsEqual(sampleSearchQuery.utf8) == true)
}

#if DEBUG
import Foundation
import ReaderPodCore
import XCTest
@testable import ReaderPod

final class DiscoverExposureLifecycleTests: XCTestCase {
    @MainActor
    private final class NextResponse {
        var value: DiscoverResult<LiveDiscoverFeedResponse>
        init(_ feed: LiveDiscoverFeedResponse) { value = .loaded(feed, lifetime: 0) }
    }

    @MainActor
    func testStaleCallbacksAreIgnoredAcrossOwnerAndGenerationEvenForSameVisibleID() async throws {
        let database = try ReaderPodDatabase.inMemory()
        let store = ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true,
            spotlightAccountIDProvider: { nil }
        )
        let tag = String(repeating: "a", count: 32)
        let card = LiveDiscoverCard(
            catalogItemID: "card-a", articleID: "work-a", canonicalURL: "https://qa.invalid/work-a",
            title: "Synthetic ReaderPod card", summary: "", authors: [], sourceName: "QA", sourceDomain: "qa.invalid",
            topics: ["ai"], contentKind: "article", audioEnclosureURL: nil
        )
        let feed = LiveDiscoverFeedResponse(
            sections: [LiveDiscoverSection(sectionKey: "for_you", title: "For You", cards: [card])]
        )
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(feed))
        var dict = try XCTUnwrap(raw as? [String: Any])
        dict["home_scan"] = ["state": "end", "next_cursor": NSNull()]
        dict["home_read_policy"] = "completed-v3"
        dict["home_history_policy"] = "meaningful-v1"
        dict["home_viewport"] = ["ticket": "test-only", "tags": ["card-a": tag]]
        let bytes = try JSONSerialization.data(withJSONObject: dict)
        var accepted = try LiveDiscoverService.decodeFeed(bytes, scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true)
        accepted.isPrivateLivePresentation = true
        let response = accepted
        var receipts: [String?] = []
        store.isAuthenticated = true
        store.discoverWireProbe = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            receipts.append(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"))
            return .loaded(response, lifetime: 300)
        }
        store.discoverWireSubject = "synthetic-a"
        await store.fetchDiscoverFromCloud()
        let a = try XCTUnwrap(store.discoverTrialViewport)
        a.record("not-issued", a.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
        a.record("card-a", a.generation)
        a.record("card-a", a.generation)
        XCTAssertEqual(store.syntheticViewportCount, 1)
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        let nextA = try XCTUnwrap(store.discoverTrialViewport)
        XCTAssertNotEqual(nextA.generation, a.generation)
        a.record("card-a", a.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
        store.discoverWireSubject = "synthetic-b"
        XCTAssertNil(store.discoverTrialViewport)
        nextA.record("card-a", nextA.generation)
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        let b = try XCTUnwrap(store.discoverTrialViewport)
        XCTAssertNotEqual(nextA.generation, b.generation)
        nextA.record("card-a", nextA.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
        b.record("card-a", b.generation)
        XCTAssertEqual(store.syntheticViewportCount, 1)
        store.resetDiscoverSession()
        XCTAssertNil(store.discoverTrialViewport)
        store.discoverWireSubject = "synthetic-a"
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        a.record("card-a", a.generation)
        nextA.record("card-a", nextA.generation)
        b.record("card-a", b.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
        XCTAssertEqual(receipts, [nil, "test-only:" + tag, nil, nil])
    }

    func testOnlyTheStrictPrivateProductSignInEnvelopeFencesAnExistingSession() throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/v1/discover/feed"))
        let headers = ["Cache-Control": "private, no-store", "Vary": "Authorization",
                       "WWW-Authenticate": "Bearer", "Content-Type": "application/json"]
        let recognized = #"{"code":"sign_in_required"}"#
        func known(_ status: Int, _ body: String, changed: [String: String] = [:]) throws -> Bool {
            let resp = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                headerFields: headers.merging(changed) { _, new in new }))
            return LiveServicesManager.isAuthoritativeProductRejection(Data(body.utf8), response: resp)
        }
        XCTAssertTrue(try known(401, recognized))
        XCTAssertFalse(try known(401, #"{"code":"discover_access_denied"}"#))
        XCTAssertFalse(try known(401, #"{"code":"access_denied","code":"sign_in_required"}"#))
        XCTAssertFalse(try known(401, recognized, changed: ["Vary":"Accept-Language"]))
        XCTAssertFalse(try known(401, recognized, changed: ["WWW-Authenticate":"Basic"]))
        XCTAssertFalse(try known(401, recognized, changed: ["Age":"50"]))
        XCTAssertFalse(try known(401, recognized, changed: ["Cache-Control":"public, max-age=120"]))
        XCTAssertFalse(try known(403, recognized))
        XCTAssertFalse(try known(503, recognized))
    }

    func testOnlyExplicitPreProjectionGatewayFailureAllowsPrivateHomeToRemain() throws {
        let base = try XCTUnwrap(URL(string: "https://fixture.invalid/v1/discover/feed"))
        let code = #"{"code":"service_unavailable"}"#
        let headers = ["Content-Type": "application/json", "Cache-Control": "private, no-store"]
        func result(_ status: Int, _ json: String, home: Bool = true,
                    extra: [String: String] = [:]) throws -> DiscoverResult<Int> {
            let response = try XCTUnwrap(HTTPURLResponse(
                url: base, statusCode: status, httpVersion: nil,
                headerFields: headers.merging(extra) { _, current in current }
            ))
            return LiveDiscoverService.interpret(Data(json.utf8), response: response, isHome: home) { data in
                XCTAssertEqual(status, 200)
                return try JSONDecoder().decode(Int.self, from: data)
            }
        }
        let cursor = #"{"code":"invalid_cursor","message":"This selection has changed or the cursor is invalid. Refresh to start again."}"#
        let changed = try XCTUnwrap(try result(400, cursor).reloadIssue)
        XCTAssertEqual(changed, .changed)
        XCTAssertEqual(changed.symbol, "arrow.clockwise")
        XCTAssertEqual(changed.message(showingLast: false), "This selection has changed. Refresh to start again.")
        XCTAssertNil(try result(200, "0").reloadIssue)
        let unavailable = try XCTUnwrap(try result(503, code).reloadIssue)
        XCTAssertEqual(unavailable, .service)
        XCTAssertFalse(unavailable.symbol.contains("wifi"))
        guard case .selectionChanged = try result(400, cursor),
              case .invalidResponse = try result(400, cursor, home: false),
              case .invalidResponse = try result(400, cursor, extra: ["Age":"300"]),
              case .invalidResponse = try result(400, cursor, extra: ["WWW-Authenticate":"Bearer"]),
              case .invalidResponse = try result(400, #"{"code":"invalid_cursor","code":"access_denied"}"#),
              case .accessDenied = try result(403, cursor),
              case .serviceUnavailable = try result(503, code),
              case .invalidResponse = try result(503, code, home: false),
              case .invalidResponse = try result(503, code, extra: ["Content-Type": "text/html"]),
              case .invalidResponse = try result(503, code, extra: ["Vary": "Authorization"]),
              case .invalidResponse = try result(503, code, extra: ["WWW-Authenticate": "Bearer"]),
              case .invalidResponse = try result(503, code, extra: ["Cache-Control": "private, max-age=120"]),
              case .invalidResponse = try result(502, code),
              case .signInRequired = try result(401, code),
              case .accessDenied = try result(401, code, home: false),
              case .accessDenied = try result(403, code),
              case .invalidResponse = try result(200, code),
              case .loaded(0, lifetime: 0) = try result(200, "0")
        else { return XCTFail("Unknown status, payload or audience must not retain a signed list") }
        for body in ["", "{}", #"{"code":"discover_selection_unavailable"}"#,
                     #"{"code":"discover_viewport_unavailable"}"#,
                     #"{"code":"service_unavailable","detail":"source_withdrawn"}"#,
                     #"{"code":"service_unavailable","code":"discover_selection_unavailable"}"#] {
            guard case .invalidResponse = try result(503, body) else { return XCTFail(body) }
        }
    }

    func testSignedNoncacheableHomeNeedsPositiveResponseAndCurrentWindowNotTTLZero() throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/v1/discover/feed"))
        func live(_ cc: String, _ vary: String?, _ age: String? = nil) throws -> Bool {
            var headers = ["Cache-Control": cc]
            headers["Vary"] = vary
            headers["Age"] = age
            let response = try XCTUnwrap(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: headers
            ))
            return DiscoverPresentation.isLiveHome(response)
        }
        XCTAssertTrue(try live("private, no-store", "Accept-Encoding, Authorization"))
        XCTAssertFalse(try live("private, no-store", nil))
        XCTAssertFalse(try live("private, no-store", "Authorization", "5"))
        XCTAssertFalse(try live("private, max-age=1", "Authorization", "2"))
        XCTAssertFalse(try live("private, max-age=30, no-store", "Authorization"))
        let owner = DiscoverScope(ownerID: "user-a", personalization: true, topics: ["tech"])
        let witness = DiscoverPresentation.Window(epoch: UUID(), generation: UUID())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let screen = DiscoverPresentation(scope: owner, received: now, lifetime: 0, window: witness)
        XCTAssertFalse(screen.mayRetain(for: owner, at: now), "The HTTP response must never be reusable")
        XCTAssertTrue(screen.mayKeepOnScreen(for: owner, echoing: witness, at: now))
        XCTAssertFalse(screen.mayKeepOnScreen(for: owner, echoing: nil, at: now))
        XCTAssertFalse(screen.mayKeepOnScreen(for: owner, echoing: witness, at: now.addingTimeInterval(-1)))
        XCTAssertFalse(screen.mayKeepOnScreen(for: owner, echoing: .init(
            epoch: witness.epoch, generation: UUID()), at: now))
        XCTAssertFalse(screen.mayKeepOnScreen(for: owner, echoing: .init(
            epoch: UUID(), generation: witness.generation), at: now))
        for scope in [DiscoverScope(ownerID: nil, personalization: nil),
                      DiscoverScope(ownerID: "user-b", personalization: true, topics: ["tech"]),
                      DiscoverScope(ownerID: "user-a", personalization: true, topics: ["music"]),
                      DiscoverScope(ownerID: "user-a", personalization: false, topics: ["tech"])] {
            XCTAssertFalse(screen.mayKeepOnScreen(for: scope, echoing: witness, at: now))
        }
        let expired = DiscoverPresentation(scope: owner, received: now, lifetime: 10, window: witness)
        XCTAssertFalse(expired.mayKeepOnScreen(for: owner, echoing: witness, at: now.addingTimeInterval(11)))
    }

    private func signedFeed(_ receipt: String, _ ids: [String]) throws -> LiveDiscoverFeedResponse {
        let cards = ids.map { id in
            LiveDiscoverCard(
                catalogItemID: id, articleID: "work-" + id,
                canonicalURL: "https://" + id + ".invalid/work", title: "Story " + id,
                summary: "", sourceName: id, sourceDomain: id + ".invalid"
            )
        }
        let payload = LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "top_picks", title: "Top Picks", cards: cards)
        ])
        let raw = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload))
        var dict = try XCTUnwrap(raw as? [String: Any])
        dict["home_scan"] = ["state": "end", "next_cursor": NSNull()]
        dict["home_read_policy"] = "completed-v3"
        dict["home_history_policy"] = "meaningful-v1"
        let tags = Dictionary(uniqueKeysWithValues: ids.map { ($0, String(repeating: $0, count: 32)) })
        dict["home_viewport"] = ["ticket": receipt, "tags": tags] as [String: Any]
        var feed = try LiveDiscoverService.decodeFeed(
            JSONSerialization.data(withJSONObject: dict), scanHeader: DiscoverHomeScan.start, expectsViewport: true, signedLiveTraversal: true
        )
        feed.isPrivateLivePresentation = true
        return feed
    }

    @MainActor
    func testTransportFailureKeepsOnlyVisibleSignedSelectionAndRetriesWithoutRestamping() async throws {
        let db = try ReaderPodDatabase.inMemory()
        try db.upsert(LocalLibraryRecord(
            id: "known", articleID: "document", canonicalURL: "https://b.invalid/work",
            sourceDomain: "b.invalid", title: "Prior read", state: "queue", accessState: "public_full",
            readCompleted: true
        ))
        let store = ReaderPodAppStore(database: db, apiBaseURL: nil, overrideOnboardingCompleted: true,
                                      spotlightAccountIDProvider: { nil })
        let read = try XCTUnwrap(store.items.first)
        XCTAssertTrue(read.isCompleted)
        store.items = []
        store.isAuthenticated = true
        store.discoverWireSubject = "synthetic-a"
        let first = try signedFeed("first", ["a", "b"])
        let second = try signedFeed("second", ["c", "d"])
        var requests: [String?] = []
        let response = NextResponse(first)
        store.discoverWireProbe = { request in
            requests.append(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            return response.value
        }
        await store.fetchDiscoverFromCloud()
        let observed = try XCTUnwrap(store.discoverTrialViewport)
        observed.record("a", observed.generation)
        XCTAssertEqual(store.syntheticViewportCount, 1)
        store.items = [read] // A fresher completion projection arrived while the old screen is visible.
        for failure: DiscoverResult<LiveDiscoverFeedResponse> in [.transportUnavailable, .offline, .timedOut, .serviceUnavailable] {
            response.value = failure
            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["a"])
            XCTAssertEqual(store.discoverTrialViewport?.generation, observed.generation)
            XCTAssertEqual(store.syntheticViewportCount, 1)
            XCTAssertTrue(store.discoverErrorMessage?.contains("last selection") == true)
            XCTAssertEqual(store.discoverReloadIssue, failure.reloadIssue)
            XCTAssertEqual(store.discoverErrorMessage?.contains("Offline"), failure.reloadIssue == .offline)
        }
        response.value = .loaded(second, lifetime: 0)
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["c", "d"])
        XCTAssertNil(store.discoverErrorMessage)
        XCTAssertNotEqual(store.discoverTrialViewport?.generation, observed.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
        let receipt = "first:" + String(repeating: "a", count: 32)
        XCTAssertEqual(requests, [nil, receipt, receipt, receipt, receipt, receipt])
        observed.record("b", observed.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
        response.value = .transportUnavailable
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty, "Unseen prefetched response is not a screen")
        XCTAssertNil(store.discoverTrialViewport)
    }

    func testOnlyExplicitDisconnectedTransportGetsAnOfflineExplanation() {
        for (code, expected) in [(URLError.Code.notConnectedToInternet, DiscoverReloadIssue.offline),
                                  (.cannotConnectToHost, .unreachable), (.networkConnectionLost, .unreachable),
                                  (.dnsLookupFailed, .unreachable), (.cannotFindHost, .unreachable),
                                  (.timedOut, .timeout), (.dataNotAllowed, .invalid)] {
            let outcome = DiscoverResult<Int>.failedTransport(URLError(code))
            XCTAssertEqual(outcome.reloadIssue, expected)
            XCTAssertEqual(expected.symbol == "wifi.slash", expected == .offline)
            XCTAssertEqual(expected.message(showingLast: true).contains("Offline"), expected == .offline)
        }
        XCTAssertNil(DiscoverResult<Int>.failedTransport(URLError(.cancelled)).reloadIssue)
    }

    @MainActor
    func testStaleOrDeniedRefreshCannotSalvageOldCardsAcrossGrantOrOwnerBoundary() async throws {
        let feed = try signedFeed("known", ["a"])
        for rejection: DiscoverResult<LiveDiscoverFeedResponse> in [.invalidResponse, .accessDenied, .timedOut] {
            let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
                                          overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
            store.isAuthenticated = true
            store.discoverWireSubject = "synthetic-a"
            let response = NextResponse(feed)
            store.discoverWireProbe = { _ in response.value }
            await store.fetchDiscoverFromCloud()
            let snapshot = try XCTUnwrap(store.discoverTrialViewport)
            snapshot.record("a", snapshot.generation)
            XCTAssertEqual(store.syntheticViewportCount, 1)
            if case .timedOut = rejection {
                store.discoverWireSubject = "synthetic-b"
                XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
                XCTAssertNil(store.discoverTrialViewport)
            }
            response.value = rejection
            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
            XCTAssertNil(store.discoverTrialViewport)
            snapshot.record("a", snapshot.generation)
            XCTAssertNil(store.syntheticViewportCount)
        }
    }

    @MainActor
    func testFirstForcedSelectionAndExplicitRetryContinueInNegotiatedScope() async throws {
        let token = opaqueCursor(1)
        for (force, retry) in [(true, false), (true, true), (false, false)] {
            let store = ReaderPodAppStore(
                database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
                overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil }
            )
            store.isAuthenticated = true
            store.discoverWireSubject = "synthetic-a"
            var prepared = try signedFeed("offered", ["a", "b"])
            prepared.homeScan = .more(token)
            let first = prepared
            let second = try signedFeed("next", ["c", "d"])
            var seen: [URLRequest] = []
            store.discoverWireProbe = { planned in
                seen.append(planned)
                if retry && seen.count == 1 { return .transportUnavailable }
                return .loaded(planned.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan") == DiscoverHomeScan.start
                    ? first : second, lifetime: 0)
            }
            if retry {
                await store.fetchDiscoverFromCloud()
                XCTAssertFalse(store.canAdvanceDiscover)
                XCTAssertNotNil(store.discoverErrorMessage)
            }
            await store.fetchDiscoverFromCloud(forceRefresh: force)
            let start = try XCTUnwrap(seen.last)
            XCTAssertEqual(start.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport-Accepts"), "imp5")
            XCTAssertNil(start.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"))
            XCTAssertEqual(start.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan"), DiscoverHomeScan.start)
            XCTAssertEqual(start.url?.query?.contains("refresh=1") == true, force)
            XCTAssertTrue(store.canAdvanceDiscover)
            let viewport = try XCTUnwrap(store.discoverTrialViewport)
            viewport.record("a", viewport.generation)
            await store.advanceDiscoverSelection()
            let following = try XCTUnwrap(seen.last)
            XCTAssertEqual(seen.count, retry ? 3 : 2)
            XCTAssertEqual(following.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan"), token)
            XCTAssertNil(following.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport-Accepts"))
            XCTAssertEqual(following.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"),
                           "offered:" + String(repeating: "a", count: 32))
            XCTAssertFalse(following.url?.query?.contains("refresh") == true)
            XCTAssertFalse(following.url?.query?.contains("top_reserve") == true)
            XCTAssertFalse(store.canAdvanceDiscover)
            XCTAssertNil(store.discoverErrorMessage)
            XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["c", "d"])
            viewport.record("b", viewport.generation)
            XCTAssertEqual(store.syntheticViewportCount, 0)
        }
    }

    @MainActor
    func testExpiredSessionAndRevokedRightsForgetRenderedDataAndPreviousTickets() async throws {
        let feed = try signedFeed("previous", ["a"])
        for failure: DiscoverResult<LiveDiscoverFeedResponse> in [.signInRequired, .accessDenied] {
            let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
                                          overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
            store.items = []
            store.isAuthenticated = true
            store.discoverWireSubject = "synthetic-a"
            let response = NextResponse(feed)
            var evidence: [String?] = []
            store.discoverWireProbe = { request in
                evidence.append(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"))
                return response.value
            }
            await store.fetchDiscoverFromCloud()
            let first = try XCTUnwrap(store.discoverTrialViewport)
            first.record("a", first.generation)
            XCTAssertFalse(store.liveDiscoverSections.isEmpty)
            response.value = failure
            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertTrue(store.liveDiscoverSections.isEmpty)
            XCTAssertNil(store.discoverTrialViewport)
            XCTAssertFalse(store.canAdvanceDiscover)
            XCTAssertFalse(store.needsFirstDiscoverLoad)
            if case .signInRequired = failure {
                XCTAssertEqual(store.discoverAvailability, .signInRequired)
            } else {
                XCTAssertEqual(store.discoverAvailability, .accessRestricted)
            }
            store.discoverWireSubject = "synthetic-b"
            first.record("a", first.generation)
            response.value = .loaded(feed, lifetime: 0)
            await store.fetchDiscoverFromCloud()
            XCTAssertEqual(store.discoverAvailability, .selectionEnded)
            XCTAssertNil(store.discoverErrorMessage)
            XCTAssertEqual(evidence, [nil, "previous:" + String(repeating: "a", count: 32), nil])
        }
    }

    @MainActor
    func testEmptyAuthenticatedEndIsNotAnErrorAndDoesNotReissueOnReappearance() async throws {
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
                                      overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
        store.items = []
        store.isAuthenticated = true
        store.discoverWireSubject = "synthetic-a"
        let end = try signedFeed("end", [])
        let published = try signedFeed("new", ["a"])
        var count = 0
        store.discoverWireProbe = { request in
            count += 1
            if count == 1 { return .loaded(end, lifetime: 0) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"), "end:")
            return .loaded(published, lifetime: 0)
        }
        await store.fetchDiscoverFromCloud()
        XCTAssertEqual(store.discoverAvailability, .selectionEnded)
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        XCTAssertNil(store.discoverErrorMessage)
        XCTAssertFalse(store.canAdvanceDiscover)
        XCTAssertFalse(store.needsFirstDiscoverLoad)
        await store.advanceDiscoverSelection()
        XCTAssertEqual(count, 1)
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        XCTAssertEqual(count, 2)
        XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["a"])
    }

    @MainActor
    func testMeaningfulHomeRequiresMatchingReceiptNotPercentAndUnreadCanSupersedeIt() throws {
        let item = UUID().uuidString.lowercased(), article = UUID().uuidString.lowercased()
        let owner = "synthetic-owner", epoch = UUID()
        let story = "https://qa.invalid/story"
        let record = LocalLibraryRecord(
            id: item, articleID: article, canonicalURL: story,
            title: "Night sky", progressRatio: 0.8,
            readCompleted: false, readRevision: 0, readOwnerKey: owner
        )
        var row = LibraryItemViewModel(from: record, blocks: [], transcriptSegments: [])
        var window = DiscoverReadWindow()
        let key = try XCTUnwrap(DiscoverProjection.storyKey(story))
        let issued = window.snapshot
        XCTAssertTrue(window.exclusions(for: owner, epoch: epoch, items: [row]).isEmpty)
        let visit = try XCTUnwrap(ReadingIntent(
            ownerKey: owner, itemID: item, articleID: article, contentVersion: row.contentVersion,
            observedRevision: 0, duration: 20
        ))
        window.accept(visit, owner: owner, epoch: epoch, items: [row])
        XCTAssertFalse(row.isCompleted)
        XCTAssertEqual(window.exclusions(for: owner, epoch: epoch, items: [row]), [key])
        XCTAssertTrue(window.exclusions(for: owner, epoch: UUID(), items: [row]).isEmpty)
        XCTAssertTrue(window.exclusions(for: "other", epoch: epoch, items: [row]).isEmpty)
        window.install(first: true, verified: true, observed: issued)
        XCTAssertEqual(window.exclusions(for: owner, epoch: epoch, items: [row]), [key])
        window.install(first: true, verified: false, observed: window.snapshot)
        XCTAssertEqual(window.exclusions(for: owner, epoch: epoch, items: [row]), [key])
        window.install(first: false, verified: false, observed: window.snapshot)
        XCTAssertTrue(window.exclusions(for: owner, epoch: epoch, items: [row]).isEmpty)
        window.install(first: true, verified: false, observed: window.snapshot)
        row.readRevision = 1
        XCTAssertTrue(window.exclusions(for: owner, epoch: epoch, items: [row]).isEmpty)
        window.accept(visit, owner: owner, epoch: epoch, items: [row])
        XCTAssertTrue(window.exclusions(for: owner, epoch: epoch, items: [row]).isEmpty)
        let unread = try XCTUnwrap(ReadingIntent(
            ownerKey: owner, itemID: item, articleID: article, contentVersion: row.contentVersion,
            observedRevision: 0, desiredCompletion: false
        ))
        window.accept(unread, owner: owner, epoch: epoch, items: [row])
        XCTAssertTrue(window.snapshot.isEmpty)
        let preview = try XCTUnwrap(ReadingIntent(ownerKey: owner, canonicalURL: story, duration: 30))
        window.accept(preview, owner: owner, epoch: epoch, items: [])
        XCTAssertEqual(window.exclusions(for: owner, epoch: epoch, items: []), [key])
        XCTAssertTrue(window.exclusions(for: owner, epoch: epoch, items: [row]).isEmpty)
        window.install(first: true, verified: true, observed: window.snapshot)
        XCTAssertTrue(window.snapshot.isEmpty)
    }

    func testOnlyAcceptedViewportNormalizesRefreshWhileUnnegotiatedV2RetainsItsQuery() throws {
        let token = opaqueCursor(1)
        let a = DiscoverScope(ownerID: "actor-a", personalization: nil)
        let b = DiscoverScope(ownerID: "actor-b", personalization: nil)
        let trial = DiscoverTrialPull(scope: a, ticket: "offer", visibleTags: [])
        let noViewport = DiscoverAdvance.continuation(scope: a, requestedRefresh: true,
                                                   token: token, acceptedViewport: false)
        let noViewportRequest = try LiveDiscoverService.feedRequest(
            scope: a, forceRefresh: noViewport.forceRefresh, after: noViewport, trial: nil, offerViewport: false
        )
        XCTAssertEqual(noViewportRequest.url?.query, "refresh=1")
        XCTAssertEqual(noViewportRequest.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan"), token)
        XCTAssertThrowsError(try LiveDiscoverService.feedRequest(
            scope: a, forceRefresh: true, after: noViewport, trial: trial, offerViewport: false
        ))
        let checked = DiscoverAdvance.continuation(scope: a, requestedRefresh: true,
                                                    token: token, acceptedViewport: true)
        XCTAssertFalse(checked.forceRefresh)
        XCTAssertThrowsError(try LiveDiscoverService.feedRequest(
            scope: b, forceRefresh: checked.forceRefresh, after: checked, trial: trial, offerViewport: false
        ))
    }

    private func window(_ ordinal: Int, ids: [String] = [], more: Bool = true) throws -> LiveDiscoverFeedResponse {
        var page = try signedFeed("issued\(ordinal)", ids)
        page.privateHistoryPolicy = "meaningful-v1"
        if more { page.homeScan = .more(opaqueCursor(ordinal)) }
        return page
    }

    @MainActor
    private func signedStore() throws -> ReaderPodAppStore {
        let result = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil,
                                      overrideOnboardingCompleted: true, spotlightAccountIDProvider: { nil })
        result.items = []
        result.isAuthenticated = true
        result.discoverWireSubject = "synthetic-a"
        let fixture = DiscoverRelatedSession(scope: DiscoverScope(ownerID: "synthetic-a", personalization: nil),
                                             epoch: UUID())
        result.discoverProbeLease = { fixture }
        return result
    }

    @MainActor
    func testChangedSelectionHandsOffOnlySubmittedVisibilityToOneFreshStart() async throws {
        enum Case: CaseIterable { case same, rotatedTicket, sameOwnerRelogin, other, neverRendered, malformed, denied }
        for variant in Case.allCases {
            let store = try signedStore()
            let original = try window(1, ids: ["a", "b"])
            let replacement = try window(2, ids: ["b", "c"])
            var requests: [URLRequest] = []
            store.discoverWireProbe = { request in
                requests.append(request)
                switch requests.count {
                case 1: return .loaded(original, lifetime: 0)
                case 2:
                    switch variant {
                    case .malformed: return .invalidResponse
                    case .denied: return .accessDenied
                    default: return .selectionChanged
                    }
                case 3 where variant == .rotatedTicket: return .selectionChanged
                default: return .loaded(replacement, lifetime: 0)
                }
            }
            await store.fetchDiscoverFromCloud()
            let old = try XCTUnwrap(store.discoverTrialViewport)
            if variant != .neverRendered { old.record("a", old.generation) }
            await store.advanceDiscoverSelection()
            XCTAssertFalse(store.canAdvanceDiscover)
            XCTAssertNil(store.discoverTrialViewport)
            XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
            XCTAssertEqual(requests.count, 2)
            // A deferred callback for the offscreen item cannot claim it.
            old.record("b", old.generation)
            if variant == .other { store.discoverWireSubject = "synthetic-b" }
            if variant == .sameOwnerRelogin { store.resetDiscoverSession() }
            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertEqual(requests.count, 3)
            let scan = "X-ReaderPod-Discover-Scan", echo = "X-ReaderPod-Discover-Viewport"
            let carried = "issued1:" + String(repeating: "a", count: 32)
            let originalCursor = try XCTUnwrap(requests[1].value(forHTTPHeaderField: scan))
            XCTAssertTrue(originalCursor.hasPrefix("home.2."))
            XCTAssertEqual(requests[2].value(forHTTPHeaderField: scan), DiscoverHomeScan.start)
            if variant == .same || variant == .rotatedTicket {
                XCTAssertEqual(requests[1].value(forHTTPHeaderField: echo), carried)
                XCTAssertEqual(requests[2].value(forHTTPHeaderField: echo), carried)
                XCTAssertFalse(requests[2].url?.query?.contains("refresh") == true)
            } else {
                XCTAssertNil(requests[2].value(forHTTPHeaderField: echo))
            }
            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertEqual(requests.count, 4)
            XCTAssertNotEqual(requests[3].value(forHTTPHeaderField: echo), carried)
            XCTAssertEqual(store.syntheticViewportCount, 0)
        }
    }

    @MainActor
    func testSignedSparseWindowsStopAtFirstVisibleOrRealEndAndNeverInventExposure() async throws {
        for last in [true, false] {
            let store = try signedStore()
            let windows = [try window(1), try window(2), try window(3, ids: last ? [] : ["c", "d"], more: !last)]
            var requests = [URLRequest]()
            store.discoverWireProbe = { [weak store] request in
                requests.append(request)
                if requests.count > 1 {
                    XCTAssertEqual(store?.findingDiscoverSelection, true)
                    XCTAssertEqual(store?.syntheticViewportCount, 0)
                }
                guard requests.count <= windows.count else {
                    XCTFail("Prefetch crossed a visible page or real end")
                    return .invalidResponse
                }
                return .loaded(windows[requests.count - 1], lifetime: 0)
            }
            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertEqual(requests.count, 3)
            for (i, request) in requests.enumerated() {
                let expected = i == 0 ? DiscoverHomeScan.start : opaqueCursor(i)
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan"), expected)
                if i > 0 {
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"), "issued\(i):")
                    XCTAssertFalse(request.url?.query?.contains("refresh") == true)
                    XCTAssertFalse(request.url?.query?.contains("top_reserve") == true)
                }
            }
            XCTAssertNil(store.discoverErrorMessage)
            XCTAssertEqual(store.discoverAvailability, last ? .selectionEnded : .normal)
            XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), last ? [] : ["c", "d"])
            XCTAssertEqual(store.canAdvanceDiscover, !last)
            XCTAssertFalse(store.requestingDiscover)
            XCTAssertEqual(store.syntheticViewportCount, 0)
        }
    }

    @MainActor
    func testSparseBudgetAllowsExplicitContinuationAndNoAutomaticRetry() async throws {
        let store = try signedStore()
        let windows = try (1...5).map { try window($0, ids: $0 == 5 ? ["c"] : []) }
        var tickets = [String]()
        store.discoverWireProbe = { request in
            tickets.append(request.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport") ?? "first")
            guard tickets.count <= windows.count else { return .invalidResponse }
            return .loaded(windows[tickets.count - 1], lifetime: 0)
        }
        await store.fetchDiscoverFromCloud()
        XCTAssertEqual(tickets, ["first", "issued1:", "issued2:", "issued3:"])
        XCTAssertFalse(store.requestingDiscover)
        XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        XCTAssertTrue(store.canAdvanceDiscover)
        XCTAssertEqual(store.discoverAvailability, .normal)
        await store.advanceDiscoverSelection()
        XCTAssertEqual(tickets, ["first", "issued1:", "issued2:", "issued3:", "issued4:"])
        XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["c"])
        XCTAssertEqual(store.syntheticViewportCount, 0)
    }

    @MainActor
    func testSparseStopOwnerRevocationFailureAndUnnegotiatedResponsesDoNotPublishOrLoop() async throws {
        enum Interruption { case stop, swap, renewed, missingLease, denied, expired, offline, unverified, visible }
        for reason in [Interruption.stop, .swap, .renewed, .missingLease, .denied, .expired,
                       .offline, .unverified, .visible] {
            let store = try signedStore()
            if reason == .missingLease { store.discoverProbeLease = { nil } }
            var content = try window(1, ids: reason == .visible ? ["a"] : [])
            if reason == .unverified { content.isPrivateLivePresentation = false }
            let first = content, next = try window(2, ids: ["b"])
            var requestCount = 0
            store.discoverWireProbe = { [weak store] _ in
                requestCount += 1
                if requestCount == 1 { return .loaded(first, lifetime: 0) }
                guard requestCount == 2 else { XCTFail("Repeated a stopped window"); return .invalidResponse }
                switch reason {
                case .stop: store?.stopFindingDiscoverSelection()
                case .swap: store?.discoverWireSubject = "synthetic-b"
                case .renewed:
                    let replacement = DiscoverRelatedSession(
                        scope: DiscoverScope(ownerID: "synthetic-a", personalization: nil), epoch: UUID()
                    )
                    store?.discoverProbeLease = { replacement }
                case .missingLease: XCTFail("A request subject alone cannot start a traversal")
                case .denied: return .accessDenied
                case .expired: return .signInRequired
                case .offline: return .failedTransport(URLError(.notConnectedToInternet))
                case .visible, .unverified: XCTFail("Must not prefetch this response")
                }
                return .loaded(next, lifetime: 0)
            }
            await store.fetchDiscoverFromCloud()
            XCTAssertFalse(store.requestingDiscover)
            XCTAssertEqual(requestCount, reason == .visible || reason == .unverified || reason == .missingLease ? 1 : 2)
            XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), reason == .visible ? ["a"] : [])
            switch reason {
            case .stop: XCTAssertTrue(store.canAdvanceDiscover)
            case .expired: XCTAssertEqual(store.discoverAvailability, .signInRequired)
            case .denied: XCTAssertEqual(store.discoverAvailability, .accessRestricted)
            case .swap: XCTAssertFalse(store.canAdvanceDiscover); XCTAssertNil(store.discoverTrialViewport)
            case .offline: XCTAssertNotNil(store.discoverErrorMessage)
            case .visible, .unverified, .renewed, .missingLease: break
            }
        }
    }

    @MainActor
    func testTypedDiversityLimitIsNotOutageExhaustionOrAnAutomaticRetry() async throws {
        let url = try XCTUnwrap(URL(string: "https://fixture.invalid/v1/discover/feed"))
        let body = Data(#"{"code":"discover_insufficient_diversity"}"#.utf8)
        let fields = ["Cache-Control": "private, no-store", "Vary": "Authorization", "Content-Type": "application/json"]
        func result(_ status: Int, _ headers: [String: String], home: Bool = true,
                    bytes: Data? = nil) throws -> DiscoverResult<LiveDiscoverFeedResponse> {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers))
            return LiveDiscoverService.interpret(bytes ?? body, response: response, isHome: home) { _ in
                throw URLError(.cannotParseResponse)
            }
        }
        let limit = try result(409, fields)
        guard case .insufficientDiversity = limit,
              case .invalidResponse = try result(503, fields),
              case .invalidResponse = try result(409, fields, home: false),
              case .invalidResponse = try result(409, fields.merging(["Age":"1"]) { _, fresh in fresh }),
              case .invalidResponse = try result(409, fields.merging(["Vary":""]) { _, fresh in fresh }),
              case .invalidResponse = try result(409, fields, bytes: Data(#"{"code":"discover_insufficient_diversity","code":"access_denied"}"#.utf8))
        else { return XCTFail("Diversity is one distinct private response") }

        for sparse in [false, true] {
            let store = try signedStore()
            let first = try window(1)
            var count = 0
            store.discoverWireProbe = { _ in
                count += 1
                if count == 1 && sparse { return .loaded(first, lifetime: 0) }
                return limit
            }
            await store.fetchDiscoverFromCloud()
            XCTAssertEqual(count, sparse ? 2 : 1)
            XCTAssertEqual(store.discoverAvailability, .insufficientDiversity)
            XCTAssertFalse(store.canAdvanceDiscover)
            XCTAssertFalse(store.needsFirstDiscoverLoad)
            XCTAssertNil(store.discoverReloadIssue)
            XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
        }
    }

    private func opaqueCursor(_ sequence: Int, recentTags: String = "-", work: String? = nil) -> String {
        // Opaque fixture only. None of these fields is a position to the app.
        "home.2." + String(repeating: "a", count: 64) + "." +
            String(repeating: "b", count: 48) + "." + recentTags + "." +
            (work.map { $0 + "." } ?? "") + String(repeating: "c", count: 56) + String(format: "%08x", sequence)
    }

    func testDirectV2TraversalAcceptsOpaqueBytesAndRejectsLegacyMalformedOrRepeatedCursor() throws {
        let previous = opaqueCursor(100)
        let next = opaqueCursor(2)
        func body(_ token: String, policies: Bool = true) throws -> Data {
            var wire: [String: Any] = [
                "sections": [], "home_scan": ["state": "more", "next_cursor": token],
                "home_viewport": ["ticket": "empty", "tags": [String: String]()] as [String: Any]
            ]
            if policies {
                wire["home_read_policy"] = "completed-v3"
                wire["home_history_policy"] = "meaningful-v1"
            }
            return try JSONSerialization.data(withJSONObject: wire)
        }
        let a = DiscoverScope(ownerID: "synthetic-a", personalization: nil)
        let b = DiscoverScope(ownerID: "synthetic-b", personalization: nil)
        let verified = try LiveDiscoverService.decodeFeed(
            body(next), scanHeader: previous, expectsViewport: true,
            awaitingFirstHistory: true, signedLiveTraversal: true
        )
        XCTAssertEqual(verified.homeScan, .more(next))
        let carry = DiscoverAdvance.continuation(scope: a, requestedRefresh: true, token: next,
            acceptedViewport: true, awaitingFirstHistory: true)
        XCTAssertEqual(try DiscoverAdvance.header(scope: a, forceRefresh: false, after: carry), next)
        XCTAssertThrowsError(try DiscoverAdvance.header(scope: b, forceRefresh: false, after: carry))
        XCTAssertThrowsError(try DiscoverAdvance.header(scope: a, forceRefresh: true, after: carry))
        for tagCount in [32, 64, 608] {
            let token = opaqueCursor(2, recentTags: String(repeating: "f", count: tagCount))
            XCTAssertEqual(try LiveDiscoverService.decodeFeed(body(token), scanHeader: previous,
                expectsViewport: true, signedLiveTraversal: true).homeScan, .more(token))
        }
        let oldV2 = next.replacingOccurrences(of: ".-.", with: ".")
        let shortMask = next.replacingOccurrences(of: String(repeating: "b", count: 48),
                                                  with: String(repeating: "b", count: 24))
        for invalid in [previous, "home.1." + String(repeating: "a", count: 24) + ".96", oldV2, shortMask,
                        next.uppercased(), next + "\n", next + ".", String(next.dropLast()),
                        opaqueCursor(5, recentTags: ""), opaqueCursor(5, recentTags: String(repeating: "a", count: 33)),
                        opaqueCursor(5, recentTags: String(repeating: "a", count: 640)),
                        opaqueCursor(5, recentTags: String(repeating: "A", count: 32))] {
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(
                body(invalid), scanHeader: previous, expectsViewport: true,
                awaitingFirstHistory: true, signedLiveTraversal: true
            ))
        }
        XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(
            body(next, policies: false), scanHeader: DiscoverHomeScan.start,
            expectsViewport: true, signedLiveTraversal: true
        ))
    }

    func testEveryHomeWindowRejectsUnsignedPresentationAndRequiresBothPrivatePolicies() throws {
        let continuation = opaqueCursor(1)
        func body(read: String?, history: String?) throws -> Data {
            var data: [String: Any] = [
                "sections": [], "home_scan": ["state": "end", "next_cursor": NSNull()] as [String: Any]
            ]
            data["home_read_policy"] = read
            data["home_history_policy"] = history
            return try JSONSerialization.data(withJSONObject: data)
        }
        let signed = try body(read: "completed-v3", history: "meaningful-v1")
        let guest = try body(read: nil, history: nil)
        for header in [DiscoverHomeScan.start, continuation] {
            XCTAssertNoThrow(try LiveDiscoverService.decodeFeed(signed, scanHeader: header, signedLiveTraversal: true))
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(guest, scanHeader: header))
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(signed, scanHeader: header))
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(guest, scanHeader: header, signedLiveTraversal: true))
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(body(read: "completed-v3", history: nil),
                scanHeader: header, signedLiveTraversal: true))
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(body(read: "completed-v3", history: "unknown"),
                scanHeader: header, signedLiveTraversal: true))
        }
    }

    private var sampleWork: String {
        String(repeating: "a", count: 32) + "000000010000000000000060"
    }

    func testAuthenticatedOptionalManualWorkReceiptKeepsCursorOpaque() throws {
        let current = opaqueCursor(1), next = opaqueCursor(2)
        let work = opaqueCursor(3, work: sampleWork)
        let longest = opaqueCursor(4, recentTags: String(repeating: "a", count: 608),
            work: sampleWork + String(repeating: "d", count: 160) + "~" + String(repeating: "3", count: 40))
        func wire(_ state: String, _ nextCursor: Any, _ proposed: Any? = nil,
                  hasPolicies: Bool = true) throws -> Data {
            var scan: [String: Any] = ["state": state, "next_cursor": nextCursor]
            if let proposed { scan["next_action"] = proposed }
            var feed: [String: Any] = ["sections": [], "home_scan": scan]
            if hasPolicies {
                feed["home_read_policy"] = "completed-v3"
                feed["home_history_policy"] = "meaningful-v1"
            }
            return try JSONSerialization.data(withJSONObject: feed)
        }
        XCTAssertEqual(try LiveDiscoverService.decodeFeed(wire("more", next), scanHeader: current,
            signedLiveTraversal: true).homeScan, .more(next))
        for expected in [work, longest] {
            XCTAssertEqual(try LiveDiscoverService.decodeFeed(wire("more", expected, "manual"), scanHeader: current,
                signedLiveTraversal: true).homeScan, .manual(expected))
        }
        let owner = DiscoverScope(ownerID: "synthetic-a", personalization: nil)
        let good = DiscoverAdvance.continuation(scope: owner, requestedRefresh: true, token: work,
            acceptedViewport: true, requiresExplicitAdvance: true)
        XCTAssertEqual(try DiscoverAdvance.header(scope: owner, forceRefresh: false, after: good), work)
        XCTAssertThrowsError(try DiscoverAdvance.header(scope: owner, forceRefresh: true, after: good))
        XCTAssertThrowsError(try DiscoverAdvance.header(scope: owner, forceRefresh: false, after:
            DiscoverAdvance.continuation(scope: owner, requestedRefresh: false, token: work, acceptedViewport: true)))

        XCTAssertEqual(try LiveDiscoverService.decodeFeed(wire("end", NSNull()), scanHeader: current,
            signedLiveTraversal: true).homeScan, .end)
        for bad in [try wire("end", NSNull(), "manual"), try wire("more", current, "manual"),
                    try wire("more", work), try wire("more", next, "manual"), try wire("more", work, "automatic"),
                    try wire("more", work, false), try wire("more", work, NSNull()), try wire("more", NSNull(), "manual"),
                    try wire("more", work, "manual", hasPolicies: false),
                    try wire("more", opaqueCursor(5, work: sampleWork + "f"), "manual"),
                    try wire("more", opaqueCursor(5, work: sampleWork + "~"), "manual"),
                    try wire("more", opaqueCursor(5, work: "~" + String(repeating: "a", count: 40)), "manual"),
                    try wire("more", opaqueCursor(5, work: sampleWork + String(repeating: "c", count: 168)), "manual")] {
            XCTAssertThrowsError(try LiveDiscoverService.decodeFeed(bad, scanHeader: current,
                signedLiveTraversal: true))
        }
    }

    @MainActor
    func testAuthenticatedManualWorkCursorAdvancesOnlyOnEachExplicitAction() async throws {
        for ids in [[], ["a"]] as [[String]] {
            let store = try signedStore()
            var first = try window(1, ids: ids)
            let issuedWork = opaqueCursor(1, work: sampleWork)
            first.homeScan = .manual(issuedWork)
            let ordinary = try window(2)
            let last = try window(3, ids: ["c"], more: false)
            let windows = [first, ordinary, last]
            var requests: [URLRequest] = []
            store.discoverWireProbe = { request in
                requests.append(request)
                guard requests.count <= windows.count else {
                    XCTFail("A manual cursor must never schedule another request")
                    return .invalidResponse
                }
                return .loaded(windows[requests.count - 1], lifetime: 0)
            }

            await store.fetchDiscoverFromCloud(forceRefresh: true)
            XCTAssertEqual(requests.count, 1)
            XCTAssertTrue(store.discoverContinuationIsManual)
            XCTAssertTrue(store.canAdvanceDiscover)
            XCTAssertFalse(store.findingDiscoverSelection)
            XCTAssertNil(store.discoverErrorMessage)
            XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ids)
            XCTAssertEqual(store.syntheticViewportCount, 0)

            await store.advanceDiscoverSelection()
            XCTAssertEqual(requests.count, 2, "One explicit action can only step the current work cursor")
            XCTAssertFalse(store.discoverContinuationIsManual)
            XCTAssertTrue(store.canAdvanceDiscover)
            XCTAssertFalse(store.findingDiscoverSelection)
            XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"), "issued1:")
            XCTAssertFalse(requests.last?.url?.query?.contains("refresh=1") == true)

            await store.advanceDiscoverSelection()
            XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan") }, [
                DiscoverHomeScan.start, issuedWork, opaqueCursor(2)])
            XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["c"])
            XCTAssertEqual(store.discoverAvailability, .selectionEnded)
            XCTAssertFalse(store.canAdvanceDiscover)
            XCTAssertEqual(store.syntheticViewportCount, 0)
        }
    }

    func testNoHomeTransportWithoutAnOwner() async throws {
        for value: String? in [nil, ""] {
            let guest = DiscoverScope(ownerID: value, personalization: nil)
            XCTAssertThrowsError(try LiveDiscoverService.feedRequest(
                scope: guest, forceRefresh: false, after: nil, trial: nil, offerViewport: false
            ))
            let home = await LiveDiscoverService.shared.fetchFeed(scope: guest, forceRefresh: true)
            guard case .signInRequired = home else { return XCTFail("No Home request before sign-in") }
        }
    }

    @MainActor
    func testV2FreshPullNeverSendsOldCursorAndOnlyEchoesCurrentRenderedWindow() async throws {
        let store = try signedStore()
        let windows = [try window(1, ids: ["a"]), try window(2, ids: ["b"]), try window(3, ids: ["c"])]
        var requests = [URLRequest]()
        store.discoverWireProbe = { request in
            requests.append(request)
            guard requests.count <= windows.count else { XCTFail("Unexpected request"); return .invalidResponse }
            return .loaded(windows[requests.count - 1], lifetime: 0)
        }
        await store.fetchDiscoverFromCloud()
        await store.advanceDiscoverSelection()
        let visible = try XCTUnwrap(store.discoverTrialViewport)
        visible.record("b", visible.generation)
        await store.fetchDiscoverFromCloud(forceRefresh: true)
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "X-ReaderPod-Discover-Scan") }, [
            DiscoverHomeScan.start, opaqueCursor(1), DiscoverHomeScan.start])
        XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "X-ReaderPod-Discover-Viewport"),
            "issued2:" + String(repeating: "b", count: 32))
        XCTAssertFalse(requests.last?.url?.query?.contains("refresh=1") == true)
        XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["c"])
        visible.record("b", visible.generation)
        XCTAssertEqual(store.syntheticViewportCount, 0)
    }

    @MainActor
    func testV2ManualRetryReusesProvenContinuationAndRejectsAnOpaqueCycle() async throws {
        for unavailable in [true, false] {
            let store = try signedStore()
            let first = try window(1)
            let next = try window(2, ids: unavailable ? ["c"] : [])
            let cyclic = try window(1, ids: ["d"])
            var requests = [URLRequest]()
            store.discoverWireProbe = { request in
                requests.append(request)
                switch requests.count {
                case 1: return .loaded(first, lifetime: 0)
                case 2: return unavailable ? .serviceUnavailable : .loaded(next, lifetime: 0)
                case 3: return .loaded(unavailable ? next : cyclic, lifetime: 0)
                default: XCTFail("Neither cycle nor transient failure should retry automatically"); return .invalidResponse
                }
            }
            await store.fetchDiscoverFromCloud()
            if unavailable {
                XCTAssertEqual(requests.count, 2)
                XCTAssertEqual(store.discoverReloadIssue, .service)
                XCTAssertTrue(store.canAdvanceDiscover)
                XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
                await store.retryDiscoverSelection()
                XCTAssertNil(store.discoverReloadIssue)
                XCTAssertEqual(requests[1], requests[2], "Retry must not alter either opaque token or issued subset")
                XCTAssertEqual(store.visibleLiveDiscoverSections.flatMap(\.items).map(\.id), ["c"])
            } else {
                XCTAssertEqual(store.discoverReloadIssue, .invalidNext)
                XCTAssertFalse(store.canAdvanceDiscover)
                XCTAssertTrue(store.visibleLiveDiscoverSections.isEmpty)
            }
            XCTAssertEqual(requests.count, 3)
        }
    }
}
#endif

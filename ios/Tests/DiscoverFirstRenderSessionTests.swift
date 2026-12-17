import Observation
@testable import ReaderPod
import ReaderPodCore
import SwiftUI
import UIKit
import XCTest

@MainActor
final class DiscoverFirstRenderSessionTests: XCTestCase {
    @MainActor @Observable final class Fixture {
        var lease = LiveServicesManager.ProductReadLease(subject: "synthetic-a", session: "fixture-a", generation: 1)
        var started: [String] = []
        var finished: [String] = []
        var cards: [String] = []
        var errors: [String] = []
        var leads: [String] = []
        var forceRefreshValues: [Bool] = []
        var refreshCommits = 0
        @ObservationIgnored var refresh: (@MainActor () async -> Void)?
        private var pending: [String: CheckedContinuation<LiveDiscoverFeedResponse?, Never>] = [:]

        func fetch(for subject: String) async -> LiveDiscoverFeedResponse? {
            started.append(subject)
            let result = await withCheckedContinuation { pending[subject] = $0 }
            finished.append(subject)
            return result
        }

        func release(_ subject: String, with response: LiveDiscoverFeedResponse?) {
            pending.removeValue(forKey: subject)?.resume(returning: response)
        }
    }

    func testRealDiscoverViewDoesNotFlashWarmReadOrReplaceBWithLateACards() async throws {
        try await verifyLateA(returnsError: false)
    }

    func testRealDiscoverViewKeepsBAndDoesNotDisplayLateAError() async throws {
        try await verifyLateA(returnsError: true)
    }

    func testMountedHomeRotatesEligibleLeadTwiceThroughItsRefreshAction() async throws {
        let model = Fixture()
        model.lease = .init(subject: "synthetic-b", session: "fixture-b", generation: 2)
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.discoverLeaseSource = { model.lease }
        store.discoverRenderedLead = { model.leads.append($0) }
        store.discoverRefreshActionObserved = { model.refresh = $0 }
        let titles = ["eligible-first", "eligible-second", "eligible-third"]
        let art = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        }
        let cards = try titles.map { title in
            let cover = try XCTUnwrap(URL(string: "http://127.0.0.1:9/" + title + ".png"))
            RemoteImageCache.shared.seedMemoryCache(art, for: cover)
            return LiveDiscoverCard(
                catalogItemID: title, articleID: title, canonicalURL: "https://fixture.invalid/" + title,
                title: title, summary: "Synthetic eligible, unread Discover card.",
                sourceName: "Fixture", sourceDomain: "fixture.invalid", coverImageURL: cover.absoluteString
            )
        }
        let fixed = LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "top_picks", title: "Worth Reading", cards: cards)
        ])
        store.discoverHomeTransport = { _, forceRefresh, lease in
            XCTAssertEqual(lease, model.lease)
            model.forceRefreshValues.append(forceRefresh)
            if model.forceRefreshValues.count == 2 { return nil }
            // One fixed success response: the fixture never rotates or replaces titles for the view.
            return fixed
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: DiscoverView(store: store))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitUntil { model.refresh != nil && model.leads.last == titles[0] }
        let refresh = try XCTUnwrap(model.refresh)
        await refresh()
        XCTAssertEqual(model.leads.last, titles[0], "A failed refresh cannot rotate the previously visible lead")
        XCTAssertEqual(store.liveDiscoverSections.first?.items.map(\.title), titles)
        XCTAssertNotNil(store.discoverErrorMessage)
        await refresh()
        try await waitUntil { model.leads.last == titles[1] }
        await refresh()
        try await waitUntil { model.leads.last == titles[2] }
        XCTAssertEqual(model.forceRefreshValues, [false, true, true, true])
        XCTAssertEqual(Set(model.leads), Set(titles))
        XCTAssertEqual(store.liveDiscoverSections.first?.items.map(\.title), titles,
                       "Rotation changes the presentation lead, not the backend eligibility or membership")
    }

    func testCancelledExplicitRefreshKeepsLastVerifiedSameSessionSlate() async throws {
        let model = Fixture()
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.discoverLeaseSource = { model.lease }
        store.discoverHomeTransport = { _, _, _ in self.response("retained-unread") }
        await store.fetchDiscoverFromCloud()
        store.discoverHomeTransport = { _, forceRefresh, lease in
            XCTAssertTrue(forceRefresh)
            return await model.fetch(for: lease.subject)
        }
        let refresh = Task {
            await store.fetchDiscoverFromCloud(forceRefresh: true) { model.refreshCommits += 1 }
        }
        defer { model.release("synthetic-a", with: nil) }
        try await waitUntil { model.started == ["synthetic-a"] }
        refresh.cancel()
        model.release("synthetic-a", with: response("cancelled-new-card"))
        await refresh.value
        XCTAssertEqual(model.refreshCommits, 0)
        XCTAssertEqual(store.visibleLiveDiscoverSections.first?.items.map(\.title), ["retained-unread"])
        XCTAssertNil(store.discoverErrorMessage)
        XCTAssertFalse(store.isLoadingDiscover)
    }

    private func response(_ title: String) -> LiveDiscoverFeedResponse {
        let card = LiveDiscoverCard(
            catalogItemID: title, articleID: title, canonicalURL: "https://fixture.invalid/" + title,
            title: title, summary: "Synthetic Discover regression article.",
            sourceName: "Fixture", sourceDomain: "fixture.invalid",
            coverImageURL: "http://127.0.0.1:9/fixture.png"
        )
        return LiveDiscoverFeedResponse(sections: [
            LiveDiscoverSection(sectionKey: "top_picks", title: "Worth Reading", cards: [card])
        ])
    }

    private func verifyLateA(returnsError: Bool) async throws {
        let model = Fixture()
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.discoverLeaseSource = { model.lease }
        store.discoverRenderedCard = { model.cards.append($0) }
        store.discoverRenderedLoadError = { model.errors.append($0) }

        // Warm state can already have been hydrated during the preceding session.
        // Use a real serialized fixture, never an application's cache path.
        let fixtureFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try JSONEncoder().encode(response("warm-completed-a")).write(to: fixtureFile)
        defer { try? FileManager.default.removeItem(at: fixtureFile) }
        let warm = try JSONDecoder().decode(LiveDiscoverFeedResponse.self, from: Data(contentsOf: fixtureFile))
        // Complete a normal same-lease Store request before mounting the view.
        // This establishes current A admission; a lease mismatch must not be
        // what hides the warmed card in the first-frame assertion below.
        store.discoverHomeTransport = { _, _, lease in
            XCTAssertEqual(lease, model.lease)
            return warm
        }
        await store.fetchDiscoverFromCloud()
        XCTAssertTrue(store.hasCurrentDiscoverFeedLease)
        XCTAssertEqual(store.visibleLiveDiscoverSections.first?.items.first?.title, "warm-completed-a")
        store.discoverHomeTransport = { _, _, lease in await model.fetch(for: lease.subject) }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: DiscoverView(store: store))
        window.makeKeyAndVisible()
        defer {
            model.release("synthetic-a", with: nil)
            model.release("synthetic-b", with: nil)
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitUntil { model.started == ["synthetic-a"] }
        XCTAssertTrue(model.cards.isEmpty, "Warm completed work must never render on first mount")

        model.lease = .init(subject: "synthetic-b", session: "fixture-b", generation: 2)
        try await waitUntil { model.started == ["synthetic-a", "synthetic-b"] }
        model.release("synthetic-b", with: response("fresh-unread-b"))
        try await waitUntil { model.cards.contains("fresh-unread-b") }
        model.release("synthetic-a", with: returnsError ? nil : response("late-a-card"))
        try await waitUntil { model.finished.contains("synthetic-a") }
        // Yield past Store completion and the next SwiftUI rendering turn.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(Set(model.cards), ["fresh-unread-b"])
        XCTAssertTrue(model.errors.isEmpty, "A's delayed failure must not show on B")
        XCTAssertNil(store.discoverErrorMessage)
        XCTAssertEqual(store.liveDiscoverSections.first?.items.first?.title, "fresh-unread-b")
        XCTAssertEqual(model.started, ["synthetic-a", "synthetic-b"])
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<120 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for the mounted synthetic Discover step")
        throw CocoaError(.userCancelled)
    }
}

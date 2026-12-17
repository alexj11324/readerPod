import Observation
@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

@MainActor
final class DiscoverFirstRenderSessionTests: XCTestCase {
    @MainActor @Observable private final class Fixture {
        var lease = LiveServicesManager.ProductReadLease(subject: "synthetic-a", session: "fixture-a", generation: 1)
        // This represents data intentionally still resident from before the read.
        var candidate = "stale-completed-a"
        var started: [String] = []
        var shown: [String] = []
        var waiting = false
        private var pending: [String: CheckedContinuation<Void, Never>] = [:]

        func fetch(for subject: String) async {
            started.append(subject)
            await withCheckedContinuation { pending[subject] = $0 }
            candidate = subject == "synthetic-a" ? "late-a-result" : "fresh-unread-b"
        }

        func release(_ subject: String) { pending.removeValue(forKey: subject)?.resume() }
    }

    private struct MountedHome: View {
        let model: Fixture

        var body: some View {
            let lease = model.lease
            CurrentDiscoverPresentation(lease: lease, load: {
                await model.fetch(for: lease.subject)
            }, waiting: {
                Text("Loading synthetic Home").onAppear { model.waiting = true }
            }) {
                let card = model.candidate
                Text(card).id(card).onAppear { model.shown.append(card) }
            }
        }
    }

    func testMountedHomeHidesWarmCompletedCardAndStartsNewOwnerBeforeOldRequestReturns() async throws {
        let model = Fixture()
        let controller = UIHostingController(rootView: MountedHome(model: model))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            model.release("synthetic-a")
            model.release("synthetic-b")
            window.isHidden = true
            window.rootViewController = nil
        }

        try await waitUntil { model.waiting && model.started == ["synthetic-a"] }
        XCTAssertTrue(model.shown.isEmpty, "Warm completed card cannot flash while A waits")
        model.lease = .init(subject: "synthetic-b", session: "fixture-b", generation: 2)
        try await waitUntil { model.started == ["synthetic-a", "synthetic-b"] }
        model.release("synthetic-a")
        try await waitUntil { model.candidate == "late-a-result" }
        XCTAssertTrue(model.shown.isEmpty, "Returning A must not unlock the mounted B view")
        model.release("synthetic-b")
        try await waitUntil { model.shown == ["fresh-unread-b"] }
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

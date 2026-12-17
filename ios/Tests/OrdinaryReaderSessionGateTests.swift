@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

@MainActor
private final class OrdinaryReaderSwitchWitness: ObservableObject {
    @Published var liveLease = "synthetic-A"
    var readerMounted = false
}

private struct OrdinaryReaderSwitchHost: View {
    @ObservedObject var witness: OrdinaryReaderSwitchWitness

    var body: some View {
        OrdinaryReaderSessionGate(isAdmitted: witness.liveLease == "synthetic-A") {
            Text("Synthetic private source text")
                .onAppear { witness.readerMounted = true }
                .onDisappear { witness.readerMounted = false }
        }
    }
}

final class OrdinaryReaderSessionGateTests: XCTestCase {
    @MainActor
    func testDirectReplacementUnmountsAlreadyShownOrdinaryReaderContent() async throws {
        let witness = OrdinaryReaderSwitchWitness()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: OrdinaryReaderSwitchHost(witness: witness))
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previous?.makeKey()
        }

        for _ in 0..<100 where !witness.readerMounted {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(witness.readerMounted, "The A body must actually mount before replacement")
        guard witness.readerMounted else { return }

        witness.liveLease = "synthetic-B"
        for _ in 0..<100 where witness.readerMounted {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(witness.readerMounted, "A direct A to B replacement must unmount A's reader body")
    }
}

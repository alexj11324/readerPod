import Foundation
import UIKit
import XCTest

private actor BackgroundIOFixtureWorker {
    func roundTripTemporaryPayload(_ payload: Data) throws -> Data {
        let tempURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("readerpod-diag-\(UUID().uuidString).dat")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }
        try payload.write(to: tempURL, options: .atomic)
        return try Data(contentsOf: tempURL)
    }
}

// unchecked-sendable-justification: intentional test-only Main Thread Checker negative probe fixture; never compiled into production targets.
private final class UncheckedMainThreadProbeBox: @unchecked Sendable {
    let object: NSObject

    init(_ object: NSObject) {
        self.object = object
    }
}

/// Gate A (Issue #29): Apple Runtime API Checking (Main Thread Checker & Thread Performance Checker)
/// positive controls and opt-in negative fixture probe inside `ReaderPodAppTests` ONLY.
///
/// - Normal runs (`FastCore`, `RuntimeAPI`, `ASan`, `TSan`, `UBSan`, `DiagnosticDeep`) execute positive controls
///   and skip the negative probe cleanly (`XCTSkipUnless`).
/// - To prove `RuntimeAPI.xctestplan` fails non-zero on a real UIKit off-main-thread call:
///   `TEST_RUNNER_READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=main_thread_ui xcodebuild test -project ios/ReaderPod.xcodeproj -scheme ReaderPodApp -testPlan RuntimeAPI -only-testing:ReaderPodAppTests/AppleRuntimeAPIDiagnosticFixtureTests ...`
final class AppleRuntimeAPIDiagnosticFixtureTests: XCTestCase {

    // MARK: - Positive Controls (Always Run & Pass)

    @MainActor
    func testMainActorUIViewLayoutPassesMainThreadChecker() {
        XCTAssertTrue(Thread.isMainThread, "UIKit layout positive control must execute on the main thread.")
        let container = UIView(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        let label = UILabel(frame: CGRect(x: 16, y: 16, width: 288, height: 44))
        label.text = "ReaderPod RuntimeAPI Positive Control"
        container.addSubview(label)
        container.setNeedsLayout()
        container.layoutIfNeeded()

        XCTAssertEqual(container.subviews.count, 1)
        XCTAssertEqual(label.text, "ReaderPod RuntimeAPI Positive Control")
    }

    func testOffMainThreadDiskIOAvoidsThreadPerformanceChecker() async throws {
        let worker = BackgroundIOFixtureWorker()
        let expected = Data("readerpod-off-main-thread-io-fixture".utf8)
        let roundTripped = try await worker.roundTripTemporaryPayload(expected)
        XCTAssertEqual(roundTripped, expected)
    }

    // MARK: - Opt-In Negative Main Thread Checker Probe

    func testMainThreadCheckerNegativeProbe() async throws {
        let environment = ProcessInfo.processInfo.environment
        let activeProbe = environment["READERPOD_DIAGNOSTIC_NEGATIVE_PROBE"]
            ?? environment["TEST_RUNNER_READERPOD_DIAGNOSTIC_NEGATIVE_PROBE"]
        try XCTSkipUnless(
            activeProbe == "main_thread_ui",
            "Opt-in negative probe: set TEST_RUNNER_READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=main_thread_ui (or READERPOD_DIAGNOSTIC_NEGATIVE_PROBE=main_thread_ui) under RuntimeAPI.xctestplan to prove Main Thread Checker fails non-zero."
        )

        let box = await MainActor.run {
            let view = UIView(frame: CGRect(x: 0, y: 0, width: 120, height: 44))
            view.backgroundColor = .systemBackground
            return UncheckedMainThreadProbeBox(view)
        }

        let ranOffMainThread: Bool = await withCheckedContinuation { continuation in
            let backgroundQueue = DispatchQueue(label: "app.readerpod.tests.mtc-negative-probe", qos: .userInitiated)
            backgroundQueue.async {
                let isOffMain = !Thread.isMainThread
                // Intentional off-main-thread UIKit object-returning selector calls to trigger libMainThreadChecker.
                _ = box.object.perform(NSSelectorFromString("layer"))
                _ = box.object.perform(NSSelectorFromString("backgroundColor"))
                continuation.resume(returning: isOffMain)
            }
        }

        XCTAssertTrue(ranOffMainThread, "Negative probe must execute UIKit selectors off the main thread.")
    }
}

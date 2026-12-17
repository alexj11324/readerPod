@testable import ReaderPod
import SwiftUI
import UIKit
import XCTest

final class ReaderPodRootAdmissionTests: XCTestCase {
    func testOnlyCurrentLeaseCanShowOrConfirmAnExistingShare() {
        XCTAssertTrue(ReaderPodRootAdmission.ownsProductAction(1, current: 1))
        XCTAssertFalse(ReaderPodRootAdmission.ownsProductAction(1, current: nil))
        XCTAssertFalse(ReaderPodRootAdmission.ownsProductAction(1, current: 2))
        XCTAssertTrue(ReaderPodRootAdmission.ownsProductAction(2, current: 2))
        XCTAssertTrue(ReaderPodRootAdmission.discardsProductPresentation(previous: 1, current: 2))
    }

    func testReturningSignedOutReaderCannotMountProductJustBecauseOnboardingWasCompleted() {
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: true, hasActiveSession: false), .signIn)
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: true, hasActiveSession: true), .product)
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: false, hasActiveSession: false), .onboarding)
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: false, hasActiveSession: true), .onboarding)
    }
}

private final class MountedRootAdmissionState: ObservableObject {
    @Published var lease: Int? = 1
    @Published var wantsProductPresentation = true
    var productVisible = false
    var presentationVisible = false
    var inlineSignInVisible = false
}

private struct MountedRootAdmissionWitness: View {
    @ObservedObject var state: MountedRootAdmissionState

    var body: some View {
        let surface = ReaderPodRootAdmission.surface(hasCompletedOnboarding: true, hasActiveSession: state.lease != nil)
        VStack {
            ReaderPodRootPresentationGate(isAdmitted: surface == .product) {
                Text("Synthetic signed product")
                    .onAppear { state.productVisible = true }
                    .onDisappear { state.productVisible = false }
            }
            ReaderPodRootPresentationGate(isAdmitted: surface == .product && state.wantsProductPresentation) {
                Text("Synthetic product presentation")
                    .onAppear { state.presentationVisible = true }
                    .onDisappear { state.presentationVisible = false }
            }
            if surface == .signIn {
                Text("Synthetic inline sign-in")
                    .onAppear { state.inlineSignInVisible = true }
                    .onDisappear { state.inlineSignInVisible = false }
            }
        }
        .onChange(of: state.lease) { previous, current in
            if ReaderPodRootAdmission.discardsProductPresentation(previous: previous, current: current) {
                state.wantsProductPresentation = false
            }
        }
    }
}

extension ReaderPodRootAdmissionTests {
    @MainActor
    func testMountedRootAdmissionRemovesProductAndDoesNotReplayPresentationOnRecovery() async throws {
        let state = MountedRootAdmissionState()
        let host = UIHostingController(rootView: MountedRootAdmissionWitness(state: state))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }

        let mounted = try await observeMountedState { state.productVisible && state.presentationVisible }
        XCTAssertTrue(mounted, "The initial product and presentation must actually mount")

        state.lease = nil
        let removed = try await observeMountedState {
            !state.productVisible && !state.presentationVisible && state.inlineSignInVisible
        }
        XCTAssertTrue(removed, "Loss of a session must remove already mounted product content")

        state.lease = 2
        let recovered = try await observeMountedState { state.productVisible && !state.inlineSignInVisible }
        XCTAssertTrue(recovered)
        XCTAssertFalse(state.wantsProductPresentation, "A stale route must not replay")
        XCTAssertFalse(state.presentationVisible)
    }

    @MainActor
    private func observeMountedState(_ predicate: @MainActor () -> Bool) async throws -> Bool {
        for _ in 0..<100 {
            if predicate() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return predicate()
    }
}

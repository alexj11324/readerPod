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
    @Published var wantsProductPresentation = false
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
            if surface == .signIn {
                Text("Synthetic inline sign-in")
                    .onAppear { state.inlineSignInVisible = true }
                    .onDisappear { state.inlineSignInVisible = false }
            }
        }
        .sheet(isPresented: $state.wantsProductPresentation) {
            ReaderPodRootPresentationGate(isAdmitted: state.lease != nil) {
                Text("Synthetic product presentation")
                    .onAppear { state.presentationVisible = true }
                    .onDisappear { state.presentationVisible = false }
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
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        let productMounted = try await observeMountedState { state.productVisible }
        XCTAssertTrue(productMounted)
        guard productMounted else { return }
        state.wantsProductPresentation = true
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

        state.wantsProductPresentation = true
        let newPresentation = try await observeMountedState { state.presentationVisible }
        XCTAssertTrue(newPresentation, "A fresh product presentation must work for the new lease")
        guard newPresentation else { return }

        // The system can replace its current signed session without publishing a nil interval.
        state.lease = 3
        let replaced = try await observeMountedState {
            state.productVisible && !state.inlineSignInVisible &&
                !state.wantsProductPresentation && !state.presentationVisible
        }
        XCTAssertTrue(replaced, "A direct session replacement must dismiss the mounted old presentation")
        guard replaced else { return }

        state.wantsProductPresentation = true
        let replacementPresentation = try await observeMountedState { state.presentationVisible }
        XCTAssertTrue(replacementPresentation, "A fresh presentation must work after direct replacement")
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

@testable import ReaderPod
import XCTest

final class ReaderPodRootAdmissionTests: XCTestCase {
    func testReturningSignedOutReaderCannotMountProductJustBecauseOnboardingWasCompleted() {
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: true, hasActiveSession: false), .signIn)
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: true, hasActiveSession: true), .product)
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: false, hasActiveSession: false), .onboarding)
        XCTAssertEqual(ReaderPodRootAdmission.surface(hasCompletedOnboarding: false, hasActiveSession: true), .onboarding)
    }
}

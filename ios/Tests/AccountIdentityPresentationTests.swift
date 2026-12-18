@testable import ReaderPod
import XCTest

final class AccountIdentityPresentationTests: XCTestCase {
    func testSignedOutNeverDisplaysAnEmail() {
        XCTAssertEqual(
            AccountIdentityPresentation.label(isSignedIn: false, primaryEmail: "stale@example.com"),
            "Not signed in"
        )
    }

    func testSignedInWithoutAPrimaryEmailShowsOnlyTheAccountState() {
        XCTAssertEqual(AccountIdentityPresentation.label(isSignedIn: true, primaryEmail: nil), "Signed in")
        XCTAssertEqual(AccountIdentityPresentation.label(isSignedIn: true, primaryEmail: "  \n"), "Signed in")
        XCTAssertEqual(
            AccountIdentityPresentation.label(isSignedIn: true, primaryEmail: " new@example.com "),
            "new@example.com"
        )
    }

    func testAppleRevocationHintDependsOnALinkedAppleProviderRegardlessOfLinkOrder() {
        XCTAssertFalse(AccountIdentityPresentation.hasLinkedAppleAccount(verifiedStrategies: []))
        XCTAssertFalse(AccountIdentityPresentation.hasLinkedAppleAccount(verifiedStrategies: ["oauth_google", "oauth_custom_apple"]))
        XCTAssertTrue(AccountIdentityPresentation.hasLinkedAppleAccount(verifiedStrategies: ["oauth_google", "oauth_apple"]))
        XCTAssertTrue(AccountIdentityPresentation.hasLinkedAppleAccount(verifiedStrategies: ["oauth_apple", "oauth_google"]))
    }
}

// Debug loopback package with production auth configuration explicitly absent.
// Launch the normal app shell, not the in-memory isolated component route.
import XCTest

final class ReaderPodAccountBoundaryUITests: XCTestCase {
    @MainActor func testSignedOutShellProtectsShareAndArticleLinksAndOffersAccountHelp() throws {
        let app = XCUIApplication()
        app.launch()
        let signIn = app.buttons["account.gate.signIn"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Help & Support"].exists || app.links["Help & Support"].exists)
        XCTAssertTrue(app.staticTexts["Privacy Policy"].exists || app.links["Privacy Policy"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        for raw in ["readerpod://save", "readerpod://article/fixture-protected"] {
            app.open(try XCTUnwrap(URL(string: raw)))
            XCTAssertTrue(signIn.waitForExistence(timeout: 5))
            XCTAssertFalse(app.tabBars.firstMatch.exists)
            XCTAssertFalse(app.buttons["discover.refresh"].exists)
            XCTAssertFalse(app.textFields["Save a Link"].exists)
        }
        signIn.tap()
        XCTAssertTrue(app.buttons["Continue with Apple"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Continue with Google"].exists)
        // No identity provider contact, credential capture or email is involved.
    }
}

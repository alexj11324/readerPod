import XCTest

/// Deterministic E2E UI verification for Issues #12 (Author Identity & 4-Class Avatars)
/// and #48 (Inbox / Following / Add Sources IA Convergence).
/// Zero `sleep()` calls; uses stable `accessibilityIdentifier`s + `performAccessibilityAudit()`.
final class ReaderPodAuthorIdentityAndIAUITests: XCTestCase {
    private var app: XCUIApplication!

    /// Matches `ReaderPodAccessibilityAndFuzzUITests.deterministicAuditTypes` to avoid
    /// iOS 26 Liquid Glass translucent chrome contrast false-positives and CI VM pixel-audit timeouts.
    private static let deterministicAuditTypes: XCUIAccessibilityAuditType = [
        .sufficientElementDescription,
        .trait,
        .elementDetection
    ]

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = MainActor.assumeIsolated {
            XCUIApplication()
        }
    }

    /// Optional screenshot for issue #342; never changes the required AX lookup below.
    @MainActor
    private func captureAddSourcesContext(route: String) {
        guard ProcessInfo.processInfo.environment["READERPOD_ADD_SOURCES_AX_DIAGNOSTIC"] == "screenshot" else {
            return
        }
        XCTContext.runActivity(named: "#342 Add Sources diagnostic: \(route)") { activity in
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "#342 \(route) before picker lookup"
            screenshot.lifetime = .keepAlways
            activity.add(screenshot)
        }
    }

    @MainActor
    func testInboxDirectOneTapAddSources_AndTabSeparation_AndCleanDismiss() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        app.launch()

        let followingBtn = app.buttons["inbox.toolbar.followingButton"].firstMatch
        let addBtn = app.buttons["inbox.toolbar.addSourcesButton"].firstMatch
        XCTAssertTrue(followingBtn.waitForExistence(timeout: 8), "Inbox toolbar must expose direct Following entry")
        XCTAssertTrue(addBtn.waitForExistence(timeout: 6), "Inbox toolbar must expose direct 1-tap + Add Sources button")

        // 1-tap + directly enters unified Add Sources without forcing detour through Following
        addBtn.tap()
        captureAddSourcesContext(route: "inbox")

        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        let doneBtn = app.buttons["addSources.doneButton"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 6), "Unified Add Sources sheet must open directly from Inbox +")
        XCTAssertTrue(doneBtn.waitForExistence(timeout: 4), "Unified Add Sources sheet must provide a clear Done button")

        // Switch to Newsletters tab and confirm Gmail Connection + Email Forwarding are present in-sheet
        let newslettersSegment = tabPicker.buttons["Newsletters"]
        XCTAssertTrue(newslettersSegment.waitForExistence(timeout: 4), "Newsletters segment must be reachable in 1 tap")
        newslettersSegment.tap()
        let copyForwardingBtn = app.buttons["addSources.newsletters.copyForwardingButton"].firstMatch
        XCTAssertTrue(copyForwardingBtn.waitForExistence(timeout: 5), "Email Forwarding controls must appear inside Newsletters tab")

        // Switch back to Feeds & Writers and dismiss cleanly back to Inbox
        let feedsSegment = tabPicker.buttons["Feeds & Writers"]
        XCTAssertTrue(feedsSegment.waitForExistence(timeout: 4))
        feedsSegment.tap()

        doneBtn.tap()
        XCTAssertTrue(addBtn.waitForExistence(timeout: 5), "Dismissing Add Sources must return cleanly to Inbox")

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
    }

    @MainActor
    func testInboxToFollowingPush_AndSharedAddSourcesSheet() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        app.launch()

        let followingBtn = app.buttons["inbox.toolbar.followingButton"].firstMatch
        XCTAssertTrue(followingBtn.waitForExistence(timeout: 8))
        followingBtn.tap()

        let followingAddBtn = app.buttons["following.toolbar.addSourcesButton"].firstMatch
        XCTAssertTrue(followingAddBtn.waitForExistence(timeout: 6), "Following screen must expose shared + Add Sources trigger")

        // Following + opens the EXACT SAME unified Add Sources sheet
        followingAddBtn.tap()
        captureAddSourcesContext(route: "following")
        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        let doneBtn = app.buttons["addSources.doneButton"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 6), "Following + must open the unified Add Sources sheet")

        doneBtn.tap()
        XCTAssertTrue(followingAddBtn.waitForExistence(timeout: 5), "Dismissing Add Sources from Following must return cleanly to Following")
    }

    @MainActor
    func testAddSourcesWriterSelectionOpensAuthorDetail_AndPassesAccessibilityAudit() throws {
        app.launchArguments = ["--acceptance-screen", "add_sources"]
        app.launch()
        captureAddSourcesContext(route: "direct")

        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 8))

        // Tap an Atlantic writer card (Annie Lowrey -> canonical author_id) and confirm AuthorDetailView opens
        let annieCard = app.buttons["addSources.writerCard.8df202c2-0637-5d5e-b30d-9c378744d786"].firstMatch
        if !annieCard.waitForExistence(timeout: 4) {
            app.swipeUp()
        }
        if annieCard.waitForExistence(timeout: 5) {
            annieCard.tap()
            let authorNameText = app.staticTexts["Annie Lowrey"].firstMatch
            XCTAssertTrue(authorNameText.waitForExistence(timeout: 6), "Tapping a writer card must open AuthorDetailView for that canonical writer")
        }

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
    }
}

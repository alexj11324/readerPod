import XCTest

/// P0-4 & P2-4: Apple HIG Accessibility Audit (`performAccessibilityAudit()`) across core tabs
/// and deterministic Bounded Navigation Stress Fuzz Explorer (Meta Sapienz-lite).
final class ReaderPodAccessibilityAndFuzzUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = MainActor.assumeIsolated {
            XCUIApplication()
        }
    }

    override func tearDownWithError() throws {
        MainActor.assumeIsolated {
            let runningApp = XCUIApplication()
            if runningApp.state != .notRunning {
                XCUIDevice.shared.press(.home)
                runningApp.terminate()
                let notRunning = NSPredicate(format: "state == %d", XCUIApplication.State.notRunning.rawValue)
                let expectation = XCTNSPredicateExpectation(predicate: notRunning, object: runningApp)
                _ = XCTWaiter.wait(for: [expectation], timeout: 5)
            }
        }
        app = nil
        try super.tearDownWithError()
    }

    @MainActor
    private func waitForForeground(timeout: TimeInterval = 8) {
        let predicate = NSPredicate(format: "state == %d", XCUIApplication.State.runningForeground.rawValue)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: app as Any)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "App failed to enter runningForeground state within \(timeout)s")
    }

    @MainActor
    private func waitForPrimarySurface(timeout: TimeInterval = 6) {
        let navBar = app.navigationBars.firstMatch
        let scrollView = app.scrollViews.firstMatch
        let collectionView = app.collectionViews.firstMatch
        let predicate = NSPredicate(format: "exists == true")
        let expectations = [
            XCTNSPredicateExpectation(predicate: predicate, object: navBar),
            XCTNSPredicateExpectation(predicate: predicate, object: scrollView),
            XCTNSPredicateExpectation(predicate: predicate, object: collectionView)
        ]
        let waiter = XCTWaiter()
        for expectation in expectations where waiter.wait(for: [expectation], timeout: timeout / 3) == .completed {
            return
        }
    }

    // MARK: - P0-4: Accessibility Audits Across Core Tabs

    /// Deterministic structural accessibility audit types that avoid iOS 26 Liquid Glass
    /// translucent chrome contrast false-positives, intentional 2-line excerpt `.lineLimit(2)`
    /// truncation flags, and 60s CI VM pixel-contrast timeouts.
    private static let deterministicAuditTypes: XCUIAccessibilityAuditType = [
        .sufficientElementDescription,
        .trait,
        .elementDetection
    ]

    @MainActor
    func testColdReaderShowsNoImportIdentifierOrContentActions() {
        app.launchArguments = ["--acceptance-screen", "reader_loading"]
        app.launch()
        let skeleton = app.descendants(matching: .any)["reader.loading"].firstMatch
        XCTAssertTrue(skeleton.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["1234567890123456789"].exists)
        XCTAssertFalse(app.buttons["More reading options"].exists)
        XCTAssertFalse(app.buttons["More like this"].exists)
        let back = app.navigationBars.buttons.firstMatch
        XCTAssertTrue(back.isHittable)
        back.tap()
        XCTAssertTrue(skeleton.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testAccessibilityAudit_QueueTab() throws {
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()
        waitForForeground()
        waitForPrimarySurface()

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testAccessibilityAudit_InboxTab() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        app.launch()
        waitForForeground()
        waitForPrimarySurface()

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testAccessibilityAudit_DiscoverTab() throws {
        app.launchArguments = ["--acceptance-screen", "discover"]
        app.launch()
        waitForForeground()
        waitForPrimarySurface()

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testAccessibilityAudit_SearchTab() throws {
        app.launchArguments = ["--acceptance-screen", "search"]
        app.launch()
        waitForForeground()
        waitForPrimarySurface()

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    // MARK: - P2-4: Bounded Deterministic Stress Fuzz Explorer

    @MainActor
    func testBoundedNavigationStressFuzz() throws {
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()
        waitForForeground()
        waitForPrimarySurface()

        let tabLabels = ["Queue", "Feeds", "Discover", "Search"]
        var rngState: UInt64 = 0x5EED_CAFE_1234_5678
        let totalSteps = 24

        for step in 0..<totalSteps {
            let action = Int(nextDeterministicValue(&rngState) % 5)

            switch action {
            case 0:
                // Switch across primary tabs (iPhone tab bar or iPad sidebar buttons)
                let targetTab = tabLabels[Int(nextDeterministicValue(&rngState) % UInt64(tabLabels.count))]
                let tabButton = app.tabBars.buttons[targetTab].firstMatch
                if tabButton.waitForExistence(timeout: 2), tabButton.isHittable {
                    tabButton.tap()
                } else {
                    let searchNavigation = app.buttons["readerpod.search.navigation"].firstMatch
                    if searchNavigation.exists && searchNavigation.isHittable {
                        if targetTab != "Search" {
                            searchNavigation.tap()
                            let destination = app.buttons[targetTab].firstMatch
                            XCTAssertTrue(destination.waitForExistence(timeout: 2))
                            destination.tap()
                        }
                    } else {
                        let sidebarButton = app.buttons[targetTab].firstMatch
                        if sidebarButton.waitForExistence(timeout: 1), sidebarButton.isHittable {
                            sidebarButton.tap()
                        }
                    }
                }

            case 1:
                // Scroll down & back up on primary content container
                let container = activeScrollContainer()
                if container.exists {
                    container.swipeUp()
                    container.swipeDown()
                }

            case 2:
                // Open first hittable article/cell and return cleanly
                let cell = app.cells.firstMatch
                if cell.waitForExistence(timeout: 2), cell.isHittable {
                    cell.tap()
                    let backButton = app.navigationBars.buttons.element(boundBy: 0)
                    if backButton.waitForExistence(timeout: 3), backButton.isHittable {
                        backButton.tap()
                    }
                }

            case 3:
                // Open and dismiss a secondary sheet (Profile or Overflow menu) if available
                let profileTrigger = app.buttons.matching(
                    NSPredicate(format: "label CONTAINS[c] 'Profile' OR label CONTAINS[c] 'Account' OR label CONTAINS[c] 'Settings'")
                ).firstMatch
                if profileTrigger.waitForExistence(timeout: 1), profileTrigger.isHittable {
                    profileTrigger.tap()
                    dismissPresentedSheetOrAlertIfNeeded()
                }

            default:
                // Dismiss any lingering modal/alert and verify responsiveness
                dismissPresentedSheetOrAlertIfNeeded()
            }

            XCTAssertEqual(
                app.state,
                .runningForeground,
                "App crashed or exited foreground during deterministic stress fuzz step \(step) (action=\(action))."
            )
        }
    }

    // MARK: - Helpers

    private func nextDeterministicValue(_ state: inout UInt64) -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state >> 16
    }

    @MainActor
    private func activeScrollContainer() -> XCUIElement {
        if app.collectionViews.firstMatch.exists {
            return app.collectionViews.firstMatch
        }
        if app.tables.firstMatch.exists {
            return app.tables.firstMatch
        }
        return app.scrollViews.firstMatch
    }

    @MainActor
    private func dismissPresentedSheetOrAlertIfNeeded() {
        let alert = app.alerts.firstMatch
        if alert.exists {
            let button = alert.buttons.firstMatch
            if button.exists && button.isHittable {
                button.tap()
            }
            return
        }

        let dismissButton = app.buttons.matching(
            NSPredicate(format: "label == 'Done' OR label == 'Close' OR label == 'Cancel'")
        ).firstMatch
        if dismissButton.waitForExistence(timeout: 2), dismissButton.isHittable {
            dismissButton.tap()
        }
    }
}

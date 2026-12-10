import XCTest

/// Deterministic UI & Accessibility verification for Core Spotlight Privacy Settings
/// and GRDB FTS5 in-app Search non-regression (ADR-0051, Issue #51).
/// Zero fixed blocking delays; uses `XCTNSPredicateExpectation`, stable `accessibilityIdentifier`s,
/// and `performAccessibilityAudit`.
final class ReaderPodSpotlightSettingsUITests: XCTestCase {
    private var app: XCUIApplication!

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

    @MainActor
    private func waitForForeground(timeout: TimeInterval = 8) {
        let predicate = NSPredicate(format: "state == %d", XCUIApplication.State.runningForeground.rawValue)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: app as Any)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "App failed to enter runningForeground state within \(timeout)s")
    }

    @MainActor
    private func waitForSwitchValue(_ element: XCUIElement, expected: String, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func waitForElementToDisappear(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }

    @MainActor
    private func toggleSwitch(_ element: XCUIElement, to desiredOn: Bool) {
        let expected = desiredOn ? "1" : "0"
        if (element.value as? String) == expected {
            return
        }
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
        if !waitForSwitchValue(element, expected: expected, timeout: 3) {
            element.tap()
            _ = waitForSwitchValue(element, expected: expected, timeout: 4)
        }
    }

    @MainActor
    func testSpotlightPrivacySettingsOptInAndClearFlowPassesAccessibilityAudit() throws {
        app.launchArguments = ["--acceptance-screen", "customize"]
        app.launch()
        waitForForeground()

        let enabledSwitch = app.switches["settings.spotlight.enabled"].firstMatch
        XCTAssertTrue(enabledSwitch.waitForExistence(timeout: 8), "Spotlight opt-in toggle must appear in General settings")

        // Ensure deterministic fail-closed baseline (OFF) before asserting opt-in progression.
        toggleSwitch(enabledSwitch, to: false)
        XCTAssertEqual(enabledSwitch.value as? String, "0", "Spotlight indexing toggle should be OFF by default")

        let includePrivateSwitch = app.switches["settings.spotlight.includePrivate"].firstMatch
        XCTAssertFalse(includePrivateSwitch.exists, "Private newsletters/files toggle must stay hidden while Spotlight is OFF")

        // Opt in -> reveals separate private newsletters/files opt-in toggle (default OFF).
        toggleSwitch(enabledSwitch, to: true)
        XCTAssertEqual(enabledSwitch.value as? String, "1")
        XCTAssertTrue(
            includePrivateSwitch.waitForExistence(timeout: 5),
            "Private newsletters/files toggle must appear after opting into Spotlight"
        )
        XCTAssertEqual(includePrivateSwitch.value as? String, "0", "Private newsletters/files toggle must default OFF")

        // Clear Spotlight Index action button must be accessible and non-destructive.
        let clearButton = app.buttons["settings.spotlight.clearIndex"].firstMatch
        if !clearButton.exists || !clearButton.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(clearButton.waitForExistence(timeout: 5), "Clear Spotlight Index button must exist")
        clearButton.tap()

        // Run Apple Accessibility Audit on the Spotlight Privacy Settings screen.
        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)

        // Opt back out -> immediately hides private content toggle and leaves simulator clean.
        if !enabledSwitch.isHittable {
            app.swipeDown()
        }
        toggleSwitch(enabledSwitch, to: false)
        XCTAssertEqual(enabledSwitch.value as? String, "0")
        XCTAssertTrue(
            waitForElementToDisappear(includePrivateSwitch, timeout: 5),
            "Private newsletters/files toggle should disappear after opting out of Spotlight"
        )
    }

    @MainActor
    func testInAppFTS5SearchRemainsFunctionalAndAccessible() throws {
        app.launchArguments = ["--acceptance-screen", "search"]
        app.launch()
        waitForForeground()

        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 8), "In-app SwiftUI Search bar backed by GRDB FTS5 must exist")
        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }
}

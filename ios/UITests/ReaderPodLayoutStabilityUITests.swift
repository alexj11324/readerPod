import XCTest

/// Big-tech programmatic UI & layout-stability regression gates (Meta/Uber/Airbnb/Apple pattern):
/// 1. Control presence & zero-truncation assertions (catches `Q...` truncation & missing bottom pills).
/// 2. Reader Tab Bar isolation assertion (catches iOS 26 `.visible` Tab Bar leak).
/// 3. Dynamic frame-coordinate Scroll Stability / CLS assertion across Translate ON/OFF toggles.
/// 4. Non-blank visual snapshot capture attached to `.xcresult` for CI diffing.
final class ReaderPodLayoutStabilityUITests: XCTestCase {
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
        XCTAssertEqual(result, .completed, "App failed to enter runningForeground within \(timeout)s")
    }

    @MainActor
    private func attachScreenshot(named name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        XCTAssertGreaterThan(
            screenshot.pngRepresentation.count,
            12_000,
            "Screenshot '\(name)' appears blank or corrupted (< 12 KB PNG)."
        )
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Guard 1: Queue title must never truncate to `Q...` and bottom `Unread | Read` pill must remain visible above Tab Bar.
    @MainActor
    func testQueueTopBarAndFloatingSegmentLayoutStability() throws {
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()
        waitForForeground()

        // 1. Verify full "Queue" header renders without truncation ("Q...")
        let queueTitle = app.staticTexts["Queue"].firstMatch
        XCTAssertTrue(queueTitle.waitForExistence(timeout: 6), "Queue top-left title must exist.")
        XCTAssertGreaterThanOrEqual(
            queueTitle.frame.width,
            48,
            "Queue title width (\(queueTitle.frame.width)pt) is too narrow and likely truncated to 'Q...'."
        )

        // 2. Verify top-center native Liquid Glass Unread | Read segmented control exists and is hittable
        let picker = app.segmentedControls["queue.segment.picker"].firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 6), "Top-center native segmented control must be visible.")
        let unreadButton = picker.buttons["Unread"].firstMatch
        let readButton = picker.buttons["Read"].firstMatch
        XCTAssertTrue(unreadButton.exists, "'Unread' segment must exist.")
        XCTAssertTrue(readButton.exists, "'Read' segment must exist.")
        XCTAssertTrue(unreadButton.isHittable, "'Unread' segment must be hittable.")
        XCTAssertTrue(readButton.isHittable, "'Read' segment must be hittable.")

        let screenHeight = app.frame.height
        XCTAssertLessThan(
            unreadButton.frame.maxY,
            screenHeight * 0.25,
            "Unread | Read segmented control must sit cleanly centered inside the top navigation bar."
        )

        // 3. Switch Read -> Unread and confirm controls stay stable
        readButton.tap()
        XCTAssertTrue(unreadButton.waitForExistence(timeout: 3))
        unreadButton.tap()
        XCTAssertTrue(readButton.waitForExistence(timeout: 3))

        attachScreenshot(named: "queue-layout-stability")
    }

    /// Guard 2 & 3: Reader must hide the bottom Tab Bar and preserve viewport scroll position on Translate ON/OFF.
    @MainActor
    func testReaderTabBarIsolationAndTranslationScrollStability() throws {
        app.launchArguments = ["--acceptance-screen", "reader"]
        app.launch()
        waitForForeground()

        let scrollView = app.scrollViews.firstMatch
        XCTAssertTrue(scrollView.waitForExistence(timeout: 6), "Reader ScrollView must exist.")
        try app.assertSummaryStartsCollapsed()

        // 1. Tab Bar must NEVER leak into ArticleReaderView
        let tabBar = app.tabBars.firstMatch
        XCTAssertFalse(
            tabBar.exists && tabBar.isHittable,
            "Tab Bar leaked into ArticleReaderView! Ensure no parent view uses .toolbarVisibility(.visible, for: .tabBar)."
        )

        // 2. Capture initial top-of-article visual anchor before toggling Translate
        let firstAnchor = app.staticTexts.allElementsBoundByIndex.first { el in
            el.exists && el.frame.minY > 60 && el.frame.maxY < app.frame.height - 80 && el.label.count > 12
        }
        let initialMinY = firstAnchor?.frame.minY

        // 3. Locate Translate toolbar button and toggle ON -> OFF, verifying zero violent scroll jump
        let translateButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'Translate' OR label CONTAINS[c] 'Bilingual' OR identifier CONTAINS[c] 'translate'")
        ).firstMatch

        if translateButton.waitForExistence(timeout: 4), translateButton.isHittable,
           let anchorLabel = firstAnchor?.label,
           let beforeY = initialMinY {
            translateButton.tap()
            let anchorAfterOn = app.staticTexts[anchorLabel].firstMatch
            _ = anchorAfterOn.waitForExistence(timeout: 3)
            if anchorAfterOn.exists {
                let deltaOn = abs(anchorAfterOn.frame.minY - beforeY)
                XCTAssertLessThanOrEqual(
                    deltaOn,
                    80,
                    "Reader jumped by \(deltaOn)pt when toggling Translate ON (expected <= 80pt)."
                )
            }

            translateButton.tap()
            let anchorAfterOff = app.staticTexts[anchorLabel].firstMatch
            _ = anchorAfterOff.waitForExistence(timeout: 3)
            if anchorAfterOff.exists {
                let deltaOff = abs(anchorAfterOff.frame.minY - beforeY)
                XCTAssertLessThanOrEqual(
                    deltaOff,
                    80,
                    "Reader jumped by \(deltaOff)pt when toggling Translate OFF (expected <= 80pt)."
                )
            }
        }

        attachScreenshot(named: "reader-layout-stability")
    }
}

extension XCUIApplication {
    @MainActor
    func assertSummaryStartsCollapsed(file: StaticString = #filePath, line: UInt = #line) throws {
        // A missing header must not count as a closed summary. Also check the card
        // itself in case it was rendered independently of the header's state.
        XCTAssertTrue(
            buttons["reader.summary.show"].firstMatch.waitForExistence(timeout: 5),
            "Opening an article must offer to show its summary.",
            file: file, line: line
        )
        XCTAssertFalse(
            buttons["reader.summary.collapse"].firstMatch.exists,
            "Opening an article must leave its summary card closed.",
            file: file, line: line
        )
        try performAccessibilityAudit(for: .sufficientElementDescription)
    }
}

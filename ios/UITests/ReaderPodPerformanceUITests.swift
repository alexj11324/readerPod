import XCTest

/// P1-6: Automated launch and scroll-hitch performance regression suite using
/// `XCTApplicationLaunchMetric` and `XCTOSSignpostMetric.scrollingAndDecelerationMetric`.
final class ReaderPodPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Cold Launch Performance

    @MainActor
    func testApplicationColdLaunchPerformance() throws {
        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(metrics: [XCTApplicationLaunchMetric()], options: options) {
            MainActor.assumeIsolated {
                let app = XCUIApplication()
                app.launchArguments = ["--acceptance-screen", "queue"]
                app.launch()
                XCTAssertEqual(app.state, .runningForeground)
            }
        }
    }

    // MARK: - Queue Scroll & Deceleration Hitch Performance

    @MainActor
    func testQueueScrollAndDecelerationPerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()

        let scrollContainer = resolveScrollContainer(in: app)
        XCTAssertTrue(scrollContainer.waitForExistence(timeout: 8), "Queue scroll container must exist before measuring scroll hitches.")

        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            MainActor.assumeIsolated {
                scrollContainer.swipeUp(velocity: .fast)
                scrollContainer.swipeDown(velocity: .fast)
            }
        }
    }

    // MARK: - Long-Form Reader Scroll & Deceleration Hitch Performance

    @MainActor
    func testReaderScrollAndDecelerationPerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "reader_bilingual"]
        app.launch()

        let scrollContainer = resolveScrollContainer(in: app)
        XCTAssertTrue(scrollContainer.waitForExistence(timeout: 8), "Reader scroll container must exist before measuring scroll hitches.")

        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            MainActor.assumeIsolated {
                scrollContainer.swipeUp(velocity: .fast)
                scrollContainer.swipeDown(velocity: .fast)
            }
        }
    }

    // MARK: - Helpers

    @MainActor
    private func resolveScrollContainer(in app: XCUIApplication) -> XCUIElement {
        let collectionView = app.collectionViews.firstMatch
        if collectionView.waitForExistence(timeout: 3) {
            return collectionView
        }
        let scrollView = app.scrollViews.firstMatch
        if scrollView.waitForExistence(timeout: 3) {
            return scrollView
        }
        return app.tables.firstMatch
    }
}

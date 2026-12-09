import XCTest

/// P1-6 & Phase 1 Hitch Budgets: Automated cold-launch, scroll-deceleration, and
/// interactive navigation push/swipe-back hitch performance suite using
/// `XCTApplicationLaunchMetric`, `XCTOSSignpostMetric.scrollingAndDecelerationMetric`,
/// and `XCTOSSignpostMetric.navigationTransitionMetric`.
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

    // MARK: - Reader -> Author Push & Interactive Swipe-Back Navigation Hitch Performance

    @MainActor
    func testReaderToAuthorPushAndInteractiveSwipeBackPerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "reader_bilingual"]
        app.launch()

        let authorHeaderButton = resolveReaderAuthorHeaderButton(in: app)
        XCTAssertTrue(
            authorHeaderButton.waitForExistence(timeout: 8),
            "Reader author header button must exist before measuring Reader -> Author navigation transitions."
        )

        let authorDetailMarker = resolveAuthorDetailMarker(in: app)
        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(metrics: [XCTOSSignpostMetric.navigationTransitionMetric], options: options) {
            MainActor.assumeIsolated {
                XCTAssertTrue(
                    authorHeaderButton.waitForExistence(timeout: 8),
                    "Reader author header button must be visible at the start of each navigation transition iteration."
                )
                authorHeaderButton.tap()

                XCTAssertTrue(
                    authorDetailMarker.waitForExistence(timeout: 8),
                    "AuthorDetailView must appear after tapping the Reader author header button."
                )
                waitForElementToBeHittable(authorDetailMarker, timeout: 4)

                performLeftEdgeInteractiveSwipeBack(in: app)
                if waitForElementToDisappear(authorDetailMarker, timeout: 4) != .completed {
                    performLeftEdgeInteractiveSwipeBack(in: app)
                    XCTAssertEqual(
                        waitForElementToDisappear(authorDetailMarker, timeout: 6),
                        .completed,
                        "AuthorDetailView must pop cleanly after interactive left-edge swipe-back."
                    )
                }
                XCTAssertTrue(
                    authorHeaderButton.waitForExistence(timeout: 8),
                    "ArticleReaderView must remain responsive and visible after interactive swipe-back."
                )
            }
        }
    }

    // MARK: - Queue -> Reader Push & Interactive Swipe-Back Navigation Hitch Performance

    @MainActor
    func testQueueToReaderPushAndInteractiveSwipeBackPerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()

        let scrollContainer = resolveScrollContainer(in: app)
        XCTAssertTrue(
            scrollContainer.waitForExistence(timeout: 8),
            "Queue scroll container must exist before measuring Queue -> Reader navigation transitions."
        )

        let firstArticleRow = resolveFirstQueueArticleButton(in: app, container: scrollContainer)
        XCTAssertTrue(
            firstArticleRow.waitForExistence(timeout: 8),
            "First Queue article row must exist before measuring Queue -> Reader navigation transitions."
        )

        let readerFolioButton = app.buttons["reader.toolbar.folio"].firstMatch
        let queueSegmentPicker = app.segmentedControls["queue.segment.picker"].firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(metrics: [XCTOSSignpostMetric.navigationTransitionMetric], options: options) {
            MainActor.assumeIsolated {
                XCTAssertTrue(
                    firstArticleRow.waitForExistence(timeout: 8),
                    "First Queue article row must be visible at the start of each navigation transition iteration."
                )
                waitForElementToBeHittable(firstArticleRow, timeout: 4)
                firstArticleRow.tap()

                XCTAssertTrue(
                    readerFolioButton.waitForExistence(timeout: 8),
                    "ArticleReaderView must appear after tapping the first Queue article row."
                )
                waitForElementToBeHittable(readerFolioButton, timeout: 4)

                performLeftEdgeInteractiveSwipeBack(in: app)
                if waitForElementToDisappear(readerFolioButton, timeout: 4) != .completed {
                    performLeftEdgeInteractiveSwipeBack(in: app)
                    XCTAssertEqual(
                        waitForElementToDisappear(readerFolioButton, timeout: 6),
                        .completed,
                        "ArticleReaderView must pop cleanly after interactive left-edge swipe-back."
                    )
                }
                let queueReturned = queueSegmentPicker.waitForExistence(timeout: 8)
                    || firstArticleRow.waitForExistence(timeout: 4)
                XCTAssertTrue(
                    queueReturned,
                    "QueueListView must be visible again after interactive swipe-back from ArticleReaderView."
                )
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

    @MainActor
    private func resolveReaderAuthorHeaderButton(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Author: ")
        ).firstMatch
    }

    @MainActor
    private func resolveAuthorDetailMarker(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(
            NSPredicate(format: "label == %@ OR label == %@ OR label == %@", "Author options", "Follow", "Following")
        ).firstMatch
    }

    @MainActor
    private func resolveFirstQueueArticleButton(
        in app: XCUIApplication,
        container: XCUIElement
    ) -> XCUIElement {
        let identifiedRow = app.buttons["queue.article.row"].firstMatch
        if identifiedRow.waitForExistence(timeout: 6) {
            return identifiedRow
        }
        let rowInContainer = container.buttons.matching(
            NSPredicate(
                format: "label CONTAINS[c] %@ AND NOT (label CONTAINS[c] %@) AND NOT (label CONTAINS[c] %@)",
                " min",
                "Set Up",
                "Dismiss"
            )
        ).firstMatch
        if rowInContainer.waitForExistence(timeout: 4) {
            return rowInContainer
        }
        return app.buttons.matching(
            NSPredicate(
                format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@",
                "Why Books",
                "Deep Attention",
                "river"
            )
        ).firstMatch
    }

    @MainActor
    private func performLeftEdgeInteractiveSwipeBack(in app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.55))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.55))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.0)
    }

    @MainActor
    @discardableResult
    private func waitForElementToBeHittable(
        _ element: XCUIElement,
        timeout: TimeInterval = 4
    ) -> XCTWaiter.Result {
        let predicate = NSPredicate(format: "exists == true AND hittable == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout)
    }

    @MainActor
    @discardableResult
    private func waitForElementToDisappear(
        _ element: XCUIElement,
        timeout: TimeInterval = 6
    ) -> XCTWaiter.Result {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout)
    }
}

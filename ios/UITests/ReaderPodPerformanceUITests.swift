import XCTest

/// P1-6 & Phase 1 Hitch Budgets: Automated cold-launch, scroll-deceleration, and
/// interactive navigation push/swipe-back hitch performance suite using
/// `XCTApplicationLaunchMetric`, `XCTOSSignpostMetric.scrollingAndDecelerationMetric`,
/// and `XCTOSSignpostMetric.navigationTransitionMetric`.
final class ReaderPodPerformanceUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        #if DEBUG || targetEnvironment(simulator)
        throw FixtureError("Release performance baselines require a Release build on approved physical hardware.")
        #else
        guard ProcessInfo.processInfo.environment["READERPOD_PERF_PREPARED"] == "1" else {
            throw FixtureError("Prepare and verify the approved release performance account/device before collecting metrics.")
        }
        #endif
    }

    // MARK: - Cold Launch Performance

    @MainActor
    func testApplicationColdLaunchPerformance() throws {
        let expected = try fixture("QUEUE_TITLE")
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTApplicationLaunchMetric()], options: options) {
            MainActor.assumeIsolated {
                let app = XCUIApplication()
                app.launch()
                XCTAssertEqual(app.state, .runningForeground)
                XCTAssertTrue(queuePicker(in: app).waitForExistence(timeout: 12))
                XCTAssertTrue(queueRow(in: app, title: expected).waitForExistence(timeout: 8),
                              "Measure a real prepared Queue, not onboarding or an empty fallback.")
            }
        }
    }

    // MARK: - Queue Scroll & Deceleration Hitch Performance

    @MainActor
    func testQueueScrollAndDecelerationPerformance() throws {
        let (app, row) = try preparedQueue()
        let scrollContainer = app.collectionViews.containing(.any, identifier: "queue.article.row").firstMatch
        try requireVisible(scrollContainer, "Queue list with rendered saved rows.")

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            MainActor.assumeIsolated {
                verifyScroll(scrollContainer, relativeTo: row)
            }
        }
    }

    // MARK: - Long-Form Reader Scroll & Deceleration Hitch Performance

    @MainActor
    func testReaderScrollAndDecelerationPerformance() throws {
        let (app, anchor) = try preparedReader()
        let scrollContainer = try readerScroll(in: app, anchor: anchor)

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            MainActor.assumeIsolated {
                verifyScroll(scrollContainer, relativeTo: anchor)
            }
        }
    }

    // MARK: - Reader -> Author Push & Interactive Swipe-Back Navigation Hitch Performance

    @MainActor
    func testReaderToAuthorPushAndInteractiveSwipeBackPerformance() throws {
        let (app, _) = try preparedReader()
        let author = try fixture("AUTHOR")
        let authorHeaderButton = app.buttons.matching(NSPredicate(format: "label == %@", "Author: " + author)).firstMatch
        XCTAssertTrue(
            authorHeaderButton.waitForExistence(timeout: 8),
            "Reader author header button must exist before measuring Reader -> Author navigation transitions."
        )

        let authorDetailMarker = app.buttons["Author options"].firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 5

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
                XCTAssertEqual(waitForElementToBeHittable(authorDetailMarker, timeout: 4), .completed)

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
        let (app, firstArticleRow) = try preparedQueue()
        let bodyMarker = try fixture("BODY")
        let readerFolioButton = app.buttons["reader.toolbar.folio"].firstMatch
        let queueSegmentPicker = queuePicker(in: app)
        let options = XCTMeasureOptions()
        options.iterationCount = 10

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
                XCTAssertEqual(waitForElementToBeHittable(readerFolioButton, timeout: 4), .completed)
                XCTAssertTrue(readerAnchor(in: app, text: bodyMarker).waitForExistence(timeout: 8),
                              "Navigation must land on the confirmed article body, not a missing-body fallback.")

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

    // MARK: - Following List Scroll & Memory/CPU/Storage Footprint (Issue #30)

    @MainActor
    func testFollowingListScrollAndResourcePerformance() throws {
        let (app, row) = try preparedFollowing()
        let scrollContainer = app.descendants(matching: .any)["subscriptions.scrollView"].firstMatch
        XCTAssertTrue(
            scrollContainer.waitForExistence(timeout: 8),
            "Following (SubscriptionsView) scroll container must exist before measuring scroll and resource metrics."
        )

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(
            metrics: [
                XCTOSSignpostMetric.scrollingAndDecelerationMetric,
                XCTMemoryMetric(application: app),
                XCTCPUMetric(application: app),
                XCTStorageMetric(application: app)
            ],
            options: options
        ) {
            MainActor.assumeIsolated {
                verifyScroll(scrollContainer, relativeTo: row)
            }
        }
    }

    // MARK: - Add Sources Vertical + Horizontal LazyHStack Carousel Performance (Issue #30)

    @MainActor
    func testDiscoverWritersCarouselScrollAndResourcePerformance() throws {
        let app = try preparedInbox()
        let add = app.buttons["inbox.toolbar.addSourcesButton"].firstMatch
        try requireVisible(add, "Open Add Sources from Inbox.")
        add.tap()
        let verticalContainer = app.descendants(matching: .any)["addSources.feedsAndWritersContent"].firstMatch
        try requireVisible(verticalContainer, "The actual Add Sources list must be available.")
        let firstWriter = NSPredicate(format: "identifier BEGINSWITH %@", "addSources.writerCard.")
        let primaryCarousel = verticalContainer.scrollViews.containing(firstWriter).firstMatch
        try requireVisible(primaryCarousel, "A populated shipped writer carousel is required; no substitute scroll view.")
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(
            metrics: [
                XCTOSSignpostMetric.scrollingAndDecelerationMetric,
                XCTMemoryMetric(application: app),
                XCTCPUMetric(application: app)
            ],
            options: options
        ) {
            MainActor.assumeIsolated {
                XCTAssertTrue(primaryCarousel.isHittable)
                let card = primaryCarousel.descendants(matching: .any).matching(firstWriter).firstMatch
                XCTAssertTrue(card.exists)
                let before = card.frame.minX
                primaryCarousel.swipeLeft(velocity: .fast)
                XCTAssertTrue(!card.exists || abs(card.frame.minX - before) > 12,
                              "The horizontal carousel must actually move.")
                primaryCarousel.swipeRight(velocity: .fast)
                verticalContainer.swipeUp(velocity: .fast)
                verticalContainer.swipeDown(velocity: .fast)
            }
        }
    }

    // MARK: - Following -> FeedDetail Push & Interactive Swipe-Back Performance (Issue #30)

    @MainActor
    func testFollowingToFeedDetailNavigationPerformance() throws {
        let (app, firstFeedRow) = try preparedFollowing()
        XCTAssertTrue(
            firstFeedRow.waitForExistence(timeout: 8),
            "First Following feed row must exist before measuring Following -> FeedDetail navigation."
        )

        let feedDetailMarker = app.buttons["feed.detail.followButton"].firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(
            metrics: [
                XCTOSSignpostMetric.navigationTransitionMetric,
                XCTMemoryMetric(application: app)
            ],
            options: options
        ) {
            MainActor.assumeIsolated {
                XCTAssertTrue(
                    firstFeedRow.waitForExistence(timeout: 8),
                    "First Following feed row must be visible at the start of each navigation iteration."
                )
                firstFeedRow.tap()

                XCTAssertTrue(
                    feedDetailMarker.waitForExistence(timeout: 8),
                    "FeedDetailView must appear after tapping a Following feed row."
                )
                _ = waitForElementToBeHittable(feedDetailMarker, timeout: 4)

                performLeftEdgeInteractiveSwipeBack(in: app)
                if waitForElementToDisappear(feedDetailMarker, timeout: 4) != .completed {
                    performLeftEdgeInteractiveSwipeBack(in: app)
                    XCTAssertEqual(
                        waitForElementToDisappear(feedDetailMarker, timeout: 6),
                        .completed,
                        "FeedDetailView must pop cleanly after interactive left-edge swipe-back."
                    )
                }
                XCTAssertTrue(
                    firstFeedRow.waitForExistence(timeout: 8),
                    "SubscriptionsView must remain responsive and visible after swipe-back."
                )
            }
        }
    }

    // MARK: - Long-Form Reader Memory, CPU & Disk Storage Footprint (Issue #30)

    @MainActor
    func testReaderMemoryCPUAndStorageFootprintPerformance() throws {
        let (app, anchor) = try preparedReader()
        let scrollContainer = try readerScroll(in: app, anchor: anchor)

        let options = XCTMeasureOptions()
        options.iterationCount = 5

        measure(
            metrics: [
                XCTMemoryMetric(application: app),
                XCTCPUMetric(application: app),
                XCTStorageMetric(application: app)
            ],
            options: options
        ) {
            MainActor.assumeIsolated {
                verifyScroll(scrollContainer, relativeTo: anchor)
            }
        }
    }

    // MARK: - Helpers

    private struct FixtureError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func fixture(_ name: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment["READERPOD_PERF_" + name],
              !value.isEmpty else {
            throw FixtureError("Missing prepared performance fixture field: " + name)
        }
        return value
    }

    @MainActor
    private func requireVisible(_ element: XCUIElement, _ description: String) throws {
        guard element.waitForExistence(timeout: 12), element.isHittable else {
            throw FixtureError(description)
        }
    }

    @MainActor
    private func tabOrSidebar(_ title: String, in app: XCUIApplication) throws {
        let tab = app.tabBars.buttons[title].firstMatch
        if tab.exists && tab.isHittable {
            tab.tap()
        } else {
            let sidebar = app.buttons[title].firstMatch
            try requireVisible(sidebar, "Needed native tab or iPad destination: " + title)
            sidebar.tap()
        }
    }

    @MainActor
    private func queuePicker(in app: XCUIApplication) -> XCUIElement {
        app.segmentedControls["queue.segment.picker"].firstMatch
    }

    @MainActor
    private func queueRow(in app: XCUIApplication, title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "queue.article.row").matching(
            NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    @MainActor
    private func preparedQueue() throws -> (XCUIApplication, XCUIElement) {
        let title = try fixture("QUEUE_TITLE")
        let app = XCUIApplication()
        app.launch()
        if !queuePicker(in: app).exists {
            try tabOrSidebar("Queue", in: app)
        }
        try requireVisible(queuePicker(in: app), "Expected Queue after ordinary navigation.")
        let row = queueRow(in: app, title: title)
        try requireVisible(row, "Required prepared saved article must be visible in the real Queue.")
        return (app, row)
    }

    @MainActor
    private func preparedInbox() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launch()
        if !app.buttons["inbox.toolbar.followingButton"].firstMatch.exists {
            try tabOrSidebar("Inbox", in: app)
        }
        try requireVisible(app.buttons["inbox.toolbar.followingButton"].firstMatch, "Expected ordinary Inbox.")
        return app
    }

    @MainActor
    private func preparedFollowing() throws -> (XCUIApplication, XCUIElement) {
        let title = try fixture("FEED")
        let app = try preparedInbox()
        app.buttons["inbox.toolbar.followingButton"].tap()
        let list = app.descendants(matching: .any)["subscriptions.scrollView"].firstMatch
        try requireVisible(list, "The Following list must be available before measurement.")
        let row = list.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "subscriptions.row.", title)).firstMatch
        try requireVisible(row, "Use a prepared, real followable feed, not a random account's first row.")
        return (app, row)
    }

    @MainActor
    private func readerAnchor(in app: XCUIApplication, text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    @MainActor
    private func preparedReader() throws -> (XCUIApplication, XCUIElement) {
        let (app, row) = try preparedQueue()
        row.tap()
        try requireVisible(app.buttons["reader.toolbar.folio"].firstMatch, "Expected the native reader.")
        let body = try readerAnchor(in: app, text: fixture("BODY"))
        try requireVisible(body, "The prepared long document body must be present.")
        let mode = app.buttons["reader.readingMode"].firstMatch
        try requireVisible(mode, "The actual reader mode must be known before measurement.")
        switch try fixture("READER_MODE") {
        case "original":
            guard mode.value as? String == "Original" else {
                throw FixtureError("Expected the prepared Original mode.")
            }
        case "bilingual":
            guard mode.value as? String == "Bilingual" else {
                throw FixtureError("Expected the prepared Bilingual mode without starting a model.")
            }
            // Sample already-cached bilingual content selected in normal app settings.
            // This harness never taps Translate or contacts a paid provider.
            try requireVisible(readerAnchor(in: app, text: fixture("TRANSLATED_BODY")),
                               "No verified, already displayed bilingual text; do not run translation to warm this benchmark.")
        default:
            throw FixtureError("Set fixture reader mode to original or bilingual.")
        }
        return (app, body)
    }

    @MainActor
    private func readerScroll(in app: XCUIApplication, anchor: XCUIElement) throws -> XCUIElement {
        let body = NSPredicate(format: "label CONTAINS %@", anchor.label)
        let scroll = app.scrollViews.containing(body).firstMatch
        try requireVisible(scroll, "A scroll container holding the actual reader body must be visible.")
        return scroll
    }

    @MainActor
    private func verifyScroll(_ scroll: XCUIElement, relativeTo anchor: XCUIElement) {
        XCTAssertTrue(anchor.isHittable, "Required seeded visible text/row before each iteration.")
        let before = anchor.frame.minY
        scroll.swipeUp(velocity: .fast)
        XCTAssertTrue(!anchor.exists || !anchor.isHittable || abs(anchor.frame.minY - before) > 12,
                      "Measure an actual scroll, not an empty list.")
        scroll.swipeDown(velocity: .fast)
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

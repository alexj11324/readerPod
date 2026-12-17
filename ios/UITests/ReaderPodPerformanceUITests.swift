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

    private enum ReaderBenchmarkGesture: String { case slow, fast }
    private enum ReaderBenchmarkMode: String { case original, bilingual }

    @MainActor
    func testReaderScrollAndDecelerationPerformance() throws {
        // The Release app ignores DEBUG acceptance routes.
        let environment = ProcessInfo.processInfo.environment
        guard let title = environment["READERPOD_PERF_QUEUE_TITLE"], !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let bodyMarker = environment["READERPOD_PERF_BODY"], !bodyMarker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let revealedMarker = environment["READERPOD_PERF_REVEALED_BODY"],
              !revealedMarker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !revealedMarker.contains(bodyMarker), !bodyMarker.contains(revealedMarker) else {
            XCTFail("Provision distinct starting and below-fold prose markers for the synthetic Release Reader fixture.")
            return
        }

        guard let gestureName = environment["READERPOD_PERF_GESTURE"],
              let gesture = ReaderBenchmarkGesture(rawValue: gestureName) else {
            XCTFail("Select an explicit slow or fast Reader gesture before launch.")
            return
        }

        guard let modeName = environment["READERPOD_PERF_MODE"],
              let mode = ReaderBenchmarkMode(rawValue: modeName),
              let translatedMarker = environment["READERPOD_PERF_TRANSLATED_BODY"],
              !translatedMarker.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !translatedMarker.contains(bodyMarker), !bodyMarker.contains(translatedMarker),
              !translatedMarker.contains(revealedMarker), !revealedMarker.contains(translatedMarker) else {
            XCTFail("Specify the actual reading mode and distinct adjacent translated prose sentinel.")
            return
        }

        let app = XCUIApplication()
        app.launch()
        let queuePicker = app.segmentedControls["queue.segment.picker"].firstMatch
        if !queuePicker.exists {
            let queue = app.tabBars.buttons["Queue"].firstMatch
            guard queue.waitForExistence(timeout: 8), queue.isHittable else {
                XCTFail("Expected the regular signed-in Queue.")
                return
            }
            queue.tap()
        }
        XCTAssertTrue(queuePicker.waitForExistence(timeout: 8), "Expected the regular signed-in Queue.")
        let rows = app.descendants(matching: .any).matching(identifier: "queue.article.row").matching(
            NSPredicate(format: "label CONTAINS %@", title)
        )
        guard rows.firstMatch.waitForExistence(timeout: 8), rows.count == 1, rows.firstMatch.isHittable else {
            XCTFail("Expected one hittable synthetic article in Queue.")
            return
        }
        rows.firstMatch.tap()

        let readers = app.scrollViews.matching(identifier: "reader.article.scroll")
        let reader = readers.firstMatch
        guard reader.waitForExistence(timeout: 8), readers.count == 1, reader.isHittable else {
            XCTFail("Expected the actual Reader article scroll surface.")
            return
        }
        func readerMarkers(for marker: String) -> (XCUIElement, XCUIElement) {
            let prose = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", marker, marker)
            return (reader.staticTexts.matching(prose).firstMatch, reader.textViews.matching(prose).firstMatch)
        }
        let (staticMarker, textMarker) = readerMarkers(for: bodyMarker)
        let (belowStaticMarker, belowTextMarker) = readerMarkers(for: revealedMarker)
        let (translatedStaticMarker, translatedTextMarker) = readerMarkers(for: translatedMarker)
        let window = app.frame
        let viewport = reader.frame.intersection(window.insetBy(dx: 4, dy: 88))
        guard !viewport.isNull, !viewport.isInfinite, !viewport.isEmpty,
              viewport.width >= 80, viewport.height >= 120 else {
            XCTFail("Expected a finite Reader viewport.")
            return
        }
        func visibleFrame(_ marker: XCUIElement) -> CGRect? {
            guard marker.exists else { return nil }
            let frame = marker.frame
            guard !frame.isNull, !frame.isInfinite, !frame.isEmpty else { return nil }
            let visible = viewport.intersection(frame)
            guard !visible.isNull, visible.width >= min(frame.width, 64),
                  visible.height >= min(frame.height, 24) else { return nil }
            return frame
        }
        let marker: XCUIElement
        if staticMarker.waitForExistence(timeout: 4), visibleFrame(staticMarker) != nil {
            marker = staticMarker
        } else if textMarker.waitForExistence(timeout: 4), visibleFrame(textMarker) != nil {
            marker = textMarker
        } else {
            XCTFail("Expected the rendered synthetic article text before measuring.")
            return
        }
        guard let initial = visibleFrame(marker),
              visibleFrame(belowStaticMarker) == nil, visibleFrame(belowTextMarker) == nil else {
            XCTFail("Expected visible starting prose and a separate marker below the Reader viewport.")
            return
        }

        let translationIsVisible = visibleFrame(translatedStaticMarker) != nil
            || visibleFrame(translatedTextMarker) != nil
        guard translationIsVisible == (mode == .bilingual) else {
            XCTFail("Rendered Reader prose does not match the declared Original/Bilingual fixture.")
            return
        }

        @MainActor func scrollReader(up: Bool) {
            switch gesture {
            case .fast:
                if up { reader.swipeUp(velocity: .fast) } else { reader.swipeDown(velocity: .fast) }
            case .slow:
                // The two endpoints stay inside the proven Reader viewport.
                // This drives the finger-down phase, not a custom scroll jump.
                let offset = viewport.height * 0.22
                let startY = viewport.midY + (up ? offset : -offset)
                let endY = viewport.midY + (up ? -offset : offset)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                let x = viewport.midX - window.minX
                let originPoint = origin.withOffset(CGVector(dx: x, dy: startY - window.minY))
                let destination = origin.withOffset(CGVector(dx: x, dy: endY - window.minY))
                originPoint.press(forDuration: 0.05, thenDragTo: destination,
                                  withVelocity: .slow, thenHoldForDuration: 0.08)
            }
        }

        // Selectable prose need not have a native tap target. Establish its
        // actual movement before recording hitch metrics, not inside them.
        scrollReader(up: true)
        let displaced = visibleFrame(marker).map { initial.midY - $0.midY > 24 } ?? false
        if !displaced {
            let revealed = (belowStaticMarker.waitForExistence(timeout: 2) && visibleFrame(belowStaticMarker) != nil)
                || (belowTextMarker.waitForExistence(timeout: 2) && visibleFrame(belowTextMarker) != nil)
            guard revealed else {
                XCTFail("No displaced starting prose or newly visible below-fold prose after the Reader gesture.")
                return
            }
        }
        guard reader.exists, reader.isHittable else {
            XCTFail("The article Reader left the foreground during the gesture.")
            return
        }
        scrollReader(up: false)
        func isAtMeasurementStart() -> Bool {
            guard reader.exists, reader.isHittable, let start = visibleFrame(marker),
                  abs(start.midY - initial.midY) <= 12,
                  visibleFrame(belowStaticMarker) == nil, visibleFrame(belowTextMarker) == nil else {
                return false
            }
            let translated = visibleFrame(translatedStaticMarker) != nil
                || visibleFrame(translatedTextMarker) != nil
            return translated == (mode == .bilingual)
        }
        guard marker.waitForExistence(timeout: 8), isAtMeasurementStart() else {
            XCTFail("The synthetic fixture could not return to the same section and mode.")
            return
        }

        let options = XCTMeasureOptions()
        options.iterationCount = 5
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        var fixtureRemainedValid = true

        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric], options: options) {
            MainActor.assumeIsolated {
                let canMeasure = fixtureRemainedValid && isAtMeasurementStart()
                fixtureRemainedValid = canMeasure
                startMeasuring()
                if canMeasure {
                    scrollReader(up: true)
                    scrollReader(up: false)
                }
                stopMeasuring()
            }
        }
        XCTAssertTrue(fixtureRemainedValid,
                      "Reader start position or rendered mode drifted; discard this performance result.")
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

    // MARK: - Following List Scroll & Memory/CPU/Storage Footprint (Issue #30)

    @MainActor
    func testFollowingListScrollAndResourcePerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "subscriptions"]
        app.launch()

        let scrollContainer = resolveIdentifiedScrollContainer(
            in: app,
            identifier: "subscriptions.scrollView"
        )
        XCTAssertTrue(
            scrollContainer.waitForExistence(timeout: 8),
            "Following (SubscriptionsView) scroll container must exist before measuring scroll and resource metrics."
        )

        let options = XCTMeasureOptions()
        options.iterationCount = 3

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
                scrollContainer.swipeUp(velocity: .fast)
                scrollContainer.swipeDown(velocity: .fast)
            }
        }
    }

    // MARK: - Add Feeds & Writers Vertical + Horizontal LazyHStack Carousel Performance (Issue #30)

    @MainActor
    func testDiscoverWritersCarouselScrollAndResourcePerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "discover_writers"]
        app.launch()

        let verticalContainer = resolveIdentifiedScrollContainer(
            in: app,
            identifier: "discover.writers.scrollView"
        )
        XCTAssertTrue(
            verticalContainer.waitForExistence(timeout: 8),
            "Discover Writers vertical scroll container must exist before measuring carousel hitches."
        )

        let primaryCarousel = resolveDiscoverWritersCarousel(
            in: app,
            verticalContainer: verticalContainer
        )
        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(
            metrics: [
                XCTOSSignpostMetric.scrollingAndDecelerationMetric,
                XCTMemoryMetric(application: app),
                XCTCPUMetric(application: app)
            ],
            options: options
        ) {
            MainActor.assumeIsolated {
                if primaryCarousel.exists {
                    primaryCarousel.swipeLeft(velocity: .fast)
                    primaryCarousel.swipeRight(velocity: .fast)
                }
                verticalContainer.swipeUp(velocity: .fast)
                verticalContainer.swipeDown(velocity: .fast)
            }
        }
    }

    // MARK: - Following -> FeedDetail Push & Interactive Swipe-Back Performance (Issue #30)

    @MainActor
    func testFollowingToFeedDetailNavigationPerformance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "subscriptions"]
        app.launch()

        let firstFeedRow = resolveFirstFollowingRowButton(in: app)
        XCTAssertTrue(
            firstFeedRow.waitForExistence(timeout: 8),
            "First Following feed row must exist before measuring Following -> FeedDetail navigation."
        )

        let feedDetailMarker = app.buttons["feed.detail.followButton"].firstMatch
        let options = XCTMeasureOptions()
        options.iterationCount = 3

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
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "reader_bilingual"]
        app.launch()

        let scrollContainer = resolveScrollContainer(in: app)
        XCTAssertTrue(
            scrollContainer.waitForExistence(timeout: 8),
            "Reader scroll container must exist before measuring memory, CPU, and storage metrics."
        )

        let options = XCTMeasureOptions()
        options.iterationCount = 3

        measure(
            metrics: [
                XCTMemoryMetric(application: app),
                XCTCPUMetric(application: app),
                XCTStorageMetric(application: app)
            ],
            options: options
        ) {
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

    @MainActor
    private func resolveIdentifiedScrollContainer(
        in app: XCUIApplication,
        identifier: String
    ) -> XCUIElement {
        let identified = app.scrollViews[identifier].firstMatch
        if identified.waitForExistence(timeout: 4) {
            return identified
        }
        return resolveScrollContainer(in: app)
    }

    @MainActor
    private func resolveDiscoverWritersCarousel(
        in app: XCUIApplication,
        verticalContainer: XCUIElement
    ) -> XCUIElement {
        let popularCarousel = app.scrollViews["discover.writers.carousel.Popular on ReaderPod"].firstMatch
        if popularCarousel.waitForExistence(timeout: 3) {
            return popularCarousel
        }
        return verticalContainer.scrollViews.firstMatch
    }

    @MainActor
    private func resolveFirstFollowingRowButton(in app: XCUIApplication) -> XCUIElement {
        let identified = app.buttons["subscriptions.row.sub-1"].firstMatch
        if identified.waitForExistence(timeout: 4) {
            return identified
        }
        return app.buttons.matching(
            NSPredicate(
                format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@ OR label CONTAINS[c] %@",
                "Simon Willison",
                "Stratechery",
                "Quanta"
            )
        ).firstMatch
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

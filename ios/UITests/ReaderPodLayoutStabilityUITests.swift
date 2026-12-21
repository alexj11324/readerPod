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

        let scrollView = resolveReaderScrollContainer(in: app)
        XCTAssertTrue(scrollView.waitForExistence(timeout: 6), "Reader scroll container must exist.")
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

    /// Guard 4 (Post-Incident Permanent Regression Gate for PR #806):
    /// Reproduces "Exit -> Reopen -> First Swipe Jumps" on a 40-paragraph Bilingual article:
    /// 1. Open article, turn Bilingual ON, scroll deep mid-article, wait for idle flush.
    /// 2. Navigate Back to exit, reopen the exact same article.
    /// 3. Verify mid-article position & Bilingual mode restored (NOT snapped back to top `[P00]`).
    /// 4. Perform a controlled 100pt FIRST drag upward (scrolling down) and a 100pt SECOND drag
    ///    downward (scrolling up) with zero fling momentum; assert monotonic movement matching the
    ///    drag delta with zero violent jump.
    @MainActor
    func testReaderExitReopenAndFirstSwipeStability() throws {
        app.launchArguments = ["--acceptance-screen", "reader_continuity_reopen"]
        app.launch()
        waitForForeground()

        let openButton = app.buttons["continuity.openArticle"].firstMatch
        XCTAssertTrue(openButton.waitForExistence(timeout: 8), "Continuity harness open button must appear.")
        openButton.tap()

        let scrollView = resolveReaderScrollContainer(in: app)
        XCTAssertTrue(scrollView.waitForExistence(timeout: 8), "ArticleReaderView scroll container must appear.")
        XCTAssertTrue(
            app.textViews.firstMatch.waitForExistence(timeout: 8),
            "TextKit 2 prose paragraphs must render."
        )

        // Enable Bilingual mode so tall (~300pt) bilingual blocks populate above the viewport.
        let translateButton = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'Translate' OR label CONTAINS[c] 'Bilingual' OR identifier CONTAINS[c] 'translate'")
        ).firstMatch
        XCTAssertTrue(translateButton.waitForExistence(timeout: 6), "Translate button must exist.")
        translateButton.tap()

        let firstZh = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        XCTAssertTrue(firstZh.waitForExistence(timeout: 6), "Bilingual Chinese paragraph [Z00] must appear.")

        // Scroll deep into the middle of the 40-paragraph bilingual article (>= [P15], ~5,500pt below top)
        // using controlled `.default` swipes so we never hit the bottom overscroll next-article trigger.
        for _ in 0..<10 {
            scrollView.swipeUp(velocity: .default)
        }
        var scrollAttempts = 0
        while visibleContinuityParagraph(in: app, minIndex: 15) == nil && scrollAttempts < 8 {
            scrollView.swipeUp(velocity: .default)
            scrollAttempts += 1
        }

        // Wait deterministically (no sleep()) until a deep mid-article paragraph (>= P15) is visible.
        let midParagraphPredicate = NSPredicate { _, _ in
            self.visibleContinuityParagraph(in: self.app, minIndex: 15) != nil
        }
        let scrolledMidExpectation = XCTNSPredicateExpectation(predicate: midParagraphPredicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [scrolledMidExpectation], timeout: 10),
            .completed,
            "Failed to scroll to a deep mid-article paragraph (>= [P15])."
        )

        guard let midBeforeExit = visibleContinuityParagraph(in: app, minIndex: 15) else {
            XCTFail("Expected a visible deep mid-article paragraph before exiting.")
            return
        }

        // Navigate Back to exit ArticleReaderView (flushes reading progress & language mode).
        let backButton = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(backButton.waitForExistence(timeout: 5), "Navigation Back button must exist.")
        backButton.tap()
        XCTAssertTrue(openButton.waitForExistence(timeout: 6), "Must return to Queue harness after tapping Back.")

        // Reopen the EXACT SAME article.
        openButton.tap()
        let reopenedScrollView = resolveReaderScrollContainer(in: app)
        XCTAssertTrue(reopenedScrollView.waitForExistence(timeout: 8), "ArticleReaderView scroll container must appear on reopen.")

        // Verify deep mid-article paragraph restored cleanly (NOT snapped back to top [P00]) and Bilingual mode persisted.
        let restoredMidPredicate = NSPredicate { _, _ in
            self.visibleContinuityParagraph(in: self.app, minIndex: 10) != nil
        }
        let restoredExpectation = XCTNSPredicateExpectation(predicate: restoredMidPredicate, object: nil)
        XCTAssertEqual(
            XCTWaiter.wait(for: [restoredExpectation], timeout: 6),
            .completed,
            "Reopened article must restore deep mid-article reading position (expected >= [P10], was at [P\(midBeforeExit.index)] before exit)."
        )

        let p00 = app.textViews.matching(NSPredicate(format: "value CONTAINS '[P00]'")).firstMatch
        XCTAssertFalse(
            p00.exists && p00.frame.maxY > 40 && p00.frame.minY < app.frame.height - 40,
            "Reopened article snapped back to top [P00] instead of restoring mid-article position!"
        )

        let anyVisibleZh = app.textViews.allElementsBoundByIndex.contains { el in
            el.exists && el.frame.maxY > 60 && el.frame.minY < app.frame.height - 60
                && ((el.value as? String)?.contains("[Z") == true)
        }
        XCTAssertTrue(anyVisibleZh, "Persisted Bilingual mode must hydrate on Frame 0 upon reopen.")

        // Pick a well-centered visible English paragraph right after reopen to track across the FIRST swipe.
        guard let anchor = visibleContinuityParagraph(in: app, minIndex: 10, preferCentered: true) else {
            XCTFail("Expected a visible mid-article English paragraph anchor right after reopen.")
            return
        }
        let anchorPredicate = NSPredicate(format: "value CONTAINS %@", anchor.tag)
        let anchorElement = app.textViews.matching(anchorPredicate).firstMatch
        XCTAssertTrue(anchorElement.exists, "Anchor element \(anchor.tag) must exist.")

        let beforeY = anchorElement.frame.minY
        let expectedDragPt: CGFloat = 100
        let screenHeight = max(app.frame.height, 600)
        let dragFraction = expectedDragPt / screenHeight

        // FIRST SWIPE: Gentle 100pt upward drag (scrolls content UP / viewport DOWN) with hold-at-end (zero fling momentum).
        let upStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        let upEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65 - dragFraction))
        upStart.press(forDuration: 0.05, thenDragTo: upEnd, withVelocity: .slow, thenHoldForDuration: 0.15)

        XCTAssertTrue(anchorElement.exists, "Anchor \(anchor.tag) disappeared completely on a 100pt first swipe (violent jump!).")
        let afterFirstSwipeY = anchorElement.frame.minY
        let actualUpDelta = beforeY - afterFirstSwipeY

        // SECOND SWIPE: Gentle 100pt downward drag (scrolls content DOWN / viewport UP) with hold-at-end.
        let downStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let downEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45 + dragFraction))
        downStart.press(forDuration: 0.05, thenDragTo: downEnd, withVelocity: .slow, thenHoldForDuration: 0.15)

        XCTAssertTrue(anchorElement.exists, "Anchor \(anchor.tag) disappeared completely on a 100pt reverse swipe (violent jump!).")
        let afterSecondSwipeY = anchorElement.frame.minY
        let actualDownDelta = afterSecondSwipeY - afterFirstSwipeY

        let report = String(
            format: "Continuity anchor %@ (pre-exit [P%02d]): beforeY=%.1f, afterUpY=%.1f (upDelta=%.1f vs 100pt), afterDownY=%.1f (downDelta=%.1f vs 100pt)",
            anchor.tag, midBeforeExit.index, beforeY, afterFirstSwipeY, actualUpDelta, afterSecondSwipeY, actualDownDelta
        )
        let metricsAttachment = XCTAttachment(string: report)
        metricsAttachment.name = "reopen-first-swipe-metrics"
        metricsAttachment.lifetime = .keepAlways
        add(metricsAttachment)
        NSLog("[ReaderContinuityUITest] %@", report)

        XCTAssertGreaterThan(
            actualUpDelta,
            15,
            "First upward drag moved anchor backward or stalled! \(report)"
        )
        XCTAssertLessThanOrEqual(
            abs(actualUpDelta - expectedDragPt),
            90,
            "Violent jump detected on FIRST swipe after reopen! \(report)"
        )
        XCTAssertGreaterThan(
            actualDownDelta,
            15,
            "Second downward drag moved anchor backward or stalled! \(report)"
        )
        XCTAssertLessThanOrEqual(
            abs(actualDownDelta - expectedDragPt),
            90,
            "Violent jump detected on SECOND (reverse) swipe after reopen! \(report)"
        )

        attachScreenshot(named: "reader-exit-reopen-first-swipe")
    }

    @MainActor
    private func resolveReaderScrollContainer(in app: XCUIApplication) -> XCUIElement {
        let collectionView = app.collectionViews["reader.articleCollectionView"].firstMatch
        if collectionView.waitForExistence(timeout: 3) {
            return collectionView
        }
        let anyCollectionView = app.collectionViews.firstMatch
        if anyCollectionView.waitForExistence(timeout: 2) {
            return anyCollectionView
        }
        return app.scrollViews.firstMatch
    }

    @MainActor
    private func visibleContinuityParagraph(
        in app: XCUIApplication,
        minIndex: Int,
        preferCentered: Bool = false
    ) -> (index: Int, tag: String, minY: CGFloat)? {
        let screenH = app.frame.height
        let targetCenterY = screenH * 0.48
        let englishQuery = app.textViews.matching(NSPredicate(format: "value BEGINSWITH '[P'"))
        var best: (index: Int, tag: String, minY: CGFloat, score: CGFloat)?
        for el in englishQuery.allElementsBoundByIndex {
            let frame = el.frame
            guard frame.height > 20,
                  frame.midY >= 120,
                  frame.midY <= screenH - 120,
                  let text = el.value as? String,
                  text.hasPrefix("[P"),
                  text.count >= 5 else { continue }
            let idxStr = String(text.dropFirst(2).prefix(2))
            guard let idx = Int(idxStr), idx >= minIndex else { continue }
            let tag = String(format: "[P%02d]", idx)
            if !preferCentered {
                return (idx, tag, frame.minY)
            }
            let score = abs(frame.midY - targetCenterY)
            if let existing = best {
                if score < existing.score {
                    best = (idx, tag, frame.minY, score)
                }
            } else {
                best = (idx, tag, frame.minY, score)
            }
        }
        return best.map { ($0.index, $0.tag, $0.minY) }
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

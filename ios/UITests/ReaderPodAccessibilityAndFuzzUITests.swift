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
        waitForForeground()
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
        XCTAssertTrue(app.segmentedControls["queue.segment.picker"].waitForExistence(timeout: 6))

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testAccessibilityAudit_InboxTab() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        app.launch()
        waitForForeground()
        XCTAssertTrue(app.navigationBars["Feeds"].waitForExistence(timeout: 6))

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testAccessibilityAudit_DiscoverTab() throws {
        app.launchArguments = ["--acceptance-screen", "discover"]
        app.launch()
        waitForForeground()
        XCTAssertTrue(app.navigationBars["Discover"].waitForExistence(timeout: 6))

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testAccessibilityAudit_SearchTab() throws {
        app.launchArguments = ["--acceptance-screen", "search"]
        app.launch()
        waitForForeground()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 6))

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
        XCTAssertEqual(app.state, .runningForeground)
    }

    @MainActor
    func testDiscoverCardsKeepOneLabeledTargetAcrossCoverShapesAndScrolling() throws {
        let ratios: [Double?] = [2.4, 0.9, 1.1, 1.8, nil]
        let cards = ratios.enumerated().map { index, ratio -> [String: Any] in
            var card: [String: Any] = [
                "catalog_item_id": "report-\(index)", "article_id": "article-\(index)",
                "title": "Field report \(index)", "source_name": "Journal \(index)",
                "canonical_url": "https://journal-\(index).invalid/story",
                "source_domain": "journal-\(index).invalid", "reading_time_minutes": index
            ]
            if let ratio {
                card["cover_image_url"] = "https://artwork.invalid/cover-\(index).jpg"
                card["cover_image_aspect_ratio"] = ratio
            }
            return card
        }
        let feed = try JSONSerialization.data(withJSONObject: ["sections": [["section_key": "top_picks", "cards": cards]]])
        app.launchArguments = ["--acceptance-screen", "discover"]
        app.launchEnvironment["READERPOD_UI_DISCOVER_FEED"] = String(decoding: feed, as: UTF8.self)
        app.launch()
        XCTAssertTrue(app.buttons["discover.card.report-0"].waitForExistence(timeout: 8))

        for index in cards.indices {
            let matches = app.buttons.matching(identifier: "discover.card.report-\(index)")
            let card = matches.firstMatch
            for _ in 0..<4 {
                if card.exists && card.isHittable { break }
                app.swipeUp(velocity: .slow)
            }
            XCTAssertEqual(matches.count, 1)
            XCTAssertTrue(card.isHittable)
            XCTAssertTrue(card.label.contains("Field report \(index)"))
            XCTAssertTrue(card.label.contains("Journal \(index)"))
            XCTAssertGreaterThanOrEqual(card.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(card.frame.maxX, app.frame.maxX)

            let moreOptions = app.buttons.matching(identifier: "discover.card.moreOptions")
                .matching(NSPredicate(format: "label == %@", "More options for Field report \(index)"))
                .firstMatch
            if index == 1 || index == 2 {
                XCTAssertFalse(
                    moreOptions.exists,
                    "Compact 2-column gridTile cards omit the 44pt inline moreOptions button (actions live in contextMenu + VoiceOver custom actions)"
                )
            } else {
                XCTAssertTrue(
                    moreOptions.exists,
                    "wideFeature and editorialText cards retain the inline moreOptions button"
                )
            }
        }
        let first = app.buttons["discover.card.report-0"]
        for _ in 0..<5 {
            if first.exists && first.isHittable { break }
            app.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(first.isHittable)
        XCTAssertTrue(first.label.contains("Field report 0"))
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait])
        attachScreenshot(named: "discover_mixed_covers")
    }

    @MainActor
    func testDirectoryRowsSeparateFollowFromTheSpokenLinkAtAccessibilitySize() throws {
        let stub = try FeedDirectoryTestHTTPStub()
        defer { stub.stop() }
        stub.configure(app: app)
        app.launchArguments = [
            "--acceptance-screen", "add_sources", "-readerpod.feeds.discoveryShowAllLanguages.v1", "YES",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"
        ]
        app.launch()
        app.checkDirectoryRows(stacked: true)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        attachScreenshot(named: "directory_accessibility")
    }

    // MARK: - P2-4: Bounded Deterministic Stress Fuzz Explorer

    @MainActor
    func testBoundedNavigationStressFuzz() throws {
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()
        waitForForeground()
        XCTAssertTrue(app.segmentedControls["queue.segment.picker"].waitForExistence(timeout: 6))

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
                    let sidebarButton = app.buttons[targetTab].firstMatch
                    if sidebarButton.waitForExistence(timeout: 1), sidebarButton.isHittable {
                        sidebarButton.tap()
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

extension XCUIApplication {
    @MainActor
    func checkDirectoryRows(stacked: Bool) {
        for (id, title, host) in [
            ("stub-systems-weekly", "Systems Weekly", "systems-weekly.example.org"),
            ("stub-zh-engineering", "系统架构周刊", "zh-systems.example.cn")
        ] {
            let row = descendants(matching: .any)["addSources.directoryRow.\(id)"].firstMatch
            let follow = buttons["feedDirectory.followButton.\(id)"]
            XCTAssertTrue(row.waitForExistence(timeout: 6))
            XCTAssertTrue(follow.waitForExistence(timeout: 6))
            for _ in 0..<3 {
                if follow.isHittable { break }
                swipeUp(velocity: .slow)
            }
            XCTAssertTrue(follow.isHittable)
            XCTAssertEqual(follow.label, "Follow \(title)")
            XCTAssertGreaterThanOrEqual(follow.frame.height, 44)
            let links = row.children(matching: .button).matching(
                NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", title, host)
            )
            XCTAssertEqual(links.count, 1, "The name and domain must be one spoken link for \(id): \(row.debugDescription)")
            let link = links.firstMatch
            XCTAssertTrue(link.isHittable)
            if stacked {
                XCTAssertLessThanOrEqual(link.frame.maxY, follow.frame.minY)
            } else {
                XCTAssertLessThanOrEqual(link.frame.maxX, follow.frame.minX)
            }
        }
    }
}

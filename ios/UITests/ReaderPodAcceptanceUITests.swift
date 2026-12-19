import UIKit
import XCTest

final class ReaderPodAcceptanceUITests: XCTestCase {
    private var app: XCUIApplication!
    private var screenshotDirectoryURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("readerpod-acceptance-screenshots", isDirectory: true)
    }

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
    private func snap(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()

        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let dirURL = screenshotDirectoryURL
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: dirURL.appendingPathComponent("\(name).png"))
    }

    @MainActor
    @discardableResult
    private func waitForElementToDisappear(_ element: XCUIElement, timeout: TimeInterval = 5) -> XCTWaiter.Result {
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        return XCTWaiter.wait(for: [expectation], timeout: timeout)
    }

    @MainActor
    @discardableResult
    private func waitForForegroundReady(timeout: TimeInterval = 8) -> XCTWaiter.Result {
        let predicate = NSPredicate(format: "state == %d", XCUIApplication.State.runningForeground.rawValue)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: app as Any)
        return XCTWaiter.wait(for: [expectation], timeout: timeout)
    }

    // MARK: - Page 1: Save Link (Invalid URL -> Native Alert, Real URL -> Saved to Queue)

    @MainActor
    func testPage01_SaveLink_InvalidAlert_And_RealURL() throws {
        app.launchArguments = ["--acceptance-screen", "save_link"]
        app.launch()

        let saveAlert = app.alerts["Save a link to your Queue"]
        XCTAssertTrue(saveAlert.waitForExistence(timeout: 8), "Native Save Link alert should appear")

        let urlField = saveAlert.textFields.firstMatch
        XCTAssertTrue(urlField.waitForExistence(timeout: 5), "Save Link URL field should appear")
        urlField.tap()
        urlField.typeText("not-a-url")
        saveAlert.buttons["Save Link"].tap()

        let invalidAlert = app.alerts["Invalid Link"]
        XCTAssertTrue(invalidAlert.waitForExistence(timeout: 6), "Invalid URL should trigger native 'Invalid Link' alert")
        snap("p01_invalid_alert")
        let dismissInvalidBtn = invalidAlert.buttons["Edit Link"].exists
            ? invalidAlert.buttons["Edit Link"]
            : invalidAlert.buttons["OK"]
        dismissInvalidBtn.tap()
        waitForElementToDisappear(invalidAlert, timeout: 4)

        // Native Save Link alert re-opens with previous input preserved; clear and enter real URL
        XCTAssertTrue(saveAlert.waitForExistence(timeout: 5), "Save Link alert should reopen after dismissing Invalid Link")
        let retryField = saveAlert.textFields.firstMatch
        XCTAssertTrue(retryField.waitForExistence(timeout: 4), "Save Link URL field should reappear")
        retryField.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        let existingLength = (retryField.value as? String)?.count ?? 15
        retryField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: max(15, existingLength + 5)))
        retryField.typeText("https://paulgraham.com/read.html")
        snap("p01_valid_url_typed")

        saveAlert.buttons["Save Link"].tap()
        waitForElementToDisappear(saveAlert, timeout: 6)
        snap("p01_after_save")
    }

    // MARK: - Page 2: Queue Overflow -> Import Library & Save From Computer

    @MainActor
    func testPage02_Queue_ImportLibrary_And_DesktopSheet() throws {
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()
        waitForForegroundReady(timeout: 10)

        let moreBtn = app.buttons["More Queue options"].firstMatch
        let fallbackMore = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        let menuTrigger = moreBtn.waitForExistence(timeout: 10) ? moreBtn : fallbackMore
        XCTAssertTrue(menuTrigger.waitForExistence(timeout: 8), "Queue overflow menu button should exist")
        menuTrigger.tap()

        let importBtn = app.buttons["Import a library"].firstMatch
        let importVisible = importBtn.waitForExistence(timeout: 4)
        snap("p02_queue_menu")

        if importVisible {
            importBtn.tap()
            let importFileBtn = app.buttons["Import File"]
            XCTAssertTrue(importFileBtn.waitForExistence(timeout: 5), "Real Import File button should exist")
            snap("p02_import_sheet")
            XCTAssertFalse(app.buttons["Email Me Instructions"].exists, "Fake Email Me Instructions button must not exist")
            let doneBtn = app.buttons["Done"].firstMatch
            if doneBtn.exists {
                doneBtn.tap()
                waitForElementToDisappear(importFileBtn, timeout: 4)
            } else {
                app.swipeDown()
            }
        }
    }

    // MARK: - Page 3: Inbox -> Connect Gmail Honest Alert

    @MainActor
    func testPage03_Inbox_ConnectGmail_HonestAlert() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        app.launch()
        waitForForegroundReady(timeout: 6)

        let connectBtn = app.buttons["Connect Gmail"].firstMatch
        let hasConnectButton = connectBtn.waitForExistence(timeout: 5)
        snap("p03_inbox")

        if hasConnectButton {
            connectBtn.tap()
            let alert = app.alerts["Gmail Sync Coming Soon"]
            if !alert.waitForExistence(timeout: 4) {
                let innerConnect = app.buttons["Connect Gmail"].firstMatch
                if innerConnect.waitForExistence(timeout: 3) {
                    innerConnect.tap()
                }
            }
            XCTAssertTrue(alert.waitForExistence(timeout: 5), "Connect Gmail must show honest alert instead of fake progress")
            snap("p03_gmail_honest_alert")
            alert.buttons.firstMatch.tap()
            waitForElementToDisappear(alert, timeout: 4)
        }
    }

    // MARK: - Page 4: Discover -> Love It / Save Action

    @MainActor
    func testPage04_Discover_LoveAndSave() throws {
        app.launchArguments = ["--acceptance-screen", "discover"]
        app.launch()
        waitForForegroundReady(timeout: 6)

        let ellipsis = app.buttons.matching(identifier: "discover.card.moreOptions").firstMatch
        let hasEllipsis = ellipsis.waitForExistence(timeout: 5)
        snap("p04_discover")

        if hasEllipsis {
            ellipsis.tap()
            let loveBtn = app.buttons["Recommend More Like This"].firstMatch
            let hasLove = loveBtn.waitForExistence(timeout: 4)
            snap("p04_discover_menu")
            if hasLove {
                loveBtn.tap()
                waitForElementToDisappear(loveBtn, timeout: 4)
                snap("p04_discover_after_love")
            }
        }
    }

    // MARK: - Page 5: Search -> Real Query

    @MainActor
    func testPage05_Search_RealQuery() throws {
        app.launchArguments = ["--acceptance-screen", "search"]
        app.launch()

        let dock = app.buttons["readerpod.search.navigation"].firstMatch
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        let field = isPhone ? app.textFields["readerpod.search.field"].firstMatch : app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), "Search must be visible without a reveal gesture")
        if isPhone {
            XCTAssertTrue(dock.exists, "The layout includes a context button beside the search field")
            XCTAssertTrue(app.staticTexts["Content Types"].exists)
            XCTAssertTrue(app.buttons["Recents"].exists || app.staticTexts["Recents"].exists)
            XCTAssertGreaterThan(field.frame.midY, app.windows.firstMatch.frame.midY)
            XCTAssertEqual(field.frame.midY, dock.frame.midY, accuracy: 8)
            snap("p05_figma_search_home")
        }
        field.tap()
        field.typeText("river")

        let riverMatch = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'river'")).firstMatch
        XCTAssertTrue(riverMatch.waitForExistence(timeout: 6), "Search should return matching 'river' article")
        snap("p05_search_results")
    }

    // MARK: - Page 6: Reader -> Bilingual -> Audio Enhance Dialogue -> Folio

    @MainActor
    func testPage06_Reader_Bilingual_Audio_Folio() throws {
        app.launchArguments = ["--acceptance-screen", "reader_bilingual"]
        app.launch()

        let bilingualText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS '为什么书本并不奏效' OR label CONTAINS '河流'")
        ).firstMatch
        XCTAssertTrue(bilingualText.waitForExistence(timeout: 8), "Bilingual Chinese translation should render")
        snap("p06_reader_bilingual")

        // Tap Play -> Audio Mini Player -> Expand -> Enhance Dialogue
        let listenBtn = app.buttons["Listen to article"].firstMatch
        if listenBtn.waitForExistence(timeout: 4) {
            listenBtn.tap()
            let audioControl = app.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] 'Pause' OR label CONTAINS[c] 'Play' OR label CONTAINS[c] 'Audio'")
            ).firstMatch
            _ = audioControl.waitForExistence(timeout: 4)
            snap("p06_audio_mini")
        }

        // Open Folio and ask a question
        let moreMenu = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        let folioBtn = app.buttons["reader.toolbar.folio"].firstMatch
        let folioLabelBtn = app.buttons["Folio"].firstMatch
        if folioBtn.waitForExistence(timeout: 3) {
            folioBtn.tap()
        } else if folioLabelBtn.waitForExistence(timeout: 2) {
            folioLabelBtn.tap()
        } else if moreMenu.waitForExistence(timeout: 3) {
            moreMenu.tap()
            let folioMenu = app.buttons["Ask Folio"].firstMatch
            if folioMenu.waitForExistence(timeout: 3) { folioMenu.tap() }
        }

        let qBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'argument' OR label CONTAINS[c] 'ideas'")).firstMatch
        if qBtn.waitForExistence(timeout: 5) {
            qBtn.tap()
            let answerIndicator = app.staticTexts.matching(
                NSPredicate(format: "label.length > 40")
            ).firstMatch
            _ = answerIndicator.waitForExistence(timeout: 6)
            XCTAssertFalse(
                app.staticTexts["Broader Editorial & Technical Context"].exists,
                "Fake self-referencing external link must never appear"
            )
            snap("p06_folio_answer")
        }
    }

    // MARK: - Page 7: Profile -> Settings -> Dynamic StoreKit Paywall

    @MainActor
    func testPage07_Profile_And_DynamicPaywall() throws {
        app.launchArguments = ["--acceptance-screen", "profile"]
        app.launch()

        let viewPlans = app.buttons["profile.subscription.plans"].firstMatch
        XCTAssertTrue(viewPlans.waitForExistence(timeout: 6), "Plans remain available while verifying membership")
        XCTAssertEqual(viewPlans.label, "View Plans", "An unverified account must not be prompted to upgrade")
        snap("p07_profile")

        viewPlans.tap()
        let restorePurchases = app.buttons["paywall.restore_purchases"].firstMatch
        XCTAssertTrue(restorePurchases.waitForExistence(timeout: 6), "Unknown status must not block access to Restore Purchases")
        XCTAssertFalse(
            app.buttons["Check subscription status"].exists,
            "Primary paywall CTA must never degrade into a 'Check subscription status' button"
        )
        snap("p07_paywall")

        XCTAssertFalse(app.staticTexts["$7.49"].exists, "Hardcoded $7.49 must NEVER appear")
        XCTAssertFalse(app.staticTexts["$89.98 billed annually"].exists, "Hardcoded $89.98 must NEVER appear")

        let closeButton = app.buttons["paywall.close_button"].firstMatch
        XCTAssertTrue(closeButton.waitForExistence(timeout: 4), "Paywall close button must exist")
        XCTAssertTrue(closeButton.isHittable, "Paywall close button must be hittable on iOS 26/27")
        closeButton.tap()
        XCTAssertTrue(
            viewPlans.waitForExistence(timeout: 6),
            "Tapping paywall close button must dismiss the paywall back to Profile"
        )
    }

    @MainActor
    func testAddSources_MultiLanguage_And_Trending() throws {
        app.launchArguments = ["--acceptance-screen", "add_sources"]
        app.launch()

        let languageButton = app.buttons["add_sources.language_picker"].firstMatch
        XCTAssertTrue(languageButton.waitForExistence(timeout: 6), "Streamlined toolbar language filter button must appear in Add Sources")
        XCTAssertTrue(languageButton.isHittable, "Toolbar language filter button must be hittable")

        let popularChip = app.buttons["addSources.categoryChip.popular"].firstMatch
        XCTAssertTrue(popularChip.waitForExistence(timeout: 5), "Popular category chip must appear in Add Sources")
        XCTAssertTrue(popularChip.isSelected, "Popular category chip must be selected by default")
        let firstDirectoryFollow = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'feedDirectory.followButton.'")
        ).firstMatch
        XCTAssertTrue(firstDirectoryFollow.waitForExistence(timeout: 6), "Curated Popular feeds must appear directly below category chips")
        XCTAssertFalse(app.staticTexts["Trending Feeds"].exists, "Legacy 'Trending Feeds' header must not appear")
        XCTAssertFalse(app.staticTexts["Follow by Platform Handle"].exists, "Cluttered platform handle strip must not appear")
        XCTAssertFalse(app.staticTexts["Rank 1"].exists, "Fake rank badges must never appear in Add Sources")
        snap("add_sources_popular")

        languageButton.tap()
        let doneButton = app.buttons["feedLanguages.doneButton"].firstMatch
        XCTAssertTrue(doneButton.waitForExistence(timeout: 5), "Language picker sheet must present with Done action")
        snap("add_sources_languages")
        doneButton.tap()

        XCTAssertTrue(languageButton.waitForExistence(timeout: 5), "Language picker sheet must dismiss cleanly")
        try app.performAccessibilityAudit(for: .textClipped) { issue in
            // iOS 27's native UISearchBar placeholder reports a system-internal textClipped audit
            // on the SearchField itself; keep strict .textClipped enforcement on all app views.
            issue.element?.elementType == .searchField
        }
    }

    @MainActor
    func testFeedsEmptyState_ShowsTrending() throws {
        app.launchArguments = ["--acceptance-screen", "feeds_empty"]
        app.launch()

        let popularHeader = app.staticTexts["Popular"].firstMatch
        XCTAssertTrue(popularHeader.waitForExistence(timeout: 6), "Entitled empty Feeds must display Popular section")
        XCTAssertFalse(app.staticTexts["Trending"].exists, "Legacy 'Trending' header must not appear in Feeds empty state")
        XCTAssertFalse(app.staticTexts["Rank 1"].exists, "Fake rank badges must never appear in Feeds empty state")
        XCTAssertFalse(app.buttons["inbox.toolbar.followingButton"].exists, "Empty Feeds must hide dead Following toolbar button")
        XCTAssertFalse(app.buttons["inbox.toolbar.moreButton"].exists, "Empty Feeds must hide disabled More toolbar button")

        let languageTrigger = app.buttons["feeds.empty.trending.language_picker"].firstMatch
        XCTAssertTrue(languageTrigger.waitForExistence(timeout: 4), "Quiet language filter trigger must appear beside Popular")
        let seeAll = app.buttons["feeds.empty.trending.see_all"].firstMatch
        XCTAssertTrue(seeAll.waitForExistence(timeout: 6), "Entitled empty Feeds must display Popular See All action")
        snap("feeds_empty_popular")
        try app.performAccessibilityAudit(for: .textClipped)
    }
    /// At large type the checkout scrolls; it must not pin a screen-height footer
    /// over the product description or require users to guess clipped button text.
    @MainActor
    func testPaywallRenewalDisclosureAndRestoreAtAccessibilitySize() throws {
        app.launchArguments = [
            "--acceptance-screen", "paywall",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"
        ]
        app.launch()
        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 8))
        let restore = app.buttons["paywall.restore_purchases"]
        let disclosure = app.staticTexts["paywall.renewal_disclosure"]

        func reveal(_ element: XCUIElement) {
            for _ in 0..<12 {
                if element.exists, element.isHittable { return }
                scroll.swipeUp()
            }
        }
        reveal(disclosure)
        XCTAssertTrue(disclosure.isHittable)
        let axFootnote = UIFont.preferredFont(
            forTextStyle: .footnote,
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge)
        )
        XCTAssertGreaterThanOrEqual(
            disclosure.frame.height, floor(2 * axFootnote.lineHeight) - 1,
            "The renewal disclosure needs at least two lines of the actual AX3 footnote font"
        )
        snap("paywall_renewal_accessibility")
        reveal(restore)
        XCTAssertTrue(restore.isHittable)
        XCTAssertGreaterThanOrEqual(restore.frame.height, 44)
        try app.performAccessibilityAudit(for: .textClipped)
        snap("paywall_restore_accessibility")
    }

}

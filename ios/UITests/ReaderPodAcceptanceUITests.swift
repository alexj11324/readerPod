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

    // MARK: - Page 1: Save Link (invalid input stays editable; valid URL enters Queue)

    @MainActor
    func testPage01_SaveLink_InlineValidation_And_RealURL() throws {
        app.launchArguments = ["--acceptance-screen", "queue_share_setup", "--empty-queue"]
        app.launch()
        app.buttons["Enter or paste a link"].tap()
        let field = app.textFields["queue.saveLink.url"]
        let submit = app.buttons["queue.saveLink.submit"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        XCTAssertFalse(submit.isEnabled)
        field.tap()
        field.typeText("https://")
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        XCTAssertTrue(app.staticTexts["queue.saveLink.error"].waitForExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "https://")

        for (suffix, edited) in [("example", "https://example"), (".", "https://example.")] {
            field.tap()
            field.typeText(suffix)
            XCTAssertTrue(submit.isEnabled)
            XCTAssertFalse(app.staticTexts["queue.saveLink.error"].exists)
            submit.tap()
            XCTAssertTrue(app.staticTexts["queue.saveLink.error"].waitForExistence(timeout: 4))
            XCTAssertEqual(field.value as? String, edited)
            XCTAssertTrue(field.isHittable)
        }
        field.tap()
        field.typeText("org/readerpod-save")
        XCTAssertFalse(app.staticTexts["queue.saveLink.error"].exists)
        XCTAssertEqual(field.value as? String, "https://example.org/readerpod-save")
        XCTAssertTrue(submit.isEnabled)
        snap("05_candidate_entry_typed")
        submit.tap()
        XCTAssertEqual(waitForElementToDisappear(field), .completed)
        XCTAssertTrue(app.descendants(matching: .any)["queue.article.row"].firstMatch.waitForExistence(timeout: 6))
        try app.performAccessibilityAudit(for: .trait)
    }

    // MARK: - Page 2: Queue -> Import a Library

    @MainActor
    private func openQueueMenu(importEnabled: Bool) {
        app.launchArguments = ["--acceptance-screen", "queue_share_setup"]
        app.launchEnvironment["READERPOD_UI_QUEUE_IMPORT"] = String(importEnabled)
        app.launch()
        XCTAssertEqual(waitForForegroundReady(), .completed)

        let menu = app.buttons["More actions, sort, and filters"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(menu.wait(for: \.isHittable, toEqual: true, timeout: 5))
        menu.tap()
        XCTAssertTrue(app.buttons["Save Link"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["How to save from Safari"].exists)
    }

    @MainActor
    func testPage02_Queue_ImportLibraryWhenEnabled() throws {
        openQueueMenu(importEnabled: true)
        let action = app.buttons["Import"].firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5))
        snap("p02_queue_menu")
        action.tap()

        let chooseFile = app.buttons["Choose File"].firstMatch
        XCTAssertTrue(chooseFile.waitForExistence(timeout: 5))
        XCTAssertTrue(chooseFile.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(app.buttons["queue.import.supportedApps"].exists)
        XCTAssertFalse(app.buttons["Email Me Instructions"].exists)
        snap("p02_import_sheet")
        app.buttons["Done"].firstMatch.tap()
        XCTAssertEqual(waitForElementToDisappear(chooseFile), .completed)
    }

    @MainActor
    func testPage02_Queue_HidesImportWhenDisabled() throws {
        openQueueMenu(importEnabled: false)
        XCTAssertFalse(app.buttons["Import"].exists)
        XCTAssertFalse(app.buttons["Import a Library"].exists)
        snap("p02_queue_without_import")
    }

    @MainActor
    func testQueueShowsDismissibleSafariSavingHintWithoutShareAction() throws {
        app.launchArguments = [
            "--acceptance-screen", "queue_share_setup",
            "-readerpod.getStartedDismissed", "NO",
            "-readerpod.hasEnabledSaveFromPhone", "NO"
        ]
        app.launch()

        let hint = app.descendants(matching: .any)["queue.incomingSave.hint"].firstMatch
        XCTAssertTrue(hint.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["queue.shareSetup.open"].exists)
        XCTAssertFalse(app.buttons["queue.shareSetup.nativeSheet"].exists)
        XCTAssertTrue(hint.label.contains("In Safari, tap Share, then choose ReaderPod."))
        XCTAssertFalse(app.buttons["queue.incomingSave.hint"].exists)
        let dismiss = app.buttons["queue.incomingSave.dismiss"]
        XCTAssertGreaterThanOrEqual(dismiss.frame.width, 44)
        XCTAssertGreaterThanOrEqual(dismiss.frame.height, 44)
        snap("01_candidate_queue")

        let guide = app.buttons["queue.saveGuide.open"]
        XCTAssertTrue(guide.isHittable)
        guide.tap()
        let guideScreen = app.descendants(matching: .any)["queue.saveGuide.screen"].firstMatch
        XCTAssertTrue(guideScreen.waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Save from Any App"].exists)
        let illustration = app.descendants(matching: .any)["queue.saveGuide.illustration"].firstMatch
        XCTAssertTrue(illustration.exists)
        XCTAssertTrue(illustration.label.contains("ReaderPod"))
        XCTAssertFalse(app.buttons["Copy"].exists, "The pictured iOS actions are not controls")
        XCTAssertFalse(app.buttons["Add to Reading List"].exists, "The pictured iOS actions are not controls")
        XCTAssertTrue(app.buttons["queue.saveGuide.openShareMenu"].isHittable)
        snap("05_candidate_share_guide")
        let pinTab = app.buttons["Pin to Top"].firstMatch
        XCTAssertTrue(pinTab.isHittable)
        pinTab.tap()
        XCTAssertTrue(illustration.label.contains("Favorites"))
        snap("06_candidate_share_guide_pin")
        let close = app.buttons["queue.saveGuide.close"]
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertEqual(waitForElementToDisappear(guideScreen), .completed)

        dismiss.tap()
        XCTAssertEqual(waitForElementToDisappear(hint), .completed)
        XCTAssertTrue(app.descendants(matching: .any)["queue.article.row"].firstMatch.exists)
        snap("02_candidate_dismissed")

        let overflow = app.buttons["More actions, sort, and filters"]
        XCTAssertTrue(overflow.isHittable)
        overflow.tap()
        let help = app.buttons["How to save from Safari"].firstMatch
        XCTAssertTrue(help.waitForExistence(timeout: 5))
        help.tap()
        XCTAssertTrue(guideScreen.waitForExistence(timeout: 5))
    }

    @MainActor
    func testQueueEmptyExplainsIncomingSaveAndOffersRealPaste() throws {
        app.launchArguments = [
            "--acceptance-screen", "queue_share_setup", "--empty-queue",
            "-readerpod.getStartedDismissed", "NO",
            "-readerpod.hasEnabledSaveFromPhone", "NO"
        ]
        app.launch()

        XCTAssertTrue(app.staticTexts["No saved articles yet"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["In Safari, tap Share, then choose ReaderPod."].exists)
        XCTAssertFalse(app.buttons["queue.incomingSave.dismiss"].exists)
        XCTAssertTrue(app.buttons["queue.saveGuide.open"].exists)
        snap("03_candidate_empty")

        app.buttons["Enter or paste a link"].tap()
        let input = app.textFields["queue.saveLink.url"]
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertTrue(input.isHittable)
        let keyboard = app.keyboards.firstMatch
        let cancel = app.buttons["queue.saveLink.cancel"]
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Web address"].exists)
        XCTAssertTrue(cancel.isHittable)
        XCTAssertLessThan(cancel.frame.maxY, keyboard.frame.minY)
        snap("04_candidate_manual_entry")
        cancel.tap()
        XCTAssertEqual(waitForElementToDisappear(input), .completed)
        try app.performAccessibilityAudit(for: .textClipped)
    }

    // MARK: - Page 3: Feeds -> Newsletters without a verified forwarding address

    @MainActor
    func testPage03_Inbox_NewslettersRequiresAnAddressBeforeCopying() throws {
        let directory = try FeedDirectoryTestHTTPStub()
        defer { directory.stop() }
        directory.configure(app: app)
        app.launchArguments = ["--acceptance-screen", "inbox", "--empty-inbox"]
        app.launch()
        XCTAssertEqual(waitForForegroundReady(), .completed)

        let newsletters = app.buttons["inbox.emptyState.connectNewslettersButton"].firstMatch
        XCTAssertTrue(newsletters.waitForExistence(timeout: 8))
        XCTAssertTrue(newsletters.wait(for: \.isHittable, toEqual: true, timeout: 5))
        snap("p03_inbox")
        newsletters.tap()

        // The signed-out reader can see how to receive mail but cannot copy an invented address.
        let copy = app.buttons["addSources.newsletters.copyForwardingButton"].firstMatch
        XCTAssertTrue(copy.waitForExistence(timeout: 6))
        let signIn = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Sign in to get your personal"))
        XCTAssertTrue(signIn.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(copy.isEnabled)
        XCTAssertFalse(app.alerts["Gmail Sync Coming Soon"].exists)
        snap("p03_newsletters_sign_in")
    }

    // MARK: - Page 4: Discover -> Article menu -> Recommend More Like This

    @MainActor
    func testPage04_Discover_RecommendFromArticleMenu() throws {
        app.launchArguments = ["--acceptance-screen", "discover", "--hold-discover-feedback"]
        app.launchEnvironment["READERPOD_UI_DISCOVER_FEED"] = """
        {"sections":[{"section_key":"top_picks","cards":[{
          "catalog_item_id":"garden","article_id":"garden-article","title":"The Garden Almanac",
          "canonical_url":"https://reading.invalid/garden","source_domain":"reading.invalid",
          "source_name":"Reading","authors":["Anne Green"],"reading_time_minutes":4
        }]}]}
        """
        app.launch()
        XCTAssertEqual(waitForForegroundReady(), .completed)

        // Loading placeholders can also have a menu. Wait for the specific article.
        let menu = app.buttons.matching(identifier: "discover.card.moreOptions")
            .matching(NSPredicate(format: "label == %@", "More options for The Garden Almanac")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(menu.wait(for: \.isHittable, toEqual: true, timeout: 5))
        snap("p04_discover")
        menu.tap()

        let recommend = app.buttons["Recommend More Like This"].firstMatch
        XCTAssertTrue(recommend.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Save to Queue"].firstMatch.exists)
        let confirmation = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "We'll show more like this")
        ).firstMatch
        XCTAssertFalse(confirmation.exists)
        snap("p04_discover_menu")
        recommend.tap()

        XCTAssertTrue(confirmation.waitForExistence(timeout: 4))
        XCTAssertEqual(waitForElementToDisappear(recommend), .completed)
        snap("p04_discover_after_love")
        confirmation.tap()
        XCTAssertEqual(waitForElementToDisappear(confirmation), .completed)
    }

    // MARK: - Page 5: Search -> Real Query

    @MainActor
    func testPage05_Search_RealQuery() throws {
        // Populate the QA library explicitly; offline, empty installs must not invent results.
        app.launchArguments = ["--marketing-mode", "--acceptance-screen", "search"]
        app.launch()
        XCTAssertEqual(waitForForegroundReady(), .completed)

        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), "Native search must appear without a reveal gesture")
        if UIDevice.current.userInterfaceIdiom == .phone {
            let titles = ["All Library", "Favorites", "Highlights", "Archive"]
            let rows = titles.map { app.buttons[$0].firstMatch }
            XCTAssertTrue(rows.allSatisfy { $0.exists })
            if let firstRow = rows.first, let lastRow = rows.last {
                XCTAssertFalse(field.frame.isEmpty, "Native search field must have non-empty bounds")
                // iOS 18 / iOS 27+ place `.searchable(.navigationBarDrawer)` above the directory;
                // iOS 26 `Tab(..., role: .search)` places the native search field in the bottom chrome.
                let isAboveDirectory = field.frame.maxY <= firstRow.frame.minY + 1
                let isBelowDirectory = field.frame.minY >= lastRow.frame.maxY - 1
                XCTAssertTrue(
                    isAboveDirectory || isBelowDirectory,
                    "Native search field (\(field.frame)) must sit cleanly above or below directory rows (\(firstRow.frame.minY)...\(lastRow.frame.maxY))"
                )
            }
            for (above, below) in zip(rows, rows.dropFirst()) {
                XCTAssertLessThanOrEqual(above.frame.maxY, below.frame.minY + 1)
                XCTAssertEqual(above.frame.minX, below.frame.minX, accuracy: 1)
            }
            XCTAssertTrue(app.buttons["search.sources"].exists)
            XCTAssertTrue(
                app.tabBars.firstMatch.exists
                    && (app.tabBars.buttons["Search"].exists || app.tabBars.buttons["Queue"].exists),
                "Native TabView bar must remain present on Search tab"
            )
            snap("p05_native_search_directory")
        }
        XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
        field.tap()
        field.typeText("Why Books")

        // The audio player can expose the same title even on the empty search screen.
        // Match a result inside the list, including rows with a combined accessibility label.
        let match = app.collectionViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "Why Books Don't Work")).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 6), "A saved article should match its actual title")
        snap("p05_search_results")

        field.typeText("9")
        let empty = app.staticTexts["No Results"].firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 6), "Nothing in the fixture matches the extra digit")
        XCTAssertEqual(waitForElementToDisappear(match), .completed)
        XCTAssertEqual(field.value as? String, "Why Books9")

        field.typeText(XCUIKeyboardKey.delete.rawValue)
        XCTAssertTrue(match.waitForExistence(timeout: 6), "Correcting the query should restore the article")
        XCTAssertEqual(waitForElementToDisappear(empty), .completed)
        XCTAssertEqual(field.value as? String, "Why Books")
        match.tap()
        XCTAssertTrue(app.buttons["More reading options"].waitForExistence(timeout: 6), "The result should open the reader")
    }

    // MARK: - Page 6: Bilingual reader -> Folio and audio transcript

    @MainActor
    func testPage06_Reader_Bilingual_Audio_Folio() throws {
        app.launchArguments = ["--acceptance-screen", "reader_bilingual", "--local-bilingual-article"]
        app.launch()
        XCTAssertEqual(waitForForegroundReady(), .completed)

        let bilingualText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "把待读清单当作河流")
        ).firstMatch
        XCTAssertTrue(bilingualText.waitForExistence(timeout: 8))
        try app.assertSummaryStartsCollapsed()
        let ask = app.buttons["reader.toolbar.folio"].firstMatch
        XCTAssertTrue(ask.waitForExistence(timeout: 6))
        XCTAssertTrue(ask.wait(for: \.isHittable, toEqual: true, timeout: 5))
        snap("p06_reader_bilingual")
        ask.tap()

        // Opening the composer with no question must not start a paid request.
        let send = app.buttons["Send question"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 6))
        XCTAssertFalse(send.isEnabled)
        XCTAssertTrue(app.staticTexts["Ask Folio"].exists)
        XCTAssertFalse(app.staticTexts["Broader Editorial & Technical Context"].exists)
        snap("p06_folio_ready")
        app.buttons["Close"].firstMatch.tap()
        XCTAssertEqual(waitForElementToDisappear(send), .completed)

        let miniPlayer = app.buttons.matching(
            NSPredicate(format: "label BEGINSWITH %@", "Open audio player for Treat your to-read pile")
        ).firstMatch
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 6))
        miniPlayer.tap()
        let show = app.buttons["Show transcript"].firstMatch
        XCTAssertTrue(show.waitForExistence(timeout: 6))
        let passage = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@", "Most readers treat their list of saved articles")
        ).firstMatch
        XCTAssertFalse(passage.exists)
        show.tap()
        let hide = app.buttons["Hide transcript"].firstMatch
        XCTAssertTrue(hide.waitForExistence(timeout: 5))
        XCTAssertTrue(passage.waitForExistence(timeout: 5))
        snap("p06_audio_transcript")
        hide.tap()
        XCTAssertEqual(waitForElementToDisappear(passage), .completed)
        XCTAssertTrue(show.exists)
        app.buttons["Collapse audio player"].firstMatch.tap()
        XCTAssertEqual(waitForElementToDisappear(show), .completed)
        XCTAssertTrue(miniPlayer.waitForExistence(timeout: 5))

        // The signed-out reader can view saved text, but must not report playing cloud audio.
        let listen = app.buttons["reader.toolbar.listen"].firstMatch
        XCTAssertTrue(listen.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(listen.label, "Listen to article")
        XCTAssertEqual(listen.value as? String, "Paused")
        listen.tap()
        // Authentication is a real native action, not a generic playback error.
        let signInRequired = app.alerts["Sign In Required"].firstMatch
        XCTAssertTrue(signInRequired.waitForExistence(timeout: 6))
        XCTAssertEqual(signInRequired.staticTexts.matching(identifier: "Sign In Required").count, 2)
        let signIn = signInRequired.buttons["Sign In"]
        let cancel = signInRequired.buttons["Cancel"]
        XCTAssertTrue(signIn.isHittable)
        XCTAssertTrue(cancel.isHittable)
        XCTAssertFalse(signInRequired.buttons["Upgrade"].exists)
        XCTAssertFalse(signInRequired.buttons["Choose Standard Voice"].exists)
        XCTAssertFalse(app.buttons["paywall.close_button"].exists)
        snap("p06_signed_out_listen")
        cancel.tap()
        XCTAssertEqual(waitForElementToDisappear(signInRequired), .completed)
        XCTAssertTrue(listen.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(listen.label, "Listen to article")
        XCTAssertEqual(listen.value as? String, "Paused")
        // Denial keeps the same paused item but exposes its actual failure in
        // the mini-player's accessible label rather than the previous default.
        let deniedMiniPlayer = app.buttons[
            "Treat your to-read pile like a river, not a bucket. Sign In Required"
        ].firstMatch
        XCTAssertTrue(deniedMiniPlayer.exists)
        XCTAssertTrue(bilingualText.exists)
        XCTAssertFalse(app.buttons["paywall.close_button"].exists)
    }

    // MARK: - Page 7: Profile -> Settings -> Dynamic StoreKit Paywall

    @MainActor
    private func checkSignedOutRedemption() throws {
        let redeem = app.buttons["paywall_redeem_code_button"]
        XCTAssertTrue(redeem.wait(for: \.isHittable, toEqual: true, timeout: 5))
        redeem.tap()
        let alert = app.alerts["Sign In Required"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Sign in to your ReaderPod account before redeeming an offer code."].exists)
        XCTAssertTrue(alert.frame.contains(CGPoint(x: app.frame.midX, y: app.frame.midY)))
        snap("paywall_signed_out_redemption")
        try app.performAccessibilityAudit(for: .textClipped)
        alert.buttons["OK"].tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 5))
        XCTAssertEqual(redeem.label, "Redeem Code")
    }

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
        for tier in ["Plus", "Pro"] {
            let choice = app.buttons["paywall_tier_\(tier.lowercased())"]
            XCTAssertTrue(choice.isHittable)
            choice.tap()
            XCTAssertTrue(choice.wait(for: \.isSelected, toEqual: true, timeout: 4))
            XCTAssertTrue(app.staticTexts["Unlock ReaderPod \(tier)"].exists)
            XCTAssertTrue(restorePurchases.isHittable)
            XCTAssertTrue(app.staticTexts["paywall.renewal_disclosure"].isHittable)
            let vendors = NSPredicate(format: "label MATCHES[c] %@", ".*(Fish Audio|MiMo|OpenAI|Gemini|RevenueCat).*")
            XCTAssertFalse(app.staticTexts.matching(vendors).firstMatch.exists)
        }
        try checkSignedOutRedemption()
        XCTAssertTrue(app.buttons["paywall_redeem_code_button"].isHittable)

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
        let stub = try FeedDirectoryTestHTTPStub()
        defer { stub.stop() }
        stub.configure(app: app)
        app.launchArguments = ["--acceptance-screen", "add_sources", "-readerpod.feeds.discoveryShowAllLanguages.v1", "YES"]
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
        XCTAssertTrue(firstDirectoryFollow.waitForExistence(timeout: 6), "Live dynamic Popular feeds must appear directly below category chips")
        XCTAssertFalse(app.staticTexts["Trending Feeds"].exists, "Legacy 'Trending Feeds' header must not appear")
        XCTAssertFalse(app.staticTexts["Follow by Platform Handle"].exists, "Cluttered platform handle strip must not appear")
        XCTAssertFalse(app.staticTexts["Rank 1"].exists, "Fake rank badges must never appear in Add Sources")
        XCTAssertFalse(app.otherElements["addSources.starterPacks"].exists, "Starter Packs carousel must not appear in Add Sources")
        app.checkDirectoryRows(stacked: false)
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
    func testAddSources_OfflineColdStart_ShowsHonestUnavailableState() throws {
        app.launchEnvironment["READERPOD_TEST_DIRECTORY_OFFLINE"] = "1"
        app.launchEnvironment["READERPOD_TEST_DIRECTORY_CACHE_ISOLATION"] = UUID().uuidString
        app.launchArguments = ["--acceptance-screen", "add_sources"]
        app.launch()

        let retryButton = app.buttons["addSources.offline.retryButton"].firstMatch
        XCTAssertTrue(retryButton.waitForExistence(timeout: 6), "Cold-start offline Add Sources must show an honest ContentUnavailableView with Try Again")
        let firstDirectoryFollow = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'feedDirectory.followButton.'")
        ).firstMatch
        XCTAssertFalse(firstDirectoryFollow.exists, "Cold-start offline must NEVER fabricate or load hardcoded static feeds")
        snap("add_sources_offline_cold_start")
        try app.performAccessibilityAudit(for: .textClipped) { issue in
            issue.element?.elementType == .searchField
        }
    }

    @MainActor
    func testFeedsEmptyState_ShowsTrending() throws {
        let stub = try FeedDirectoryTestHTTPStub()
        defer { stub.stop() }
        stub.configure(app: app)
        app.launchArguments = ["--acceptance-screen", "feeds_empty"]
        app.launch()

        let popularHeader = app.staticTexts["Popular"].firstMatch
        XCTAssertTrue(popularHeader.waitForExistence(timeout: 6), "Entitled empty Feeds must display Popular section")
        XCTAssertFalse(app.staticTexts["Trending"].exists, "Legacy 'Trending' header must not appear in Feeds empty state")
        XCTAssertFalse(app.staticTexts["Rank 1"].exists, "Fake rank badges must never appear in Feeds empty state")
        XCTAssertFalse(app.buttons["inbox.toolbar.followingButton"].exists, "Empty Feeds must hide dead Following toolbar button")
        XCTAssertFalse(app.buttons["inbox.toolbar.addSourcesButton"].exists, "Feeds toolbar must not show redundant + Add Sources button")
        XCTAssertFalse(app.buttons["inbox.toolbar.moreButton"].exists, "Empty Feeds must hide disabled More toolbar button")
        XCTAssertFalse(app.otherElements["feeds.empty.starterPacks"].exists, "Starter Packs carousel must not appear in Feeds empty state")

        XCTAssertFalse(
            app.buttons["feeds.empty.trending.language_picker"].exists,
            "Empty Feeds Popular header must stay clean without a cluttered inline language pill"
        )
        let seeAll = app.buttons["feeds.empty.trending.see_all"].firstMatch
        XCTAssertTrue(seeAll.waitForExistence(timeout: 6), "Entitled empty Feeds must display Popular See All action")
        let firstPopularFollow = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'feedDirectory.followButton.'")
        ).firstMatch
        XCTAssertTrue(firstPopularFollow.waitForExistence(timeout: 6), "Entitled empty Feeds must display live Popular rows from Edge")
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
        let redeem = app.buttons["paywall_redeem_code_button"]
        reveal(redeem)
        try checkSignedOutRedemption()
        // Returning from the system alert can restore the scroll view to its top.
        reveal(redeem)
        XCTAssertTrue(redeem.isHittable)
        let close = app.buttons["paywall.close_button"]
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(disclosure.waitForNonExistence(timeout: 5))
    }

}

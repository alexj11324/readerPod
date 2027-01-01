import UIKit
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
    func testAppleNewsPreviewOffersBothTheSharedStoryAndThePublisher() throws {
        try checkHandoff(screen: "reader_paywall_wsj_cta_light", expectsAppleNews: true)
    }

    @MainActor
    func testPublisherPreviewOffersOnlySafari() throws {
        try checkHandoff(screen: "reader_paywall_wsj_cta_safari", expectsAppleNews: false)
    }

    @MainActor
    private func checkHandoff(screen: String, expectsAppleNews: Bool) throws {
        app.launchArguments = ["--acceptance-screen", screen]
        app.launch()
        let news = app.buttons["reader.paywall.openAppleNews"]
        let publisher = app.buttons["reader.paywall.openPublisherWeb"]
        let safari = app.buttons["reader.paywall.openSafari"]
        let primary = expectsAppleNews ? news : safari
        XCTAssertTrue(primary.waitForExistence(timeout: 8))
        let last = expectsAppleNews ? publisher : safari
        for _ in 0..<3 {
            if last.exists && last.isHittable && app.frame.contains(last.frame) { break }
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(primary.isHittable)
        XCTAssertEqual(primary.label, expectsAppleNews ? "Open in Apple News" : "Open in Safari")
        XCTAssertTrue(app.frame.contains(primary.frame))
        XCTAssertGreaterThanOrEqual(primary.frame.height, 44)
        XCTAssertEqual(news.exists, expectsAppleNews)
        XCTAssertEqual(publisher.exists, expectsAppleNews)
        XCTAssertEqual(safari.exists, !expectsAppleNews)
        if expectsAppleNews {
            XCTAssertTrue(publisher.isHittable)
            XCTAssertTrue(app.frame.contains(publisher.frame))
            XCTAssertEqual(publisher.label, "Open on wsj.com")
            XCTAssertLessThanOrEqual(news.frame.maxY, publisher.frame.minY)
        }
        try app.performAccessibilityAudit(for: .trait)
        attachScreenshot(named: screen)
    }

    @MainActor
    func testSignInSheetKeepsTheEmailActionReachableWithAndWithoutTheKeyboard() throws {
        try checkSignInActions(dark: false)
        // With no address yet, Continue must focus the field without requesting an email.
        let keyboard = app.keyboards.firstMatch
        let email = app.textFields["signin.emailField"]
        let submit = app.buttons["signin.emailSubmit"]
        XCTAssertFalse(keyboard.exists)
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        XCTAssertTrue(email.isHittable)
        XCTAssertTrue(submit.isHittable)
        XCTAssertLessThanOrEqual(submit.frame.maxY, keyboard.frame.minY)
        XCTAssertFalse(app.textFields["signin.otpField"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        attachScreenshot(named: "signin_keyboard")
    }

    @MainActor
    func testSignInSheetInDarkModeKeepsTheProviderActionsLegible() throws {
        try checkSignInActions(dark: true)
    }

    @MainActor
    private func checkSignInActions(dark: Bool) throws {
        let theme = dark ? "dark" : "light"
        app.launchArguments = ["--acceptance-screen", "account", "-readerpod.appearance.appTheme", theme]
        app.launch()
        let signIn = app.buttons["Sign In"].firstMatch
        XCTAssertTrue(signIn.waitForExistence(timeout: 6))
        signIn.tap()
        let submit = app.buttons["signin.emailSubmit"]
        XCTAssertTrue(submit.wait(for: \.isHittable, toEqual: true, timeout: 6))
        attachScreenshot(named: "signin_\(theme)")
        for (id, title) in [
            ("signin.apple", "Continue with Apple"),
            ("signin.google", "Continue with Google"),
            ("signin.emailSubmit", "Continue with Email")
        ] {
            let button = app.buttons[id]
            let text = button.staticTexts[title].firstMatch
            XCTAssertTrue(button.isHittable, id)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44, id)
            XCTAssertTrue(app.frame.contains(button.frame), id)
            XCTAssertTrue(text.exists, title)
            XCTAssertTrue(button.frame.contains(text.frame), title)
            XCTAssertGreaterThan(text.frame.width, 0, title)
            // Sign in with Apple uses the inverse ink/fill polarity of the other actions.
            let lightInk = id == "signin.apple" ? !dark : dark
            let ratio = try labelContrast(XCTUnwrap(text.screenshot().image.cgImage), lightInk: lightInk)
            XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(id) in \(theme) mode")
        }
        try app.performAccessibilityAudit(for: .trait)
    }

    // Measure the rendered label alone so the icon, capsule border and system sheet chrome
    // cannot supply contrast. Linear gray encodes luminance; the median is the flat fill.
    @MainActor
    private func labelContrast(_ image: CGImage, lightInk: Bool) throws -> Double {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.linearGray))
        var samples = [UInt8](repeating: 0, count: image.width * image.height)
        try samples.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width, space: space, bitmapInfo: CGImageAlphaInfo.none.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        samples.sort()
        // Require solid glyph strokes over at least 5% of this text crop, not a lone pixel.
        let fill = Double(samples[samples.count / 2]) / 255
        let ink = Double(samples[samples.count * (lightInk ? 95 : 5) / 100]) / 255
        return lightInk ? (ink + 0.05) / (fill + 0.05) : (fill + 0.05) / (ink + 0.05)
    }

    @MainActor
    func testEmptyQueueLinkActionInLightMode() throws {
        try checkEmptyAction(inDiscover: false, dark: false)
    }

    @MainActor
    func testEmptyQueueLinkActionInDarkMode() throws {
        try checkEmptyAction(inDiscover: false, dark: true)
    }

    @MainActor
    func testDiscoverRetryActionInLightMode() throws {
        try checkEmptyAction(inDiscover: true, dark: false)
    }

    @MainActor
    func testDiscoverRetryActionInDarkMode() throws {
        try checkEmptyAction(inDiscover: true, dark: true)
    }

    @MainActor
    private func checkEmptyAction(inDiscover: Bool, dark: Bool) throws {
        let theme = dark ? "dark" : "light"
        let screen = inDiscover ? "discover" : "queue_share_setup"
        app.launchArguments = ["--acceptance-screen", screen, "-readerpod.appearance.appTheme", theme]
        if inDiscover {
            app.launchEnvironment["READERPOD_UI_DISCOVER_FEED"] = "{" // Isolated, malformed response.
        } else {
            app.launchArguments.append("--empty-queue")
        }
        app.launch()
        let title = inDiscover ? "Try Again" : "Enter or paste a link"
        let button = app.buttons[inDiscover ? "discover.error.tryAgain" : title].firstMatch
        XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertEqual(button.label, title)
        XCTAssertTrue(button.isEnabled)
        XCTAssertTrue(app.frame.contains(button.frame))
        XCTAssertGreaterThanOrEqual(button.frame.height, 44)
        attachScreenshot(named: "\(screen)_action_\(theme)")
        // Exclude the rounded ends and the surrounding page, especially on a white-on-white regression.
        let image = try XCTUnwrap(button.screenshot().image.cgImage)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let interior = bounds.insetBy(dx: bounds.width * 0.2, dy: bounds.height * 0.25)
        let label = try XCTUnwrap(image.cropping(to: interior))
        XCTAssertGreaterThanOrEqual(try labelContrast(label, lightInk: !dark), 4.5, "\(title) in \(theme) mode")
        try app.performAccessibilityAudit(for: .trait)
        button.tap()
        if inDiscover {
            XCTAssertTrue(button.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertFalse(app.buttons["discover.error.signIn"].exists)
        } else {
            XCTAssertTrue(app.textFields["queue.saveLink.url"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        }
    }

    @MainActor
    func testShareInstructionsAndActionsFitAtDefaultSize() throws {
        try checkShareInstructions(category: "UICTContentSizeCategoryL")
    }

    @MainActor
    func testShareInstructionsAndActionsFitAtAccessibilitySize() throws {
        try checkShareInstructions(category: "UICTContentSizeCategoryAccessibilityXL")
    }

    @MainActor
    private func checkShareInstructions(category: String) throws {
        app.launchArguments = ["--acceptance-screen", "onboarding_share", "-UIPreferredContentSizeCategoryName", category]
        app.launch()
        let title = app.staticTexts["onboarding.share.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        let guide = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Share Sheet", "articles")
        ).firstMatch
        XCTAssertTrue(guide.exists)
        let share = app.buttons["onboarding.share.openMenu"]
        let skip = app.buttons["onboarding.share.notNow"]
        XCTAssertTrue(share.isHittable)
        XCTAssertEqual(share.label, "Open Share Sheet")
        XCTAssertTrue(skip.isHittable)
        XCTAssertEqual(skip.label, "Not Now")
        XCTAssertLessThanOrEqual(share.frame.maxY, skip.frame.minY)
        XCTAssertGreaterThanOrEqual(skip.frame.height, 44)
        try app.performAccessibilityAudit(for: .textClipped)
        attachScreenshot(named: "onboarding_share_\(category)")
        skip.tap()
        XCTAssertTrue(app.staticTexts["onboarding.notifications.title"].waitForExistence(timeout: 5))
        XCTAssertFalse(share.exists)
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
        app.launchArguments = ["--acceptance-screen", "reader", "--local-translation-article"]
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

        // Use the same visible heading throughout. The original and translated paragraphs
        // distinguish a real mode change from a tap that did nothing.
        let heading = app.staticTexts["Long-Form Zero-Jump Continuity Field Study"].firstMatch
        let original = app.textViews.matching(NSPredicate(format: "value CONTAINS '[P00]'")).firstMatch
        let translation = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        let translate = app.buttons["reader.header.translate"].firstMatch
        XCTAssertTrue(heading.waitForExistence(timeout: 6))
        XCTAssertTrue(original.waitForExistence(timeout: 6))
        XCTAssertFalse(translation.exists)
        XCTAssertTrue(translate.waitForExistence(timeout: 6))
        XCTAssertTrue(translate.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(!heading.frame.isEmpty && app.frame.contains(heading.frame))
        let beforeY = heading.frame.minY

        translate.tap()
        XCTAssertTrue(translation.waitForExistence(timeout: 6))
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        XCTAssertTrue(!heading.frame.isEmpty && app.frame.contains(heading.frame))
        XCTAssertLessThanOrEqual(abs(heading.frame.minY - beforeY), 80, "Translation moved the article heading.")

        translate.tap()
        XCTAssertTrue(translation.waitForNonExistence(timeout: 6))
        XCTAssertTrue(original.waitForExistence(timeout: 6))
        XCTAssertTrue(heading.waitForExistence(timeout: 3))
        XCTAssertTrue(!heading.frame.isEmpty && app.frame.contains(heading.frame))
        XCTAssertLessThanOrEqual(abs(heading.frame.minY - beforeY), 80, "Returning to the original moved the heading.")

        attachScreenshot(named: "reader-layout-stability")
    }

    /// Regression gate: first tap on the top-right Translate toolbar button on an unsaved
    /// pushed article (Discover / Feeds, where `Save to Queue` sits directly beside Translate)
    /// must immediately translate with ZERO spurious bottom dark Toast (`Saved to Queue`),
    /// preserve the long-press Display Mode menu, and keep explicit Bookmark functional.
    @MainActor
    func testReaderToolbarTranslateFirstTapTranslatesWithoutSpuriousToastOnUnsavedArticle() throws {
        app.launchArguments = ["--acceptance-screen", "reader_toolbar_translate", "--toolbar-mode", "unsaved_pushed"]
        app.launch()
        waitForForeground()

        let openButton = app.buttons["reader.translateAcceptance.openArticle"].firstMatch
        XCTAssertTrue(openButton.waitForExistence(timeout: 8), "Open article button must appear.")
        openButton.tap()

        let original = app.textViews.matching(NSPredicate(format: "value CONTAINS '[P00]'")).firstMatch
        let translation = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8), "Original text [P00] must appear.")
        XCTAssertFalse(translation.exists, "Article must start in original language mode.")

        let navBar = app.navigationBars.firstMatch
        XCTAssertTrue(navBar.waitForExistence(timeout: 6), "Navigation bar must exist.")

        let toolbarTranslate = navBar.buttons["reader.toolbar.translate"].firstMatch
        XCTAssertTrue(
            toolbarTranslate.waitForExistence(timeout: 8),
            "Toolbar Translate button (reader.toolbar.translate) must exist. NavBar:\n\(navBar.debugDescription)"
        )
        XCTAssertTrue(toolbarTranslate.wait(for: \.isHittable, toEqual: true, timeout: 5))

        let toolbarBookmark = navBar.buttons["reader.toolbar.bookmark"].firstMatch
        XCTAssertTrue(
            toolbarBookmark.waitForExistence(timeout: 4),
            "Save to Queue toolbar button must exist on unsaved articles."
        )
        attachScreenshot(named: "after-unsaved-pushed-before-tap1")

        // Tap #1 via physical screen coordinate at Translate button center.
        let frame = toolbarTranslate.frame
        let tapPoint = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        tapPoint.tap()

        let appearedTranslatedOnFirstTap = translation.waitForExistence(timeout: 4)
        let savedToast = app.staticTexts["Saved to Queue"].firstMatch
        let spuriousToastAppeared = savedToast.exists
        attachScreenshot(named: "after-unsaved-pushed-after-tap1")

        XCTAssertFalse(
            spuriousToastAppeared,
            "First tap on toolbar Translate must NEVER trigger the 'Saved to Queue' bottom dark toast."
        )
        XCTAssertTrue(
            appearedTranslatedOnFirstTap,
            "First tap on toolbar Translate must immediately activate translation."
        )
        XCTAssertTrue(
            toolbarBookmark.exists,
            "Bookmark button must remain present after tapping Translate."
        )

        // Long-press on Translate must still open the native Display Mode / Translate To menu.
        toolbarTranslate.press(forDuration: 1.0)
        let bilingualMenuOption = app.buttons["Bilingual"].firstMatch
        XCTAssertTrue(
            bilingualMenuOption.waitForExistence(timeout: 4),
            "Long-pressing reader.toolbar.translate must still present the native Display Mode menu."
        )
        bilingualMenuOption.tap()
        XCTAssertTrue(
            translation.waitForExistence(timeout: 4),
            "Selecting Bilingual from the long-press menu must keep translation active."
        )

        // Explicit tap on Bookmark must still save to Queue, show the dark Toast, and hide Bookmark.
        XCTAssertTrue(toolbarBookmark.waitForExistence(timeout: 4))
        toolbarBookmark.tap()
        XCTAssertTrue(
            savedToast.waitForExistence(timeout: 4),
            "Explicitly tapping Save to Queue must show the 'Saved to Queue' dark toast."
        )
        attachScreenshot(named: "after-unsaved-after-explicit-bookmark")
        XCTAssertTrue(
            toolbarBookmark.wait(for: \.exists, toEqual: false, timeout: 4),
            "Bookmark button must hide after explicitly saving the article to Queue."
        )
    }

    /// Regression gate: when `Save to Queue` mounts first while prose is pending and `Translate`
    /// dynamically inserts ahead of it once full blocks arrive, Tap 1 on Translate must still
    /// translate immediately with zero slot-recycling dispatch to `Save to Queue`.
    @MainActor
    func testReaderToolbarTranslateFirstTapAfterDynamicBookmarkThenTranslateReveal() throws {
        app.launchArguments = ["--acceptance-screen", "reader_toolbar_translate", "--toolbar-mode", "bookmark_then_translate"]
        app.launch()
        waitForForeground()

        let openButton = app.buttons["reader.translateAcceptance.openArticle"].firstMatch
        XCTAssertTrue(openButton.waitForExistence(timeout: 8))
        openButton.tap()

        let original = app.textViews.matching(NSPredicate(format: "value CONTAINS '[P00]'")).firstMatch
        let translation = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertFalse(translation.exists)

        let navBar = app.navigationBars.firstMatch
        let toolbarTranslate = navBar.buttons["reader.toolbar.translate"].firstMatch
        let toolbarBookmark = navBar.buttons["reader.toolbar.bookmark"].firstMatch
        XCTAssertTrue(toolbarTranslate.waitForExistence(timeout: 8))
        XCTAssertTrue(toolbarTranslate.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(toolbarBookmark.waitForExistence(timeout: 4))

        let frame = toolbarTranslate.frame
        let tapPoint = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        tapPoint.tap()

        let appearedTranslated = translation.waitForExistence(timeout: 4)
        let savedToast = app.staticTexts["Saved to Queue"].firstMatch
        XCTAssertFalse(
            savedToast.exists,
            "Dynamic Bookmark->Translate reveal must never recycle tap 1 onto 'Saved to Queue'."
        )
        XCTAssertTrue(appearedTranslated, "First tap on dynamically revealed Translate button must translate.")
        XCTAssertTrue(toolbarBookmark.exists, "Bookmark button must stay intact after translating.")
    }

    /// Regression gate: saved Queue article (`isBookmarked == true`) translates on Tap 1 with zero
    /// spurious toast and returns to Original on Tap 2.
    @MainActor
    func testReaderToolbarTranslateFirstTapAndToggleOnSavedArticle() throws {
        app.launchArguments = ["--acceptance-screen", "reader_toolbar_translate", "--toolbar-mode", "saved_pushed"]
        app.launch()
        waitForForeground()

        let openButton = app.buttons["reader.translateAcceptance.openArticle"].firstMatch
        XCTAssertTrue(openButton.waitForExistence(timeout: 8))
        openButton.tap()

        let original = app.textViews.matching(NSPredicate(format: "value CONTAINS '[P00]'")).firstMatch
        let translation = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertFalse(translation.exists)

        let navBar = app.navigationBars.firstMatch
        let toolbarTranslate = navBar.buttons["reader.toolbar.translate"].firstMatch
        let toolbarBookmark = navBar.buttons["reader.toolbar.bookmark"].firstMatch
        XCTAssertTrue(toolbarTranslate.waitForExistence(timeout: 8))
        XCTAssertTrue(toolbarTranslate.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(toolbarBookmark.exists, "Bookmark button must be hidden on already-saved Queue articles.")
        attachScreenshot(named: "after-saved-pushed-before-tap1")

        toolbarTranslate.tap()
        XCTAssertTrue(translation.waitForExistence(timeout: 4), "First tap must translate saved article.")
        XCTAssertFalse(app.staticTexts["Saved to Queue"].firstMatch.exists)

        toolbarTranslate.tap()
        XCTAssertTrue(
            translation.wait(for: \.exists, toEqual: false, timeout: 4),
            "Second tap must return saved article to Original mode."
        )
    }

    @MainActor
    func testReaderInlineHeaderTranslatePillFirstTapTranslatesWithoutToastOnUnsavedArticle() throws {
        app.launchArguments = ["--acceptance-screen", "reader", "--local-translation-article", "--unsaved-article"]
        app.launch()
        waitForForeground()

        let original = app.textViews.matching(NSPredicate(format: "value CONTAINS '[P00]'")).firstMatch
        let translation = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertFalse(translation.exists)

        let headerPill = app.buttons["reader.header.translate"].firstMatch
        XCTAssertTrue(headerPill.waitForExistence(timeout: 6), "Inline header Translate pill must exist.")
        headerPill.tap()

        XCTAssertTrue(
            translation.waitForExistence(timeout: 4),
            "First tap on inline header Translate pill must immediately translate."
        )
        XCTAssertFalse(
            app.staticTexts["Saved to Queue"].firstMatch.exists,
            "Inline header Translate pill must never trigger a Saved to Queue toast."
        )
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
        // Use the real toolbar control's stable identifier instead of scanning
        // the entire accessibility tree for an English label on zh-Hans / AX3.
        let translateButton = app.navigationBars.firstMatch.buttons["reader.toolbar.translate"].firstMatch
        XCTAssertTrue(translateButton.waitForExistence(timeout: 6), "Translate button must exist.")
        XCTAssertTrue(translateButton.wait(for: \.isHittable, toEqual: true, timeout: 5))
        translateButton.tap()

        let firstZh = app.textViews.matching(NSPredicate(format: "value CONTAINS '[Z00]'")).firstMatch
        XCTAssertTrue(firstZh.waitForExistence(timeout: 6), "Bilingual Chinese paragraph [Z00] must appear.")

        // Advance with real native swipes until an English paragraph >= P15 is
        // visible. AX3 paragraphs can span multiple screens, so a fixed gesture
        // count is not evidence of the same reading position on every device.
        // Include the visible Chinese marker when a swipe is within one tall
        // bilingual block; a stable marker can still move by real screen points.
        func visibleProgressMarker() -> (order: Int, tag: String, frame: CGRect)? {
            let viewport = scrollView.frame.insetBy(dx: 0, dy: 60)
            let markers = scrollView.textViews.matching(
                NSPredicate(format: "value BEGINSWITH '[P' OR value BEGINSWITH '[Z'")
            ).allElementsBoundByIndex
            var furthest: (order: Int, tag: String, frame: CGRect)?
            for element in markers {
                let frame = element.frame
                let intersection = frame.intersection(viewport)
                guard !intersection.isNull, intersection.height >= 20,
                      let text = element.value as? String, text.count >= 5,
                      let index = Int(text.dropFirst(2).prefix(2)) else { continue }
                let tag = String(text.prefix(5))
                guard (text.hasPrefix("[P") || text.hasPrefix("[Z")), tag.hasSuffix("]"),
                      (0..<40).contains(index) else { continue }
                let order = index * 2 + (text.hasPrefix("[Z") ? 1 : 0)
                if order > (furthest?.order ?? -1) {
                    furthest = (order, tag, frame)
                }
            }
            return furthest
        }

        guard var previous = visibleProgressMarker() else {
            XCTFail("Bilingual article must expose an actual visible paragraph before the first swipe.")
            return
        }
        let scrollDeadline = ProcessInfo.processInfo.systemUptime + 210
        var noProgress = 0
        for attempt in 1...32 {
            if visibleContinuityParagraph(in: app, minIndex: 15) != nil { break }
            if ProcessInfo.processInfo.systemUptime >= scrollDeadline { break }
            scrollView.swipeUp(velocity: .default)
            guard let current = visibleProgressMarker() else {
                noProgress += 1
                if noProgress >= 3 {
                    XCTFail("Three native swipes produced no visible continuity marker before P15.")
                    return
                }
                continue
            }
            NSLog("[ReaderContinuityScrollSetup] swipe %d %@ %@ -> %@ %@",
                  attempt, previous.tag, NSCoder.string(for: previous.frame),
                  current.tag, NSCoder.string(for: current.frame))
            if current.order < previous.order ||
                (current.order == previous.order && current.frame.minY - previous.frame.minY >= 10) {
                XCTFail("Upward native swipe moved the reader backward from \(previous.tag) to \(current.tag).")
                return
            }
            let advanced = current.order > previous.order ||
                (current.order == previous.order && previous.frame.minY - current.frame.minY >= 10)
            noProgress = advanced ? 0 : noProgress + 1
            if noProgress >= 3 {
                XCTFail("Three native swipes did not advance the paragraph marker or its frame toward P15.")
                return
            }
            previous = current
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

extension XCTestCase {
    @MainActor
    func attachScreenshot(named name: String) {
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
}

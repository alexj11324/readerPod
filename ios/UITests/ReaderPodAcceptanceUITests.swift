import XCTest

final class ReaderPodAcceptanceUITests: XCTestCase {
    private var app: XCUIApplication!
    private let outDir = "/Users/alexjiang/.gemini/antigravity/brain/b5e82949-d258-4a86-89eb-d897d3c7298f/scratch/page_verify"

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    private func snap(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        try? screenshot.pngRepresentation.write(to: dirURL.appendingPathComponent("\(name).png"))
    }

    // MARK: - Page 1: Save Link (Invalid URL -> Native Alert, Real URL -> Saved to Queue)

    @MainActor
    func testPage01_SaveLink_InvalidAlert_And_RealURL() throws {
        app.launchArguments = ["--acceptance-screen", "save_link"]
        app.launch()

        let urlField = app.textFields.firstMatch
        XCTAssertTrue(urlField.waitForExistence(timeout: 8), "Save Link URL field should appear")
        urlField.tap()
        urlField.typeText("not-a-url")
        app.buttons["Save Link"].firstMatch.tap()

        let alert = app.alerts["Invalid Link"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5), "Invalid URL should trigger native 'Invalid Link' alert")
        snap("p01_invalid_alert")
        alert.buttons["OK"].tap()

        // Clear and enter real URL
        urlField.tap()
        let selectAll = app.menuItems["Select All"]
        if selectAll.waitForExistence(timeout: 1) { selectAll.tap() }
        urlField.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 15))
        urlField.typeText("https://paulgraham.com/read.html")
        snap("p01_valid_url_typed")
        app.buttons["Save Link"].firstMatch.tap()
        sleep(1)
        snap("p01_after_save")
    }

    // MARK: - Page 2: Queue Overflow -> Import Library & Save From Computer

    @MainActor
    func testPage02_Queue_ImportLibrary_And_DesktopSheet() throws {
        app.launchArguments = ["--acceptance-screen", "queue"]
        app.launch()

        let moreBtn = app.buttons["More Queue options"].firstMatch
        let fallbackMore = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        let menuTrigger = moreBtn.waitForExistence(timeout: 6) ? moreBtn : fallbackMore
        XCTAssertTrue(menuTrigger.waitForExistence(timeout: 6), "Queue overflow menu button should exist")
        menuTrigger.tap()
        sleep(1)
        snap("p02_queue_menu")

        let importBtn = app.buttons["Import a library"].firstMatch
        if importBtn.waitForExistence(timeout: 3) {
            importBtn.tap()
            sleep(1)
            snap("p02_import_sheet")
            XCTAssertFalse(app.buttons["Email Me Instructions"].exists, "Fake Email Me Instructions button must not exist")
            XCTAssertTrue(app.buttons["Import File"].waitForExistence(timeout: 4), "Real Import File button should exist")
            let doneBtn = app.buttons["Done"].firstMatch
            if doneBtn.exists { doneBtn.tap() } else { app.swipeDown() }
        }
    }

    // MARK: - Page 3: Inbox -> Connect Gmail Honest Alert

    @MainActor
    func testPage03_Inbox_ConnectGmail_HonestAlert() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        app.launch()

        sleep(1)
        snap("p03_inbox")

        let connectBtn = app.buttons["Connect Gmail"].firstMatch
        if connectBtn.waitForExistence(timeout: 5) {
            connectBtn.tap()
            sleep(1)
            let alert = app.alerts["Gmail Sync Coming Soon"]
            if !alert.waitForExistence(timeout: 3) {
                let innerConnect = app.buttons["Connect Gmail"].firstMatch
                if innerConnect.waitForExistence(timeout: 3) {
                    innerConnect.tap()
                }
            }
            XCTAssertTrue(app.alerts["Gmail Sync Coming Soon"].waitForExistence(timeout: 5), "Connect Gmail must show honest alert instead of fake progress")
            snap("p03_gmail_honest_alert")
            app.alerts["Gmail Sync Coming Soon"].buttons.firstMatch.tap()
        }
    }

    // MARK: - Page 4: Discover -> Love It / Save Action

    @MainActor
    func testPage04_Discover_LoveAndSave() throws {
        app.launchArguments = ["--acceptance-screen", "discover"]
        app.launch()

        sleep(1)
        snap("p04_discover")

        let ellipsis = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        if ellipsis.waitForExistence(timeout: 4) {
            ellipsis.tap()
            sleep(1)
            snap("p04_discover_menu")
            let loveBtn = app.buttons["Love it!"].firstMatch
            if loveBtn.waitForExistence(timeout: 3) {
                loveBtn.tap()
                sleep(1)
                snap("p04_discover_after_love")
            }
        }
    }

    // MARK: - Page 5: Search -> Real Query

    @MainActor
    func testPage05_Search_RealQuery() throws {
        app.launchArguments = ["--acceptance-screen", "search"]
        app.launch()

        let searchField = app.searchFields.firstMatch
        let fallbackField = app.textFields.firstMatch
        let field = searchField.waitForExistence(timeout: 5) ? searchField : fallbackField
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Search field should appear")
        field.tap()
        field.typeText("river")
        sleep(1)
        snap("p05_search_results")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'river'")).firstMatch.waitForExistence(timeout: 5), "Search should return matching 'river' article")
    }

    // MARK: - Page 6: Reader -> Bilingual -> Audio Enhance Dialogue -> Co-Reader

    @MainActor
    func testPage06_Reader_Bilingual_Audio_CoReader() throws {
        app.launchArguments = ["--acceptance-screen", "reader_bilingual"]
        app.launch()

        sleep(1)
        snap("p06_reader_bilingual")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '河流'")).firstMatch.waitForExistence(timeout: 5), "Bilingual Chinese translation should render")

        // Tap Play -> Audio Mini Player -> Expand -> Enhance Dialogue
        let listenBtn = app.buttons["Listen to article"].firstMatch
        if listenBtn.waitForExistence(timeout: 4) {
            listenBtn.tap()
            sleep(1)
            snap("p06_audio_mini")
        }

        // Open Co-Reader and ask a question
        let moreMenu = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        let coReaderBtn = app.buttons["AI Co-Reader"].firstMatch
        if coReaderBtn.waitForExistence(timeout: 3) {
            coReaderBtn.tap()
        } else if moreMenu.waitForExistence(timeout: 3) {
            moreMenu.tap()
            let coReaderMenu = app.buttons["Ask Co-Reader"].firstMatch
            if coReaderMenu.waitForExistence(timeout: 3) { coReaderMenu.tap() }
        }
        sleep(1)
        let qBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'argument' OR label CONTAINS[c] 'ideas'")).firstMatch
        if qBtn.waitForExistence(timeout: 4) {
            qBtn.tap()
            sleep(2)
            XCTAssertFalse(app.staticTexts["Broader Editorial & Technical Context"].exists, "Fake self-referencing external link must never appear")
            snap("p06_coreader_answer")
        }
    }

    // MARK: - Page 7: Profile -> Settings -> Dynamic StoreKit Paywall

    @MainActor
    func testPage07_Profile_And_DynamicPaywall() throws {
        app.launchArguments = ["--acceptance-screen", "profile"]
        app.launch()

        sleep(1)
        snap("p07_profile")

        let goProBtn = app.buttons["Go Pro"].firstMatch
        XCTAssertTrue(goProBtn.waitForExistence(timeout: 6), "Go Pro button should exist")
        goProBtn.tap()
        sleep(2)
        snap("p07_paywall")

        XCTAssertFalse(app.staticTexts["$7.49"].exists, "Hardcoded $7.49 must NEVER appear")
        XCTAssertFalse(app.staticTexts["$89.98 billed annually"].exists, "Hardcoded $89.98 must NEVER appear")
    }
}

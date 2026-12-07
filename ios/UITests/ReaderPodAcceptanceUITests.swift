import XCTest

final class ReaderPodAcceptanceUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = true
        app = XCUIApplication()
    }

    private func capture(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        if let outDir = ProcessInfo.processInfo.environment["ACCEPTANCE_SCREENSHOT_DIR"], !outDir.isEmpty {
            let dirURL = URL(fileURLWithPath: outDir, isDirectory: true)
            try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
            let fileURL = dirURL.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL)
        }
    }

    @MainActor
    func testFullAcceptanceWalkthrough_001_to_007() throws {
        app.launch()

        // 1. Onboarding (Metal Bayer Dithering Shader)
        let continueApple = app.buttons["Continue with Apple"]
        if continueApple.waitForExistence(timeout: 8) {
            sleep(1)
            capture("01_onboarding")
            continueApple.tap()
        }

        // 2. Queue (Figma-polished 2-line rows, 48px monogram, ••• & 👤 glass buttons, standalone Search tab)
        let queueTitle = app.navigationBars["Queue"]
        XCTAssertTrue(queueTitle.waitForExistence(timeout: 8), "Queue navigation bar should appear after onboarding")
        sleep(1)
        capture("02_queue")

        // 3. Discover (Section-based Editorial Layout)
        let discoverTab = app.tabBars.buttons["Discover"]
        if discoverTab.waitForExistence(timeout: 5) {
            discoverTab.tap()
            sleep(1)
            capture("03_discover")
        }

        // 4. Inbox
        let inboxTab = app.tabBars.buttons["Inbox"]
        if inboxTab.waitForExistence(timeout: 5) {
            inboxTab.tap()
            sleep(1)
            capture("04_inbox")
        }

        // 5. Native Standalone Search Tab (GRDB FTS5)
        let searchTab = app.tabBars.buttons["Search"]
        if searchTab.waitForExistence(timeout: 5) {
            searchTab.tap()
            sleep(1)
            let searchField = app.searchFields.firstMatch
            if searchField.waitForExistence(timeout: 4) {
                searchField.tap()
                searchField.typeText("Paul")
                sleep(1)
            }
            capture("05_search")
        }

        // 6. Back to Queue -> Open Article Reader ("How to Do Great Work")
        let queueTab = app.tabBars.buttons["Queue"]
        if queueTab.waitForExistence(timeout: 5) {
            queueTab.tap()
            sleep(1)
        }
        let firstArticle = app.staticTexts["How to Do Great Work"].firstMatch
        XCTAssertTrue(firstArticle.waitForExistence(timeout: 6), "Sample article 'How to Do Great Work' should be in Queue")
        firstArticle.tap()
        sleep(1)
        capture("06_reader_original")

        // 7. Toggle Cross-Language Reading (Original -> Bilingual)
        let langButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reading language mode'")).firstMatch
        if langButton.waitForExistence(timeout: 4) {
            langButton.tap()
            let bilingualOption = app.buttons["Bilingual"].firstMatch
            if bilingualOption.waitForExistence(timeout: 3) {
                bilingualOption.tap()
                sleep(1)
                capture("07_reader_bilingual")
            }
        }

        // 8. Start AI TTS Audio Mini Player
        let listenButton = app.buttons["Listen to article"].firstMatch
        if listenButton.waitForExistence(timeout: 4) {
            listenButton.tap()
            sleep(1)
            capture("08_reader_audio_mini")
        }

        // 9. Open Appearance & Typography Sheet
        let aaButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Aa'")).firstMatch
        if aaButton.waitForExistence(timeout: 4) {
            aaButton.tap()
            sleep(1)
            capture("09_appearance_sheet")
            // Dismiss sheet
            let doneBtn = app.buttons["Done"].firstMatch
            if doneBtn.exists { doneBtn.tap() } else { app.swipeDown() }
            sleep(1)
        }

        // 10. Open AI Co-Reader Sheet
        let coReaderBtn = app.buttons["AI Co-Reader"].firstMatch
        if coReaderBtn.waitForExistence(timeout: 4) {
            coReaderBtn.tap()
            sleep(1)
            capture("10_coreader_sheet")
            let doneBtn = app.buttons["Done"].firstMatch
            if doneBtn.exists { doneBtn.tap() } else { app.swipeDown() }
            sleep(1)
        }

        // 11. Navigate back to Queue -> Open Profile Sheet (Notebook, Pro, Export, Newsletter/EPUB)
        let backBtn = app.navigationBars.buttons.element(boundBy: 0)
        if backBtn.exists {
            backBtn.tap()
            sleep(1)
        }
        let profileBtn = app.buttons["Profile, subscriptions, and settings"].firstMatch
        if profileBtn.waitForExistence(timeout: 5) {
            profileBtn.tap()
            sleep(1)
            capture("11_profile_sheet")
        }
    }
}

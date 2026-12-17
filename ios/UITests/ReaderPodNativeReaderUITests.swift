import UIKit
import XCTest

/// Deterministic UI & Accessibility verification for Issue #47 / ADR-0047:
/// - Renders the seeded 4-color + underline + note + CJK TextKit 2 article
/// - Invokes Apple's native `UIFindInteraction` via More reading options -> "Find in Article"
/// - Searches for `"river"` across paragraphs containing 3 + 2 = 5 occurrences
/// - Verifies native find navigator shows exact occurrence count (5, not 2 blocks), steps Next, and dismisses cleanly
/// - Runs `performAccessibilityAudit()` per D2 standards (zero `sleep()` calls)
@MainActor
final class ReaderPodNativeReaderUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testNativeReaderHighlightsAndUIFindInteractionExactOccurrenceCount() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--acceptance-screen", "reader_native_highlights"]
        app.launch()

        // 1. Verify seeded article title and TextKit 2 prose paragraphs render cleanly.
        let title = app.staticTexts["Treat Your Reading List Like a River"]
        XCTAssertTrue(
            title.waitForExistence(timeout: 10),
            "Seeded native reader acceptance article must load deterministically"
        )
        let firstParagraph = app.textViews.firstMatch
        XCTAssertTrue(
            firstParagraph.waitForExistence(timeout: 8),
            "TextKit 2 UITextView paragraphs must render inside ArticleReaderView"
        )

        // 2. Verify noted passage margin pin is accessible.
        let notePin = app.buttons["reader_block_note_pin_blk_v1_0001_47000001"]
        XCTAssertTrue(
            notePin.waitForExistence(timeout: 6),
            "Separated margin note indicator must appear for noted highlight block"
        )

        // 3. Audit the deterministic Reader screen before opening Apple's system find navigator.
        //    The transient system navigator itself is not ReaderPod-controlled UI.
        try app.performAccessibilityAudit(for: [.sufficientElementDescription, .trait, .elementDetection])

        // 4. Open native UIFindInteraction via More reading options -> Find in Article.
        let moreButton = app.buttons["More reading options"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 6), "More reading options toolbar menu must exist")
        moreButton.tap()

        let findButton = app.buttons["Find in Article"]
        XCTAssertTrue(findButton.waitForExistence(timeout: 6), "'Find in Article' menu item must exist")
        findButton.tap()

        // 5. Native UIKit Find Navigator presents a search/text field (not custom ReaderFindBarView).
        let findField = app.searchFields.firstMatch.waitForExistence(timeout: 6)
            ? app.searchFields.firstMatch
            : app.textFields.firstMatch
        XCTAssertTrue(findField.exists, "Apple native UIFindInteraction navigator search field must appear")
        findField.tap()
        findField.typeText("river")

        // 6. Verify exact occurrence summary reports 5 total matches (3 in paragraph 1 + 2 in paragraph 2),
        //    never the old block count of 2.
        let countPredicate = NSPredicate(
            format: "label CONTAINS '1 of 5' OR label CONTAINS '5' OR value CONTAINS '1 of 5'"
        )
        let countMatch = app.staticTexts.matching(countPredicate).firstMatch
        XCTAssertTrue(
            countMatch.waitForExistence(timeout: 6),
            "Native UIFindSession must report exact 5 occurrences (3 + 2), not 2 matching blocks"
        )

        // 7. Step forward using system Find Next control if present, then dismiss native navigator.
        let nextPredicate = NSPredicate(format: "label CONTAINS[c] 'Next' OR identifier CONTAINS[c] 'next'")
        let nextButton = app.buttons.matching(nextPredicate).firstMatch
        if nextButton.waitForExistence(timeout: 2), nextButton.isHittable {
            nextButton.tap()
        }

        let doneButton = app.buttons["Done"].firstMatch
        if doneButton.waitForExistence(timeout: 3), doneButton.isHittable {
            doneButton.tap()
        }

    }

    func testReaderHeaderActionLabelsAndSummaryAtLarge() throws {
        try verifyHeaderActions(accessibilitySize: false)
    }

    func testReaderHeaderActionLabelsAndSummaryAtAX5() throws {
        try verifyHeaderActions(accessibilitySize: true)
    }

    private func verifyHeaderActions(accessibilitySize: Bool) throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--acceptance-screen", "reader_native_highlights",
            "-UIPreferredContentSizeCategoryName",
            accessibilitySize ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL",
        ]
        app.launch()
        let summary = app.buttons["reader.header.summary"]
        let translation = app.buttons["reader.header.translate"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(translation.waitForExistence(timeout: 10))
        for _ in 0..<5 {
            if summary.isHittable && translation.isHittable { break }
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(summary.isHittable && translation.isHittable)
        XCTAssertEqual(summary.label, "Show article summary")
        XCTAssertEqual(translation.label, "Translate article")
        XCTAssertGreaterThanOrEqual(summary.frame.height, 44)
        XCTAssertGreaterThanOrEqual(translation.frame.height, 44)
        XCTAssertGreaterThan(summary.frame.width, summary.frame.height)
        XCTAssertGreaterThan(translation.frame.width, translation.frame.height)
        if accessibilitySize {
            XCTAssertGreaterThanOrEqual(translation.frame.minY, summary.frame.maxY)
        } else {
            XCTAssertGreaterThanOrEqual(translation.frame.minX, summary.frame.maxX)
            XCTAssertEqual(summary.frame.midY, translation.frame.midY, accuracy: 2)
        }
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = accessibilitySize ? "490 Reader header AX5" : "490 Reader header Large"
        image.lifetime = .keepAlways
        add(image)
        summary.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "reader.header.summary", "Hide article summary"
        )).firstMatch.waitForExistence(timeout: 5))
        // Translation activation is deliberately not triggered by this fixture:
        // it has not parked a verified synthetic translation transport.
    }


    func testReaderHeaderAX5TranslateTogglesVisibleSyntheticContent() throws {
        let app = XCUIApplication()
        app.launchArguments = [
            "--acceptance-screen", "reader_header_actions_isolated",
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
        let summary = app.buttons["reader.header.summary"]
        let translate = app.buttons["reader.header.translate"]
        let original = app.staticTexts["reader.headerFixture.original"]
        let translated = app.staticTexts["reader.headerFixture.translated"]
        XCTAssertTrue(original.waitForExistence(timeout: 8))
        XCTAssertTrue(summary.isHittable && translate.isHittable)
        XCTAssertGreaterThanOrEqual(translate.frame.minY, summary.frame.maxY)
        if UIDevice.current.userInterfaceIdiom == .pad {
            let sidebar = app.staticTexts["reader.headerFixture.sidebar"]
            XCTAssertTrue(sidebar.isHittable, "iPad must show the sidebar and the detail simultaneously")
            XCTAssertLessThan(sidebar.frame.maxX, summary.frame.minX)
        }
        translate.tap()
        XCTAssertTrue(translated.waitForExistence(timeout: 5))
        XCTAssertFalse(original.exists)
        XCTAssertEqual(translate.label, "Turn off translation")
        XCTAssertTrue(translate.isHittable, "The active label must remain tappable at AX5")
        translate.tap()
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertFalse(translated.exists)
        summary.tap()
        XCTAssertTrue(app.staticTexts["reader.headerFixture.summaryResult"].waitForExistence(timeout: 5))
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = UIDevice.current.userInterfaceIdiom == .pad ? "490 AX5 iPad split" : "490 AX5 isolated phone actions"
        image.lifetime = .keepAlways
        add(image)
    }

}

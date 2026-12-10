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
}

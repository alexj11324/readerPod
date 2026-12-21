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

        // The starting match depends on the visible passage. Only an exact position out of
        // five counts. A date or a larger count containing the digit 5 used to pass here.
        let positions = (1...5).map { "\($0) of 5" }
        let count = app.staticTexts.matching(NSPredicate(format: "label IN %@", positions as NSArray)).firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 6))
        let start = try XCTUnwrap(positions.firstIndex(of: count.label))

        // Each occurrence is reachable, including repeated hits in a single paragraph.
        let next = app.buttons["Next Result"].firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 5))
        for step in 1...positions.count {
            next.tap()
            let expected = positions[(start + step) % positions.count]
            XCTAssertTrue(
                app.staticTexts[expected].waitForExistence(timeout: 4),
                "Expected the counter to advance to \(expected)"
            )
        }
        let done = app.buttons["find.doneButton"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 4))
        done.tap()
        XCTAssertTrue(findField.waitForNonExistence(timeout: 5))
        XCTAssertTrue(count.waitForNonExistence(timeout: 5))
    }
}

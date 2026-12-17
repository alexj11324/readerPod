import XCTest

/// Functional Reader position regression for #338. UIKit accessibility frames
/// are sampled after the gesture and after reflow; they are not frame-rate samples.
@MainActor
final class ReaderPodReaderViewportAnchorTests: XCTestCase {
    private struct Anchor {
        let text: String
        let y: CGFloat
    }

    func testScrolledRealProseKeepsItsAnchorAfterAppearanceControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "--acceptance-screen", "reader_native_viewport",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        XCTAssertTrue(app.staticTexts["Treat Your Reading List Like a River"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 8))
        let initial = try XCTUnwrap(settledAnchor(in: app) { candidates in
            candidates.first { $0.text.hasPrefix("A river flows steadily past every reader;") }
        },
                                    "The real fixture must show Reader prose before the gesture")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.38))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)

        let scrolled = try XCTUnwrap(settledAnchor(in: app) { after in
            let opening = after.first { $0.text == initial.text }
            guard opening == nil || initial.y - (opening?.y ?? initial.y) >= 24 else { return nil }
            let interior = after.filter { $0.text != initial.text }
            return interior.min { abs($0.y - app.frame.midY) < abs($1.y - app.frame.midY) }
        }, "The swipe must move the real opening paragraph and reach an interior body anchor")

        try openAppearance(in: app)
        try closeAppearance(in: app)
        let unchanged = try XCTUnwrap(retainedAnchor(scrolled.text, in: app),
                                      "The same body paragraph must remain visible after ordinary dismissal")
        captureMovement(from: scrolled, to: unchanged, label: "Appearance unchanged")
        XCTAssertLessThanOrEqual(abs(unchanged.y - scrolled.y), 12)

        try openAppearance(in: app)
        let current = try size(in: app)
        let increase = current < 28
        try tapSize(increase: increase, expected: current + (increase ? 1 : -1), in: app)
        try closeAppearance(in: app)
        // Restore the fixture preference even when the positional assertion fails.
        let resized = retainedAnchor(scrolled.text, in: app)
        try openAppearance(in: app)
        try tapSize(increase: !increase, expected: current, in: app)
        try closeAppearance(in: app)
        let settledResize = try XCTUnwrap(resized, "No corrective scrolling: the same prose must survive text reflow")
        captureMovement(from: unchanged, to: settledResize, label: "Text size reflow")
        XCTAssertLessThanOrEqual(abs(settledResize.y - unchanged.y), 80,
                                 "Functional position bound, not a rendering-performance claim")
    }

    private func visibleParagraphs(in app: XCUIApplication) -> [Anchor] {
        let window = app.frame
        guard !window.isEmpty, !window.isInfinite else { return [] }
        let viewport = window.insetBy(dx: 8, dy: 120)
        var byText: [String: Anchor] = [:]
        var duplicates: Set<String> = []
        for view in app.textViews.allElementsBoundByIndex {
            guard let raw = view.value as? String else { continue }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let frame = view.frame
            guard text.count >= 25, !frame.isEmpty, !frame.isInfinite,
                  frame.midX.isFinite, frame.midY.isFinite,
                  viewport.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
            if byText.updateValue(Anchor(text: text, y: frame.midY), forKey: text) != nil {
                duplicates.insert(text)
            }
        }
        return byText.values.filter { !duplicates.contains($0.text) }
    }

    private func settledAnchor(in app: XCUIApplication, choose: ([Anchor]) -> Anchor?) -> Anchor? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        var previous: Anchor?
        while clock.now < deadline {
            let current = choose(visibleParagraphs(in: app))
            if let current, let previous,
               current.text == previous.text, abs(current.y - previous.y) <= 1 {
                return current
            }
            previous = current
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        return nil
    }

    private func retainedAnchor(_ text: String, in app: XCUIApplication) -> Anchor? {
        settledAnchor(in: app) { $0.first { $0.text == text } }
    }

    private func openAppearance(in app: XCUIApplication) throws {
        let more = app.buttons["More reading options"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 5) && more.isHittable)
        more.tap()
        let appearance = app.buttons["Appearance"].firstMatch
        XCTAssertTrue(appearance.waitForExistence(timeout: 5) && appearance.isHittable)
        appearance.tap()
        XCTAssertTrue(app.navigationBars["Appearance"].waitForExistence(timeout: 5))
    }

    private func closeAppearance(in app: XCUIApplication) throws {
        let sheet = app.navigationBars["Appearance"]
        let done = sheet.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 5) && done.isHittable)
        done.tap()
        XCTAssertTrue(sheet.waitForNonExistence(timeout: 6))
    }

    private func size(in app: XCUIApplication) throws -> Int {
        let label = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[0-9]{2}pt")).firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 5))
        return try XCTUnwrap(Int(label.label.dropLast(2)))
    }

    private func tapSize(increase: Bool, expected: Int, in app: XCUIApplication) throws {
        let button = app.buttons[increase ? "Increase text size" : "Decrease text size"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 5) && button.isHittable)
        button.tap()
        XCTAssertTrue(app.staticTexts["\(expected)pt"].waitForExistence(timeout: 5))
    }

    private func captureMovement(from: Anchor, to: Anchor, label: String) {
        let evidence = XCTAttachment(string: label + ": " + String(format: "%+.1fpt", Double(to.y - from.y)))
        evidence.name = "#338 " + label + " (same body anchor)"
        evidence.lifetime = .keepAlways
        add(evidence)
    }
}

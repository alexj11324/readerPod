import XCTest
#if targetEnvironment(simulator)
import Darwin
#endif

/// Deterministic E2E UI verification for Issues #12 (Author Identity & 4-Class Avatars)
/// and #48 (Inbox / Following / Add Sources IA Convergence).
/// Zero `sleep()` calls; uses stable `accessibilityIdentifier`s + `performAccessibilityAudit()`.
final class ReaderPodAuthorIdentityAndIAUITests: XCTestCase {
    private var app: XCUIApplication!

    /// Matches `ReaderPodAccessibilityAndFuzzUITests.deterministicAuditTypes` to avoid
    /// iOS 26 Liquid Glass translucent chrome contrast false-positives and CI VM pixel-audit timeouts.
    private static let deterministicAuditTypes: XCUIAccessibilityAuditType = [
        .sufficientElementDescription,
        .trait,
        .elementDetection
    ]

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = MainActor.assumeIsolated {
            XCUIApplication()
        }
    }

    @MainActor
    func testInboxDirectOneTapAddSources_AndTabSeparation_AndCleanDismiss() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        #if targetEnvironment(simulator)
        let witness = AddSourcesRunnerWitness(app: app, route: "inbox-direct")
        defer { witness.stop() }
        #endif
        app.launch()

        let followingBtn = app.buttons["inbox.toolbar.followingButton"].firstMatch
        let addBtn = app.buttons["inbox.toolbar.addSourcesButton"].firstMatch
        XCTAssertTrue(followingBtn.waitForExistence(timeout: 8), "Inbox toolbar must expose direct Following entry")
        XCTAssertTrue(addBtn.waitForExistence(timeout: 6), "Inbox toolbar must expose direct 1-tap + Add Sources button")

        // 1-tap + directly enters unified Add Sources without forcing detour through Following
        addBtn.tap()
        #if targetEnvironment(simulator)
        captureBeforeStrictPicker(witness)
        #endif

        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        let doneBtn = app.buttons["addSources.doneButton"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 6), "Unified Add Sources sheet must open directly from Inbox +")
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-returned")
        #endif
        XCTAssertTrue(doneBtn.waitForExistence(timeout: 4), "Unified Add Sources sheet must provide a clear Done button")

        // Switch to Newsletters tab and confirm Gmail Connection + Email Forwarding are present in-sheet
        let newslettersSegment = tabPicker.buttons["Newsletters"]
        XCTAssertTrue(newslettersSegment.waitForExistence(timeout: 4), "Newsletters segment must be reachable in 1 tap")
        newslettersSegment.tap()
        let copyForwardingBtn = app.buttons["addSources.newsletters.copyForwardingButton"].firstMatch
        XCTAssertTrue(copyForwardingBtn.waitForExistence(timeout: 5), "Email Forwarding controls must appear inside Newsletters tab")

        // Switch back to Feeds & Writers and dismiss cleanly back to Inbox
        let feedsSegment = tabPicker.buttons["Feeds & Writers"]
        XCTAssertTrue(feedsSegment.waitForExistence(timeout: 4))
        feedsSegment.tap()

        doneBtn.tap()
        XCTAssertTrue(addBtn.waitForExistence(timeout: 5), "Dismissing Add Sources must return cleanly to Inbox")

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
    }

    @MainActor
    func testInboxToFollowingPush_AndSharedAddSourcesSheet() throws {
        app.launchArguments = ["--acceptance-screen", "inbox"]
        #if targetEnvironment(simulator)
        let witness = AddSourcesRunnerWitness(app: app, route: "inbox-following")
        defer { witness.stop() }
        #endif
        app.launch()

        let followingBtn = app.buttons["inbox.toolbar.followingButton"].firstMatch
        XCTAssertTrue(followingBtn.waitForExistence(timeout: 8))
        followingBtn.tap()

        let followingAddBtn = app.buttons["following.toolbar.addSourcesButton"].firstMatch
        XCTAssertTrue(followingAddBtn.waitForExistence(timeout: 6), "Following screen must expose shared + Add Sources trigger")

        // Following + opens the EXACT SAME unified Add Sources sheet
        followingAddBtn.tap()
        #if targetEnvironment(simulator)
        captureBeforeStrictPicker(witness)
        #endif
        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        let doneBtn = app.buttons["addSources.doneButton"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 6), "Following + must open the unified Add Sources sheet")
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-returned")
        #endif

        doneBtn.tap()
        XCTAssertTrue(followingAddBtn.waitForExistence(timeout: 5), "Dismissing Add Sources from Following must return cleanly to Following")
    }

    @MainActor
    func testAddSourcesWriterSelectionOpensAuthorDetail_AndPassesAccessibilityAudit() throws {
        app.launchArguments = ["--acceptance-screen", "add_sources"]
        #if targetEnvironment(simulator)
        let witness = AddSourcesRunnerWitness(app: app, route: "writers-direct")
        defer { witness.stop() }
        #endif
        app.launch()
        #if targetEnvironment(simulator)
        captureBeforeStrictPicker(witness)
        #endif

        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 8))
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-returned")
        #endif

        // Tap an Atlantic writer card (Annie Lowrey -> canonical author_id) and confirm AuthorDetailView opens
        let annieCard = app.buttons["addSources.writerCard.8df202c2-0637-5d5e-b30d-9c378744d786"].firstMatch
        if !annieCard.waitForExistence(timeout: 4) {
            app.swipeUp()
        }
        XCTAssertTrue(annieCard.waitForExistence(timeout: 5), "Add Sources must expose the canonical Annie Lowrey writer card")
        annieCard.tap()
        let authorNavigationBar = app.navigationBars["Annie Lowrey"].firstMatch
        XCTAssertTrue(authorNavigationBar.waitForExistence(timeout: 6), "Tapping a writer card must open AuthorDetailView for that canonical writer")

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
    }

    #if targetEnvironment(simulator)
    @MainActor
    private func captureBeforeStrictPicker(_ witness: AddSourcesRunnerWitness) {
        witness.mark("screen-capture-begin")
        // The screen, not an accessibility-element screenshot or debug hierarchy.
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Add Sources before strict picker query"
        attachment.lifetime = .keepAlways
        add(attachment)
        witness.mark("strict-picker-begin")
    }
    #endif

}


#if targetEnvironment(simulator)
/// Observe the app on a runner queue independent from the blocked XCTest query.
private final class AddSourcesRunnerWitness {
    private let route: String
    private var tokens: [Int32] = []

    @MainActor
    init(app: XCUIApplication, route: String) {
        self.route = route
        let nonce = UUID().uuidString
        let prefix = "app.readerpod.test.addsources." + nonce.lowercased()
        let queue = DispatchQueue(label: "app.readerpod.tests.addsources.witness")
        for event in ["runner-probe", "root-appeared", "surface-appeared", "hydrate-begin", "hydrate-finished", "main-beat"] {
            var token: Int32 = 0
            let status = (prefix + "." + event).withCString { name in
                notify_register_dispatch(name, &token, queue) { _ in
                    Self.write(route: route, event: event)
                }
            }
            if status == 0 { tokens.append(token) }
            else { Self.write(route: route, event: "registration-failed:" + event) }
        }
        mark("runner-registered")
        _ = (prefix + ".runner-probe").withCString { notify_post($0) }
        app.launchEnvironment["READERPOD_TEST_ADD_SOURCES_HEARTBEAT"] = nonce
    }

    func mark(_ event: String) {
        Self.write(route: route, event: event)
    }

    func stop() {
        mark("runner-finished")
        for token in tokens { _ = notify_cancel(token) }
        tokens.removeAll()
    }

    nonisolated private static func write(route: String, event: String) {
        // Fixed event labels and monotonic time only; no user data, request, or nonce.
        let uptime = ProcessInfo.processInfo.systemUptime
        let line = "READERPOD_ADD_SOURCES_WITNESS route=\(route) event=\(event) uptime=\(uptime)\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}
#endif

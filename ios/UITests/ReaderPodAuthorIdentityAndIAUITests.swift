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
    func testInboxConsolidatedAddSources_AndTabSeparation_AndCleanDismiss() throws {
        let stub = try FeedDirectoryTestHTTPStub()
        defer { stub.stop() }
        stub.configure(app: app)
        app.launchArguments = ["--acceptance-screen", "inbox"]
        #if targetEnvironment(simulator)
        let witness = AddSourcesRunnerWitness(app: app, route: "inbox-consolidated")
        defer { witness.stop() }
        #endif
        app.launch()

        let entryControl = app.buttons.matching(
            NSPredicate(format: "identifier == 'inbox.toolbar.followingButton' OR identifier == 'inbox.emptyState.addFeedsButton'")
        ).firstMatch
        XCTAssertTrue(
            entryControl.waitForExistence(timeout: 8),
            "Feeds must show either the Following toolbar button or the empty-state Add Source CTA"
        )

        // Permanent regression lock: + Add Sources lives inside Following (and empty-state CTA), never on the Feeds toolbar.
        let toolbarAddBtn = app.buttons["inbox.toolbar.addSourcesButton"].firstMatch
        XCTAssertFalse(toolbarAddBtn.exists, "Feeds toolbar must not show redundant + Add Sources button")

        let followingBtn = app.buttons["inbox.toolbar.followingButton"].firstMatch
        let emptyStateAddBtn = app.buttons["inbox.emptyState.addFeedsButton"].firstMatch
        let returnAnchor: XCUIElement
        if followingBtn.exists {
            followingBtn.tap()
            let followingAddBtn = app.buttons["following.toolbar.addSourcesButton"].firstMatch
            XCTAssertTrue(followingAddBtn.waitForExistence(timeout: 6), "Following toolbar must expose + Add Sources trigger")
            followingAddBtn.tap()
            returnAnchor = followingAddBtn
        } else {
            XCTAssertTrue(emptyStateAddBtn.exists, "Empty Feeds must expose primary Add Source CTA")
            emptyStateAddBtn.tap()
            returnAnchor = emptyStateAddBtn
        }
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-begin")
        #endif

        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        let doneBtn = app.buttons["addSources.doneButton"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 6), "Unified Add Sources sheet must open cleanly")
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

        // Switch back to Feeds and dismiss cleanly
        let feedsSegment = tabPicker.buttons["Feeds"]
        XCTAssertTrue(feedsSegment.waitForExistence(timeout: 4))
        feedsSegment.tap()

        doneBtn.tap()
        XCTAssertTrue(returnAnchor.waitForExistence(timeout: 5), "Dismissing Add Sources must return cleanly")

        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
    }

    @MainActor
    func testInboxToFollowingPush_AndSharedAddSourcesSheet() throws {
        let stub = try FeedDirectoryTestHTTPStub()
        defer { stub.stop() }
        stub.configure(app: app)
        app.launchArguments = ["--acceptance-screen", "inbox"]
        #if targetEnvironment(simulator)
        let witness = AddSourcesRunnerWitness(app: app, route: "inbox-following")
        defer { witness.stop() }
        #endif
        app.launch()

        let followingBtn = app.buttons["inbox.toolbar.followingButton"].firstMatch
        let toolbarAddBtn = app.buttons["inbox.toolbar.addSourcesButton"].firstMatch
        if !followingBtn.waitForExistence(timeout: 4) {
            // Empty Feeds hides the empty Following button until at least one source is followed;
            // following a starter feed must also keep the Popular list visible (P0-1) and reveal Following.
            XCTAssertFalse(toolbarAddBtn.exists, "Empty Feeds toolbar must not show redundant + Add Sources button")
            let starterFollow = app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH 'feedDirectory.followButton.'")
            ).firstMatch
            XCTAssertTrue(starterFollow.waitForExistence(timeout: 6), "Empty Feeds must show starter Popular feeds")
            starterFollow.tap()
        }
        XCTAssertTrue(followingBtn.waitForExistence(timeout: 6), "Following toolbar button must appear once a source is followed")
        XCTAssertFalse(toolbarAddBtn.exists, "Populated Feeds toolbar must not show redundant + Add Sources button")
        followingBtn.tap()

        let followingAddBtn = app.buttons["following.toolbar.addSourcesButton"].firstMatch
        XCTAssertTrue(followingAddBtn.waitForExistence(timeout: 6), "Following screen must expose shared + Add Sources trigger")

        // Following + opens the EXACT SAME unified Add Sources sheet
        followingAddBtn.tap()
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-begin")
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
        let stub = try FeedDirectoryTestHTTPStub()
        defer { stub.stop() }
        stub.configure(app: app)
        app.launchArguments = ["--acceptance-screen", "add_sources"]
        #if targetEnvironment(simulator)
        let witness = AddSourcesRunnerWitness(app: app, route: "writers-direct")
        defer { witness.stop() }
        #endif
        app.launch()
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-begin")
        #endif

        let tabPicker = app.segmentedControls["addSources.tabPicker"].firstMatch
        XCTAssertTrue(tabPicker.waitForExistence(timeout: 8))
        #if targetEnvironment(simulator)
        witness.mark("strict-picker-returned")
        #endif

        // Switch to the Writers category chip in the dynamic multi-language Add Sources view
        let writersChip = app.buttons["addSources.categoryChip.writers"].firstMatch
        XCTAssertTrue(writersChip.waitForExistence(timeout: 5), "Add Sources must expose the Writers category chip")
        writersChip.tap()

        // Tap a live dynamic writer card (canonical author_id) and confirm AuthorDetailView opens
        let writerCard = app.buttons["addSources.writerCard.\(FeedDirectoryTestHTTPStub.sampleWriterAuthorID)"].firstMatch
        if !writerCard.waitForExistence(timeout: 4) {
            app.swipeUp()
        }
        XCTAssertTrue(writerCard.waitForExistence(timeout: 6), "Add Sources must expose the live dynamic writer card")
        writerCard.tap()
        let authorHeading = app.staticTexts["author.header.name"].firstMatch
        XCTAssertTrue(authorHeading.waitForExistence(timeout: 6), "Tapping a writer card must show the author profile heading")
        XCTAssertEqual(authorHeading.label, FeedDirectoryTestHTTPStub.sampleWriterName, "The selected card must open the canonical writer")

        let subtitle = app.staticTexts["author.header.subtitle"].firstMatch
        XCTAssertTrue(subtitle.wait(for: \.label, toEqual: "Published on ada.example.org", timeout: 6))
        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)

        app.navigationBars.buttons.firstMatch.tap()
        let grace = app.buttons["addSources.writerCard.22222222-3333-5444-8555-666666666666"].firstMatch
        XCTAssertTrue(grace.wait(for: \.isHittable, toEqual: true, timeout: 6))
        grace.tap()
        XCTAssertTrue(authorHeading.wait(for: \.label, toEqual: "Grace Example", timeout: 6))
        XCTAssertTrue(subtitle.wait(for: \.label, toEqual: "Published on grace.example.org", timeout: 6))
        try app.performAccessibilityAudit(for: Self.deterministicAuditTypes)
    }


}


#if targetEnvironment(simulator)
/// Observe loopback datagrams on a runner queue separate from XCTest's AX calls.
private final class AddSourcesRunnerWitness {
    private let route: String
    private var receiver: (any DispatchSourceRead)?

    @MainActor
    init(app: XCUIApplication, route: String) {
        self.route = route
        let descriptor = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { mark("registration-failed"); return }
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            _ = Darwin.close(descriptor)
            mark("registration-failed")
            return
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, size)
            }
        }
        let assigned = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(descriptor, $0, &size)
            }
        }
        let port = UInt16(bigEndian: address.sin_port)
        guard bound == 0, assigned == 0, port > 0 else {
            _ = Darwin.close(descriptor)
            mark("registration-failed")
            return
        }
        let nonce = UUID().uuidString
        let prefix = nonce + "|"
        let allowed: Set<String> = ["runner-probe", "root-appeared", "surface-appeared",
                                    "hydrate-begin", "hydrate-finished", "main-beat"]
        let queue = DispatchQueue(label: "app.readerpod.tests.addsources.witness")
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let receive: @Sendable () -> Void = {
            var buffer = [UInt8](repeating: 0, count: 128)
            for _ in 0..<32 {
                let count = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.recv(descriptor, bytes.baseAddress, bytes.count, 0)
                }
                guard count > 0 else { break }
                let packet = String(decoding: buffer.prefix(count), as: UTF8.self)
                guard packet.hasPrefix(prefix) else { continue }
                let event = String(packet.dropFirst(prefix.count))
                guard allowed.contains(event) else { continue }
                Self.write(route: route, event: event)
            }
        }
        let close: @Sendable () -> Void = { _ = Darwin.close(descriptor) }
        source.setEventHandler(handler: receive)
        source.setCancelHandler(handler: close)
        receiver = source
        source.resume()
        mark("runner-registered")

        // Verify the locally bound receiver before interpreting app-origin events.
        let probe = Data((prefix + "runner-probe").utf8)
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                probe.withUnsafeBytes { bytes in
                    Darwin.sendto(descriptor, bytes.baseAddress, bytes.count, 0, destination, size)
                }
            }
        }
        app.launchEnvironment["READERPOD_TEST_ADD_SOURCES_HEARTBEAT"] = nonce
        app.launchEnvironment["READERPOD_TEST_ADD_SOURCES_PORT"] = String(port)
    }

    func mark(_ event: String) {
        Self.write(route: route, event: event)
    }

    func stop() {
        mark("runner-finished")
        receiver?.cancel()
        receiver = nil
    }

    nonisolated private static func write(route: String, event: String) {
        // Fixed event labels and monotonic time only; no user data, request, or nonce.
        let uptime = ProcessInfo.processInfo.systemUptime
        let line = "READERPOD_ADD_SOURCES_WITNESS route=\(route) event=\(event) uptime=\(uptime)\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }
}
#endif

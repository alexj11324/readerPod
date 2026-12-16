import XCTest
#if DEBUG
import Vision
#endif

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

    // MARK: - Page 1: Correct an invalid address, then save using the isolated HTML adapter.

    @MainActor
    func testPage01_SaveLink_InvalidAlert_And_RealURL() throws {
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", "queue"]
        app.launch()
        let add = app.buttons["queue.saveLink"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.tap()
        let field = app.descendants(matching: .any)["queue.link.input"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        let save = app.buttons["queue.link.confirm"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        field.tap()
        field.typeText("not-a-url")
        let validation = app.descendants(matching: .any)["queue.link.invalid"].firstMatch
        XCTAssertTrue(validation.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        XCTAssertEqual(field.value as? String, "not-a-url")
        snap("p01_invalid_link")
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 9))
        field.typeText("https://readerpod.invalid/save-link-fixture")
        XCTAssertTrue(save.isEnabled)
        snap("p01_valid_url_typed")
        save.tap()
        XCTAssertEqual(waitForElementToDisappear(field, timeout: 6), .completed)
        let result = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@", "A Synthetic Snow Survey"
        )).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        snap("p01_after_save")
    }

    // MARK: - Page 2: Queue Overflow -> Import Library & Save From Computer

    @MainActor
    func testPage02_Queue_ImportLibrary_And_DesktopSheet() throws {
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", "queue"]
        app.launch()
        waitForForegroundReady(timeout: 10)

        let moreBtn = app.buttons["More Queue options"].firstMatch
        let fallbackMore = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        let menuTrigger = moreBtn.waitForExistence(timeout: 10) ? moreBtn : fallbackMore
        XCTAssertTrue(menuTrigger.waitForExistence(timeout: 8), "Queue overflow menu button should exist")
        menuTrigger.tap()

        let importBtn = app.buttons["Import a library"].firstMatch
        let importVisible = importBtn.waitForExistence(timeout: 4)
        snap("p02_queue_menu")

        if importVisible {
            importBtn.tap()
            let importFileBtn = app.buttons["Import File"]
            XCTAssertTrue(importFileBtn.waitForExistence(timeout: 5), "Real Import File button should exist")
            snap("p02_import_sheet")
            XCTAssertFalse(app.buttons["Email Me Instructions"].exists, "Fake Email Me Instructions button must not exist")
            let doneBtn = app.buttons["Done"].firstMatch
            if doneBtn.exists {
                doneBtn.tap()
                waitForElementToDisappear(importFileBtn, timeout: 4)
            } else {
                app.swipeDown()
            }
        }
    }

    // MARK: - Page 3: Device-global connections cannot reappear as live.

    @MainActor
    func testPage03_GmailRouteShowsUnavailabilityRatherThanALegacyConnection() throws {
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", "gmail_connect"]
        app.launch()
        waitForForegroundReady(timeout: 6)
        let unavailable = app.staticTexts["Gmail Sync Unavailable"]
        XCTAssertTrue(unavailable.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Connect Gmail"].exists)
        XCTAssertFalse(app.buttons["Continue with Google"].exists)
        XCTAssertFalse(app.buttons["Manage Gmail Sync"].exists)
        snap("p03_gmail_unavailable")
    }

    // MARK: - Page 4: Discover -> Love It / Save Action

    @MainActor
    private func requireContractValue(_ expected: String, in element: XCUIElement) {
        let matching = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", expected), object: element
        )
        let result = XCTWaiter.wait(for: [matching], timeout: 6)
        if element.identifier == "discover.contract.requests" {
            print("Gesture trace: \(element.label), requests=\(element.value as? String ?? "-")")
        }
        XCTAssertEqual(result, .completed, "Expected \(expected); received \(element.value as? String ?? "none")")
        XCTAssertEqual(element.value as? String, expected)
    }

    @MainActor
    func testPage04_Discover_LoveAndSave() throws {
        #if DEBUG
        // Disposable, signed-out test installation only. Release never launches this fixture.
        app.launchArguments = [
            "--isolated-reader-qa", "--acceptance-screen", "discover", "--discover-offline-contract",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        XCTAssertEqual(waitForForegroundReady(timeout: 10), .completed)
        let menu = app.buttons.matching(identifier: "discover.card.moreOptions").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8), "The seeded Discover card is required")
        XCTAssertEqual(menu.label, "More options for A synthetic reading")
        XCTAssertTrue(app.staticTexts["Top Picks"].firstMatch.waitForExistence(timeout: 3))
        snap("p04_discover")
        menu.tap()
        let like = app.buttons["Recommend More Like This"].firstMatch
        XCTAssertTrue(like.waitForExistence(timeout: 4), "Like must be actionable")
        snap("p04_discover_menu")
        like.tap()
        XCTAssertEqual(waitForElementToDisappear(like, timeout: 4), .completed)

        let target = "https://readerpod.invalid/offline-story|top_picks"
        let signals = app.staticTexts["discover.contract.signals"].firstMatch
        XCTAssertTrue(signals.waitForExistence(timeout: 4))
        requireContractValue("thumbs_up|\(target)", in: signals)
        snap("p04_discover_after_love")
        menu.tap()
        let save = app.buttons["Save to Queue"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 4), "Save must be actionable")
        save.tap()
        XCTAssertEqual(waitForElementToDisappear(save, timeout: 4), .completed)
        requireContractValue("thumbs_up|\(target),save|\(target)", in: signals)

        let read = app.buttons["discover.contract.read"].firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 4))
        read.tap()
        let receipt = app.staticTexts["discover.contract.receipt"].firstMatch
        XCTAssertTrue(receipt.waitForExistence(timeout: 4))
        requireContractValue(
            "queue|contract-work|https://readerpod.invalid/offline-story|Local paragraph", in: receipt
        )
        menu.tap()
        XCTAssertTrue(app.buttons["Archive"].firstMatch.waitForExistence(timeout: 4))
        XCTAssertFalse(save.exists, "Reloaded card must no longer offer Save")
        snap("p04_discover_saved_and_reloaded")
        #else
        XCTFail("Page 04 requires an isolated Debug build")
        #endif
    }

    // MARK: - Page 4: local rendered-frame contract (not production telemetry)

    @MainActor
    private func checkPullFrame(_ scenario: String, requires: [String], excludes: [String], stockSwipe: Bool = false) throws {
        #if DEBUG
        app.launchArguments = [
            "--isolated-reader-qa", "--acceptance-screen", "discover", "--discover-offline-contract",
            "--discover-frame-case", scenario, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()
        XCTAssertEqual(waitForForegroundReady(timeout: 10), .completed)
        let trail = app.staticTexts["discover.contract.requests"].firstMatch
        XCTAssertTrue(trail.waitForExistence(timeout: 5), "Isolated contract host required")
        requireContractValue("I", in: trail)

        @MainActor
        func requireVisible(_ present: [String], excluding absent: [String]) throws -> ContinuousClock.Instant {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(10))
            // Synthetic fixture only. No screenshot attachment, storage, or analytics call.
            // An accessibility label on a hidden or occluded card is not sufficient.
            for _ in 0..<10 where clock.now < deadline {
                guard app.state == .runningForeground, trail.exists else {
                    XCTFail("Lost isolated Discover foreground before screen proof")
                    return clock.now
                }
                let pixels = try XCTUnwrap(app.screenshot().image.cgImage)
                let captured = clock.now
                let recognize = VNRecognizeTextRequest()
                recognize.recognitionLanguages = ["en-US"]
                recognize.usesLanguageCorrection = false
                try VNImageRequestHandler(cgImage: pixels, options: [:]).perform([recognize])
                let words = (recognize.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: " ").lowercased().filter(\.isLetter)
                if present.allSatisfy({ words.contains($0) }) && absent.allSatisfy({ !words.contains($0) }) {
                    return captured
                }
            }
            let frame = XCTAttachment(screenshot: app.screenshot())
            frame.name = "isolated-pull-" + scenario
            frame.lifetime = .deleteOnSuccess
            add(frame)
            XCTFail("No verified terminal frame in \(scenario)")
            return clock.now
        }

        _ = try requireVisible(["ambermeadow"], excluding: ["silvercoast", "unabletoload", "nothingnew"])
        let scroll = app.descendants(matching: .any)["discover.feed"].firstMatch
        // A native List can report an unhittable midpoint in the blank area
        // below a short feed. Assert the actual cell and the whole drag path.
        XCTAssertTrue(scroll.exists)
        let card = app.buttons.matching(NSPredicate(format: "label == %@", "More options for Amber Meadow")).firstMatch
        XCTAssertTrue(card.isHittable)
        let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.26))
        let end = start.withOffset(CGVector(dx: 0, dy: 360))
        XCTAssertTrue(scroll.frame.contains(start.screenPoint) && scroll.frame.contains(end.screenPoint))
        let began = ContinuousClock().now
        if stockSwipe {
            scroll.swipeDown()
        } else {
            start.press(forDuration: 0.05, thenDragTo: end,
                        withVelocity: XCUIGestureVelocity(rawValue: 340), thenHoldForDuration: 0)
        }
        requireContractValue("IP", in: trail)
        let captured = try requireVisible(requires, excluding: excludes)
        let status = app.descendants(matching: .any)["discover.refreshStatus"].firstMatch
        if scenario == "replacement" {
            let button = app.buttons.matching(NSPredicate(format: "label == %@", "More options for Silver Coast")).firstMatch
            XCTAssertTrue(button.isHittable, "The new article must also be actionable")
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Amber Meadow")).firstMatch.exists)
            XCTAssertFalse(status.exists)
        } else if scenario == "offline" {
            XCTAssertTrue(status.exists)
        }
        XCTAssertEqual(trail.value as? String, "IP", "Repeated request on one pull")
        // Includes gesture and XCTest polling; not customer p95 or first-frame latency.
        XCTAssertLessThan(began.duration(to: captured), .seconds(18), "Bounded offline pull")
        #else
        XCTFail("Requires isolated Debug build")
        #endif
    }

    @MainActor
    func testPage04_RefreshButtonAndPullRetainErrorAtAccessibilitySize() throws {
        #if DEBUG
        app.launchArguments = [
            "--isolated-reader-qa", "--acceptance-screen", "discover", "--discover-offline-contract",
            "--discover-frame-case", "offline", "--discover-accessibility-size",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
        ]
        app.launch()
        XCTAssertEqual(waitForForegroundReady(timeout: 10), .completed)
        let trail = app.staticTexts["discover.contract.requests"].firstMatch
        XCTAssertTrue(trail.waitForExistence(timeout: 5))
        requireContractValue("I", in: trail)

        let refresh = app.buttons["discover.refresh"].firstMatch
        XCTAssertEqual(refresh.label, "Refresh Discover")
        XCTAssertTrue(refresh.isHittable)
        refresh.tap()
        requireContractValue("IP", in: trail)

        let status = app.descendants(matching: .any)["discover.refreshStatus"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 4))
        XCTAssertFalse(status.waitForNonExistence(timeout: 4), "Cached error must remain available, not fade as a toast")

        // The status is readable static text, not a tap target. Verify paint
        // as well as accessibility presence, allowing large-text line wraps.
        let pixels = try XCTUnwrap(app.screenshot().image.cgImage)
        let recognize = VNRecognizeTextRequest()
        recognize.recognitionLanguages = ["en-US"]
        recognize.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: pixels, options: [:]).perform([recognize])
        let visible = (recognize.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased().filter(\.isLetter)
        XCTAssertTrue(visible.contains("offlineshowingyourlastselection"))
        XCTAssertTrue(visible.contains("ambermeadow"))

        let scroll = app.descendants(matching: .any)["discover.feed"].firstMatch
        XCTAssertTrue(scroll.exists && refresh.isHittable && scroll.frame.intersects(status.frame))
        // Drag a full viewport from the status row, well below the title bar.
        let start = status.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.25))
        let end = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.96))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.6)
        requireContractValue("IPP", in: trail)
        XCTAssertTrue(status.exists)
        XCTAssertTrue(refresh.isEnabled)
        #else
        XCTFail("Requires isolated Debug build")
        #endif
    }

    @MainActor
    func testPage04_WireViewportToolbarRefresh() throws {
        try verifyViewportAfterActivation([], toolbar: true)
    }

    @MainActor
    func testPage04_WireViewportRefresh() throws {
        try verifyViewportAfterActivation([])
    }

    @MainActor
    func testPage04_VisibleBeforeForeground() throws {
        try verifyViewportAfterActivation(["--wire-background"])
    }

    @MainActor
    func testPage04_HiddenTabDoesNotAcknowledge() throws {
        try verifyViewportAfterActivation(["--wire-hidden"])
    }

    @MainActor
    private func verifyViewportAfterActivation(
        _ delay: [String], toolbar: Bool = false, distance: CGFloat = 360, velocity: CGFloat = 340, originY: CGFloat = 0.26, nativeSwipe: Bool = false
    ) throws {
        #if DEBUG
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "DiscoverWireReplay", withExtension: "json"))
        // Bodies are captured by the mounted Worker → Django → PostgreSQL test,
        // never generated by this app. Select by physical device, not by the ACK
        // under test. Unsupported layouts must first earn an independent trace.
        let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        let profile: String
        switch (screen.width, screen.height) {
        case (1398, 2034): profile = "iphoneDuo"
        case (1206, 2622): profile = "iphone18Pro"
        case (1640, 2360): profile = "ipad11"
        default:
            XCTFail("No verified PG replay for \(screen.width)×\(screen.height)")
            return
        }
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(envelope["cases"] as? [String: [String: Any]])
        var selected = try XCTUnwrap(cases[profile])
        selected["initialHeaders"] = envelope["initialHeaders"]
        selected["initial"] = envelope["initial"]
        let expected = try XCTUnwrap(selected.removeValue(forKey: "selection") as? [String: [String]])
        let firstTags = try XCTUnwrap(expected["initial"]).sorted()
        let secondTags = try XCTUnwrap(expected["second"]).sorted()
        let wire = try JSONSerialization.data(withJSONObject: selected, options: [.withoutEscapingSlashes])
        let compressed = try (wire as NSData).compressed(using: .zlib)
        app.launchEnvironment["READERPOD_DISCOVER_TEST_DATA"] = compressed.base64EncodedString()
        app.launchArguments = [
            "--isolated-reader-qa", "--acceptance-screen", "discover", "--discover-offline-contract",
            "--discover-frame-case", "wire", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ] + delay
        app.launch()
        let trail = app.staticTexts["discover.contract.requests"].firstMatch
        XCTAssertTrue(trail.waitForExistence(timeout: 12))
        requireContractValue("I", in: trail)
        let more = app.buttons.matching(NSPredicate(format: "label == %@", "More options for Fixture story 031")).firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 6))
        XCTAssertTrue(more.isHittable)
        let state = app.buttons["discover.contract.activate"].firstMatch
        XCTAssertTrue(state.waitForExistence(timeout: 5))
        snap("wire_01_before")
        if !delay.isEmpty {
            requireContractValue(delay == ["--wire-hidden"] ? "off-active-0" : "on-inactive-0", in: state)
            state.tap()
        }
        let tags = app.buttons["discover.contract.read"].firstMatch
        let timing = app.staticTexts["discover.contract.receipt"].firstMatch
        func assertVisible(_ expected: [String]) {
            requireContractValue("on-active-\(expected.count)", in: state)
            requireContractValue(expected.joined(separator: ","), in: tags)
            print("Native visible tags \(profile): \(expected.joined(separator: ","))")
        }
        func pull() {
            if toolbar {
                let button = app.buttons["Refresh Discover"].firstMatch
                XCTAssertTrue(button.isHittable)
                button.tap()
                return
            }
            let scroll = app.descendants(matching: .any)["discover.feed"].firstMatch
            if nativeSwipe {
                print("Standard downward swipe velocity .slow on frame \(scroll.frame)")
                scroll.swipeDown(velocity: .slow)
                return
            }
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: originY))
            print("Drag origin \(start.screenPoint) scroll frame \(scroll.frame) distance \(distance), velocity \(velocity)")
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: distance)),
                        withVelocity: XCUIGestureVelocity(rawValue: velocity), thenHoldForDuration: 0)
        }
        func moreButton(_ story: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(
                format: "label == %@", "More options for Fixture story " + story
            )).firstMatch
        }
        func assertRemoved(_ values: [String]) throws {
            for value in values {
                let numeric = try XCTUnwrap(Int(value, radix: 16))
                // Synthetic fixtures normalize tags 1–24 to stories 031…048;
                // the remaining fresh cards 25–27 use 080…082.
                let title = String(format: "%03x", numeric <= 24 ? numeric + 0x30 : numeric - 25 + 0x80)
                XCTAssertFalse(moreButton(title).exists, "Previously visible \(title) reappeared")
            }
        }
        assertVisible(firstTags)
        pull()
        requireContractValue("IP", in: trail)
        snap("wire_02_after")
        let next = moreButton("032")
        XCTAssertTrue(next.waitForExistence(timeout: 6))
        XCTAssertTrue(next.isHittable)
        try assertRemoved(firstTags)
        assertVisible(secondTags)
        pull()
        requireContractValue("IPP", in: trail)
        let third = moreButton("033")
        XCTAssertTrue(third.waitForExistence(timeout: 6))
        XCTAssertTrue(third.isHittable)
        try assertRemoved(firstTags + secondTags)
        snap("wire_03_after")
        let measurements = try XCTUnwrap(timing.value as? String)
        let observed = measurements.split(separator: ",").compactMap { Double($0) }
        XCTAssertEqual(observed.count, 3)
        XCTAssertTrue(observed.allSatisfy { $0.isFinite && $0 >= 0 })
        print("Synthetic request-to-visible milliseconds \(profile) delay=\(delay): \(measurements)")
        #else
        XCTFail("Requires isolated Debug build")
        #endif
    }

    @MainActor
    func testPage04_PullReplacement() throws {
        try checkPullFrame("replacement", requires: ["silvercoast"], excludes: ["ambermeadow", "offline"])
    }

    @MainActor
    func testPage04_StandardScrollViewShort() throws { try calibrateNativePull("--native-control", long: false) }
    @MainActor
    func testPage04_StandardScrollViewLong() throws { try calibrateNativePull("--native-control", long: true) }
    @MainActor
    func testPage04_StandardListShort() throws { try calibrateNativePull("--native-list-control", long: false) }
    @MainActor
    func testPage04_StandardListLong() throws { try calibrateNativePull("--native-list-control", long: true) }
    @MainActor
    func testPage04_StockSwipeReplacement() throws { try calibrateNativePull("--readerpod", long: false) }

    @MainActor func testPage04_PairedStockListLong() throws { try pairedStockList([]) }
    @MainActor func testPage04_PairedStockListShort() throws { try pairedStockList(["--control-short"]) }
    @MainActor func testPage04_PairedStockInlineTitle() throws { try pairedStockList(["--stock-compact-title"]) }

    @MainActor
    private func pairedStockList(_ extra: [String]) throws {
        app.launchArguments = [
            "--isolated-reader-qa", "--acceptance-screen", "discover", "--discover-offline-contract", "--paired-native-list",
            "--discover-frame-case", "replacement", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ] + extra
        app.launch()
        let trail = app.staticTexts["discover.contract.requests"].firstMatch
        XCTAssertTrue(trail.waitForExistence(timeout: 12))
        requireContractValue("I", in: trail)
        let list = app.descendants(matching: .any)["control.paired-list"].firstMatch
        // A List is not a tappable cell; the visible row must be hittable.
        // Keep precisely the same list-relative origin used on Discover.
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        let first = app.staticTexts["Round 1 • Item 0"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 5) && first.isHittable)
        for i in 1...2 {
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.26))
            print("Native paired control \(extra), pass \(i), origin \(start.screenPoint), frame \(list.frame)")
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 360)),
                        withVelocity: XCUIGestureVelocity(rawValue: 500), thenHoldForDuration: 0)
            requireContractValue(i == 1 ? "IP" : "IPP", in: trail)
            let top = app.staticTexts["Round \(i + 1) • Item 0"].firstMatch
            XCTAssertTrue(top.waitForExistence(timeout: 3) && top.isHittable)
            snap("matched_control_\(i)")
        }
    }

    @MainActor
    private func calibrateNativePull(_ scenario: String, long: Bool, firstDrag: Bool = false, nativeSwipe: Bool = false) throws {
        app.launchArguments = [
            "--isolated-reader-qa", "--acceptance-screen", "discover", "--discover-offline-contract",
            "--discover-frame-case", "replacement", scenario, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ] + (long ? ["--control-long"] : [])
        app.launch()
        let trail = app.staticTexts["discover.contract.requests"].firstMatch
        XCTAssertTrue(trail.waitForExistence(timeout: 12))
        requireContractValue("I", in: trail)
        let scroll = scenario == "--native-list-control"
            ? app.descendants(matching: .any)["control.native-list"].firstMatch
            : (scenario == "--readerpod" ? app.descendants(matching: .any)["discover.feed"].firstMatch : app.scrollViews.firstMatch)
        XCTAssertTrue(scroll.waitForExistence(timeout: 4))
        // Same origin and drag API for each control. No custom gesture or
        // holding at the end. Never count a miss as an actual refresh.
        func drag(_ dy: CGFloat, from y: CGFloat) throws -> Bool {
            let start = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: y))
            XCTAssertTrue(app.frame.contains(CGPoint(x: start.screenPoint.x, y: start.screenPoint.y + dy)))
            if nativeSwipe {
                print("Standard downward swipe velocity .slow on frame \(scroll.frame)")
                scroll.swipeDown(velocity: .slow)
            } else {
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: dy)),
                            withVelocity: XCUIGestureVelocity(rawValue: firstDrag ? 340 : 500), thenHoldForDuration: 0)
            }
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "IP"), object: trail)
            _ = XCTWaiter.wait(for: [changed], timeout: 1.3)
            let result = try XCTUnwrap(trail.value as? String)
            let label = trail.label
            print("Native threshold \(scenario) long=\(long) dy=\(dy) origin=\(start.screenPoint), \(label), requests=\(result)")
            XCTAssertTrue(["I", "IP"].contains(result), "Double or extra activation")
            XCTAssertTrue(label.hasSuffix(result == "IP" ? "callback=1" : "callback=0"), "A callback was lost")
            return result == "IP"
        }
        if long && !firstDrag {
            let upwards = try drag(-300, from: 0.69)
            XCTAssertFalse(upwards)
            let partial = try drag(128, from: 0.26)
            XCTAssertFalse(partial, "A pull in the middle of content must not refresh")
            // Return to the top without invoking refresh.
            let first = app.statusBars.firstMatch
            if first.exists && first.isHittable {
                first.tap()
            } else {
                app.terminate()
                app.launch()
                requireContractValue("I", in: trail)
            }
        }
        var activated = false
        for distance: CGFloat in (firstDrag ? [360] : [260, 360, 410]) {
            if try drag(distance, from: 0.26) {
                activated = true
                break
            }
        }
        XCTAssertTrue(activated, "No system callback at an ordinary reachable drag distance")
        if scenario == "--readerpod" {
            let new = app.buttons.matching(NSPredicate(format: "label == %@", "More options for Silver Coast")).firstMatch
            XCTAssertTrue(new.waitForExistence(timeout: 5) && new.isHittable)
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Amber Meadow")).firstMatch.exists)
        }
        snap("native_pull_" + scenario)
    }

    @MainActor func testPage04_DefaultNativeListSwipe() throws {
        try calibrateNativePull("--native-list-control", long: true, firstDrag: true, nativeSwipe: true)
    }
    @MainActor func testPage04_DefaultNativeInlineSwipe() throws {
        try calibrateNativePull("--native-inline-control", long: true, firstDrag: true, nativeSwipe: true)
    }
    @MainActor func testPage04_DefaultWireListSwipe() throws {
        try verifyViewportAfterActivation([], nativeSwipe: true)
    }

    @MainActor func testPage04_FirstPullInlineScroll() throws {
        try calibrateNativePull("--native-inline-control", long: true, firstDrag: true)
    }
    @MainActor func testPage04_FirstPullStandardScroll() throws {
        try calibrateNativePull("--native-control", long: true, firstDrag: true)
    }
    @MainActor func testPage04_FirstPullStandardList() throws {
        try calibrateNativePull("--native-list-control", long: true, firstDrag: true)
    }
    @MainActor func testPage04_FirstPullShortFeed() throws {
        try calibrateNativePull("--readerpod", long: false, firstDrag: true)
    }
    @MainActor func testPage04_FirstPullFromSectionHeader() throws {
        try verifyViewportAfterActivation([], originY: 0.16)
    }

    @MainActor func testPage04_NativeWireViewportRefresh() throws {
        try verifyViewportAfterActivation([], distance: 360, velocity: 500)
    }

    @MainActor func testPage04_NativeVisibleBeforeForeground() throws {
        try verifyViewportAfterActivation(["--wire-background"], distance: 360, velocity: 500)
    }

    @MainActor func testPage04_NativeHiddenTabDoesNotAcknowledge() throws {
        try verifyViewportAfterActivation(["--wire-hidden"], distance: 360, velocity: 500)
    }

    @MainActor
    func testPage04_PullUnchanged() throws {
        try checkPullFrame("same", requires: ["ambermeadow"], excludes: ["silvercoast", "offline"])
    }

    @MainActor
    func testPage04_PullEmpty() throws {
        try checkPullFrame("empty", requires: ["nothingnewrightnow"], excludes: ["ambermeadow", "silvercoast"])
    }

    @MainActor
    func testPage04_PullInvalid() throws {
        try checkPullFrame("invalid", requires: ["unabletoloaddiscover", "tryagain"], excludes: ["ambermeadow"])
    }

    @MainActor
    func testPage04_PullDenied() throws {
        try checkPullFrame("denied", requires: ["unabletoloaddiscover", "signinagain"], excludes: ["ambermeadow"])
    }

    @MainActor
    func testPage04_PullRetained() throws {
        try checkPullFrame("offline", requires: ["ambermeadow", "offlineshowingyourlastselection"], excludes: ["silvercoast"])
    }

    @MainActor
    func testPage04_PullCancelled() throws {
        try checkPullFrame("cancelled", requires: ["ambermeadow"], excludes: ["silvercoast", "offline"])
    }

    // MARK: - Page 5: Search -> Real Query

    @MainActor
    func testPage05_Search_RealQuery() throws {
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", "search"]
        app.launch()

        let searchField = app.searchFields.firstMatch
        let fallbackField = app.textFields.firstMatch
        let field = searchField.waitForExistence(timeout: 5) ? searchField : fallbackField
        XCTAssertTrue(field.waitForExistence(timeout: 5), "Search field should appear")
        field.tap()
        field.typeText("river")

        let riverMatch = app.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] 'river'")).firstMatch
        XCTAssertTrue(riverMatch.waitForExistence(timeout: 6), "Search should return matching 'river' article")
        snap("p05_search_results")
    }

    // MARK: - Page 6: Reader -> Bilingual -> Audio Enhance Dialogue -> Folio

    @MainActor
    func testPage06_Reader_Bilingual_Audio_Folio() throws {
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", "reader_bilingual"]
        app.launch()

        let bilingualText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS '为什么书本并不奏效' OR label CONTAINS '河流'")
        ).firstMatch
        XCTAssertTrue(bilingualText.waitForExistence(timeout: 8), "Bilingual Chinese translation should render")
        snap("p06_reader_bilingual")

        // Tap Play -> Audio Mini Player -> Expand -> Enhance Dialogue
        let listenBtn = app.buttons["Listen to article"].firstMatch
        if listenBtn.waitForExistence(timeout: 4) {
            listenBtn.tap()
            let audioControl = app.buttons.matching(
                NSPredicate(format: "label CONTAINS[c] 'Pause' OR label CONTAINS[c] 'Play' OR label CONTAINS[c] 'Audio'")
            ).firstMatch
            _ = audioControl.waitForExistence(timeout: 4)
            snap("p06_audio_mini")
        }

        // Open Folio and ask a question
        let moreMenu = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'More' OR label CONTAINS[c] 'ellipsis'")).firstMatch
        let folioBtn = app.buttons["reader.toolbar.folio"].firstMatch
        let folioLabelBtn = app.buttons["Folio"].firstMatch
        if folioBtn.waitForExistence(timeout: 3) {
            folioBtn.tap()
        } else if folioLabelBtn.waitForExistence(timeout: 2) {
            folioLabelBtn.tap()
        } else if moreMenu.waitForExistence(timeout: 3) {
            moreMenu.tap()
            let folioMenu = app.buttons["Ask Folio"].firstMatch
            if folioMenu.waitForExistence(timeout: 3) { folioMenu.tap() }
        }

        let qBtn = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'argument' OR label CONTAINS[c] 'ideas'")).firstMatch
        if qBtn.waitForExistence(timeout: 5) {
            qBtn.tap()
            let answerIndicator = app.staticTexts.matching(
                NSPredicate(format: "label.length > 40")
            ).firstMatch
            _ = answerIndicator.waitForExistence(timeout: 6)
            XCTAssertFalse(
                app.staticTexts["Broader Editorial & Technical Context"].exists,
                "Fake self-referencing external link must never appear"
            )
            snap("p06_folio_answer")
        }
    }

    // MARK: - Page 7: Profile -> Settings -> Dynamic StoreKit Paywall

    @MainActor
    func testPage07_Profile_And_DynamicPaywall() throws {
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", "profile"]
        app.launch()

        let goProBtn = app.buttons.matching(
            NSPredicate(format: "label == 'Upgrade to Pro' OR label == 'Go Pro' OR label == 'Upgrade'")
        ).firstMatch
        XCTAssertTrue(goProBtn.waitForExistence(timeout: 6), "Go Pro / Upgrade button should exist")
        snap("p07_profile")

        goProBtn.tap()
        let paywallControl = app.buttons.matching(
            NSPredicate(format: "label CONTAINS[c] 'Restore' OR label CONTAINS[c] 'Subscribe' OR label CONTAINS[c] 'Continue' OR label CONTAINS[c] 'Close'")
        ).firstMatch
        _ = paywallControl.waitForExistence(timeout: 6)
        snap("p07_paywall")

        XCTAssertFalse(app.staticTexts["$7.49"].exists, "Hardcoded $7.49 must NEVER appear")
        XCTAssertFalse(app.staticTexts["$89.98 billed annually"].exists, "Hardcoded $89.98 must NEVER appear")
    }
}

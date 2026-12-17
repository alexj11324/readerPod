#if DEBUG
import XCTest

/// Native controls in the normal phone tabs / pad split view. The only
/// substituted boundary here is the uncredentialed, in-memory data source.
final class ReaderPodIsolatedJourneyUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor private func launch(_ screen: String?, _ arguments: String...) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [
            "--isolated-reader-qa", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ] + arguments
        if let screen { app.launchArguments += ["--acceptance-screen", screen] }
        app.launch()
        return app
    }

    @MainActor private func evidence(_ app: XCUIApplication, _ name: String) {
        let item = XCTAttachment(screenshot: app.screenshot())
        item.name = name
        item.lifetime = .keepAlways
        add(item)
    }

    @MainActor private func require(
        _ target: XCUIElement, _ message: String, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertTrue(target.waitForExistence(timeout: 8), message, file: file, line: line)
        XCTAssertTrue(target.isHittable, message, file: file, line: line)
    }

    @MainActor private func firstWithLabel(_ label: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", label)).firstMatch
    }

    @MainActor private func evidence(_ app: XCUIApplication, _ row: XCUIElement, _ name: String) {
        evidence(app, name)
        let label = XCTAttachment(string: row.label)
        label.name = name + " / AX label"
        label.lifetime = .keepAlways
        add(label)
    }

    @MainActor func testCuePlaybackEndAndExplicitReadAreSeparate() throws {
        let app = launch("queue", "--episode-library", "--short-recording")
        // A mini-player titled with the same episode is not a Queue entry.
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "Valley Signals", "Podcast"
        )).firstMatch
        try require(row, "Missing supplied recording")
        XCTAssertTrue(row.label.contains("Podcast") && row.label.contains("Unread"))
        XCTAssertFalse(row.label.contains("% read") || row.label.contains("min left"))
        evidence(app, row, "Episode · before")
        row.tap()
        let cue = firstWithLabel("steady crackle", app)
        try require(cue, "Missing second transcript cue")
        cue.tap()
        XCTAssertFalse(app.buttons["Transcribe Again"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        // iPad retains the source column alongside the reader. Its leading
        // control toggles the sidebar rather than navigating Back.
        if !row.exists || !row.isHittable {
            let back = app.navigationBars.buttons["BackButton"].firstMatch
            try require(back, "The compact reader needs its native Back button")
            back.tap()
        }
        try require(row, "Playing must not move to Read")
        let playing = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Playing", "Unread"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [playing], timeout: 6), .completed, row.label)
        evidence(app, row, "Episode · playing")
        let ended = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Finished listening"), object: row)
        XCTAssertEqual(XCTWaiter.wait(for: [ended], timeout: 17), .completed)
        XCTAssertTrue(row.label.contains("Unread") && !row.label.contains("% read"), row.label)
        evidence(app, row, "Episode · ended without reading")
        row.press(forDuration: 1.2)
        let read = app.buttons["Mark as Read"].firstMatch
        try require(read, "Explicit read must remain available after playback")
        read.tap()
        let picker = app.segmentedControls["queue.segment.picker"].firstMatch
        try require(picker.buttons["Read"].firstMatch, "Missing Read segment")
        picker.buttons["Read"].firstMatch.tap()
        try require(row, "Explicit complete was not recorded")
        XCTAssertTrue(row.label.contains("Read") && !row.label.contains("Unread"), row.label)
        evidence(app, row, "Episode · explicit read")
        row.press(forDuration: 1.2)
        let unread = app.buttons["Mark as Unread"].firstMatch
        try require(unread, "No explicit unread")
        unread.tap()
        picker.buttons["Unread"].firstMatch.tap()
        try require(row, "Unread did not return to the correct segment")
        XCTAssertTrue(row.label.contains("Unread"), row.label)
        evidence(app, row, "Episode · explicit unread")
    }

    @MainActor private func reveal(_ target: XCUIElement, in app: XCUIApplication) throws {
        for _ in 0..<7 {
            if target.exists && target.isHittable { return }
            app.swipeUp()
        }
        try require(target, "The requested row can't be reached by ordinary scrolling")
    }

    @MainActor func testGuestReceiptStatusAndSignIn() throws {
        let app = launch("profile")
        let account = firstWithLabel("Account", app)
        try require(account, "No account entry")
        account.tap()
        let check = app.buttons["account.checkStoredRequest"].firstMatch
        try reveal(check, in: app)
        XCTAssertFalse(firstWithLabel("Deletion Status Unavailable", app).exists)
        XCTAssertFalse(app.buttons["account.deleteAccount"].firstMatch.exists)
        evidence(app, "Guest account · no protected-data warning")
    }

    @MainActor func testSpeechRegistryDoesNotOfferUnverifiedModels() throws {
        try checkAdditionalSpeechModels(launch("profile"))
    }

    @MainActor private func checkAdditionalSpeechModels(_ app: XCUIApplication) throws {
        let audio = firstWithLabel("Language & Audio", app)
        try reveal(audio, in: app)
        audio.tap()
        let status = app.staticTexts["speech.models.status"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 16))
        try reveal(status, in: app)
        XCTAssertEqual(status.label, "No additional speech models are available.")
        XCTAssertFalse(firstWithLabel("Self-hosted · Runpod", app).exists)
        for operation in ["tts", "stt"] {
            XCTAssertFalse(app.descendants(matching: .any)["speech.models." + operation].firstMatch.exists)
        }
        XCTAssertFalse(app.buttons["Play Sample"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        evidence(app, status, "Additional speech models are not offered")
        try reveal(firstWithLabel("Playback Speed", app), in: app)
    }

    @MainActor func testAccessibilityReaderAndEpisodeControlsStayReachable() throws {
        let app = launch("queue", "--bilingual-fixture",
                         "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL")
        let article = firstWithLabel("Glacier Notebook", app)
        try require(article, "Missing large text row")
        evidence(app, article, "AX5 Queue")
        article.tap()
        let summary = firstWithLabel("article summary", app)
        try reveal(summary, in: app)
        evidence(app, summary, "AX5 Summary")
        let translate = app.buttons["reader.header.translate"].firstMatch
        try reveal(translate, in: app)
        evidence(app, translate, "AX5 Translation")
    }

    @MainActor func testAccessibilityEpisodeOriginalAndStatusStayReachable() throws {
        let app = launch("queue", "--episode-library",
                         "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL")
        let row = firstWithLabel("Finding the Ridge", app)
        try reveal(row, in: app)
        evidence(app, row, "AX5 Queue · podcast")
        row.tap()
        let play = app.buttons["Play Original Audio"].firstMatch
        try reveal(play, in: app)
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        evidence(app, play, "AX5 Podcast · original")
    }

    @MainActor func testSavedEpisodeMediaAndOptInAreIndependent() throws {
        let app = launch("queue", "--episode-library")
        let row = firstWithLabel("Finding the Ridge", app)
        try require(row, "A saved podcast must be a Queue row")
        row.tap()
        let play = app.buttons["Play Original Audio"].firstMatch
        let generate = app.buttons["Generate Transcript"].firstMatch
        try require(play, "Audio is separate from reading the show notes")
        XCTAssertFalse(generate.exists, "Local audio is not evidence that the server verified no transcript.")
        evidence(app, "Available choices")
        play.tap()
        let pause = app.buttons["Pause Original Audio"].firstMatch
        try require(pause, "A real audio session must expose Pause")
        XCTAssertFalse(generate.exists, "Original playback must not begin transcription")
        pause.tap()
        try require(play, "Playback should pause")
    }

    @MainActor func testSuppliedTranscriptAndNoSourceAreDistinct() throws {
        let app = launch("queue", "--episode-library")
        let publisher = firstWithLabel("Valley Signals", app)
        try require(publisher, "Missing supplied transcript episode")
        publisher.tap()
        XCTAssertTrue(firstWithLabel("walked over the ice", app).waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Transcribe Again"].firstMatch.exists)
        evidence(app, "Supplied transcript")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let blank = firstWithLabel("Polar Stations", app)
        try require(blank, "Missing episode without audio")
        blank.tap()
        XCTAssertTrue(firstWithLabel("Original audio unavailable", app).waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["Play Original Audio"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        evidence(app, "No audio or transcript")
    }

    @MainActor private func paired(_ screen: String, actor: String, extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["READERPOD_SYNTHETIC_ACTOR"] = actor
        for key in ["RP_QA_VTT_START", "RP_QA_VTT_MIDDLE"] {
            if let fixture = ProcessInfo.processInfo.environment[key] { app.launchEnvironment[key] = fixture }
        }
        app.launchArguments = ["--isolated-reader-qa", "--acceptance-screen", screen,
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"] + extra
        app.launch()
        return app
    }

    // Each process opens a new local DB. The only bridge between actor A on
    // independent launches is the same synthetic service and private PG.
    @MainActor private func articlePass(_ app: XCUIApplication, suffix: String) throws {
        let start = firstWithLabel("Observation 1 for field note " + suffix, app)
        let end = firstWithLabel("a circle of chalk on the map", app)
        // Reader paragraphs are selectable text, not buttons. A TextView can
        // have visible text but no activation point; inspect its settled
        // onscreen frame instead of asking XCTest to synthesize a tap.
        let window = app.frame
        let viewport = CGRect(x: window.minX + 4, y: window.minY + 88,
                              width: window.width - 8, height: window.height - 176)
        func visibleParagraph(_ element: XCUIElement, terminal: Bool = false) -> Bool {
            guard element.exists else { return false }
            let frame = element.frame
            guard !frame.isEmpty, !frame.isInfinite else { return false }
            let seen = viewport.intersection(frame)
            return !seen.isNull && seen.width >= min(frame.width, 64) &&
                seen.height >= min(frame.height, 32) && (!terminal || frame.maxY <= viewport.maxY)
        }
        guard start.waitForExistence(timeout: 24) else { return XCTFail("No verified opening text") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !visibleParagraph(start), ContinuousClock.now < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        print("Opening paragraph viewport: \(viewport); first text: \(start.frame)")
        guard visibleParagraph(start) else {
            evidence(app, "Opening text not visible " + suffix)
            return XCTFail("Opening paragraph is outside the actual reader viewport")
        }
        XCTAssertFalse(visibleParagraph(end), "This long fixture must be traversed, not pre-completed")
        evidence(app, "Reading " + suffix + " beginning")
        let began = ContinuousClock().now
        var steps = 0
        // Deliberately move a partial screen at a time, as a human would;
        // actual foreground time, scroll-band and terminal checks remain live.
        for n in 1...38 {
            let point = app.coordinate(withNormalizedOffset: CGVector(dx: 0.47, dy: 0.78))
            let distance = min(app.frame.height * 0.51, 456)
            point.press(forDuration: 0.04, thenDragTo: point.withOffset(CGVector(dx: 0, dy: -distance)),
                        withVelocity: XCUIGestureVelocity(rawValue: 245), thenHoldForDuration: 0)
            steps = n
            if n == 5 { evidence(app, "Reading " + suffix + " middle") }
            if visibleParagraph(end, terminal: true) {
                break
            }
        }
        let elapsed = began.duration(to: .now)
        print("Reading fixture \(suffix), \(steps) foreground gestures, \(elapsed)")
        XCTAssertGreaterThanOrEqual(elapsed, .seconds(15))
        XCTAssertTrue(visibleParagraph(end, terminal: true), "No verified final paragraph")
        XCTAssertFalse(visibleParagraph(start), "Reader must actually traverse the long source")
        evidence(app, "Reading " + suffix + " closing paragraph")
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if !back.isHittable { app.swipeDown(velocity: .slow) }
        try require(back, "Reader does not expose a Back action")
        back.tap()
    }

    @MainActor func testMounted01ReadSaved() throws {
        let app = paired("queue", actor: "a")
        let title = firstWithLabel("Learning from a tiny robot 000", app)
        XCTAssertTrue(title.waitForExistence(timeout: 18))
        try reveal(title, in: app)
        title.tap()
        try articlePass(app, suffix: "000")
        let picker = app.segmentedControls["queue.segment.picker"].firstMatch
        try require(picker.buttons["Read"].firstMatch, "Queue status control did not return")
        picker.buttons["Read"].firstMatch.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 14))
        XCTAssertFalse(title.label.contains("Unread"))
        evidence(app, title, "A phone saved completion")
    }

    @MainActor func testMounted02ReadUnsaved() throws {
        let app = paired("discover", actor: "a")
        let title = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@",
            "Mapping old harbors 002", "More options", "Save "
        )).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 18))
        try reveal(title, in: app)
        evidence(app, "A phone unsaved opening")
        title.tap()
        try articlePass(app, suffix: "002")
        XCTAssertTrue(app.buttons["discover.refresh"].firstMatch.waitForExistence(timeout: 10))
        evidence(app, "A phone returned without Save")
    }

    @MainActor func testMounted03HistoryInIndependentStore() throws {
        let app = paired("profile", actor: "a")
        let recent = firstWithLabel("Recently read", app)
        try require(recent, "Missing Recently read")
        recent.tap()
        let saved = firstWithLabel("Learning from a tiny robot 000", app)
        let unsaved = firstWithLabel("Mapping old harbors 002", app)
        XCTAssertTrue(saved.waitForExistence(timeout: 18))
        XCTAssertTrue(unsaved.waitForExistence(timeout: 12))
        XCTAssertFalse(firstWithLabel("Observing the night sky", app).exists)
        evidence(app, "A independent store · saved and unsaved history")
    }

    @MainActor func testMountedRecentHistoryRestartsOnceWhenAnEarlierWindowChanges() throws {
        let app = paired("profile", actor: "a")
        let recent = firstWithLabel("Recently read", app)
        try require(recent, "Missing Recently read")
        recent.tap()
        let oldHead = firstWithLabel("Marsh notebook 000", app)
        XCTAssertTrue(oldHead.waitForExistence(timeout: 18))
        let more = app.buttons["Show earlier reading"].firstMatch
        func reachEarlierButton() throws {
            for _ in 0..<20 {
                if more.exists && more.isHittable { return }
                app.swipeUp(velocity: .fast)
            }
            XCTAssertTrue(more.isHittable, "Full first page must have an ordinary next action")
        }
        try reachEarlierButton()
        more.tap()
        // More could briefly still belong to the old page. Check the new
        // head at the top, then reach and use the replacement More control.
        for _ in 0..<20 {
            if firstWithLabel("Marsh notebook 001", app).isHittable { break }
            app.swipeDown(velocity: .fast)
        }
        try require(firstWithLabel("Marsh notebook 001", app), "Fresh window must show the next verified reading entry")
        XCTAssertFalse(oldHead.exists, "Deleted head of the old cursor must not reappear")
        try reachEarlierButton()
        more.tap()
        let tail = firstWithLabel("Marsh notebook 056", app)
        for _ in 0..<8 {
            if tail.exists && tail.isHittable { break }
            app.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(tail.isHittable)
        XCTAssertFalse(more.exists, "Genuine end has no additional token")
        evidence(app, tail, "Recently read · verified restart and earlier result")

        let other = paired("profile", actor: "b")
        let bRecent = firstWithLabel("Recently read", other)
        try require(bRecent, "Owner B history entry")
        bRecent.tap()
        XCTAssertTrue(firstWithLabel("Articles you spend time reading", other).waitForExistence(timeout: 12))
        XCTAssertFalse(firstWithLabel("Marsh notebook", other).exists)
    }

    @MainActor func testMounted04PolicyAfterReading() throws {
        let app = paired("discover", actor: "a")
        let visible = app.buttons["discover.card.moreOptions"].firstMatch
        XCTAssertTrue(visible.waitForExistence(timeout: 18))
        let titles = ["Mapping old harbors 002", "Learning from a tiny robot 000"]
        for title in titles { XCTAssertFalse(firstWithLabel(title, app).exists) }
        let first = visible.label
        let refresh = app.buttons["discover.refresh"].firstMatch
        try require(refresh, "No accessible refresh")
        refresh.tap()
        let changed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label != %@ AND label != ''", first), object: visible
        )
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 18), .completed)
        for title in titles { XCTAssertFalse(firstWithLabel(title, app).exists) }
        evidence(app, "A independent store · Discover excluded both")
    }

    @MainActor func testMounted05IsolatedPeerHistory() throws {
        let app = paired("profile", actor: "b")
        let recent = firstWithLabel("Recently read", app)
        try require(recent, "Missing Recently read")
        recent.tap()
        let noHistory = firstWithLabel("Articles you spend time reading", app)
        XCTAssertTrue(noHistory.waitForExistence(timeout: 18))
        for title in ["Mapping old harbors 002", "Learning from a tiny robot 000"] {
            XCTAssertFalse(firstWithLabel(title, app).exists)
        }
        evidence(app, "B independent history")
    }

    @MainActor func testMounted06ExplicitUnread() throws {
        let app = paired("queue", actor: "a")
        XCTAssertTrue(firstWithLabel("Listening across a field", app).waitForExistence(timeout: 18))
        let saved = firstWithLabel("Learning from a tiny robot 000", app)
        let unsaved = firstWithLabel("Mapping old harbors 002", app)
        XCTAssertFalse(unsaved.exists)
        let picker = app.segmentedControls["queue.segment.picker"].firstMatch
        let read = picker.buttons["Read"].firstMatch
        try require(read, "Read segment unavailable")
        read.tap()
        try require(saved, "Other device did not receive saved completion")
        XCTAssertFalse(unsaved.exists)
        evidence(app, saved, "A independent store · only saved article in Queue")
        let actions = app.buttons.matching(identifier: "queue.article.actions")
            .matching(NSPredicate(format: "label CONTAINS %@", "Learning from a tiny robot 000")).firstMatch
        try require(actions, "Missing labeled actions for Read item")
        actions.tap()
        let unread = app.buttons["Mark as Unread"].firstMatch
        try require(unread, "No explicit unread on second device")
        unread.tap()
        picker.buttons["Unread"].firstMatch.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 14))
        XCTAssertTrue(saved.label.contains("Unread"))
        evidence(app, saved, "A independent store · explicitly unread")
    }

    @MainActor func testMounted07UnreadReturned() throws {
        let app = paired("queue", actor: "a")
        let saved = firstWithLabel("Learning from a tiny robot 000", app)
        XCTAssertTrue(saved.waitForExistence(timeout: 18))
        XCTAssertTrue(saved.label.contains("Unread"))
        XCTAssertFalse(firstWithLabel("Mapping old harbors 002", app).exists)
        evidence(app, saved, "A fresh store · explicit unread received")
    }

    @MainActor func testMountedHideUndoSignedReceipt() throws {
        let app = paired("discover", actor: "a")
        let first = app.buttons["discover.card.moreOptions"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 18))
        let label = first.label
        XCTAssertFalse(label.isEmpty)
        first.tap()
        let hide = app.buttons["discover.hideItem"].firstMatch
        try require(hide, "A confirmed signed Hide capability should expose the single-item action")
        XCTAssertFalse(firstWithLabel("Less from", app).exists)
        evidence(app, hide, "Only the authorized target")
        hide.tap()
        let undo = app.buttons["Undo"].firstMatch
        try require(undo, "Undo requires a matching server receipt")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch.exists)
        evidence(app, undo, "One hidden item and verified Undo")
        undo.tap()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 12))
        XCTAssertTrue(first.waitForExistence(timeout: 18))
        XCTAssertFalse(app.descendants(matching: .any)["discover.hiddenItemStatus"].firstMatch.exists)
        evidence(app, first, "Reconciled after Undo")
    }


    private enum CardSaveRoute: String { case article, bookmark, menu }

    // The collection rotates on a newly acknowledged viewport. Pick an actual
    // unsaved, published fixture from this window rather than asking a later
    // independent launch to rediscover a particular previously shown title.
    @MainActor private func availableStory(
        in app: XCUIApplication, via route: CardSaveRoute
    ) throws -> (String, String) {
        let options = app.buttons.matching(identifier: "discover.card.moreOptions")
        XCTAssertTrue(options.firstMatch.waitForExistence(timeout: 20))
        let knownTitles = ["Learning from a tiny robot", "Observing the night sky", "Mapping old harbors",
                           "Building a quiet computer", "Recording a forest choir", "The craft of a reader"]
        for _ in 0..<5 {
            let visible = options.allElementsBoundByIndex
            for entry in visible.prefix(15) {
                guard entry.isHittable else { continue }
                let prefix = "More options for "
                let label = entry.label
                guard label.hasPrefix(prefix) else { continue }
                let name = String(label.dropFirst(prefix.count))
                let suffix = String(name.suffix(3))
                guard let ordinal = Int(suffix), (2..<72).contains(ordinal),
                      name == knownTitles[ordinal % 6] + " " + suffix else { continue }
                if app.buttons["Archive " + name].firstMatch.exists { continue }
                if route == .bookmark {
                    let action = app.buttons["Save " + name + " to Queue"].firstMatch
                    guard action.exists, action.isHittable else { continue }
                }
                print("Selected published fixture \(suffix) via \(route.rawValue)")
                return (name, suffix)
            }
            let touch = app.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.72))
            touch.press(forDuration: 0.06, thenDragTo: touch.withOffset(CGVector(dx: 0, dy: -320)),
                        withVelocity: XCUIGestureVelocity(rawValue: 450), thenHoldForDuration: 0.05)
        }
        evidence(app, "No eligible local published fixture for " + route.rawValue)
        XCTFail("Expected an actionable unsaved public fixture, not merely a pre-rendered element")
        throw NSError(domain: "ReaderPodFixture", code: 1)
    }

    @MainActor private func saveAndReopen(_ route: CardSaveRoute) throws {
        let app = paired("discover", actor: "a")
        let (title, suffix) = try availableStory(in: app, via: route)
        let target = firstWithLabel("Observation 1 for field note " + suffix, app)
        XCTAssertFalse(target.exists)
        switch route {
        case .article:
            let row = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@",
                title, "More options", "Save ", "Archive "
            )).firstMatch
            try require(row, "Reach the exact recipient article")
            row.tap()
            XCTAssertTrue(target.waitForExistence(timeout: 24))
            let save = app.buttons["Save to Queue"].firstMatch
            try require(save, "Server-proven article must offer Save")
            evidence(app, save, "Approved Discover article")
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 12))
            let back = app.navigationBars.buttons.element(boundBy: 0)
            try require(back, "Return from the saved reader")
            back.tap()
        case .bookmark:
            let direct = app.buttons["Save " + title + " to Queue"].firstMatch
            try require(direct, "Direct bookmark")
            evidence(app, direct, "Bookmark before opening")
            direct.tap()
            XCTAssertTrue(direct.waitForNonExistence(timeout: 12))
            XCTAssertFalse(target.exists)
        case .menu:
            let more = app.buttons.matching(NSPredicate(format: "label == %@", "More options for " + title)).firstMatch
            try require(more, "Menu belongs to the intended story")
            more.tap()
            let save = app.buttons["Save to Queue"].firstMatch
            try require(save, "Direct menu Save")
            evidence(app, save, "Menu before opening")
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 12))
            XCTAssertFalse(target.exists)
        }
        let queue = app.tabBars.buttons["Queue"].firstMatch
        try require(queue, "Queue navigation")
        queue.tap()
        let saved = firstWithLabel(title, app)
        try require(saved, "Committed local save")
        let unsynced = firstWithLabel("Not yet synced", app)
        XCTAssertTrue(unsynced.waitForNonExistence(timeout: 20))
        evidence(app, saved, "Queue · inventory acknowledged · " + route.rawValue)
        // Each paired launch opens an empty local store. Only an owner-bound
        // inventory can hydrate the exact article in this independent process.
        let fresh = paired("queue", actor: "a")
        let again = firstWithLabel(title, fresh)
        XCTAssertTrue(again.waitForExistence(timeout: 20))
        try reveal(again, in: fresh)
        again.tap()
        let opening = firstWithLabel("Observation 1 for field note " + suffix, fresh)
        XCTAssertTrue(opening.waitForExistence(timeout: 24))
        evidence(fresh, opening, "Full article in independent app store · " + route.rawValue)
        XCTAssertFalse(fresh.buttons["Save to Queue"].firstMatch.exists)
    }

    @MainActor func testMountedReadThenSaveAndReopenVerifiedEdition() throws {
        try saveAndReopen(.article)
    }

    @MainActor func testMountedDirectCardSave() throws { try saveAndReopen(.bookmark) }
    @MainActor func testMountedMenuCardSave() throws { try saveAndReopen(.menu) }

    @MainActor func testMountedUnconfirmedCommandReplaysOnlyOnExplicitRetry() throws {
        let app = paired("discover", actor: "a")
        let first = app.buttons["discover.card.moreOptions"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 18))
        let name = first.label
        first.tap()
        let hide = app.buttons["discover.hideItem"].firstMatch
        try require(hide, "Hide requires the negotiated service")
        hide.tap()
        let retry = app.buttons["Retry Same Change"].firstMatch
        try require(retry, "The first acknowledgement was lost, not proof of success or failure")
        let undo = app.buttons["Undo"].firstMatch
        XCTAssertFalse(undo.exists)
        evidence(app, retry, "Explicit same-key retry")
        retry.tap()
        try require(undo, "Typed replay confirms the exact original hidden item")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch.exists)
        XCTAssertFalse(retry.exists)
        evidence(app, undo, "Reconciled exact preference")
        undo.tap()
        XCTAssertTrue(undo.waitForNonExistence(timeout: 12))
    }

    @MainActor func testMountedMeaningfulBeforeFirstHome() throws {
        let app = paired("queue", actor: "b")
        let title = "Observing the night sky 001"
        let saved = firstWithLabel(title, app)
        XCTAssertTrue(saved.waitForExistence(timeout: 20))
        try reveal(saved, in: app)
        saved.tap()
        let opening = firstWithLabel("Observation 1 for field note 001", app)
        XCTAssertTrue(opening.waitForExistence(timeout: 24))
        let began = ContinuousClock.now
        for _ in 0..<2 {
            let point = app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.74))
            point.press(forDuration: 0.06, thenDragTo: point.withOffset(CGVector(dx: 0, dy: -270)),
                        withVelocity: XCUIGestureVelocity(rawValue: 210), thenHoldForDuration: 0.03)
        }
        let tail = firstWithLabel("Observation 9 for field note 001", app)
        if tail.exists { XCTAssertFalse(app.frame.intersects(tail.frame)) }
        while began.duration(to: .now) < .seconds(22) { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        evidence(app, "Foreground reading without reaching the bottom")
        let back = app.navigationBars.buttons.element(boundBy: 0)
        if !back.isHittable { app.swipeDown(velocity: .slow) }
        try require(back, "Return to Queue")
        back.tap()
        let discover = app.tabBars.buttons["Discover"].firstMatch
        try require(discover, "Discover tab")
        discover.tap()
        XCTAssertTrue(app.buttons["discover.card.moreOptions"].firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(firstWithLabel(title, app).exists)
        XCTAssertTrue(firstWithLabel("Learning from a tiny robot 000", app).exists)
        XCTAssertTrue(firstWithLabel("Mapping old harbors 002", app).exists)
        evidence(app, "First Home following real nonterminal foreground reading")
        let fresh = paired("profile", actor: "b")
        let recent = firstWithLabel("Recently read", fresh)
        try require(recent, "History on an independent launch")
        recent.tap()
        XCTAssertTrue(firstWithLabel(title, fresh).waitForExistence(timeout: 15))
        evidence(fresh, "Meaningful, not completed")
        let other = paired("profile", actor: "a")
        let history = firstWithLabel("Recently read", other)
        try require(history, "Independent actor")
        history.tap()
        XCTAssertTrue(firstWithLabel("Articles you spend time reading", other).waitForExistence(timeout: 14))
        XCTAssertFalse(firstWithLabel(title, other).exists)
    }

    @MainActor func testMountedSparseContinuesToFirstVisibleWindow() throws {
        let app = paired("discover", actor: "a")
        let card = app.buttons["discover.card.moreOptions"].firstMatch
        let more = app.buttons["Check Next Selection"].firstMatch
        let end = firstWithLabel("No New Recommendations", app)
        let limit = ContinuousClock.now.advanced(by: .seconds(28))
        while !card.exists, ContinuousClock.now < limit {
            XCTAssertFalse(more.exists)
            XCTAssertFalse(end.exists)
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        XCTAssertTrue(card.isHittable)
        evidence(app, card, "First visible eligible selection")
    }

    @MainActor func testMountedSparseProtectedWorkRequiresAnExplicitCheck() throws {
        let app = paired("discover", actor: "a")
        let check = app.buttons["discover.nextSelection"].firstMatch
        let card = app.buttons["discover.card.moreOptions"].firstMatch
        try require(check, "A real protected manual continuation needs a button rather than an auto-retry")
        XCTAssertEqual(check.label, "Check More")
        XCTAssertTrue(firstWithLabel("hasn’t finished checking this selection", app).exists)
        XCTAssertFalse(firstWithLabel("No New Recommendations", app).exists)
        XCTAssertFalse(firstWithLabel("Offline", app).exists)
        XCTAssertFalse(app.descendants(matching: .any)["discover.findingSelection"].firstMatch.exists)
        XCTAssertFalse(card.exists)
        evidence(app, check, "Discover · selection pending a user action")

        check.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 15), "Healthy next response must show legally verified advice")
        XCTAssertTrue(card.isHittable)
        evidence(app, card, "Discover · continued after user action")
    }

    @MainActor func testMountedSparseStopAndContinueExplicitly() throws {
        let app = paired("discover", actor: "a")
        let stop = app.buttons["discover.stopFinding"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 20))
        XCTAssertTrue(stop.isHittable)
        evidence(app, stop, "Empty signed first window · stop")
        stop.tap()
        let next = app.buttons["Check Next Selection"].firstMatch
        try require(next, "Stopping is not exhaustion")
        XCTAssertFalse(firstWithLabel("No New Recommendations", app).exists)
        evidence(app, next, "Resume a verified continuation")
        next.tap()
        XCTAssertTrue(app.buttons["discover.card.moreOptions"].firstMatch.waitForExistence(timeout: 21))
        evidence(app, "Real response following manual continuation")
    }

    @MainActor func testMountedSparseEndOrBoundedManualContinuation() throws {
        let app = paired("discover", actor: "a")
        let next = app.buttons["Check Next Selection"].firstMatch
        let end = firstWithLabel("No New Recommendations", app)
        let until = ContinuousClock.now.advanced(by: .seconds(55))
        var actions = 0
        while !end.exists, ContinuousClock.now < until {
            XCTAssertFalse(app.buttons["discover.card.moreOptions"].firstMatch.exists)
            if next.exists && next.isHittable && next.isEnabled {
                actions += 1
                XCTAssertLessThan(actions, 6)
                evidence(app, next, "More available after bounded scan")
                next.tap()
            } else {
                RunLoop.current.run(until: Date().addingTimeInterval(0.12))
            }
        }
        XCTAssertTrue(end.exists)
        XCTAssertFalse(next.exists)
        evidence(app, "Authenticated terminal window")
    }


    @MainActor func testAnalyticsUnavailableEvenWithPriorAffirmativePreference() throws {
        // Argument-domain override only: never change the device's stored preference.
        for _ in 0..<2 {
            let app = launch("profile", "-readerpod.telemetry.consent.v1", "YES")
            let destination = firstWithLabel("Share App Analytics", app)
            let detail = firstWithLabel("unavailable in this version", app)
            // A lazily materialized Label can clip against the bottom edge
            // before SwiftUI has rendered its section footer. Confirm both.
            func onScreen(_ target: XCUIElement) -> Bool {
                target.exists && target.frame.height > 0
                    && app.frame.insetBy(dx: 0, dy: 42).contains(CGPoint(x: target.frame.midX, y: target.frame.midY))
            }
            for _ in 0..<7 {
                if onScreen(destination), onScreen(detail) { break }
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.76))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.53, dy: 0.48))
                start.press(forDuration: 0.1, thenDragTo: end, withVelocity: 400, thenHoldForDuration: 0.18)
            }
            evidence(app, "Privacy footer and label")
            XCTAssertTrue(onScreen(destination))
            XCTAssertTrue(destination.label.localizedCaseInsensitiveContains("Unavailable"))
            XCTAssertTrue(onScreen(detail))
            XCTAssertFalse(app.switches["settings.analytics.consent"].firstMatch.exists)
            evidence(app, destination, "Unavailable optional analytics · retained choice")
        }
    }


    /// Real Owner A synthetic card, independently denied a full Library copy.
    /// This uses only the mounted fixture. Never tap the external Safari link.
    @MainActor private func approvedLinkFixture() throws -> (String, String) {
        let app = paired("discover", actor: "a")
        let (title, suffix) = try availableStory(in: app, via: .bookmark)
        let card = app.buttons["Save " + title + " to Queue"].firstMatch
        try require(card, "A fresh eligible public card must be offered")
        card.tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 12))
        let queue = app.tabBars.buttons["Queue"].firstMatch
        try require(queue, "Queue navigation")
        queue.tap()
        let link = app.buttons["queue.discoverLinkOnly"].firstMatch
        XCTAssertTrue(link.waitForExistence(timeout: 24))
        try reveal(link, in: app)
        XCTAssertTrue(link.label.contains("Save Link Only"))
        XCTAssertTrue(firstWithLabel("No article copy will be saved", app).exists)
        XCTAssertFalse(firstWithLabel("Observation 1 for field note " + suffix, app).exists)
        evidence(app, link, "Article not copied · link requires explicit confirmation")
        link.tap()
        XCTAssertTrue(link.waitForNonExistence(timeout: 24))
        XCTAssertTrue(firstWithLabel("Not yet synced", app).waitForNonExistence(timeout: 12))
        XCTAssertTrue(firstWithLabel(title, app).exists)
        evidence(app, "Queue · verified bookmark")
        return (title, suffix)
    }

    @MainActor private func openLinkOnlyQueueRow(_ title: String, suffix: String) throws {
        let fresh = paired("queue", actor: "a")
        let next = firstWithLabel(title, fresh)
        XCTAssertTrue(next.waitForExistence(timeout: 22))
        try reveal(next, in: fresh)
        XCTAssertTrue(next.label.contains("Link only"))
        XCTAssertFalse(next.label.contains("1 min"))
        next.tap()
        let titleOnly = firstWithLabel("Link only", fresh)
        XCTAssertTrue(titleOnly.waitForExistence(timeout: 14))
        XCTAssertTrue(firstWithLabel("Open in Safari", fresh).exists)
        XCTAssertFalse(fresh.buttons["Retry"].exists)
        XCTAssertFalse(firstWithLabel("min read", fresh).exists)
        XCTAssertFalse(firstWithLabel("minute read", fresh).exists)
        XCTAssertFalse(fresh.buttons["Summary"].exists)
        XCTAssertFalse(fresh.buttons["Translate"].exists)
        XCTAssertFalse(firstWithLabel("Observation 1 for field note " + suffix, fresh).exists)
        evidence(fresh, titleOnly, "Fresh local store · only the publisher link")
    }

    @MainActor func testMountedConfirmedLinkOnlyDoesNotImportOrOpenArticle() throws {
        let (title, suffix) = try approvedLinkFixture()
        try openLinkOnlyQueueRow(title, suffix: suffix)
        let other = paired("queue", actor: "b")
        XCTAssertTrue(firstWithLabel("Observing the night sky 001", other).waitForExistence(timeout: 20))
        XCTAssertFalse(firstWithLabel(title, other).exists)
    }

    /// This is a fresh public surface, not rehydration of the Queue bookmark.
    @MainActor func testMountedIndependentPublicVisitCannotHydrateBookmark() throws {
        let (title, suffix) = try approvedLinkFixture()
        let discover = paired("discover", actor: "a")
        let row = discover.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@",
            title, "More options", "Save ", "Archive "
        )).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 24))
        try reveal(row, in: discover)
        evidence(discover, row, "Same URL · current published card")
        row.tap()
        try articlePass(discover, suffix: suffix)
        XCTAssertTrue(discover.buttons["discover.refresh"].firstMatch.waitForExistence(timeout: 10))
        let profile = paired("profile", actor: "a")
        let recent = firstWithLabel("Recently read", profile)
        try require(recent, "Recently read navigation")
        recent.tap()
        let visit = firstWithLabel(title, profile)
        XCTAssertTrue(visit.waitForExistence(timeout: 16))
        evidence(profile, visit, "Public visit · same owner")
        try openLinkOnlyQueueRow(title, suffix: suffix)
        let other = paired("profile", actor: "b")
        let history = firstWithLabel("Recently read", other)
        try require(history, "Independent Recently read navigation")
        history.tap()
        XCTAssertTrue(firstWithLabel("Articles you spend time reading", other).waitForExistence(timeout: 16))
        XCTAssertFalse(firstWithLabel(title, other).exists)

    }

    @MainActor func testMountedSystemShareToReaderPodKeepsHostAndReportsStorageTruth() throws {
        // Only the local QA journal URL is shared, and only to our own extension.
        // Never target a contact, external app, or invoke account setup.
        let app = paired("queue", actor: "a")
        let title = firstWithLabel("Learning from a tiny robot 000", app)
        XCTAssertTrue(title.waitForExistence(timeout: 24))
        try reveal(title, in: app)
        title.tap()
        let opened = firstWithLabel("Observation 1 for field note 000", app)
        XCTAssertTrue(opened.waitForExistence(timeout: 20))
        let menu = app.buttons["More reading options"].firstMatch
        try require(menu, "The real reader menu must be available")
        menu.tap()
        let share = app.buttons["Share"].firstMatch
        try require(share, "The generic system share action was removed")
        share.tap()
        func exact(_ name: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", name)).firstMatch
        }
        let copy = exact("Copy")
        XCTAssertTrue(copy.waitForExistence(timeout: 14), "The system did not provide a link activity")
        let receiver = exact("ReaderPod")
        let more = exact("More")
        for _ in 0..<3 {
            if (receiver.exists && receiver.isHittable) || (more.exists && more.isHittable) { break }
            guard copy.exists, let row = app.collectionViews.allElementsBoundByIndex.first(where: {
                $0.frame.width > 240 && $0.frame.height > 62 && $0.frame.height < 185 && $0.isHittable
            }) else { break }
            row.swipeLeft()
        }
        if !receiver.exists || !receiver.isHittable {
            try require(more, "System activity list did not expose applications")
            more.tap()
        }
        try require(receiver, "ReaderPod extension is not registered for this web URL")
        receiver.tap()
        let saved = exact("Saved to ReaderPod")
        let existing = exact("Already in ReaderPod")
        let unavailable = exact("Not Saved Yet")
        let failed = exact("Couldn't Save Offline")
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !saved.exists && !existing.exists && !unavailable.exists && !failed.exists && ContinuousClock.now < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTAssertFalse(exact("Read Now").exists)
        if unavailable.exists || failed.exists {
            XCTAssertFalse(saved.exists || existing.exists)
            let close = app.buttons["Close"].firstMatch
            try require(close, "Unwritable app group must never announce a save")
            evidence(app, close, "Actual system extension · unavailable app group")
            close.tap()
            XCTAssertTrue(opened.waitForExistence(timeout: 10))
            print("System Share: received ownerless link, no save claim; host returned. Positive entitlement unverified.")
            return
        }
        XCTAssertTrue(saved.exists || existing.exists, "Neither a durable result nor a storage error was shown")
        let done = app.buttons["Done"].firstMatch
        try require(done, "App extensions must complete their own request")
        evidence(app, done, "Actual system extension · local result")
        done.tap()
        XCTAssertTrue(opened.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["More reading options"].firstMatch.waitForExistence(timeout: 8))
        print("System Share: terminal local result, host returned; signed pairing is separate.")
    }


    @MainActor func testMountedWorkerRefreshChangesFirstVisibleArticle() throws {
        let app = paired("discover", actor: "a")
        let first = app.buttons["discover.card.moreOptions"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 18))
        let original = first.label
        XCTAssertFalse(original.isEmpty)
        let refresh = app.buttons["discover.refresh"].firstMatch
        try require(refresh, "Toolbar refresh must be immediately available")
        evidence(app, "Mounted initial")
        refresh.tap()
        let changed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label != %@ AND label != ''", original), object: first
        )
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 15), .completed)
        print("Mounted first changed: \(original) -> \(first.label)")
        evidence(app, "Mounted following")
    }

    @MainActor func testMountedQueueOwnerA() throws {
        let app = paired("queue", actor: "a")
        XCTAssertTrue(firstWithLabel("Learning from a tiny robot", app).waitForExistence(timeout: 18))
        XCTAssertFalse(firstWithLabel("Observing the night sky", app).exists)
        evidence(app, "Mounted queue A")
    }

    @MainActor func testMountedQueueOwnerB() throws {
        let app = paired("queue", actor: "b")
        XCTAssertTrue(firstWithLabel("Observing the night sky", app).waitForExistence(timeout: 18))
        XCTAssertFalse(firstWithLabel("Learning from a tiny robot", app).exists)
        XCTAssertFalse(firstWithLabel("Listening across a field", app).exists)
        evidence(app, "Mounted queue B")
    }

    @MainActor func testMountedCreatorTranscriptIndependentOfEmptyArticle() throws {
        let app = paired("queue", actor: "a")
        let row = firstWithLabel("Listening across a field", app)
        XCTAssertTrue(row.waitForExistence(timeout: 18))
        try reveal(row, in: app)
        row.tap()
        let cue = firstWithLabel("A reed is moving", app)
        XCTAssertTrue(cue.waitForExistence(timeout: 14))
        XCTAssertTrue(firstWithLabel("The field is quiet", app).exists)
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Transcribe Again"].firstMatch.exists)
        let play = app.buttons["Play Original Audio"].firstMatch
        try require(play, "The episode recording must remain independent of the supplied text")
        evidence(app, "Signed episode with publisher cues")
        cue.tap()
        let pause = app.buttons["Pause Original Audio"].firstMatch
        try require(pause, "The supplied cue must play in the original recording")
        pause.tap()
        try require(play, "Original recording must pause")
    }

    /// Paired contract: use the verified 90 s fixture with a real supplied
    /// 0 s/18 s VTT, not the separate two-second metadata smoke test.
    @MainActor func testMountedPublisherCueSeeksAndPausesOriginal() throws {
        let app = paired("queue", actor: "a")
        let row = firstWithLabel("Listening across a field", app)
        XCTAssertTrue(row.waitForExistence(timeout: 18))
        try reveal(row, in: app)
        row.tap()
        let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "A reed is moving")).firstMatch
        let second = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "The field is quiet")).firstMatch
        let play = app.buttons["Play Original Audio"].firstMatch
        let pause = app.buttons["Pause Original Audio"].firstMatch
        func passage(_ target: XCUIElement, _ other: XCUIElement, _ label: String) {
            XCTAssertTrue(target.wait(for: \.isSelected, toEqual: true, timeout: 8))
            XCTAssertEqual(target.value as? String, "Current passage")
            XCTAssertFalse(other.isSelected)
            evidence(app, target, label)
            XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
            XCTAssertFalse(app.buttons["Transcribe Again"].firstMatch.exists)
        }
        XCTAssertTrue(second.waitForExistence(timeout: 18))
        try require(play, "The recording must be playable before seeking")
        try require(second, "A supplied timed passage must be actionable")
        XCTAssertFalse(first.isSelected || second.isSelected)
        evidence(app, "Publisher cues · before playback")
        second.tap()
        try require(pause, "Tapping the second cue starts the original")
        passage(second, first, "Publisher cue 18 s · playing")
        pause.tap()
        try require(play, "The recording should pause")
        passage(second, first, "Publisher cue 18 s · paused")
        first.tap()
        passage(first, second, "Publisher cue 0 s · moved while paused")
        try require(play, "A paused jump must not resume on its own")
        play.tap()
        try require(pause, "Explicit play must resume from the selected passage")
        passage(first, second, "Publisher cue 0 s · resumed")
        second.tap()
        passage(second, first, "Publisher cue 18 s · jumped while playing")
        try require(pause, "Playing jump must resume only after a successful seek")
        pause.tap()
        try require(play, "Final pause must leave the original recording available")
    }

    @MainActor func testMountedUnavailableAudioDoesNotOfferGeneration() throws {
        let app = paired("queue", actor: "a")
        let row = firstWithLabel("A recording not yet published", app)
        XCTAssertTrue(row.waitForExistence(timeout: 18))
        try reveal(row, in: app)
        row.tap()
        XCTAssertTrue(firstWithLabel("unavailable", app).waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["Play Original Audio"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        evidence(app, "No enclosure and no generation")
    }

    @MainActor func testMountedAuthorizedAudioWithUnknownTranscriptDoesNotOfferGeneration() throws {
        let app = paired("queue", actor: "a")
        let row = firstWithLabel("Wind on the ridge", app)
        XCTAssertTrue(row.waitForExistence(timeout: 18))
        try reveal(row, in: app)
        row.tap()
        let play = app.buttons["Play Original Audio"].firstMatch
        try require(play, "Authorized recording must not require text")
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        play.tap()
        let pause = app.buttons["Pause Original Audio"].firstMatch
        try require(pause, "Authorized media is playable while text authority is unverified")
        XCTAssertFalse(app.buttons["Generate Transcript"].firstMatch.exists)
        evidence(app, "Original recording while transcript is unknown")
        pause.tap()
    }

    @MainActor func testMountedModelRegistryUsesAuthoritativeReadiness() throws {
        try checkAdditionalSpeechModels(paired("profile", actor: "a"))
    }

    @MainActor func testReadUnreadRoundTrip() throws {
        let app = launch("queue")
        let row = app.descendants(matching: .any)["queue.article.row"].firstMatch
        try require(row, "Missing saved item")
        evidence(app, "Queue with synthetic saved article")
        row.press(forDuration: 1.2)
        let read = app.buttons["Mark as Read"].firstMatch
        try require(read, "No explicit Read")
        read.tap()
        let picker = app.segmentedControls["queue.segment.picker"].firstMatch
        try require(picker.buttons["Read"].firstMatch, "Missing Read segment")
        picker.buttons["Read"].firstMatch.tap()
        try require(row, "Saved item did not move to Read")
        row.press(forDuration: 1.2)
        let unread = app.buttons["Mark as Unread"].firstMatch
        try require(unread, "No explicit Unread")
        unread.tap()
        picker.buttons["Unread"].firstMatch.tap()
        try require(row, "Unread item did not return to Unread")
        evidence(app, "Unread after real context actions")
    }

    @MainActor func testPodcastFormatAndCollectionsAreDiscoverableBeforeSearch() throws {
        let app = launch("queue", "--episode-library")
        for title in ["Finding the Ridge", "Valley Signals", "Polar Stations"] {
            let row = firstWithLabel(title, app)
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            XCTAssertTrue(row.label.contains("Podcast"), "Missing podcast type for " + title)
        }
        evidence(app, "Audio and reading formats in one Queue")
        let library = app.tabBars.buttons["Library"].firstMatch
        try require(library, "Saved collections must not require an unlabeled search gesture")
        library.tap()
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10))
        for title in ["All Saved", "Archive", "Highlights", "Podcasts"] {
            XCTAssertTrue(firstWithLabel(title, app).waitForExistence(timeout: 6), title)
        }
        evidence(app, "Library collections before typing a query")
    }

    @MainActor func testNonemptyQueueExposesSaveLink() throws {
        let app = launch("queue")
        let save = app.buttons["queue.saveLink"].firstMatch
        try require(save, "Save a link must not require opening an overflow menu")
        evidence(app, "Nonempty Queue with Add")
        save.tap()
        let field = app.descendants(matching: .any)["queue.link.input"].firstMatch
        try require(field, "Missing link field")
        let confirm = app.buttons["queue.link.confirm"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        XCTAssertFalse(confirm.isEnabled, "Blank input cannot close the form")
        evidence(app, "Save link form")
        field.tap()
        field.typeText("not-a-url")
        XCTAssertFalse(confirm.isEnabled)
        let problem = app.descendants(matching: .any)["queue.link.invalid"].firstMatch
        XCTAssertTrue(problem.waitForExistence(timeout: 3))
        XCTAssertEqual(field.value as? String, "not-a-url")
        evidence(app, problem, "Persistent local link validation")
        app.buttons["queue.link.cancel"].firstMatch.tap()
        try require(app.descendants(matching: .any)["queue.article.row"].firstMatch, "Canceled save changed Queue")
    }

    @MainActor func testOfflineAndValidLinksKeepDistinctResults() throws {
        for (slug, expected) in [("interrupted-read", "Interrupted Read"),
                                 ("save-link-fixture", "A Synthetic Snow Survey")] {
            let app = launch("queue")
            let save = app.buttons["queue.saveLink"].firstMatch
            try require(save, "No Add Link")
            save.tap()
            let address = app.descendants(matching: .any)["queue.link.input"].firstMatch
            try require(address, "Add Link editor missing")
            address.tap()
            address.typeText("https://readerpod.invalid/" + slug)
            let button = app.buttons["queue.link.confirm"].firstMatch
            try require(button, "No Save action")
            XCTAssertTrue(button.isEnabled)
            button.tap()
            XCTAssertTrue(address.waitForNonExistence(timeout: 5))
            let row = firstWithLabel(expected, app)
            try require(row, "A committed link must survive either response")
            evidence(app, row, "Local save " + slug)
            if slug == "save-link-fixture" {
                row.tap()
                XCTAssertTrue(firstWithLabel("At marker", app).waitForExistence(timeout: 8))
                evidence(app, "Fixture body recovered from HTML")
            } else {
                row.tap()
                XCTAssertTrue(firstWithLabel("Extraction failed", app).waitForExistence(timeout: 8))
                evidence(app, "Saved address, body unavailable")
            }
            app.terminate()
        }
    }

    @MainActor func testBilingualFixtureSwitchesAllThreeModesWithoutNetwork() throws {
        let app = launch("queue", "--bilingual-fixture")
        let row = app.descendants(matching: .any)["queue.article.row"].firstMatch
        try require(row, "Missing offline article")
        row.tap()
        let mode = app.buttons["reader.readingMode"].firstMatch
        let original = firstWithLabel("The glacier retreated", app)
        let translated = firstWithLabel("冰川沿山谷退去", app)
        XCTAssertTrue(original.waitForExistence(timeout: 10))
        XCTAssertFalse(translated.exists)
        for choice in ["Bilingual", "Translated", "Original"] {
            try require(mode, "Need a reachable reading mode selector")
            mode.tap()
            let selection = app.buttons[choice].firstMatch
            try require(selection, "Unreachable reading mode: \(choice)")
            XCTAssertTrue(selection.isEnabled)
            selection.tap()
            let present = choice == "Original" ? original : translated
            XCTAssertTrue(present.waitForExistence(timeout: 8))
            if choice == "Bilingual" {
                XCTAssertTrue(original.exists)
            } else {
                let gone = choice == "Original" ? translated : original
                XCTAssertTrue(gone.waitForNonExistence(timeout: 6))
            }
            evidence(app, "Offline \(choice)")
        }
    }

    @MainActor func testEnglishReaderOffersLanguageAndThreeModes() throws {
        let app = launch("queue", "--english-reader")
        let row = app.descendants(matching: .any)["queue.article.row"].firstMatch
        try require(row, "No sample article")
        row.tap()
        let mode = app.buttons["reader.readingMode"].firstMatch
        try require(mode, "Matching languages must not remove the reading mode menu")
        mode.tap()
        XCTAssertTrue(app.buttons["Original"].firstMatch.waitForExistence(timeout: 10))
        let choose = app.buttons["Choose Translation Language"].firstMatch
        try require(choose, "When no distinct language is known, expose the selector directly")
        XCTAssertFalse(app.buttons["Translate to English"].firstMatch.exists)
        evidence(app, "Same language needs a real target")
        choose.tap()
        let chinese = app.buttons["简体中文"].firstMatch
        try require(chinese, "Choose Simplified Chinese")
        chinese.tap()
        if !app.buttons["Bilingual"].firstMatch.exists { mode.tap() }
        XCTAssertTrue(app.buttons["Bilingual"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["Translated"].firstMatch.exists)
        XCTAssertFalse(firstWithLabel("Automatically Show Saved English Translations", app).exists)
        XCTAssertTrue(firstWithLabel("Automatically Show Saved 简体中文 Translations", app).exists)
        evidence(app, "Reading Mode uses selected language")
    }

    @MainActor func testArticleOpenOffline() throws {
        let app = launch("queue")
        let row = app.descendants(matching: .any)["queue.article.row"].firstMatch
        try require(row, "Missing saved row")
        row.tap()
        let text = firstWithLabel("glacier retreated", app)
        XCTAssertTrue(text.waitForExistence(timeout: 10), "Opening should render real offline article body")
        evidence(app, "Reader populated from local blocks")
    }

    @MainActor func testSignedOutHistory() throws {
        let app = launch("profile")
        let history = firstWithLabel("Recently read", app)
        try require(history, "History entry not visible")
        history.tap()
        let status = firstWithLabel("Sign in to see reading history", app)
        XCTAssertTrue(status.waitForExistence(timeout: 8), "No history from previous owner should appear")
        try require(app.buttons["recentlyRead.signIn"].firstMatch, "Guest should be able to sign in from history")
        evidence(app, "Signed-out history")
    }

    @MainActor private func searchPages(drift: Bool) throws {
        let app = paired("search", actor: "a")
        let field = app.searchFields.firstMatch
        try require(field, "Real search field is missing")
        field.tap()
        field.typeText("quillprobe")
        let first = firstWithLabel("Quillprobe 000", app)
        XCTAssertTrue(first.waitForExistence(timeout: 16))
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.waitForExistence(timeout: 8))
        let more = app.buttons["Load more matches"].firstMatch
        func advance() throws {
            for _ in 0..<16 {
                if more.exists && more.isHittable { break }
                list.swipeUp(velocity: .fast)
            }
            try require(more, "Signed first window must provide a continuation")
            evidence(app, "Signed search · more available")
            more.tap()
        }
        try advance()
        if drift {
            let refreshed = firstWithLabel("Your library changed", app)
            XCTAssertTrue(refreshed.waitForExistence(timeout: 16))
            try require(firstWithLabel("Quillprobe 001", app), "Restart must show first current match")
            XCTAssertFalse(first.exists, "Previous title survived a confirmed result-set change")
            evidence(app, "Signed search · refreshed at same query")
            try advance()
        }
        XCTAssertTrue(more.waitForNonExistence(timeout: 12))
        XCTAssertFalse(app.buttons["Retry Search"].firstMatch.exists)
        let tail = firstWithLabel("Quillprobe 056", app)
        try reveal(tail, in: app)
        evidence(app, tail, "Signed search · final result")
    }

    @MainActor func testMountedSearchStableContinuation() throws { try searchPages(drift: false) }
    @MainActor func testMountedSearchRestartsAfterChange() throws { try searchPages(drift: true) }

    @MainActor func testMountedSearchScalesAtAccessibilitySize() throws {
        let app = paired("search", actor: "a", extra: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ])
        let field = app.searchFields.firstMatch
        try require(field, "A real search control is required at AX5")
        field.tap()
        field.typeText("清泉小径")
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Quillprobe 004")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 14))
        if app.keyboards.firstMatch.exists { field.typeText("\n") }
        guard row.waitForExistence(timeout: 8) else { return XCTFail("Search hit was lost") }
        XCTAssertTrue(row.label.contains("End marker"))
        XCTAssertTrue(row.label.contains("清泉小径"))
        XCTAssertTrue(row.label.contains("望向码头"))
        XCTAssertTrue(row.label.contains("Nora Fields"))
        XCTAssertTrue(row.label.contains("Queue"))
        XCTAssertGreaterThan(row.frame.height, 350, "AX layout must not remain a fixed two-line card")
        XCTAssertLessThanOrEqual(row.frame.width, app.frame.width)
        evidence(app, row, "Search AX5 · title")
        if row.frame.maxY > app.frame.maxY {
            app.swipeUp(velocity: .slow)
            evidence(app, "Search AX5 · excerpt and metadata")
        }
    }

    @MainActor func testMountedExpiredSessionOffersSignIn() throws {
        for theme in ["light", "dark"] {
            let app = paired("discover", actor: "a", extra: ["-readerpod.appearance.appTheme", theme])
            let action = app.buttons["account.gate.signIn"].firstMatch
            XCTAssertTrue(action.waitForExistence(timeout: 20))
            try require(action, "Authoritatively rejected account must return to the sign-in gate")
            XCTAssertEqual(action.label, "Sign In Again")
            XCTAssertFalse(app.tabBars.firstMatch.exists)
            XCTAssertFalse(app.buttons["discover.card.moreOptions"].firstMatch.exists)
            XCTAssertFalse(app.buttons["discover.refresh"].firstMatch.exists)
            XCTAssertFalse(app.buttons["Retry"].firstMatch.exists)
            app.open(try XCTUnwrap(URL(string: "readerpod://save")))
            XCTAssertTrue(action.waitForExistence(timeout: 5))
            XCTAssertFalse(app.tabBars.firstMatch.exists)
            evidence(app, action, "Rejected account · " + theme)
        }
    }

    @MainActor func testMountedPermittedButMissingBodyNeverPromisesFullText() throws {
        let app = paired("queue", actor: "a")
        let row = firstWithLabel("Learning from a tiny robot 000", app)
        XCTAssertTrue(row.waitForExistence(timeout: 22))
        try reveal(row, in: app)
        XCTAssertFalse(row.label.contains("Link only"))
        row.tap()
        let banner = firstWithLabel("Full text unavailable", app)
        XCTAssertTrue(banner.waitForExistence(timeout: 16))
        XCTAssertFalse(firstWithLabel("Full Text Available", app).exists)
        XCTAssertFalse(firstWithLabel("min read", app).exists)
        XCTAssertFalse(firstWithLabel("minute read", app).exists)
        XCTAssertFalse(app.buttons["Summary"].exists)
        XCTAssertFalse(app.buttons["Translate"].exists)
        XCTAssertFalse(firstWithLabel("Link only", app).exists)
        XCTAssertTrue(firstWithLabel("Open in Safari", app).exists)
        XCTAssertTrue(firstWithLabel("Retry", app).exists)
        evidence(app, banner, "Reader · permitted text not yet available")
    }

    @MainActor func testMountedSearchCanonicalAndSnippet() throws {
        func search(_ query: String, title: String, snippet: String) throws {
            let app = paired("search", actor: "a")
            let field = app.searchFields.firstMatch
            try require(field, "Real search field is missing")
            field.tap()
            field.typeText(query)
            let result = firstWithLabel(title, app)
            XCTAssertTrue(result.waitForExistence(timeout: 14))
            let excerpt = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", snippet)).firstMatch
            try require(excerpt, "The matching text must occur in a result, not just in the query field")
            evidence(app, excerpt, "Search · " + title)
            app.terminate()
        }
        try search("Cafe\u{301}", title: "Quillprobe 003", snippet: "Café")
        try search("CAFÉ", title: "Quillprobe 003", snippet: "Café")
        try search("清泉小径", title: "Quillprobe 004", snippet: "清泉小径")
    }

    @MainActor func testSearchFindAndNoResult() throws {
        let app = launch("search")
        let field = app.searchFields.firstMatch
        try require(field, "Search field missing")
        field.tap()
        field.typeText("Glacier")
        let title = firstWithLabel("Glacier Notebook", app)
        XCTAssertTrue(title.waitForExistence(timeout: 8), "Saved local title not found")
        evidence(app, "Local title search")
        field.typeText(" no such entry")
        let empty = firstWithLabel("No saved items matched", app)
        XCTAssertTrue(empty.waitForExistence(timeout: 8), "Irrelevant results inserted")
        XCTAssertFalse(title.exists)
    }

    @MainActor func testFirstLaunchOffersNativeSignIn() throws {
        let app = launch(nil, "--first-launch", "--empty-library")
        let email = app.buttons["Continue with Email"].firstMatch
        let apple = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Apple'")).firstMatch
        let google = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Google'")).firstMatch
        try require(email, "Missing email")
        try require(apple, "Missing Apple")
        try require(google, "Missing Google")
        evidence(app, "First launch")
        email.tap()
        try require(app.textFields.firstMatch, "Email form must be operable")
        evidence(app, "Email form before any account input")
    }

    @MainActor func testFirstLaunchCanReadLocallyWithPrivacyResources() throws {
        let app = launch(nil, "--first-launch")
        let local = app.buttons["welcome.local"].firstMatch
        XCTAssertTrue(local.waitForExistence(timeout: 15))
        let resources = ["welcome.privacy", "welcome.terms", "welcome.support"]
        for key in resources {
            let link = app.descendants(matching: .any)[key].firstMatch
            XCTAssertTrue(link.waitForExistence(timeout: 5), key)
            if !link.isHittable { app.swipeUp() }
            try require(link, "Welcome resource is not accessible: " + key)
        }
        evidence(app, "Sign-in alternatives and legal links")
        if !local.isHittable { app.swipeDown() }
        try require(local, "Device-only entry isn't accessible")
        local.tap()
        let row = app.descendants(matching: .any)["queue.article.row"].firstMatch
        try require(row, "Offline library must be reachable without an account")
        row.tap()
        XCTAssertTrue(firstWithLabel("glacier retreated", app).waitForExistence(timeout: 12))
        evidence(app, "Article rendered without an account")
    }

    @MainActor func testNativeDataSharingDenial() throws {
        let app = launch("privacy_prompt")
        let start = app.buttons["Request translation"].firstMatch
        try require(start, "Missing local action")
        for _ in 0..<2 {
            start.tap()
            let alert = app.alerts["Translate this article with Gemini?"].firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 5))
            XCTAssertTrue(alert.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Cloudflare'")).firstMatch.exists)
            evidence(app, "Item-specific AI disclosure")
            alert.buttons["Don’t Allow"].firstMatch.tap()
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label == 'Denied'")).firstMatch.waitForExistence(timeout: 5))
        }
    }

    @MainActor func testEmptyQueueAtLargeType() throws {
        let app = launch("queue", "--empty-library", "-UIPreferredContentSizeCategoryName",
                         "UICTContentSizeCategoryAccessibilityExtraExtraExtraLarge")
        let save = app.buttons["Save a Link"].firstMatch
        try require(save, "Missing empty-queue recovery")
        evidence(app, "Empty Queue at AX5")
        save.tap()
        try require(app.textFields.firstMatch, "No link-entry field")
        evidence(app, "Native input still reachable")
    }
}

extension ReaderPodIsolatedJourneyUITests {
    @MainActor func testMountedTwoRealPullsThenUnavailableThenManualRecovery() throws {
        let app = paired("discover", actor: "a")
        let first = app.buttons["discover.card.moreOptions"].firstMatch
        let refresh = app.buttons["discover.refresh"].firstMatch
        let feed = app.descendants(matching: .any)["discover.feed"].firstMatch
        let retained = app.descendants(matching: .any)["discover.refreshStatus"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 18))
        try require(refresh, "Requires the visible standard toolbar control")
        XCTAssertTrue(feed.waitForExistence(timeout: 8))
        var heads = [first.label]
        XCTAssertFalse(heads[0].isEmpty)
        XCTAssertTrue(first.isHittable)
        func pullOnce(_ round: Int) {
            let start = feed.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.26))
            print("Direct Home pull \(round) start \(start.screenPoint) frame \(feed.frame) drag 360pt @500")
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 360)),
                        withVelocity: XCUIGestureVelocity(rawValue: 500), thenHoldForDuration: 0)
        }
        func expectChange(_ round: Int) throws {
            let original = try XCTUnwrap(heads.last)
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND label != %@ AND label != ''", original), object: first
            )
            XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 16), .completed)
            XCTAssertTrue(first.isHittable && refresh.isEnabled)
            let winner = first.label
            XCTAssertFalse(heads.contains(winner))
            for previous in heads {
                XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label == %@", previous)).firstMatch.exists)
            }
            heads.append(winner)
            print("Direct Home replacement \(round) \(original) -> \(winner)")
            evidence(app, first, "Home \(round): replacement")
        }
        evidence(app, first, "Home 0: initial")
        for i in 1...2 {
            pullOnce(i)
            try expectChange(i)
        }
        pullOnce(3)
        XCTAssertTrue(retained.waitForExistence(timeout: 14), "The unavailable fixture must have a persistent state")
        XCTAssertFalse(retained.waitForNonExistence(timeout: 4))
        XCTAssertTrue(refresh.isHittable && refresh.isEnabled)
        XCTAssertEqual(first.label, heads.last)
        print("Direct Home failure retained \(first.label) and \(retained.label)")
        evidence(app, retained, "Home 3: retained plus unavailable message")
        refresh.tap()
        try expectChange(4)
        XCTAssertTrue(retained.waitForNonExistence(timeout: 5))
    }
}

extension ReaderPodIsolatedJourneyUITests {
    @MainActor
    func testAtomPreviewInlineDestinationDoesNotBecomeFullText() throws {
        try verifyAtomPreviewLink(ax5: false)
    }

    @MainActor
    func testAtomPreviewInlineDestinationAX5() throws {
        try verifyAtomPreviewLink(ax5: true)
    }

    @MainActor
    func testFullReaderOriginalAndTranslatedInlineDestinationRestoresPosition() throws {
        try verifyFullReaderLinks(ax5: false)
    }

    @MainActor
    func testFullReaderInlineDestinationAndReturnAX5() throws {
        try verifyFullReaderLinks(ax5: true)
    }

    @MainActor
    private func launchLinkJourney(_ fixture: String, ax5: Bool) -> XCUIApplication {
        if ax5 {
            return launch("queue", fixture, "-UIPreferredContentSizeCategoryName",
                          "UICTContentSizeCategoryAccessibilityXXXL")
        }
        return launch("queue", fixture)
    }

    @MainActor
    private func verifyAtomPreviewLink(ax5: Bool) throws {
        let app = launchLinkJourney("--reader-preview-qa", ax5: ax5)
        let row = firstWithLabel("Atom Preview Notebook", app)
        try require(row, "Missing isolated Atom summary-only Queue item")
        row.tap()

        let preview = app.staticTexts["Feed preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 8))
        // The canonical/safari control is distinct from the inline link.
        // Do not tap it unless separately covered by the mock-opener seam.
        XCTAssertTrue(app.buttons["Open in Safari"].firstMatch.exists)
        XCTAssertFalse(firstWithLabel("article summary", app).exists)
        XCTAssertFalse(app.buttons["reader.header.translate"].firstMatch.exists)
        let link = app.links.matching(NSPredicate(format: "label == %@", "资料🙂…")).firstMatch
        try reveal(link, in: app)
        try tapAndCheckLink(link, in: app, name: ax5 ? "AX5 Atom preview" : "Atom preview")
        XCTAssertTrue(preview.exists, "Link tap must not replace the summary preview with a full reader")
        XCTAssertFalse(firstWithLabel("article summary", app).exists)
        XCTAssertFalse(app.buttons["reader.header.translate"].firstMatch.exists)
    }

    @MainActor
    private func verifyFullReaderLinks(ax5: Bool) throws {
        let app = launchLinkJourney("--reader-media-qa", ax5: ax5)
        let row = firstWithLabel("Boundary Notebook", app)
        try require(row, "Missing isolated full-text Queue item")
        row.tap()

        let mode = app.buttons["reader.readingMode"].firstMatch
        try require(mode, "Missing reading mode control")
        let link = app.links.matching(NSPredicate(format: "label == %@", "资料🙂…")).firstMatch
        XCTAssertTrue(firstWithLabel("Original:", app).waitForExistence(timeout: 8))
        try reveal(link, in: app)
        let context = ax5 ? "AX5 full reader" : "Full reader"
        try tapAndCheckLink(link, in: app, name: context + " / original")

        try reveal(mode, in: app)
        mode.tap()
        let translated = app.buttons["Translated"].firstMatch
        try require(translated, "Missing Translated reading mode")
        translated.tap()
        XCTAssertTrue(firstWithLabel("译文：", app).waitForExistence(timeout: 8))
        try reveal(link, in: app)
        try tapAndCheckLink(link, in: app, name: context + " / translated")
        XCTAssertTrue(firstWithLabel("译文：", app).exists, "Closing link must not change reading mode")
    }

    @MainActor
    private func tapAndCheckLink(_ link: XCUIElement, in app: XCUIApplication, name: String) throws {
        try require(link, "Expected a tappable link, not a generic paragraph or an ellipsized URL guess")
        let before = link.frame
        XCTAssertFalse(before.isEmpty)
        XCTAssertTrue(app.frame.contains(CGPoint(x: before.midX, y: before.midY)), "Link hit point must be on screen")
        let alert = app.alerts["Link destination"].firstMatch
        XCTAssertFalse(alert.exists, "The receipt must be new for this tap")
        link.tap()

        // Read the actual URL reported by the isolated opener, not source text or a fixture flag.
        XCTAssertTrue(alert.waitForExistence(timeout: 8), "No mock open receipt; do not permit external navigation")
        let expected = alert.staticTexts["https://destination.example/full?edition=2"].firstMatch
        XCTAssertTrue(expected.exists, "Wrong destination or a guessed/clipped href")
        evidence(app, expected, name + " / exact mock destination")
        let close = alert.buttons["Close"].firstMatch
        try require(close, "Missing Close control")
        close.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 8))
        try require(link, "Original hyperlink must remain in view after return, without another scroll")
        let after = link.frame
        XCTAssertTrue(app.frame.contains(CGPoint(x: after.midX, y: after.midY)))
        XCTAssertLessThanOrEqual(abs(after.midY - before.midY), 32, "Returned to a different reading position")
        evidence(app, link, name + " / return")
    }
}

extension ReaderPodIsolatedJourneyUITests {
    @MainActor
    func testInlineImageBlockedDoesNotRetryAndOpensArticleOriginal() throws {
        let app = launch("queue", "--reader-images-qa")
        try verifyBlockedInlineImage(app, name: "Inline image / host denied")
    }

    @MainActor
    func testInlineImageTimeoutRecoversThroughOneVisibleRetry() throws {
        let app = launch("queue", "--reader-images-qa", "--transient-image-qa")
        try verifyImageRetry(app, message: "Image timed out", name: "Inline image / timeout")
    }

    @MainActor
    func testInlineImageOfflineRecoversThroughOneVisibleRetry() throws {
        let app = launch("queue", "--reader-images-qa", "--offline-image-qa")
        try verifyImageRetry(app, message: "Image unavailable offline", name: "Inline image / offline")
    }

    @MainActor
    func testInlineImageHostDenialAndOriginalRemainReachableAX5() throws {
        let app = launch("queue", "--reader-images-qa", "-UIPreferredContentSizeCategoryName",
                         "UICTContentSizeCategoryAccessibilityXXXL")
        try verifyBlockedInlineImage(app, name: "AX5 inline image / host denied")
    }

    @MainActor
    private func openImageFixture(_ app: XCUIApplication) throws {
        let row = firstWithLabel("Boundary Notebook", app)
        try require(row, "Missing isolated saved article")
        row.tap()
        let readerMode = app.buttons["reader.readingMode"].firstMatch
        XCTAssertTrue(readerMode.waitForExistence(timeout: 8), "Expected the full reader before media retrieval")
    }

    @MainActor
    private func verifyBlockedInlineImage(_ app: XCUIApplication, name: String) throws {
        try openImageFixture(app)
        let blocked = firstWithLabel("Image blocked by host", app)
        XCTAssertTrue(blocked.waitForExistence(timeout: 6), "Expected a settled typed outcome")
        try reveal(blocked, in: app)
        let retry = app.buttons["reader.inlineImage.retryButton"].firstMatch
        XCTAssertFalse(retry.exists, "A completed 403 is not a retryable transport failure")
        XCTAssertFalse(firstWithLabel("Image unavailable offline", app).exists)
        XCTAssertFalse(app.descendants(matching: .any)["reader.inlineImage.loaded"].firstMatch.exists)
        evidence(app, blocked, name)

        let original = app.descendants(matching: .any)["reader.inlineImage.openOriginal"].firstMatch
        try reveal(original, in: app)
        try require(original, "Open Original must remain reachable independently of the image")
        let mock = app.alerts["Link destination"].firstMatch
        XCTAssertFalse(mock.exists, "Receipt must be new")
        original.tap()
        XCTAssertTrue(mock.waitForExistence(timeout: 8), "Original must be intercepted without browser dispatch")
        let originalURL = mock.staticTexts["https://publisher.example/posts/original"].firstMatch
        XCTAssertTrue(originalURL.exists, "Open Original must pass the article URL, never the inaccessible CDN asset")
        evidence(app, originalURL, name + " / exact canonical destination")
        let close = mock.buttons["Close"].firstMatch
        try require(close, "Missing Close")
        close.tap()
        XCTAssertTrue(mock.waitForNonExistence(timeout: 8))
        XCTAssertTrue(blocked.exists, "Viewing the publisher action does not grant access to the blocked image")
        XCTAssertFalse(retry.exists)
        XCTAssertTrue(app.buttons["reader.readingMode"].firstMatch.exists,
                      "Image refusal must not turn the article into a link-only or metadata-only state")
    }

    @MainActor
    private func verifyImageRetry(_ app: XCUIApplication, message: String, name: String) throws {
        try openImageFixture(app)
        let failure = firstWithLabel(message, app)
        XCTAssertTrue(failure.waitForExistence(timeout: 6), "Expected a settled typed outcome")
        try reveal(failure, in: app)
        XCTAssertFalse(firstWithLabel("Image blocked by host", app).exists)
        if message != "Image unavailable offline" {
            XCTAssertFalse(firstWithLabel("Image unavailable offline", app).exists)
        }
        let loaded = app.descendants(matching: .any)["reader.inlineImage.loaded"].firstMatch
        XCTAssertFalse(loaded.exists, "No completed image may be reported before recovery")
        let retry = app.buttons["reader.inlineImage.retryButton"].firstMatch
        try reveal(retry, in: app)
        evidence(app, retry, name + " / visible retry")
        retry.tap()
        XCTAssertTrue(loaded.waitForExistence(timeout: 8), "Image must actually appear after user retry")
        XCTAssertTrue(retry.waitForNonExistence(timeout: 8), "Retry affordance persists after successful load")
        XCTAssertFalse(failure.exists)
        XCTAssertTrue(app.buttons["reader.readingMode"].firstMatch.exists, "Image retry must remain in the same reader")
        evidence(app, loaded, name + " / image loaded")
    }
}

// Only a signed localhost fixture rotates while this is running. It records
// whether the exact viewport for the invalid continuation is presented again.
extension ReaderPodIsolatedJourneyUITests {
    @MainActor func testMountedRotationRetainsOnlyConfirmedViewport() throws {
        let app = paired("discover", actor: "a")
        let first = app.buttons["discover.card.moreOptions"].firstMatch
        try require(first, "No first item in signed Discover")
        let reload = app.buttons["discover.refresh"].firstMatch
        try require(reload, "No toolbar refresh")
        let credited = first.label
        XCTAssertTrue(credited.hasPrefix("More options for "))
        evidence(app, first, "Previous issue · first credit")
        reload.tap()
        let changed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND label != %@ AND label != ''", credited), object: first
        )
        XCTAssertEqual(XCTWaiter().wait(for: [changed], timeout: 18), .completed)
        let firstOfCurrent = first.label
        XCTAssertNotEqual(firstOfCurrent, credited)
        XCTAssertTrue(first.isHittable)
        let share = first.frame.intersection(app.frame)
        XCTAssertGreaterThan(share.width * share.height, first.frame.width * first.frame.height * 0.50)
        evidence(app, first, "Before publication changes · first on screen")
        print("First and second selection controls \(credited) \(firstOfCurrent)")
        let next = app.buttons["discover.nextSelection"].firstMatch
        for _ in 0..<18 {
            if next.exists && next.isHittable { break }
            app.swipeUp(velocity: .fast)
        }
        try require(next, "Can't advance after viewing the current selection")
        evidence(app, next, "Before publication changes · end")
        next.tap()
        let expired = firstWithLabel("This selection has changed. Refresh to start again.", app)
        XCTAssertTrue(expired.waitForExistence(timeout: 15))
        XCTAssertTrue(reload.isEnabled && reload.isHittable)
        evidence(app, expired, "Cursor from previous issue")
        reload.tap()
        let addition = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'More options for ' AND label ENDSWITH ' 139'")).firstMatch
        XCTAssertTrue(addition.waitForExistence(timeout: 15))
        XCTAssertTrue(expired.waitForNonExistence(timeout: 6))
        let visible = app.buttons.matching(identifier: "discover.card.moreOptions")
        let labels = visible.allElementsBoundByIndex.map(\.label)
        XCTAssertEqual(labels.count, 2)
        XCTAssertFalse(labels.contains(credited))
        XCTAssertFalse(labels.contains(firstOfCurrent))
        XCTAssertTrue(labels.allSatisfy { !$0.hasSuffix(" 136") && !$0.hasSuffix(" 137") && !$0.hasSuffix(" 138") })
        evidence(app, addition, "Active owner after fresh start")
        print("Active owner after rollover \(labels)")
        app.terminate()
        let other = paired("discover", actor: "b")
        let restored = other.buttons.matching(NSPredicate(format: "label == %@", credited)).firstMatch
        XCTAssertTrue(restored.waitForExistence(timeout: 16))
        let separate = other.buttons.matching(identifier: "discover.card.moreOptions").allElementsBoundByIndex.map(\.label)
        XCTAssertTrue(separate.contains(firstOfCurrent))
        evidence(other, restored, "Separate owner after publication changes")
        print("Independent owner after rollover \(separate)")
    }
}
extension ReaderPodIsolatedJourneyUITests {
    @MainActor func testWideMarkdownTablePreservesLinksAndScroll() throws {
        try verifyWideReferenceTable(ax5: false)
    }

    @MainActor func testWideMarkdownTableReflowsAX5() throws {
        try verifyWideReferenceTable(ax5: true)
    }


    @MainActor func testReaderAppearanceRelayoutKeepsReadingSection() throws {
        let app = launch("queue", "--reader-performance-copy-qa")
        let row = firstWithLabel("Reader Copy & Scroll Fixture", app)
        try require(row, "Missing the offline mixed Reader fixture")
        row.tap()
        let more = app.buttons["More reading options"].firstMatch
        try require(more, "Expected the ordinary Reader toolbar")

        // Use live accessibility rectangles rather than the product's synthetic
        // visibility metrics. No corrective gesture is performed after dismissal.
        func visibleAnchors() -> [String: CGFloat] {
            let window = app.frame
            guard !window.isEmpty && !window.isInfinite else { return [:] }
            let viewport = window.insetBy(dx: 8, dy: 140)
            let paragraphs = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Reader fixture anchor "))
            var positions: [String: CGFloat] = [:]
            var ambiguous: Set<String> = []
            for paragraph in paragraphs.allElementsBoundByIndex {
                guard paragraph.exists else { continue }
                let text = paragraph.label
                let key = String(text.dropFirst("Reader fixture anchor ".count).prefix(3))
                guard key.count == 3, let ordinal = Int(key), ordinal >= 4 else { continue }
                let frame = paragraph.frame
                guard !frame.isEmpty, !frame.isInfinite, frame.midX.isFinite, frame.midY.isFinite,
                      viewport.contains(CGPoint(x: frame.midX, y: frame.midY)) else { continue }
                if positions.updateValue(frame.midY, forKey: key) != nil { ambiguous.insert(key) }
            }
            for key in ambiguous { positions.removeValue(forKey: key) }
            return positions
        }

        func dismissAppearance(increaseSize: Bool) throws {
            try require(more, "Reader toolbar must remain reachable without scrolling")
            more.tap()
            let action = app.buttons["Appearance"].firstMatch
            try require(action, "Missing the ordinary Appearance menu action")
            action.tap()
            let bar = app.navigationBars["Appearance"].firstMatch
            let increase = app.buttons["Increase text size"].firstMatch
            try require(increase, "Expected the native Reader size stepper")
            if increaseSize {
                let size = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "[0-9]{2}pt")).firstMatch
                guard size.exists, let points = Int(size.label.dropLast(2)), points < 28 else {
                    return XCTFail("Current font size must be observable and below the maximum")
                }
                increase.tap()
                let updatedSize = app.staticTexts["\(points + 1)pt"].firstMatch
                XCTAssertTrue(updatedSize.waitForExistence(timeout: 4), "Appearance must show the next one-point size")
            }
            let done = bar.buttons["Done"].firstMatch
            try require(done, "No Done button in the Appearance sheet")
            done.tap()
            XCTAssertTrue(bar.waitForNonExistence(timeout: 6), "Appearance sheet must dismiss")
        }

        func assertAnchorRetained(
            _ anchor: String, before: CGFloat, current: [String: CGFloat], maxDelta: CGFloat, label: String
        ) throws -> CGFloat {
            let after = try XCTUnwrap(current[anchor], "The same unambiguous interior prose anchor must remain visible after " + label)
            let delta = after - before
            let attachment = XCTAttachment(string: anchor + ": " + String(format: "%+.1fpt", Double(delta)))
            attachment.name = label + " / same anchor vertical displacement"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTAssertLessThanOrEqual(abs(delta), maxDelta, "Unexpected displacement after " + label)
            evidence(app, label + " / visible prose")
            return after
        }

        var beforeControl = visibleAnchors()
        for _ in 0..<7 where beforeControl.isEmpty {
            app.swipeUp()
            beforeControl = visibleAnchors()
        }
        let middle = app.frame.midY
        let anchor = try XCTUnwrap(beforeControl.keys.sorted().min { lhs, rhs in
            abs((beforeControl[lhs] ?? .infinity) - middle) < abs((beforeControl[rhs] ?? .infinity) - middle)
        }, "Ordinary scroll must reach unambiguous interior prose past the fences")
        let originalY = try XCTUnwrap(beforeControl[anchor])
        try dismissAppearance(increaseSize: false)
        // Unchanged appearance must not jump. The real reflow allows the existing
        // Reader layout guard's 80pt functional budget, not a performance target.
        let afterControl = try assertAnchorRetained(
            anchor, before: originalY, current: visibleAnchors(), maxDelta: 12, label: "Dismiss Appearance unchanged"
        )
        try dismissAppearance(increaseSize: true)
        _ = try assertAnchorRetained(
            anchor, before: afterControl, current: visibleAnchors(), maxDelta: 80, label: "Increase Reader text size"
        )
    }

    @MainActor func testReaderMixedFixtureTraversesCodeBoundaryAndReturnsToAnchor() throws {
        try verifyReaderFixtureTraversal(control: false)
    }

    @MainActor func testReaderControlFixtureTraversesSameAnchors() throws {
        try verifyReaderFixtureTraversal(control: true)
    }

    @MainActor private func verifyReaderFixtureTraversal(control: Bool) throws {
        let app = control
            ? launch("queue", "--reader-performance-copy-qa", "--reader-performance-control")
            : launch("queue", "--reader-performance-copy-qa")
        let row = firstWithLabel("Reader Copy & Scroll Fixture", app)
        try require(row, "Missing the credentialless matched Reader fixture")
        row.tap()
        let initial = firstWithLabel("Reader fixture anchor 000", app)
        try reveal(initial, in: app)
        try require(initial, "Missing the shared start-of-Reader anchor")
        let code = app.buttons.matching(identifier: "reader.code.copy")
        if !control {
            let boundary = code.element(boundBy: 1)
            try reveal(boundary, in: app)
            try require(boundary, "Mixed Reader must actually traverse the second code fence")
        }
        let terminal = firstWithLabel("Reader fixture anchor 003", app)
        try reveal(terminal, in: app)
        try require(terminal, "Missing the same post-boundary prose in both variants")
        if control { XCTAssertFalse(code.firstMatch.exists) }
        for _ in 0..<7 where !(initial.exists && initial.isHittable) { app.swipeDown() }
        try require(initial, "Reversing the scroll must return to the same prose anchor")
        if control { XCTAssertFalse(code.firstMatch.exists) }
    }

    @MainActor func testFencedCodeCopyAndReadingPosition() throws {
        try verifyFencedCodeCopy(ax5: false)
    }

    @MainActor func testFencedCodeCopyAndReadingPositionAX5() throws {
        try verifyFencedCodeCopy(ax5: true)
    }

    @MainActor private func verifyFencedCodeCopy(ax5: Bool) throws {
        let category = ax5 ? "UICTContentSizeCategoryAccessibilityXXXL" : "UICTContentSizeCategoryL"
        let expectedSize = ax5 ? "Reader size: accessibility5" : "Reader size: large"
        let app = launch("queue", "--reader-performance-copy-qa", "--reader-copy-size-witness",
                         "-UIPreferredContentSizeCategoryName", category)
        let row = firstWithLabel("Reader Copy & Scroll Fixture", app)
        try require(row, "Missing isolated code fixture")
        row.tap()
        let copy = app.buttons.matching(identifier: "reader.code.copy")
        let note = app.buttons["reader_block_note_pin_blk_v1_0006_cfa0bfd3"].firstMatch
        let samples = [
            "\tlet literal = \"资料🙂 | 猫\"  \n\n    print(literal)\n    // preserve tail  ",
            "  SELECT 'emoji🙂';  \n\n\t-- second fence\n  -- second tail  "
        ]
        for (index, expected) in samples.enumerated() {
            let button = copy.element(boundBy: index)
            // The previous note sits below both fences. Return above it before
            // asking the shared downward-only reveal helper to find fence two.
            if index > 0 {
                for _ in 0..<7 where !(button.exists && button.isHittable) { app.swipeDown() }
            }
            try reveal(button, in: app)
            try require(button, "Missing scoped Copy code action")
            XCTAssertEqual(button.label, "Copy code")
            XCTAssertEqual(button.value as? String, expectedSize,
                           "The actual SwiftUI Copy button did not receive the expected Dynamic Type size")
            let before = button.frame
            XCTAssertGreaterThanOrEqual(before.width, 44)
            XCTAssertGreaterThanOrEqual(before.height, 44)
            button.tap()
            XCTAssertTrue(app.staticTexts["Code copied"].firstMatch.waitForExistence(timeout: 3))
            XCTAssertEqual(button.frame.minY, before.minY, accuracy: 2, "Copy moved the reading position")
            if index == 0 { evidence(app, ax5 ? "Copy confirmation · AX5" : "Copy confirmation · Large") }
            // Keep the pin vertically clear of the toolbar and toast. Its
            // accessibility frame can extend slightly past the trailing edge.
            @MainActor func noteHitPoint() -> XCUICoordinate? {
                guard note.exists, note.isHittable else { return nil }
                let pin = note.frame
                let screen = app.frame
                guard [pin, screen].allSatisfy({ frame in
                    !frame.isEmpty && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite)
                }) else { return nil }
                let viewport = screen.insetBy(dx: 2, dy: screen.height * 0.23)
                guard pin.height >= 44, viewport.minY <= pin.minY, pin.maxY <= viewport.maxY else { return nil }
                let visible = pin.intersection(viewport)
                guard !visible.isNull, visible.width >= 44 else { return nil }
                return note.coordinate(withNormalizedOffset: CGVector(
                    dx: (visible.midX - pin.minX) / pin.width,
                    dy: (visible.midY - pin.minY) / pin.height
                ))
            }
            for _ in 0..<7 {
                if noteHitPoint() != nil { break }
                let screen = app.frame
                let viewport = screen.insetBy(dx: 2, dy: screen.height * 0.23)
                let direction: CGFloat = note.exists && note.frame.midY < viewport.minY ? 1 : -1
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.51))
                let end = start.withOffset(CGVector(dx: 0, dy: direction * screen.height * 0.24))
                start.press(forDuration: 0.05, thenDragTo: end,
                            withVelocity: .slow, thenHoldForDuration: 0)
            }
            try require(note, "The fixture note pin must be reachable")
            guard let hitPoint = noteHitPoint() else {
                XCTFail("The fixture note pin must have a visible 44-point hit target before tapping; pin: \(note.frame), screen: \(app.frame)")
                return
            }
            hitPoint.tap()
            guard app.navigationBars["Edit Note"].firstMatch.waitForExistence(timeout: 8) else {
                XCTFail("The note pin must open the Edit Note sheet")
                return
            }
            let editor = app.textViews["reader.note.editor"].firstMatch
            try reveal(editor, in: app)
            guard editor.isHittable && (editor.value as? String) == "Fixture replacement target" else {
                XCTFail("The actual seeded editor must be visible before opening its edit menu")
                return
            }
            editor.press(forDuration: 0.8)
            guard let selectAll = nativeNoteEditAction("Select All", editor: editor, in: app) else { return }
            selectAll.tap()
            guard let paste = nativeNoteEditAction("Paste", editor: editor, in: app) else { return }
            paste.tap()
            XCTAssertTrue((editor.value as? String)?.utf8.elementsEqual(expected.utf8) == true,
                          "Native paste did not preserve exact canonical code")
            app.buttons["Cancel"].tap()
            let discard = app.buttons["Discard Changes"].firstMatch
            try require(discard, "Fixture note must not be written")
            discard.tap()
        }
    }
    /// Find an actual native edit-menu item, following only the observed iOS
    /// Next Page control. Never substitute a clipboard read or a screen tap.
    @MainActor private func nativeNoteEditAction(_ title: String, editor: XCUIElement,
                                                in app: XCUIApplication) -> XCUIElement? {
        let menuItems = app.menuItems
        @MainActor func fail(_ message: String) -> XCUIElement? {
            let attachment = XCTAttachment(string: app.debugDescription)
            attachment.name = "Native edit menu AX hierarchy · \(title)"
            attachment.lifetime = .keepAlways
            add(attachment)
            XCTFail(message)
            return nil
        }
        @MainActor func nativeActions() -> [XCUIElement]? {
            let compact = menuItems.allElementsBoundByIndex.filter { $0.exists && $0.isEnabled && $0.isHittable }
            // In the captured iOS AX5 tree, expansion rehosts native edit
            // actions as buttons inside cells of a separate collection, not
            // in the Edit Note form. Scope to that action signature.
            let collections = app.collectionViews
                .containing(NSPredicate(format: "label == %@", "Paste"))
                .allElementsBoundByIndex
            let insertion: Set<String> = ["Paste", "Select", "Select All", "AutoFill"]
            let selection: Set<String> = ["Cut", "Copy", "Paste"]
            var expanded: [[XCUIElement]] = []
            for collection in collections where collection.exists {
                guard !collection.textViews["reader.note.editor"].exists else { continue }
                let buttons = collection.cells.buttons.allElementsBoundByIndex.filter { $0.exists }
                let labels = Set(buttons.map(\.label))
                guard insertion.isSubset(of: labels) || selection.isSubset(of: labels) else { continue }
                expanded.append(buttons.filter { $0.isEnabled && $0.isHittable })
            }
            guard expanded.count <= 1 else { return nil }
            return compact + (expanded.first ?? [])
        }
        if nativeActions()?.isEmpty != false, !menuItems.firstMatch.waitForExistence(timeout: 8),
           nativeActions()?.isEmpty != false {
            return fail("Native edit menu did not appear for \(title)")
        }

        var visitedPages = Set<[String]>()
        for page in 0...3 {
            guard app.navigationBars["Edit Note"].firstMatch.exists, editor.exists,
                  (editor.value as? String) == "Fixture replacement target" else {
                return fail("The original seeded note editor is no longer available for \(title)")
            }

            guard let visible = nativeActions() else {
                return fail("Multiple native edit collections while looking for \(title)")
            }
            let labels = visible.map(\.label).sorted()
            guard !labels.isEmpty, visitedPages.insert(labels).inserted else {
                return fail("Native edit menu is missing or did not advance while looking for \(title)")
            }
            let matching = visible.filter { $0.label == title }
            guard matching.count <= 1 else {
                return fail("Native edit menu has multiple visible \(title) actions")
            }
            if let first = matching.first { return first }
            guard page < 3, let current = visible.max(by: { $0.frame.maxX < $1.frame.maxX }) else { break }

            let paging = app.buttons.matching(NSPredicate(format: "label == %@", "Next Page"))
                .allElementsBoundByIndex.filter { $0.exists && $0.isHittable }
            guard paging.count == 1, let next = paging.first else {
                return fail("Expected one visible native Next Page control while looking for \(title)")
            }
            let currentFrame = current.frame
            let nextFrame = next.frame
            // The native pager visibly abuts the menu's trailing item (about
            // 2pt overlap in the recorded AX5 hierarchy). Permit a small local
            // layout tolerance, not any same-row app button farther away.
            guard [currentFrame, nextFrame].allSatisfy({ frame in
                !frame.isEmpty && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite)
            }),
                  nextFrame.minX >= currentFrame.midX,
                  abs(nextFrame.minX - currentFrame.maxX) <= 12,
                  abs(nextFrame.midY - currentFrame.midY) <= 8 else {
                return fail("Next Page is not adjacent to the active native edit menu")
            }

            next.tap()
            // An old item can disappear before the expanded menu is ready,
            // or persist on the expanded page. Prefer positive readiness of
            // the requested native item within the existing transition bound.
            let requested = menuItems.matching(NSPredicate(format: "label == %@", title)).firstMatch
            let ready = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND hittable == true"), object: requested
            )
            if XCTWaiter().wait(for: [ready], timeout: 2) != .completed {
                guard let settled = nativeActions()?.map(\.label).sorted(),
                      !settled.isEmpty, settled != labels, !visitedPages.contains(settled) else {
                    return fail("No hittable native \(title) or changed menu page after Next Page")
                }
            }
            // The next loop resamples the live editor and proves uniqueness
            // before returning a tappable action or permitting another page.
        }

        return fail("Did not find native \(title) within four edit-menu pages")
    }

    @MainActor private func verifyWideReferenceTable(ax5: Bool) throws {
        let app = launchLinkJourney("--reader-structure-qa", ax5: ax5)
        let row = firstWithLabel("Reference Tables", app)
        try require(row, "Missing the ordinary structured Reader entry")
        row.tap()
        let table = app.descendants(matching: .any).matching(identifier: "reader.table").firstMatch
        try reveal(table, in: app)
        let sourceOne = "https://destination.example/reference/languages/reader/inline-resources/installation-and-devices-for-english-readers?edition=27&track=print#page-4"
        let sourceTwo = "https://other.example/library/approved-guides/reading-bridges/international-preservation-and-punctuation-supported-formats?release=2026-12&view=mobile#table-11"
        let old = app.links.matching(NSPredicate(format: "label == 'Reference'"))
        XCTAssertTrue(old.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(old.count, 2)
        func horizontal(_ wanted: XCUIElement) throws {
            // Gesture on the actual table, not the outer article scroller.
            for _ in 0..<10 {
                let bounds = table.frame.intersection(app.frame)
                if wanted.exists && wanted.isHittable && bounds.insetBy(dx: -1, dy: -1).contains(wanted.frame) { return }
                let towardStart = wanted.exists && !wanted.frame.isEmpty && wanted.frame.minX < bounds.minX
                let from = table.coordinate(withNormalizedOffset: CGVector(dx: towardStart ? 0.20 : 0.80, dy: 0.55))
                let to = table.coordinate(withNormalizedOffset: CGVector(dx: towardStart ? 0.80 : 0.20, dy: 0.55))
                from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.18)
            }
            try require(wanted, "Grid cell not reachable via horizontal scroll")
            XCTAssertTrue(table.frame.insetBy(dx: -1, dy: -1).contains(wanted.frame), "Grid cell is clipped")
        }
        func inspect(_ target: XCUIElement, url: String, name: String, inTable: Bool = true) throws {
            if inTable { try horizontal(target) }
            evidence(app, target, name + " · before")
            try require(target, "Expected a genuine linked cell")
            target.tap()
            let alert = app.alerts["Link destination"].firstMatch
            XCTAssertTrue(alert.waitForExistence(timeout: 8))
            evidence(app, alert, name + " · destination")
            // URL labels >128 characters are valid; XCTest's identifier subscript
            // is not. Verify the whole accessible label byte-for-byte.
            let complete = alert.staticTexts.matching(NSPredicate(format: "label == %@", url)).firstMatch
            guard complete.waitForExistence(timeout: 8) else {
                XCTFail("Expected the complete source URL including query and fragment")
                return
            }
            XCTAssertTrue(complete.label.utf8.elementsEqual(url.utf8), "The source URL changed in transit")
            let close = alert.buttons["Close"].firstMatch
            try require(close, "Cannot return to the table")
            close.tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 6))
            try require(target, "Returning from the destination lost the table position")
        }
        let bottom = app.staticTexts["松柏"].firstMatch
        try reveal(bottom, in: app)
        XCTAssertTrue(table.frame.insetBy(dx: -1, dy: -1).contains(bottom.frame), "Last row is clipped")
        evidence(app, bottom, "Bottom source row")
        try inspect(old.element(boundBy: 0), url: sourceOne, name: "First source anchor")
        try inspect(old.element(boundBy: 1), url: sourceTwo, name: "Second source anchor")
        let last = firstWithLabel("Already preserved", app)
        try horizontal(last)
        evidence(app, last, "Last source column")
        for _ in 0..<4 {
            if old.element(boundBy: 0).isHittable { break }
            table.swipeRight()
        }
        let mode = app.buttons["reader.readingMode"].firstMatch
        try require(mode, "Reading mode unavailable")
        mode.tap()
        let translated = app.buttons["Translated"].firstMatch
        try require(translated, "Missing Translated mode")
        translated.tap()
        let first = app.links["安装指南"].firstMatch
        let second = app.links["标点与格式说明"].firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        try inspect(first, url: sourceOne, name: "First translated anchor")
        try inspect(second, url: sourceTwo, name: "Second translated anchor")
        try horizontal(firstWithLabel("甲|乙", app))
        try horizontal(firstWithLabel("完整保留", app))
        evidence(app, table, "Last translated column")
        let paragraph = app.links["现场手册"].firstMatch
        try reveal(paragraph, in: app)
        try inspect(paragraph, url: "https://reference.example/long/original?section=reader#introduction", name: "Translated paragraph", inTable: false)
    }
}

extension ReaderPodIsolatedJourneyUITests {
    @MainActor func testMountedArticleIssueShowsOnlyTheCurrentPublicLink() throws {
        let app = paired("discover", actor: "a")
        let (title, suffix) = try availableStory(in: app, via: .article)
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@ AND NOT label BEGINSWITH %@",
            title, "More options", "Save ", "Archive "
        )).firstMatch
        try require(row, "Open the actual signed public article")
        row.tap()
        let first = firstWithLabel("Observation 1 for field note " + suffix, app)
        XCTAssertTrue(first.waitForExistence(timeout: 24))
        let more = app.buttons["More reading options"].firstMatch
        try require(more, "Reader menu after ordinary article open")
        more.tap()
        let issue = app.buttons["Report article issue"].firstMatch
        try reveal(issue, in: app)
        issue.tap()
        let expected = app.staticTexts["https://journal-" + suffix + ".example.org/article"].firstMatch
        try require(expected, "Show the exact approved public address before handing off to Mail")
        XCTAssertFalse(firstWithLabel("No article link will be included.", app).exists)
        let mail = app.buttons["Open Mail"].firstMatch
        try require(mail, "The note is optional")
        XCTAssertTrue(mail.isEnabled)
        evidence(app, "Report · verified public address")
        let cancel = app.buttons["Cancel"].firstMatch
        try require(cancel, "Cancel without passing the link to a mail app")
        cancel.tap()
        XCTAssertTrue(mail.waitForNonExistence(timeout: 7))
        XCTAssertTrue(more.waitForExistence(timeout: 8))
    }

    @MainActor func testReaderArticleIssueReviewAndMailUnavailable() throws {
        try checkArticleIssueFlow(ax5: false)
    }

    @MainActor func testReaderArticleIssueAtAccessibilitySize() throws {
        try checkArticleIssueFlow(ax5: true)
    }

    @MainActor private func checkArticleIssueFlow(ax5: Bool) throws {
        let app = launchLinkJourney("--reader-media-qa", ax5: ax5)
        let row = firstWithLabel("Boundary Notebook", app)
        try require(row, "Open the private stored fixture")
        row.tap()
        let more = app.buttons["More reading options"].firstMatch
        try require(more, "Article menu")
        more.tap()
        let report = app.buttons["Report article issue"].firstMatch
        try reveal(report, in: app)
        try require(report, "Report action in the article menu")
        report.tap()
        let action = app.buttons["Open Mail"].firstMatch
        try require(action, "Review before opening a mail draft")
        XCTAssertFalse(action.isEnabled)
        let audience = firstWithLabel("No article link will be included.", app)
        XCTAssertTrue(audience.waitForExistence(timeout: 8))
        XCTAssertFalse(firstWithLabel("https://publisher.example", app).exists)
        evidence(app, ax5 ? "Article report · accessibility size" : "Article report · no private link")
        let reason = app.buttons["reader.issue.reason"].firstMatch
        try require(reason, "Choose an issue")
        reason.tap()
        let broken = app.buttons["Broken link"].firstMatch
        try reveal(broken, in: app)
        try require(broken, "Report a broken article link")
        broken.tap()
        XCTAssertTrue(action.isEnabled)
        action.tap()
        let alert = app.alerts["Mail Unavailable"].firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.buttons["Copy Report"].firstMatch.exists)
        evidence(app, "Manual copy available · no email sent")
        // Do not affect any existing system pasteboard contents in this test.
        let stay = alert.buttons["Cancel"].firstMatch
        try reveal(stay, in: app)
        try require(stay, "Do not copy or contact support")
        stay.tap()
        XCTAssertTrue(alert.waitForNonExistence(timeout: 6))
        let cancel = app.buttons["Cancel"].firstMatch
        try require(cancel, "Dismiss without sending")
        cancel.tap()
        XCTAssertTrue(action.waitForNonExistence(timeout: 8))
        XCTAssertTrue(more.waitForExistence(timeout: 8))
    }
}
#endif

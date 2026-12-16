import XCTest
@testable import ReaderPod

private actor ControlledAudioSession {
    private var attempts: [Int: CheckedContinuation<Void, Never>] = [:]
    private var next = 0
    private var observed: [Int: CheckedContinuation<Void, Never>] = [:]
    func enter() async {
        next += 1
        let number = next
        await withCheckedContinuation { resume in
            attempts[number] = resume
            observed.removeValue(forKey: number)?.resume()
        }
    }
    func waitFor(_ number: Int) async {
        if attempts[number] != nil { return }
        await withCheckedContinuation { observed[number] = $0 }
    }
    func release(_ number: Int) { attempts.removeValue(forKey: number)?.resume() }
}

@MainActor
final class PlaybackLaunchTests: XCTestCase {
    func testNarrationResumesLastParagraphUntilActualCompletion() {
        var narration = NarrationCompletion()
        XCTAssertFalse(narration.shouldRestart(index: 3, count: 4))
        XCTAssertFalse(narration.shouldRestart(index: 0, count: 1))
        narration.complete()
        XCTAssertTrue(narration.shouldRestart(index: 3, count: 4))
        XCTAssertFalse(narration.shouldRestart(index: 0, count: 4))

        // A return to a specific paragraph supersedes an earlier completed run.
        narration.complete()
        narration.reset()
        XCTAssertFalse(narration.shouldRestart(index: 3, count: 4))
        XCTAssertFalse(narration.shouldRestart(index: 4, count: 4))
        XCTAssertFalse(narration.shouldRestart(index: -1, count: 4))
        XCTAssertFalse(narration.shouldRestart(index: 0, count: 0))
    }


    func testStopDuringActivationCannotPlayEvenIfActivationIgnoresCancellation() async {
        let driver = ControlledAudioSession()
        let gate = PlaybackLaunch { _ in await driver.enter() }
        var playback = 0
        let first = gate.activate(enhanceDialogue: true) { _ in playback += 1 }
        await driver.waitFor(1)
        XCTAssertTrue(gate.isPending)
        gate.cancel()
        await driver.release(1)
        await first.value
        XCTAssertEqual(playback, 0)
        XCTAssertFalse(gate.isPending)
    }

    func testLatePreviousAccountOrEpisodeCannotStartAfterNewSource() async {
        let driver = ControlledAudioSession()
        let gate = PlaybackLaunch { _ in await driver.enter() }
        var played: [String] = []
        let previous = gate.activate(enhanceDialogue: true) { _ in played.append("old") }
        await driver.waitFor(1)
        let next = gate.activate(enhanceDialogue: false) { ready in played.append(ready ? "new" : "failed") }
        await driver.waitFor(2)
        await driver.release(2)
        await next.value
        await driver.release(1)
        await previous.value
        XCTAssertEqual(played, ["new"])
        XCTAssertFalse(gate.isPending)
    }

    func testFailedActivationResetsGateWithoutStartingPlaybackAndAcceptsRetry() async {
        struct SessionFailure: Error {}
        let gate = PlaybackLaunch { enhanced in if enhanced { throw SessionFailure() } }
        var values: [Bool] = []
        await gate.activate(enhanceDialogue: true) { values.append($0) }.value
        XCTAssertEqual(values, [false])
        XCTAssertFalse(gate.isPending)
        await gate.activate(enhanceDialogue: false) { values.append($0) }.value
        XCTAssertEqual(values, [false, true])
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Run only with the existing isolated synthetic episode host. This uses a
/// real AVPlayer, locally generated silent WAV and no external speech service.
@MainActor
final class IsolatedRecordingTransportTests: XCTestCase {
    func testRealPauseRateEndAndReplayDoNotCompleteReading() async throws {
        let args = ProcessInfo.processInfo.arguments
        guard args.contains("--isolated-reader-qa"), args.contains("--episode-library"),
              args.contains("--short-recording") else {
            throw XCTSkip("Requires the isolated 12-second recording host.")
        }
        let store = try XCTUnwrap(ReaderPodIsolatedAcceptance.store)
        let item = try XCTUnwrap(store.items.first { $0.title == "Valley Signals" })
        let player = store.audioPlayer
        defer { player.stop() }
        let initialRead = item.isCompleted
        XCTAssertFalse(initialRead)
        player.playbackRate = 1
        player.startListening(item: item, startingAtLocatorID: "field-2")
        try await waitUntil { player.recordingPhase(for: item) == .playing && player.elapsedSeconds > 4.5 }
        player.pause()
        let position = player.elapsedSeconds
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(player.recordingPhase(for: item), .paused)
        XCTAssertEqual(player.elapsedSeconds, position, accuracy: 0.35)
        XCTAssertEqual(player.activeLocatorID, "field-2")
        player.playbackRate = 2
        player.togglePlayPause()
        try await waitUntil { player.recordingPhase(for: item) == .playing }
        let before = player.elapsedSeconds
        try await Task.sleep(for: .milliseconds(1_200))
        let moved = player.elapsedSeconds - before
        XCTAssertGreaterThan(moved, 1.5)
        XCTAssertLessThan(moved, 3.5)
        try await waitUntil { player.recordingPhase(for: item) == .ended }
        let terminal = player.elapsedSeconds
        XCTAssertEqual(terminal, 12, accuracy: 0.25)
        XCTAssertNil(player.activeLocatorID)
        player.playbackRate = 1
        player.togglePlayPause()
        try await waitUntil { player.recordingPhase(for: item) == .playing && player.activeLocatorID == "field-1" }
        XCTAssertLessThan(player.elapsedSeconds, 2)
        print("AV transport: paused=\(position) rate2_delta=\(moved) end=\(terminal) replay=\(player.elapsedSeconds)")
        player.pause()
        XCTAssertEqual(store.items.first { $0.id == item.id }?.isCompleted, initialRead)
    }

    private func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<180 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Expected AV transport state never arrived")
        throw NSError(domain: "SyntheticRecordingFixture", code: 1)
    }
}
#endif

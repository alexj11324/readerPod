import Foundation
import Testing
@testable import ReaderPodCore

private func timedCue(_ id: String, _ start: Int, _ end: Int, _ text: String = "Voice") -> TranscriptSegment {
    TranscriptSegment(locatorID: id, startMS: start, endMS: end, text: text)
}

@Test func cuesAreHalfOpenAndNeverStickOutsideTheirRealTimes() {
    let timeline = EpisodeCueTimeline([
        timedCue("first", 500, 1_000), timedCue("next", 1_000, 1_400), timedCue("last", 1_700, 1_900)
    ])
    for time in [Double.nan, .infinity, -.infinity, -1, 0, 0.499, 1.4, 1.5, 1.699, 1.9, 2] {
        #expect(timeline.activeLocator(at: time) == nil)
    }
    #expect(timeline.activeLocator(at: 0.5) == "first")
    #expect(timeline.activeLocator(at: 0.55) == "first")
    #expect(timeline.activeLocator(at: 1) == "next")
    #expect(timeline.activeLocator(at: 1.7) == "last")
}

@Test func cueOverlapResumesEarlierSpeakerWithStableTieOrder() {
    let timeline = EpisodeCueTimeline([
        timedCue("first guest", 1_000, 1_800), timedCue("other guest", 1_000, 1_500),
        timedCue("host", 0, 9_000), timedCue("interjection", 1_200, 1_400)
    ])
    #expect(timeline.activeLocator(at: 0) == "host")
    #expect(timeline.activeLocator(at: 1) == "first guest")
    #expect(timeline.activeLocator(at: 1.2) == "interjection")
    #expect(timeline.activeLocator(at: 1.4) == "first guest")
    #expect(timeline.activeLocator(at: 1.8) == "host")
    #expect(timeline.activeLocator(at: 9) == nil)
}

@Test func textOnlyWordAnchorsRemainTextNotImaginaryPlayback() {
    let rows = [
        timedCue("word", 12, 12, "A genuine word anchor."),
        timedCue("negative", -1, 900), timedCue("reverse", 250, 100),
        timedCue("blank", 50, 120, " \n"), timedCue("", 0, 700)
    ]
    #expect(rows.first?.text == "A genuine word anchor.")
    #expect(rows.allSatisfy { $0.seekTime == nil })
    #expect(EpisodeCueTimeline(rows).activeLocator(at: 0.1) == nil)
}

@Test func estimatedLengthCannotClipRealLongRecordingCue() {
    let requested = timedCue("long", 1_815_300, 1_823_000).seekTime
    #expect(requested == 1_815.3)
    #expect(RecordingSeekSequence.target(1_815.3, mediaDuration: nil) == 1_815.3)
    #expect(RecordingSeekSequence.target(1_815.3, mediaDuration: .nan) == 1_815.3)
    #expect(RecordingSeekSequence.target(1_815.3, mediaDuration: 1_800) == 1_800)
    #expect(RecordingSeekSequence.target(-15, mediaDuration: nil) == 0)
    #expect(RecordingSeekSequence.target(.infinity, mediaDuration: 100) == nil)
    #expect(RecordingSeekSequence.target(.nan, mediaDuration: 100) == nil)
}

@Test func onlyLastUninterruptedSeekCanAdvanceOrResume() {
    var gate = RecordingSeekSequence()
    let old = gate.begin(playAfter: true)
    let latest = gate.begin(playAfter: true)
    #expect(gate.finish(old, completed: true) == .stale)
    #expect(gate.intendsPlayback)
    gate.setPlayback(false)
    #expect(gate.finish(latest, completed: true) == .paused)
    let interrupted = gate.begin(playAfter: true)
    #expect(gate.finish(interrupted, completed: false) == .failed)
    let stopped = gate.begin(playAfter: true)
    gate.cancel()
    let newSession = gate.begin(playAfter: true)
    #expect(gate.finish(stopped, completed: true) == .stale)
    #expect(gate.finish(newSession, completed: true) == .resume)
    #expect(gate.finish(newSession, completed: true) == .stale)
}

@Test func queuedEndFromBeforeBackwardSeekCannotEndTheNewPassage() {
    var gate = RecordingSeekSequence()
    let old = gate.endObservationID
    #expect(gate.acceptsEnd(observedBy: old, at: 77, duration: nil))
    let seek = gate.begin(playAfter: true)
    #expect(!gate.acceptsEnd(observedBy: old, at: 77, duration: nil))
    #expect(!gate.acceptsEnd(observedBy: gate.endObservationID, at: 77, duration: nil))
    #expect(gate.finish(seek, completed: true) == .resume)
    #expect(!gate.acceptsEnd(observedBy: old, at: 31.2, duration: nil))
    #expect(!gate.acceptsEnd(observedBy: old, at: 31.2, duration: 77))
    let current = gate.endObservationID
    #expect(!gate.acceptsEnd(observedBy: current, at: 31.2, duration: 77))
    #expect(gate.acceptsEnd(observedBy: current, at: 77, duration: 77))
    #expect(gate.acceptsEnd(observedBy: current, at: 77, duration: nil))
    #expect(!gate.acceptsEnd(observedBy: current, at: .nan, duration: nil))
    gate.cancel()
    #expect(!gate.acceptsEnd(observedBy: current, at: 77, duration: nil))
}

@Test func oldWaitingObservationCannotRestartSpinnerAfterPauseOrEnd() {
    var gate = RecordingSeekSequence()
    #expect(gate.showsBuffering(launching: true, playing: false, ended: false, waiting: false))
    #expect(gate.showsBuffering(launching: false, playing: true, ended: false, waiting: true))
    #expect(!gate.showsBuffering(launching: false, playing: true, ended: false, waiting: false))
    #expect(!gate.showsBuffering(launching: false, playing: false, ended: true, waiting: true))
    #expect(!gate.showsBuffering(launching: false, playing: false, ended: false, waiting: true))
    let seek = gate.begin(playAfter: true)
    #expect(gate.showsBuffering(launching: false, playing: false, ended: true, waiting: false))
    gate.setPlayback(false)
    #expect(!gate.showsBuffering(launching: false, playing: false, ended: false, waiting: true))
    #expect(gate.finish(seek, completed: true) == .paused)
    #expect(!gate.showsBuffering(launching: false, playing: false, ended: false, waiting: true))
}

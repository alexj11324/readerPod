import Foundation

/// A cue is seekable only if the source supplied an actual nonempty interval.
/// A valid word with a zero-duration anchor still belongs in the transcript,
/// but can't advertise a period of playback or stand in for a timed cue.
public extension TranscriptSegment {
    var seekTime: TimeInterval? {
        guard startMS >= 0, endMS > startMS,
              !locatorID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Double(startMS) / 1_000
    }
}

/// Indexed once per recording, not scanned or retokenized on each player tick.
/// Intervals are [start, end). Overlaps prefer the latest starting speaker;
/// source order breaks ties and an earlier voice may continue afterward.
public struct EpisodeCueTimeline: Sendable {
    private struct Cue: Sendable {
        let start: TimeInterval
        let end: TimeInterval
        let index: Int
        let locatorID: String
        var latestEnd: TimeInterval
    }
    private let cues: [Cue]

    public init(_ segments: [TranscriptSegment]) {
        var values: [Cue] = []
        values.reserveCapacity(segments.count)
        for (index, segment) in segments.enumerated() {
            guard let start = segment.seekTime else { continue }
            values.append(Cue(
                start: start, end: Double(segment.endMS) / 1_000,
                index: index, locatorID: segment.locatorID, latestEnd: 0
            ))
        }
        // Traverse in reverse at lookup, hence inverse index order for ties.
        values.sort { $0.start == $1.start ? $0.index > $1.index : $0.start < $1.start }
        var latest: TimeInterval = 0
        for index in values.indices {
            latest = max(latest, values[index].end)
            values[index].latestEnd = latest
        }
        cues = values
    }

    public func activeLocator(at seconds: TimeInterval) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        var low = 0, high = cues.count
        while low < high {
            let mid = low + (high - low) / 2
            if cues[mid].start <= seconds { low = mid + 1 } else { high = mid }
        }
        while low > 0 {
            low -= 1
            let cue = cues[low]
            if cue.latestEnd <= seconds { break }
            if seconds < cue.end { return cue.locatorID }
        }
        return nil
    }
}

/// Only the most recent actual AVPlayer completion can own selection or
/// autoplay. Replacement, stop, sign-out and edition changes invalidate it.
public struct RecordingSeekSequence: Sendable {
    public enum Outcome: Equatable, Sendable { case stale, failed, paused, resume }
    private var pending: UUID?
    private var wantsPlayback = false
    public private(set) var endObservationID = UUID()

    /// NotificationCenter may have queued an end event before a seek on
    /// this very same player. Reject its original subscription, not merely
    /// pending seeks or outdated estimates of duration.
    public func acceptsEnd(
        observedBy observationID: UUID, at elapsed: TimeInterval, duration: TimeInterval?
    ) -> Bool {
        guard observationID == endObservationID, !isPending, elapsed.isFinite, elapsed >= 0 else { return false }
        guard let duration, duration.isFinite, duration > 0 else { return true }
        return elapsed + 0.25 >= duration
    }

    public init() {}
    public var isPending: Bool { pending != nil }
    public var intendsPlayback: Bool { isPending && wantsPlayback }

    /// A delayed callback cannot turn an already paused or finished
    /// recording back into a waiting one. A new seek owns its own intent.
    public func showsBuffering(launching: Bool, playing: Bool, ended: Bool, waiting: Bool) -> Bool {
        if isPending { return intendsPlayback }
        return launching || (playing && !ended && waiting)
    }

    public static func target(_ seconds: TimeInterval, mediaDuration: TimeInterval?) -> TimeInterval? {
        guard seconds.isFinite, seconds < Double(Int64.max) / 1_000 else { return nil }
        let nonnegative = max(0, seconds)
        guard let mediaDuration, mediaDuration.isFinite, mediaDuration > 0 else { return nonnegative }
        return min(nonnegative, mediaDuration)
    }

    public mutating func begin(playAfter: Bool) -> UUID {
        let token = UUID()
        pending = token
        endObservationID = token
        wantsPlayback = playAfter
        return token
    }

    public mutating func setPlayback(_ play: Bool) {
        if isPending { wantsPlayback = play }
    }

    public mutating func cancel() {
        endObservationID = UUID()
        pending = nil
        wantsPlayback = false
    }

    public mutating func finish(_ token: UUID, completed: Bool) -> Outcome {
        guard token == pending else { return .stale }
        let play = wantsPlayback
        pending = nil
        wantsPlayback = false
        guard completed else { return .failed }
        return play ? .resume : .paused
    }
}

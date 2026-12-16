import AVFoundation
import Foundation

/// The session is process-wide. Neither session negotiation nor legacy
/// synchronous activation runs on the actor handling playback UI.
actor PlaybackSession {
    static let shared = PlaybackSession()
    private enum SessionError: Error { case notActivated }

    func configure(enhanceDialogue: Bool) throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = enhanceDialogue ? .spokenAudio : .default
        if session.category != .playback || session.mode != mode || !session.categoryOptions.isEmpty {
            try session.setCategory(.playback, mode: mode, options: [])
        }
        #endif
    }

    func prepare(enhanceDialogue: Bool) async throws {
        try Task.checkCancellation()
        try configure(enhanceDialogue: enhanceDialogue)
        try Task.checkCancellation()
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if #available(iOS 27.0, *) {
            guard try await session.activate(options: []) else { throw SessionError.notActivated }
        } else {
            // Available on the iOS 18 floor. Isolated to this non-main actor.
            try session.setActive(true)
        }
        #endif
        try Task.checkCancellation()
    }
}

/// An interrupted, paused, replaced or revoked player must not resume
/// because an older async activation completed late.
@MainActor
final class PlaybackLaunch {
    typealias Prepare = @Sendable (Bool) async throws -> Void
    private let prepare: Prepare
    private var pending: Task<Void, Never>?
    private var ticket: UUID?

    init(prepare: @escaping Prepare = { try await PlaybackSession.shared.prepare(enhanceDialogue: $0) }) {
        self.prepare = prepare
    }

    var isPending: Bool { ticket != nil }

    func cancel() {
        ticket = nil
        pending?.cancel()
        pending = nil
    }

    @discardableResult
    func activate(
        enhanceDialogue: Bool,
        completion: @escaping @MainActor (Bool) -> Void
    ) -> Task<Void, Never> {
        cancel()
        let id = UUID()
        ticket = id
        let task = Task { @MainActor [weak self, prepare] in
            guard !Task.isCancelled else { return }
            let ready: Bool
            do {
                try await prepare(enhanceDialogue)
                ready = true
            } catch {
                ready = false
            }
            guard !Task.isCancelled, let self, self.ticket == id else { return }
            self.ticket = nil
            self.pending = nil
            completion(ready)
        }
        pending = task
        return task
    }
}


/// The last spoken paragraph can still be paused, buffering, or in progress.
/// Only the playback completion callback (not estimated duration) marks the end.
struct NarrationCompletion {
    private var finished = false

    mutating func complete() { finished = true }
    mutating func reset() { finished = false }

    mutating func shouldRestart(index: Int, count: Int) -> Bool {
        defer { reset() }
        return finished && index >= 0 && index < count
    }
}

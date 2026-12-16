import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer
import NaturalLanguage
import os
import OSLog
import ReaderPodCore
import SwiftUI

// MARK: - 004 Audio Player Controller (Real-Time Streaming Cloud TTS, Zero Cross-Voice Fallback)

/// Canonical 6-preset playback speed scale shared across the Audio Player and Profile settings.
public let AudioPlaybackSpeedPresets: [Double] = [0.8, 1.0, 1.3, 1.5, 1.8, 2.0]

/// Snaps any playback rate (including legacy saved values like `0.75` or `1.25`) to the nearest
/// canonical preset in `AudioPlaybackSpeedPresets`.
public func snappedAudioPlaybackSpeed(_ rate: Double) -> Double {
    guard rate.isFinite, rate > 0 else { return 1.0 }
    return AudioPlaybackSpeedPresets.min(by: { abs($0 - rate) < abs($1 - rate) }) ?? 1.0
}

/// Formats a playback speed cleanly as `0.8x`, `1x`, `1.3x`, `1.5x`, `1.8x`, `2x`.
public func formatAudioPlaybackSpeed(_ rate: Double) -> String {
    let snapped = snappedAudioPlaybackSpeed(rate)
    if abs(snapped.rounded() - snapped) < 0.001 {
        return "\(Int(snapped.rounded()))x"
    }
    return String(format: "%.1fx", snapped)
}

public enum AudioTrackMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case translated

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .original: return "Original"
        case .translated: return "Translated"
        }
    }

    public var shortLabel: String {
        switch self {
        case .original: return "Original"
        case .translated: return "Translated"
        }
    }
}

public enum SleepTimerOption: Equatable, Sendable {
    case off
    case minutes(Int)
    case endOfSection
    case endOfArticle

    public var shortBadge: String? {
        switch self {
        case .off: return nil
        case .minutes(let m): return m == 60 ? "1h" : "\(m)m"
        case .endOfSection: return "Ch."
        case .endOfArticle: return "End"
        }
    }
}

public enum VoicePreviewState: Equatable, Sendable {
    case idle
    case loading(String)
    case playing(String)
    case failed(String, String)
}

public struct AudioSectionChapter: Identifiable, Equatable, Sendable {
    public let id: String
    public let index: Int
    public let title: String
    public let locatorID: String
    public let blockIndex: Int
}

@MainActor
@Observable
public final class AudioPlayerController: NSObject {
    public var activeItem: LibraryItemViewModel?
    public var audioMode: AudioTrackMode = .original
    public var targetLanguage: SupportedLanguage = LanguagePreferences.defaultPreferredLanguage()
    public var isPlaying: Bool = false
    public var isBuffering: Bool = false
    public var isPlayingRemoteStream: Bool = false
    private var reachedRecordingEnd = false
    @ObservationIgnored private var narrationCompletion = NarrationCompletion()
    @ObservationIgnored private let playbackLaunch = PlaybackLaunch()

    enum RecordingPhase: Equatable {
        case playing, paused, ended, loading, failed

        var label: String {
            switch self {
            case .playing: return "Playing"
            case .paused: return "Paused"
            case .ended: return "Finished listening"
            case .loading: return "Loading audio"
            case .failed: return "Playback unavailable"
            }
        }
    }

    func recordingPhase(for item: LibraryItemViewModel) -> RecordingPhase? {
        guard let activeItem, activeItem.sameEpisode(as: item) else { return nil }
        if playbackErrorMessage != nil { return .failed }
        guard isPlayingRemoteStream else { return nil }
        if reachedRecordingEnd { return .ended }
        if isBuffering { return .loading }
        return isPlaying ? .playing : .paused
    }
    public var playbackRate: Double = 1.0 {
        didSet {
            let snapped = Self.snappedPlaybackRate(playbackRate)
            if abs(snapped - playbackRate) > 0.0001 {
                playbackRate = snapped
                return
            }
            if let streamPlayer = remoteStreamPlayer, isPlaying {
                streamPlayer.rate = Float(snapped)
            }
        }
    }
    public var enhanceDialogue: Bool = true {
        didSet {
            guard oldValue != enhanceDialogue else { return }
            UserDefaults.standard.set(enhanceDialogue, forKey: Self.enhanceDialogueDefaultsKey)
            applyAudioSessionPreferences()
        }
    }
    public var currentBlockIndex: Int = 0
    public var activeLocatorID: String?
    public var totalSeconds: Double = 0
    public var isOfflinePreviewFallback: Bool = false
    public var isExpandedPlayerPresented: Bool = false
    public var selectedVoiceName: String = TTSVoiceCatalog.defaultVoice(forLanguageCode: "en").displayName
    public var previewState: VoicePreviewState = .idle
    public var previewingVoiceID: String? {
        switch previewState {
        case .loading(let id), .playing(let id):
            return id
        case .idle, .failed:
            return nil
        }
    }
    public var sleepTimerMinutes: Int? = nil
    public var sleepTimerOption: SleepTimerOption = .off
    public var sleepTimerRemainingLabel: String? = nil
    public var playbackErrorMessage: String? = nil {
        didSet { if playbackErrorMessage == nil { shouldChooseAlternateVoice = false } }
    }
    public private(set) var shouldChooseAlternateVoice = false

    /// High-frequency (5–10Hz) playback tick state isolated from low-frequency session state
    /// so parent views observing `isPlaying` / `activeLocatorID` never re-render on every word tick.
    public let tickState = AudioPlaybackTickState()

    public var elapsedSeconds: Double {
        get { tickState.elapsedSeconds }
        set { tickState.elapsedSeconds = newValue }
    }

    public var activeSpokenRange: NSRange? {
        get { tickState.activeSpokenRange }
        set { tickState.activeSpokenRange = newValue }
    }

    public static let availableRates: [Double] = AudioPlaybackSpeedPresets
    public static func snappedPlaybackRate(_ rate: Double) -> Double {
        snappedAudioPlaybackSpeed(rate)
    }
    public static func formattedPlaybackRate(_ rate: Double) -> String {
        formatAudioPlaybackSpeed(rate)
    }
    public static var availableVoices: [String] { TTSVoiceCatalog.allVoices.map(\.displayName) }
    public static let availableSleepTimers: [Int] = [5, 10, 15, 30, 45, 60]

    /// Real extracted section chapters ONLY from actual `heading` blocks in the article.
    /// Returns empty if the article has fewer than 2 real headings (never fabricates chapters).
    public var realChapters: [AudioSectionChapter] {
        let headings = spokenBlocks.enumerated().filter { $0.element.blockType == "heading" }
        guard headings.count >= 2 else { return [] }
        return headings.enumerated().map { chapterIdx, entry in
            AudioSectionChapter(
                id: entry.element.locatorID,
                index: chapterIdx + 1,
                title: entry.element.plainText,
                locatorID: entry.element.locatorID,
                blockIndex: entry.offset
            )
        }
    }

    public var currentChapter: AudioSectionChapter? {
        realChapters.last(where: { $0.blockIndex <= currentBlockIndex }) ?? realChapters.first
    }

    public var remainingSeconds: Double {
        max(0, totalSeconds - elapsedSeconds)
    }

    public var remainingMinutesLabel: String {
        if remainingSeconds <= 1 {
            return "Done"
        }
        let adjustedSeconds = remainingSeconds / max(playbackRate, 0.5)
        let mins = max(1, Int(ceil(adjustedSeconds / 60.0)))
        return "\(mins) min left"
    }

    private static let enhanceDialogueDefaultsKey = "readerpod.audio.enhanceDialogue"
    private static let playbackRateDefaultsKey = "readerpod.audio.playbackRate"
    private static let voicePreferenceDefaultsKey = "readerpod.audio.voice"
    private static let ttsAutoDetectDefaultsKey = "readerpod.customize.ttsAutoDetect"
    private static let headphoneDoubleDefaultsKey = "readerpod.customize.headphoneDouble"
    private static let headphoneTripleDefaultsKey = "readerpod.customize.headphoneTriple"

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "AudioPlayerController")
    private static let directAudioExtensions: Set<String> = [
        "mp3", "m4a", "wav", "aac", "ogg", "opus", "flac", "m4b"
    ]

    private final class ObserverCancellationBag: Sendable {
        private let tasks = OSAllocatedUnfairLock(initialState: [Task<Void, Never>]())

        func insert(_ task: Task<Void, Never>) {
            tasks.withLock { $0.append(task) }
        }

        func cancelAll() {
            let pending = tasks.withLock { state -> [Task<Void, Never>] in
                let copy = state
                state.removeAll()
                return copy
            }
            for task in pending {
                task.cancel()
            }
        }

        deinit {
            cancelAll()
        }
    }

    private let streamingPlayer = StreamingMP3AudioPlayer()
    private var streamingBlockHasStarted: Bool = false
    private var streamingBlockAudioData: Data?
    private var remoteStreamPlayer: AVPlayer?
    @ObservationIgnored private var recordingSeek = RecordingSeekSequence()
    @ObservationIgnored private var recordingCues = EpisodeCueTimeline([])
    private var mediaDuration: TimeInterval?
    private var remoteStreamTimeObserver: Any?
    private var remoteStreamEndTask: Task<Void, Never>?
    private var remoteStreamFailedTask: Task<Void, Never>?
    private var remoteStreamStatusObservation: NSKeyValueObservation?
    private var remoteStreamTimeControlObservation: NSKeyValueObservation?
    private var remoteStreamDurationTask: Task<Void, Never>?
    private let sessionObserverTasks = ObserverCancellationBag()
    private var wasPlayingBeforeInterruption: Bool = false
    private var wasPlayingBeforePreview: Bool = false
    private let previewStreamingPlayer = StreamingMP3AudioPlayer()
    private var previewSynthTask: Task<Void, Never>?
    private var previewAudioCache: [String: Data] = [:]
    private var previewOwner: String?
    private var activeSynthTask: Task<Void, Never>?
    private var prefetchedAudioTasks: [String: Task<Data?, Never>] = [:]
    private var prefetchedAudioCache: [String: Data] = [:]
    private var cloudWordTask: Task<Void, Never>?
    private var currentSpokenText: String = ""
    private var narrationSegments: [NarrationPlan.Segment] = []
    private var narrationSegment = 0
    private var deliveredSeconds: Double = 0
    private var streamGeneration = UUID()
    private var activeNarrationOwner: String?
    private var blockDurations: [Double] = []
    private var sleepDeadline: Date?
    private var lastAppliedVoicePreference: String?

    public var isTTSAutoDetectEnabled: Bool {
        if UserDefaults.standard.object(forKey: Self.ttsAutoDetectDefaultsKey) == nil {
            return true
        }
        return UserDefaults.standard.bool(forKey: Self.ttsAutoDetectDefaultsKey)
    }

    public override init() {
        super.init()
        if UserDefaults.standard.object(forKey: Self.enhanceDialogueDefaultsKey) != nil {
            self.enhanceDialogue = UserDefaults.standard.bool(forKey: Self.enhanceDialogueDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.playbackRateDefaultsKey) != nil {
            let savedRate = UserDefaults.standard.double(forKey: Self.playbackRateDefaultsKey)
            if savedRate > 0 {
                let snapped = Self.snappedPlaybackRate(savedRate)
                self.playbackRate = snapped
                if abs(snapped - savedRate) > 0.0001 {
                    UserDefaults.standard.set(snapped, forKey: Self.playbackRateDefaultsKey)
                }
            }
        }
        syncVoiceFromUserDefaults(forLanguageCode: LanguagePreferences.defaultPreferredLanguage().rawValue, force: true)
        configureRemoteCommands()
        refreshRemoteCommandPreferences()
        configureAudioSessionObservers()
    }

    deinit {
        sessionObserverTasks.cancelAll()
    }

    public var hasActiveSession: Bool {
        activeItem != nil
    }

    /// Episode page ≠ playable stream. Only use an explicit publisher
    /// enclosure or a canonical URL that actually identifies an audio file.
    enum CueAction: Equatable {
        case play, jump
    }

    var recordingGeneration: UUID { streamGeneration }

    func cueAction(_ segment: TranscriptSegment, in item: LibraryItemViewModel) -> CueAction? {
        guard let time = segment.seekTime, item.textScope.isCurrent,
              Self.directAudioStreamURL(for: item) != nil else { return nil }
        if canSeekRecording(item) {
            if let duration = mediaDuration, time >= duration { return nil }
            return .jump
        }
        return .play
    }

    /// A row may still be on screen when the player, grant or episode changes.
    /// Its target must exist in the current transcript before issuing a seek.
    func activateCue(
        _ segment: TranscriptSegment, displayed: LibraryItemViewModel, current: LibraryItemViewModel,
        generation: UUID, action: CueAction
    ) {
        guard generation == recordingGeneration, current.sameEpisode(as: displayed), current.hasUsableTranscript,
              current.transcriptSegments.contains(segment), cueAction(segment, in: current) == action,
              let seconds = segment.seekTime else { return }
        switch action {
        case .jump:
            seekRecording(to: seconds, playAfter: isPlaying || playbackLaunch.isPending || recordingSeek.intendsPlayback,
                          isCue: true)
        case .play:
            startListening(item: current, startingAtLocatorID: segment.locatorID)
        }
    }

    func canSeekRecording(_ item: LibraryItemViewModel) -> Bool {
        guard let playing = activeItem, playing.textScope.isCurrent,
              remoteStreamPlayer != nil, isPlayingRemoteStream else { return false }
        return Self.canContinue(playing, after: item)
    }

    static func canContinue(_ playing: LibraryItemViewModel, after updated: LibraryItemViewModel?) -> Bool {
        guard let updated, playing.id == updated.id, playing.articleID == updated.articleID,
              playing.readOwnerKey == updated.readOwnerKey, playing.contentVersion == updated.contentVersion,
              playing.accessState == updated.accessState, playing.sourceType == updated.sourceType,
              updated.permitsOriginalAudio else { return false }
        if playing.sourceType == .podcast {
            guard playing.sameEpisode(as: updated), let audio = directAudioStreamURL(for: updated) else { return false }
            return audio == directAudioStreamURL(for: playing)
        }
        return updated.canonicalURL == playing.canonicalURL
    }

    public static func directAudioStreamURL(for item: LibraryItemViewModel) -> URL? {
        guard item.permitsOriginalAudio else { return nil }
        func source(_ raw: String?) -> URL? {
            guard let raw, let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http"
            else { return nil }
            return url
        }
        if item.sourceType == .podcast, let media = source(item.audioEnclosureURL),
           media.scheme?.lowercased() == "https",
           !["html", "htm"].contains(media.pathExtension.lowercased()) { return media }
        guard let canonical = source(item.canonicalURL),
              directAudioExtensions.contains(canonical.pathExtension.lowercased()) else { return nil }
        return canonical
    }

    /// Native playback needs no AI grant. Cloud transcription always
    /// requires a genuine session, except the explicitly local simulator test.
    static func transcriptionToken(endpoint: URL) async throws -> String? {
        try await LiveServicesManager.mediaCredential(endpoint: endpoint)
    }

    internal static let nonSpokenBlockTypes: Set<String> = ["cover", "video", "image", "divider", "table"]
    private static let nonSpeakableTrimCharacters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{200B}"))

    internal static func filterSpokenBlocks(_ blocks: [ContentBlock]) -> [ContentBlock] {
        blocks.filter { block in
            !nonSpokenBlockTypes.contains(block.blockType)
                && !block.plainText.trimmingCharacters(in: nonSpeakableTrimCharacters).isEmpty
        }
    }

    public var spokenBlocks: [ContentBlock] {
        guard let item = activeItem else { return [] }
        return Self.filterSpokenBlocks(ArticleEditorialMetadata.enrichedBlocks(for: item))
    }

    public func startListening(
        item: LibraryItemViewModel,
        mode: AudioTrackMode? = nil,
        targetLanguage: SupportedLanguage = LanguagePreferences.defaultPreferredLanguage(),
        startingAtLocatorID: String? = nil
    ) {
        // An episode and an article are different media. Never synthesize a
        // podcast description as if it were the original recording.
        guard item.sourceType != .podcast ||
                (item.textScope.isCurrent && Self.directAudioStreamURL(for: item) != nil) else { return }
        self.targetLanguage = targetLanguage
        if let mode {
            self.audioMode = mode
        }
        stopVoicePreview()
        playbackLaunch.cancel()
        let isSameItem = activeItem.map { Self.canContinue($0, after: item) } ?? false
        if !isSameItem {
            narrationCompletion.reset()
            cancelAllPrefetches()
        }
        activeItem = item
        playbackErrorMessage = nil

        if let streamURL = Self.directAudioStreamURL(for: item) {
            let startingSeconds: Double
            if let startingAtLocatorID,
               let segment = item.transcriptSegments.first(where: { $0.locatorID == startingAtLocatorID }),
               let time = segment.seekTime {
                startingSeconds = time
            } else if isSameItem, remoteStreamPlayer != nil, !reachedRecordingEnd {
                startingSeconds = elapsedSeconds
            } else {
                startingSeconds = 0
            }

            refreshRemoteCommandPreferences()
            startRemoteAudioStream(url: streamURL, item: item, startingAtSeconds: startingSeconds)
            return
        }

        teardownRemoteStreamPlayer()
        recalculateDurations()

        if let startingAtLocatorID,
           let idx = spokenBlocks.firstIndex(where: { $0.locatorID == startingAtLocatorID }) {
            narrationCompletion.reset()
            currentBlockIndex = idx
        } else if !isSameItem {
            if let saved = item.progressLocatorID,
               item.progressRatio > 0.01,
               item.progressRatio < 0.95,
               let idx = spokenBlocks.firstIndex(where: { $0.locatorID == saved }) {
                currentBlockIndex = idx
            } else {
                currentBlockIndex = 0
            }
        } else if narrationCompletion.shouldRestart(index: currentBlockIndex, count: spokenBlocks.count) {
            currentBlockIndex = 0
            elapsedSeconds = 0
        }

        if spokenBlocks.indices.contains(currentBlockIndex) {
            activeLocatorID = spokenBlocks[currentBlockIndex].locatorID
            elapsedSeconds = cumulativeDuration(before: currentBlockIndex)
        }
        wasPlayingBeforePreview = false
        let activeLang = activeSpokenLanguageCode
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        ensureSelectedVoiceSupports(languageCode: activeLang)
        refreshRemoteCommandPreferences()
        speakCurrentBlock()
    }

    public func retryPlayback() {
        guard let item = activeItem, !shouldChooseAlternateVoice else { return }
        stopVoicePreview()
        wasPlayingBeforePreview = false
        playbackErrorMessage = nil
        if let streamURL = Self.directAudioStreamURL(for: item) {
            refreshRemoteCommandPreferences()
            startRemoteAudioStream(url: streamURL, item: item, startingAtSeconds: elapsedSeconds)
        } else {
            refreshRemoteCommandPreferences()
            speakCurrentBlock()
        }
    }

    public func playPause() {
        togglePlayPause()
    }

    public func togglePlayPause() {
        guard let item = activeItem, !shouldChooseAlternateVoice else { return }
        if recordingSeek.isPending {
            let play = !recordingSeek.intendsPlayback
            recordingSeek.setPlayback(play)
            isBuffering = play
            return
        }
        if isPlaying || playbackLaunch.isPending {
            pause()
        } else {
            stopVoicePreview()
            wasPlayingBeforePreview = false
            if let streamPlayer = remoteStreamPlayer {
                if reachedRecordingEnd {
                    seekRecording(to: 0, playAfter: true)
                } else {
                    resumeRecording(streamPlayer, item: item)
                }
            } else if Self.directAudioStreamURL(for: item) != nil {
                retryPlayback()
            } else if streamingBlockHasStarted,
                      !streamingPlayer.isPlaying,
                      streamingPlayer.decodedDuration > 0 {
                // The amount decoded so far is not an end-of-stream event.
                // The underlying player tells us whether it can resume.
                let generation = streamGeneration
                isBuffering = true
                playbackLaunch.activate(enhanceDialogue: enhanceDialogue) { [weak self] ready in
                    guard let self, self.streamGeneration == generation else { return }
                    self.isBuffering = false
                    guard ready else { self.audioActivationFailed(); return }
                    guard let owner = self.activeNarrationOwner, owner == LiveServicesManager.currentUserID,
                          self.activeItem?.id == item.id else { self.stop(); return }
                    self.streamingPlayer.setRate(self.playbackRate)
                    self.streamingPlayer.resume()
                    self.isPlaying = self.streamingPlayer.isPlaying
                    if self.isPlaying {
                        self.startCloudWordTimer()
                        self.updateNowPlayingInfo()
                    } else { self.speakCurrentBlock() }
                }
            } else {
                if narrationCompletion.shouldRestart(index: currentBlockIndex, count: spokenBlocks.count) {
                    currentBlockIndex = 0
                    elapsedSeconds = 0
                }
                speakCurrentBlock()
            }
        }
    }

    public func pause() {
        recordingSeek.setPlayback(false)
        playbackLaunch.cancel()
        activeSynthTask?.cancel()
        activeSynthTask = nil
        isBuffering = false
        remoteStreamPlayer?.pause()
        if streamingPlayer.isPlaying {
            streamingPlayer.pause()
        } else if streamingPlayer.isStreaming {
            streamingPlayer.stop()
            streamingBlockHasStarted = false
        }
        stopCloudWordTimer()
        isPlaying = false
        updateNowPlayingInfo()
    }

    public func stop() {
        reachedRecordingEnd = false
        narrationCompletion.reset()
        activeNarrationOwner = nil
        previewOwner = nil
        previewAudioCache.removeAll()
        stopVoicePreview()
        cancelAllPrefetches()
        wasPlayingBeforePreview = false
        wasPlayingBeforeInterruption = false
        stopLocalAndCloudTTS()
        teardownRemoteStreamPlayer()
        isPlaying = false
        isBuffering = false
        sleepDeadline = nil
        sleepTimerMinutes = nil
        sleepTimerOption = .off
        sleepTimerRemainingLabel = nil
        playbackErrorMessage = nil
        activeItem = nil
        activeLocatorID = nil
        activeSpokenRange = nil
        currentBlockIndex = 0
        elapsedSeconds = 0
        totalSeconds = 0
        isExpandedPlayerPresented = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    public func setSleepTimer(minutes: Int?) {
        if let minutes, minutes > 0 {
            setSleepTimer(option: .minutes(minutes))
        } else {
            setSleepTimer(option: .off)
        }
    }

    public func setSleepTimer(option: SleepTimerOption) {
        sleepTimerOption = option
        switch option {
        case .off:
            sleepTimerMinutes = nil
            sleepDeadline = nil
        case .minutes(let mins):
            sleepTimerMinutes = mins
            sleepDeadline = Date().addingTimeInterval(Double(mins) * 60.0)
        case .endOfSection, .endOfArticle:
            sleepTimerMinutes = nil
            sleepDeadline = nil
        }
        updateSleepTimerRemainingLabel()
    }

    /// Active language code for TTS narration & Voice Picker filtering.
    /// Returns the translated target language when in translated mode, detects the original article language
    /// when Auto-Detect Language is enabled, and honors configured preferred audio language otherwise.
    public var activeSpokenLanguageCode: String {
        if audioMode == .translated {
            return TTSVoiceCatalog.normalizedLanguageCode(targetLanguage.rawValue)
        }
        if isTTSAutoDetectEnabled, let item = activeItem {
            let firstText = item.blocks
                .first(where: { $0.blockType != "image" && $0.blockType != "video" && !$0.plainText.isEmpty })?
                .plainText ?? ""
            let sample = "\(item.title) \(firstText)"
            if let detected = detectedLanguageCode(for: sample) {
                return TTSVoiceCatalog.normalizedLanguageCode(detected)
            }
        }
        if let prefs = ReaderPodAppStore.current?.languagePreferences {
            let preferred = prefs.ttsFollowsReadingLanguage
                ? prefs.preferredReadLanguage
                : prefs.preferredAudioLanguage
            return TTSVoiceCatalog.normalizedLanguageCode(preferred.rawValue)
        }
        return "en"
    }

    public func syncReadingLanguage(isTranslated: Bool, targetLanguage newTargetLanguage: SupportedLanguage) {
        self.targetLanguage = newTargetLanguage
        let desiredMode: AudioTrackMode = isTranslated ? .translated : .original
        if audioMode != desiredMode {
            switchAudioMode(to: desiredMode)
        } else {
            let lang = activeSpokenLanguageCode
            let currentVoice = TTSVoiceCatalog.voice(named: selectedVoiceName)
            if !currentVoice.supports(languageCode: lang) {
                selectedVoiceName = TTSVoiceCatalog.defaultVoice(forLanguageCode: lang).displayName
            }
        }
    }

    public func stopVoicePreview() {
        previewSynthTask?.cancel()
        previewSynthTask = nil
        previewStreamingPlayer.stop()
        previewState = .idle
    }

    public func finishVoicePreviewAndResumeIfNeeded() {
        stopVoicePreview()
        if wasPlayingBeforePreview {
            wasPlayingBeforePreview = false
            if !isPlaying, activeItem != nil {
                togglePlayPause()
            }
        }
    }

    public func selectVoice(_ voice: TTSVoiceOption) {
        stopVoicePreview()
        let shouldResume = isPlaying || wasPlayingBeforePreview
        wasPlayingBeforePreview = false
        if selectedVoiceName != voice.displayName, shouldChooseAlternateVoice {
            playbackErrorMessage = nil
        }
        selectedVoiceName = voice.displayName
        let activeLang = activeSpokenLanguageCode
        TTSVoiceCatalog.setDefaultVoice(voice, forLanguageCode: activeLang)
        UserDefaults.standard.set(voice.displayName, forKey: Self.voicePreferenceDefaultsKey)
        lastAppliedVoicePreference = voice.displayName
        // Always discard any stale old-voice player/utterance/prefetch even when paused,
        // so both immediate switch and subsequent Resume use the newly selected voice.
        cancelAllPrefetches()
        if !isPlayingRemoteStream {
            stopLocalAndCloudTTS(shuttingDownEngine: !shouldResume)
            if shouldResume {
                speakCurrentBlock()
            }
        }
    }

    public func selectVoice(_ name: String) {
        selectVoice(TTSVoiceCatalog.voice(named: name))
    }

    /// Issue #6: Cached voice preview — replays from in-memory cache on repeat taps (zero duplicate TTS calls).
    public func previewVoice(_ voice: TTSVoiceOption) {
        if previewingVoiceID == voice.id {
            stopVoicePreview()
            return
        }
        if isPlaying || playbackLaunch.isPending {
            wasPlayingBeforePreview = isPlaying
            pause()
        }
        stopVoicePreview()
        previewState = .loading(voice.id)

        let previewLang = voice.supports(languageCode: activeSpokenLanguageCode)
            ? activeSpokenLanguageCode
            : (voice.languageCodes.first ?? "en")
        let sampleText: String
        switch TTSVoiceCatalog.normalizedLanguageCode(previewLang) {
        case "zh-Hans":
            sampleText = "你好，这是 ReaderPod 官方音色试听。"
        case "ja":
            sampleText = "こんにちは。ReaderPodの公式音声プレビューです。"
        case "ko":
            sampleText = "안녕하세요. ReaderPod 공식 음성 미리듣기입니다."
        case "es":
            sampleText = "Hola, esta es una vista previa de la voz oficial de ReaderPod."
        case "fr":
            sampleText = "Bonjour, ceci est un aperçu de la voix officielle ReaderPod."
        default:
            sampleText = "Hello, this is a ReaderPod official voice preview."
        }

        previewSynthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.previewState == .loading(voice.id) else { return }
            guard let actor = LiveServicesManager.currentUserID else {
                self.previewState = .failed(voice.id, "Sign in to preview cloud voices.")
                return
            }
            let catalog = RemoteVoiceCatalog.shared
            await catalog.loadIfNeeded(forLanguageCode: previewLang)
            guard !Task.isCancelled, actor == LiveServicesManager.currentUserID,
                  self.previewState == .loading(voice.id) else { return }
            guard catalog.permits(voice, language: previewLang) else {
                self.previewState = .failed(voice.id, catalog.unavailableMessage(for: previewLang))
                return
            }
            let permission = ReaderCloudSharing.Request(
                .previewVoice, documentID: "sample-" + voice.id, revision: 1, recipient: voice.provider
            )
            guard await ReaderCloudSharing.shared.authorize(permission),
                  !Task.isCancelled, actor == LiveServicesManager.currentUserID,
                  self.previewState == .loading(voice.id) else {
                if !Task.isCancelled, self.previewState == .loading(voice.id) { self.previewState = .idle }
                return
            }
            do { try await PlaybackSession.shared.prepare(enhanceDialogue: self.enhanceDialogue) }
            catch {
                if !Task.isCancelled, self.previewState == .loading(voice.id) {
                    self.previewState = .failed(voice.id, "Audio is unavailable right now. Try again.")
                }
                return
            }
            guard !Task.isCancelled, self.previewState == .loading(voice.id),
                  actor == LiveServicesManager.currentUserID, ReaderCloudSharing.shared.hasGrant(permission) else { return }
            if self.previewOwner != actor {
                self.previewAudioCache.removeAll()
                self.previewOwner = actor
            }
            if let cached = self.previewAudioCache[voice.id] {
                self.previewStreamingPlayer.playData(
                    cached,
                    rate: 1.0,
                    onComplete: { [weak self] _, _ in
                        guard let self, self.previewState == .playing(voice.id) else { return }
                        self.previewState = .idle
                    },
                    onError: { [weak self] error in
                        guard let self else { return }
                        Self.logger.warning("Cached voice preview playback failed for \(voice.id, privacy: .private): \(error.localizedDescription, privacy: .private)")
                        self.previewAudioCache.removeValue(forKey: voice.id)
                        if self.previewState == .loading(voice.id) || self.previewState == .playing(voice.id) {
                            self.previewState = .failed(
                                voice.id,
                                "Unable to load preview for \(voice.displayName). Check your connection and try again."
                            )
                        }
                    }
                )
                if self.previewStreamingPlayer.isPlaying {
                    self.previewState = .playing(voice.id)
                }
                return
            }

            guard let request = try? await self.buildCloudTTSRequest(
                text: sampleText, voice: voice, language: previewLang, actor: actor, permission: permission
            ) else {
                if !Task.isCancelled, self.previewState == .loading(voice.id) {
                    self.previewState = .failed(voice.id, "Sign in again to preview cloud voices.")
                }
                return
            }
            guard !Task.isCancelled, actor == LiveServicesManager.currentUserID,
                  self.previewState == .loading(voice.id) else { return }
            self.previewStreamingPlayer.playStream(
                request: request,
                rate: 1.0,
                onHeaderValidation: { http in
                    Self.validateCloudTTSHeaders(http, requestedVoice: voice)
                },
                onFirstAudio: { [weak self] in
                    guard let self, self.previewState == .loading(voice.id) else { return }
                    self.previewState = .playing(voice.id)
                },
                onComplete: { [weak self] completedData, _ in
                    guard let self else { return }
                    if completedData.count > 256, actor == LiveServicesManager.currentUserID,
                       actor == self.previewOwner {
                        self.previewAudioCache[voice.id] = completedData
                    }
                    if self.previewState == .playing(voice.id) || self.previewState == .loading(voice.id) {
                        self.previewState = .idle
                    }
                },
                onError: { [weak self] error in
                    guard let self else { return }
                    Self.logger.warning("Streaming voice preview failed for \(voice.id, privacy: .private): \(String(describing: error), privacy: .private)")
                    LiveServicesManager.track("tts_synthesis_failed", properties: [
                        "voice_id": voice.id,
                        "provider": voice.provider.rawValue,
                        "context": "voice_preview",
                        "error_category": ReliabilityErrorCategory.classify(error).rawValue
                    ])
                    if self.previewState == .loading(voice.id) || self.previewState == .playing(voice.id) {
                        self.previewState = .failed(
                            voice.id,
                            Self.voiceFailure(error) ?? "Unable to load preview for \(voice.displayName). Check your connection and try again."
                        )
                    }
                }
            )
        }
    }

    public func switchAudioMode(to newMode: AudioTrackMode) {
        guard audioMode != newMode else { return }
        guard !isPlayingRemoteStream else {
            audioMode = newMode
            updateNowPlayingInfo()
            return
        }
        let preservedLocator = activeLocatorID
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS(shuttingDownEngine: !wasPlaying)
        audioMode = newMode
        // Automatically switch to the user's saved default voice for the active language (Issue #6)
        let targetLangCode = activeSpokenLanguageCode
        selectedVoiceName = TTSVoiceCatalog.defaultVoice(forLanguageCode: targetLangCode).displayName
        recalculateDurations()
        if let preservedLocator,
           let idx = spokenBlocks.firstIndex(where: { $0.locatorID == preservedLocator }) {
            currentBlockIndex = idx
            activeLocatorID = preservedLocator
            elapsedSeconds = cumulativeDuration(before: idx)
        }
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func setPlaybackRate(_ newRate: Double) {
        let snapped = Self.snappedPlaybackRate(newRate)
        playbackRate = snapped
        UserDefaults.standard.set(snapped, forKey: Self.playbackRateDefaultsKey)
        if let streamPlayer = remoteStreamPlayer {
            if isPlaying {
                streamPlayer.rate = Float(playbackRate)
            }
            updateNowPlayingInfo()
            return
        }
        if streamingBlockHasStarted || streamingPlayer.isPlaying || streamingPlayer.isStreaming {
            streamingPlayer.setRate(playbackRate)
            updateNowPlayingInfo()
            return
        }
        updateNowPlayingInfo()
    }

    public func seekToLocator(_ locatorID: String) {
        if isPlayingRemoteStream {
            guard remoteStreamPlayer != nil else { return }
            if let segment = activeItem?.transcriptSegments.first(where: { $0.locatorID == locatorID }),
               let time = segment.seekTime {
                seek(to: time)
            }
            return
        }
        guard let idx = spokenBlocks.firstIndex(where: { $0.locatorID == locatorID }) else { return }
        narrationCompletion.reset()
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS(shuttingDownEngine: !wasPlaying)
        currentBlockIndex = idx
        activeLocatorID = locatorID
        elapsedSeconds = cumulativeDuration(before: idx)
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func skipForward(seconds: Double = 30) {
        skip(seconds: abs(seconds))
    }

    public func skipBackward(seconds: Double = 15) {
        skip(seconds: -abs(seconds))
    }

    public func skip(seconds delta: Double) {
        if isPlayingRemoteStream {
            seek(to: elapsedSeconds + delta)
            return
        }
        guard !spokenBlocks.isEmpty else { return }
        let targetTime = min(max(elapsedSeconds + delta, 0), max(totalSeconds - 1, 0))
        var running: Double = 0
        var targetIndex = 0
        for (idx, dur) in blockDurations.enumerated() {
            if running + dur >= targetTime {
                targetIndex = idx
                break
            }
            running += dur
            targetIndex = idx
        }
        if delta > 0 && targetIndex == currentBlockIndex {
            let activeDur = max(streamingPlayer.decodedDuration, currentBlockIndex < blockDurations.count ? blockDurations[currentBlockIndex] : 0)
            if streamingBlockHasStarted, !streamingPlayer.isStreaming, streamingPlayer.currentTime + delta < activeDur - 0.5 {
                seek(to: targetTime)
                return
            }
            if currentBlockIndex + 1 < spokenBlocks.count {
                let nextIndex = currentBlockIndex + 1
                seek(to: cumulativeDuration(before: nextIndex))
                return
            }
        }
        seek(to: targetTime)
    }

    public func seek(to targetSeconds: Double) {
        if isPlayingRemoteStream {
            let resume = isPlaying || playbackLaunch.isPending || recordingSeek.intendsPlayback
            seekRecording(to: targetSeconds, playAfter: resume)
            return
        }
        guard !spokenBlocks.isEmpty else { return }
        narrationCompletion.reset()
        let targetTime = min(max(targetSeconds, 0), max(totalSeconds - 1, 0))
        var running: Double = 0
        var targetIndex = 0
        for (idx, dur) in blockDurations.enumerated() {
            if running + dur >= targetTime {
                targetIndex = idx
                break
            }
            running += dur
            targetIndex = idx
        }
        if targetIndex == currentBlockIndex, narrationSegments.count <= 1,
           !isPlayingRemoteStream,
           !streamingPlayer.isStreaming,
           let buffered = streamingBlockAudioData ?? (streamingPlayer.accumulatedData.count > 256 ? streamingPlayer.accumulatedData : nil),
           streamingPlayer.decodedDuration > 0.5 {
            let blockStart = cumulativeDuration(before: currentBlockIndex)
            let offsetInBlock = min(max(targetTime - blockStart, 0), max(streamingPlayer.decodedDuration - 0.05, 0))
            let wasPlaying = isPlaying
            let seekBlockIdx = currentBlockIndex
            streamingPlayer.playData(
                buffered,
                rate: playbackRate,
                startOffset: offsetInBlock,
                onComplete: { [weak self] _, _ in
                    guard let self, self.isPlaying, self.currentBlockIndex == seekBlockIdx else { return }
                    self.stopCloudWordTimer()
                    self.advanceAfterBlockFinished()
                }
            )
            streamingBlockHasStarted = true
            if !wasPlaying {
                streamingPlayer.pause()
            } else {
                isPlaying = true
                startCloudWordTimer()
            }
            elapsedSeconds = blockStart + offsetInBlock
            updateNowPlayingInfo()
            return
        }
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS(shuttingDownEngine: !wasPlaying)
        currentBlockIndex = targetIndex
        activeLocatorID = spokenBlocks[targetIndex].locatorID
        elapsedSeconds = targetTime
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func textToSpeak(for block: ContentBlock) -> String {
        textToSpeak(for: block, cache: .shared)
    }

    func textToSpeak(for block: ContentBlock, cache: LiveTranslationCache) -> String {
        if let activeItem, !activeItem.textScope.isCurrent { return "" }
        switch audioMode {
        case .original:
            return block.plainText
        case .translated:
            if let activeItem, let liveTranslated = cache.committedTranslatedText(
                for: block, targetLanguage: targetLanguage, scope: activeItem.textScope
            ),
               !liveTranslated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return liveTranslated
            }
            return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        }
    }

    // MARK: - Private Speech & Media Session

    private func stopLocalAndCloudTTS(shuttingDownEngine: Bool = true) {
        playbackLaunch.cancel()
        streamGeneration = UUID()
        narrationSegments.removeAll()
        narrationSegment = 0
        deliveredSeconds = 0
        activeSynthTask?.cancel()
        activeSynthTask = nil
        isBuffering = false
        if shuttingDownEngine {
            streamingPlayer.stop()
        } else {
            streamingPlayer.stopForNewPlayback()
        }
        streamingBlockHasStarted = false
        streamingBlockAudioData = nil
        stopCloudWordTimer()
    }

    private func configureAudioSessionObservers() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let interruptionTask = Task { @MainActor [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.interruptionNotification,
                object: session
            ) {
                guard let self else { break }
                guard let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
                    continue
                }
                switch type {
                case .began:
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.stopVoicePreview()
                    if self.isPlaying || self.playbackLaunch.isPending {
                        self.pause()
                    }
                case .ended:
                    let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
                    let shouldResume = self.wasPlayingBeforeInterruption && options.contains(.shouldResume)
                    self.wasPlayingBeforeInterruption = false
                    if shouldResume && !self.isPlaying && self.activeItem != nil {
                        self.togglePlayPause()
                    }
                @unknown default:
                    break
                }
            }
        }
        let routeChangeTask = Task { @MainActor [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: AVAudioSession.routeChangeNotification,
                object: session
            ) {
                guard let self else { break }
                guard let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw),
                      reason == .oldDeviceUnavailable else {
                    continue
                }
                self.pause()
            }
        }
        sessionObserverTasks.insert(interruptionTask)
        sessionObserverTasks.insert(routeChangeTask)
        #endif
    }

    private func startRemoteAudioStream(url: URL, item: LibraryItemViewModel, startingAtSeconds: Double) {
        reachedRecordingEnd = false
        stopLocalAndCloudTTS()
        teardownRemoteStreamPlayer()
        playbackErrorMessage = nil

        #if DEBUG && targetEnvironment(simulator)
        let mediaURL: URL
        if ReaderPodIsolatedAcceptance.requested {
            guard let local = ReaderPodIsolatedAcceptance.syntheticRecording(for: url) else {
                playbackErrorMessage = "Original audio is unavailable in this test."
                return
            }
            mediaURL = local
        } else {
            mediaURL = url
        }
        #else
        let mediaURL = url
        #endif
        let playerItem = AVPlayerItem(url: mediaURL)
        #if DEBUG && targetEnvironment(simulator)
        if ReaderPodIsolatedAcceptance.requested && ReaderPodLoopbackSession.active != nil {
            IsolatedRecordingProbe.attach(playerItem, local: mediaURL)
        }
        #endif
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = true

        remoteStreamPlayer = player
        isPlayingRemoteStream = true
        isOfflinePreviewFallback = false
        isBuffering = true
        activeSpokenRange = nil
        totalSeconds = max(1, Double(max(1, item.estimatedMinutes) * 60))
        // A display estimate is never evidence of media duration or playback.
        recordingCues = EpisodeCueTimeline(item.transcriptSegments)
        activeLocatorID = nil
        elapsedSeconds = 0

        remoteStreamTimeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) {
            [weak self, weak player] _, _ in
            Task { @MainActor in
                guard let self, let player, self.remoteStreamPlayer === player else { return }
                // An earlier KVO notification can reach the main actor after
                // pause, seek completion or EOF. Consult live transport state.
                self.isBuffering = self.recordingSeek.showsBuffering(
                    launching: self.playbackLaunch.isPending, playing: self.isPlaying,
                    ended: self.reachedRecordingEnd, waiting: player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                )
            }
        }

        remoteStreamDurationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let duration = try await playerItem.asset.load(.duration)
                guard !Task.isCancelled, self.remoteStreamPlayer === player else { return }
                let seconds = CMTimeGetSeconds(duration)
                if seconds.isFinite && seconds > 0 {
                    self.mediaDuration = seconds
                    self.totalSeconds = seconds
                    self.updateNowPlayingInfo()
                }
            } catch {
                Self.logger.debug("Remote stream duration not yet available: \(error.localizedDescription, privacy: .private)")
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        remoteStreamTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.remoteStreamPlayer === player else { return }
                // Delivery may have queued before a seek. Read this player's
                // current time rather than reapplying an old observer sample.
                let seconds = player.currentTime().seconds
                if !self.recordingSeek.isPending, !self.reachedRecordingEnd, seconds.isFinite, seconds >= 0 {
                    self.elapsedSeconds = seconds
                    self.syncActiveTranscriptLocator(forElapsedSeconds: seconds)
                }
                if let currentItem = player.currentItem {
                    let dur = CMTimeGetSeconds(currentItem.duration)
                    if dur.isFinite && dur > 0 {
                        self.mediaDuration = dur
                        if abs(self.totalSeconds - dur) > 0.5 {
                            self.totalSeconds = dur
                            self.updateNowPlayingInfo()
                        }
                    }
                }
                if let deadline = self.sleepDeadline {
                    if Date() >= deadline {
                        self.sleepDeadline = nil
                        self.sleepTimerMinutes = nil
                        self.sleepTimerOption = .off
                        self.sleepTimerRemainingLabel = nil
                        self.pause()
                    } else {
                        self.updateSleepTimerRemainingLabel()
                    }
                }
            }
        }

        remoteStreamStatusObservation = playerItem.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let rawMessage = observedItem.error?.localizedDescription ?? "Unknown AVPlayerItem error"
            let friendlyMessage = Self.friendlyStreamErrorMessage(for: observedItem.error)
            Task { @MainActor in
                guard let self, self.remoteStreamPlayer === player else { return }
                Self.logger.error("Remote audio stream failed: \(rawMessage, privacy: .private)")
                self.playbackErrorMessage = friendlyMessage
                self.isPlaying = false
                self.teardownRemoteStreamPlayer(resetRemoteMode: false)
                self.updateNowPlayingInfo()
            }
        }

        remoteStreamFailedTask = Task { @MainActor [weak self] in
            for await notification in NotificationCenter.default.notifications(
                named: .AVPlayerItemFailedToPlayToEndTime,
                object: playerItem
            ) {
                guard let self, self.remoteStreamPlayer === player else { break }
                let rawError = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                let rawMessage = rawError?.localizedDescription ?? "Audio stream failed before completion."
                Self.logger.error("Remote audio stream failed to play to end: \(rawMessage, privacy: .private)")
                self.playbackErrorMessage = Self.friendlyStreamErrorMessage(for: rawError)
                self.isPlaying = false
                self.teardownRemoteStreamPlayer(resetRemoteMode: false)
                self.updateNowPlayingInfo()
                break
            }
        }

        if startingAtSeconds > 0 {
            seekRecording(to: startingAtSeconds, playAfter: true, isCue: true)
        } else {
            observeRecordingEnd(player, item: item)
            resumeRecording(player, item: item)
        }
    }

    private func observeRecordingEnd(_ player: AVPlayer, item: LibraryItemViewModel) {
        remoteStreamEndTask?.cancel()
        guard let playerItem = player.currentItem else { return }
        let observation = recordingSeek.endObservationID
        let ended = NotificationCenter.default.notifications(
            named: .AVPlayerItemDidPlayToEndTime, object: playerItem
        )
        remoteStreamEndTask = Task { @MainActor [weak self] in
            for await _ in ended {
                guard !Task.isCancelled, let self, self.remoteStreamPlayer === player,
                      player.currentItem === playerItem, self.canSeekRecording(item) else { break }
                let now = player.currentTime().seconds
                guard self.recordingSeek.acceptsEnd(
                    observedBy: observation, at: now, duration: self.mediaDuration
                ) else { continue }
                if self.sleepTimerOption == .endOfArticle || self.sleepTimerOption == .endOfSection {
                    self.sleepTimerOption = .off
                }
                self.reachedRecordingEnd = true
                self.isPlaying = false
                self.isBuffering = false
                self.activeLocatorID = nil
                if now.isFinite, now >= 0 { self.elapsedSeconds = now }
                self.updateNowPlayingInfo()
            }
        }
    }

    private func seekRecording(to requested: TimeInterval, playAfter: Bool, isCue: Bool = false) {
        guard let player = remoteStreamPlayer, let item = activeItem, canSeekRecording(item) else { return }
        let currentDuration = player.currentItem?.duration.seconds
        let duration = currentDuration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? mediaDuration
        guard let target = RecordingSeekSequence.target(requested, mediaDuration: duration) else { return }
        if isCue, let duration, requested >= duration {
            playbackErrorMessage = "This timestamp is beyond the end of the recording."
            return
        }
        remoteStreamEndTask?.cancel()
        remoteStreamEndTask = nil
        let token = recordingSeek.begin(playAfter: playAfter)
        let generation = streamGeneration
        playbackLaunch.cancel()
        player.pause()
        playbackErrorMessage = nil
        activeLocatorID = nil
        isPlaying = false
        isBuffering = playAfter
        let position = CMTime(seconds: target, preferredTimescale: 1_000)
        player.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.remoteStreamPlayer === player,
                      self.streamGeneration == generation else { return }
                let outcome = self.recordingSeek.finish(token, completed: finished)
                guard outcome != .stale else { return }
                guard self.canSeekRecording(item) else { self.stop(); return }
                self.observeRecordingEnd(player, item: item)
                self.isBuffering = false
                let actual = player.currentTime().seconds
                let outsideRecording = isCue && self.mediaDuration.map { requested >= $0 } == true
                guard outcome != .failed, actual.isFinite, actual >= 0,
                      !outsideRecording, !isCue || abs(actual - target) < 0.25 else {
                    self.playbackErrorMessage = "Couldn’t jump to that time. Try again."
                    self.updateNowPlayingInfo()
                    return
                }
                self.reachedRecordingEnd = false
                self.elapsedSeconds = actual
                self.syncActiveTranscriptLocator(forElapsedSeconds: actual)
                self.updateNowPlayingInfo()
                if outcome == .resume { self.resumeRecording(player, item: item) }
            }
        }
    }

    private func resumeRecording(_ player: AVPlayer, item: LibraryItemViewModel) {
        isBuffering = true
        isPlaying = false
        playbackErrorMessage = nil
        playbackLaunch.activate(enhanceDialogue: enhanceDialogue) { [weak self, weak player] ready in
            guard let self, let player, self.remoteStreamPlayer === player else { return }
            guard self.canSeekRecording(item) else { self.stop(); return }
            guard ready else { self.audioActivationFailed(); return }
            player.playImmediately(atRate: Float(self.playbackRate))
            self.isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            self.isPlaying = true
            self.updateNowPlayingInfo()
        }
    }

    private func audioActivationFailed() {
        playbackErrorMessage = "Audio is unavailable right now. Try playing again."
        isPlaying = false
        isBuffering = false
        updateNowPlayingInfo()
    }

    private nonisolated static func friendlyStreamErrorMessage(for error: Error?) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return "You appear to be offline. Check your connection and tap to retry."
            case .timedOut:
                return "Audio stream timed out. Check your connection and tap to retry."
            default:
                break
            }
        }
        return "Unable to stream audio. Check your connection and tap to retry."
    }

    /// The same playback session may receive a newly verified transcript
    /// without seeking, restarting playback or changing the selected asset.
    func acceptVerifiedTranscript(_ item: LibraryItemViewModel) {
        guard let activeItem, item.sameEpisode(as: activeItem),
              !activeItem.hasUsableTranscript, item.hasUsableTranscript else { return }
        self.activeItem = item
        recordingCues = EpisodeCueTimeline(item.transcriptSegments)
        if !recordingSeek.isPending && !reachedRecordingEnd {
            syncActiveTranscriptLocator(forElapsedSeconds: elapsedSeconds)
        }
    }

    private func teardownRemoteStreamPlayer(resetRemoteMode: Bool = true) {
        playbackLaunch.cancel()
        recordingSeek.cancel()
        remoteStreamPlayer?.currentItem?.cancelPendingSeeks()
        recordingCues = EpisodeCueTimeline([])
        mediaDuration = nil
        if isPlayingRemoteStream { activeLocatorID = nil }
        remoteStreamDurationTask?.cancel()
        remoteStreamDurationTask = nil
        if let observer = remoteStreamTimeObserver, let player = remoteStreamPlayer {
            player.removeTimeObserver(observer)
        }
        remoteStreamTimeObserver = nil
        remoteStreamEndTask?.cancel()
        remoteStreamEndTask = nil
        remoteStreamFailedTask?.cancel()
        remoteStreamFailedTask = nil
        remoteStreamStatusObservation?.invalidate()
        remoteStreamStatusObservation = nil
        remoteStreamTimeControlObservation?.invalidate()
        remoteStreamTimeControlObservation = nil
        remoteStreamPlayer?.pause()
        remoteStreamPlayer = nil
        if resetRemoteMode {
            isPlayingRemoteStream = false
        }
        isBuffering = false
    }

    private func syncActiveTranscriptLocator(forElapsedSeconds seconds: Double) {
        let next = recordingCues.activeLocator(at: seconds)
        if activeLocatorID != next { activeLocatorID = next }
    }

    private func containsCJKCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x4E00...0x9FFF,
                 0x3400...0x4DBF,
                 0x3040...0x309F,
                 0x30A0...0x30FF,
                 0xAC00...0xD7AF:
                return true
            default:
                return false
            }
        }
    }

    private func recalculateDurations() {
        let translatedIsCJK = audioMode == .translated && (targetLanguage == .zhHans || targetLanguage == .ja || targetLanguage == .ko)
        blockDurations = spokenBlocks.map { block in
            let text = textToSpeak(for: block)
            let charsPerSecond: Double = (translatedIsCJK || containsCJKCharacters(text)) ? 4.5 : 14.0
            let wordEstimate = max(4.0, Double(text.count) / charsPerSecond)
            return wordEstimate
        }
        totalSeconds = max(1, blockDurations.reduce(0, +))
    }

    private func cumulativeDuration(before index: Int) -> Double {
        guard index > 0 else { return 0 }
        return blockDurations.prefix(min(index, blockDurations.count)).reduce(0, +)
    }

    private static func validateCloudTTSHeaders(_ http: HTTPURLResponse, requestedVoice: TTSVoiceOption) -> String? {
        if requestedVoice.provider != .edgeTTS,
           let resolvedProvider = http.value(forHTTPHeaderField: "X-ReaderPod-TTS-Provider"),
           resolvedProvider == "edge_tts_fallback" {
            LiveServicesManager.track("tts_voice_fallback", properties: [
                "voice_id": requestedVoice.id,
                "requested_provider": requestedVoice.provider.rawValue,
                "resolved_provider": resolvedProvider
            ])
            return "Unexpected cross-voice fallback (\(resolvedProvider)) rejected for \(requestedVoice.displayName)."
        }
        return nil
    }

    private static func voiceFailure(_ error: Error) -> String? {
        guard let reason = error as? StreamingMP3Error else { return nil }
        switch reason {
        case .voiceUnavailable: return "This cloud voice is unavailable. Choose another available voice."
        case .httpStatus(401): return "Sign in again to continue listening."
        case .httpStatus(403): return "Cloud voices aren’t available for this account."
        case .httpStatus(413): return "This passage is too long for the voice service."
        default: return nil
        }
    }

    private func buildCloudTTSRequest(
        text: String, voice: TTSVoiceOption, language: String?, actor: String,
        permission: ReaderCloudSharing.Request
    ) async throws -> URLRequest {
        let base = LiveServicesManager.apiBaseURL
        let endpoint = base.appendingPathComponent("reader-audio/audio/synthesize")
        guard !Task.isCancelled, actor == LiveServicesManager.currentUserID,
              let language, RemoteVoiceCatalog.shared.permits(voice, language: language),
              ReaderCloudSharing.shared.hasGrant(permission), permission.recipient == voice.provider,
              let token = try await LiveServicesManager.mediaCredential(endpoint: endpoint),
              !Task.isCancelled, actor == LiveServicesManager.currentUserID
        else { throw ReaderPodAPIError.missingAuthToken }
        let client = ReaderPodAPIClient(baseURL: base, tokenProvider: StaticAuthTokenProvider(token: token))
        let request = try await client.narrationRequest(
            text: text, provider: voice.provider.rawValue, voiceID: voice.providerVoiceID, language: language
        )
        guard !Task.isCancelled, actor == LiveServicesManager.currentUserID, request.url == endpoint,
              let authorized = ReaderCloudSharing.shared.attestedNarration(
                request, permission: permission, recipient: voice.provider, actor: actor
              ) else { throw ReaderPodAPIError.missingAuthToken }
        return authorized
    }

    private func failNarration(_ message: String, changeVoice: Bool = false) {
        isPlaying = false
        isBuffering = false
        streamingBlockHasStarted = false
        stopCloudWordTimer()
        cancelAllPrefetches()
        shouldChooseAlternateVoice = changeVoice
        playbackErrorMessage = message
        updateNowPlayingInfo()
    }

    private func speakCurrentBlock() {
        guard spokenBlocks.indices.contains(currentBlockIndex) else {
            isPlaying = false
            stopCloudWordTimer()
            return
        }
        stopLocalAndCloudTTS(shuttingDownEngine: false)

        let block = spokenBlocks[currentBlockIndex]
        let blockIdx = currentBlockIndex
        activeLocatorID = block.locatorID
        activeSpokenRange = nil
        elapsedSeconds = cumulativeDuration(before: blockIdx)
        playbackErrorMessage = nil
        isOfflinePreviewFallback = false

        guard let item = activeItem, let actor = LiveServicesManager.currentUserID,
              item.readOwnerKey == nil || item.readOwnerKey == ReadingProjection.ownerKey(actor)
        else { failNarration("Sign in to listen with a cloud voice."); return }
        if activeNarrationOwner != actor {
            cancelAllPrefetches()
            activeNarrationOwner = actor
        }
        let source = textToSpeak(for: block)
        guard let plan = try? NarrationPlan(source), let first = plan.segments.first else {
            failNarration("This passage can’t be read aloud. Skip ahead to keep listening.")
            return
        }
        narrationSegments = plan.segments
        let text = first.text
        currentSpokenText = text
        isPlaying = true
        updateNowPlayingInfo()

        let activeLang = activeSpokenLanguageCode
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        ensureSelectedVoiceSupports(languageCode: activeLang)
        let selectedVoice = resolvedCloudVoice(for: text)
        let cacheKey = prefetchKey(blockIdx, item: item, voice: selectedVoice, language: activeLang, text: text)

        if !ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: item, recipient: selectedVoice.provider)) || narrationSegments.count > 1 {
            cancelAllPrefetches()
        }
        let cachedData = prefetchedAudioCache.removeValue(forKey: cacheKey)
        let inFlightTask = prefetchedAudioTasks.removeValue(forKey: cacheKey)

        if let cachedData {
            startPlayingBufferedBlock(
                cachedData,
                blockIdx: blockIdx,
                voice: selectedVoice,
                language: activeLang,
                text: text
            )
            return
        }

        isBuffering = true
        if let inFlightTask {
            activeSynthTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let prefetched = await inFlightTask.value
                guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx,
                      actor == LiveServicesManager.currentUserID, self.activeItem?.id == item.id,
                      ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: item, recipient: selectedVoice.provider)) else { return }
                if let prefetched {
                    self.startPlayingBufferedBlock(
                        prefetched,
                        blockIdx: blockIdx,
                        voice: selectedVoice,
                        language: activeLang,
                        text: text
                    )
                } else {
                    self.startStreamingBlock(
                        text: text,
                        blockIdx: blockIdx,
                        voice: selectedVoice,
                        language: activeLang,
                        attempt: 1
                    )
                }
            }
            return
        }

        startStreamingBlock(
            text: text,
            blockIdx: blockIdx,
            voice: selectedVoice,
            language: activeLang,
            attempt: 1
        )
    }

    private func startPlayingBufferedBlock(
        _ mp3Data: Data,
        blockIdx: Int,
        voice: TTSVoiceOption,
        language: String,
        text: String
    ) {
        let generation = streamGeneration
        isBuffering = true
        playbackLaunch.activate(enhanceDialogue: enhanceDialogue) { [weak self] ready in
            guard let self, self.streamGeneration == generation, self.currentBlockIndex == blockIdx,
                  self.isPlaying else { return }
            guard ready else { self.audioActivationFailed(); return }
            guard let owner = self.activeNarrationOwner, owner == LiveServicesManager.currentUserID,
                  let current = self.activeItem,
                  ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: current, recipient: voice.provider))
            else { self.stop(); return }
            self.playAuthorizedBuffer(mp3Data, blockIdx: blockIdx, voice: voice, language: language, text: text)
        }
    }

    private func playAuthorizedBuffer(
        _ mp3Data: Data, blockIdx: Int, voice: TTSVoiceOption, language: String, text: String
    ) {
        isBuffering = false
        streamingBlockAudioData = mp3Data
        streamingPlayer.playData(
            mp3Data,
            rate: playbackRate,
            startOffset: 0,
            onComplete: { [weak self] completedData, actualDuration in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                if blockIdx < self.blockDurations.count, actualDuration > 0.5 {
                    self.blockDurations[blockIdx] = actualDuration
                    self.totalSeconds = max(1, self.blockDurations.reduce(0, +))
                }
                self.streamingBlockAudioData = completedData
                self.stopCloudWordTimer()
                self.advanceAfterBlockFinished()
            },
            onError: { [weak self] error in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                Self.logger.warning("Buffered block decode failed for voice \(voice.id, privacy: .private): \(error.localizedDescription, privacy: .private)")
                self.startStreamingBlock(text: text, blockIdx: blockIdx, voice: voice, language: language, attempt: 1)
            }
        )
        if streamingPlayer.isPlaying {
            streamingBlockHasStarted = true
            if blockIdx < blockDurations.count, streamingPlayer.decodedDuration > 0.5 {
                blockDurations[blockIdx] = streamingPlayer.decodedDuration
                totalSeconds = max(1, blockDurations.reduce(0, +))
            }
            startCloudWordTimer()
            updateNowPlayingInfo()
            prefetchUpcomingBlocks(startingAfter: blockIdx, voice: voice, language: language)
        }
    }

    private func startStreamingBlock(
        text: String,
        blockIdx: Int,
        voice: TTSVoiceOption,
        language: String,
        attempt: Int
    ) {
        guard isPlaying, currentBlockIndex == blockIdx else { return }
        guard let item = activeItem else { pause(); return }
        let permission = ReaderCloudSharing.Request(.narrate, item: item, recipient: voice.provider)
        let catalog = RemoteVoiceCatalog.shared
        if !catalog.permits(voice, language: language) || !ReaderCloudSharing.shared.hasGrant(permission) {
            let pendingOwner = activeNarrationOwner
            activeSynthTask = Task { @MainActor [weak self] in
                await catalog.loadIfNeeded(forLanguageCode: language)
                guard !Task.isCancelled, let pendingOwner, pendingOwner == LiveServicesManager.currentUserID,
                      let self, self.isPlaying, self.currentBlockIndex == blockIdx,
                      self.activeItem?.id == item.id else { return }
                guard catalog.permits(voice, language: language) else {
                    self.failNarration(catalog.unavailableMessage(for: language))
                    return
                }
                let approved = await ReaderCloudSharing.shared.authorize(permission)
                guard !Task.isCancelled, self.isPlaying,
                      self.currentBlockIndex == blockIdx, let current = self.activeItem,
                      current.id == item.id else { return }
                guard approved, permission == .init(.narrate, item: current, recipient: voice.provider) else {
                    self.pause()
                    return
                }
                self.startStreamingBlock(
                    text: text, blockIdx: blockIdx, voice: voice, language: language, attempt: attempt
                )
            }
            return
        }
        isBuffering = true

        guard let actor = activeNarrationOwner, actor == LiveServicesManager.currentUserID else {
            failNarration("Sign in again to continue listening.")
            return
        }
        let generation = UUID()
        streamGeneration = generation
        activeSynthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let request = try await self.buildCloudTTSRequest(
                    text: text, voice: voice, language: language, actor: actor, permission: permission
                )
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                do { try await PlaybackSession.shared.prepare(enhanceDialogue: self.enhanceDialogue) }
                catch {
                    guard !Task.isCancelled, self.streamGeneration == generation else { return }
                    self.audioActivationFailed()
                    return
                }
                guard !Task.isCancelled, self.streamGeneration == generation,
                      self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                guard let current = self.activeItem, item.id == current.id,
                      actor == LiveServicesManager.currentUserID,
                      permission == .init(.narrate, item: current, recipient: voice.provider),
                      ReaderCloudSharing.shared.hasGrant(permission) else { self.stop(); return }
                self.streamNarration(
                    request: request, text: text, blockIdx: blockIdx, voice: voice, language: language,
                    attempt: attempt, generation: generation
                )
            } catch {
                guard !Task.isCancelled, self.streamGeneration == generation else { return }
                self.failNarration("Sign in again to continue listening.")
            }
        }
    }

    private func streamNarration(
        request: URLRequest, text: String, blockIdx: Int, voice: TTSVoiceOption, language: String,
        attempt: Int, generation: UUID
    ) {
        streamingPlayer.playStream(
            request: request,
            rate: playbackRate,
            onHeaderValidation: { http in
                Self.validateCloudTTSHeaders(http, requestedVoice: voice)
            },
            onFirstAudio: { [weak self] in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx,
                      self.streamGeneration == generation else { return }
                guard self.activeNarrationOwner == LiveServicesManager.currentUserID else { self.stop(); return }
                self.isBuffering = false
                self.streamingBlockHasStarted = true
                self.playbackErrorMessage = nil
                self.startCloudWordTimer()
                self.updateNowPlayingInfo()
                // Prefetch only the next single paragraph AFTER active playback begins, so
                // lookahead never competes for upstream concurrency or first-byte latency.
                if self.narrationSegment + 1 == self.narrationSegments.count {
                    self.prefetchUpcomingBlocks(startingAfter: blockIdx, voice: voice, language: language)
                }
            },
            onComplete: { [weak self] completedData, actualDuration in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx,
                      self.streamGeneration == generation else { return }
                guard self.activeNarrationOwner == LiveServicesManager.currentUserID else { self.stop(); return }
                self.stopCloudWordTimer()
                self.deliveredSeconds += max(0, actualDuration)
                if self.narrationSegment + 1 < self.narrationSegments.count {
                    self.narrationSegment += 1
                    self.streamingBlockHasStarted = false
                    self.currentSpokenText = self.narrationSegments[self.narrationSegment].text
                    self.startStreamingBlock(
                        text: self.currentSpokenText, blockIdx: blockIdx,
                        voice: voice, language: language, attempt: 1
                    )
                    return
                }
                if blockIdx < self.blockDurations.count, self.deliveredSeconds > 0.5 {
                    self.blockDurations[blockIdx] = self.deliveredSeconds
                    self.totalSeconds = max(1, self.blockDurations.reduce(0, +))
                }
                self.streamingBlockAudioData = self.narrationSegments.count == 1 ? completedData : nil
                self.advanceAfterBlockFinished()
            },
            onError: { [weak self] error in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx,
                      self.streamGeneration == generation else { return }
                guard self.activeNarrationOwner == LiveServicesManager.currentUserID else { self.stop(); return }
                Self.logger.warning(
                    "Streaming Cloud TTS failed (attempt \(attempt)) for voice \(voice.id, privacy: .private): \(String(describing: error), privacy: .private)"
                )
                LiveServicesManager.track("tts_synthesis_failed", properties: [
                    "voice_id": voice.id,
                    "provider": voice.provider.rawValue,
                    "attempt": attempt,
                    "char_count": text.count,
                    "error_category": ReliabilityErrorCategory.classify(error).rawValue
                ])
                if let message = Self.voiceFailure(error) {
                    let unavailable: Bool
                    if let reason = error as? StreamingMP3Error, case .voiceUnavailable = reason {
                        unavailable = true
                    } else { unavailable = false }
                    self.failNarration(message, changeVoice: unavailable)
                    return
                }
                // At most 1 bounded same-voice retry on transient failure; NEVER silently degrade
                // to a different voice or Apple local AVSpeechSynthesizer.
                if attempt < 2 {
                    self.activeSynthTask?.cancel()
                    self.activeSynthTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(400))
                        guard let self, !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                        self.startStreamingBlock(
                            text: text,
                            blockIdx: blockIdx,
                            voice: voice,
                            language: language,
                            attempt: attempt + 1
                        )
                    }
                    return
                }
                self.isBuffering = false
                self.isPlaying = false
                self.streamingBlockHasStarted = false
                self.stopCloudWordTimer()
                self.playbackErrorMessage = "Couldn't load \(voice.displayName). Check your connection and tap to retry."
                self.updateNowPlayingInfo()
            }
        )
    }

    private func cancelAllPrefetches() {
        for task in prefetchedAudioTasks.values {
            task.cancel()
        }
        prefetchedAudioTasks.removeAll()
        prefetchedAudioCache.removeAll()
    }

    private func prefetchKey(
        _ index: Int, item: LibraryItemViewModel, voice: TTSVoiceOption, language: String, text: String
    ) -> String {
        let digest = Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
        return "\(index)::\(item.id)::\(item.contentVersion)::\(voice.id)::\(language)::\(digest)"
    }

    private func prefetchUpcomingBlocks(startingAfter blockIdx: Int, voice: TTSVoiceOption, language: String) {
        guard !Task.isCancelled, let item = activeItem,
              ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: item, recipient: voice.provider)) else { return }
        // Prune already-played blocks so memory stays bounded.
        for key in Array(prefetchedAudioCache.keys) {
            if let idx = Int(key.components(separatedBy: "::").first ?? ""), idx < blockIdx {
                prefetchedAudioCache.removeValue(forKey: key)
            }
        }
        for key in Array(prefetchedAudioTasks.keys) {
            if let idx = Int(key.components(separatedBy: "::").first ?? ""), idx < blockIdx {
                prefetchedAudioTasks.removeValue(forKey: key)?.cancel()
            }
        }

        // Prefetch 1 upcoming block cleanly in the background so paragraph transitions are gapless
        // without contending for provider concurrency slots.
        let targetIdx = blockIdx + 1
        guard targetIdx < spokenBlocks.count else { return }
        let nextText = textToSpeak(for: spokenBlocks[targetIdx])
        let key = prefetchKey(targetIdx, item: item, voice: voice, language: language, text: nextText)
        if prefetchedAudioCache[key] != nil || prefetchedAudioTasks[key] != nil {
            return
        }
        let task = Task<Data?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let data = await self.fetchCloudTTSAudio(text: nextText, voice: voice, language: language)
            if let data, !Task.isCancelled {
                self.prefetchedAudioCache[key] = data
            }
            self.prefetchedAudioTasks.removeValue(forKey: key)
            return data
        }
        prefetchedAudioTasks[key] = task
    }

    private func fetchCloudTTSAudio(text: String, voice: TTSVoiceOption, language: String? = nil) async -> Data? {
        guard !Task.isCancelled, let item = activeItem,
              ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: item, recipient: voice.provider)) else { return nil }
        // Never cache a partial paragraph. Long passages stream in order.
        guard text.unicodeScalars.count <= NarrationPlan.maxScalars,
              let actor = activeNarrationOwner, actor == LiveServicesManager.currentUserID else { return nil }
        do {
            let request = try await buildCloudTTSRequest(
                text: text, voice: voice, language: language, actor: actor,
                permission: .init(.narrate, item: item, recipient: voice.provider)
            )
            guard !Task.isCancelled, activeItem?.id == item.id, actor == LiveServicesManager.currentUserID,
                  ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: item, recipient: voice.provider)) else { return nil }
            let (data, response) = try await ResilientHTTPClient.shared.dataOnce(for: request)
            guard !Task.isCancelled, activeItem?.id == item.id, actor == LiveServicesManager.currentUserID,
                  ReaderCloudSharing.shared.hasGrant(.init(.narrate, item: item, recipient: voice.provider)) else { return nil }
            guard let http = response as? HTTPURLResponse else {
                Self.logger.warning("Cloud TTS invalid HTTP response for voice \(voice.id, privacy: .private)")
                return nil
            }
            if let rejectedReason = Self.validateCloudTTSHeaders(http, requestedVoice: voice) {
                Self.logger.warning("\(rejectedReason, privacy: .private)")
                return nil
            }
            guard (200...299).contains(http.statusCode), data.count > 256 else {
                Self.logger.warning(
                    "Cloud TTS prefetch failed for voice \(voice.id, privacy: .private): status=\(http.statusCode), bytes=\(data.count)"
                )
                return nil
            }
            return data
        } catch is CancellationError {
            return nil
        } catch let urlError as URLError where urlError.code == .cancelled {
            return nil
        } catch {
            Self.logger.warning(
                "Cloud TTS prefetch error for voice \(voice.id, privacy: .private): \(String(describing: error), privacy: .private)"
            )
            return nil
        }
    }

    private func startCloudWordTimer() {
        stopCloudWordTimer()
        cloudWordTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(120))
                } catch {
                    break
                }
                guard let self, self.isPlaying else {
                    break
                }
                if let deadline = self.sleepDeadline {
                    if Date() >= deadline {
                        self.sleepDeadline = nil
                        self.sleepTimerMinutes = nil
                        self.sleepTimerOption = .off
                        self.sleepTimerRemainingLabel = nil
                        self.pause()
                        break
                    } else {
                        self.updateSleepTimerRemainingLabel()
                    }
                }
                let currentPos = self.streamingPlayer.currentTime
                let estimatedDur = self.currentBlockIndex < self.blockDurations.count
                    ? self.blockDurations[self.currentBlockIndex]
                    : 4.0
                let pieceDuration = estimatedDur / Double(max(1, self.narrationSegments.count))
                let effectiveDuration = self.streamingPlayer.isStreaming
                    ? max(pieceDuration, self.streamingPlayer.decodedDuration, 0.5)
                    : max(self.streamingPlayer.decodedDuration, 0.5)
                let fraction = min(1.0, max(0.0, currentPos / effectiveDuration))
                let utf16 = self.currentSpokenText.utf16
                let totalLen = utf16.count
                if totalLen > 0 {
                    let targetOffset = min(totalLen - 1, Int(Double(totalLen) * fraction))
                    var wordEndIndex = utf16.index(utf16.startIndex, offsetBy: targetOffset)
                    while wordEndIndex < utf16.endIndex {
                        if let scalar = Unicode.Scalar(utf16[wordEndIndex]),
                           CharacterSet.whitespacesAndNewlines.contains(scalar) {
                            break
                        }
                        wordEndIndex = utf16.index(after: wordEndIndex)
                    }
                    let wordEndOffset = utf16.distance(from: utf16.startIndex, to: wordEndIndex)
                    let prior = self.narrationSegments.indices.contains(self.narrationSegment)
                        ? self.narrationSegments[self.narrationSegment].utf16Offset : 0
                    self.activeSpokenRange = NSRange(location: 0, length: prior + max(1, wordEndOffset))
                }
                let blockStart = self.cumulativeDuration(before: self.currentBlockIndex)
                self.elapsedSeconds = min(self.totalSeconds, blockStart + self.deliveredSeconds + currentPos)
            }
        }
    }

    private func stopCloudWordTimer() {
        cloudWordTask?.cancel()
        cloudWordTask = nil
    }

    private func advanceAfterBlockFinished() {
        activeSpokenRange = nil
        if currentBlockIndex + 1 < spokenBlocks.count {
            let nextIndex = currentBlockIndex + 1
            if sleepTimerOption == .endOfSection,
               spokenBlocks[nextIndex].blockType == "heading" {
                sleepTimerOption = .off
                sleepTimerRemainingLabel = nil
                stopLocalAndCloudTTS()
                currentBlockIndex = nextIndex
                activeLocatorID = spokenBlocks[nextIndex].locatorID
                elapsedSeconds = cumulativeDuration(before: nextIndex)
                isPlaying = false
                updateNowPlayingInfo()
                return
            }
            currentBlockIndex = nextIndex
            speakCurrentBlock()
        } else {
            if sleepTimerOption == .endOfArticle || sleepTimerOption == .endOfSection {
                sleepTimerOption = .off
                sleepTimerRemainingLabel = nil
            }
            isPlaying = false
            streamingBlockHasStarted = false
            narrationCompletion.complete()
            elapsedSeconds = totalSeconds
            stopCloudWordTimer()
            updateNowPlayingInfo()
        }
    }

    private func updateSleepTimerRemainingLabel() {
        guard let deadline = sleepDeadline else {
            if sleepTimerRemainingLabel != nil {
                sleepTimerRemainingLabel = nil
            }
            return
        }
        let remaining = max(0, Int(ceil(deadline.timeIntervalSinceNow)))
        let mins = remaining / 60
        let secs = remaining % 60
        let formatted = String(format: "%d:%02d", mins, secs)
        if sleepTimerRemainingLabel != formatted {
            sleepTimerRemainingLabel = formatted
        }
    }

    private func ensureSelectedVoiceSupports(languageCode: String) {
        let normalized = TTSVoiceCatalog.normalizedLanguageCode(languageCode)
        let currentVoice = TTSVoiceCatalog.voice(named: selectedVoiceName)
        if !currentVoice.supports(languageCode: normalized) {
            selectedVoiceName = TTSVoiceCatalog.defaultVoice(forLanguageCode: normalized).displayName
        }
    }

    private func syncVoiceFromUserDefaults(forLanguageCode langCode: String, force: Bool) {
        let storedPref = UserDefaults.standard.string(forKey: Self.voicePreferenceDefaultsKey)
        guard force || storedPref != lastAppliedVoicePreference else { return }
        lastAppliedVoicePreference = storedPref
        if let storedPref, !storedPref.isEmpty {
            let mapped = mapPreferenceVoice(storedPref, fallbackLanguageCode: langCode)
            selectedVoiceName = mapped.displayName
        } else {
            selectedVoiceName = TTSVoiceCatalog.defaultVoice(forLanguageCode: langCode).displayName
        }
    }

    private func mapPreferenceVoice(_ pref: String, fallbackLanguageCode: String) -> TTSVoiceOption {
        if let exact = TTSVoiceCatalog.allVoices.first(where: { $0.displayName == pref || $0.id == pref }),
           exact.supports(languageCode: fallbackLanguageCode) {
            return exact
        }
        let lower = pref.lowercased()
        let mappedID: String?
        if lower.contains("elena") {
            mappedID = "edge_en_aria"
        } else if lower.contains("marcus") {
            mappedID = "edge_en_guy"
        } else if lower.contains("sora") {
            mappedID = "edge_zh_xiaoxiao"
        } else if lower.contains("clara") || lower.contains("yichen") {
            mappedID = "fish_yutong"
        } else {
            mappedID = nil
        }
        if let mappedID,
           let match = TTSVoiceCatalog.allVoices.first(where: { $0.id == mappedID }),
           match.supports(languageCode: fallbackLanguageCode) {
            return match
        }
        return TTSVoiceCatalog.defaultVoice(forLanguageCode: fallbackLanguageCode)
    }

    private func detectedLanguageCode(for text: String) -> String? {
        guard isTTSAutoDetectEnabled else { return nil }
        let sample = String(text.prefix(400))
        if let lang = NLLanguageRecognizer.dominantLanguage(for: sample), lang != .undetermined {
            if lang == .simplifiedChinese || lang == .traditionalChinese {
                return "zh-Hans"
            }
            return TTSVoiceCatalog.normalizedLanguageCode(lang.rawValue)
        }
        return nil
    }

    private func resolvedCloudVoice(for text: String) -> TTSVoiceOption {
        let baseVoice = TTSVoiceCatalog.voice(named: selectedVoiceName)
        let articleLang = activeSpokenLanguageCode
        if baseVoice.supports(languageCode: articleLang) {
            return baseVoice
        }
        let targetLang = detectedLanguageCode(for: text) ?? articleLang
        let fallback = TTSVoiceCatalog.defaultVoice(forLanguageCode: targetLang)
        if selectedVoiceName != fallback.displayName {
            selectedVoiceName = fallback.displayName
        }
        return fallback
    }

    public func applyAudioSessionPreferences() {
        // Editing preferences must not steal audio from another app.
        guard isPlaying || previewingVoiceID != nil else { return }
        let enhance = enhanceDialogue
        Task {
            do { try await PlaybackSession.shared.configure(enhanceDialogue: enhance) }
            catch { Self.logger.error("Cannot update the current playback category.") }
        }
    }

    public func refreshRemoteCommandPreferences() {
        let center = MPRemoteCommandCenter.shared()
        let doubleAction = UserDefaults.standard.string(forKey: Self.headphoneDoubleDefaultsKey) ?? "Highlight"
        let tripleAction = UserDefaults.standard.string(forKey: Self.headphoneTripleDefaultsKey) ?? "Skip Back"

        center.skipForwardCommand.preferredIntervals = [30]
        center.skipBackwardCommand.preferredIntervals = [15]
        center.nextTrackCommand.isEnabled = !Self.isHeadphoneActionDisabled(doubleAction)
        center.previousTrackCommand.isEnabled = !Self.isHeadphoneActionDisabled(tripleAction)
    }

    private static func isHeadphoneActionDisabled(_ action: String) -> Bool {
        action == "Off" || action == "None"
    }

    private func performHeadphoneGestureAction(_ action: String) {
        switch action {
        case "Skip Back", "Jump back":
            skip(seconds: -15)
        case "Skip Forward", "Jump forward":
            skip(seconds: 30)
        case "Play/Pause", "Play / Pause":
            togglePlayPause()
        case "Highlight", "Highlight text":
            highlightActivePassageFromHeadphone()
        case "Off", "None":
            break
        default:
            break
        }
    }

    private func highlightActivePassageFromHeadphone() {
        let fallbackLocator = currentBlockIndex < spokenBlocks.count ? spokenBlocks[currentBlockIndex].locatorID : nil
        guard let item = activeItem, let locatorID = activeLocatorID ?? fallbackLocator else { return }

        let passageText: String? = {
            if let segment = item.transcriptSegments.first(where: { $0.locatorID == locatorID }) {
                let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            if let block = spokenBlocks.first(where: { $0.locatorID == locatorID }) {
                let trimmed = textToSpeak(for: block).trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            let fallback = currentSpokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            return fallback.isEmpty ? nil : fallback
        }()

        var alreadySaved = false
        if let store = ReaderPodAppStore.current, let quote = passageText {
            let resolved = store.resolvedLibraryItem(for: item)
            guard store.supportsPassageAnnotations(item), store.supportsPassageAnnotations(resolved) else {
                store.bannerMessage = "Passage highlights aren’t available in this reading view."
                return
            }
            let targetItem: LibraryItemViewModel
            if store.items.contains(where: { $0.id == resolved.id }) {
                targetItem = resolved
            } else {
                let saved = store.savePreviewItemToQueue(resolved, suppressBanner: true)
                if activeItem?.id == item.id {
                    activeItem = saved
                }
                targetItem = saved
            }
            let existing = store.annotation(for: targetItem.id, locatorID: locatorID)
            let viewLanguage: String = {
                if audioMode == .translated {
                    return targetLanguage.rawValue
                }
                if let transcriptLang = targetItem.transcriptMetadata?.transcriptLanguage,
                   !transcriptLang.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return transcriptLang
                }
                return activeSpokenLanguageCode
            }()
            _ = store.upsertAnnotation(
                item: targetItem,
                locatorID: locatorID,
                quotedText: quote,
                noteBody: existing?.noteBody ?? "",
                color: existing?.color ?? .yellow,
                viewLanguage: viewLanguage
            )
            alreadySaved = true
        }

        var userInfo: [String: Any] = ["locatorID": locatorID]
        if alreadySaved {
            userInfo["alreadySaved"] = true
        }
        NotificationCenter.default.post(
            name: Notification.Name("readerpod.audio.highlightActivePassage"),
            object: nil,
            userInfo: userInfo
        )
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isPlaying else { return }
                self.togglePlayPause()
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 30
            Task { @MainActor in self?.skip(seconds: interval) }
            return .success
        }
        center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skip(seconds: -interval) }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            let action = UserDefaults.standard.string(forKey: Self.headphoneDoubleDefaultsKey) ?? "Highlight"
            Task { @MainActor in self?.performHeadphoneGestureAction(action) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            let action = UserDefaults.standard.string(forKey: Self.headphoneTripleDefaultsKey) ?? "Skip Back"
            Task { @MainActor in self?.performHeadphoneGestureAction(action) }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let target = positionEvent.positionTime
            Task { @MainActor in self?.seek(to: target) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let item = activeItem else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: item.authorsDisplay,
            MPMediaItemPropertyAlbumTitle: audioMode.label,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsedSeconds,
            MPMediaItemPropertyPlaybackDuration: totalSeconds,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0
        ]
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = playbackRate
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

/// Apple Podcasts-style progressive word-by-word highlighter for spoken passages.
public enum SpokenTextHighlighter {
    public static func attributedText(
        _ text: String,
        spokenRange: NSRange?,
        primaryColor: Color,
        dimmedColor: Color
    ) -> AttributedString {
        var attr = AttributedString(text)
        apply(to: &attr, sourceText: text, spokenRange: spokenRange, primaryColor: primaryColor, dimmedColor: dimmedColor)
        return attr
    }

    public static func apply(
        to attr: inout AttributedString,
        sourceText: String,
        spokenRange: NSRange?,
        primaryColor: Color,
        dimmedColor: Color
    ) {
        guard let spokenRange, spokenRange.location != NSNotFound else {
            attr.foregroundColor = primaryColor
            return
        }
        let safeUpper = min(sourceText.utf16.count, max(0, spokenRange.location + spokenRange.length))
        guard let swiftRange = Range(NSRange(location: 0, length: safeUpper), in: sourceText),
              let attrSplit = AttributedString.Index(swiftRange.upperBound, within: attr) else {
            attr.foregroundColor = primaryColor
            return
        }
        attr.foregroundColor = dimmedColor
        if attr.startIndex < attrSplit {
            attr[attr.startIndex..<attrSplit].foregroundColor = primaryColor
        }
    }
}

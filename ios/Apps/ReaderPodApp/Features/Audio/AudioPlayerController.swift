import AVFoundation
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

/// Formats a playback speed cleanly using locale-aware decimals (e.g. `0.8×`, `1×`, `1.3×`, `1.5×`, `1.8×`, `2×`).
public func formatAudioPlaybackSpeed(_ rate: Double) -> String {
    let snapped = snappedAudioPlaybackSpeed(rate)
    return snapped.formatted(.number.precision(.fractionLength(0...1))) + "×"
}

public enum AudioTrackMode: String, CaseIterable, Identifiable, Sendable {
    case original
    case translated

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .original: return String(localized: "Original")
        case .translated: return String(localized: "Translated")
        }
    }

    public var shortLabel: String {
        switch self {
        case .original: return String(localized: "Original")
        case .translated: return String(localized: "Translated")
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
        case .minutes(let m):
            return m == 60
                ? String(localized: "1h", comment: "Compact sleep timer badge for 1 hour")
                : String(localized: "\(m)m", comment: "Compact sleep timer badge for minutes remaining")
        case .endOfSection: return String(localized: "Ch.", comment: "Compact sleep timer badge for end of section")
        case .endOfArticle: return String(localized: "End", comment: "Compact sleep timer badge for end of article")
        }
    }
}

public enum VoicePreviewState: Equatable, Sendable {
    case idle
    case loading(String)
    case playing(String)
    case failed(String, AudioPlaybackFailure)
}

public enum TranscriptGenerationError: Equatable, Sendable {
    case authRequired(String)
    case retryable(String)

    public var title: String {
        switch self {
        case .authRequired: return String(localized: "Sign In Required")
        case .retryable: return String(localized: "Transcription Failed")
        }
    }

    public var message: String {
        switch self {
        case .authRequired(let text), .retryable(let text): return text
        }
    }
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
            configureAudioSession()
        }
    }
    public var currentBlockIndex: Int = 0
    public var activeLocatorID: String?
    public var totalSeconds: Double = 0
    public var isOfflinePreviewFallback: Bool = false
    public var isExpandedPlayerPresented: Bool = false
    /// Tracks whether `FullAudioPlayerSheet` is currently on screen so playback alerts present on
    /// the frontmost player surface instead of colliding between Mini Player and Full Player.
    public var isFullPlayerVisible: Bool = false
    /// Tracks whether `VoicePickerSheet` is currently presented on top of the player so alerts
    /// present on the sheet itself rather than getting dropped behind it.
    public var isVoicePickerVisible: Bool = false
    public var selectedVoiceName: String = TTSVoiceCatalog.defaultVoice(forLanguageCode: "en").displayName
    /// Exact resolved voice currently driving narration (`nil` when unavailable, failed, or direct audio stream).
    public private(set) var activeVoice: TTSVoiceOption? = nil
    /// Transient, in-memory-only account key for Pro/Trial sessions whose monthly Frontier TTS
    /// budget has been exhausted. Never persisted to `UserDefaults`; cleared on account change or
    /// explicit `selectVoice(_:forLanguageCode:)` so subsequent blocks reuse Standard voices cleanly
    /// without re-hitting Edge HTTP 402 on every paragraph or clobbering the user's Frontier preference.
    private var frontierQuotaFallbackAccountKey: String? = nil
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
    public private(set) var playbackFailure: AudioPlaybackFailure? = nil
    /// Drives native Apple `.alert` presentation whenever playback/voice resolution fails.
    public var presentedPlaybackAlert: AudioPlaybackFailure? = nil
    public var isGeneratingTranscript: Bool = false
    public var isActiveItemUntranscribable: Bool = false
    public var transcriptGenerationError: TranscriptGenerationError? = nil

    /// Single-source-of-truth playback state machine.
    public var playbackState: AudioPlaybackState {
        guard activeItem != nil else { return .idle }
        if let playbackFailure { return .failed(playbackFailure) }
        if isBuffering { return .loading }
        return isPlaying ? .playing : .paused
    }

    /// True ONLY when timeline seeking / skipping is valid and safe (never in failed/unavailable-voice state).
    public var isSeekable: Bool {
        guard activeItem != nil, playbackFailure == nil, totalSeconds > 1 else { return false }
        if isPlayingRemoteStream {
            return remoteStreamPlayer != nil
        }
        return !spokenBlocks.isEmpty && !blockDurations.isEmpty
    }

    public var canSkipForward: Bool {
        isSeekable && elapsedSeconds < max(totalSeconds - 0.5, 0)
    }

    public var canSkipBackward: Bool {
        isSeekable && elapsedSeconds > 0.5
    }

    public func dismissPlaybackAlert() {
        presentedPlaybackAlert = nil
    }

    public func presentPlaybackFailureAlertIfNeeded() {
        if let playbackFailure {
            presentedPlaybackAlert = playbackFailure
        }
    }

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

    public var activeWordRange: NSRange? {
        get { tickState.activeWordRange }
        set { tickState.activeWordRange = newValue }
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
            return String(localized: "Done")
        }
        let adjustedSeconds = remainingSeconds / max(playbackRate, 0.5)
        let mins = max(1, Int(ceil(adjustedSeconds / 60.0)))
        return String(localized: "\(mins) min left")
    }

    private static let enhanceDialogueDefaultsKey = "readerpod.audio.enhanceDialogue"
    private static let playbackRateDefaultsKey = "readerpod.audio.playbackRate"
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
    private var pendingBlockStartOffset: TimeInterval = 0
    // This lease owns the whole article speech session, including decoded and seekable audio.
    // Individual block/decoder resets do not transfer it to the next authenticated account.
    var articleSpeechLease: LiveServicesManager.ProductReadLease?
    private var remoteStreamPlayer: AVPlayer?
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
    private var activeSynthTask: Task<Void, Never>?
    private typealias PrefetchedSpeech = Result<Data, AudioPlaybackFailure>
    private var prefetchedAudioTasks: [String: (
        lease: LiveServicesManager.ProductReadLease, task: Task<PrefetchedSpeech?, Never>
    )] = [:]
    private var cloudWordTask: Task<Void, Never>?
    private var spokenProgress = SpokenTextProgress(text: "")
    private var currentSpokenText: String = "" {
        didSet {
            // Use the same text limit as the synthesis request, while keeping the rendered
            // passage identity intact for the matching reader/caption track.
            spokenProgress = SpokenTextProgress(text: String(currentSpokenText.prefix(3800)))
            tickState.spokenText = currentSpokenText.isEmpty ? nil : currentSpokenText
            let blocks = spokenBlocks
            tickState.spokenTrack = audioMode == .translated && blocks.indices.contains(currentBlockIndex)
                && blocks[currentBlockIndex].plainText != currentSpokenText ? .translation : .original
        }
    }
    private var blockDurations: [Double] = []
    private var voiceDurations = SpokenDurationEstimates()
    private var sleepDeadline: Date?
    private var activeTranscriptTask: Task<Void, Never>?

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

    /// Returns a direct remote audio stream URL when the item points to a direct audio file
    /// (`.mp3`, `.m4a`, `.wav`, etc.) or is a `.podcast` item with an HTTP(S) URL.
    public static func directAudioStreamURL(for item: LibraryItemViewModel) -> URL? {
        let trimmed = item.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        if directAudioExtensions.contains(url.pathExtension.lowercased()) {
            return url
        }
        if item.sourceType == .podcast {
            let host = url.host?.lowercased() ?? ""
            let ext = url.pathExtension.lowercased()
            let isWebLandingHost = host.contains("youtube.com")
                || host.contains("youtube-nocookie.com")
                || host == "youtu.be"
                || host.hasSuffix(".youtu.be")
                || host.contains("podcasts.apple.com")
                || host.contains("open.spotify.com")
            if !isWebLandingHost && ext != "html" && ext != "htm" {
                return url
            }
        }
        return nil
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
        var enriched = ArticleEditorialMetadata.enrichedBlocks(for: item)
            .filter { !$0.plainText.hasPrefix("Queued for extraction") }
        if enriched.count > 1,
           let first = enriched.first,
           first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(item.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            enriched.removeFirst()
        }
        return Self.filterSpokenBlocks(enriched)
    }

    /// Reconciles `activeItem` in place when a provisional local ID is promoted to its canonical
    /// server ID (background save, cloud sync, dedup) WITHOUT stopping playback or clearing prefetches.
    public func reconcileActiveItemIdentity(
        from previous: LibraryItemViewModel,
        to reconciled: LibraryItemViewModel
    ) {
        guard let current = activeItem else { return }
        let matchesID = current.id == previous.id || current.id == reconciled.id
        let matchesArticle = !previous.articleID.isEmpty && current.articleID == previous.articleID
        guard matchesID || matchesArticle else { return }

        var merged = reconciled
        if !current.blocks.isEmpty {
            merged.blocks = current.blocks
        }
        if merged.transcriptSegments.isEmpty && !current.transcriptSegments.isEmpty {
            merged.transcriptSegments = current.transcriptSegments
        }
        if merged.transcriptMetadata == nil && current.transcriptMetadata != nil {
            merged.transcriptMetadata = current.transcriptMetadata
        }
        activeItem = merged
    }

    public func startListening(
        item: LibraryItemViewModel,
        mode: AudioTrackMode? = nil,
        targetLanguage: SupportedLanguage = LanguagePreferences.defaultPreferredLanguage(),
        startingAtLocatorID: String? = nil
    ) {
        guard keepArticleSpeechInCurrentSession() else { return }
        let directStreamURL = Self.directAudioStreamURL(for: item)
        if directStreamURL == nil, let store = ReaderPodAppStore.current,
           let failure = store.audioAdmission(for: .plus) {
            presentAudioAdmissionFailure(failure)
            return
        }
        let previousMode = audioMode
        let previousTarget = self.targetLanguage
        self.targetLanguage = targetLanguage
        if let mode {
            self.audioMode = mode
        }
        let isSameItem = activeItem?.id == item.id
        if isSameItem, previousMode != audioMode || (audioMode == .translated && previousTarget != targetLanguage) {
            cancelAllPrefetches()
        }
        if !isSameItem {
            articleSpeechLease = nil
            cancelAllPrefetches()
            cancelTranscriptGeneration()
            isActiveItemUntranscribable = false
            transcriptGenerationError = nil
        }
        activeItem = item
        playbackFailure = nil
        presentedPlaybackAlert = nil
        pendingBlockStartOffset = 0

        if let streamURL = directStreamURL {
            let startingSeconds: Double
            if let startingAtLocatorID,
               let segment = item.transcriptSegments.first(where: { $0.locatorID == startingAtLocatorID }) {
                startingSeconds = Double(max(0, segment.startMS)) / 1000.0
                activeLocatorID = segment.locatorID
            } else if isSameItem, remoteStreamPlayer != nil, elapsedSeconds < max(totalSeconds - 1.5, 0) {
                startingSeconds = elapsedSeconds
            } else if !isSameItem, item.estimatedMinutes > 0, item.progressRatio > 0.01, item.progressRatio < 0.95 {
                let estimatedTotal = Double(item.estimatedMinutes) * 60
                startingSeconds = estimatedTotal * item.progressRatio
            } else {
                startingSeconds = 0
            }

            refreshRemoteCommandPreferences()
            configureAudioSession()
            startRemoteAudioStream(url: streamURL, item: item, startingAtSeconds: startingSeconds)
            return
        }

        teardownRemoteStreamPlayer()
        recalculateDurations()

        if let startingAtLocatorID,
           let idx = spokenBlocks.firstIndex(where: { $0.locatorID == startingAtLocatorID }) {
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
        } else if elapsedSeconds >= max(totalSeconds - 1.5, 0) || currentBlockIndex >= max(spokenBlocks.count - 1, 0) {
            // Restart from the beginning if previous playback already reached the end.
            currentBlockIndex = 0
            elapsedSeconds = 0
        }

        if currentBlockIndex < spokenBlocks.count {
            activeLocatorID = spokenBlocks[currentBlockIndex].locatorID
            elapsedSeconds = cumulativeDuration(before: currentBlockIndex)
        }
        wasPlayingBeforePreview = false
        refreshRemoteCommandPreferences()
        configureAudioSession()
        speakCurrentBlock()
    }

    public func retryPlayback() {
        if playbackFailure?.needsMembershipRefresh == true {
            refreshAudioMembership()
            return
        }
        guard keepArticleSpeechInCurrentSession(), playbackFailure?.canRetry != false,
              let item = activeItem else { return }
        stopVoicePreview()
        wasPlayingBeforePreview = false
        playbackFailure = nil
        presentedPlaybackAlert = nil
        if let streamURL = Self.directAudioStreamURL(for: item) {
            refreshRemoteCommandPreferences()
            configureAudioSession()
            startRemoteAudioStream(url: streamURL, item: item, startingAtSeconds: elapsedSeconds)
        } else {
            refreshRemoteCommandPreferences()
            configureAudioSession()
            speakCurrentBlock(startOffset: pendingBlockStartOffset)
        }
    }

    public func playPause() {
        togglePlayPause()
    }

    public func togglePlayPause() {
        guard keepArticleSpeechInCurrentSession(), let item = activeItem else { return }
        if isPlaying {
            pause()
        } else {
            if playbackFailure?.needsMembershipRefresh == true {
                refreshAudioMembership()
                return
            }
            guard playbackFailure?.canRetry != false else { return }
            stopVoicePreview()
            wasPlayingBeforePreview = false
            if let streamPlayer = remoteStreamPlayer {
                if totalSeconds > 1, elapsedSeconds >= max(totalSeconds - 1.5, 0) {
                    streamPlayer.seek(to: .zero)
                    elapsedSeconds = 0
                }
                configureAudioSession()
                streamPlayer.playImmediately(atRate: Float(playbackRate))
                isPlaying = true
                updateNowPlayingInfo()
            } else if Self.directAudioStreamURL(for: item) != nil {
                retryPlayback()
            } else if streamingBlockHasStarted,
                      !streamingPlayer.isPlaying,
                      streamingPlayer.currentTime > 0,
                      streamingPlayer.decodedDuration > 0,
                      streamingPlayer.currentTime < streamingPlayer.decodedDuration - 0.1 {
                configureAudioSession()
                streamingPlayer.setRate(playbackRate)
                streamingPlayer.resume()
                isPlaying = streamingPlayer.isPlaying
                if isPlaying {
                    startCloudWordTimer()
                    updateNowPlayingInfo()
                } else {
                    speakCurrentBlock()
                }
            } else {
                if elapsedSeconds >= max(totalSeconds - 1.5, 0) || currentBlockIndex >= spokenBlocks.count {
                    currentBlockIndex = 0
                    elapsedSeconds = 0
                    pendingBlockStartOffset = 0
                }
                speakCurrentBlock(startOffset: pendingBlockStartOffset)
            }
        }
    }

    public func pause() {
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
        stopVoicePreview()
        cancelAllPrefetches()
        cancelTranscriptGeneration()
        wasPlayingBeforePreview = false
        wasPlayingBeforeInterruption = false
        stopLocalAndCloudTTS()
        teardownRemoteStreamPlayer()
        isPlaying = false
        isBuffering = false
        isActiveItemUntranscribable = false
        transcriptGenerationError = nil
        sleepDeadline = nil
        sleepTimerMinutes = nil
        sleepTimerOption = .off
        sleepTimerRemainingLabel = nil
        playbackFailure = nil
        presentedPlaybackAlert = nil
        activeVoice = nil
        pendingBlockStartOffset = 0
        articleSpeechLease = nil
        activeItem = nil
        activeLocatorID = nil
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

    /// Language of the current spoken paragraph, not just the requested translation mode.
    public var activeSpokenLanguageCode: String {
        guard audioMode == .translated else { return originalSpokenLanguageCode }
        let blocks = spokenBlocks
        if blocks.indices.contains(currentBlockIndex) {
            return speechInput(for: blocks[currentBlockIndex]).language
        }
        return targetLanguage.rawValue
    }

    private var originalSpokenLanguageCode: String {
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
        applyNarrationMode(isTranslated ? .translated : .original, target: newTargetLanguage)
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

    public func cancelPreviewWithoutResuming() {
        wasPlayingBeforePreview = false
        stopVoicePreview()
    }

    public func selectVoice(_ voice: TTSVoiceOption, forLanguageCode languageCode: String? = nil) {
        let currentLanguage = activeSpokenLanguageCode
        let preferenceLanguage = TTSVoiceCatalog.normalizedLanguageCode(languageCode ?? currentLanguage)
        guard TTSVoiceCatalog.isVoiceAvailable(voice), voice.supports(languageCode: preferenceLanguage) else { return }
        if voice.provider.tier == .premium {
            guard let store = ReaderPodAppStore.current else { return }
            if let failure = store.audioAdmission(for: .pro) {
                presentAudioAdmissionFailure(failure)
                return
            }
        }
        if voice.provider.tier == .enhanced, let store = ReaderPodAppStore.current,
           let failure = store.audioAdmission(for: .plus) {
            presentAudioAdmissionFailure(failure)
            return
        }
        // Persist against the signed-in account when available, or fall back to local preference storage
        // so selecting a voice before sign-in completes never silently drops after the picker dismisses.
        let accountID = LiveServicesManager.productReadLease?.subject ?? TTSVoiceCatalog.localFallbackAccountID
        TTSVoiceCatalog.setExplicitVoice(voice, forLanguageCode: preferenceLanguage, accountID: accountID)
        frontierQuotaFallbackAccountKey = nil
        stopVoicePreview()
        guard preferenceLanguage == currentLanguage, !isPlayingRemoteStream else { return }
        let shouldResume = isPlaying || wasPlayingBeforePreview
        wasPlayingBeforePreview = false
        playbackFailure = nil
        presentedPlaybackAlert = nil
        activeVoice = voice
        selectedVoiceName = voice.displayName
        cancelAllPrefetches()
        stopLocalAndCloudTTS(shuttingDownEngine: !shouldResume)
        if shouldResume { speakCurrentBlock(startOffset: pendingBlockStartOffset) }
    }

    public func previewVoice(_ voice: TTSVoiceOption) {
        guard TTSVoiceCatalog.isVoiceAvailable(voice) else {
            stopVoicePreview()
            return
        }
        if previewingVoiceID == voice.id {
            stopVoicePreview()
            return
        }
        if isPlaying {
            wasPlayingBeforePreview = true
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
            if let store = ReaderPodAppStore.current, !store.hasStandardTTSAccess,
               let failure = store.audioAdmission(for: voice.provider.tier == .premium ? .pro : .plus) {
                self.previewState = .failed(voice.id, failure)
                if failure == .membershipChecking {
                    await store.refreshSubscriptionStatus()
                }
                return
            }
            guard let lease = LiveServicesManager.productReadLease else {
                self.previewState = .failed(voice.id, .signInRequired(reauthenticate: false))
                return
            }
            self.configureAudioSession()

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
                        Self.logger.warning("Cached voice preview playback failed for \(voice.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        self.previewAudioCache.removeValue(forKey: voice.id)
                        if self.previewState == .loading(voice.id) || self.previewState == .playing(voice.id) {
                            self.previewState = .failed(
                                voice.id,
                                .retryable(String(localized: "Unable to load preview for \(voice.displayName). Check your connection and try again."))
                            )
                        }
                    }
                )
                if self.previewStreamingPlayer.isPlaying {
                    self.previewState = .playing(voice.id)
                }
                return
            }

            let original = self.buildCloudTTSRequest(text: sampleText, voice: voice, language: previewLang)
            let request: URLRequest
            do {
                let (authorized, authorizedLease) = try await LiveServicesManager.signedProductRequest(original, purpose: .synthesis)
                guard authorizedLease == lease, self.previewState == .loading(voice.id), !Task.isCancelled else { return }
                request = authorized
            } catch {
                if self.previewState == .loading(voice.id), !Task.isCancelled {
                    self.previewState = .failed(voice.id, LiveServicesManager.productReadLease == nil
                        ? .signInRequired(reauthenticate: false) : .sessionVerificationFailed)
                }
                return
            }
            self.previewStreamingPlayer.playStream(
                request: request,
                rate: 1.0,
                httpClient: LiveServicesManager.productHTTP,
                onHeaderValidation: { http in
                    guard http.url == request.url else { return "Unexpected ReaderPod audio response." }
                    return Self.validateCloudTTSHeaders(http, requestedVoice: voice)
                },
                canContinue: { LiveServicesManager.productReadLease == lease },
                onFirstAudio: { [weak self] in
                    guard let self, self.previewState == .loading(voice.id) else { return }
                    self.previewState = .playing(voice.id)
                },
                onComplete: { [weak self] completedData, _ in
                    guard let self, LiveServicesManager.productReadLease == lease else { return }
                    if completedData.count > 256 {
                        self.previewAudioCache[voice.id] = completedData
                    }
                    if self.previewState == .playing(voice.id) || self.previewState == .loading(voice.id) {
                        self.previewState = .idle
                    }
                },
                onError: { [weak self] error in
                    guard let self else { return }
                    let category = Self.cloudTTSFailureCategory(error)
                    Self.logger.warning("Streaming voice preview failed for \(voice.id, privacy: .public): \(category, privacy: .public)")
                    LiveServicesManager.track("tts_synthesis_failed", properties: [
                        "voice_id": voice.id,
                        "provider": voice.provider.rawValue,
                        "context": "voice_preview",
                        "error_category": category
                    ])
                    if self.previewState == .loading(voice.id) || self.previewState == .playing(voice.id) {
                        let resolvedFailure: AudioPlaybackFailure
                        if let refusal = Self.audioHTTPRefusal(error) {
                            resolvedFailure = refusal
                        } else if let quotaError = error as? EdgeQuotaError {
                            resolvedFailure = .admission(quotaError)
                        } else {
                            let errCategory = AppNetworkErrorCategory.classify(
                                error,
                                isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                            )
                            let previewMessage: String = switch errCategory {
                            case .offline:
                                String(localized: "You're offline. Connect to the internet to preview \(voice.displayName).")
                            case .timedOut:
                                String(localized: "Preview for \(voice.displayName) timed out. Tap to try again.")
                            default:
                                String(localized: "Unable to load preview for \(voice.displayName) right now. Please try again.")
                            }
                            resolvedFailure = .retryable(previewMessage)
                        }
                        self.previewState = .failed(voice.id, resolvedFailure)
                    }
                }
            )
        }
    }

    public func switchAudioMode(to newMode: AudioTrackMode) {
        applyNarrationMode(newMode, target: targetLanguage)
    }

    private func applyNarrationMode(_ newMode: AudioTrackMode, target newTarget: SupportedLanguage) {
        let changed = audioMode != newMode || (newMode == .translated && targetLanguage != newTarget)
        targetLanguage = newTarget
        guard changed else {
            if !isPlaying, !isPlayingRemoteStream { updateNarrationVoiceDisplay() }
            return
        }
        guard !isPlayingRemoteStream else {
            audioMode = newMode
            updateNowPlayingInfo()
            return
        }
        let preservedLocator = activeLocatorID
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS(shuttingDownEngine: !wasPlaying)
        cancelAllPrefetches()
        audioMode = newMode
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
            updateNarrationVoiceDisplay()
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
        guard keepArticleSpeechInCurrentSession() else { return }
        if isPlayingRemoteStream {
            guard remoteStreamPlayer != nil else { return }
            if let segment = activeItem?.transcriptSegments.first(where: { $0.locatorID == locatorID }) {
                activeLocatorID = locatorID
                seek(to: Double(max(0, segment.startMS)) / 1000.0)
            }
            return
        }
        guard let idx = spokenBlocks.firstIndex(where: { $0.locatorID == locatorID }) else { return }
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS(shuttingDownEngine: !wasPlaying)
        currentBlockIndex = idx
        activeLocatorID = locatorID
        pendingBlockStartOffset = 0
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
        guard keepArticleSpeechInCurrentSession(), isSeekable else { return }
        if isPlayingRemoteStream {
            let maxTime = max(totalSeconds, 1)
            let targetTime = min(max(elapsedSeconds + delta, 0), maxTime)
            seek(to: targetTime)
            return
        }
        let isBufferedSeekable = !streamingPlayer.isStreaming
            && (streamingBlockAudioData != nil || streamingPlayer.accumulatedData.count > 256)
            && streamingPlayer.decodedDuration > 0.5
        guard let plan = AudioSeekPlanner.planSkip(
            delta: delta,
            currentElapsed: elapsedSeconds,
            totalSeconds: totalSeconds,
            blockDurations: blockDurations,
            currentBlockIndex: currentBlockIndex,
            isCurrentBlockBufferedSeekable: isBufferedSeekable,
            currentBlockDecodedDuration: streamingPlayer.decodedDuration,
            currentBlockPlaybackTime: streamingPlayer.currentTime
        ) else { return }
        applySeekPlan(plan)
    }

    public func seek(to targetSeconds: Double) {
        guard keepArticleSpeechInCurrentSession() else { return }
        guard isSeekable else { return }
        if isPlayingRemoteStream {
            guard let streamPlayer = remoteStreamPlayer else { return }
            let maxTime = max(totalSeconds, 1)
            let clamped = min(max(targetSeconds, 0), maxTime)
            let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
            streamPlayer.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            elapsedSeconds = clamped
            syncActiveTranscriptLocator(forElapsedSeconds: clamped)
            updateNowPlayingInfo()
            return
        }
        let isBufferedSeekable = !streamingPlayer.isStreaming
            && (streamingBlockAudioData != nil || streamingPlayer.accumulatedData.count > 256)
            && streamingPlayer.decodedDuration > 0.5
        guard let plan = AudioSeekPlanner.planSeek(
            targetSeconds: targetSeconds,
            totalSeconds: totalSeconds,
            blockDurations: blockDurations,
            currentBlockIndex: currentBlockIndex,
            isCurrentBlockBufferedSeekable: isBufferedSeekable,
            currentBlockDecodedDuration: streamingPlayer.decodedDuration
        ) else { return }
        applySeekPlan(plan)
    }

    private func applySeekPlan(_ plan: AudioSeekPlanner.BlockSeekPlan) {
        guard spokenBlocks.indices.contains(plan.targetBlockIndex) else { return }
        if plan.canSeekWithinCurrentBufferedBlock,
           let buffered = streamingBlockAudioData ?? (streamingPlayer.accumulatedData.count > 256 ? streamingPlayer.accumulatedData : nil) {
            let wasPlaying = isPlaying
            let seekBlockIdx = currentBlockIndex
            activeLocatorID = spokenBlocks[seekBlockIdx].locatorID
            pendingBlockStartOffset = plan.offsetWithinTargetBlock
            tickState.updateSpokenRange(
                from: spokenProgress,
                position: plan.offsetWithinTargetBlock,
                duration: streamingPlayer.decodedDuration
            )
            streamingPlayer.playData(
                buffered,
                rate: playbackRate,
                startOffset: plan.offsetWithinTargetBlock,
                onComplete: { [weak self] _, _ in
                    guard let self, self.canFinishArticleSpeechBlock(seekBlockIdx) else { return }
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
            elapsedSeconds = plan.targetElapsedSeconds
            updateNowPlayingInfo()
            return
        }
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS(shuttingDownEngine: !wasPlaying)
        currentBlockIndex = plan.targetBlockIndex
        activeLocatorID = spokenBlocks[plan.targetBlockIndex].locatorID
        pendingBlockStartOffset = plan.offsetWithinTargetBlock
        elapsedSeconds = plan.targetElapsedSeconds
        if wasPlaying {
            speakCurrentBlock(startOffset: plan.offsetWithinTargetBlock)
        } else {
            updateNowPlayingInfo()
        }
    }

    public func textToSpeak(for block: ContentBlock) -> String {
        narrationTranslation(for: block) ?? block.plainText
    }

    /// Language and track of the actual narration, including the unmodified fallback
    /// when a requested translation is not ready.
    func speechInput(for block: ContentBlock) -> (text: String, language: String, mode: AudioTrackMode) {
        if let translated = narrationTranslation(for: block) {
            return (translated, targetLanguage.rawValue, .translated)
        }
        return (block.plainText, originalSpokenLanguageCode, .original)
    }

    private func narrationTranslation(for block: ContentBlock) -> String? {
        guard audioMode == .translated else { return nil }
        if let translated = LiveTranslationCache.shared.committedTranslatedText(for: block, targetLanguage: targetLanguage),
           !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return translated
        }
        let local = ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        return local != block.plainText ? local : nil
    }

    // MARK: - Private Speech & Media Session

    private func keepArticleSpeechInCurrentSession() -> Bool {
        guard let articleSpeechLease else { return true }
        guard LiveServicesManager.productReadLease == articleSpeechLease else {
            frontierQuotaFallbackAccountKey = nil
            stop()
            return false
        }
        return true
    }

    private func canFinishArticleSpeechBlock(_ index: Int) -> Bool {
        isPlaying && currentBlockIndex == index && keepArticleSpeechInCurrentSession()
    }

    private func stopLocalAndCloudTTS(shuttingDownEngine: Bool = true) {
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
        tickState.clearSpokenRanges()
        if !currentSpokenText.isEmpty { currentSpokenText = "" }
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
                    if self.isPlaying {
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
        stopLocalAndCloudTTS()
        teardownRemoteStreamPlayer()
        playbackFailure = nil

        let playerItem = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = true

        remoteStreamPlayer = player
        isPlayingRemoteStream = true
        isOfflinePreviewFallback = false
        isBuffering = true
        tickState.clearSpokenRanges()
        totalSeconds = Double(max(0, item.estimatedMinutes)) * 60
        elapsedSeconds = max(0, startingAtSeconds)

        remoteStreamTimeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observedPlayer, _ in
            let waiting = observedPlayer.timeControlStatus == .waitingToPlayAtSpecifiedRate
            Task { @MainActor in
                guard let self, self.remoteStreamPlayer === player else { return }
                self.isBuffering = waiting
            }
        }

        remoteStreamDurationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let duration = try await playerItem.asset.load(.duration)
                guard !Task.isCancelled, self.remoteStreamPlayer === player else { return }
                let seconds = CMTimeGetSeconds(duration)
                if seconds.isFinite && seconds > 0 {
                    self.totalSeconds = seconds
                    self.updateNowPlayingInfo()
                }
            } catch {
                Self.logger.debug("Remote stream duration not yet available: \(error.localizedDescription, privacy: .public)")
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        remoteStreamTimeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.remoteStreamPlayer === player else { return }
                let seconds = CMTimeGetSeconds(time)
                if seconds.isFinite && seconds >= 0 {
                    self.elapsedSeconds = seconds
                    self.syncActiveTranscriptLocator(forElapsedSeconds: seconds)
                }
                if let currentItem = player.currentItem {
                    let dur = CMTimeGetSeconds(currentItem.duration)
                    if dur.isFinite && dur > 0, abs(self.totalSeconds - dur) > 0.5 {
                        self.totalSeconds = dur
                        self.updateNowPlayingInfo()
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
                Self.logger.error("Remote audio stream failed: \(rawMessage, privacy: .public)")
                let failure: AudioPlaybackFailure = .retryable(friendlyMessage)
                self.playbackFailure = failure
                self.presentedPlaybackAlert = failure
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
                Self.logger.error("Remote audio stream failed to play to end: \(rawMessage, privacy: .public)")
                let failure: AudioPlaybackFailure = .retryable(Self.friendlyStreamErrorMessage(for: rawError))
                self.playbackFailure = failure
                self.presentedPlaybackAlert = failure
                self.isPlaying = false
                self.teardownRemoteStreamPlayer(resetRemoteMode: false)
                self.updateNowPlayingInfo()
                break
            }
        }

        remoteStreamEndTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: .AVPlayerItemDidPlayToEndTime,
                object: playerItem
            ) {
                guard let self, self.remoteStreamPlayer === player else { break }
                if self.sleepTimerOption == .endOfArticle || self.sleepTimerOption == .endOfSection {
                    self.sleepTimerOption = .off
                }
                self.isPlaying = false
                self.elapsedSeconds = self.totalSeconds
                self.updateNowPlayingInfo()
            }
        }

        if startingAtSeconds > 0 {
            let cmTime = CMTime(seconds: startingAtSeconds, preferredTimescale: 600)
            player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        }

        player.playImmediately(atRate: Float(playbackRate))
        isPlaying = true
        updateNowPlayingInfo()
    }

    private nonisolated static func friendlyStreamErrorMessage(for error: Error?) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return String(localized: "You appear to be offline. Check your connection and tap to retry.")
            case .timedOut:
                return String(localized: "Audio stream timed out. Check your connection and tap to retry.")
            default:
                break
            }
        }
        return String(localized: "Unable to stream audio. Check your connection and tap to retry.")
    }

    public func cancelTranscriptGeneration() {
        activeTranscriptTask?.cancel()
        activeTranscriptTask = nil
        isGeneratingTranscript = false
    }

    public func generateTranscriptForActiveItem() {
        guard let targetItem = activeItem,
              TranscriptReusePolicy.canStartTranscription(
                  existingSegmentCount: targetItem.transcriptSegments.count,
                  isTranscribing: isGeneratingTranscript
              ) else { return }
        transcriptGenerationError = nil
        isActiveItemUntranscribable = false
        activeTranscriptTask?.cancel()
        activeTranscriptTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performTranscriptGeneration(for: targetItem)
            self.activeTranscriptTask = nil
        }
    }

    private func performTranscriptGeneration(for item: LibraryItemViewModel) async {
        guard !TranscriptReusePolicy.shouldPreserveExistingTranscript(
            existingSegmentCount: item.transcriptSegments.count
        ) else { return }
        let rawURLString = item.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedURL = URL(string: rawURLString),
              let scheme = parsedURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            isActiveItemUntranscribable = true
            return
        }

        isGeneratingTranscript = true
        defer { isGeneratingTranscript = false }

        if TranscriptReaderView.isYouTubeURL(parsedURL)
            || (item.sourceType == .youtube && !LiveWebArticleExtractor.isDirectAudioURL(parsedURL)) {
            var captionSegments: [TranscriptSegment] = []
            if case .success(let extracted) = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsedURL) {
                if Task.isCancelled { return }
                captionSegments = TranscriptReaderView.parseCaptionBlocksToSegments(extracted.blocks)
            }
            if Task.isCancelled { return }
            if captionSegments.isEmpty {
                captionSegments = TranscriptReaderView.parseCaptionBlocksToSegments(item.blocks)
            }
            guard !captionSegments.isEmpty else {
                isActiveItemUntranscribable = true
                return
            }
            let detectedLang = LanguagePreferences.detectArticleLanguage(
                title: item.title,
                blocks: captionSegments.prefix(5).enumerated().map { idx, seg in
                    ContentBlock(locatorID: seg.locatorID, position: idx, blockType: "paragraph", plainText: seg.text)
                }
            )
            let metadata = TranscriptMetadata(
                audioLanguage: detectedLang,
                transcriptLanguage: detectedLang,
                sourceKind: .manualCaption,
                isTranslatedTrack: false
            )
            applyGeneratedTranscript(segments: captionSegments, metadata: metadata, for: item.id)
            return
        }

        var resolvedAudioURL = Self.directAudioStreamURL(for: item)
        if resolvedAudioURL == nil,
           let host = parsedURL.host?.lowercased(),
           host.contains("podcasts.apple.com"),
           case .success(let extracted) = await LiveWebArticleExtractor.fetchAndExtractResult(url: parsedURL) {
            if Task.isCancelled { return }
            resolvedAudioURL = extracted.audioStreamURL
        }
        guard let directAudioURL = resolvedAudioURL else {
            isActiveItemUntranscribable = true
            return
        }

        let bearerToken: String
        do {
            guard let token = try await ClerkAuthTokenProvider().bearerToken(), !token.isEmpty else {
                transcriptGenerationError = .authRequired(String(localized: "Please sign in to transcribe audio."))
                return
            }
            bearerToken = token
        } catch {
            transcriptGenerationError = .authRequired(String(localized: "Please sign in to transcribe audio."))
            return
        }

        let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("reader-audio/audio/transcribe")
        var streamedSegments: [TranscriptSegment] = []
        let targetItemID = item.id

        let sttResult = await CloudSTTClient.transcribeStream(
            endpointURL: endpoint,
            audioURL: directAudioURL,
            language: item.transcriptMetadata?.audioLanguage,
            verbatim: false,
            bearerToken: bearerToken,
            onSegment: { [weak self] seg in
                guard let self, !Task.isCancelled else { return }
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                let safeStart = max(0, seg.startMS)
                streamedSegments.append(
                    TranscriptSegment(
                        locatorID: "trn_v1_stt_\(streamedSegments.count + 1)",
                        startMS: safeStart,
                        endMS: max(safeStart, seg.endMS),
                        speaker: seg.speaker,
                        text: trimmed
                    )
                )
                let matchesActive = ReaderPodAppStore.current?.isSameReconciledItem(self.activeItem?.id, targetItemID)
                    ?? (self.activeItem?.id == targetItemID)
                if matchesActive {
                    self.activeItem?.transcriptSegments = streamedSegments
                    self.syncActiveTranscriptLocator(forElapsedSeconds: self.elapsedSeconds)
                }
            }
        )
        if Task.isCancelled { return }

        switch sttResult {
        case .success(let result):
            var parsedSegments: [TranscriptSegment] = []
            for (index, seg) in result.segments.enumerated() {
                let trimmed = seg.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let safeStart = max(0, seg.startMS)
                parsedSegments.append(
                    TranscriptSegment(
                        locatorID: "trn_v1_stt_\(index + 1)",
                        startMS: safeStart,
                        endMS: max(safeStart, seg.endMS),
                        speaker: seg.speaker,
                        text: trimmed
                    )
                )
            }
            if parsedSegments.isEmpty {
                let fullText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fullText.isEmpty {
                    let durationMS = max(0, Int((result.durationSeconds ?? 0) * 1000))
                    parsedSegments = [
                        TranscriptSegment(
                            locatorID: "trn_v1_stt_1",
                            startMS: 0,
                            endMS: durationMS,
                            speaker: nil,
                            text: fullText
                        )
                    ]
                }
            }
            guard !parsedSegments.isEmpty else {
                transcriptGenerationError = .retryable(String(localized: "No speech was detected in this audio. Please try again."))
                return
            }
            let resolvedLang = (result.language?.trimmingCharacters(in: .whitespacesAndNewlines))
                .flatMap { $0.isEmpty ? nil : $0 } ?? "en"
            let metadata = TranscriptMetadata(
                audioLanguage: resolvedLang,
                transcriptLanguage: resolvedLang,
                sourceKind: .stt,
                isTranslatedTrack: false
            )
            applyGeneratedTranscript(segments: parsedSegments, metadata: metadata, for: item.id)

        case .failure(let error):
            switch error {
            case .cancelled:
                return
            case .authRequired:
                transcriptGenerationError = .authRequired(String(localized: "Your session expired. Please sign in to transcribe audio."))
            case .audioTooLong:
                transcriptGenerationError = .retryable(String(localized: "This recording exceeds the 60-minute single-file transcription limit."))
            case .requestTooLarge:
                transcriptGenerationError = .retryable(String(localized: "This audio file exceeds the 60 MB transcription size limit."))
            case .invalidAudio:
                transcriptGenerationError = .retryable(String(localized: "This audio format isn't supported for transcription."))
            case .emptyTranscript:
                transcriptGenerationError = .retryable(String(localized: "No speech was detected in this audio. Please try again."))
            case .networkFailed:
                transcriptGenerationError = .retryable(String(localized: "Couldn't transcribe this audio. Check your connection and try again."))
            case .serverError(_, let message):
                transcriptGenerationError = .retryable(
                    (message?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? String(localized: "Couldn't transcribe this audio. Please try again.")
                )
            }
        }
    }

    private func applyGeneratedTranscript(
        segments: [TranscriptSegment],
        metadata: TranscriptMetadata,
        for itemID: String
    ) {
        let store = ReaderPodAppStore.current
        let resolvedItemID = store?.canonicalItemID(for: itemID) ?? itemID
        if let store,
           let idx = store.items.firstIndex(where: { $0.id == resolvedItemID || $0.id == itemID }),
           TranscriptReusePolicy.shouldPreserveExistingTranscript(
               existingSegmentCount: store.items[idx].transcriptSegments.count
           ) {
            return
        }
        let matchesActive = store?.isSameReconciledItem(activeItem?.id, itemID) ?? (activeItem?.id == itemID)
        if matchesActive {
            activeItem?.transcriptSegments = segments
            activeItem?.transcriptMetadata = metadata
            syncActiveTranscriptLocator(forElapsedSeconds: elapsedSeconds)
        }
        if let store,
           let idx = store.items.firstIndex(where: { $0.id == resolvedItemID || $0.id == itemID }) {
            store.items[idx].transcriptSegments = segments
            store.items[idx].transcriptMetadata = metadata
            let updated = store.items[idx]
            store.persist(updated, includeContent: true)
        }
    }

    private func teardownRemoteStreamPlayer(resetRemoteMode: Bool = true) {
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
        guard let segments = activeItem?.transcriptSegments, !segments.isEmpty else { return }
        let ms = Int(seconds * 1000)
        if let match = segments.first(where: { ms >= $0.startMS && ms <= $0.endMS }) {
            if activeLocatorID != match.locatorID {
                activeLocatorID = match.locatorID
            }
        } else if let latest = segments.last(where: { $0.startMS <= ms }) {
            if activeLocatorID != latest.locatorID {
                activeLocatorID = latest.locatorID
            }
        }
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

    private func baselineDuration(_ text: String) -> TimeInterval {
        let spoken = String(text.prefix(3800)) // The same prefix sent for synthesis.
        return max(0.35, Double(spoken.count) / (containsCJKCharacters(spoken) ? 4.5 : 14.0))
    }

    private func recalculateDurations() {
        blockDurations = spokenBlocks.map { baselineDuration(textToSpeak(for: $0)) }
        totalSeconds = max(1, blockDurations.reduce(0, +))
    }

    private func useDecodedDuration(_ duration: TimeInterval, block: Int, text: String, voice: TTSVoiceOption, language: String) {
        guard blockDurations.indices.contains(block), duration.isFinite, duration > 0 else { return }
        voiceDurations.observe(baseline: baselineDuration(text), decoded: duration, voiceID: voice.id, language: language)
        blockDurations[block] = duration
        let blocks = spokenBlocks
        if block + 1 < blockDurations.count {
            for futureIdx in (block + 1)..<min(blockDurations.count, blocks.count) {
                let futureSpeech = speechInput(for: blocks[futureIdx])
                if futureSpeech.language == language {
                    blockDurations[futureIdx] = voiceDurations.estimate(
                        baseline: baselineDuration(futureSpeech.text),
                        voiceID: voice.id,
                        language: language
                    )
                }
            }
        }
        totalSeconds = max(1, blockDurations.reduce(0, +))
    }

    private func cumulativeDuration(before index: Int) -> Double {
        guard index > 0 else { return 0 }
        return blockDurations.prefix(min(index, blockDurations.count)).reduce(0, +)
    }

    private nonisolated static func audioHTTPRefusal(_ error: any Error) -> AudioPlaybackFailure? {
        if let failure = error as? AudioPlaybackFailure { return failure }
        if let mp3 = error as? StreamingMP3Error, case .httpStatus(let status) = mp3 {
            return AudioPlaybackFailure.httpRefusal(statusCode: status)
        }
        if let http = error as? ResilientHTTPClientError, case .httpStatus(let status, let body) = http {
            if let admission = EdgeQuotaError.parseAudioAdmission(statusCode: status, data: Data(body.utf8)) {
                return .admission(admission)
            }
            return AudioPlaybackFailure.httpRefusal(statusCode: status)
        }
        return nil
    }

    private nonisolated static func cloudTTSFailureCategory(_ error: any Error) -> String {
        if let refusal = audioHTTPRefusal(error) {
            if refusal.signInAction != nil { return "http_401" }
            if refusal == .voiceRequestDeclined { return "voice_request_declined" }
        }
        if let quota = error as? EdgeQuotaError {
            switch quota {
            case .tierRequired: return "tier_required"
            case .quotaExceeded: return "quota_exceeded"
            case .rateLimited: return "rate_limited"
            case .membershipUnavailable: return "membership_unavailable"
            }
        }
        if let mp3Error = error as? StreamingMP3Error {
            switch mp3Error {
            case .audioFileStreamOpenFailed: return "mp3_stream_open_failed"
            case .parseFailed: return "mp3_parse_failed"
            case .converterCreationFailed: return "mp3_converter_failed"
            case .invalidHTTPResponse: return "invalid_http_response"
            case .httpStatus(let code): return "http_\(code)"
            case .rejectedResponseHeader: return "rejected_response_header"
            case .emptyAudioStream: return "empty_audio_stream"
            case .engineStartFailed: return "audio_engine_start_failed"
            }
        }
        if let httpError = error as? ResilientHTTPClientError {
            switch httpError {
            case .circuitBreakerOpen: return "circuit_breaker_open"
            case .invalidHTTPResponse: return "invalid_http_response"
            case .httpStatus(let code, _): return "http_\(code)"
            case .decodingFailed: return "decode_failed"
            }
        }
        return ReliabilityErrorCategory.classify(error).rawValue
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

    private func buildCloudTTSRequest(text: String, voice: TTSVoiceOption, language: String? = nil) -> URLRequest {
        let url = LiveServicesManager.apiBaseURL.appendingPathComponent("reader-audio/audio/synthesize")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        var body: [String: String] = [
            "text": String(text.prefix(3800)),
            "provider": voice.provider.rawValue,
            "voice_id": voice.providerVoiceID
        ]
        if let language, !language.isEmpty {
            body["language"] = language
        }
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        return request
    }

    private func speakCurrentBlock(startOffset: TimeInterval = 0) {
        guard keepArticleSpeechInCurrentSession() else { return }
        guard currentBlockIndex < spokenBlocks.count else {
            isPlaying = false
            stopCloudWordTimer()
            return
        }
        stopLocalAndCloudTTS(shuttingDownEngine: false)

        let block = spokenBlocks[currentBlockIndex]
        let blockIdx = currentBlockIndex
        let safeStartOffset = max(0, startOffset)
        pendingBlockStartOffset = safeStartOffset
        activeLocatorID = block.locatorID
        let blockStart = cumulativeDuration(before: blockIdx)
        elapsedSeconds = min(totalSeconds, blockStart + safeStartOffset)
        playbackFailure = nil
        presentedPlaybackAlert = nil
        isOfflinePreviewFallback = false

        let speech = speechInput(for: block)
        let text = speech.text
        let activeLang = speech.language
        currentSpokenText = text
        let selectedVoice: TTSVoiceOption
        switch narrationVoice(for: activeLang) {
        case .success(let voice):
            selectedVoice = voice
            activeVoice = voice
            selectedVoiceName = voice.displayName
        case .failure(let failure):
            activeVoice = nil
            selectedVoiceName = ""
            finishCloudTTSFailure(failure)
            return
        }
        isPlaying = true
        updateNowPlayingInfo()

        if blockDurations.indices.contains(blockIdx) {
            blockDurations[blockIdx] = voiceDurations.estimate(
                baseline: baselineDuration(text), voiceID: selectedVoice.id, language: activeLang
            )
            totalSeconds = max(1, blockDurations.reduce(0, +))
        }
        let cacheKey = "\(blockIdx)::\(selectedVoice.id)"

        isBuffering = true
        if let prefetch = prefetchedAudioTasks.removeValue(forKey: cacheKey) {
            if LiveServicesManager.productReadLease == prefetch.lease {
                activeSynthTask = Task { @MainActor [weak self] in
                    let result = await prefetch.task.value
                    guard let self, !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx,
                          LiveServicesManager.productReadLease == prefetch.lease else { return }
                    switch result {
                    case .success(let audio):
                        self.startPlayingBufferedBlock(
                            audio,
                            blockIdx: blockIdx,
                            voice: selectedVoice,
                            language: activeLang,
                            text: text,
                            startOffset: safeStartOffset
                        )
                    case .failure(let failure):
                        if case .admission(let quotaError) = failure,
                           self.tryFallbackToStandardVoiceAfterFrontierQuota(
                            quotaError,
                            requestedVoice: selectedVoice,
                            text: text,
                            blockIdx: blockIdx,
                            language: activeLang
                        ) {
                            return
                        }
                        self.finishCloudTTSFailure(failure)
                    case nil:
                        self.startStreamingBlock(
                            text: text, blockIdx: blockIdx, voice: selectedVoice, language: activeLang, attempt: 1
                        )
                    }
                }
                return
            }
            prefetch.task.cancel()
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
        text: String,
        startOffset: TimeInterval = 0
    ) {
        isBuffering = false
        configureAudioSession()
        streamingBlockAudioData = mp3Data
        let clampedOffset = max(0, startOffset)
        streamingPlayer.playData(
            mp3Data,
            rate: playbackRate,
            startOffset: clampedOffset,
            onComplete: { [weak self] completedData, _ in
                guard let self, self.canFinishArticleSpeechBlock(blockIdx) else { return }
                self.streamingBlockAudioData = completedData
                self.stopCloudWordTimer()
                self.advanceAfterBlockFinished()
            },
            onError: { [weak self] error in
                guard let self, self.canFinishArticleSpeechBlock(blockIdx) else { return }
                Self.logger.warning("Buffered block decode failed for voice \(voice.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                self.startStreamingBlock(text: text, blockIdx: blockIdx, voice: voice, language: language, attempt: 1)
            }
        )
        if streamingPlayer.isPlaying {
            streamingBlockHasStarted = true
            pendingBlockStartOffset = 0
            useDecodedDuration(streamingPlayer.decodedDuration, block: blockIdx, text: text, voice: voice, language: language)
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
        guard isPlaying, currentBlockIndex == blockIdx, keepArticleSpeechInCurrentSession() else { return }
        guard let expectedLease = articleSpeechLease ?? LiveServicesManager.productReadLease else {
            finishCloudTTSFailure(.signInRequired(reauthenticate: false))
            return
        }
        articleSpeechLease = expectedLease
        isBuffering = true
        configureAudioSession()

        let original = buildCloudTTSRequest(text: text, voice: voice, language: language)
        activeSynthTask = Task { @MainActor [weak self] in
            guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
            do {
                let (request, lease) = try await LiveServicesManager.signedProductRequest(
                    original, purpose: .synthesis, expectedLease: expectedLease
                )
                guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                self.playAuthorizedSpeech(request: request, lease: lease,
                                          text: text, blockIdx: blockIdx, voice: voice, language: language, attempt: attempt)
            } catch {
                guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                if LiveServicesManager.productReadLease == expectedLease {
                    self.finishCloudTTSFailure(.sessionVerificationFailed)
                }
            }
        }
    }

    private func playAuthorizedSpeech(
        request: URLRequest, lease: LiveServicesManager.ProductReadLease,
        text: String, blockIdx: Int, voice: TTSVoiceOption, language: String, attempt: Int
    ) {
        streamingPlayer.playStream(
            request: request,
            rate: playbackRate,
            httpClient: LiveServicesManager.productHTTP,
            onHeaderValidation: { http in
                guard http.url == request.url else { return "Unexpected ReaderPod audio response." }
                return Self.validateCloudTTSHeaders(http, requestedVoice: voice)
            },
            canContinue: { LiveServicesManager.productReadLease == lease },
            onFirstAudio: { [weak self] in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                self.isBuffering = false
                self.streamingBlockHasStarted = true
                self.pendingBlockStartOffset = 0
                self.playbackFailure = nil
                self.startCloudWordTimer()
                self.updateNowPlayingInfo()
                // Prefetch only the next single paragraph AFTER active playback begins, so
                // lookahead never competes for upstream concurrency or first-byte latency.
                self.prefetchUpcomingBlocks(startingAfter: blockIdx, voice: voice, language: language)
            },
            onDecodedDurationFinalized: { [weak self] duration in
                guard let self, LiveServicesManager.productReadLease == lease, self.currentBlockIndex == blockIdx else { return }
                self.useDecodedDuration(duration, block: blockIdx, text: text, voice: voice, language: language)
            },
            onComplete: { [weak self] completedData, _ in
                guard let self, self.canFinishArticleSpeechBlock(blockIdx) else { return }
                self.streamingBlockAudioData = completedData
                self.stopCloudWordTimer()
                self.advanceAfterBlockFinished()
            },
            onError: { [weak self] error in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                let refusal = Self.audioHTTPRefusal(error)
                let quotaError: EdgeQuotaError? = {
                    if let error = error as? EdgeQuotaError { return error }
                    if case .admission(let quota)? = refusal { return quota }
                    return nil
                }()
                let errorCategory = AppNetworkErrorCategory.classify(
                    error,
                    isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                )
                let category = Self.cloudTTSFailureCategory(error)
                Self.logger.warning(
                    "Streaming Cloud TTS failed (attempt \(attempt)) for voice \(voice.id, privacy: .public): \(category, privacy: .public)"
                )
                LiveServicesManager.track("tts_synthesis_failed", properties: [
                    "voice_id": voice.id,
                    "provider": voice.provider.rawValue,
                    "attempt": attempt,
                    "char_count": text.count,
                    "error_category": category
                ])
                // At most 1 bounded same-voice retry on transient failure; NEVER blind-retry
                // structured quota/membership refusals (402/429/503 MEMBERSHIP_UNAVAILABLE),
                // genuine offline errors, auth refusals, or cancellations, and NEVER silently
                // degrade to a different voice or Apple local AVSpeechSynthesizer.
                if let refusal, quotaError == nil {
                    self.finishCloudTTSFailure(refusal)
                    return
                }
                let shouldSkipRetry = quotaError != nil
                    || errorCategory == .offline
                    || errorCategory == .unauthorized
                    || errorCategory == .cancelled
                if !shouldSkipRetry, attempt < 2 {
                    self.activeSynthTask?.cancel()
                    self.activeSynthTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(400))
                        guard let self, !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx,
                              LiveServicesManager.productReadLease == lease else { return }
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
                if let quotaError {
                    if self.tryFallbackToStandardVoiceAfterFrontierQuota(
                        quotaError,
                        requestedVoice: voice,
                        text: text,
                        blockIdx: blockIdx,
                        language: language
                    ) {
                        return
                    }
                    self.finishCloudTTSFailure(.admission(quotaError))
                    return
                }
                let honestMessage: String = switch errorCategory {
                case .offline:
                    String(localized: "You're offline. Connect to the internet to play \(voice.displayName).")
                case .timedOut:
                    String(localized: "\(voice.displayName) timed out while loading. Tap to retry.")
                default:
                    String(localized: "Couldn't load \(voice.displayName) right now. Tap to retry.")
                }
                self.finishCloudTTSFailure(.retryable(honestMessage))
            }
        )
    }

    func finishCloudTTSFailure(_ failure: AudioPlaybackFailure) {
        isBuffering = false
        isPlaying = false
        streamingBlockHasStarted = false
        stopCloudWordTimer()
        playbackFailure = failure
        presentedPlaybackAlert = failure
        updateNowPlayingInfo()
    }

    private func cancelAllPrefetches() {
        for prefetch in prefetchedAudioTasks.values {
            prefetch.task.cancel()
        }
        prefetchedAudioTasks.removeAll()
    }

    private func prefetchUpcomingBlocks(startingAfter blockIdx: Int, voice: TTSVoiceOption, language: String) {
        for key in Array(prefetchedAudioTasks.keys) {
            if let idx = Int(key.components(separatedBy: "::").first ?? ""), idx < blockIdx {
                prefetchedAudioTasks.removeValue(forKey: key)?.task.cancel()
            }
        }

        // Keep one upcoming result until the player consumes it, including explicit quota refusals.
        let targetIdx = blockIdx + 1
        guard targetIdx < spokenBlocks.count, let lease = articleSpeechLease else { return }
        let key = "\(targetIdx)::\(voice.id)"
        guard prefetchedAudioTasks[key] == nil else { return }
        let nextSpeech = speechInput(for: spokenBlocks[targetIdx])
        guard nextSpeech.language == language else { return }
        let task = Task<PrefetchedSpeech?, Never> { @MainActor [weak self] in
            await self?.fetchCloudTTSAudio(text: nextSpeech.text, voice: voice, language: language, lease: lease)
        }
        prefetchedAudioTasks[key] = (lease, task)
    }

    private func fetchCloudTTSAudio(
        text: String, voice: TTSVoiceOption, language: String, lease: LiveServicesManager.ProductReadLease
    ) async -> PrefetchedSpeech? {
        let request = buildCloudTTSRequest(text: text, voice: voice, language: language)
        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(
                request, purpose: .synthesis, expectedLease: lease
            )
            guard let http = response as? HTTPURLResponse else {
                Self.logger.warning("Cloud TTS invalid HTTP response for voice \(voice.id, privacy: .public)")
                return nil
            }
            if let rejectedReason = Self.validateCloudTTSHeaders(http, requestedVoice: voice) {
                Self.logger.warning("\(rejectedReason, privacy: .public)")
                return nil
            }
            if let quotaError = EdgeQuotaError.parseAudioAdmission(
                response: http, data: http.mimeType == "application/json" ? data : nil
            ) {
                return .failure(.admission(quotaError))
            }
            if let refusal = AudioPlaybackFailure.httpRefusal(statusCode: http.statusCode) {
                return .failure(refusal)
            }
            guard (200...299).contains(http.statusCode), data.count > 256 else {
                Self.logger.warning(
                    "Cloud TTS prefetch failed for voice \(voice.id, privacy: .public): status=\(http.statusCode), bytes=\(data.count)"
                )
                return nil
            }
            return .success(data)
        } catch is CancellationError {
            return nil
        } catch let urlError as URLError where urlError.code == .cancelled {
            return nil
        } catch {
            if let refusal = Self.audioHTTPRefusal(error) { return .failure(refusal) }
            Self.logger.warning(
                "Cloud TTS prefetch error for voice \(voice.id, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }

    private func startCloudWordTimer() {
        stopCloudWordTimer()
        cloudWordTask = Task { @MainActor [weak self] in
            var tickCount = 0
            while !Task.isCancelled {
                if tickCount > 0 {
                    do {
                        try await Task.sleep(for: .milliseconds(50))
                    } catch {
                        break
                    }
                }
                tickCount += 1
                guard let self, self.isPlaying, self.keepArticleSpeechInCurrentSession() else {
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
                let decodedDuration = self.streamingPlayer.decodedDuration
                let effectiveDuration = SpokenTextProgress.effectiveDuration(
                    decodedDuration: decodedDuration,
                    estimatedDuration: estimatedDur,
                    isStreaming: self.streamingPlayer.isStreaming
                )
                self.tickState.updateSpokenRange(
                    from: self.spokenProgress,
                    position: currentPos,
                    duration: effectiveDuration,
                    isEstimate: self.streamingPlayer.isStreaming
                )
                let blockStart = self.cumulativeDuration(before: self.currentBlockIndex)
                self.elapsedSeconds = min(self.totalSeconds, blockStart + currentPos)
            }
        }
    }

    private func stopCloudWordTimer() {
        cloudWordTask?.cancel()
        cloudWordTask = nil
    }

    func advanceAfterBlockFinished() {
        tickState.clearSpokenRanges()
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
            // No paragraph is being spoken after natural completion. Keep the audio buffer and
            // its matching text for a deliberate seek; pausing still retains the active paragraph.
            activeLocatorID = nil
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
        let formatted = Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond))
        if sleepTimerRemainingLabel != formatted {
            sleepTimerRemainingLabel = formatted
        }
    }

    func refreshAudioMembership() {
        guard let store = ReaderPodAppStore.current, let lease = LiveServicesManager.productReadLease else { return }
        let itemID = activeItem?.id
        let originalFailure = playbackFailure
        Task { @MainActor [weak self] in
            await store.refreshSubscriptionStatus(for: lease)
            guard let self, LiveServicesManager.productReadLease == lease,
                  self.activeItem?.id == itemID, self.playbackFailure == originalFailure,
                  self.playbackFailure?.needsMembershipRefresh == true else { return }
            if let failure = store.audioAdmission(for: .plus) {
                self.playbackFailure = failure
                self.presentedPlaybackAlert = failure
            } else {
                // Verification is complete; let the user explicitly resume.
                self.playbackFailure = nil
                self.presentedPlaybackAlert = nil
            }
        }
    }

    func presentAudioAdmissionFailure(_ failure: AudioPlaybackFailure) {
        if let tier = failure.preferredUpgradeTier {
            presentTTSPaywall(preferredTier: tier)
        } else if let reauthenticate = failure.signInAction {
            AudioPlaybackFailure.presentAudioSignIn(reauthenticate: reauthenticate)
        } else {
            presentedPlaybackAlert = failure
            if failure == .membershipChecking {
                Task { await ReaderPodAppStore.current?.refreshSubscriptionStatus() }
            }
        }
    }

    func presentVoiceSelectionFailure(_ failure: AudioPlaybackFailure, voiceID: String) {
        previewState = .failed(voiceID, failure)
        if failure == .membershipChecking {
            Task { await ReaderPodAppStore.current?.refreshSubscriptionStatus() }
        }
    }

    private func presentTTSPaywall(preferredTier: SubscriptionTier) {
        guard let store = ReaderPodAppStore.current else { return }
        let hadRootAudioSheet = store.isPresentingRootAudioSheet
        store.isPresentingRootAudioSheet = false
        if hadRootAudioSheet {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(380))
                store.openSubscriptionPaywall(preferredTier: preferredTier)
            }
        } else {
            store.openSubscriptionPaywall(preferredTier: preferredTier)
        }
    }

    private func normalizedNarrationAccountKey(_ accountID: String?) -> String {
        accountID ?? TTSVoiceCatalog.localFallbackAccountID
    }

    func isUsingTransientFrontierQuotaFallback(for accountID: String? = LiveServicesManager.productReadLease?.subject) -> Bool {
        guard let fallbackAccount = frontierQuotaFallbackAccountKey else { return false }
        let currentAccount = normalizedNarrationAccountKey(accountID)
        if fallbackAccount != currentAccount {
            frontierQuotaFallbackAccountKey = nil
            return false
        }
        return true
    }

    func resolveTransientStandardFallback(
        for quotaError: EdgeQuotaError,
        requestedVoice: TTSVoiceOption,
        language: String,
        accountID: String? = LiveServicesManager.productReadLease?.subject
    ) -> TTSVoiceOption? {
        guard requestedVoice.provider.tier == .premium,
              case .quotaExceeded = quotaError,
              ReaderPodAppStore.current?.hasStandardTTSAccess == true else {
            return nil
        }
        let previousFallback = frontierQuotaFallbackAccountKey
        frontierQuotaFallbackAccountKey = normalizedNarrationAccountKey(accountID)
        if let resolved = try? narrationVoice(for: language, accountID: accountID).get(),
           resolved.provider.tier == .enhanced {
            return resolved
        }
        if let catalogStandard = RemoteVoiceCatalog.shared.standardVoice(forLanguageCode: language) {
            return catalogStandard
        }
        frontierQuotaFallbackAccountKey = previousFallback
        return nil
    }

    private func tryFallbackToStandardVoiceAfterFrontierQuota(
        _ quotaError: EdgeQuotaError,
        requestedVoice: TTSVoiceOption,
        text: String,
        blockIdx: Int,
        language: String
    ) -> Bool {
        guard let fallbackStandard = resolveTransientStandardFallback(
            for: quotaError,
            requestedVoice: requestedVoice,
            language: language
        ) else {
            return false
        }
        Self.logger.info(
            "Frontier TTS quota exhausted for \(requestedVoice.id, privacy: .public); continuing with Standard voice \(fallbackStandard.id, privacy: .public)"
        )
        LiveServicesManager.track("tts_voice_fallback", properties: [
            "voice_id": requestedVoice.id,
            "requested_provider": requestedVoice.provider.rawValue,
            "resolved_provider": fallbackStandard.provider.rawValue,
            "reason": "frontier_quota_exhausted"
        ])
        activeVoice = fallbackStandard
        selectedVoiceName = fallbackStandard.displayName
        cancelAllPrefetches()
        startStreamingBlock(
            text: text,
            blockIdx: blockIdx,
            voice: fallbackStandard,
            language: language,
            attempt: 1
        )
        return true
    }

    func narrationVoice(
        for language: String,
        accountID: String? = LiveServicesManager.productReadLease?.subject
    ) -> Result<TTSVoiceOption, AudioPlaybackFailure> {
        let store = ReaderPodAppStore.current
        let frontierAllowed = (store?.hasFrontierTTSAccess == true) && !isUsingTransientFrontierQuotaFallback(for: accountID)
        if let store, !store.hasStandardTTSAccess, !frontierAllowed,
           let failure = store.audioAdmission(for: .plus) {
            return .failure(failure)
        }
        return TTSVoiceCatalog.playbackVoice(
            forLanguageCode: language,
            accountID: accountID,
            standardAllowed: store?.hasStandardTTSAccess ?? true,
            frontierAllowed: frontierAllowed,
            prefersFrontierByDefault: (store?.paidSubscriptionTier == .pro) && frontierAllowed
        )
    }

    private func updateNarrationVoiceDisplay() {
        let resolved = try? narrationVoice(for: activeSpokenLanguageCode).get()
        activeVoice = resolved
        selectedVoiceName = resolved?.displayName ?? ""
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

    public func applyAudioSessionPreferences() {
        configureAudioSession()
    }

    private static let audioSessionQueue = DispatchQueue(
        label: "app.readerpod.audio-session",
        qos: .userInitiated
    )

    private func configureAudioSession() {
        #if os(iOS)
        let mode: AVAudioSession.Mode = enhanceDialogue ? .spokenAudio : .default
        let logger = Self.logger
        Self.audioSessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: mode, options: [])
                try session.setActive(true)
            } catch {
                logger.error("Failed to configure audio session: \(error.localizedDescription, privacy: .public)")
            }
        }
        #endif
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
        let center = MPRemoteCommandCenter.shared()
        let seekable = isSeekable
        center.skipForwardCommand.isEnabled = seekable
        center.skipBackwardCommand.isEnabled = seekable
        center.changePlaybackPositionCommand.isEnabled = seekable
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

/// Apple Podcasts-style progressive word-by-word highlighter for spoken passages.
public enum SpokenTextHighlighter {
    public static func attributedText(
        _ text: String,
        spokenRange: NSRange?,
        activeWordRange: NSRange? = nil,
        primaryColor: Color,
        dimmedColor: Color,
        activeWordBackgroundColor: Color? = nil
    ) -> AttributedString {
        var attr = AttributedString(text)
        apply(
            to: &attr,
            sourceText: text,
            spokenRange: spokenRange,
            activeWordRange: activeWordRange,
            primaryColor: primaryColor,
            dimmedColor: dimmedColor,
            activeWordBackgroundColor: activeWordBackgroundColor
        )
        return attr
    }

    public static func apply(
        to attr: inout AttributedString,
        sourceText: String,
        spokenRange: NSRange?,
        activeWordRange: NSRange? = nil,
        primaryColor: Color,
        dimmedColor: Color,
        activeWordBackgroundColor: Color? = nil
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
        if let activeWordBackgroundColor,
           let wordRange = activeWordRange,
           wordRange.location != NSNotFound,
           wordRange.length > 0 {
            let maxLen = sourceText.utf16.count
            let clampedLoc = min(max(0, wordRange.location), maxLen)
            let clampedLen = min(wordRange.length, max(0, maxLen - clampedLoc))
            if clampedLen > 0,
               let wordSwift = Range(NSRange(location: clampedLoc, length: clampedLen), in: sourceText),
               let wordAttr = Range(wordSwift, in: attr) {
                attr[wordAttr].backgroundColor = activeWordBackgroundColor
            }
        }
    }
}

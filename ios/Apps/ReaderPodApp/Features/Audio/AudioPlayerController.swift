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

public enum TranscriptGenerationError: Equatable, Sendable {
    case authRequired(String)
    case retryable(String)

    public var title: String {
        switch self {
        case .authRequired: return "Sign In Required"
        case .retryable: return "Transcription Failed"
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
    public var playbackErrorMessage: String? = nil
    public var isGeneratingTranscript: Bool = false
    public var isActiveItemUntranscribable: Bool = false
    public var transcriptGenerationError: TranscriptGenerationError? = nil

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
    private var prefetchedAudioTasks: [String: Task<Data?, Never>] = [:]
    private var prefetchedAudioCache: [String: Data] = [:]
    private var cloudWordTask: Task<Void, Never>?
    private var currentSpokenText: String = ""
    private var currentSpokenTimeline = SpokenTextTimeline(text: "")
    private var currentBlockVoiceKey: TTSVoiceRateKey?
    private var currentSpokenHighWaterLength: Int = 0
    private var subtitleCalibrator = TTSSpeechRateCalibrator()
    private var blockDurations: [Double] = []
    private var lockedBlockDurationIndices: Set<Int> = []
    private var sleepDeadline: Date?
    private var lastAppliedVoicePreference: String?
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
        return Self.filterSpokenBlocks(ArticleEditorialMetadata.enrichedBlocks(for: item))
    }

    public func startListening(
        item: LibraryItemViewModel,
        mode: AudioTrackMode? = nil,
        targetLanguage: SupportedLanguage = LanguagePreferences.defaultPreferredLanguage(),
        startingAtLocatorID: String? = nil
    ) {
        self.targetLanguage = targetLanguage
        if let mode {
            self.audioMode = mode
        }
        let isSameItem = activeItem?.id == item.id
        if !isSameItem {
            cancelAllPrefetches()
            cancelTranscriptGeneration()
            isActiveItemUntranscribable = false
            transcriptGenerationError = nil
        }
        activeItem = item
        playbackErrorMessage = nil

        if let streamURL = Self.directAudioStreamURL(for: item) {
            let startingSeconds: Double
            if let startingAtLocatorID,
               let segment = item.transcriptSegments.first(where: { $0.locatorID == startingAtLocatorID }) {
                startingSeconds = Double(max(0, segment.startMS)) / 1000.0
                activeLocatorID = segment.locatorID
            } else if isSameItem, remoteStreamPlayer != nil, elapsedSeconds < max(totalSeconds - 1.5, 0) {
                startingSeconds = elapsedSeconds
            } else if !isSameItem, item.progressRatio > 0.01, item.progressRatio < 0.95 {
                let estimatedTotal = Double(max(1, item.estimatedMinutes) * 60)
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
        let activeLang = activeSpokenLanguageCode
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        ensureSelectedVoiceSupports(languageCode: activeLang)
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
        guard let item = activeItem else { return }
        stopVoicePreview()
        wasPlayingBeforePreview = false
        playbackErrorMessage = nil
        if let streamURL = Self.directAudioStreamURL(for: item) {
            refreshRemoteCommandPreferences()
            configureAudioSession()
            startRemoteAudioStream(url: streamURL, item: item, startingAtSeconds: elapsedSeconds)
        } else {
            refreshRemoteCommandPreferences()
            configureAudioSession()
            speakCurrentBlock()
        }
    }

    public func playPause() {
        togglePlayPause()
    }

    public func togglePlayPause() {
        guard let item = activeItem else { return }
        if isPlaying {
            pause()
        } else {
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
                }
                speakCurrentBlock()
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
        playbackErrorMessage = nil
        activeItem = nil
        activeLocatorID = nil
        activeSpokenRange = nil
        currentSpokenText = ""
        currentSpokenTimeline = SpokenTextTimeline(text: "")
        currentBlockVoiceKey = nil
        currentSpokenHighWaterLength = 0
        lockedBlockDurationIndices.removeAll()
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
            } else if currentVoice.displayName != selectedVoiceName {
                selectedVoiceName = currentVoice.displayName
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
        let resolvedVoice: TTSVoiceOption
        if TTSVoiceCatalog.isVoiceAvailable(voice) {
            resolvedVoice = voice
        } else {
            let fallbackLang = voice.languageCodes.first ?? activeSpokenLanguageCode
            resolvedVoice = TTSVoiceCatalog.defaultVoice(forLanguageCode: fallbackLang)
        }
        stopVoicePreview()
        let shouldResume = isPlaying || wasPlayingBeforePreview
        wasPlayingBeforePreview = false
        selectedVoiceName = resolvedVoice.displayName
        let activeLang = activeSpokenLanguageCode
        TTSVoiceCatalog.setDefaultVoice(resolvedVoice, forLanguageCode: activeLang)
        UserDefaults.standard.set(resolvedVoice.displayName, forKey: Self.voicePreferenceDefaultsKey)
        lastAppliedVoicePreference = resolvedVoice.displayName
        // Always discard any stale old-voice player/utterance/prefetch even when paused,
        // so both immediate switch and subsequent Resume use the newly selected voice.
        cancelAllPrefetches()
        if !isPlayingRemoteStream {
            stopLocalAndCloudTTS(shuttingDownEngine: !shouldResume)
            if activeItem != nil {
                recalculateDurations()
                elapsedSeconds = cumulativeDuration(before: currentBlockIndex)
            }
            if shouldResume {
                speakCurrentBlock()
            } else {
                updateNowPlayingInfo()
            }
        }
    }

    public func selectVoice(_ name: String) {
        selectVoice(TTSVoiceCatalog.voice(named: name))
    }

    /// Issue #6: Cached voice preview — replays from in-memory cache on repeat taps (zero duplicate TTS calls).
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
            guard let lease = LiveServicesManager.productReadLease else {
                self.previewState = .failed(voice.id, "Sign in to preview this voice.")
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

            let original = self.buildCloudTTSRequest(text: sampleText, voice: voice, language: previewLang)
            let request: URLRequest
            do {
                let (authorized, authorizedLease) = try await LiveServicesManager.signedProductRequest(original, purpose: .synthesis)
                guard authorizedLease == lease, self.previewState == .loading(voice.id), !Task.isCancelled else { return }
                request = authorized
            } catch {
                if self.previewState == .loading(voice.id), !Task.isCancelled {
                    self.previewState = .failed(voice.id, "Unable to verify your session. Sign in and try again.")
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
                    guard let self else { return }
                    if completedData.count > 256 {
                        self.previewAudioCache[voice.id] = completedData
                    }
                    if self.previewState == .playing(voice.id) || self.previewState == .loading(voice.id) {
                        self.previewState = .idle
                    }
                },
                onError: { [weak self] error in
                    guard let self else { return }
                    Self.logger.warning("Streaming voice preview failed for \(voice.id, privacy: .public): \(String(describing: error), privacy: .public)")
                    LiveServicesManager.track("tts_synthesis_failed", properties: [
                        "voice_id": voice.id,
                        "provider": voice.provider.rawValue,
                        "context": "voice_preview",
                        "error_category": ReliabilityErrorCategory.classify(error).rawValue
                    ])
                    if self.previewState == .loading(voice.id) || self.previewState == .playing(voice.id) {
                        self.previewState = .failed(
                            voice.id,
                            "Unable to load preview for \(voice.displayName). Check your connection and try again."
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
            let maxTime = max(totalSeconds, 1)
            let targetTime = min(max(elapsedSeconds + delta, 0), maxTime)
            seek(to: targetTime)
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
            let estimatedDur = currentBlockIndex < blockDurations.count ? blockDurations[currentBlockIndex] : 0
            let activeDur = TTSSubtitlePacingEngine.effectiveDuration(
                decodedDuration: streamingPlayer.decodedDuration,
                estimatedDuration: estimatedDur,
                isStreaming: streamingPlayer.isStreaming
            )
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
        guard !spokenBlocks.isEmpty else { return }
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
        if targetIndex == currentBlockIndex,
           !isPlayingRemoteStream,
           !streamingPlayer.isStreaming,
           let buffered = streamingBlockAudioData ?? (streamingPlayer.accumulatedData.count > 256 ? streamingPlayer.accumulatedData : nil),
           streamingPlayer.decodedDuration > 0.1 {
            let blockStart = cumulativeDuration(before: currentBlockIndex)
            let offsetInBlock = min(max(targetTime - blockStart, 0), max(streamingPlayer.decodedDuration - 0.05, 0))
            let wasPlaying = isPlaying
            let seekBlockIdx = currentBlockIndex
            currentSpokenHighWaterLength = 0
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
                syncCloudSubtitleProgress(allowBackward: true)
            } else {
                isPlaying = true
                startCloudWordTimer(allowBackwardInitialSync: true)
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
        switch audioMode {
        case .original:
            return block.plainText
        case .translated:
            if let liveTranslated = LiveTranslationCache.shared.committedTranslatedText(for: block, targetLanguage: targetLanguage),
               !liveTranslated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return liveTranslated
            }
            return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        }
    }

    // MARK: - Private Speech & Media Session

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
        playbackErrorMessage = nil

        let playerItem = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: playerItem)
        player.automaticallyWaitsToMinimizeStalling = true

        remoteStreamPlayer = player
        isPlayingRemoteStream = true
        isOfflinePreviewFallback = false
        isBuffering = true
        activeSpokenRange = nil
        totalSeconds = max(1, Double(max(1, item.estimatedMinutes) * 60))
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
                Self.logger.error("Remote audio stream failed to play to end: \(rawMessage, privacy: .public)")
                self.playbackErrorMessage = Self.friendlyStreamErrorMessage(for: rawError)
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
                return "You appear to be offline. Check your connection and tap to retry."
            case .timedOut:
                return "Audio stream timed out. Check your connection and tap to retry."
            default:
                break
            }
        }
        return "Unable to stream audio. Check your connection and tap to retry."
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
                transcriptGenerationError = .authRequired("Please sign in to transcribe audio.")
                return
            }
            bearerToken = token
        } catch {
            transcriptGenerationError = .authRequired("Please sign in to transcribe audio.")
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
                if self.activeItem?.id == targetItemID {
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
                transcriptGenerationError = .retryable("No speech was detected in this audio. Please try again.")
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
                transcriptGenerationError = .authRequired("Your session expired. Please sign in to transcribe audio.")
            case .audioTooLong:
                transcriptGenerationError = .retryable("This recording exceeds the 60-minute single-file transcription limit.")
            case .requestTooLarge:
                transcriptGenerationError = .retryable("This audio file exceeds the 60 MB transcription size limit.")
            case .invalidAudio:
                transcriptGenerationError = .retryable("This audio format isn't supported for transcription.")
            case .emptyTranscript:
                transcriptGenerationError = .retryable("No speech was detected in this audio. Please try again.")
            case .networkFailed:
                transcriptGenerationError = .retryable("Couldn't transcribe this audio. Check your connection and try again.")
            case .serverError(_, let message):
                transcriptGenerationError = .retryable(
                    (message?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "Couldn't transcribe this audio. Please try again."
                )
            }
        }
    }

    private func applyGeneratedTranscript(
        segments: [TranscriptSegment],
        metadata: TranscriptMetadata,
        for itemID: String
    ) {
        if let store = ReaderPodAppStore.current,
           let idx = store.items.firstIndex(where: { $0.id == itemID }),
           TranscriptReusePolicy.shouldPreserveExistingTranscript(
               existingSegmentCount: store.items[idx].transcriptSegments.count
           ) {
            return
        }
        if activeItem?.id == itemID {
            activeItem?.transcriptSegments = segments
            activeItem?.transcriptMetadata = metadata
            syncActiveTranscriptLocator(forElapsedSeconds: elapsedSeconds)
        }
        if let store = ReaderPodAppStore.current,
           let idx = store.items.firstIndex(where: { $0.id == itemID }) {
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

    private func activeVoiceRateKey(
        voice: TTSVoiceOption? = nil,
        languageCode: String? = nil
    ) -> TTSVoiceRateKey {
        let resolvedLang = languageCode ?? activeSpokenLanguageCode
        let resolvedVoice = voice ?? TTSVoiceCatalog.voice(named: selectedVoiceName)
        return TTSVoiceRateKey(voiceID: resolvedVoice.id, languageCode: resolvedLang)
    }

    private func recalculateDurations() {
        let voiceKey = activeVoiceRateKey()
        lockedBlockDurationIndices.removeAll()
        blockDurations = spokenBlocks.map { block in
            let text = textToSpeak(for: block)
            return subtitleCalibrator.estimatedDuration(forText: text, voiceKey: voiceKey)
        }
        totalSeconds = max(1, blockDurations.reduce(0, +))
    }

    private func applyObservedBlockDuration(
        _ actualDuration: TimeInterval,
        forBlockIndex blockIdx: Int,
        text: String,
        voice: TTSVoiceOption,
        language: String
    ) {
        guard actualDuration.isFinite, actualDuration > 0.05 else { return }
        let blocks = spokenBlocks
        if blockDurations.count != blocks.count {
            recalculateDurations()
        }
        guard blockIdx >= 0, blockIdx < blockDurations.count else { return }

        let voiceKey = activeVoiceRateKey(voice: voice, languageCode: language)
        let timeline = (blockIdx == currentBlockIndex && text == currentSpokenText)
            ? currentSpokenTimeline
            : SpokenTextTimeline(text: text)

        let wasAlreadyLocked = lockedBlockDurationIndices.contains(blockIdx)
        if !wasAlreadyLocked {
            subtitleCalibrator.recordObservation(
                timeline: timeline,
                actualDuration: actualDuration,
                voiceKey: voiceKey
            )
            lockedBlockDurationIndices.insert(blockIdx)
        }

        blockDurations[blockIdx] = actualDuration

        // Rescale remaining unplayed/unlocked blocks using the newly calibrated voice cadence
        // so both upcoming streaming estimates and total remaining time lock onto the real voice speed.
        let nextIndex = blockIdx + 1
        if !wasAlreadyLocked, nextIndex < blocks.count {
            for futureIdx in nextIndex..<min(blocks.count, blockDurations.count) {
                guard !lockedBlockDurationIndices.contains(futureIdx) else { continue }
                let futureText = textToSpeak(for: blocks[futureIdx])
                blockDurations[futureIdx] = subtitleCalibrator.estimatedDuration(
                    forText: futureText,
                    voiceKey: voiceKey
                )
            }
        }

        totalSeconds = max(1, blockDurations.reduce(0, +))
        let blockStart = cumulativeDuration(before: currentBlockIndex)
        elapsedSeconds = min(totalSeconds, blockStart + streamingPlayer.currentTime)
        updateNowPlayingInfo()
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

    private func speakCurrentBlock() {
        guard currentBlockIndex < spokenBlocks.count else {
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

        let text = textToSpeak(for: block)
        currentSpokenText = text
        currentSpokenTimeline = SpokenTextTimeline(text: text)
        currentSpokenHighWaterLength = 0
        isPlaying = true
        updateNowPlayingInfo()

        let activeLang = activeSpokenLanguageCode
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        ensureSelectedVoiceSupports(languageCode: activeLang)
        let selectedVoice = resolvedCloudVoice(for: text)
        currentBlockVoiceKey = activeVoiceRateKey(voice: selectedVoice, languageCode: activeLang)
        let cacheKey = "\(blockIdx)::\(selectedVoice.id)"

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
                guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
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
        isBuffering = false
        configureAudioSession()
        streamingBlockAudioData = mp3Data
        streamingPlayer.playData(
            mp3Data,
            rate: playbackRate,
            startOffset: 0,
            onComplete: { [weak self] completedData, actualDuration in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                self.applyObservedBlockDuration(
                    actualDuration,
                    forBlockIndex: blockIdx,
                    text: text,
                    voice: voice,
                    language: language
                )
                self.streamingBlockAudioData = completedData
                self.stopCloudWordTimer()
                self.advanceAfterBlockFinished()
            },
            onError: { [weak self] error in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                Self.logger.warning("Buffered block decode failed for voice \(voice.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                self.startStreamingBlock(text: text, blockIdx: blockIdx, voice: voice, language: language, attempt: 1)
            }
        )
        if streamingPlayer.isPlaying {
            streamingBlockHasStarted = true
            applyObservedBlockDuration(
                streamingPlayer.decodedDuration,
                forBlockIndex: blockIdx,
                text: text,
                voice: voice,
                language: language
            )
            startCloudWordTimer()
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
        isBuffering = true
        configureAudioSession()

        let original = buildCloudTTSRequest(text: text, voice: voice, language: language)
        activeSynthTask = Task { @MainActor [weak self] in
            guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
            do {
                let (request, lease) = try await LiveServicesManager.signedProductRequest(original, purpose: .synthesis)
                guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                self.playAuthorizedSpeech(request: request, lease: lease,
                                          text: text, blockIdx: blockIdx, voice: voice, language: language, attempt: attempt)
            } catch {
                guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                self.isBuffering = false
                self.isPlaying = false
                self.playbackErrorMessage = "Unable to verify your session. Sign in and try again."
                self.updateNowPlayingInfo()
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
                self.playbackErrorMessage = nil
                self.startCloudWordTimer()
                self.updateNowPlayingInfo()
                // Prefetch only the next single paragraph AFTER active playback begins, so
                // lookahead never competes for upstream concurrency or first-byte latency.
                self.prefetchUpcomingBlocks(startingAfter: blockIdx, voice: voice, language: language)
            },
            onDecodedDurationFinalized: { [weak self] actualDuration in
                guard let self, self.currentBlockIndex == blockIdx else { return }
                self.applyObservedBlockDuration(
                    actualDuration,
                    forBlockIndex: blockIdx,
                    text: text,
                    voice: voice,
                    language: language
                )
                if self.isPlaying {
                    self.syncCloudSubtitleProgress()
                }
            },
            onComplete: { [weak self] completedData, actualDuration in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                self.applyObservedBlockDuration(
                    actualDuration,
                    forBlockIndex: blockIdx,
                    text: text,
                    voice: voice,
                    language: language
                )
                self.streamingBlockAudioData = completedData
                self.stopCloudWordTimer()
                self.advanceAfterBlockFinished()
            },
            onError: { [weak self] error in
                guard let self, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
                Self.logger.warning(
                    "Streaming Cloud TTS failed (attempt \(attempt)) for voice \(voice.id, privacy: .public): \(String(describing: error), privacy: .public)"
                )
                LiveServicesManager.track("tts_synthesis_failed", properties: [
                    "voice_id": voice.id,
                    "provider": voice.provider.rawValue,
                    "attempt": attempt,
                    "char_count": text.count,
                    "error_category": ReliabilityErrorCategory.classify(error).rawValue
                ])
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

    private func prefetchUpcomingBlocks(startingAfter blockIdx: Int, voice: TTSVoiceOption, language: String) {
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
        let key = "\(targetIdx)::\(voice.id)"
        if prefetchedAudioCache[key] != nil || prefetchedAudioTasks[key] != nil {
            return
        }
        let nextText = textToSpeak(for: spokenBlocks[targetIdx])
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
        let request = buildCloudTTSRequest(text: text, voice: voice, language: language)
        do {
            let (data, response) = try await LiveServicesManager.dataForProductRead(request, purpose: .synthesis)
            guard let http = response as? HTTPURLResponse else {
                Self.logger.warning("Cloud TTS invalid HTTP response for voice \(voice.id, privacy: .public)")
                return nil
            }
            if let rejectedReason = Self.validateCloudTTSHeaders(http, requestedVoice: voice) {
                Self.logger.warning("\(rejectedReason, privacy: .public)")
                return nil
            }
            guard (200...299).contains(http.statusCode), data.count > 256 else {
                Self.logger.warning(
                    "Cloud TTS prefetch failed for voice \(voice.id, privacy: .public): status=\(http.statusCode), bytes=\(data.count)"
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
                "Cloud TTS prefetch error for voice \(voice.id, privacy: .public): \(String(describing: error), privacy: .public)"
            )
            return nil
        }
    }

    private func syncCloudSubtitleProgress(allowBackward: Bool = false) {
        let currentPos = streamingPlayer.currentTime
        let estimatedDur: TimeInterval
        if currentBlockIndex < blockDurations.count {
            estimatedDur = blockDurations[currentBlockIndex]
        } else if let voiceKey = currentBlockVoiceKey {
            estimatedDur = subtitleCalibrator.estimatedDuration(
                for: currentSpokenTimeline,
                voiceKey: voiceKey
            )
        } else {
            estimatedDur = TTSSubtitlePacingEngine.defaultEstimatedDuration(for: currentSpokenTimeline)
        }

        let effectiveDuration = TTSSubtitlePacingEngine.effectiveDuration(
            decodedDuration: streamingPlayer.decodedDuration,
            estimatedDuration: estimatedDur,
            isStreaming: streamingPlayer.isStreaming
        )

        if let computedRange = TTSSubtitlePacingEngine.spokenRange(
            at: currentPos,
            effectiveDuration: effectiveDuration,
            timeline: currentSpokenTimeline
        ) {
            let targetLength: Int
            if allowBackward {
                targetLength = computedRange.length
            } else {
                targetLength = max(currentSpokenHighWaterLength, computedRange.length)
            }
            currentSpokenHighWaterLength = targetLength
            let resolvedRange = NSRange(location: 0, length: targetLength)
            if activeSpokenRange != resolvedRange {
                activeSpokenRange = resolvedRange
            }
        }

        let blockStart = cumulativeDuration(before: currentBlockIndex)
        let nextElapsed = min(totalSeconds, blockStart + currentPos)
        if allowBackward || abs(elapsedSeconds - nextElapsed) >= 0.10 {
            elapsedSeconds = nextElapsed
        }
    }

    private func startCloudWordTimer(allowBackwardInitialSync: Bool = false) {
        stopCloudWordTimer()
        syncCloudSubtitleProgress(allowBackward: allowBackwardInitialSync)
        cloudWordTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(50))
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
                self.syncCloudSubtitleProgress()
            }
        }
    }

    private func stopCloudWordTimer() {
        cloudWordTask?.cancel()
        cloudWordTask = nil
    }

    private func advanceAfterBlockFinished() {
        activeSpokenRange = nil
        currentSpokenHighWaterLength = 0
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
        } else if currentVoice.displayName != selectedVoiceName {
            selectedVoiceName = currentVoice.displayName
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
        let allowFrontier = ReaderPodAppStore.current?.hasFrontierTTSAccess ?? false
        if baseVoice.supports(languageCode: articleLang) {
            if baseVoice.provider.tier == .premium && !allowFrontier {
                let standardFallback = TTSVoiceCatalog.defaultStandardVoice(forLanguageCode: articleLang)
                selectedVoiceName = standardFallback.displayName
                return standardFallback
            }
            if selectedVoiceName != baseVoice.displayName {
                selectedVoiceName = baseVoice.displayName
            }
            return baseVoice
        }
        let targetLang = detectedLanguageCode(for: text) ?? articleLang
        let fallback = allowFrontier
            ? TTSVoiceCatalog.defaultVoice(forLanguageCode: targetLang)
            : TTSVoiceCatalog.defaultStandardVoice(forLanguageCode: targetLang)
        if selectedVoiceName != fallback.displayName {
            selectedVoiceName = fallback.displayName
        }
        return fallback
    }

    public func applyAudioSessionPreferences() {
        configureAudioSession()
    }

    private func configureAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = enhanceDialogue ? .spokenAudio : .default
        do {
            try session.setCategory(.playback, mode: mode, options: [])
            try session.setActive(true)
        } catch {
            Self.logger.error("Failed to configure audio session: \(error.localizedDescription, privacy: .public)")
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

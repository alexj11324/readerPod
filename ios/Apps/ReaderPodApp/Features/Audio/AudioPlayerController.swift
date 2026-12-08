import AVFoundation
import Foundation
import MediaPlayer
import NaturalLanguage
import os
import OSLog
import ReaderPodCore
import SwiftUI

// MARK: - 004 Audio Player Controller (Original/Translated TTS + AVSpeechSynthesizer Fallback)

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
    public var targetLanguage: SupportedLanguage = .zhHans
    public var isPlaying: Bool = false
    public var isBuffering: Bool = false
    public var isPlayingRemoteStream: Bool = false
    public var playbackRate: Double = 1.0 {
        didSet {
            let clamped = min(max(playbackRate, 0.5), 3.0)
            if clamped != playbackRate {
                playbackRate = clamped
                return
            }
            if let streamPlayer = remoteStreamPlayer, isPlaying {
                streamPlayer.rate = Float(clamped)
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

    public static let availableRates: [Double] = [0.5, 0.8, 1.0, 1.2, 1.3, 1.5, 1.8, 2.0, 2.5, 3.0]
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

    private let synthesizer = AVSpeechSynthesizer()
    private var activeUtteranceID: ObjectIdentifier?
    private var cloudAudioPlayer: AVAudioPlayer?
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
    private var previewAudioPlayer: AVAudioPlayer?
    private var previewSynthTask: Task<Void, Never>?
    private var previewAudioCache: [String: Data] = [:]
    private var activeSynthTask: Task<Void, Never>?
    private var prefetchedAudioTasks: [String: Task<Data?, Never>] = [:]
    private var prefetchedAudioCache: [String: Data] = [:]
    private var cloudWordTask: Task<Void, Never>?
    private var currentSpokenText: String = ""
    private var progressTask: Task<Void, Never>?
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
            if savedRate >= 0.5 && savedRate <= 3.0 {
                self.playbackRate = savedRate
            }
        }
        syncVoiceFromUserDefaults(forLanguageCode: "en", force: true)
        synthesizer.delegate = self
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
            return url
        }
        return nil
    }

    public var spokenBlocks: [ContentBlock] {
        guard let item = activeItem else { return [] }
        return ArticleEditorialMetadata.enrichedBlocks(for: item)
            .filter { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    public func startListening(
        item: LibraryItemViewModel,
        mode: AudioTrackMode? = nil,
        targetLanguage: SupportedLanguage = .zhHans,
        startingAtLocatorID: String? = nil
    ) {
        self.targetLanguage = targetLanguage
        if let mode {
            self.audioMode = mode
        }
        let isSameItem = activeItem?.id == item.id
        if !isSameItem {
            cancelAllPrefetches()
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
        let activeLang = activeSpokenLanguageCode
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        ensureSelectedVoiceSupports(languageCode: activeLang)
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
            } else if let player = cloudAudioPlayer, !player.isPlaying, player.currentTime > 0, player.currentTime < player.duration {
                player.rate = Float(playbackRate)
                player.play()
                isPlaying = true
                startCloudWordTimer()
                updateNowPlayingInfo()
            } else if synthesizer.isPaused {
                synthesizer.continueSpeaking()
                isPlaying = true
                startProgressTimer()
                updateNowPlayingInfo()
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
        if let player = cloudAudioPlayer, player.isPlaying {
            player.pause()
        }
        stopCloudWordTimer()
        if synthesizer.isSpeaking {
            synthesizer.pauseSpeaking(at: .word)
        }
        isPlaying = false
        stopProgressTimer()
        updateNowPlayingInfo()
    }

    public func stop() {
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
    /// Returns the translated target language when in translated mode, otherwise detects the original article language.
    public var activeSpokenLanguageCode: String {
        if audioMode == .translated {
            return TTSVoiceCatalog.normalizedLanguageCode(targetLanguage.rawValue)
        }
        if let item = activeItem {
            let firstText = item.blocks
                .first(where: { $0.blockType != "image" && $0.blockType != "video" && !$0.plainText.isEmpty })?
                .plainText ?? ""
            let sample = "\(item.title) \(firstText)"
            if let detected = detectedLanguageCode(for: sample) {
                return TTSVoiceCatalog.normalizedLanguageCode(detected)
            }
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
        previewAudioPlayer?.stop()
        previewAudioPlayer = nil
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
        selectedVoiceName = voice.displayName
        let activeLang = activeSpokenLanguageCode
        TTSVoiceCatalog.setDefaultVoice(voice, forLanguageCode: activeLang)
        UserDefaults.standard.set(voice.displayName, forKey: Self.voicePreferenceDefaultsKey)
        lastAppliedVoicePreference = voice.displayName
        // Always discard any stale old-voice player/utterance/prefetch even when paused,
        // so both immediate switch and subsequent Resume use the newly selected voice.
        cancelAllPrefetches()
        if !isPlayingRemoteStream {
            stopLocalAndCloudTTS()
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
            let audioData: Data?
            if let cached = self.previewAudioCache[voice.id] {
                audioData = cached
            } else if let fetched = await self.fetchCloudTTSAudio(text: sampleText, voice: voice) {
                self.previewAudioCache[voice.id] = fetched
                audioData = fetched
            } else {
                audioData = nil
            }
            guard !Task.isCancelled, self.previewState == .loading(voice.id) else { return }
            if let audioData, let player = try? AVAudioPlayer(data: audioData) {
                self.configureAudioSession()
                self.previewAudioPlayer = player
                if player.play() {
                    self.previewState = .playing(voice.id)
                    try? await Task.sleep(for: .seconds(player.duration + 0.2))
                    if !Task.isCancelled, self.previewState == .playing(voice.id) {
                        self.previewAudioPlayer = nil
                        self.previewState = .idle
                    }
                } else {
                    self.previewAudioPlayer = nil
                    self.previewState = .failed(
                        voice.id,
                        "Unable to play preview for \(voice.displayName). Please try again."
                    )
                }
            } else if !Task.isCancelled, self.previewState == .loading(voice.id) {
                self.previewState = .failed(
                    voice.id,
                    "Unable to load preview for \(voice.displayName). Check your connection and try again."
                )
            }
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
        stopLocalAndCloudTTS()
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
        let clamped = min(max(newRate, 0.5), 3.0)
        playbackRate = clamped
        UserDefaults.standard.set(clamped, forKey: Self.playbackRateDefaultsKey)
        if let streamPlayer = remoteStreamPlayer {
            if isPlaying {
                streamPlayer.rate = Float(playbackRate)
            }
            updateNowPlayingInfo()
            return
        }
        if let player = cloudAudioPlayer {
            player.enableRate = true
            player.rate = Float(playbackRate)
            updateNowPlayingInfo()
            return
        }
        if isPlaying, !isPlayingRemoteStream {
            stopLocalAndCloudTTS()
            speakCurrentBlock()
        } else {
            if synthesizer.isPaused || synthesizer.isSpeaking {
                stopLocalAndCloudTTS()
            }
            updateNowPlayingInfo()
        }
    }

    public func seekToLocator(_ locatorID: String) {
        if remoteStreamPlayer != nil {
            if let segment = activeItem?.transcriptSegments.first(where: { $0.locatorID == locatorID }) {
                activeLocatorID = locatorID
                seek(to: Double(max(0, segment.startMS)) / 1000.0)
            }
            return
        }
        guard let idx = spokenBlocks.firstIndex(where: { $0.locatorID == locatorID }) else { return }
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS()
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
        if remoteStreamPlayer != nil {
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
            if let player = cloudAudioPlayer, player.currentTime + delta < player.duration - 0.5 {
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
        if let streamPlayer = remoteStreamPlayer {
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
           let player = cloudAudioPlayer,
           !isPlayingRemoteStream {
            let blockStart = cumulativeDuration(before: currentBlockIndex)
            let offsetInBlock = min(max(targetTime - blockStart, 0), max(player.duration - 0.05, 0))
            player.currentTime = offsetInBlock
            elapsedSeconds = blockStart + offsetInBlock
            updateNowPlayingInfo()
            return
        }
        let wasPlaying = isPlaying
        stopLocalAndCloudTTS()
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
            if let liveTranslated = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage),
               !liveTranslated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return liveTranslated
            }
            return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        }
    }

    // MARK: - Private Speech & Media Session

    private func stopLocalAndCloudTTS() {
        activeSynthTask?.cancel()
        activeSynthTask = nil
        isBuffering = false
        cloudAudioPlayer?.delegate = nil
        cloudAudioPlayer?.stop()
        cloudAudioPlayer = nil
        stopCloudWordTimer()
        stopProgressTimer()
        activeUtteranceID = nil
        synthesizer.stopSpeaking(at: .immediate)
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
            let message = observedItem.error?.localizedDescription ?? "Unable to play audio stream."
            Task { @MainActor in
                guard let self, self.remoteStreamPlayer === player else { return }
                Self.logger.error("Remote audio stream failed: \(message, privacy: .public)")
                self.playbackErrorMessage = message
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
                let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                    ?? "Audio stream failed before completion."
                Self.logger.error("Remote audio stream failed to play to end: \(message, privacy: .public)")
                self.playbackErrorMessage = message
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

    private static let noveltyVoiceNameTokens: [String] = [
        "albert", "bad news", "bahh", "bells", "boing", "bubbles", "cellos",
        "deranged", "good news", "hysterical", "jester", "junior", "kathy",
        "organ", "princess", "ralph", "superstar", "trinoids", "whisper",
        "wobble", "zarvox", "fred", "eloquence", "eddy", "flo", "grandma",
        "grandpa", "reed", "rocko", "sandy", "shelley"
    ]

    private func resolvedVoiceAndPitch(for localeID: String) -> (AVSpeechSynthesisVoice?, Float) {
        let langPrefix = String(localeID.prefix(2)).lowercased()
        let naturalVoices = AVSpeechSynthesisVoice.speechVoices().filter { voice in
            if voice.voiceTraits.contains(.isNoveltyVoice) { return false }
            let lowerName = voice.name.lowercased()
            let lowerID = voice.identifier.lowercased()
            if lowerID.contains("eloquence") || lowerID.contains("speech.synthesis.voice") {
                return false
            }
            return !Self.noveltyVoiceNameTokens.contains(where: { lowerName.contains($0) || lowerID.contains($0) })
        }

        let exactMatches = naturalVoices.filter {
            $0.language.caseInsensitiveCompare(localeID) == .orderedSame
        }
        let prefixMatches = naturalVoices.filter {
            $0.language.lowercased().hasPrefix(langPrefix)
        }
        let sortedCandidates = (!exactMatches.isEmpty ? exactMatches : prefixMatches).sorted { lhs, rhs in
            if lhs.quality != rhs.quality {
                return lhs.quality.rawValue > rhs.quality.rawValue
            }
            return lhs.name < rhs.name
        }

        let voiceIndex = Self.availableVoices.firstIndex(of: selectedVoiceName) ?? 0
        if sortedCandidates.count > 1 {
            return (sortedCandidates[voiceIndex % sortedCandidates.count], 1.0)
        }
        let subtlePitchVariants: [Float] = [1.0, 1.04, 0.96, 1.02]
        let voice = sortedCandidates.first ?? AVSpeechSynthesisVoice(language: localeID)
        return (voice, subtlePitchVariants[voiceIndex % subtlePitchVariants.count])
    }

    private func speakCurrentBlock() {
        guard currentBlockIndex < spokenBlocks.count else {
            isPlaying = false
            stopProgressTimer()
            return
        }
        stopLocalAndCloudTTS()

        let block = spokenBlocks[currentBlockIndex]
        let blockIdx = currentBlockIndex
        activeLocatorID = block.locatorID
        activeSpokenRange = nil
        elapsedSeconds = cumulativeDuration(before: blockIdx)

        let text = textToSpeak(for: block)
        currentSpokenText = text
        isPlaying = true
        updateNowPlayingInfo()

        let activeLang = activeSpokenLanguageCode
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        ensureSelectedVoiceSupports(languageCode: activeLang)
        let selectedVoice = resolvedCloudVoice(for: text)
        let cacheKey = "\(blockIdx)::\(selectedVoice.id)"

        // Immediately start 2-block lookahead prefetch in parallel so Block N+1 & N+2 are ready before Block N finishes.
        prefetchUpcomingBlocks(startingAfter: blockIdx, voice: selectedVoice)

        let cachedData = prefetchedAudioCache.removeValue(forKey: cacheKey)
        let inFlightTask = prefetchedAudioTasks.removeValue(forKey: cacheKey)

        if cachedData == nil {
            isBuffering = true
        }

        activeSynthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let mp3Data: Data?
            if let cachedData {
                mp3Data = cachedData
            } else if let inFlightTask {
                mp3Data = await inFlightTask.value
            } else {
                mp3Data = await self.fetchCloudTTSAudio(text: text, voice: selectedVoice)
            }
            if !Task.isCancelled, self.currentBlockIndex == blockIdx {
                self.isBuffering = false
            }
            if let mp3Data,
               !Task.isCancelled,
               self.isPlaying,
               self.currentBlockIndex == blockIdx {
                do {
                    self.configureAudioSession()
                    let player = try AVAudioPlayer(data: mp3Data)
                    player.delegate = self
                    player.enableRate = true
                    player.rate = Float(self.playbackRate)
                    player.prepareToPlay()
                    self.cloudAudioPlayer = player
                    self.isOfflinePreviewFallback = false
                    if blockIdx < self.blockDurations.count, player.duration > 0.5 {
                        self.blockDurations[blockIdx] = player.duration
                        self.totalSeconds = max(1, self.blockDurations.reduce(0, +))
                    }
                    player.play()
                    self.startCloudWordTimer()
                    self.updateNowPlayingInfo()
                    self.prefetchUpcomingBlocks(startingAfter: blockIdx, voice: selectedVoice)
                    return
                } catch {
                    // Fall through to clean human offline fallback below
                }
            }
            guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
            self.speakWithLocalFallback(text: text)
        }
    }

    private func cancelAllPrefetches() {
        for task in prefetchedAudioTasks.values {
            task.cancel()
        }
        prefetchedAudioTasks.removeAll()
        prefetchedAudioCache.removeAll()
    }

    private func prefetchUpcomingBlocks(startingAfter blockIdx: Int, voice: TTSVoiceOption) {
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

        // Look ahead 2 blocks concurrently so rapid short paragraphs transition with zero spinner gap.
        for offset in 1...2 {
            let targetIdx = blockIdx + offset
            guard targetIdx < spokenBlocks.count else { continue }
            let key = "\(targetIdx)::\(voice.id)"
            if prefetchedAudioCache[key] != nil || prefetchedAudioTasks[key] != nil {
                continue
            }
            let nextText = textToSpeak(for: spokenBlocks[targetIdx])
            let task = Task<Data?, Never> { @MainActor [weak self] in
                guard let self else { return nil }
                let data = await self.fetchCloudTTSAudio(text: nextText, voice: voice)
                if let data, !Task.isCancelled {
                    self.prefetchedAudioCache[key] = data
                }
                self.prefetchedAudioTasks.removeValue(forKey: key)
                return data
            }
            prefetchedAudioTasks[key] = task
        }
    }

    private func fetchCloudTTSAudio(text: String, voice: TTSVoiceOption) async -> Data? {
        let url = LiveServicesManager.apiBaseURL.appendingPathComponent("reader-audio/audio/synthesize")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 25
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: String] = [
            "text": String(text.prefix(3800)),
            "provider": voice.provider.rawValue,
            "voice_id": voice.providerVoiceID
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  data.count > 256 else {
                return nil
            }
            return data
        } catch {
            return nil
        }
    }

    private func speakWithLocalFallback(text: String) {
        isOfflinePreviewFallback = true
        let utterance = AVSpeechUtterance(string: text)
        let localeID = resolvedSpeechLocale(for: text)
        let (voice, pitch) = resolvedVoiceAndPitch(for: localeID)
        utterance.voice = voice
        utterance.pitchMultiplier = pitch

        // Map 0.5x–3.0x piecewise across [min, default, max] so 2.0x–3.0x remain distinct.
        let minRate = Double(AVSpeechUtteranceMinimumSpeechRate)
        let defaultRate = Double(AVSpeechUtteranceDefaultSpeechRate)
        let maxRate = Double(AVSpeechUtteranceMaximumSpeechRate)
        let mappedDouble: Double
        if playbackRate <= 1.0 {
            let t = max(0, min(1, (playbackRate - 0.5) / 0.5))
            mappedDouble = minRate + t * (defaultRate - minRate)
        } else {
            let t = max(0, min(1, (playbackRate - 1.0) / 2.0))
            mappedDouble = defaultRate + t * (maxRate - defaultRate)
        }
        utterance.rate = Float(min(max(mappedDouble, minRate), maxRate))

        configureAudioSession()
        activeUtteranceID = ObjectIdentifier(utterance)
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
        startProgressTimer()
        updateNowPlayingInfo()
    }

    private func startCloudWordTimer() {
        stopCloudWordTimer()
        cloudWordTask = Task { @MainActor [weak self] in
            var hasProgressed = false
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(120))
                } catch {
                    break
                }
                guard let self, let player = self.cloudAudioPlayer, player.duration > 0 else {
                    continue
                }
                // Bulletproof end-of-block watchdog: if AVAudioPlayer finished its buffer without firing
                // audioPlayerDidFinishPlaying (known iOS quirk with enableRate + in-memory Data), advance cleanly.
                // Guard against transient suspensions so an unread paragraph is never skipped.
                if !player.isPlaying {
                    let reachedEnd = player.currentTime >= max(0, player.duration - 0.35)
                        || (hasProgressed && player.currentTime == 0)
                    if self.isPlaying && reachedEnd {
                        self.stopCloudWordTimer()
                        self.advanceAfterBlockFinished()
                        break
                    }
                    continue
                }
                if player.currentTime > 0.05 {
                    hasProgressed = true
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
                let fraction = min(1.0, max(0.0, player.currentTime / player.duration))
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
                    self.activeSpokenRange = NSRange(location: 0, length: max(1, wordEndOffset))
                }
                let blockStart = self.cumulativeDuration(before: self.currentBlockIndex)
                self.elapsedSeconds = min(self.totalSeconds, blockStart + player.currentTime)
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
            elapsedSeconds = totalSeconds
            stopCloudWordTimer()
            stopProgressTimer()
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

    private func resolvedSpeechLocale(for text: String) -> String {
        if let detected = detectedLanguageCode(for: text) {
            switch detected {
            case "zh-Hans": return "zh-CN"
            case "ja": return "ja-JP"
            case "ko": return "ko-KR"
            case "es": return "es-ES"
            case "fr": return "fr-FR"
            default: return "en-US"
            }
        }
        return audioMode == .translated ? targetLanguage.speechLocaleIdentifier : "en-US"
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
        let doubleAction = UserDefaults.standard.string(forKey: Self.headphoneDoubleDefaultsKey) ?? "Highlight text"
        let tripleAction = UserDefaults.standard.string(forKey: Self.headphoneTripleDefaultsKey) ?? "Jump back"

        center.skipForwardCommand.preferredIntervals = [30]
        center.skipBackwardCommand.preferredIntervals = [15]
        center.nextTrackCommand.isEnabled = (doubleAction != "None")
        center.previousTrackCommand.isEnabled = (tripleAction != "None")
    }

    private func performHeadphoneGestureAction(_ action: String) {
        switch action {
        case "Jump back":
            skip(seconds: -15)
        case "Jump forward":
            skip(seconds: 30)
        case "Play / Pause":
            togglePlayPause()
        case "Highlight text":
            if let locatorID = activeLocatorID {
                NotificationCenter.default.post(
                    name: Notification.Name("readerpod.audio.highlightActivePassage"),
                    object: nil,
                    userInfo: ["locatorID": locatorID]
                )
            }
        default:
            break
        }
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
            let action = UserDefaults.standard.string(forKey: Self.headphoneDoubleDefaultsKey) ?? "Highlight text"
            Task { @MainActor in self?.performHeadphoneGestureAction(action) }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            let action = UserDefaults.standard.string(forKey: Self.headphoneTripleDefaultsKey) ?? "Jump back"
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

    private func startProgressTimer() {
        stopProgressTimer()
        guard cloudAudioPlayer == nil else { return }
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    break
                }
                guard let self, self.isPlaying, self.cloudAudioPlayer == nil else {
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
                self.elapsedSeconds = min(self.totalSeconds, self.elapsedSeconds + 0.5 * self.playbackRate)
            }
        }
    }

    private func stopProgressTimer() {
        progressTask?.cancel()
        progressTask = nil
    }
}

extension AudioPlayerController: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let totalLength = max(1, utterance.speechString.utf16.count)
        Task { @MainActor in
            guard self.isPlaying else { return }
            self.activeSpokenRange = characterRange
            if self.currentBlockIndex < self.blockDurations.count {
                let blockStart = self.cumulativeDuration(before: self.currentBlockIndex)
                let blockDur = self.blockDurations[self.currentBlockIndex]
                let fraction = min(1.0, max(0.0, Double(characterRange.location) / Double(totalLength)))
                self.elapsedSeconds = min(self.totalSeconds, blockStart + blockDur * fraction)
            }
        }
    }

    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        let finishedID = ObjectIdentifier(utterance)
        Task { @MainActor in
            guard self.isPlaying, self.activeUtteranceID == finishedID else { return }
            self.activeUtteranceID = nil
            self.advanceAfterBlockFinished()
        }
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



extension AudioPlayerController: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedPlayerID = ObjectIdentifier(player)
        Task { @MainActor in
            guard self.isPlaying,
                  let activePlayer = self.cloudAudioPlayer,
                  ObjectIdentifier(activePlayer) == finishedPlayerID else { return }
            self.stopCloudWordTimer()
            self.advanceAfterBlockFinished()
        }
    }
}

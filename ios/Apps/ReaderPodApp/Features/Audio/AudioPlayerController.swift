import AVFoundation
import Foundation
import MediaPlayer
import NaturalLanguage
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
        case .endOfSection: return "Sec"
        case .endOfArticle: return "End"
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
    public var targetLanguage: SupportedLanguage = .zhHans
    public var isPlaying: Bool = false
    public var playbackRate: Double = 1.0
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
    public var isOfflinePreviewFallback: Bool = true
    public var isExpandedPlayerPresented: Bool = false
    public var selectedVoiceName: String = TTSVoiceCatalog.defaultVoice(forLanguageCode: "en").displayName
    public var previewingVoiceID: String? = nil
    public var sleepTimerMinutes: Int? = nil
    public var sleepTimerOption: SleepTimerOption = .off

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
        let mins = max(1, Int(ceil(remainingSeconds / 60.0)))
        return "\(mins) min left"
    }

    private static let enhanceDialogueDefaultsKey = "readerpod.audio.enhanceDialogue"
    private static let voicePreferenceDefaultsKey = "readerpod.audio.voice"
    private static let ttsAutoDetectDefaultsKey = "readerpod.customize.ttsAutoDetect"
    private static let headphoneDoubleDefaultsKey = "readerpod.customize.headphoneDouble"
    private static let headphoneTripleDefaultsKey = "readerpod.customize.headphoneTriple"

    private let synthesizer = AVSpeechSynthesizer()
    private var cloudAudioPlayer: AVAudioPlayer?
    private var previewAudioPlayer: AVAudioPlayer?
    private var previewAudioCache: [String: Data] = [:]
    private var activeSynthTask: Task<Void, Never>?
    private var cloudWordTimer: Timer?
    private var currentSpokenText: String = ""
    private var progressTimer: Timer?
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
        syncVoiceFromUserDefaults(forLanguageCode: "en", force: true)
        synthesizer.delegate = self
        configureRemoteCommands()
        refreshRemoteCommandPreferences()
    }

    public var hasActiveSession: Bool {
        activeItem != nil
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
        activeItem = item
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
        let activeLang = audioMode == .translated ? targetLanguage.rawValue : "en"
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        refreshRemoteCommandPreferences()
        configureAudioSession()
        speakCurrentBlock()
    }

    public func togglePlayPause() {
        guard activeItem != nil else { return }
        if isPlaying {
            pause()
        } else {
            if let player = cloudAudioPlayer, !player.isPlaying, player.currentTime > 0, player.currentTime < player.duration {
                player.rate = Float(playbackRate)
                player.play()
                isPlaying = true
                startCloudWordTimer()
                startProgressTimer()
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
        activeSynthTask?.cancel()
        activeSynthTask = nil
        cloudAudioPlayer?.stop()
        cloudAudioPlayer = nil
        stopCloudWordTimer()
        synthesizer.stopSpeaking(at: .immediate)
        isPlaying = false
        stopProgressTimer()
        sleepDeadline = nil
        sleepTimerMinutes = nil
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
    }

    public func selectVoice(_ name: String) {
        selectedVoiceName = name
        let chosen = TTSVoiceCatalog.voice(named: name)
        let activeLang = audioMode == .translated ? targetLanguage.rawValue : "en"
        TTSVoiceCatalog.setDefaultVoice(chosen, forLanguageCode: activeLang)
        UserDefaults.standard.set(chosen.displayName, forKey: Self.voicePreferenceDefaultsKey)
        lastAppliedVoicePreference = chosen.displayName
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentBlock()
        }
    }

    /// Issue #6: Cached voice preview — replays from in-memory cache on repeat taps (zero duplicate TTS calls).
    public func previewVoice(_ voice: TTSVoiceOption) {
        if previewingVoiceID == voice.id {
            previewAudioPlayer?.stop()
            previewAudioPlayer = nil
            previewingVoiceID = nil
            return
        }
        previewAudioPlayer?.stop()
        previewAudioPlayer = nil
        previewingVoiceID = voice.id

        let sampleText = voice.languageTag.contains("中文")
            ? "你好，这是 ReaderPod 官方音色试听。"
            : "Hello, this is a ReaderPod official voice preview."

        Task { @MainActor [weak self] in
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
            guard self.previewingVoiceID == voice.id else { return }
            if let audioData, let player = try? AVAudioPlayer(data: audioData) {
                self.configureAudioSession()
                self.previewAudioPlayer = player
                player.play()
                try? await Task.sleep(nanoseconds: UInt64((player.duration + 0.2) * 1_000_000_000))
                if self.previewingVoiceID == voice.id {
                    self.previewingVoiceID = nil
                }
            } else {
                self.previewingVoiceID = nil
            }
        }
    }

    public func switchAudioMode(to newMode: AudioTrackMode) {
        guard audioMode != newMode else { return }
        let preservedLocator = activeLocatorID
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        audioMode = newMode
        // Automatically switch to the user's saved default voice for the active language (Issue #6)
        let targetLangCode = newMode == .translated ? targetLanguage.rawValue : "en"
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
        playbackRate = min(max(newRate, 0.5), 3.0)
        if let player = cloudAudioPlayer {
            player.enableRate = true
            player.rate = Float(playbackRate)
            updateNowPlayingInfo()
            return
        }
        if isPlaying {
            synthesizer.stopSpeaking(at: .immediate)
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func seekToLocator(_ locatorID: String) {
        guard let idx = spokenBlocks.firstIndex(where: { $0.locatorID == locatorID }) else { return }
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
        currentBlockIndex = idx
        activeLocatorID = locatorID
        elapsedSeconds = cumulativeDuration(before: idx)
        if wasPlaying {
            speakCurrentBlock()
        } else {
            updateNowPlayingInfo()
        }
    }

    public func skip(seconds delta: Double) {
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
        if delta > 0 && targetIndex == currentBlockIndex && currentBlockIndex + 1 < spokenBlocks.count {
            let nextIndex = currentBlockIndex + 1
            seek(to: cumulativeDuration(before: nextIndex))
            return
        }
        seek(to: targetTime)
    }

    public func seek(to targetSeconds: Double) {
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
        let wasPlaying = isPlaying
        synthesizer.stopSpeaking(at: .immediate)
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
            return ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        }
    }

    // MARK: - Private Speech & Media Session

    private func recalculateDurations() {
        let isCJK = audioMode == .translated && (targetLanguage == .zhHans || targetLanguage == .ja || targetLanguage == .ko)
        let charsPerSecond: Double = isCJK ? 4.5 : 14.0
        blockDurations = spokenBlocks.map { block in
            let text = textToSpeak(for: block)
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
        activeSynthTask?.cancel()
        activeSynthTask = nil
        cloudAudioPlayer?.stop()
        cloudAudioPlayer = nil
        stopCloudWordTimer()
        synthesizer.stopSpeaking(at: .immediate)

        let block = spokenBlocks[currentBlockIndex]
        let blockIdx = currentBlockIndex
        activeLocatorID = block.locatorID
        activeSpokenRange = nil
        elapsedSeconds = cumulativeDuration(before: blockIdx)

        let text = textToSpeak(for: block)
        currentSpokenText = text
        isPlaying = true
        updateNowPlayingInfo()

        let activeLang = audioMode == .translated ? targetLanguage.rawValue : "en"
        syncVoiceFromUserDefaults(forLanguageCode: activeLang, force: false)
        let selectedVoice = resolvedCloudVoice(for: text)
        activeSynthTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if let mp3Data = await self.fetchCloudTTSAudio(text: text, voice: selectedVoice),
               !Task.isCancelled,
               self.isPlaying,
               self.currentBlockIndex == blockIdx {
                do {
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
                    self.startProgressTimer()
                    self.updateNowPlayingInfo()
                    return
                } catch {
                    // Fall through to clean human offline fallback below
                }
            }
            guard !Task.isCancelled, self.isPlaying, self.currentBlockIndex == blockIdx else { return }
            self.speakWithLocalFallback(text: text)
        }
    }

    private func fetchCloudTTSAudio(text: String, voice: TTSVoiceOption) async -> Data? {
        guard let url = URL(string: "https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1/reader-audio/audio/synthesize") else {
            return nil
        }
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

        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
        startProgressTimer()
        updateNowPlayingInfo()
    }

    private func startCloudWordTimer() {
        stopCloudWordTimer()
        cloudWordTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let player = self.cloudAudioPlayer, player.isPlaying, player.duration > 0 else { return }
                let fraction = min(1.0, max(0.0, player.currentTime / player.duration))
                let nsText = self.currentSpokenText as NSString
                let totalLen = nsText.length
                if totalLen > 0 {
                    let targetChar = min(totalLen - 1, Int(Double(totalLen) * fraction))
                    // Snap to word end so progressive highlighting moves cleanly word-by-word
                    var wordEnd = targetChar
                    while wordEnd < totalLen && !CharacterSet.whitespacesAndNewlines.contains(UnicodeScalar(nsText.character(at: wordEnd)) ?? " ") {
                        wordEnd += 1
                    }
                    self.activeSpokenRange = NSRange(location: 0, length: max(1, wordEnd))
                }
                let blockStart = self.cumulativeDuration(before: self.currentBlockIndex)
                self.elapsedSeconds = min(self.totalSeconds, blockStart + player.currentTime)
            }
        }
    }

    private func stopCloudWordTimer() {
        cloudWordTimer?.invalidate()
        cloudWordTimer = nil
    }

    private func advanceAfterBlockFinished() {
        activeSpokenRange = nil
        if currentBlockIndex + 1 < spokenBlocks.count {
            let nextIndex = currentBlockIndex + 1
            if sleepTimerOption == .endOfSection,
               spokenBlocks[nextIndex].blockType == "heading" {
                sleepTimerOption = .off
                pause()
                return
            }
            currentBlockIndex = nextIndex
            speakCurrentBlock()
        } else {
            if sleepTimerOption == .endOfArticle || sleepTimerOption == .endOfSection {
                sleepTimerOption = .off
            }
            isPlaying = false
            elapsedSeconds = totalSeconds
            stopCloudWordTimer()
            stopProgressTimer()
            updateNowPlayingInfo()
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
        if let exact = TTSVoiceCatalog.allVoices.first(where: { $0.displayName == pref || $0.id == pref }) {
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
        if let mappedID, let match = TTSVoiceCatalog.allVoices.first(where: { $0.id == mappedID }) {
            return match
        }
        return TTSVoiceCatalog.defaultVoice(forLanguageCode: fallbackLanguageCode)
    }

    private func detectedLanguageCode(for text: String) -> String? {
        guard isTTSAutoDetectEnabled else { return nil }
        let sample = String(text.prefix(400))
        if let lang = NLLanguageRecognizer.dominantLanguage(for: sample) {
            switch lang {
            case .simplifiedChinese, .traditionalChinese:
                return "zh-Hans"
            case .japanese:
                return "ja"
            case .korean:
                return "ko"
            case .spanish:
                return "es"
            case .french:
                return "fr"
            case .english:
                return "en"
            default:
                break
            }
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
        guard let detected = detectedLanguageCode(for: text) else {
            return baseVoice
        }
        let isBaseChinese = baseVoice.languageTag.contains("中文")
        if detected == "zh-Hans" && !isBaseChinese {
            return TTSVoiceCatalog.defaultVoice(forLanguageCode: "zh-Hans")
        }
        if detected == "en" && isBaseChinese {
            return TTSVoiceCatalog.defaultVoice(forLanguageCode: "en")
        }
        return baseVoice
    }

    public func applyAudioSessionPreferences() {
        configureAudioSession()
    }

    private func configureAudioSession() {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let mode: AVAudioSession.Mode = enhanceDialogue ? .spokenAudio : .default
        try? session.setCategory(.playback, mode: mode, options: [.allowAirPlay, .allowBluetoothA2DP])
        try? session.setActive(true)
        #endif
    }

    public func refreshRemoteCommandPreferences() {
        let center = MPRemoteCommandCenter.shared()
        let doubleAction = UserDefaults.standard.string(forKey: Self.headphoneDoubleDefaultsKey) ?? "Highlight text"
        let tripleAction = UserDefaults.standard.string(forKey: Self.headphoneTripleDefaultsKey) ?? "Jump back"

        let forwardInterval: Double = (doubleAction == "Jump forward" || tripleAction == "Jump forward") ? 30 : 15
        let backwardInterval: Double = (doubleAction == "Jump back" || tripleAction == "Jump back") ? 15 : 15

        center.skipForwardCommand.preferredIntervals = [NSNumber(value: forwardInterval)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: backwardInterval)]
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
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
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
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                if let deadline = self.sleepDeadline, Date() >= deadline {
                    self.sleepDeadline = nil
                    self.sleepTimerMinutes = nil
                    self.pause()
                    return
                }
                self.elapsedSeconds = min(self.totalSeconds, self.elapsedSeconds + 0.5 * self.playbackRate)
            }
        }
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }
}

extension AudioPlayerController: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let totalLength = max(1, (utterance.speechString as NSString).length)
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
        Task { @MainActor in
            guard self.isPlaying else { return }
            self.activeSpokenRange = nil
            if self.currentBlockIndex + 1 < self.spokenBlocks.count {
                let nextIndex = self.currentBlockIndex + 1
                if self.sleepTimerOption == .endOfSection,
                   self.spokenBlocks[nextIndex].blockType == "heading" {
                    self.sleepTimerOption = .off
                    self.pause()
                    return
                }
                self.currentBlockIndex = nextIndex
                self.speakCurrentBlock()
            } else {
                if self.sleepTimerOption == .endOfArticle || self.sleepTimerOption == .endOfSection {
                    self.sleepTimerOption = .off
                }
                self.isPlaying = false
                self.elapsedSeconds = self.totalSeconds
                self.stopProgressTimer()
                self.updateNowPlayingInfo()
            }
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
        let nsText = sourceText as NSString
        let safeUpper = min(nsText.length, max(0, spokenRange.location + spokenRange.length))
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
        Task { @MainActor in
            guard self.isPlaying, self.cloudAudioPlayer === player else { return }
            self.stopCloudWordTimer()
            self.advanceAfterBlockFinished()
        }
    }
}

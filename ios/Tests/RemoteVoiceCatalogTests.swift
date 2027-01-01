import Foundation
import ReaderPodCore
@testable import ReaderPod
import XCTest

@MainActor
final class RemoteVoiceCatalogTests: XCTestCase {
    func testUnavailableCatalogAtFirstLoadKeepsBundledStandardVoices() async throws {
        let catalog = RemoteVoiceCatalog()
        let offline = catalog.voices(forLanguageCode: "en", provider: .edgeTTS)
        XCTAssertFalse(offline.isEmpty)
        try catalog.acceptCatalog(
            response(state: "unavailable", defaultID: "partner", voices: [("partner", "fish_audio")]),
            forLanguageCode: "en"
        )
        XCTAssertEqual(catalog.voices(forLanguageCode: "en", provider: .edgeTTS), offline)
        XCTAssertEqual(catalog.voices(forLanguageCode: "en", provider: .fishAudio).map(\.id), ["partner"])
        XCTAssertTrue(catalog.failedLanguages.contains("en"))
    }

    func testChosenStandardVoiceSurvivesPartialResponseAndCompleteCanReplaceIt() async throws {
        let catalog = RemoteVoiceCatalog()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let preferences = try JSONEncoder().encode(["synthetic-account": ["en": "standard-one"]])
        try catalog.acceptCatalog(
            response(state: "complete", defaultID: "standard-two",
                     voices: [("standard-one", "edge_tts"), ("standard-two", "edge_tts"), ("first-pro", "fish_audio")]),
            forLanguageCode: "en"
        )
        XCTAssertEqual(catalog.standardVoice(forLanguageCode: "en")?.id, "standard-two")

        for incompleteStatus in [nil, "unavailable"] {
            try catalog.acceptCatalog(
                response(state: incompleteStatus, defaultID: "first-pro", voices: [("first-pro", "fish_audio")]),
                forLanguageCode: "en"
            )
            XCTAssertEqual(catalog.standardVoice(forLanguageCode: "en")?.id, "standard-two")
            let selection = TTSVoiceCatalog.playbackVoice(
                forLanguageCode: "en", accountID: "synthetic-account", frontierAllowed: false,
                prefersFrontierByDefault: false, explicitPreferences: preferences, defaults: defaults, catalog: catalog
            )
            XCTAssertEqual(try selection.get().id, "standard-one")
        }

        try catalog.acceptCatalog(
            response(state: "complete", defaultID: "fresh",
                     voices: [("fresh", "edge_tts"), ("first-pro", "fish_audio"), ("second-pro", "fish_audio")]),
            forLanguageCode: "en"
        )
        XCTAssertFalse(catalog.failedLanguages.contains("en"))
        XCTAssertEqual(catalog.voices(forLanguageCode: "en", provider: .edgeTTS).map(\.id), ["fresh"])
        let proSelection = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "en", accountID: "synthetic-account", frontierAllowed: true,
            prefersFrontierByDefault: true, defaults: defaults, catalog: catalog
        )
        XCTAssertEqual(try proSelection.get().id, "first-pro")
        let ordinarySelection = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "en", accountID: "synthetic-account", frontierAllowed: false,
            prefersFrontierByDefault: false, defaults: defaults, catalog: catalog
        )
        XCTAssertEqual(try ordinarySelection.get().id, "fresh")

        let freeSelection = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "en", accountID: "synthetic-free-account", standardAllowed: false,
            frontierAllowed: false, prefersFrontierByDefault: false, defaults: defaults, catalog: catalog
        )
        guard case .failure(.admission(.tierRequired(let requiredTier, let currentTier, let code, _))) = freeSelection else {
            XCTFail("Expected Free TTS gate failure, got \(freeSelection)")
            return
        }
        XCTAssertEqual(requiredTier, .plus)
        XCTAssertEqual(currentTier, .free)
        XCTAssertEqual(code, "STANDARD_TTS_REQUIRES_PLUS")
    }

    func testOnlyTheExactLanguageCanAcceptACompleteEmptyCatalog() async throws {
        let catalog = RemoteVoiceCatalog()
        XCTAssertThrowsError(try catalog.acceptCatalog(response(language: "fr", state: "complete", voices: []),
                                                       forLanguageCode: "en"))
        XCTAssertNotNil(catalog.standardVoice(forLanguageCode: "en"))

        try catalog.acceptCatalog(response(state: "complete", voices: []), forLanguageCode: "en")
        XCTAssertTrue(catalog.voices(forLanguageCode: "en").isEmpty)
        XCTAssertNil(catalog.standardVoice(forLanguageCode: "en"))
        XCTAssertFalse(catalog.failedLanguages.contains("en"))
        XCTAssertNotNil(catalog.standardVoice(forLanguageCode: "fr"))
        XCTAssertEqual(TTSVoiceCatalog.normalizedLanguageCode("zh-yue-HK"), "yue")
    }

    func testExplicitlySelectedUnavailableVoiceFailsHonestlyInsteadOfSilentFallback() async throws {
        let catalog = RemoteVoiceCatalog()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        try catalog.acceptCatalog(
            response(state: "complete", defaultID: "standard-a",
                     voices: [("standard-a", "edge_tts"), ("pro-a", "fish_audio")]),
            forLanguageCode: "en"
        )
        let retiredChoice = try JSONEncoder().encode(["user-1": ["en": "retired-voice-id"]])
        let result = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "en",
            accountID: "user-1",
            frontierAllowed: true,
            prefersFrontierByDefault: true,
            explicitPreferences: retiredChoice,
            defaults: defaults,
            catalog: catalog
        )
        guard case .failure(.unavailable) = result else {
            return XCTFail("Expected explicit unavailable voice to fail honestly instead of silently playing another voice, got \(result)")
        }
    }

    func testAudioSeekPlannerNeverJumpsBackToZeroOnForwardSkipOrFailureState() {
        // 1. Single long block (60s), currently at 10s, unbuffered/streaming: +30s MUST advance to 40s, NEVER 0:00.
        let singleBlockPlan = AudioSeekPlanner.planSkip(
            delta: 30,
            currentElapsed: 10,
            totalSeconds: 60,
            blockDurations: [60],
            currentBlockIndex: 0,
            isCurrentBlockBufferedSeekable: false,
            currentBlockDecodedDuration: 0,
            currentBlockPlaybackTime: 10
        )
        XCTAssertNotNil(singleBlockPlan)
        XCTAssertEqual(singleBlockPlan?.targetBlockIndex, 0)
        XCTAssertEqual(singleBlockPlan?.targetElapsedSeconds ?? -1, 40, accuracy: 0.01)
        XCTAssertEqual(singleBlockPlan?.offsetWithinTargetBlock ?? -1, 40, accuracy: 0.01)

        // 2. Multi-block article where block 0 is 50s and still streaming at 10s: +30s advances to block 1 (50s), NEVER restarts block 0 at 0s.
        let multiBlockStreamingPlan = AudioSeekPlanner.planSkip(
            delta: 30,
            currentElapsed: 10,
            totalSeconds: 120,
            blockDurations: [50, 40, 30],
            currentBlockIndex: 0,
            isCurrentBlockBufferedSeekable: false,
            currentBlockDecodedDuration: 0,
            currentBlockPlaybackTime: 10
        )
        XCTAssertEqual(multiBlockStreamingPlan?.targetBlockIndex, 1)
        XCTAssertGreaterThanOrEqual(multiBlockStreamingPlan?.targetElapsedSeconds ?? 0, 50)

        // 3. Buffered block at 10s: +30s seeks cleanly inside block to 40s.
        let bufferedPlan = AudioSeekPlanner.planSkip(
            delta: 30,
            currentElapsed: 10,
            totalSeconds: 120,
            blockDurations: [60, 60],
            currentBlockIndex: 0,
            isCurrentBlockBufferedSeekable: true,
            currentBlockDecodedDuration: 60,
            currentBlockPlaybackTime: 10
        )
        XCTAssertEqual(bufferedPlan?.targetBlockIndex, 0)
        XCTAssertEqual(bufferedPlan?.canSeekWithinCurrentBufferedBlock, true)
        XCTAssertEqual(bufferedPlan?.targetElapsedSeconds ?? -1, 40, accuracy: 0.01)

        // 4. Failed / unavailable playback state blocks seeking cleanly (never resets elapsedSeconds to 0).
        let controller = AudioPlayerController()
        defer { controller.stop() }
        controller.elapsedSeconds = 10
        controller.totalSeconds = 60
        controller.finishCloudTTSFailure(.unavailable("Voice unavailable"))
        XCTAssertFalse(controller.isSeekable)
        XCTAssertFalse(controller.canSkipForward)
        XCTAssertFalse(controller.canSkipBackward)
        XCTAssertNotNil(controller.presentedPlaybackAlert)
        controller.skipForward(seconds: 30)
        XCTAssertEqual(controller.elapsedSeconds, 10, accuracy: 0.001)
    }

    func testBundledEdgeSelectionResolvesCloudEdgeCatalogViaProviderVoiceID() throws {
        let catalog = RemoteVoiceCatalog()
        let cloudPayload: [String: Any] = [
            "language": "zh-Hans",
            "edge_catalog": "complete",
            "default_voice_id": "edge_zh_cn_xiaoxiaoneural",
            "voices": [
                [
                    "id": "edge_zh_cn_xiaoxiaoneural",
                    "display_name": "晓晓",
                    "provider": "edge_tts",
                    "provider_voice_id": "zh-CN-XiaoxiaoNeural",
                    "language_codes": ["zh", "zh-Hans"],
                    "language_tag": "女性",
                    "subtitle": "旗舰自然女声",
                    "primary_rgb": [0.08, 0.40, 0.40],
                    "secondary_rgb": [0.24, 0.74, 0.68],
                    "accent_rgb": [0.74, 0.96, 0.90]
                ]
            ]
        ]
        try catalog.acceptCatalog(JSONSerialization.data(withJSONObject: cloudPayload), forLanguageCode: "zh-Hans")

        // User saved bundled ID `edge_zh_xiaoxiao` before cloud catalog loaded;
        // once cloud catalog swaps IDs to `edge_zh_cn_xiaoxiaoneural`, it MUST resolve cleanly via `providerVoiceID`.
        let savedPrefs = try JSONEncoder().encode(["acct-cloud-edge": ["zh-Hans": "edge_zh_xiaoxiao"]])
        let resolved = TTSVoiceCatalog.playbackVoice(
            forLanguageCode: "zh-Hans",
            accountID: "acct-cloud-edge",
            frontierAllowed: false,
            prefersFrontierByDefault: false,
            explicitPreferences: savedPrefs,
            catalog: catalog
        )
        switch resolved {
        case .success(let voice):
            XCTAssertEqual(voice.id, "edge_zh_cn_xiaoxiaoneural")
            XCTAssertEqual(voice.providerVoiceID, "zh-CN-XiaoxiaoNeural")
        case .failure(let failure):
            XCTFail("Expected bundled edge_zh_xiaoxiao to match cloud edge_zh_cn_xiaoxiaoneural, got: \(failure)")
        }
    }

    private func response(
        language: String = "en", state: String?, defaultID: String? = nil, voices: [(id: String, provider: String)]
    ) throws -> Data {
        let rows: [[String: Any]] = voices.map { row in
            [
                "id": row.id, "display_name": row.id, "provider": row.provider, "provider_voice_id": row.id,
                "language_codes": [language], "language_tag": "Test", "subtitle": "Test",
                "primary_rgb": [0.5, 0.5, 0.5], "secondary_rgb": [0.5, 0.5, 0.5], "accent_rgb": [0.5, 0.5, 0.5]
            ]
        }
        var body: [String: Any] = ["language": language, "voices": rows]
        if let state { body["edge_catalog"] = state }
        if let defaultID { body["default_voice_id"] = defaultID }
        return try JSONSerialization.data(withJSONObject: body)
    }
}

extension RemoteVoiceCatalogTests {
    func testRetiredDeviceVoicesCannotReplaceCloudNarrators() throws {
        let suite = "voice-history-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for language in ["en", "zh-Hans"] {
            for retired in ["Cellos", "Good News", "Organ", "com.apple.eloquence.en-US.Eddy"] {
                let catalog = RemoteVoiceCatalog()
                let rows = [(retired, "apple"), ("standard", "edge_tts"), ("pro", "fish_audio")]
                try catalog.acceptCatalog(
                    response(language: language, state: "complete", defaultID: retired, voices: rows),
                    forLanguageCode: language
                )
                XCTAssertEqual(Set(catalog.voices(forLanguageCode: language).map(\.id)), ["standard", "pro"])
                let preferences = try JSONEncoder().encode(["listener": [language: retired]])
                for pro in [false, true] {
                    let selected = TTSVoiceCatalog.playbackVoice(
                        forLanguageCode: language, accountID: "listener", frontierAllowed: pro,
                        prefersFrontierByDefault: pro, explicitPreferences: preferences, defaults: defaults, catalog: catalog
                    )
                    guard case .failure(.unavailable) = selected else {
                        return XCTFail("Substituted \(selected) for \(retired) in \(language), pro=\(pro)")
                    }
                    let automatic = TTSVoiceCatalog.playbackVoice(
                        forLanguageCode: language, accountID: "other", frontierAllowed: pro,
                        prefersFrontierByDefault: pro, explicitPreferences: preferences, defaults: defaults, catalog: catalog
                    )
                    XCTAssertEqual(try automatic.get().id, pro ? "pro" : "standard")
                }
            }
        }
    }

    func testPausedTranscriptKeepsTheSelectedPassageWhenChangingLanguage() throws {
        let original = "Readers increasingly prefer quiet vertical queues over algorithmic feeds."
        let translation = "读者越来越偏爱安静的纵向阅读队列，而非喧嚣的算法信息流。"
        let controller = AudioPlayerController()
        defer { controller.stop() }
        for translatedIndex in 0..<3 {
            var item = ReaderNativeAcceptanceSeed.makeSeedItem()
            item.blocks = (0..<3).map { index in
                ContentBlock(
                    locatorID: "spoken-\(translatedIndex)-\(index)", position: index, blockType: "paragraph",
                    plainText: index == translatedIndex ? original : "Untranslated passage \(index) · café 🎧."
                )
            }
            controller.activeItem = item
            for index in [0, 2, 1, 0] {
                let block = item.blocks[index]
                controller.seekToLocator(block.locatorID)
                for translated in [true, false, true] {
                    controller.syncReadingLanguage(isTranslated: translated, targetLanguage: .zhHans)
                    let useTranslation = translated && index == translatedIndex
                    let expected = useTranslation ? translation : block.plainText
                    let active = try XCTUnwrap(controller.spokenBlocks.first { $0.locatorID == controller.activeLocatorID })
                    XCTAssertEqual(controller.playbackState, .paused)
                    XCTAssertEqual(active.locatorID, block.locatorID)
                    XCTAssertEqual(controller.currentBlockIndex, index)
                    XCTAssertEqual(controller.textToSpeak(for: active), expected)
                    let speech = controller.speechInput(for: active)
                    XCTAssertEqual(speech.text, expected)
                    XCTAssertEqual(speech.mode, useTranslation ? .translated : .original)
                    if index == 0 {
                        XCTAssertEqual(controller.elapsedSeconds, 0)
                    } else {
                        XCTAssertGreaterThan(controller.elapsedSeconds, 0)
                    }
                }
            }
        }
    }

    func testOpeningMediaPrefersSavedCuesOverConflictingTimestampedProse() async throws {
        let key = "readerpod.seedVersion"
        let previous = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        for source in [SourceType.podcast, .youtube] {
            for count in [1, 4, 11] {
                var item = ReaderNativeAcceptanceSeed.makeSeedItem()
                item.sourceType = source
                item.canonicalURL = "fixture://media/\(count)"
                item.blocks = [ContentBlock(locatorID: "old", position: 0, blockType: "paragraph",
                                            plainText: "[00:42] Obsolete caption")]
                item.transcriptSegments = (0..<count).map { index in
                    TranscriptSegment(locatorID: "saved-\(index)", startMS: 1234 * index, endMS: 1234 * index + 957,
                                      speaker: index.isMultiple(of: 2) ? "Host" : "嘉宾", text: "Saved passage \(index)")
                }
                item.transcriptMetadata = TranscriptMetadata(
                    audioLanguage: "zh", transcriptLanguage: "en", sourceKind: .manualCaption, isTranslatedTrack: true
                )
                store.items = [item]
                var preview = item
                preview.transcriptSegments = []
                preview.transcriptMetadata = nil
                let opened = await store.extractPreviewItem(preview)
                XCTAssertEqual(opened.transcriptSegments, item.transcriptSegments)
                XCTAssertEqual(opened.transcriptMetadata, item.transcriptMetadata)
                XCTAssertEqual(store.items.first?.transcriptSegments, item.transcriptSegments)
            }
        }
    }

    func testTranscriptScrollFlushesOnlyVisibleCuesOncePerChange() {
        let cues = (0..<5).map { "cue-\($0)" }
        for mask in 0..<(1 << cues.count) {
            let visible = Set(cues.indices.filter { mask & (1 << $0) != 0 }.map { cues[$0] })
            let buffer = TranscriptScrollProgressBuffer()
            for cue in cues { buffer.noteVisible(cue) }
            for cue in cues where !visible.contains(cue) { buffer.noteHidden(cue) }
            XCTAssertEqual(buffer.drainVisible(), visible, "mask \(mask)")

            // Repeated layout notifications must not create another progress write.
            for cue in cues.reversed() {
                XCTAssertEqual(buffer.isVisible(cue), visible.contains(cue))
                if visible.contains(cue) { buffer.noteVisible(cue) }
            }
            XCTAssertTrue(buffer.drainVisible().isEmpty, "mask \(mask)")
            for cue in cues { buffer.noteHidden(cue) }
            buffer.noteVisible(cues[2])
            XCTAssertEqual(buffer.drainVisible(), [cues[2]], "mask \(mask)")
            XCTAssertTrue(buffer.drainVisible().isEmpty)
        }
    }

    func testVoiceChoiceUsesCurrentAccessAndOnlyTheListeningAccountsPreference() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for reversed in [false, true] {
            let catalog = RemoteVoiceCatalog()
            let first = reversed ? "voice-b" : "voice-a"
            let second = reversed ? "voice-a" : "voice-b"
            try catalog.acceptCatalog(
                response(state: "complete", defaultID: "standard", voices: [
                    (first, "fish_audio"), ("standard", "edge_tts"), (second, "fish_audio")
                ]),
                forLanguageCode: "en"
            )
            for allowed in [false, true] {
                for preferred in [false, true] {
                    for chosen in ["standard", second] {
                        let preferences = try JSONEncoder().encode(["listener": ["en": chosen]])
                        for account in ["listener", "peer"] {
                            let result = TTSVoiceCatalog.playbackVoice(
                                forLanguageCode: "en", accountID: account, frontierAllowed: allowed,
                                prefersFrontierByDefault: preferred, explicitPreferences: preferences,
                                defaults: defaults, catalog: catalog
                            )
                            let automatic = allowed && preferred ? first : "standard"
                            let explicit = allowed ? chosen : "standard"
                            XCTAssertEqual(try result.get().id, account == "listener" ? explicit : automatic)
                        }
                    }
                }
            }
        }
    }

    func testEverySequenceOfPartialCatalogsPreservesStandardChoicesUntilReplacement() async throws {
        let suite = "voices.properties.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for mask in 0..<16 {
            let catalog = RemoteVoiceCatalog()
            let standard = "standard-\(mask)"
            let chosen = "chosen-\(mask)"
            let preferences = try JSONEncoder().encode(["listener": ["en": chosen]])
            try catalog.acceptCatalog(
                response(state: "complete", defaultID: standard, voices: [(chosen, "edge_tts"), (standard, "edge_tts")]),
                forLanguageCode: "en"
            )
            for step in 0..<4 {
                let status = mask & (1 << step) == 0 ? nil : "unavailable"
                let partner = "partner-\(step)"
                try catalog.acceptCatalog(
                    response(state: status, defaultID: partner, voices: [(partner, "fish_audio")]),
                    forLanguageCode: "en"
                )
                XCTAssertEqual(catalog.standardVoice(forLanguageCode: "en")?.id, standard)
                for account in ["listener", "other"] {
                    let voice = TTSVoiceCatalog.playbackVoice(
                        forLanguageCode: "en", accountID: account, frontierAllowed: false,
                        prefersFrontierByDefault: false, explicitPreferences: preferences, defaults: defaults, catalog: catalog
                    )
                    XCTAssertEqual(try voice.get().id, account == "listener" ? chosen : standard)
                }
            }
            try catalog.acceptCatalog(response(state: "complete", voices: []), forLanguageCode: "en")
            XCTAssertNil(catalog.standardVoice(forLanguageCode: "en"))
            XCTAssertNotNil(catalog.standardVoice(forLanguageCode: "fr"))
        }
    }

    func testSkippingNeverRewindsAtStreamingParagraphBoundaries() {
        for count in 1...12 {
            let durations = (0..<count).map { Double(3 + ($0 * 17 + count) % 35) }
            let total = durations.reduce(0, +)
            for index in durations.indices {
                let start = durations.prefix(index).reduce(0, +)
                for offset in [0.0, durations[index] / 2, durations[index] - 0.1] {
                    for delta in [0.25, 10, 30, total * 2] {
                        for buffered in [true, false] {
                            let elapsed = start + offset
                            let plan = AudioSeekPlanner.planSkip(
                                delta: delta, currentElapsed: elapsed, totalSeconds: total,
                                blockDurations: durations, currentBlockIndex: index,
                                isCurrentBlockBufferedSeekable: buffered,
                                currentBlockDecodedDuration: buffered ? durations[index] : 0,
                                currentBlockPlaybackTime: offset
                            )
                            guard let plan else { return XCTFail("A finite, nonempty timeline should be seekable") }
                            XCTAssertTrue((elapsed...total).contains(plan.targetElapsedSeconds))
                            XCTAssertTrue((index..<count).contains(plan.targetBlockIndex))
                            if plan.canSeekWithinCurrentBufferedBlock {
                                XCTAssertTrue(buffered)
                                XCTAssertEqual(plan.targetBlockIndex, index)
                                XCTAssertGreaterThanOrEqual(plan.offsetWithinTargetBlock + 0.0001, offset)
                            }
                        }
                    }
                }
            }
        }
    }
}

extension RemoteVoiceCatalogTests {
    func testImmediateVoiceSwitchAndRepeatedDismissalLeaveNoPendingPreview() throws {
        let controller = AudioPlayerController()
        defer { controller.stop() }
        let available = TTSVoiceCatalog.voices(forLanguageCode: "en", provider: .edgeTTS)
        let first = try XCTUnwrap(available.first)
        let second = try XCTUnwrap(available.first { $0.id != first.id })

        // Keep the main actor for the sequence. A pending preview is cancelled
        // synchronously before any synthesizer task can start.
        for steps in 1...8 {
            for index in 0..<steps {
                let voice = index.isMultiple(of: 2) ? first : second
                controller.previewVoice(voice)
                XCTAssertEqual(controller.previewState, .loading(voice.id))
                XCTAssertEqual(controller.previewingVoiceID, voice.id)
            }
            if steps.isMultiple(of: 2) {
                controller.previewVoice(second)
                XCTAssertEqual(controller.previewState, .idle)
            }
            for _ in 0..<3 {
                controller.stopVoicePreview()
                XCTAssertNil(controller.previewingVoiceID)
                XCTAssertEqual(controller.previewState, .idle)
            }
        }
    }

    func testSignedOutUserStartListeningGatesBeforeMutatingSessionState() throws {
        let previousStore = ReaderPodAppStore.current
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.isDebugProOverrideEnabled = false
        ReaderPodAppStore.current = store
        defer {
            store.audioPlayer.stop()
            ReaderPodAppStore.current = previousStore
        }

        // A fresh store is signed out, not a verified Free membership.
        XCTAssertNil(LiveServicesManager.productReadLease)
        XCTAssertNil(store.subscriptionVerification)
        XCTAssertFalse(store.isConfirmedFree)
        XCTAssertFalse(store.hasStandardTTSAccess)
        let controller = store.audioPlayer

        var article = ReaderNativeAcceptanceSeed.makeSeedItem()
        article.sourceType = .web
        article.canonicalURL = "https://example.com/free-tts-gate-article.html"
        article.blocks = [
            ContentBlock(locatorID: "p-0", position: 0, blockType: "paragraph", plainText: "First paragraph for Free TTS gate verification.")
        ]

        let initialMode = controller.audioMode
        let initialTarget = controller.targetLanguage
        let initialTier = store.paywallPreferredTier
        XCTAssertFalse(store.isPresentingProPaywall)

        func signInExpectation() -> XCTNSNotificationExpectation {
            let expectation = XCTNSNotificationExpectation(
                name: Notification.Name("app.readerpod.presentSignIn")
            )
            expectation.handler = { notification in
                (notification.userInfo?["reauthenticate"] as? Bool) == false
            }
            return expectation
        }
        let firstSignIn = signInExpectation()
        controller.startListening(item: article, mode: .translated, targetLanguage: .zhHans)

        wait(for: [firstSignIn], timeout: 1)
        XCTAssertFalse(controller.hasActiveSession, "Signed-out TTS gate must not spawn a ghost mini-player session")
        XCTAssertNil(controller.activeItem)
        XCTAssertFalse(controller.isPlaying)
        XCTAssertEqual(controller.audioMode, initialMode)
        XCTAssertEqual(controller.targetLanguage, initialTarget)
        XCTAssertFalse(store.isPresentingProPaywall)
        XCTAssertEqual(store.paywallPreferredTier, initialTier)

        // Gating an article must also never overwrite or corrupt an existing podcast/direct-audio session.
        var podcast = ReaderNativeAcceptanceSeed.makeSeedItem()
        podcast.sourceType = .podcast
        podcast.canonicalURL = "https://cdn.example.com/episode.mp3"
        controller.activeItem = podcast
        store.isPresentingProPaywall = false

        let secondSignIn = signInExpectation()
        controller.startListening(item: article, mode: .translated, targetLanguage: .ja)

        wait(for: [secondSignIn], timeout: 1)
        XCTAssertEqual(controller.activeItem?.id, podcast.id, "Signed-out TTS gate must preserve an existing active podcast session")
        XCTAssertEqual(controller.audioMode, initialMode)
        XCTAssertEqual(controller.targetLanguage, initialTarget)
        XCTAssertFalse(store.isPresentingProPaywall)
        XCTAssertEqual(store.paywallPreferredTier, initialTier)
    }

    func testAudioAdmissionPresentsCheckoutOnlyWithConfirmedMembershipEvidence() throws {
        let previousStore = ReaderPodAppStore.current
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.isDebugProOverrideEnabled = false
        ReaderPodAppStore.current = store
        let controller = store.audioPlayer
        defer {
            controller.stop()
            ReaderPodAppStore.current = previousStore
        }

        // Exercise the real typed policy and App presenter without fabricating
        // a Clerk session or writing a test-only membership into the store.
        let initialTier = store.paywallPreferredTier
        let unknown = try XCTUnwrap(AudioPlaybackFailure.localAdmission(
            requiredTier: .plus, hasAccess: false, signedIn: true,
            confirmedFree: false, verifiedPaidTier: nil, verificationUnavailable: true
        ))
        XCTAssertEqual(unknown, .membershipCheckUnavailable)
        controller.presentAudioAdmissionFailure(unknown)
        XCTAssertEqual(controller.presentedPlaybackAlert, .membershipCheckUnavailable)
        XCTAssertFalse(store.isPresentingProPaywall)
        XCTAssertEqual(store.paywallPreferredTier, initialTier)
        controller.dismissPlaybackAlert()

        let confirmedFree = try XCTUnwrap(AudioPlaybackFailure.localAdmission(
            requiredTier: .plus, hasAccess: false, signedIn: true,
            confirmedFree: true, verifiedPaidTier: .free, verificationUnavailable: false
        ))
        XCTAssertEqual(confirmedFree.preferredUpgradeTier, .plus)
        controller.presentAudioAdmissionFailure(confirmedFree)
        XCTAssertTrue(store.isPresentingProPaywall)
        XCTAssertEqual(store.paywallPreferredTier, .plus)
        XCTAssertNil(controller.presentedPlaybackAlert)
    }

    func testFrontierQuotaExhaustionFallsBackToStandardAcrossSubsequentBlocksWithoutClobberingPreference() throws {
        let previousStore = ReaderPodAppStore.current
        let previousPreferences = UserDefaults.standard.data(forKey: TTSVoiceCatalog.explicitVoicePreferencesKey)
        let store = ReaderPodAppStore(database: try ReaderPodDatabase.inMemory(), apiBaseURL: nil)
        store.isDebugProOverrideEnabled = true
        ReaderPodAppStore.current = store
        let controller = store.audioPlayer
        defer {
            controller.stop()
            ReaderPodAppStore.current = previousStore
            if let previousPreferences {
                UserDefaults.standard.set(previousPreferences, forKey: TTSVoiceCatalog.explicitVoicePreferencesKey)
            } else {
                UserDefaults.standard.removeObject(forKey: TTSVoiceCatalog.explicitVoicePreferencesKey)
            }
        }

        XCTAssertTrue(store.hasStandardTTSAccess)
        XCTAssertTrue(store.hasFrontierTTSAccess)

        let frontierVoice = try XCTUnwrap(
            TTSVoiceCatalog.voices(forLanguageCode: "en").first(where: { $0.provider.tier == .premium })
        )
        let accountA = TTSVoiceCatalog.localFallbackAccountID
        let accountB = "synthetic-other-pro-account"
        TTSVoiceCatalog.setExplicitVoice(frontierVoice, forLanguageCode: "en", accountID: accountA)

        // Block 0 initially resolves the user's Frontier voice.
        XCTAssertEqual(try controller.narrationVoice(for: "en", accountID: accountA).get().id, frontierVoice.id)
        XCTAssertFalse(controller.isUsingTransientFrontierQuotaFallback(for: accountA))

        // Block 0 hits Edge HTTP 402 FRONTIER_TTS_DURATION_EXCEEDED -> transient fallback activates.
        let quotaError = EdgeQuotaError.quotaExceeded(
            currentTier: .pro,
            recommendedUpgradeTier: nil,
            resetAt: nil,
            retryAfterSeconds: nil,
            code: "FRONTIER_TTS_DURATION_EXCEEDED",
            serverMessage: nil
        )
        let fallbackVoice = try XCTUnwrap(
            controller.resolveTransientStandardFallback(
                for: quotaError,
                requestedVoice: frontierVoice,
                language: "en",
                accountID: accountA
            )
        )
        XCTAssertEqual(fallbackVoice.provider.tier, TTSVoiceTier.enhanced)
        XCTAssertTrue(controller.isUsingTransientFrontierQuotaFallback(for: accountA))

        // Subsequent blocks (block 1, block 2) MUST resolve the exact same Standard voice directly
        // so prefetched Standard blocks hit cache and Edge Frontier 402 is NOT re-hit on every paragraph.
        let block1Voice = try controller.narrationVoice(for: "en", accountID: accountA).get()
        let block2Voice = try controller.narrationVoice(for: "en", accountID: accountA).get()
        XCTAssertEqual(block1Voice.id, fallbackVoice.id)
        XCTAssertEqual(block2Voice.id, fallbackVoice.id)
        XCTAssertEqual(block1Voice.provider.tier, TTSVoiceTier.enhanced)

        // Stored UserDefaults explicit preference MUST remain untouched (Frontier voice never clobbered).
        let storedData = try XCTUnwrap(UserDefaults.standard.data(forKey: TTSVoiceCatalog.explicitVoicePreferencesKey))
        let storedPreferences = try JSONDecoder().decode([String: [String: String]].self, from: storedData)
        XCTAssertEqual(storedPreferences[accountA]?["en"], frontierVoice.id)

        // Explicit voice selection clears the transient fallback so Frontier can be retried cleanly.
        controller.selectVoice(frontierVoice, forLanguageCode: "en")
        XCTAssertFalse(controller.isUsingTransientFrontierQuotaFallback(for: accountA))
        XCTAssertEqual(try controller.narrationVoice(for: "en", accountID: accountA).get().id, frontierVoice.id)

        // Re-activating fallback on accountA MUST NOT leak across an account switch to accountB.
        XCTAssertNotNil(
            controller.resolveTransientStandardFallback(
                for: quotaError,
                requestedVoice: frontierVoice,
                language: "en",
                accountID: accountA
            )
        )
        XCTAssertTrue(controller.isUsingTransientFrontierQuotaFallback(for: accountA))
        XCTAssertFalse(controller.isUsingTransientFrontierQuotaFallback(for: accountB))
        XCTAssertEqual(try controller.narrationVoice(for: "en", accountID: accountB).get().provider.tier, TTSVoiceTier.premium)
    }
}

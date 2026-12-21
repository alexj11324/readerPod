import Foundation
import ReaderPodCore
import Testing
@testable import ReaderPod

@Suite("Reader translation & reading-position continuity")
@MainActor
struct ReaderTranslationContinuityTests {
    private func makeArticleItem(
        id: String = "item-1",
        articleID: String = "art-x-thread",
        canonicalURL: String = "https://x.com/founder/status/100",
        blockCount: Int = 20
    ) -> LibraryItemViewModel {
        let blocks = (0..<blockCount).map { idx in
            ContentBlock(
                locatorID: "blk_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Paragraph \(idx): I did not get smarter in nine days, I just gave the post a second chance."
            )
        }
        return LibraryItemViewModel(
            id: id,
            articleID: articleID,
            sourceType: .web,
            canonicalURL: canonicalURL,
            sourceDomain: "x.com",
            title: "How I Grew From 100 To 136K Followers",
            authors: ["Founder"],
            summary: "A real field report on writing consistently.",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 8,
            publishedAt: Date(timeIntervalSince1970: 1_772_000_000),
            savedAt: Date(timeIntervalSince1970: 1_772_000_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorAvatarURL: nil
        )
    }

    @Test("Per-article bilingual translation mode & scroll position persist across store reopen for both Library and Discover preview items")
    func perArticleStatePersistsAcrossColdReopen() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-continuity-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let savedItem = makeArticleItem(id: "queue-1", articleID: "art-queue-1", canonicalURL: "https://example.com/essay-1")
        let previewItem = makeArticleItem(id: "preview-2", articleID: "preview-2", canonicalURL: "https://example.com/discover-essay?utm_source=test")

        do {
            let db = try ReaderPodDatabase.atPath(tempURL.path)
            let store = ReaderPodAppStore(database: db, seedItems: [savedItem], apiBaseURL: nil, overrideOnboardingCompleted: true)
            store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: savedItem)
            store.saveArticleReadingProgress(for: savedItem, locatorID: "blk_12", ratio: 0.62)

            // Unsaved Discover preview item (NOT in store.items) must STILL persist both mode and position!
            store.saveArticleLanguageMode(.fullTranslation, targetLanguage: .zhHans, for: previewItem)
            store.saveArticleReadingProgress(for: previewItem, locatorID: "blk_9", ratio: 0.48)
        }

        // Simulate app relaunch / cold DB reopen
        let reopenedDB = try ReaderPodDatabase.atPath(tempURL.path)
        let reopenedStore = ReaderPodAppStore(database: reopenedDB, seedItems: [savedItem], apiBaseURL: nil, overrideOnboardingCompleted: true)
        reopenedStore.languagePreferences.preferredReadLanguage = .zhHans

        let savedState = reopenedStore.savedReadingState(for: savedItem)
        #expect(savedState?.languageMode == "bilingual")
        #expect(savedState?.targetLanguage == "zh-Hans")
        #expect(savedState?.progressLocatorID == "blk_12")

        let frameZeroSaved = ArticleReaderView.resolveFrameZeroLanguageState(
            item: savedItem,
            store: reopenedStore,
            explicitInitialMode: .original
        )
        #expect(frameZeroSaved.mode == .bilingual)
        #expect(!frameZeroSaved.disabledByUser)
        #expect(frameZeroSaved.approvedTargetLanguage == .zhHans)

        // Preview item later saved with a brand-new server articleID still matches via normalized canonical URL!
        let promotedItem = makeArticleItem(id: "saved-promoted", articleID: "art-server-999", canonicalURL: "https://www.example.com/discover-essay/")
        let promotedState = reopenedStore.savedReadingState(for: promotedItem)
        #expect(promotedState?.languageMode == "fullTranslation")
        #expect(promotedState?.progressLocatorID == "blk_9")
    }

    @Test("Explicit per-article opt-out to Original overrides global Auto-Translate on reopen")
    func explicitOriginalOptOutRespectedOverGlobalAutoTranslate() {
        let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: "en",
            targetLanguage: .zhHans,
            globalAutoTranslate: true,
            currentMode: .original,
            hasUserDisabledTranslation: false,
            canRunFullArticleFeatures: true,
            hasPlaceholderOnlyBlocks: false,
            savedArticleLanguageMode: .original,
            savedArticleTargetLanguage: "zh-Hans"
        )
        #expect(decision.displayMode == .original)
        #expect(!decision.authorizesTranslationGeneration)
    }

    @Test("Persisted Bilingual mode restores even when global Auto-Translate is OFF, and fails closed if global target language changed without cache")
    func persistedModeRestoresAndFailsClosedOnTargetLanguageDrift() {
        let restored = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: "en",
            targetLanguage: .zhHans,
            globalAutoTranslate: false,
            currentMode: .original,
            hasUserDisabledTranslation: false,
            canRunFullArticleFeatures: true,
            hasPlaceholderOnlyBlocks: false,
            savedArticleLanguageMode: .bilingual,
            savedArticleTargetLanguage: "zh-Hans"
        )
        #expect(restored.displayMode == .bilingual)
        #expect(restored.authorizesTranslationGeneration)

        // User switched global target language to Japanese without cached Japanese translation -> fail-closed to Original
        let driftedNoCache = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: "en",
            targetLanguage: .ja,
            globalAutoTranslate: false,
            currentMode: .original,
            hasUserDisabledTranslation: false,
            canRunFullArticleFeatures: true,
            hasPlaceholderOnlyBlocks: false,
            savedArticleLanguageMode: .bilingual,
            savedArticleTargetLanguage: "zh-Hans",
            hasCompleteCachedTranslation: false
        )
        #expect(driftedNoCache.displayMode == .original)
        #expect(!driftedNoCache.authorizesTranslationGeneration)
    }

    @Test("Already-active or persisted bilingual mode stays visible without authorizing network generation when fetchFailed/offline")
    func activeOrPersistedBilingualPreservedWhenFullFeaturesUnavailable() {
        let activeExplicit = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: "en",
            targetLanguage: .zhHans,
            globalAutoTranslate: false,
            currentMode: .bilingual,
            hasUserDisabledTranslation: false,
            canRunFullArticleFeatures: false,
            hasPlaceholderOnlyBlocks: false
        )
        #expect(activeExplicit.displayMode == .bilingual)
        #expect(!activeExplicit.authorizesTranslationGeneration)

        let persistedOffline = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: "en",
            targetLanguage: .zhHans,
            globalAutoTranslate: false,
            currentMode: .original,
            hasUserDisabledTranslation: false,
            canRunFullArticleFeatures: false,
            hasPlaceholderOnlyBlocks: false,
            savedArticleLanguageMode: .bilingual,
            savedArticleTargetLanguage: "zh-Hans"
        )
        #expect(persistedOffline.displayMode == .bilingual)
        #expect(!persistedOffline.authorizesTranslationGeneration)
    }
}

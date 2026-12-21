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

    @Test("Frame-0 language resolution respects global Auto-Translate without waiting for onAppear")
    func frameZeroLanguageRespectsGlobalAutoTranslate() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-frame0-auto-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let db = try ReaderPodDatabase.atPath(tempURL.path)
        let article = makeArticleItem(id: "auto-1", articleID: "art-auto-1", canonicalURL: "https://example.com/auto-essay")
        let store = ReaderPodAppStore(database: db, seedItems: [article], apiBaseURL: nil, overrideOnboardingCompleted: true)
        store.languagePreferences.preferredReadLanguage = .zhHans
        store.languagePreferences.autoTranslateArticles = true

        let state = ArticleReaderView.resolveFrameZeroLanguageState(
            item: article,
            store: store,
            explicitInitialMode: .original
        )
        #expect(state.mode == ReaderTranslationPolicy.preferredTranslationLayout)
        #expect(!state.disabledByUser)
        #expect(state.approvedTargetLanguage == .zhHans)

        // Explicit per-article Original opt-out still wins on Frame 0 even with global Auto-Translate ON
        store.saveArticleLanguageMode(.original, targetLanguage: .zhHans, for: article)
        let optedOut = ArticleReaderView.resolveFrameZeroLanguageState(
            item: article,
            store: store,
            explicitInitialMode: .original
        )
        #expect(optedOut.mode == .original)
        #expect(optedOut.disabledByUser)
        #expect(optedOut.approvedTargetLanguage == nil)
    }

    @Test("Frame-0 restore state defers while awaiting extraction and resolves once real blocks arrive")
    func frameZeroRestoreDefersWhileAwaitingExtraction() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-restore-defer-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let db = try ReaderPodDatabase.atPath(tempURL.path)
        var article = makeArticleItem(id: "defer-1", articleID: "art-defer-1", canonicalURL: "https://example.com/defer-essay")
        article.progressLocatorID = "blk_10"
        article.progressRatio = 0.55
        let store = ReaderPodAppStore(database: db, seedItems: [article], apiBaseURL: nil, overrideOnboardingCompleted: true)
        let blocks = ArticleReaderView.computeDisplayBlocks(for: article)

        let awaiting = ArticleReaderView.resolveFrameZeroRestoreState(
            item: article,
            store: store,
            blocks: blocks,
            isAwaitingExtraction: true
        )
        #expect(awaiting.savedLocatorID == nil)
        #expect(awaiting.savedIndex == nil)

        let ready = ArticleReaderView.resolveFrameZeroRestoreState(
            item: article,
            store: store,
            blocks: blocks,
            isAwaitingExtraction: false
        )
        #expect(ready.savedLocatorID == "blk_10")
        #expect(ready.savedIndex == 10)
    }

    @Test("ReaderBlockHeightEngine produces deterministic heights across exit/reopen and bilingual mode")
    func readerBlockHeightEngineDeterminismAndBilingualGrowth() {
        let engine = ReaderBlockHeightEngine()
        let appearance = ReaderAppearanceSettings()
        let blocks: [ContentBlock] = [
            ContentBlock(locatorID: "p0", position: 0, blockType: "paragraph", plainText: "First paragraph with enough English prose to wrap across multiple lines on an iPhone screen."),
            ContentBlock(locatorID: "q1", position: 1, blockType: "blockquote", plainText: "A quoted insight that should also measure deterministically in TextKit 2."),
            ContentBlock(locatorID: "img2", position: 2, blockType: "image", plainText: "Figure 1", mediaRef: "https://example.com/chart.png"),
            ContentBlock(locatorID: "vid3", position: 3, blockType: "video", plainText: "", mediaRef: "https://example.com/clip.mp4"),
            ContentBlock(locatorID: "div4", position: 4, blockType: "divider", plainText: "")
        ]
        let spacingByID: [String: ReaderBlockSpacing] = [:]
        let width: CGFloat = 353

        let originalFirst = engine.premeasurePrefix(
            articleID: "art-det",
            blocks: blocks,
            prefixEndExclusive: blocks.count,
            contentWidth: width,
            appearance: appearance,
            languageMode: .original,
            targetLanguage: .zhHans,
            systemColorScheme: .light,
            spacingByID: spacingByID,
            imageHeightProvider: { url, contentW, maxH in
                url.absoluteString == "https://example.com/chart.png" ? min(maxH, contentW * 0.75) : nil
            }
        )
        let originalReopen = engine.premeasurePrefix(
            articleID: "art-det",
            blocks: blocks,
            prefixEndExclusive: blocks.count,
            contentWidth: width,
            appearance: appearance,
            languageMode: .original,
            targetLanguage: .zhHans,
            systemColorScheme: .light,
            spacingByID: spacingByID,
            imageHeightProvider: { url, contentW, maxH in
                url.absoluteString == "https://example.com/chart.png" ? min(maxH, contentW * 0.75) : nil
            }
        )
        #expect(originalFirst == originalReopen)
        #expect((originalFirst["p0"] ?? 0) > 20)
        #expect((originalFirst["q1"] ?? 0) > 20)
        #expect((originalFirst["img2"] ?? 0) == min(460, width * 0.75) + 22)
        #expect(originalFirst["vid3"] == 220)
        #expect(originalFirst["div4"] == 13)

        let bilingual = engine.premeasurePrefix(
            articleID: "art-det",
            blocks: blocks,
            prefixEndExclusive: blocks.count,
            contentWidth: width,
            appearance: appearance,
            languageMode: .bilingual,
            targetLanguage: .zhHans,
            systemColorScheme: .light,
            spacingByID: spacingByID,
            translatedTextProvider: { block in
                block.locatorID == "p0" ? "第一段包含足够长的中文译文，用于在双语模式下验证高度增加且保持确定性。" : block.plainText
            }
        )
        #expect((bilingual["p0"] ?? 0) > (originalFirst["p0"] ?? 0))
    }
}

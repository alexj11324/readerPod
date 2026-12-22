import Foundation
import Observation
import os
import ReaderPodCore
import SwiftUI
import Testing
#if canImport(UIKit)
import UIKit
#endif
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
        #if canImport(UIKit)
        // Pre-measured prose height must be byte-identical to the canonical live TextKit 2 measurement.
        let styleContext = ReaderParagraphStyleContext(appearance: appearance, systemColorScheme: .light)
        let canonicalP0 = TextKit2ParagraphView.measureHeight(
            text: blocks[0].plainText,
            font: styleContext.bodyFont,
            lineSpacing: CGFloat(appearance.lineSpacing),
            primaryColor: styleContext.primaryUIColor,
            paragraphRole: .prose,
            width: width
        )
        #expect(originalFirst["p0"] == canonicalP0)
        #endif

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

    @Test("setReadStatus(isRead: false) clears both in-memory item progress and GRDB local_article_reading_state while preserving language mode")
    func setReadStatusUnreadClearsLocalArticleReadingState() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-unread-clear-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var item = makeArticleItem(
            id: "queue-item-unread",
            articleID: "art-unread-101",
            canonicalURL: "https://example.com/long-essay-unread"
        )
        item.progressLocatorID = "blk_14"
        item.progressRatio = 0.75

        do {
            let db = try ReaderPodDatabase.atPath(tempURL.path)
            let store = ReaderPodAppStore(
                database: db,
                seedItems: [item],
                apiBaseURL: nil,
                overrideOnboardingCompleted: true
            )
            store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: item)
            store.saveArticleReadingProgress(for: item, locatorID: "blk_14", ratio: 0.75)

            #expect(store.savedReadingState(for: item)?.progressLocatorID == "blk_14")
            #expect(store.savedReadingState(for: item)?.progressRatio == 0.75)

            store.setReadStatus(itemID: item.id, isRead: false)

            let updatedItem = try #require(store.items.first(where: { $0.id == item.id }))
            #expect(updatedItem.progressLocatorID == nil)
            #expect(updatedItem.progressRatio == 0)

            let stateAfterUnread = store.savedReadingState(for: updatedItem)
            #expect(stateAfterUnread?.progressLocatorID == nil)
            #expect((stateAfterUnread?.progressRatio ?? 0) == 0)
            #expect(stateAfterUnread?.languageMode == "bilingual")
        }

        // Cold reopen from SQLite confirms neither primaryKey nor mirrored urlKey resurrected stale progress
        let reopenedDB = try ReaderPodDatabase.atPath(tempURL.path)
        let reopenedStore = ReaderPodAppStore(
            database: reopenedDB,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let coldItem = try #require(reopenedStore.items.first(where: { $0.id == item.id }))
        #expect(coldItem.progressLocatorID == nil)
        #expect(coldItem.progressRatio == 0)
        let coldState = reopenedStore.savedReadingState(for: coldItem)
        #expect(coldState?.progressLocatorID == nil)
        #expect((coldState?.progressRatio ?? 0) == 0)
        #expect(coldState?.languageMode == "bilingual")
    }

    @Test("Discover preview -> Save to Queue & deduplicateLibraryItems preserve reading state and language mode across dual articleID / id transitions")
    func discoverPreviewSaveAndDeduplicatePreserveDualKeyReadingState() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-dualkey-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let db = try ReaderPodDatabase.atPath(tempURL.path)
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )

        // Realistic Discover preview item: id starts with "preview-", while articleID is a real Discover UUID (not prefixed with "preview-")
        let previewItem = makeArticleItem(
            id: "preview-card-42",
            articleID: "disc-catalog-uuid-42",
            canonicalURL: "https://paulgraham.com/superlinear.html?utm_source=discover",
            blockCount: 10
        )
        store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: previewItem)
        store.saveArticleReadingProgress(for: previewItem, locatorID: "blk_6", ratio: 0.65)

        // 1. User taps Save to Queue inside reader while previewItem.progressLocatorID is still nil (unsaved struct)
        let savedQueueItem = store.savePreviewItemToQueue(previewItem, suppressBanner: true)
        #expect(savedQueueItem.progressLocatorID == "blk_6")
        #expect(abs(savedQueueItem.progressRatio - 0.65) < 0.001)
        let savedQueueState = store.savedReadingState(for: savedQueueItem)
        #expect(savedQueueState?.languageMode == "bilingual")
        #expect(savedQueueState?.targetLanguage == "zh-Hans")
        #expect(savedQueueState?.progressLocatorID == "blk_6")

        // 2. Cloud sync delivers a richer server-extracted copy with a brand-new server articleID and itemID;
        //    deduplicateLibraryItems picks the richer winner and must migrate loser's reading state & progress.
        let serverItem = makeArticleItem(
            id: "srv-lib-item-900",
            articleID: "srv-article-uuid-900",
            canonicalURL: "https://www.paulgraham.com/superlinear.html/",
            blockCount: 25
        )
        store.items.append(serverItem)
        store.deduplicateLibraryItems()

        #expect(store.items.count == 1)
        let deduplicated = try #require(store.items.first)
        #expect(deduplicated.articleID == "srv-article-uuid-900")
        #expect(deduplicated.progressLocatorID == "blk_6")
        #expect(abs(deduplicated.progressRatio - 0.65) < 0.001)

        let deduplicatedState = store.savedReadingState(for: deduplicated)
        #expect(deduplicatedState?.languageMode == "bilingual")
        #expect(deduplicatedState?.targetLanguage == "zh-Hans")
        #expect(deduplicatedState?.progressLocatorID == "blk_6")
        #expect(abs((deduplicatedState?.progressRatio ?? 0) - 0.65) < 0.001)

        // 3. Also verify savePreviewItemToQueue when a matching item with a different articleID already exists in .inbox
        let existingInbox = makeArticleItem(
            id: "inbox-rss-1",
            articleID: "rss-art-1",
            canonicalURL: "https://example.com/dual-existing",
            blockCount: 12
        )
        var inboxCopy = existingInbox
        inboxCopy.state = .inbox
        store.items.append(inboxCopy)

        let previewForExisting = makeArticleItem(
            id: "preview-card-99",
            articleID: "disc-uuid-99",
            canonicalURL: "https://example.com/dual-existing",
            blockCount: 12
        )
        store.saveArticleLanguageMode(.fullTranslation, targetLanguage: .zhHans, for: previewForExisting)
        store.saveArticleReadingProgress(for: previewForExisting, locatorID: "blk_4", ratio: 0.35)

        let promotedExisting = store.savePreviewItemToQueue(previewForExisting, suppressBanner: true)
        #expect(promotedExisting.id == "inbox-rss-1")
        #expect(promotedExisting.state == .queue)
        #expect(promotedExisting.progressLocatorID == "blk_4")
        #expect(abs(promotedExisting.progressRatio - 0.35) < 0.001)
        #expect(store.savedReadingState(for: promotedExisting)?.languageMode == "fullTranslation")
    }

    @Test("deduplicateLibraryItems emits privacy-safe library_duplicate_detected only when duplicates collapse")
    func deduplicateLibraryItemsEmitsLibraryDuplicateDetectedTelemetryOnlyWhenDuplicatesCollapse() throws {
        final class RecordingSink: ReliabilityTelemetrySink {
            private let lock = OSAllocatedUnfairLock<[(String, [String: ReliabilityPropertyValue])]>(initialState: [])
            func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
                lock.withLock { $0.append((event, properties)) }
            }
            var events: [(String, [String: ReliabilityPropertyValue])] {
                lock.withLock { $0 }
            }
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-dedup-telemetry-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let db = try ReaderPodDatabase.atPath(tempURL.path)
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let sink = RecordingSink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )

        let itemA = makeArticleItem(
            id: "dup-item-a",
            articleID: "dup-art-a",
            canonicalURL: "https://private.example.com/secret-post?utm_source=feed",
            blockCount: 4
        )
        let itemB = makeArticleItem(
            id: "dup-item-b",
            articleID: "dup-art-b",
            canonicalURL: "https://private.example.com/secret-post/",
            blockCount: 16
        )
        store.items = [itemA, itemB]

        store.deduplicateLibraryItems(trigger: "cloud_sync", telemetry: emitter)

        #expect(store.items.count == 1)
        #expect(sink.events.count == 1)
        let (eventName, props) = try #require(sink.events.first)
        #expect(eventName == "library_duplicate_detected")
        #expect(props["duplicates_removed"] == .int(1))
        #expect(props["trigger"] == .string("cloud_sync"))
        #expect(props["item_count"] == .int(1))
        for value in props.values {
            if let text = value.stringValue {
                #expect(!text.contains("private.example.com"))
                #expect(!text.contains("secret-post"))
                #expect(!text.contains("Followers"))
            }
        }

        // Re-running when no duplicates exist must emit zero additional events
        store.deduplicateLibraryItems(trigger: "cloud_sync", telemetry: emitter)
        #expect(sink.events.count == 1)
    }
}

@Suite("Reader Zero-Jump Data Layer Caches & Observation Isolation")
struct ReaderZeroJumpDataLayerTests {
    @Test("ImageAspectRatioCache persists to disk off-MainActor, enforces LRU cap, and computes exact Frame-0 fittedHeight")
    @MainActor
    func imageAspectRatioCachePersistenceLRUAndExactFittedHeight() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("image-aspect-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let landscapeURL = try #require(URL(string: "https://cdn.example.com/chart-1200x900.png"))
        let tallPortraitURL = try #require(URL(string: "https://cdn.example.com/tall-1000x2500.png"))
        let evictedURL = try #require(URL(string: "https://cdn.example.com/oldest-800x400.png"))
        let newerURL = try #require(URL(string: "https://cdn.example.com/newer-1600x800.png"))

        let cache = ImageAspectRatioCache(
            fileURL: tempFile,
            maxEntries: 3,
            debounceInterval: .milliseconds(80)
        )
        cache.record(pixelSize: CGSize(width: 800, height: 400), for: evictedURL)
        cache.record(pixelSize: CGSize(width: 1200, height: 900), for: landscapeURL)
        cache.record(pixelSize: CGSize(width: 1000, height: 2500), for: tallPortraitURL)

        // Touch landscape & tallPortrait, then insert a 4th item -> evictedURL (LRU) must be evicted
        #expect(cache.fittedHeight(for: landscapeURL, contentWidth: 360, maxHeight: 460) == 270)
        #expect(cache.fittedHeight(for: tallPortraitURL, contentWidth: 360, maxHeight: 460) == 460)
        cache.record(pixelSize: CGSize(width: 1600, height: 800), for: newerURL)

        #expect(cache.pixelSize(for: evictedURL) == nil)
        #expect(cache.fittedHeight(for: newerURL, contentWidth: 360, maxHeight: 460) == 180)

        // Before debounce fires, flush explicitly and verify off-MainActor disk persistence + round-trip reload
        await cache.flushPendingPersistence()
        let metrics = await cache.persistedWriteMetricsForTesting()
        #expect(metrics.writes >= 1)
        #expect(metrics.lastWriteOffMain)

        let reloaded = ImageAspectRatioCache(fileURL: tempFile, maxEntries: 3)
        #expect(reloaded.pixelSize(for: evictedURL) == nil)
        #expect(reloaded.fittedHeight(for: landscapeURL, contentWidth: 360, maxHeight: 460) == 270)
        #expect(reloaded.fittedHeight(for: tallPortraitURL, contentWidth: 360, maxHeight: 460) == 460)
        #expect(reloaded.fittedHeight(for: newerURL, contentWidth: 360, maxHeight: 460) == 180)

        #if canImport(UIKit)
        // Verify NaturalFitRemoteImage reserves exact fittedHeight on Frame 0 before image load completes
        let uncachedURL = try #require(URL(string: "https://cdn.example.com/never-seen.png"))
        let hostCached = UIHostingController(
            rootView: NaturalFitRemoteImage(url: landscapeURL, maxHeight: 460, aspectRatioCache: reloaded)
        )
        let cachedMeasured = hostCached.sizeThatFits(in: CGSize(width: 360, height: 1000))
        #expect(abs(cachedMeasured.height - 270) < 0.5)

        let hostTall = UIHostingController(
            rootView: NaturalFitRemoteImage(url: tallPortraitURL, maxHeight: 460, aspectRatioCache: reloaded)
        )
        let tallMeasured = hostTall.sizeThatFits(in: CGSize(width: 360, height: 1000))
        #expect(abs(tallMeasured.height - 460) < 0.5)

        let hostUncached = UIHostingController(
            rootView: NaturalFitRemoteImage(url: uncachedURL, maxHeight: 460, aspectRatioCache: reloaded)
        )
        let uncachedMeasured = hostUncached.sizeThatFits(in: CGSize(width: 360, height: 1000))
        #expect(abs(uncachedMeasured.height - 200) < 0.5)

        // Verify RemoteImageCache.seedMemoryCache populates ImageAspectRatioCache.shared automatically
        let seededURL = try #require(URL(string: "https://cdn.example.com/seeded-\(UUID().uuidString).png"))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let seededImage = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300), format: format).image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        }
        RemoteImageCache.shared.seedMemoryCache(seededImage, for: seededURL)
        #expect(ImageAspectRatioCache.shared.fittedHeight(for: seededURL, contentWidth: 320, maxHeight: 460) == 240)
        #endif
    }

    @Test("LiveTranslationCache isolates @Observable invalidation per locator slot, coalesces persistence off-MainActor, and defers off-screen title batches")
    @MainActor
    func liveTranslationCachePerSlotIsolationDebouncedPersistenceAndTitleDeferral() async throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("live-translation-slot-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(80),
            migrateLegacyUserDefaults: false
        )
        let blockA = ContentBlock(locatorID: "blk_a", position: 0, blockType: "paragraph", plainText: "First paragraph.")
        let blockB = ContentBlock(locatorID: "blk_b", position: 1, blockType: "paragraph", plainText: "Second paragraph.")

        let slotAInvalidations = OSAllocatedUnfairLock<Int>(initialState: 0)
        let slotBInvalidations = OSAllocatedUnfairLock<Int>(initialState: 0)

        let initialA = withObservationTracking {
            cache.translatedText(for: blockA, targetLanguage: .zhHans)
        } onChange: {
            slotAInvalidations.withLock { $0 += 1 }
        }
        #expect(initialA == nil)

        let initialB = withObservationTracking {
            cache.translatedText(for: blockB, targetLanguage: .zhHans)
        } onChange: {
            slotBInvalidations.withLock { $0 += 1 }
        }
        #expect(initialB == nil)

        // Streaming deltas + final commit on block B MUST invalidate ONLY observer B (0 invalidations on observer A!)
        cache.recordStreamingDeltaForTesting(locatorID: "blk_b", text: "第二段（流式", targetLanguage: .zhHans)
        #expect(slotBInvalidations.withLock { $0 } == 1)
        #expect(slotAInvalidations.withLock { $0 } == 0)
        #expect(cache.isStreaming(block: blockB, targetLanguage: .zhHans))

        cache.commitTranslationForTesting(locatorID: "blk_b", text: "第二段完整译文。", targetLanguage: .zhHans)
        #expect(slotAInvalidations.withLock { $0 } == 0)
        #expect(!cache.isStreaming(block: blockB, targetLanguage: .zhHans))
        #expect(cache.committedTranslatedText(for: blockB, targetLanguage: .zhHans) == "第二段完整译文。")

        // Rapid commits within the debounce window must NOT perform synchronous MainActor disk writes
        for idx in 2..<8 {
            cache.commitTranslationForTesting(locatorID: "blk_\(idx)", text: "第\(idx)段译文", targetLanguage: .zhHans)
        }
        let immediateMetrics = await cache.persistedWriteMetricsForTesting()
        #expect(immediateMetrics.writes == 0)
        #expect(slotAInvalidations.withLock { $0 } == 0)

        // Now write to block A -> observer A fires once!
        cache.commitTranslationForTesting(locatorID: "blk_a", text: "第一段完整译文。", targetLanguage: .zhHans)
        #expect(slotAInvalidations.withLock { $0 } == 1)

        // Wait for the single debounced background actor write to land -> 8 commits coalesced into 1 off-MainActor write
        var settledMetrics = await cache.persistedWriteMetricsForTesting()
        for _ in 0..<40 where settledMetrics.writes == 0 {
            try await Task.sleep(for: .milliseconds(25))
            settledMetrics = await cache.persistedWriteMetricsForTesting()
        }
        #expect(settledMetrics.writes == 1)
        #expect(settledMetrics.lastWriteOffMain)

        let reloaded = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(80),
            migrateLegacyUserDefaults: false
        )
        #expect(reloaded.committedTranslatedText(for: blockA, targetLanguage: .zhHans) == "第一段完整译文。")
        #expect(reloaded.committedTranslatedText(for: blockB, targetLanguage: .zhHans) == "第二段完整译文。")

        // Title deferral: near top (anchorIndex <= 3) puts title in Batch 0; deep in article (anchorIndex > 3) puts title in trailing batch
        let sampleBlocks = (0..<6).map { idx in
            ContentBlock(locatorID: "blk_\(idx)", position: idx, blockType: "paragraph", plainText: "Body block \(idx)")
        }
        let topBatches = LiveTranslationCache.makeTranslationBatches(
            untranslatedBlocks: sampleBlocks,
            needsTitleTranslation: true,
            titleLocatorID: "__title__",
            trimmedTitle: "Deep Dive Title",
            anchorIndex: 2
        )
        #expect(topBatches.first?.first?.locator_id == "__title__")

        let deepBatches = LiveTranslationCache.makeTranslationBatches(
            untranslatedBlocks: sampleBlocks,
            needsTitleTranslation: true,
            titleLocatorID: "__title__",
            trimmedTitle: "Deep Dive Title",
            anchorIndex: 5
        )
        #expect(deepBatches.first?.first?.locator_id == "blk_0")
        #expect(deepBatches.last?.map(\.locator_id) == ["__title__"])
    }

    #if canImport(UIKit)
    @Test("ReaderContentBlockView preserves exact UITextView instance across TTS active <-> inactive transitions")
    @MainActor
    func readerContentBlockViewPreservesUITextViewIdentityAcrossTTSTransitions() throws {
        let block = ContentBlock(
            locatorID: "blk_tts_stable",
            position: 0,
            blockType: "paragraph",
            plainText: "A continuous TextKit 2 paragraph should never destroy or recreate its UITextView when TTS enters or leaves."
        )
        let tick = AudioPlaybackTickState()
        tick.spokenTrack = .original
        tick.spokenText = block.plainText
        tick.activeSpokenRange = NSRange(location: 0, length: 12)
        tick.activeWordRange = NSRange(location: 2, length: 10)

        func makeBlockView(isActive: Bool) -> ReaderContentBlockView {
            ReaderContentBlockView(
                block: block,
                languageMode: .original,
                targetLanguage: .zhHans,
                appearance: ReaderAppearanceSettings(),
                annotation: nil,
                isAudioPlayingBlock: isActive,
                isPlayingAudio: isActive,
                audioTickState: isActive ? tick : nil,
                isCenteredAudioPreview: false,
                followsSpokenLine: true,
                isCitationFlash: false,
                onQuickHighlight: { _, _, _ in },
                onEditNote: { _, _ in },
                onCopyText: {},
                onAskFolio: { _ in },
                onRemoveHighlight: {},
                onListenFromHere: {}
            )
        }

        func firstTextView(in root: UIView) -> UITextView? {
            if let tv = root as? UITextView { return tv }
            for sub in root.subviews {
                if let found = firstTextView(in: sub) { return found }
            }
            return nil
        }

        let host = UIHostingController(rootView: makeBlockView(isActive: false))
        let frame = CGRect(x: 0, y: 0, width: 360, height: 400)
        let window = UIWindow(frame: frame)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.view.frame = frame
        host.view.layoutIfNeeded()

        let textViewBefore = try #require(firstTextView(in: host.view))
        let idBefore = ObjectIdentifier(textViewBefore)

        host.rootView = makeBlockView(isActive: true)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let textViewDuring = try #require(firstTextView(in: host.view))
        #expect(ObjectIdentifier(textViewDuring) == idBefore)

        host.rootView = makeBlockView(isActive: false)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let textViewAfter = try #require(firstTextView(in: host.view))
        #expect(ObjectIdentifier(textViewAfter) == idBefore)
    }
    #endif
}

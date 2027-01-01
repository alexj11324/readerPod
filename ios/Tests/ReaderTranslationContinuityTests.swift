import Foundation
import Observation
import os
import ReaderPodCore
import SQLite3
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

// MARK: - Deterministic Ordered Reveal, Preemptive Scroll Pivot & Stall Timeout Tests

private actor CancellationSafeGate {
    private var isOpen = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private(set) var cancellationCount = 0

    func wait() async throws {
        if isOpen { return }
        try Task.checkCancellation()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if isOpen {
                    continuation.resume()
                } else if Task.isCancelled {
                    cancellationCount += 1
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters[id] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    func open() {
        isOpen = true
        let pending = waiters.values
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        if let continuation = waiters.removeValue(forKey: id) {
            cancellationCount += 1
            continuation.resume(throwing: CancellationError())
        }
    }
}

private actor SignalLatch {
    private var fired = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        guard !fired else { return }
        fired = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        if fired { return }
        await withCheckedContinuation { continuation in
            if fired {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }
}

private struct MockEdgeBatchRequestBody: Decodable {
    struct Block: Decodable {
        let locator_id: String
        let text: String
    }
    let target_lang: String
    let article_id: String?
    let article_title: String?
    let article_context: String?
    let blocks: [Block]
}

private final class MockTranslationNetworkTransport: LiveTranslationCache.NetworkTransport, @unchecked Sendable {
    typealias SSEHandler = @Sendable (
        _ locatorIDs: [String],
        _ request: URLRequest,
        _ onResponse: @Sendable (URLResponse) async throws -> Bool,
        _ onEvent: @Sendable (SSEEvent) async throws -> Bool
    ) async throws -> Void

    typealias JSONHandler = @Sendable (
        _ locatorIDs: [String],
        _ request: URLRequest
    ) async throws -> (Data, URLResponse)

    struct Telemetry: Sendable {
        var sseBatches: [[String]] = []
        var cancelledSSEBatches: [[String]] = []
        var jsonBatches: [[String]] = []
        var sseTimeouts: [TimeInterval] = []
        var jsonTimeouts: [TimeInterval] = []
        var sseArticleIDs: [String] = []
        var sseArticleContexts: [String] = []
    }

    private let state = OSAllocatedUnfairLock<Telemetry>(initialState: Telemetry())
    private let sseHandler: SSEHandler
    private let jsonHandler: JSONHandler
    private let token: @Sendable () -> String?

    init(
        token: @escaping @Sendable () -> String? = { "test-bearer-token" },
        sseHandler: @escaping SSEHandler,
        jsonHandler: @escaping JSONHandler = { locatorIDs, request in
            let url = request.url ?? URL(string: "https://example.com/v1/translations/blocks")!
            let http = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(), http)
        }
    ) {
        self.sseHandler = sseHandler
        self.jsonHandler = jsonHandler
        self.token = token
    }

    var telemetry: Telemetry {
        state.withLock { $0 }
    }

    static func okHTTPResponse(for request: URLRequest, contentType: String = "text/event-stream") -> HTTPURLResponse {
        let url = request.url ?? URL(string: "https://example.com/v1/translations/blocks/stream")!
        return HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": contentType]
        )!
    }

    static func rateLimitedHTTPResponse(for request: URLRequest, retryAfterSeconds: String = "1") -> HTTPURLResponse {
        let url = request.url ?? URL(string: "https://example.com/v1/translations/blocks/stream")!
        return HTTPURLResponse(
            url: url,
            statusCode: 429,
            httpVersion: nil,
            headerFields: ["Retry-After": retryAfterSeconds]
        )!
    }

    static func sseBlockEvent(locatorID: String, translatedText: String) -> SSEEvent {
        let payload = "{\"type\":\"block\",\"locator_id\":\"\(locatorID)\",\"translated_text\":\"\(translatedText)\"}"
        return SSEEvent(event: "block", data: payload)
    }

    static func sseDeltaEvent(locatorID: String, translatedText: String) -> SSEEvent {
        let payload = "{\"type\":\"delta\",\"locator_id\":\"\(locatorID)\",\"translated_text\":\"\(translatedText)\"}"
        return SSEEvent(event: "delta", data: payload)
    }

    static func sseDoneEvent() -> SSEEvent {
        SSEEvent(event: "done", data: "{\"type\":\"done\"}")
    }

    static func jsonResponseData(pairs: [(String, String)]) throws -> Data {
        let blocks = pairs.map { ["locator_id": $0.0, "translated_text": $0.1] }
        return try JSONSerialization.data(withJSONObject: ["blocks": blocks])
    }

    private static func decodeRequestBody(from request: URLRequest) -> MockEdgeBatchRequestBody? {
        guard let body = request.httpBody else { return nil }
        return try? JSONDecoder().decode(MockEdgeBatchRequestBody.self, from: body)
    }

    private static func decodeLocatorIDs(from request: URLRequest) -> [String] {
        decodeRequestBody(from: request)?.blocks.map(\.locator_id) ?? []
    }

    func streamSSE(
        for request: URLRequest,
        onHeaders: @Sendable (URLResponse) async -> Void,
        onResponse: @Sendable (URLResponse) async throws -> Bool,
        onEvent: @Sendable (SSEEvent) async throws -> Bool
    ) async throws {
        let decoded = Self.decodeRequestBody(from: request)
        let locators = decoded?.blocks.map(\.locator_id) ?? []
        state.withLock {
            $0.sseBatches.append(locators)
            $0.sseTimeouts.append(request.timeoutInterval)
            if let articleID = decoded?.article_id {
                $0.sseArticleIDs.append(articleID)
            }
            if let ctx = decoded?.article_context {
                $0.sseArticleContexts.append(ctx)
            }
        }
        do {
            try await sseHandler(locators, request, { response in
                await onHeaders(response)
                return try await onResponse(response)
            }, onEvent)
        } catch is CancellationError {
            state.withLock { $0.cancelledSSEBatches.append(locators) }
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            state.withLock { $0.cancelledSSEBatches.append(locators) }
            throw urlError
        }
    }

    func fetchData(
        for request: URLRequest, shouldRetry: @escaping @Sendable () async -> Bool
    ) async throws -> (Data, URLResponse) {
        let locators = Self.decodeLocatorIDs(from: request)
        state.withLock {
            $0.jsonBatches.append(locators)
            $0.jsonTimeouts.append(request.timeoutInterval)
        }
        return try await jsonHandler(locators, request)
    }

    func bearerToken() async -> String? { token() }
}

@Suite("LiveTranslationCache Ordered Reveal, Scroll Pivot & Stall Guard Tests")
@MainActor
struct LiveTranslationCacheOrderedRevealAndPivotTests {
    private func makeBlocks(count: Int, prefix: String = "p") -> [ContentBlock] {
        (0..<count).map { idx in
            ContentBlock(
                locatorID: "\(prefix)\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "English paragraph number \(idx) with sufficient prose to trigger live translation."
            )
        }
    }

    private func makeTempCacheURL(_ tag: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("live-translation-\(tag)-\(UUID().uuidString).json")
    }

    @Test("Parallel batches where Batch 1 finishes before Batch 0 reveal Batch 0 (p0..p3) strictly before Batch 1 (p4..p7)")
    func parallelBatchesRevealTopDownWhenBatch1FinishesFirst() async throws {
        let tempFile = makeTempCacheURL("parallel-order")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Gate = CancellationSafeGate()
        let batch1Finished = SignalLatch()
        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.first == "p0" {
                try await batch0Gate.wait()
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "中文-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            } else {
                // Batch 1 arrives immediately and also attempts a streaming delta (must be suppressed!)
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseDeltaEvent(locatorID: id, translatedText: "流式-\(id)"))
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "中文-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
                await batch1Finished.signal()
            }
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 8)

        let revealOrder = OSAllocatedUnfairLock<[String]>(initialState: [])
        for block in blocks {
            let locatorID = block.locatorID
            withObservationTracking {
                _ = cache.committedTranslatedText(for: block, targetLanguage: .zhHans)
            } onChange: {
                revealOrder.withLock { list in
                    if !list.contains(locatorID) { list.append(locatorID) }
                }
            }
        }

        let worker = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-parallel",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        // Wait until Batch 1 has completely finished streaming while Batch 0 is still gated.
        await batch1Finished.wait()
        await Task.yield()

        // While Batch 0 is still pending, Batch 1 (p4..p7) MUST NOT appear in visible slots or streaming deltas!
        for idx in 4..<8 {
            #expect(cache.translatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
            #expect(!cache.isStreaming(block: blocks[idx], targetLanguage: .zhHans))
        }

        // Now release Batch 0 -> p0..p3 commit first, immediately followed by buffered p4..p7!
        await batch0Gate.open()
        await worker.value
        for _ in 0..<10 { await Task.yield() }

        for idx in 0..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "中文-p\(idx)")
        }
        let observed = revealOrder.withLock { $0 }
        #expect(observed == ["p0", "p1", "p2", "p3", "p4", "p5", "p6", "p7"])
    }

    @Test("Out-of-order SSE blocks within a single batch ([b2, b0, b1]) commit strictly b0 -> b1 -> b2")
    func outOfOrderSSEBlocksWithinSingleBatchRevealTopDown() async throws {
        let tempFile = makeTempCacheURL("within-batch-order")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let b2Sent = SignalLatch()
        let releaseB0 = CancellationSafeGate()
        let b0Sent = SignalLatch()
        let releaseB1 = CancellationSafeGate()

        let transport = MockTranslationNetworkTransport { _, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDeltaEvent(locatorID: "b2", translatedText: "流式-b2"))
            _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: "b2", translatedText: "译-b2"))
            await b2Sent.signal()

            try await releaseB0.wait()
            _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: "b0", translatedText: "译-b0"))
            await b0Sent.signal()

            try await releaseB1.wait()
            _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: "b1", translatedText: "译-b1"))
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 3, prefix: "b")

        let worker = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-single-batch",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "b0",
                sourceLanguage: "en"
            )
        }

        // After b2 arrives out-of-order, NOTHING may be painted yet (not even b2's streaming delta).
        await b2Sent.wait()
        await Task.yield()
        #expect(cache.translatedText(for: blocks[2], targetLanguage: .zhHans) == nil)
        #expect(!cache.isStreaming(block: blocks[2], targetLanguage: .zhHans))

        // After b0 arrives, ONLY b0 is visible; b2 still waits for b1.
        await releaseB0.open()
        await b0Sent.wait()
        await Task.yield()
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "译-b0")
        #expect(cache.committedTranslatedText(for: blocks[1], targetLanguage: .zhHans) == nil)
        #expect(cache.committedTranslatedText(for: blocks[2], targetLanguage: .zhHans) == nil)

        // After b1 arrives, both b1 and buffered b2 commit immediately.
        await releaseB1.open()
        await worker.value
        #expect(cache.committedTranslatedText(for: blocks[1], targetLanguage: .zhHans) == "译-b1")
        #expect(cache.committedTranslatedText(for: blocks[2], targetLanguage: .zhHans) == "译-b2")
    }

    @Test("Total or partial failure of Batch 0 never deadlocks buffered Batch 1")
    func batch0FailureDoesNotDeadlockBatch1() async throws {
        let tempFile = makeTempCacheURL("non-deadlock")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch1Done = SignalLatch()
        let releaseBatch0Failure = CancellationSafeGate()

        let transport = MockTranslationNetworkTransport(
            sseHandler: { locators, request, onResponse, onEvent in
                if locators.first == "p0" {
                    try await releaseBatch0Failure.wait()
                    throw URLError(.networkConnectionLost)
                }
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
                await batch1Done.signal()
            },
            jsonHandler: { _, request in
                let url = request.url ?? URL(string: "https://example.com/v1/translations/blocks")!
                return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
            }
        )

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 8)

        let worker = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-fail-batch0",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch1Done.wait()
        await Task.yield()
        #expect(cache.committedTranslatedText(for: blocks[4], targetLanguage: .zhHans) == nil)

        // Batch 0 fails both SSE and JSON fallback -> Batch 1 MUST flush immediately without deadlock!
        await releaseBatch0Failure.open()
        await worker.value

        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == nil)
        for idx in 4..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "译-p\(idx)")
        }
    }

    @Test("Preemptive scroll pivot immediately cancels stalled off-screen Batch 0 and translates visible p10..p13 without waiting")
    func preemptiveScrollPivotCancelsStalledBatch0Immediately() async throws {
        let tempFile = makeTempCacheURL("scroll-pivot")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Started = SignalLatch()
        let batch0StallGate = CancellationSafeGate()
        let batch1StallGate = CancellationSafeGate()

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.first == "p0" {
                await batch0Started.signal()
                // Simulates a 38-second Vertex AI stall: never opens unless cancelled!
                try await batch0StallGate.wait()
            } else if locators.first == "p4" {
                try await batch1StallGate.wait()
            } else {
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "即时-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            }
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(15)
        )
        let blocks = makeBlocks(count: 14)

        let initialTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-pivot",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch0Started.wait()

        // User scrolls down to p10 while Batch 0 is stalled -> MUST cancel stale Batch 0 immediately!
        let clock = ContinuousClock()
        let start = clock.now
        await cache.requestArticleTranslation(
            articleID: "art-pivot",
            blocks: blocks,
            targetLanguage: .zhHans,
            articleTitle: "",
            priorityLocatorID: "p10",
            sourceLanguage: "en"
        )
        await initialTask.value
        let elapsed = clock.now - start

        #expect(elapsed < .seconds(2), "Scroll pivot must never wait behind a stalled off-screen batch")
        #expect(await batch0StallGate.cancellationCount >= 1)
        #expect(transport.telemetry.cancelledSSEBatches.contains(["p0", "p1", "p2", "p3"]))
        for idx in 10..<14 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "即时-p\(idx)")
        }
        // Stale off-screen p0..p3 remain untranslated (no above-viewport CLS)
        for idx in 0..<4 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }
        #expect(!cache.hasFailed(articleID: "art-pivot", targetLanguage: .zhHans))
    }

    @Test("Buffered prefetch reuse on scroll pivot flushes p4..p7 instantaneously without re-fetching and without above-viewport CLS")
    func scrollPivotReusesBufferedBatch1WithoutRefetchOrAboveViewportCLS() async throws {
        let tempFile = makeTempCacheURL("pivot-reuse")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0StallGate = CancellationSafeGate()
        let batch0Started = SignalLatch()
        let batch1Buffered = SignalLatch()

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.first == "p0" {
                await batch0Started.signal()
                try await batch0StallGate.wait()
            } else {
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "预取-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
                if locators.first == "p4" {
                    await batch1Buffered.signal()
                }
            }
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(15)
        )
        let blocks = makeBlocks(count: 12)

        let initialTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-pivot-reuse",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch0Started.wait()
        await batch1Buffered.wait()
        await Task.yield()

        // Batch 1 (p4..p7) is buffered, NOT yet committed because Batch 0 is stalled.
        #expect(cache.committedTranslatedText(for: blocks[4], targetLanguage: .zhHans) == nil)

        // User scrolls to p4 -> buffered p4..p7 must flush immediately without being re-fetched!
        let scrollTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-pivot-reuse",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p4",
                sourceLanguage: "en"
            )
        }
        await scrollTask.value
        await initialTask.value

        // p4..p7 committed from buffer, p8..p11 fetched cleanly in Cycle 2, and p0..p3 never committed!
        for idx in 4..<12 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "预取-p\(idx)")
        }
        for idx in 0..<4 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }
        let p4Requests = transport.telemetry.sseBatches.filter { $0.contains("p4") }
        #expect(p4Requests.count == 1, "Buffered p4..p7 must NOT be re-fetched after scroll pivot")
    }

    @Test("Micro-scroll inside active frontier Batch 0 does NOT cancel in-flight Batch 0")
    func microScrollInsideFrontierBatchDoesNotCancel() async throws {
        let tempFile = makeTempCacheURL("micro-scroll")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Started = SignalLatch()
        let releaseBatch0 = CancellationSafeGate()

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.first == "p0" {
                await batch0Started.signal()
                try await releaseBatch0.wait()
            }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "微滚-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 8)

        let initialTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-micro",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch0Started.wait()

        // User scrolls slightly from p0 to p1 — p1 is STILL inside active frontier Batch 0 [p0..p3].
        let microScrollTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-micro",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p1",
                sourceLanguage: "en"
            )
        }
        for _ in 0..<5 { await Task.yield() }

        // Batch 0 MUST NOT have been cancelled!
        #expect(await releaseBatch0.cancellationCount == 0)
        #expect(transport.telemetry.cancelledSSEBatches.isEmpty)

        await releaseBatch0.open()
        await microScrollTask.value
        await initialTask.value

        #expect(transport.telemetry.cancelledSSEBatches.isEmpty)
        for idx in 0..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "微滚-p\(idx)")
        }
    }

    @Test("A rejected streaming admission is not treated as a stall or fetched via JSON again")
    func rejectedStreamAdmissionDoesNotFetchJSON() async throws {
        let tempFile = makeTempCacheURL("rejected-admission")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let transport = MockTranslationNetworkTransport { _, request, onResponse, _ in
            let url = try #require(request.url)
            let rejection = try #require(HTTPURLResponse(
                url: url, statusCode: 402, httpVersion: nil, headerFields: nil
            ))
            _ = try await onResponse(rejection)
        }
        let cache = LiveTranslationCache(
            cacheFileURL: tempFile, migrateLegacyUserDefaults: false, networkTransport: transport
        )
        await cache.requestArticleTranslation(
            articleID: "art-rejected-admission", blocks: makeBlocks(count: 1),
            targetLanguage: .zhHans, articleTitle: "", sourceLanguage: "en"
        )
        #expect(transport.telemetry.sseBatches == [["p0"]])
        #expect(transport.telemetry.jsonBatches.isEmpty)
    }

    @Test("Client first-block stall timeout aborts hung SSE stream promptly, verifies 25s/20s timeouts, and falls back cleanly to JSON")
    func clientFirstBlockStallTimeoutAbortsHungSSEAndFallsBackToJSON() async throws {
        let tempFile = makeTempCacheURL("stall-timeout")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let hungStreamGate = CancellationSafeGate()
        let transport = MockTranslationNetworkTransport(
            sseHandler: { _, request, onResponse, _ in
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                // Accepts 200 OK headers but sends 0 blocks forever until stall timeout cancels it!
                try await hungStreamGate.wait()
            },
            jsonHandler: { locators, request in
                let data = try MockTranslationNetworkTransport.jsonResponseData(
                    pairs: locators.map { ($0, "回退-\($0)") }
                )
                return (data, MockTranslationNetworkTransport.okHTTPResponse(for: request, contentType: "application/json"))
            }
        )

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .milliseconds(50)
        )
        let blocks = makeBlocks(count: 3)

        let clock = ContinuousClock()
        let start = clock.now
        await cache.requestArticleTranslation(
            articleID: "art-stall-fallback",
            blocks: blocks,
            targetLanguage: .zhHans,
            articleTitle: "",
            priorityLocatorID: "p0",
            sourceLanguage: "en"
        )
        let elapsed = clock.now - start

        #expect(elapsed < .seconds(2), "50ms stall timeout must abort hung SSE stream promptly")
        #expect(await hungStreamGate.cancellationCount >= 1)
        #expect(transport.telemetry.sseTimeouts == [LiveTranslationCache.defaultSSETimeoutInterval])
        #expect(LiveTranslationCache.defaultSSETimeoutInterval == 25)
        #expect(transport.telemetry.jsonTimeouts == [LiveTranslationCache.defaultJSONFallbackTimeoutInterval])
        #expect(LiveTranslationCache.defaultJSONFallbackTimeoutInterval == 20)
        #expect(transport.telemetry.jsonBatches == [["p0", "p1", "p2"]])
        for idx in 0..<3 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "回退-p\(idx)")
        }
        #expect(!cache.hasFailed(articleID: "art-stall-fallback", targetLanguage: .zhHans))
    }

    @Test("ReaderScrollMetrics.hasVisibleUntranslatedProse observes only visible block slots so toolbar spinner stops as soon as visible blocks commit")
    func visibleUntranslatedProseObservesVisibleSlotsOnly() {
        let tempFile = makeTempCacheURL("visible-spinner-obs")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false
        )
        let blocks = makeBlocks(count: 10)
        let metrics = ReaderScrollMetrics()
        metrics.viewportHeight = 844
        metrics.scrollOffsetY = 0
        metrics.blockFrames = [
            "p0": ReaderBlockVerticalFrame(locatorID: "p0", minY: 140, maxY: 360),
            "p1": ReaderBlockVerticalFrame(locatorID: "p1", minY: 380, maxY: 620)
        ]

        let invalidations = OSAllocatedUnfairLock<Int>(initialState: 0)
        let initiallyUntranslated = withObservationTracking {
            metrics.hasVisibleUntranslatedProse(
                blocks: blocks,
                targetLanguage: .zhHans,
                fallbackLocatorID: "p0",
                cache: cache
            )
        } onChange: {
            invalidations.withLock { $0 += 1 }
        }
        #expect(initiallyUntranslated == true)

        // Committing off-screen lookahead p6 must NOT invalidate the toolbar spinner observation!
        cache.commitTranslationForTesting(locatorID: "p6", text: "屏外译文", targetLanguage: .zhHans)
        #expect(invalidations.withLock { $0 } == 0)

        // Committing visible p0 invalidates observation; once p1 also commits, spinner returns false even while p2..p9 remain untranslated!
        cache.commitTranslationForTesting(locatorID: "p0", text: "首段译文", targetLanguage: .zhHans)
        #expect(invalidations.withLock { $0 } == 1)

        cache.commitTranslationForTesting(locatorID: "p1", text: "次段译文", targetLanguage: .zhHans)
        #expect(
            metrics.hasVisibleUntranslatedProse(
                blocks: blocks,
                targetLanguage: .zhHans,
                fallbackLocatorID: "p0",
                cache: cache
            ) == false
        )
    }

    @Test("HTTP 429 retry on Batch 0 holds buffered Batch 1 until retried Batch 0 succeeds in strict top-down order")
    func rateLimitRetryOnBatch0HoldsBatch1UntilRetrySucceeds() async throws {
        let tempFile = makeTempCacheURL("429-retry-order")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let batch0RetryStarted = SignalLatch()
        let releaseBatch0Retry = CancellationSafeGate()
        let batch1Buffered = SignalLatch()

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            if locators.first == "p0" {
                let attempt = batch0Attempts.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    _ = try await onResponse(MockTranslationNetworkTransport.rateLimitedHTTPResponse(for: request, retryAfterSeconds: "1"))
                    return
                }
                await batch0RetryStarted.signal()
                try await releaseBatch0Retry.wait()
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "重试-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            } else {
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "预取-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
                await batch1Buffered.signal()
            }
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 8)
        let revealOrder = OSAllocatedUnfairLock<[String]>(initialState: [])
        for block in blocks {
            let locatorID = block.locatorID
            withObservationTracking {
                _ = cache.committedTranslatedText(for: block, targetLanguage: .zhHans)
            } onChange: {
                revealOrder.withLock { list in
                    if !list.contains(locatorID) { list.append(locatorID) }
                }
            }
        }

        let worker = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-429-retry",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch1Buffered.wait()
        await batch0RetryStarted.wait()
        await Task.yield()

        // While Batch 0 is retrying after 429, Batch 1 (p4..p7) MUST stay buffered!
        for idx in 4..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }

        await releaseBatch0Retry.open()
        await worker.value

        #expect(batch0Attempts.withLock { $0 } == 2)
        #expect(revealOrder.withLock { $0 } == ["p0", "p1", "p2", "p3", "p4", "p5", "p6", "p7"])
        #expect(!cache.hasFailed(articleID: "art-429-retry", targetLanguage: .zhHans))
    }

    @Test("Exhausting HTTP 429 retries on Batch 0 unblocks buffered Batch 1 without deadlock")
    func rateLimitRetryExhaustionUnblocksBatch1WithoutDeadlock() async throws {
        let tempFile = makeTempCacheURL("429-exhaust")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            if locators.first == "p0" {
                batch0Attempts.withLock { $0 += 1 }
                _ = try await onResponse(MockTranslationNetworkTransport.rateLimitedHTTPResponse(for: request, retryAfterSeconds: "1"))
                return
            }
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "解阻塞-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 8)

        await cache.requestArticleTranslation(
            articleID: "art-429-exhaust",
            blocks: blocks,
            targetLanguage: .zhHans,
            articleTitle: "",
            priorityLocatorID: "p0",
            sourceLanguage: "en"
        )

        // Initial attempt + 2 retries = 3 attempts, then Batch 0 settles and flushes Batch 1 cleanly.
        #expect(batch0Attempts.withLock { $0 } == 3)
        for idx in 0..<4 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }
        for idx in 4..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "解阻塞-p\(idx)")
        }
        #expect(cache.hasFailed(articleID: "art-429-exhaust", targetLanguage: .zhHans))
    }

    @Test("A quota refusal during a 429 pause preserves the already completed batch behind the gap")
    func quotaDuringPacingCommitsBufferedBatch() async throws {
        let file = makeTempCacheURL("quota-during-pacing")
        defer { try? FileManager.default.removeItem(at: file) }
        let thirdStarted = CancellationSafeGate()
        let pauseStarted = CancellationSafeGate()
        let reset = Date().addingTimeInterval(3600)
        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            switch locators.first {
            case "p0":
                try await thirdStarted.wait()
                do {
                    _ = try await onResponse(MockTranslationNetworkTransport.rateLimitedHTTPResponse(for: request))
                } catch {
                    await pauseStarted.open()
                    throw error
                }
                await pauseStarted.open()
            case "p4":
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            default:
                await thirdStarted.open()
                try await pauseStarted.wait()
                // Model a response arriving inside the one-second backoff.
                try await Task.sleep(for: .milliseconds(50))
                throw ReaderTranslationFailure.admission(.quotaExceeded(
                    currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: reset, retryAfterSeconds: nil,
                    code: "TRANSLATION_LIMIT_EXCEEDED", serverMessage: nil
                ), retryAt: reset)
            }
        }
        let cache = LiveTranslationCache(cacheFileURL: file, migrateLegacyUserDefaults: false, networkTransport: transport)
        let blocks = makeBlocks(count: 12)
        await cache.requestArticleTranslation(
            articleID: "pacing-quota", blocks: blocks, targetLanguage: .zhHans, sourceLanguage: "en"
        )
        #expect(transport.telemetry.sseBatches.count == 3)
        #expect(transport.telemetry.jsonBatches.isEmpty)
        #expect(cache.failure(articleID: "pacing-quota", targetLanguage: .zhHans)?.retryAt == reset)
        for block in blocks {
            let expected = (4..<8).contains(block.position) ? "译-\(block.locatorID)" : nil
            #expect(cache.committedTranslatedText(for: block, targetLanguage: .zhHans) == expected)
        }
    }

    @Test("Micro-scrolling before or after a 429 honors Retry-After without flashing Batch 1",
          arguments: [false, true])
    func rateLimitWithPendingMicroScrollNeverFlashesBatch1OutOfOrder(scrollAfterHeaders: Bool) async throws {
        let tempFile = makeTempCacheURL("429-micro-scroll")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Started = SignalLatch()
        let releaseBatch0RateLimit = CancellationSafeGate()
        let rateLimitReceived = SignalLatch()
        let batch1Buffered = SignalLatch()
        let cycle2Started = SignalLatch()
        let releaseCycle2 = CancellationSafeGate()
        let retryTimes = OSAllocatedUnfairLock<[ContinuousClock.Instant]>(initialState: [])

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            if locators.first == "p0" {
                await batch0Started.signal()
                try await releaseBatch0RateLimit.wait()
                retryTimes.withLock { $0.append(.now) }
                do {
                    _ = try await onResponse(MockTranslationNetworkTransport.rateLimitedHTTPResponse(for: request))
                } catch {
                    await rateLimitReceived.signal()
                    throw error
                }
                await rateLimitReceived.signal()
                return
            }
            if locators.first == "p4" {
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "旧批次1-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
                await batch1Buffered.signal()
                return
            }
            // Cycle 2 starting at p1: gate before emitting so we can inspect slots right after Cycle 1 exits!
            if locators.first == "p1" {
                retryTimes.withLock { $0.append(.now) }
                await cycle2Started.signal()
                try await releaseCycle2.wait()
            }
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "新周期-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 8)
        let revealOrder = OSAllocatedUnfairLock<[String]>(initialState: [])
        for block in blocks {
            let locatorID = block.locatorID
            withObservationTracking {
                _ = cache.committedTranslatedText(for: block, targetLanguage: .zhHans)
            } onChange: {
                revealOrder.withLock { list in
                    if !list.contains(locatorID) { list.append(locatorID) }
                }
            }
        }

        let initialTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-429-micro",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch0Started.wait()
        await batch1Buffered.wait()
        if scrollAfterHeaders {
            await releaseBatch0RateLimit.open()
            await rateLimitReceived.wait()
        }

        // Micro-scroll from p0 -> p1 (inside frontier Batch 0): sets pendingRequestByFlightKey without cancelling Cycle 1.
        let microScrollTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-429-micro",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p1",
                sourceLanguage: "en"
            )
        }
        for _ in 0..<5 { await Task.yield() }

        // The pending cycle must wait out Retry-After before starting at p1.
        if !scrollAfterHeaders { await releaseBatch0RateLimit.open() }
        await cycle2Started.wait()
        await Task.yield()

        // CRITICAL: Buffered Batch 1 (p4..p7) MUST NOT have flashed ahead of untranslated visible p1..p3!
        for idx in 1..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }

        await releaseCycle2.open()
        await microScrollTask.value
        await initialTask.value

        let times = retryTimes.withLock { $0 }
        try #require(times.count == 2)
        #expect(times[0].duration(to: times[1]) >= .seconds(1))
        #expect(revealOrder.withLock { $0 } == ["p1", "p2", "p3", "p4", "p5", "p6", "p7"])
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == nil)
        for idx in 1..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "新周期-p\(idx)")
        }
    }

    @Test("Immediate scroll pivot queued before workerTask begins Cycle 1 skips stale p0 and translates p10 directly")
    func immediatePivotBeforeWorkerStartupSkipsStaleInitialRequest() async throws {
        let tempFile = makeTempCacheURL("startup-pivot-race")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "直达-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 14)

        // Synchronously enqueue p0 and then p10 back-to-back on @MainActor BEFORE workerTask gets its first turn!
        let firstTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-startup-pivot",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }
        let secondTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-startup-pivot",
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p10",
                sourceLanguage: "en"
            )
        }

        await firstTask.value
        await secondTask.value

        // Stale p0..p3 MUST NEVER have been requested over HTTP or committed (zero above-viewport CLS)!
        #expect(transport.telemetry.sseBatches == [["p10", "p11", "p12", "p13"]])
        for idx in 0..<10 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }
        for idx in 10..<14 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "直达-p\(idx)")
        }
    }

    @Test("Multi-batch long article translated in front + middle + tail persists 100% across immediate exit and re-entry with 0 re-translation requests")
    func longArticleFrontMiddleTailPersistsAcrossImmediateExitAndReentry() async throws {
        let tempFile = makeTempCacheURL("long-article-reentry")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "持久译文-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        // Deliberately use a 60-second debounce so ONLY explicit exit/cycle flush can persist to disk!
        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .seconds(60),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let blocks = makeBlocks(count: 42)
        let articleID = "art-long-persist-42"

        // Translate front (p0..p13), middle (p14..p27), and tail (p28..p41)
        for anchor in ["p0", "p14", "p28"] {
            await cache.requestArticleTranslation(
                articleID: articleID,
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "Long Article Persistence Test",
                priorityLocatorID: anchor,
                sourceLanguage: "en"
            )
        }
        // Simulate immediate reader exit (onDisappear -> cancelArticleTranslation)
        cache.cancelArticleTranslation(articleID: articleID)
        await cache.flushPendingPersistence()

        // Reload a completely fresh LiveTranslationCache from disk (simulating cold re-entry)
        let reopenTransport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "不应重译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let reloaded = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .seconds(60),
            migrateLegacyUserDefaults: false,
            networkTransport: reopenTransport,
            firstBlockStallTimeout: .seconds(5)
        )

        for idx in 0..<42 {
            #expect(
                reloaded.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "持久译文-p\(idx)",
                "Block p\(idx) must survive exit and cold reload"
            )
        }
        #expect(
            reloaded.translatedTitle(
                for: articleID,
                originalTitle: "Long Article Persistence Test",
                targetLanguage: .zhHans
            ) != nil
        )

        // Re-entering and requesting translation across front, middle, and tail MUST send 0 network requests!
        for anchor in ["p0", "p14", "p28", "p38"] {
            await reloaded.requestArticleTranslation(
                articleID: articleID,
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "Long Article Persistence Test",
                priorityLocatorID: anchor,
                sourceLanguage: "en"
            )
        }
        #expect(reopenTransport.telemetry.sseBatches.isEmpty)
        #expect(reopenTransport.telemetry.jsonBatches.isEmpty)
    }

    @Test("Exiting Reader mid-cycle via cancelArticleTranslation drains buffered ahead-of-frontier blocks and flushes to disk immediately")
    func exitMidCycleDrainsBufferedAheadOfFrontierBlocksAndFlushesToDisk() async throws {
        let tempFile = makeTempCacheURL("exit-mid-cycle-drain")
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let batch0Started = SignalLatch()
        let batch0StallGate = CancellationSafeGate()
        let batch1Buffered = SignalLatch()

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.first == "p0" {
                await batch0Started.signal()
                try await batch0StallGate.wait()
            } else {
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "缓冲-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
                if locators.first == "p4" {
                    await batch1Buffered.signal()
                }
            }
        }

        // 60-second debounce proves cancelArticleTranslation itself triggers immediate flush!
        let cache = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .seconds(60),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(15)
        )
        let blocks = makeBlocks(count: 8)
        let articleID = "art-exit-buffered"

        let worker = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: articleID,
                blocks: blocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "p0",
                sourceLanguage: "en"
            )
        }

        await batch0Started.wait()
        await batch1Buffered.wait()
        await Task.yield()

        // While Batch 0 is still stalled, Batch 1 (p4..p7) is held in revealBuffer (not yet visible)
        for idx in 4..<8 {
            #expect(cache.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == nil)
        }

        // User exits Reader immediately (`onDisappear` -> `cancelArticleTranslation`)
        cache.cancelArticleTranslation(articleID: articleID)
        await worker.value

        // Wait briefly for the scheduled off-MainActor flush triggered by cancelArticleTranslation to land (without waiting 60s!)
        var metrics = await cache.persistedWriteMetricsForTesting()
        for _ in 0..<40 where metrics.writes == 0 {
            try await Task.sleep(for: .milliseconds(25))
            metrics = await cache.persistedWriteMetricsForTesting()
        }
        #expect(metrics.writes >= 1, "cancelArticleTranslation must flush dirty buffered blocks immediately")
        #expect(metrics.lastWriteOffMain)

        // Fresh LiveTranslationCache reloaded from disk MUST retain every buffered Batch 1 block!
        let reloaded = LiveTranslationCache(
            cacheFileURL: tempFile,
            persistenceDebounce: .seconds(60),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        for idx in 4..<8 {
            #expect(reloaded.committedTranslatedText(for: blocks[idx], targetLanguage: .zhHans) == "缓冲-p\(idx)")
        }
    }

    @Test("buildArticleContext stays identical regardless of transient ArticleDocumentProjectionCache state and sends article_id")
    func articleContextIsDeterministicAcrossMarkdownCacheEvictionAndIncludesArticleID() async throws {
        let tempFile1 = makeTempCacheURL("ctx-det-1")
        let tempFile2 = makeTempCacheURL("ctx-det-2")
        defer {
            try? FileManager.default.removeItem(at: tempFile1)
            try? FileManager.default.removeItem(at: tempFile2)
        }

        let articleID = "art-ctx-determinism-\(UUID().uuidString)"
        let blocks = makeBlocks(count: 4)

        let transport1 = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let transport2 = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }

        // Pass 1: ArticleDocumentProjectionCache HAS raw Markdown with images/links for this articleID
        ArticleDocumentProjectionCache.shared.cacheExtracted(
            articleID: articleID,
            blocks: blocks,
            markdownBody: "# Raw Markdown Title\n\n![hero](https://cdn.example.com/a.jpg)\n\n[Link](https://example.com) different raw markdown.",
            contentSha256: "sha-test",
            tables: [:],
            codeLanguages: [:]
        )
        let cache1 = LiveTranslationCache(
            cacheFileURL: tempFile1,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport1,
            firstBlockStallTimeout: .seconds(5)
        )
        await cache1.requestArticleTranslation(
            articleID: articleID,
            blocks: blocks,
            targetLanguage: .zhHans,
            articleTitle: "Determinism Test",
            priorityLocatorID: "p0",
            sourceLanguage: "en"
        )

        // Pass 2: ArticleDocumentProjectionCache was cleared/evicted (cold restart)
        ArticleDocumentProjectionCache.shared.clearAll()
        let cache2 = LiveTranslationCache(
            cacheFileURL: tempFile2,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport2,
            firstBlockStallTimeout: .seconds(5)
        )
        await cache2.requestArticleTranslation(
            articleID: articleID,
            blocks: blocks,
            targetLanguage: .zhHans,
            articleTitle: "Determinism Test",
            priorityLocatorID: "p0",
            sourceLanguage: "en"
        )

        // 4 body blocks + prepended title => 2 SSE batches; both must send the exact same article_id and article_context
        #expect(transport1.telemetry.sseArticleIDs == [articleID, articleID])
        #expect(transport2.telemetry.sseArticleIDs == [articleID, articleID])
        #expect(transport1.telemetry.sseArticleContexts.count == 2)
        #expect(
            Set(transport1.telemetry.sseArticleContexts).count == 1,
            "All batches within an article must send an identical article_context"
        )
        #expect(
            transport1.telemetry.sseArticleContexts == transport2.telemetry.sseArticleContexts,
            "article_context must be identical whether or not in-memory Markdown projection cache is warm"
        )
    }
}

@Suite("Reader Toolbar Translation & Whole-Family Isolation Contract", .serialized)
@MainActor
struct ReaderToolbarTranslateIsolationTests {

    static func resolveRepoFile(relativePath: String) -> URL? {
        var seeds: [URL] = [
            Bundle.main.bundleURL,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        ]
        for envKey in [
            "XCTestBundlePath",
            "XCTestConfigurationFilePath",
            "DYLD_FRAMEWORK_PATH",
            "__XPC_DYLD_FRAMEWORK_PATH",
            "DYLD_LIBRARY_PATH",
            "READERPOD_WORKTREE_ROOT",
            "GITHUB_WORKSPACE",
            "SRCROOT",
            "PROJECT_DIR"
        ] {
            if let rawValue = ProcessInfo.processInfo.environment[envKey], !rawValue.isEmpty {
                for segment in rawValue.split(separator: ":").map(String.init) where !segment.isEmpty {
                    seeds.append(URL(fileURLWithPath: segment))
                }
            }
        }
        let rawFile = #filePath
        if !rawFile.hasPrefix("/^") {
            seeds.append(URL(fileURLWithPath: rawFile))
        }
        for seed in seeds {
            var cursor = seed
            for _ in 0..<10 {
                let candidate = cursor.appendingPathComponent(relativePath)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }

    private func loadAppSource(_ relativePath: String) throws -> String {
        let fileURL = try #require(
            Self.resolveRepoFile(relativePath: "ios/Apps/ReaderPodApp/\(relativePath)"),
            "Unable to locate ios/Apps/ReaderPodApp/\(relativePath)"
        )
        return try String(contentsOf: fileURL, encoding: .utf8)
    }

    @Test("ArticleReaderView isolates every trailing action in an independent ToolbarItem with stable identity and zero ToolbarItemGroup")
    func articleReaderToolbarIsolatesConditionalActions() throws {
        let source = try loadAppSource("Features/Reader/ArticleReaderView.swift")
        let toolbarAnchor = try #require(source.range(of: "private func applyReaderPresentationModifiers"))
        let toolbarEnd = try #require(source.range(of: ".navigationDestination(isPresented: $isShowingAuthorDetail)"))
        let toolbarBlock = String(source[toolbarAnchor.lowerBound..<toolbarEnd.lowerBound])

        #expect(!toolbarBlock.contains("ToolbarItemGroup"), "ArticleReaderView must not pack conditional actions or Menu(primaryAction:) into a shared ToolbarItemGroup")
        #expect(toolbarBlock.contains(".id(\"reader.toolbar.translate\")"))
        #expect(toolbarBlock.contains(".id(\"reader.toolbar.bookmark\")"))
        #expect(toolbarBlock.contains(".id(\"reader.toolbar.listen\")"))
        #expect(toolbarBlock.contains(".id(\"reader.toolbar.more\")"))
    }

    @Test("ReaderTranslateToolbarButton renders an unconditional Menu with Label and reader.toolbar.translate identifier")
    func translateToolbarButtonHasUnconditionalBodyAndStableIdentifier() throws {
        let source = try loadAppSource("Features/Reader/ReaderTranslateToolbarButton.swift")
        let structAnchor = try #require(source.range(of: "public struct ReaderTranslateToolbarButton: View"))
        let pillAnchor = try #require(source.range(of: "public struct ReaderHeaderTranslatePill: View"))
        let buttonSource = String(source[structAnchor.lowerBound..<pillAnchor.lowerBound])

        #expect(!buttonSource.contains("if preferences.shouldOfferTranslation("), "ReaderTranslateToolbarButton.body must not wrap Menu in a nested conditional")
        #expect(buttonSource.contains(".accessibilityIdentifier(\"reader.toolbar.translate\")"))
        #expect(buttonSource.contains(".labelStyle(.iconOnly)"))
        #expect(buttonSource.contains("public let targetLanguage: SupportedLanguage"))
    }

    @Test("Sibling toolbars (AddSourcesView & NotebookView) never mix conditional branches inside ToolbarItemGroup")
    func siblingToolbarsIsolateConditionalActions() throws {
        let addSources = try loadAppSource("Features/Subscriptions/AddSourcesView.swift")
        let notebook = try loadAppSource("SharedUI/NotebookView.swift")
        let bookmarkSource = try loadAppSource("Features/Reader/ArticleReaderView+BodyCompleteness.swift")

        #expect(!addSources.contains("ToolbarItemGroup(placement: .topBarTrailing)"))
        #expect(addSources.contains(".id(\"addSources.routeBuilder.menu\")"))
        #expect(addSources.contains(".id(\"add_sources.language_picker\")"))

        #expect(!notebook.contains("ToolbarItemGroup(placement: .topBarTrailing)"))
        #expect(notebook.contains(".id(\"notebook.toolbar.dailyReview\")"))
        #expect(notebook.contains(".id(\"notebook.toolbar.more\")"))

        #expect(bookmarkSource.contains(".accessibilityIdentifier(\"reader.toolbar.bookmark\")"))
    }

    @Test("Toggling article language mode never emits bannerMessage or undoSnapshot dark toasts for unsaved or saved articles")
    func saveArticleLanguageModeHasZeroToastSideEffects() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-translate-toast-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.bannerMessage = nil
        store.undoSnapshot = nil

        let blocks = (0..<6).map { idx in
            ContentBlock(
                locatorID: "blk_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "English essay paragraph \(idx) exploring careful systems design and reader ergonomics."
            )
        }
        let unsavedItem = LibraryItemViewModel(
            id: "preview-toast-check",
            articleID: "art-toast-check",
            sourceType: .web,
            canonicalURL: "https://example.com/toast-check",
            sourceDomain: "example.com",
            title: "Systems Design Essay",
            authors: ["Author"],
            summary: "Summary",
            state: .inbox,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 5,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            bodyCompleteness: .full
        )

        #expect(!store.isItemSavedInQueue(unsavedItem))
        store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: unsavedItem)
        #expect(store.bannerMessage == nil)
        #expect(store.undoSnapshot == nil)
        #expect(!store.isItemSavedInQueue(unsavedItem), "Translating an unsaved article must never auto-bookmark it to Queue")

        let savedItem = store.savePreviewItemToQueue(unsavedItem, suppressBanner: true)
        #expect(store.isItemSavedInQueue(savedItem))
        store.saveArticleLanguageMode(.fullTranslation, targetLanguage: .zhHans, for: savedItem)
        #expect(store.bannerMessage == nil)
        #expect(store.undoSnapshot == nil)
    }
}

@Suite("X article re-extraction loop & cloud sync dedupe invariants")
@MainActor
struct ReaderSyncAndReextractionLoopTests {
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
            estimatedMinutes: 4,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    }

    @Test("Re-extracting an already-full X article with equivalent blocks never bumps contentVersion or loops")
    func xArticleEquivalentReextractionNeverBumpsContentVersionOrLoops() async throws {
        let db = try ReaderPodDatabase.inMemory()
        let existingBlocks = [
            ContentBlock(locatorID: "existing_0", position: 0, blockType: "paragraph", plainText: "First point with a colon:"),
            ContentBlock(locatorID: "existing_1", position: 1, blockType: "paragraph", plainText: "Detailed explanation of interface ergonomics across reading surfaces."),
            ContentBlock(locatorID: "existing_2", position: 2, blockType: "paragraph", plainText: "Second section with a colon:"),
            ContentBlock(locatorID: "existing_3", position: 3, blockType: "paragraph", plainText: "Closing thoughts with sufficient prose length to count as a verified full body.")
        ]
        var xItem = makeArticleItem(
            id: "x-art-loop-1",
            articleID: "art-x-loop-1",
            canonicalURL: "https://x.com/writer/article/2133864530132214094",
            blockCount: 4
        )
        xItem.sourceType = .xArticle
        xItem.sourceDomain = "x.com"
        xItem.title = "How I unslop design"
        xItem.authors = ["Writer"]
        xItem.blocks = existingBlocks
        xItem.bodyCompleteness = .unknown
        xItem.contentVersion = 2

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [xItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )

        // The legacy trigger remains diagnosable, but a readable accepted edition
        // never schedules a publisher request, even on the first open.
        let firstPlan = try #require(store.openExtractionPlan(for: xItem.id))
        #expect(firstPlan.needsExtraction == false)
        #expect(firstPlan.hasLegacySelfHealTrigger == true)

        // A delayed equivalent origin response must leave the stored edition intact.
        let extractedBlocks = existingBlocks.enumerated().map { idx, blk in
            ContentBlock(
                locatorID: "reextracted_\(idx)",
                position: idx,
                blockType: blk.blockType,
                level: blk.level,
                plainText: blk.plainText,
                mediaRef: blk.mediaRef,
                richSpans: blk.richSpans
            )
        }
        let extracted = ExtractedWebArticle(
            title: "How I unslop design",
            authors: ["Writer"],
            summary: "Detailed explanation of interface ergonomics across reading surfaces.",
            heroImageURL: nil,
            blocks: extractedBlocks,
            estimatedReadingMinutes: 2,
            audioStreamURL: nil,
            isPodcast: false
        )
        store.applyExtractedWebArticle(extracted, targetID: xItem.id, fallbackLocalID: xItem.id)

        let updated = try #require(store.items.first(where: { $0.id == xItem.id }))
        #expect(ReaderPodAppStore.hasSubstantialExtractedBody(updated))
        #expect(updated.bodyCompleteness == xItem.bodyCompleteness)
        #expect(updated.contentVersion == 2, "Equivalent full body must preserve contentVersion instead of bumping on every open")
        #expect(updated.blocks.map(\.locatorID) == existingBlocks.map(\.locatorID))

        // A completed verified edition cannot re-extract even in a fresh session.
        store.legacyHealAttemptedItemIDs.removeAll()
        let afterHealPlan = try #require(store.openExtractionPlan(for: updated.id))
        #expect(afterHealPlan.needsExtraction == false)
        await store.ensureExtractedIfPlaceholder(for: updated.id)
        #expect(store.items.first(where: { $0.id == updated.id })?.contentVersion == 2)

        // Genuine placeholder/empty items remain retryable even if legacyHealAttemptedItemIDs contains their ID.
        var emptyRetryItem = makeArticleItem(
            id: "x-art-empty-retry",
            articleID: updated.articleID,
            canonicalURL: updated.canonicalURL,
            blockCount: 0
        )
        emptyRetryItem.sourceType = .xArticle
        emptyRetryItem.sourceDomain = "x.com"
        emptyRetryItem.bodyCompleteness = .empty
        emptyRetryItem.importStatus = "queued"
        store.items = [updated, emptyRetryItem]
        store.legacyHealAttemptedItemIDs.insert(emptyRetryItem.id)
        let emptyRetryPlan = try #require(store.openExtractionPlan(for: emptyRetryItem.id))
        #expect(emptyRetryPlan.needsExtraction == true)

        // Even with a fresh session (empty legacyHealAttemptedItemIDs), a v3 tweet payload block
        // clears isXArticleMissingEmbeddedTweets so needsExtraction stays false.
        store.legacyHealAttemptedItemIDs.removeAll()
        let v3TweetPayload = EmbeddedTweetPayload(
            tweetID: "2011765818841850248",
            authorName: "Writer",
            screenName: "writer",
            text: "Real tweet text",
            tweetURL: "https://x.com/writer/status/2011765818841850248",
            schemaVersion: 3
        )
        var v3TweetItem = updated
        v3TweetItem.blocks.append(
            ContentBlock(
                locatorID: "blk_tweet",
                position: 4,
                blockType: "tweet",
                plainText: v3TweetPayload.text,
                mediaRef: v3TweetPayload.encodedJSONString()
            )
        )
        store.items = [v3TweetItem]
        let v3Plan = try #require(store.openExtractionPlan(for: v3TweetItem.id))
        #expect(v3Plan.needsExtraction == false)
    }

    @Test("Cloud sync preserves non-web bodyCompleteness/contentVersion, migrates local draft IDs without duplicates, and isolates Zone C items")
    func cloudSyncPreservesNonWebCompletenessAndMatchesWithoutDuplicates() throws {
        final class RecordingSink: ReliabilityTelemetrySink {
            private let lock = OSAllocatedUnfairLock<[(String, [String: ReliabilityPropertyValue])]>(initialState: [])
            func capture(event: String, properties: [String: ReliabilityPropertyValue]) {
                lock.withLock { $0.append((event, properties)) }
            }
            var events: [(String, [String: ReliabilityPropertyValue])] {
                lock.withLock { $0 }
            }
        }

        let now = Date()
        let db = try ReaderPodDatabase.inMemory()
        var existing = makeArticleItem(
            id: "local-draft-1",
            articleID: "art-nonweb-1",
            canonicalURL: "https://x.com/writer/article/2133864530132214094",
            blockCount: 10
        )
        existing.originalURL = "https://t.co/shortlink123"
        existing.sourceType = .xArticle
        existing.sourceDomain = "x.com"
        existing.bodyCompleteness = .full
        existing.contentVersion = 5

        // Zone C authorized item sharing the exact same canonicalURL & originalURL as a remote public DTO
        var zoneCItem = makeArticleItem(
            id: "zone-c-item-1",
            articleID: "art-zone-c-1",
            canonicalURL: "https://publisher.example/shared-url",
            blockCount: 6
        )
        zoneCItem.originalURL = "https://publisher.example/original-shared-url"
        zoneCItem.accessState = .authorizedFull
        zoneCItem.savedVia = .authorizedWeb
        zoneCItem.bodyCompleteness = .full
        zoneCItem.contentVersion = 3

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [existing, zoneCItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = existing.id
        store.annotations = [
            ReaderAnnotation(
                itemID: existing.id,
                articleID: existing.articleID,
                articleTitle: existing.title,
                sourceDomain: existing.sourceDomain,
                locatorID: "blk_0",
                quotedText: "Important excerpt"
            )
        ]

        let remoteXDTO = LibraryItemDTO(
            id: "11111111-1111-4111-8111-111111111111",
            articleID: "art-remote-shortlink",
            state: .queue,
            savedVia: .manual,
            importStatus: .ready,
            savedAt: now,
            article: ArticleSummaryDTO(
                id: "art-remote-shortlink",
                sourceType: .xArticle,
                canonicalURL: "https://t.co/shortlink123",
                sourceDomain: "t.co",
                title: "How I Grew From 100 To 136K Followers",
                authors: ["Writer"],
                publishedAt: now,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 500,
                contentVersion: 1
            )
        )
        let remotePublicCollidingZoneCDTO = LibraryItemDTO(
            id: "22222222-2222-4222-8222-222222222222",
            articleID: "art-public-colliding",
            state: .inbox,
            savedVia: .manual,
            importStatus: .ready,
            savedAt: now,
            article: ArticleSummaryDTO(
                id: "art-public-colliding",
                sourceType: .xArticle,
                canonicalURL: "https://publisher.example/shared-url",
                sourceDomain: "publisher.example",
                title: "Public mirror",
                authors: ["Publisher"],
                publishedAt: now,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 100,
                contentVersion: 1
            )
        )

        let remotePublicIDCollidingZoneCDTO = LibraryItemDTO(
            id: zoneCItem.id,
            articleID: "art-public-id-colliding",
            state: .inbox,
            savedVia: .manual,
            importStatus: .ready,
            savedAt: now,
            article: ArticleSummaryDTO(
                id: "art-public-id-colliding",
                sourceType: .xArticle,
                canonicalURL: "https://other.example/public-id-collision",
                sourceDomain: "other.example",
                title: "Public ID collision",
                authors: ["Publisher"],
                publishedAt: now,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 100,
                contentVersion: 1
            )
        )

        let sink = RecordingSink()
        let emitter = ReliabilityTelemetryEmitter(
            sink: sink,
            configuration: ReliabilityTelemetryConfiguration(deliverSynchronously: true)
        )
        var backgroundQueue: [LibraryItemDTO] = []
        let didMerge = store.applyFetchedCloudLibraryDTOs(
            [remoteXDTO, remotePublicCollidingZoneCDTO, remotePublicIDCollidingZoneCDTO],
            dtosNeedingBackgroundContent: &backgroundQueue,
            telemetry: emitter
        )

        #expect(didMerge == true)
        #expect(sink.events.isEmpty, "Cloud sync must merge local originalURL/draft items cleanly without emitting library_duplicate_detected")

        // 1. Clean .xArticle synced via full hydration path (keepLocalContent == false when blocks
        //    were pre-populated) must preserve .full completeness, contentVersion, originalURL, and domain.
        let syncedX = try #require(store.items.first(where: { $0.id == remoteXDTO.id }))
        #expect(store.items.contains(where: { $0.id == existing.id }) == false)
        #expect(syncedX.bodyCompleteness == .full)
        #expect(syncedX.contentVersion == 5)
        #expect(syncedX.blocks.count == 10)
        #expect(syncedX.originalURL == "https://t.co/shortlink123")
        #expect(syncedX.canonicalURL == "https://x.com/writer/article/2133864530132214094")
        #expect(syncedX.sourceDomain == "x.com")
        #expect(store.selectedArticleID == remoteXDTO.id)
        #expect(store.annotations.first?.itemID == remoteXDTO.id)
        #expect(store.annotations.first?.articleID == remoteXDTO.articleID)
        let replacedRow = try db.fetchItem(id: existing.id)
        #expect(replacedRow == nil, "Replaced local draft ID must be deleted from GRDB")
        #expect(try db.fetchItem(id: remoteXDTO.id) != nil)

        // 2. Zone C authorized item must remain isolated even on exact URL or ID collision with a public remote DTO.
        let preservedZoneC = try #require(store.items.first(where: { $0.id == zoneCItem.id && $0.savedVia == .authorizedWeb }))
        #expect(preservedZoneC.accessState == .authorizedFull)
        #expect(preservedZoneC.savedVia == .authorizedWeb)
        #expect(preservedZoneC.blocks.count == 6)

        let publicSibling = try #require(store.items.first(where: { $0.id == remotePublicCollidingZoneCDTO.id }))
        #expect(publicSibling.blocks.isEmpty, "Public remote item must NEVER borrow blocks from a Zone C item sharing its URL")

        let publicIDCollidingSibling = try #require(store.items.first(where: { $0.id == remotePublicIDCollidingZoneCDTO.id && $0.savedVia == .manual }))
        #expect(publicIDCollidingSibling.blocks.isEmpty, "Public remote item must NEVER borrow blocks from a Zone C item colliding on ID")
    }
}

@Suite("Reader toast & background sync stability", .serialized)
@MainActor
struct ReaderToastAndBackgroundSyncStabilityTests {
    private func makeExtractedXArticle(
        id: String,
        articleID: String,
        canonicalURL: String = "https://t.co/katelyn-eng-problems",
        title: String = "The new set of problems for engineers to solve",
        blockCount: Int = 8
    ) -> LibraryItemViewModel {
        let blocks = (0..<blockCount).map { idx in
            ContentBlock(
                locatorID: "client_blk_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Paragraph \(idx): Engineers now spend less time typing boilerplate and more time verifying systems behavior under failure."
            )
        }
        return LibraryItemViewModel(
            id: id,
            articleID: articleID,
            sourceType: .web,
            canonicalURL: canonicalURL,
            sourceDomain: "x.com",
            title: title,
            authors: ["Katelyn Lesse"],
            summary: "A field note on how engineering bottlenecks shift with AI coding agents.",
            state: .queue,
            queueOrder: 100,
            isPinned: false,
            isFavorite: false,
            tags: ["engineering"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 5,
            publishedAt: Date(timeIntervalSince1970: 1_772_000_000),
            savedAt: Date(timeIntervalSince1970: 1_772_000_000),
            progressLocatorID: "client_blk_4",
            progressRatio: 0.55,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .full,
            contentVersion: 1
        )
    }

    private func loadAppSource(_ relativePath: String) throws -> String {
        let fileURL = try #require(
            ReaderToolbarTranslateIsolationTests.resolveRepoFile(relativePath: "ios/Apps/ReaderPodApp/\(relativePath)"),
            "Unable to locate ios/Apps/ReaderPodApp/\(relativePath)"
        )
        return try String(contentsOf: fileURL, encoding: .utf8)
    }

    #if canImport(UIKit)
    private func makeNoOpCallbacks() -> ReaderArticleCollectionCallbacks {
        ReaderArticleCollectionCallbacks(
            onSurfacePolarityChanged: { _ in },
            onSiteNameResolved: { _ in },
            onTapAuthor: {},
            onToggleSummary: {},
            onCollapseSummary: {},
            onToggleTranslate: {},
            onPlayVideo: { _ in },
            onHeroImageLoadFailed: {},
            onOpenFullScreenImage: { _ in },
            onRetryTranslation: {},
            onOpenOriginal: {},
            onRetryExtraction: {},
            onArchive: {},
            onDelete: {},
            onOpenLink: { _ in },
            onQuickHighlight: { _, _, _, _ in },
            onEditNote: { _, _, _ in },
            onCopyText: { _ in },
            onAskFolio: { _, _ in },
            onRemoveHighlight: { _ in },
            onChangeHighlightColor: { _, _ in },
            onChangeHighlightStyle: { _, _ in },
            onRemoveSpecificHighlight: { _ in },
            onListenFromHere: { _ in },
            onActiveDisplayText: { $0.plainText },
            onScrolledPastMastheadChanged: { _ in },
            onVisibleTopBlockChangedForTranslation: { _ in },
            onSyncAudioFollowOverlay: {},
            onUserStartedScrollingDuringAudio: {},
            onPrefetchImages: {},
            onFlushReadingProgress: { _ in },
            onOpenNextArticle: {}
        )
    }

    private func makeCollectionSnapshot(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        sessionArticleKey: String,
        isSummaryExpanded: Bool = true,
        showsTranslationBanner: Bool = false,
        isDeviceOffline: Bool = false,
        isAwaitingExtraction: Bool = false
    ) -> ReaderArticleCollectionSnapshot {
        let appearance = store.appearance
        let stackBase = CGFloat(ReaderTypographyMetrics.listItemSpacing(fontSize: appearance.fontSize))
        let spacingMap = ReaderTypographyMetrics.blockSpacingMap(
            blocks: item.blocks.map { ($0.locatorID, $0.blockType) },
            fontSize: appearance.fontSize,
            userLineSpacing: appearance.lineSpacing,
            isCJKDominant: true,
            isBilingual: true,
            stackBaseSpacing: Double(stackBase)
        )
        return ReaderArticleCollectionSnapshot(
            item: item,
            store: store,
            blocks: item.blocks,
            previewTextBlocks: item.blocks,
            languageMode: .bilingual,
            targetLanguage: .zhHans,
            detectedArticleLanguage: "en",
            articleContentVersion: 1,
            locatorAliases: nil,
            annotationsByLocator: [:],
            annotationsRevision: store.annotationsRevision,
            appearance: appearance,
            appearanceLayoutKey: "default",
            systemColorScheme: .light,
            effectiveThemeColorScheme: .light,
            mastheadDomain: "x.com",
            mastheadTitle: "X",
            showBrandMasthead: !isAwaitingExtraction,
            isAwaitingExtraction: isAwaitingExtraction,
            isPaywallHandoff: false,
            isSummaryExpanded: isSummaryExpanded,
            heroVideo: nil,
            heroBannerURL: nil,
            articleRefererURL: nil,
            heroLoadFailed: false,
            showsTranslationBanner: showsTranslationBanner,
            showsAccessBanner: false,
            isActivelyTranslating: true,
            isAudioActiveOnThisArticle: true,
            isPlayingAudio: true,
            resolvedAudioLocator: item.blocks.first?.locatorID,
            audioTickState: nil,
            followsAudioPlayback: true,
            findController: ReaderDocumentFindController(),
            findHighlightSignature: "hidden",
            citationFlashLocatorID: nil,
            isDeviceOffline: isDeviceOffline,
            safeAreaInsets: EdgeInsets(top: 108, leading: 0, bottom: 34, trailing: 0),
            hideTopScrollEdge: false,
            isReaderForegroundVisible: true,
            mediaZoomNamespace: nil,
            resolvedAuthorProfile: nil,
            resolvedAuthorID: nil,
            resolvedAuthorAvatarURL: nil,
            authorAvatarRefreshToken: 0,
            formattedPublishDate: "Dec 24",
            initialRestoreLocatorID: nil,
            stackBaseSpacing: stackBase,
            blockSpacingByID: spacingMap,
            sessionArticleKeyOverride: sessionArticleKey
        )
    }

    @Test("A stationary translation banner stays compact offline and restores Retry on reconnect")
    func translationBannerRefreshesWithoutScrolling() throws {
        let item = makeExtractedXArticle(id: UUID().uuidString, articleID: UUID().uuidString, title: "Translation")
        let store = ReaderPodAppStore(
            database: try ReaderPodDatabase.inMemory(), seedItems: [item], apiBaseURL: nil, overrideOnboardingCompleted: true
        )
        func snapshot(offline: Bool) -> ReaderArticleCollectionSnapshot {
            makeCollectionSnapshot(
                item: item, store: store, sessionArticleKey: item.articleID, isSummaryExpanded: false,
                showsTranslationBanner: true, isDeviceOffline: offline
            )
        }
        let online = snapshot(offline: false)
        let offline = snapshot(offline: true)
        var partialOffline = offline
        partialOffline.hasPartialTranslation = true
        var partialOnline = online
        partialOnline.hasPartialTranslation = true
        let layout = ReaderArticleCollectionLayout()
        let callbacks = makeNoOpCallbacks()
        let coordinator = ReaderArticleCollectionCoordinator(
            layout: layout, snapshot: online, callbacks: callbacks, scrollMetrics: ReaderScrollMetrics(),
            bottomPillState: ReaderBottomPillState(), audioFollowOverlayState: ReaderAudioFollowOverlayState()
        )
        let controller = ReaderArticleCollectionViewController(layout: layout)
        controller.coordinator = coordinator
        controller.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        controller.view.layoutIfNeeded()
        let collection = controller.collectionView
        coordinator.attach(to: collection)
        collection.layoutIfNeeded()

        let bannerID = ReaderCollectionItem.translationBanner.id
        let index = try #require(layout.index(forItemID: bannerID))
        let path = IndexPath(item: index, section: 0)
        let cell = try #require(collection.cellForItem(at: path) as? ReaderHostedSwiftUICell)
        func measure() throws -> (signature: String, height: CGFloat) {
            #expect(collection.cellForItem(at: path) === cell)
            let attributes = try #require(layout.layoutAttributesForItem(at: path))
            return (try #require(cell.lastConfigSignature), cell.preferredLayoutAttributesFitting(attributes).size.height)
        }
        func apply(_ next: ReaderArticleCollectionSnapshot) throws -> (signature: String, height: CGFloat) {
            coordinator.applySnapshot(next, callbacks: callbacks)
            collection.layoutIfNeeded()
            return try measure()
        }

        let initial = try measure()
        let disconnected = try apply(offline)
        #expect(disconnected.height > 0)
        #expect(disconnected.height < initial.height)
        let incomplete = try apply(partialOffline)
        #expect(incomplete.height == disconnected.height)
        let reconnected = try apply(partialOnline)
        #expect(reconnected.height > incomplete.height)
        let restored = try apply(online)
        #expect(restored.signature == initial.signature)
        #expect(restored.height == initial.height)

        // The two offline states show the same reason but still require distinct configurations.
        let signatures = [initial.signature, disconnected.signature, incomplete.signature, reconnected.signature]
        let cacheIDs = [online, offline, partialOffline, partialOnline].map { $0.chromeHeightCacheID(for: bannerID) }
        #expect(Set(signatures).count == 4)
        #expect(Set(cacheIDs).count == 4)
    }
    #endif

    @Test("Exact X-import + Saved toast + in-flight SSE translation preserves session identity, live stream, Summary, Folio, Audio, Annotations, and Scroll")
    func xImportSavedToastReconcilesWithoutInterruptingActiveReaderOrInFlightTranslation() async throws {
        let tempDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-x-import-e2e-\(UUID().uuidString).sqlite")
        let tempCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-x-import-tr-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempDBURL)
            try? FileManager.default.removeItem(at: tempCacheURL)
        }
        let db = try ReaderPodDatabase.atPath(tempDBURL.path)

        let localID = UUID().uuidString
        let localArticleID = UUID().uuidString
        let localItem = makeExtractedXArticle(
            id: localID,
            articleID: localArticleID,
            canonicalURL: "https://t.co/katelyn-eng-problems",
            title: "The new set of problems for engineers to solve",
            blockCount: 8
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [localItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = localID
        let initialSessionID = try #require(store.selectedReaderSession?.id)
        let readerLease = ReaderDepthLease()
        readerLease.acquire(store: store, item: localItem)
        defer { readerLease.release(isShowingAuthorDetail: false, hasPushedSimilar: false) }

        // Seed all 6 active Reader behaviors BEFORE background save completes
        store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: localItem)
        store.saveArticleReadingProgress(for: localItem, locatorID: "client_blk_4", ratio: 0.55)
        store.lastReadTimestamps[localID] = 1_772_123_456
        store.folioThreads[localID] = [
            FolioMessage(isUser: true, text: "Summarize Katelyn's argument"),
            FolioMessage(isUser: false, text: "Verification replaces typing as the core bottleneck.")
        ]
        _ = store.upsertAnnotation(
            item: localItem,
            locatorID: "client_blk_2",
            quotedText: "verifying systems behavior under failure",
            noteBody: "Important observation"
        )
        store.audioPlayer.activeItem = localItem
        ArticleAISummaryCache.shared.set(
            .init(text: "- Point A\n- Point B"),
            for: localItem,
            language: .en
        )

        // Start a REAL in-flight SSE translation on LiveTranslationCache paused mid-stream
        let batch0Emitted = SignalLatch()
        let releaseStream = CancellationSafeGate()
        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if let first = locators.first {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: first, translatedText: "译-\(first)"))
            }
            await batch0Emitted.signal()
            try await releaseStream.wait()
            for id in locators.dropFirst() {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let cache = LiveTranslationCache(
            cacheFileURL: tempCacheURL,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )
        let translationTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: localArticleID,
                blocks: localItem.blocks,
                targetLanguage: .zhHans,
                articleTitle: localItem.title,
                priorityLocatorID: "client_blk_0",
                sourceLanguage: "en"
            )
        }
        defer {
            Task { await releaseStream.open() }
            translationTask.cancel()
        }
        await batch0Emitted.wait()
        #expect(cache.isTranslating(articleID: localArticleID, targetLanguage: .zhHans))

        #if canImport(UIKit)
        // Mount a real ReaderArticleCollectionCoordinator scrolled mid-article with Summary expanded
        let layout = ReaderArticleCollectionLayout()
        let scrollMetrics = ReaderScrollMetrics()
        let bottomPill = ReaderBottomPillState()
        let audioOverlay = ReaderAudioFollowOverlayState()
        let initialSnapshot = makeCollectionSnapshot(
            item: localItem,
            store: store,
            sessionArticleKey: localArticleID,
            isSummaryExpanded: true
        )
        let coordinator = ReaderArticleCollectionCoordinator(
            layout: layout,
            snapshot: initialSnapshot,
            callbacks: makeNoOpCallbacks(),
            scrollMetrics: scrollMetrics,
            bottomPillState: bottomPill,
            audioFollowOverlayState: audioOverlay
        )
        let cv = UICollectionView(frame: CGRect(x: 0, y: 0, width: 393, height: 852), collectionViewLayout: layout)
        cv.register(ReaderParagraphCollectionCell.self, forCellWithReuseIdentifier: ReaderParagraphCollectionCell.reuseIdentifier)
        cv.register(ReaderHostedSwiftUICell.self, forCellWithReuseIdentifier: ReaderHostedSwiftUICell.reuseIdentifier)
        coordinator.attach(to: cv)
        cv.layoutIfNeeded()
        cv.contentOffset = CGPoint(x: 0, y: 420)
        coordinator.scrollViewWillBeginDragging(cv)
        #endif

        // Background saveURL cloud import completes with NEW serverID, NEW serverArticleID,
        // redirected canonicalURL, DIFFERENT backend block locators, and emits "Saved: <title>"!
        let serverID = "01944444-4444-7444-8444-444444444444"
        let serverArticleID = "art-server-katelyn-200001"
        let serverURL = "https://x.com/katelyn/status/200001"
        let serverBlocks = (0..<8).map { idx in
            ContentBlock(
                locatorID: "srv_defuddle_blk_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Server Defuddle paragraph \(idx)."
            )
        }
        let dto = LibraryItemDTO(
            id: serverID,
            articleID: serverArticleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: localItem.savedAt,
            article: ArticleSummaryDTO(
                id: serverArticleID,
                sourceType: .web,
                canonicalURL: serverURL,
                sourceDomain: "x.com",
                title: "The new set of problems for engineers to solve",
                authors: ["Katelyn Lesse"],
                publishedAt: localItem.publishedAt,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 1125,
                contentVersion: 1
            )
        )
        let contentPayload = ArticleContentPayload(
            articleID: serverArticleID,
            contentVersion: 1,
            detectedLanguage: "en",
            blocks: serverBlocks
        )

        // Apply cloud import + migrate our isolated LiveTranslationCache instance as store does for .shared
        let applied = store.applyImportedCloudLibraryItem(
            dto: dto,
            content: contentPayload,
            localID: localID,
            fallbackItem: localItem,
            preferMarkdown: true
        )
        cache.rekeyArticleTranslation(
            fromArticleID: localArticleID,
            toArticleID: serverArticleID,
            oldTitle: localItem.title,
            newTitle: applied.synced.title
        )

        // 1. Exact toast fired, yet Reader navigation session identity NEVER changed (zero teardown!)
        #expect(store.bannerMessage == "Saved: The new set of problems for engineers to solve")
        #expect(store.selectedArticleID == serverID)
        #expect(store.selectedReaderSession?.id == initialSessionID)
        #expect(store.item(for: localID)?.id == serverID)
        #expect(store.hasActiveReader(forArticleID: serverArticleID))

        // 2. Active open body preserved (NOT overwritten by different server locators, no 2nd scrape)
        #expect(applied.preservedExistingBody == true)
        #expect(applied.synced.blocks.map(\.locatorID) == localItem.blocks.map(\.locatorID))
        #expect(applied.synced.bodyCompleteness == .full)

        // 3. In-flight translation STILL running seamlessly under serverArticleID with ZERO cancellation!
        #expect(cache.isTranslating(articleID: serverArticleID, targetLanguage: .zhHans))
        #expect(!cache.hasFailed(articleID: serverArticleID, targetLanguage: .zhHans))

        // 4. All sibling states reconciled cleanly (Summary cache on redirected URL, Folio, Audio, Annotations, Progress, Timestamps)
        #expect(ArticleAISummaryCache.shared.get(for: applied.synced, language: .en)?.text == "- Point A\n- Point B")
        #expect(store.folioMessages(for: serverID).count == 2)
        #expect(store.folioMessages(for: localID).count == 2)
        #expect(store.annotations(for: serverID).count == 1)
        #expect(store.annotations(for: serverID).first?.articleID == serverArticleID)
        #expect(store.audioPlayer.activeItem?.id == serverID)
        #expect(store.audioPlayer.activeItem?.articleID == serverArticleID)
        #expect(store.audioPlayer.activeItem?.blocks.map { $0.locatorID } == localItem.blocks.map(\.locatorID))
        #expect(store.lastReadTimestamps[serverID] == 1_772_123_456)
        let savedState = store.savedReadingState(for: applied.synced)
        #expect(savedState?.languageMode == "bilingual")
        #expect(savedState?.progressLocatorID == "client_blk_4")

        #if canImport(UIKit)
        // 5. CollectionView coordinator treats reconciled item as SAME article: ZERO scroll jump!
        let reconciledSnapshot = makeCollectionSnapshot(
            item: applied.synced,
            store: store,
            sessionArticleKey: localArticleID,
            isSummaryExpanded: true
        )
        coordinator.applySnapshot(reconciledSnapshot, callbacks: makeNoOpCallbacks())
        #expect(abs(cv.contentOffset.y - 420) < 1.0, "Reconciliation must NOT snap active Reader scroll back to top")
        #endif

        // 6. Toggling unrelated global banners while translation is streaming leaves everything intact
        store.bannerMessage = "Synced 3 new newsletters to Feeds"
        store.bannerMessage = nil
        store.bannerMessage = "Saved: Another article"
        #expect(cache.isTranslating(articleID: serverArticleID, targetLanguage: .zhHans))
        #expect(store.selectedReaderSession?.id == initialSessionID)

        // 7. Release paused SSE stream -> ALL blocks + title commit cleanly under serverArticleID!
        await releaseStream.open()
        await translationTask.value
        #expect(!cache.isTranslating(articleID: serverArticleID, targetLanguage: .zhHans))
        #expect(!cache.hasFailed(articleID: serverArticleID, targetLanguage: .zhHans))
        #expect(cache.translatedTitle(for: serverArticleID, originalTitle: applied.synced.title, targetLanguage: .zhHans) != nil)
        for block in localItem.blocks {
            #expect(cache.committedTranslatedText(for: block, targetLanguage: .zhHans) == "译-\(block.locatorID)")
        }
    }

    @Test("A partial first import stays on the existing skeleton until a complete edition is available")
    func incompletePendingImportUsesSkeletonUntilBodyIsReady() throws {
        var item = makeExtractedXArticle(id: "partial-reader", articleID: "partial-article", canonicalURL: "https://example.com/partial", blockCount: 3)
        item.bodyCompleteness = .partial
        item.importStatus = "processing"
        let partial = ArticleReaderView.computeDisplayBlocks(for: item)
        let store = ReaderPodAppStore(database: try .inMemory(), seedItems: [item], apiBaseURL: nil, overrideOnboardingCompleted: true)
        let awaiting = ArticleReaderView.resolveAwaitingExtraction(for: item, blocks: partial, isExtractingContent: false, hasCompletedExtractionCheck: true)
        #expect(awaiting)
        #expect(!ArticleReaderView.canRunFullArticleFeatures(for: item, blocks: partial))
        #if canImport(UIKit)
        let loading = makeCollectionSnapshot(item: item, store: store, sessionArticleKey: item.articleID, isAwaitingExtraction: awaiting)
        #expect(ReaderArticleCollectionCoordinator.buildItems(from: loading).map(\.id) == ["__reader_loading_skeleton"])
        #endif
        item.bodyCompleteness = .full
        item.importStatus = "ready"
        #expect(!ArticleReaderView.resolveAwaitingExtraction(for: item, blocks: partial, isExtractingContent: true, hasCompletedExtractionCheck: false))
        item.importStatus = "queued"
        #expect(ReaderPodAppStore.hasSubstantialExtractedBody(item))
        #expect(!ArticleReaderView.isPlaceholderOnlyBlocks(for: item, blocks: partial))
        #expect(!ArticleReaderView.resolveAwaitingExtraction(for: item, blocks: partial, isExtractingContent: true, hasCompletedExtractionCheck: false))
        item.bodyCompleteness = .partial
        item.accessState = .paywallPreview
        #expect(!ArticleReaderView.resolveAwaitingExtraction(for: item, blocks: partial, isExtractingContent: false, hasCompletedExtractionCheck: true))
        item.accessState = .fetchFailed
        item.importStatus = "failed"
        #expect(!ArticleReaderView.resolveAwaitingExtraction(for: item, blocks: partial, isExtractingContent: false, hasCompletedExtractionCheck: true))

        // Metadata alone cannot establish the first readable edition.
        var missingBody = makeExtractedXArticle(id: "missing-body", articleID: "missing-edition", canonicalURL: "https://example.com/missing", blockCount: 0)
        missingBody.bodyCompleteness = .full
        store.items.append(missingBody)
        #expect(!ReaderPodAppStore.hasSubstantialExtractedBody(missingBody))
        #expect(store.openExtractionPlan(for: missingBody.id)?.needsExtraction == true)
        for placeholder in [
            ContentBlock(locatorID: "queued", position: 0, blockType: "paragraph", plainText: "Queued for extraction from example.com."),
            ContentBlock(locatorID: "blk_0001_summary", position: 0, blockType: "paragraph", plainText: "Only the teaser is cached."),
        ] {
            var incomplete = missingBody
            incomplete.blocks = [placeholder]
            #expect(!ReaderPodAppStore.hasSubstantialExtractedBody(incomplete))
            #expect(ArticleReaderView.readerOpenAction(for: incomplete, blocks: incomplete.blocks) == .showSkeletonAndFetchFull)
            #expect(!ArticleReaderView.canRunFullArticleFeatures(for: incomplete, blocks: incomplete.blocks))
        }
        let first = ExtractedWebArticle(title: missingBody.title, authors: missingBody.authors, summary: "First complete capture",
            heroImageURL: nil, blocks: partial, estimatedReadingMinutes: 1, audioStreamURL: nil, isPodcast: false)
        store.applyExtractedWebArticle(first, targetID: missingBody.id, fallbackLocalID: missingBody.id)
        #expect(store.item(for: missingBody.id)?.blocks.isEmpty == false)

        // Unlike a provisional item, a synced accepted UUID with missing local
        // bytes cannot schedule an origin fetch. The stored-content hydration seam
        // is the only route to publishing its body here.
        let syncedID = UUID().uuidString
        let syncedArticleID = UUID().uuidString
        let syncedMissing = makeExtractedXArticle(id: syncedID, articleID: syncedArticleID,
            canonicalURL: "https://example.com/stored-missing", blockCount: 0)
        store.items.append(syncedMissing)
        #expect(store.isSyncedCloudLibraryItemID(syncedID))
        #expect(store.openExtractionPlan(for: syncedID)?.needsExtraction == false)
        store.applyExtractedWebArticle(first, targetID: syncedID, fallbackLocalID: syncedID)
        #expect(store.item(for: syncedID)?.blocks.isEmpty == true)
        let acceptedDTO = LibraryItemDTO(
            id: syncedID, articleID: syncedArticleID, state: .queue, savedVia: syncedMissing.savedVia,
            article: ArticleSummaryDTO(id: syncedArticleID, sourceType: .web, canonicalURL: syncedMissing.canonicalURL,
                sourceDomain: "example.com", title: syncedMissing.title, contentVersion: 1)
        )
        let storedPayload = ArticleContentPayload(articleID: syncedArticleID, contentVersion: 1,
            detectedLanguage: "en", blocks: partial)
        store.applyBackgroundHydratedContent(storedPayload, for: acceptedDTO, preferMarkdown: true)
        #expect(store.item(for: syncedID)?.blocks == partial)
        #expect(store.item(for: syncedID)?.contentVersion == 1)
    }

    @Test("Public and authorized editions of one URL have independent positions and language modes")
    func protectedEditionReadingStateDoesNotMirrorPublicURL() throws {
        let url = "https://example.com/shared-edition"
        let publicItem = makeExtractedXArticle(id: "public-item", articleID: "public-article", canonicalURL: url, blockCount: 12)
        var privateItem = makeExtractedXArticle(id: "protected-item", articleID: "protected-article", canonicalURL: url, blockCount: 12)
        privateItem.savedVia = .authorizedWeb
        privateItem.accessState = .authorizedFull
        let store = ReaderPodAppStore(database: try .inMemory(), seedItems: [publicItem, privateItem], apiBaseURL: nil, overrideOnboardingCompleted: true)
        store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: privateItem)
        store.saveArticleReadingProgress(for: privateItem, locatorID: "client_blk_10", ratio: 0.9)
        #expect(store.savedReadingState(for: publicItem) == nil)
        let unsavedPublic = makeExtractedXArticle(id: "new-public-preview", articleID: "new-public-preview-edition", canonicalURL: url, blockCount: 12)
        #expect(store.resolvedLibraryItem(for: unsavedPublic).id == publicItem.id)
        var unsavedPrivate = makeExtractedXArticle(id: "new-protected-preview", articleID: "new-protected-preview-edition", canonicalURL: url, blockCount: 12)
        unsavedPrivate.savedVia = .authorizedWeb
        unsavedPrivate.accessState = .authorizedFull
        #expect(store.resolvedLibraryItem(for: unsavedPrivate).id == unsavedPrivate.id)
        store.saveArticleLanguageMode(.fullTranslation, targetLanguage: .zhHans, for: publicItem)
        store.saveArticleReadingProgress(for: publicItem, locatorID: "client_blk_2", ratio: 0.25)
        #expect(store.savedReadingState(for: privateItem)?.progressLocatorID == "client_blk_10")
        #expect(store.savedReadingState(for: privateItem)?.progressRatio == 0.9)
        #expect(store.savedReadingState(for: privateItem)?.languageMode == "bilingual")
        #expect(store.savedReadingState(for: publicItem)?.progressLocatorID == "client_blk_2")
        #expect(store.savedReadingState(for: publicItem)?.progressRatio == 0.25)

        let protectedBefore = store.item(for: privateItem.id)
        let repeatedPublicSave = try #require(store.saveURL(url))
        #expect(repeatedPublicSave.deduplicated)
        #expect(repeatedPublicSave.item.id == publicItem.id)
        #expect(repeatedPublicSave.item.accessState == .publicFull)
        #expect(store.item(for: privateItem.id) == protectedBefore)
        #expect(store.resolvedLibraryItem(for: unsavedPublic).id == publicItem.id)
    }

    @Test("Historical progress keeps its complete pair while an explicit live position wins over stale cloud progress")
    func mergeHistoricalProgressAndExplicitLivePosition() throws {
        let url = "https://example.com/reader-progress-pair"
        var local = makeExtractedXArticle(id: "progress-pair-local", articleID: "progress-pair-local-art", canonicalURL: url, blockCount: 12)
        local.progressRatio = 0.8
        local.progressLocatorID = local.blocks[8].locatorID
        var remote = makeExtractedXArticle(id: "progress-pair-remote", articleID: "progress-pair-remote-art", canonicalURL: url, blockCount: 12)
        remote.progressRatio = 0.2
        remote.progressLocatorID = remote.blocks[2].locatorID
        let store = ReaderPodAppStore(database: try .inMemory(), seedItems: [local, remote], apiBaseURL: nil, overrideOnboardingCompleted: true)

        var historical = remote
        store.syncReadingStateAndProgress(from: local, into: &historical)
        #expect(historical.progressRatio == 0.8)
        #expect(historical.progressLocatorID == local.blocks[8].locatorID)

        // Actual current-reader save, not an inferred URL mirror, owns the viewport.
        store.selectedArticleID = local.id
        store.saveArticleReadingProgress(for: local, locatorID: local.blocks[2].locatorID, ratio: 0.2)
        var incoming = historical
        store.reconcileItemIdentity(from: local, to: &incoming)
        #expect(incoming.progressRatio == 0.2)
        #expect(incoming.progressLocatorID == local.blocks[2].locatorID)
        #expect(store.savedReadingState(for: incoming)?.progressRatio == 0.2)
        #expect(store.savedReadingState(for: incoming)?.progressLocatorID == local.blocks[2].locatorID)
    }

    @Test("A saved identity can acquire new metadata without advertising an unfetched body edition")
    func importSaveKeepsRetainedBodyEdition() throws {
        let localID = "local-reader-" + UUID().uuidString
        let articleID = "local-body-" + UUID().uuidString
        var localItem = makeExtractedXArticle(id: localID, articleID: articleID, canonicalURL: "https://example.com/reader-continuity", blockCount: 30)
        localItem.bodyCompleteness = .full
        localItem.contentVersion = 1
        // The App test target uses the platform SQLite API for the failure injection,
        // not GRDB's transitive symbols. A separate connection can only see an on-disk
        // database, so create an isolated real WAL database for this fixture.
        let databaseDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-edition-\(UUID().uuidString)", isDirectory: true)
        let databasePath = databaseDirectory.appendingPathComponent("fixture.sqlite").path
        let db = try ReaderPodDatabase.atPath(databasePath)
        var fixtureConnectionCloseFailed = false
        // Never unlink a live WAL database. A failed close keeps the isolated
        // fixture on disk and records a failing test issue instead of hiding it.
        defer {
            do {
                try db.dbWriter.close()
                if !fixtureConnectionCloseFailed {
                    try FileManager.default.removeItem(at: databaseDirectory)
                }
            } catch {
                Issue.record("Unable to close and remove the isolated edition fixture: \(error)")
            }
        }

        func executeFixtureSQL(_ sql: String) throws {
            var connection: OpaquePointer?
            let openCode = sqlite3_open_v2(databasePath, &connection, SQLITE_OPEN_READWRITE, nil)
            defer {
                if let connection {
                    let closeCode = sqlite3_close(connection)
                    if closeCode != SQLITE_OK {
                        fixtureConnectionCloseFailed = true
                        Issue.record("Unable to close the isolated fixture SQL connection (code \(closeCode)).")
                    }
                }
            }
            try #require(openCode == SQLITE_OK)
            let opened = try #require(connection)
            try #require(sqlite3_busy_timeout(opened, 5_000) == SQLITE_OK)
            try #require(sqlite3_exec(opened, sql, nil, nil, nil) == SQLITE_OK)
        }
        // Scope the store and all its fixture operations before closing the pool.
        do {
            let store = ReaderPodAppStore(database: db, seedItems: [localItem], apiBaseURL: nil, overrideOnboardingCompleted: true)
            store.selectedArticleID = localID
            let session = store.selectedReaderSession?.id
            store.updateReadingProgress(itemID: localID, locatorID: localItem.blocks[26].locatorID, ratio: 0.9)
            let remoteID = UUID().uuidString
            let remoteArticleID = "server-body-" + UUID().uuidString
            let dto = LibraryItemDTO(
                id: remoteID, articleID: remoteArticleID, state: .queue, savedVia: .manual,
                importStatus: .ready, savedAt: localItem.savedAt,
                article: ArticleSummaryDTO(id: remoteArticleID, sourceType: .web, canonicalURL: localItem.canonicalURL,
                    sourceDomain: "example.com", title: localItem.title, authors: localItem.authors,
                    publishedAt: localItem.publishedAt, detectedLanguage: "en", accessState: .publicFull,
                    wordCount: 250, contentVersion: 2)
            )
            let result = store.applyImportedCloudLibraryItem(dto: dto, content: nil, localID: localID, fallbackItem: localItem, preferMarkdown: true)
            #expect(store.selectedReaderSession?.id == session)
            #expect(result.preservedExistingBody)
            #expect(result.synced.blocks == localItem.blocks)
            #expect(result.synced.contentVersion == localItem.contentVersion)
            #expect(store.item(for: remoteID)?.progressLocatorID == localItem.blocks[26].locatorID)
            #expect(!ReaderPodAppStore.shouldAnonymouslyReExtractDuplicate(result.synced))
            #expect(!ReaderPodAppStore.shouldAnonymouslySupplementSyncedItem(result.synced, backendTextCount: 0, backendHasCover: false))
            let lateOrigin = ExtractedWebArticle(
                title: "Late origin response", authors: ["Other"], summary: "Other body",
                heroImageURL: nil, blocks: makeExtractedXArticle(id: "late", articleID: "late", blockCount: 35).blocks,
                estimatedReadingMinutes: 5, audioStreamURL: nil, isPodcast: false
            )
            store.applyExtractedWebArticle(lateOrigin, targetID: remoteID, fallbackLocalID: localID)
            #expect(store.item(for: remoteID)?.blocks == localItem.blocks)
            #expect(store.item(for: remoteID)?.contentVersion == 1)

            // A genuinely published complete edition is accepted only as a whole, after the
            // current reading session closes; the source retained its original version above.
            let revisedBlocks = localItem.blocks + [ContentBlock(
                locatorID: "reviewed-addendum", position: 30, blockType: "paragraph", plainText: "Reviewed correction adds a missing final paragraph."
            )]
            let revisedPayload = ArticleContentPayload(
                articleID: remoteArticleID, contentVersion: 2, detectedLanguage: "en",
                blocks: revisedBlocks
            )
            store.applyBackgroundHydratedContent(revisedPayload, for: dto, preferMarkdown: true)
            #expect(store.item(for: remoteID)?.contentVersion == 1)
            #expect(store.item(for: remoteID)?.blocks == localItem.blocks)
            store.selectedArticleID = nil
            let staleDTO = LibraryItemDTO(
                id: remoteID, articleID: remoteArticleID, state: .queue, savedVia: .manual,
                importStatus: .ready, savedAt: localItem.savedAt,
                article: ArticleSummaryDTO(id: remoteArticleID, sourceType: .web, canonicalURL: localItem.canonicalURL,
                    sourceDomain: "example.com", title: localItem.title, authors: localItem.authors,
                    publishedAt: localItem.publishedAt, detectedLanguage: "en", accessState: .publicFull,
                    wordCount: 250, contentVersion: 1)
            )
            let replay = ArticleContentPayload(articleID: remoteArticleID, contentVersion: 1,
                detectedLanguage: "en", blocks: revisedBlocks)
            store.applyBackgroundHydratedContent(replay, for: staleDTO, preferMarkdown: true)
            #expect(store.item(for: remoteID)?.blocks == localItem.blocks)
            #expect(store.item(for: remoteID)?.contentVersion == 1)
            let retained = try #require(store.item(for: remoteID))
            let repeatedSave = store.applyImportedCloudLibraryItem(dto: staleDTO, content: replay, localID: remoteID, fallbackItem: retained, preferMarkdown: true)
            #expect(repeatedSave.preservedExistingBody)
            #expect(repeatedSave.synced.blocks == localItem.blocks)
            #expect(repeatedSave.synced.contentVersion == 1)

            // Exercise the actual SQLite transaction with a deterministic local write
            // failure. The production cache/row must still represent the prior edition.
            ArticleDocumentProjectionCache.shared.cacheExtracted(
                articleID: remoteArticleID, blocks: localItem.blocks, markdownBody: nil,
                contentSha256: nil, tables: [:], codeLanguages: [:]
            )
            let priorProjection = ArticleDocumentProjectionCache.shared.cachedDocument(for: remoteArticleID)
            try executeFixtureSQL("CREATE TRIGGER fixture_reject_edition BEFORE INSERT ON local_content_blocks BEGIN SELECT RAISE(ABORT, 'fixture rejects persisted body'); END;")
            store.applyBackgroundHydratedContent(revisedPayload, for: dto, preferMarkdown: true)
            #expect(store.item(for: remoteID)?.contentVersion == 1)
            #expect(store.item(for: remoteID)?.blocks == localItem.blocks)
            #expect(ArticleDocumentProjectionCache.shared.cachedDocument(for: remoteArticleID) == priorProjection)
            #expect(try db.fetchItem(id: remoteID)?.contentVersion == 1)
            #expect(try db.fetchContentBlocks(articleID: remoteArticleID) == localItem.blocks)
            // The ordinary import response is also prohibited from publishing a new
            // edition/alias if the same real transaction fails.
            let failedSave = store.applyImportedCloudLibraryItem(dto: dto, content: revisedPayload, localID: remoteID,
                fallbackItem: try #require(store.item(for: remoteID)), preferMarkdown: true)
            #expect(failedSave.synced.contentVersion == 1)
            #expect(store.item(for: remoteID)?.blocks == localItem.blocks)
            #expect(ArticleDocumentProjectionCache.shared.cachedDocument(for: remoteArticleID) == priorProjection)
            try executeFixtureSQL("DROP TRIGGER fixture_reject_edition")

            store.applyBackgroundHydratedContent(revisedPayload, for: dto, preferMarkdown: true)
            let expected = MarkdownBlockProjector.resolveBlocks(from: revisedPayload, preferMarkdown: true).blocks
            #expect(store.item(for: remoteID)?.contentVersion == 2)
            #expect(store.item(for: remoteID)?.blocks == expected)
            let persisted = try db.fetchItem(id: remoteID)
            #expect(persisted?.contentVersion == 2)
            #expect(try db.fetchContentBlocks(articleID: remoteArticleID) == revisedBlocks)
            #expect(store.item(for: remoteID)?.progressLocatorID == localItem.blocks[26].locatorID)
        }
    }

    @Test("Cloud sync reconciling provisional local X-import preserves body, session identity, Folio, Audio, Summary cache, Annotations, and Reading State")
    func cloudSyncReconciliationPreservesAllActiveReaderBehaviors() async throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-reconcile-cloud-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let localID = UUID().uuidString
        let localArticleID = UUID().uuidString
        let localItem = makeExtractedXArticle(
            id: localID,
            articleID: localArticleID,
            canonicalURL: "https://x.com/katelyn/status/999001"
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [localItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = localID
        let initialSessionID = try #require(store.selectedReaderSession?.id)
        store.saveArticleLanguageMode(.bilingual, targetLanguage: .zhHans, for: localItem)
        store.saveArticleReadingProgress(for: localItem, locatorID: "client_blk_4", ratio: 0.55)
        store.folioThreads[localID] = [
            FolioMessage(isUser: true, text: "What are the three new engineering bottlenecks?"),
            FolioMessage(isUser: false, text: "Verification, system decomposition, and context curation.")
        ]
        _ = store.upsertAnnotation(
            item: localItem,
            locatorID: "client_blk_2",
            quotedText: "verifying systems behavior under failure",
            noteBody: "Core thesis"
        )
        store.audioPlayer.activeItem = localItem
        ArticleAISummaryCache.shared.set(
            .init(text: "- Summary bullet 1\n- Summary bullet 2"),
            for: localItem,
            language: .en
        )

        let serverID = "01955555-5555-7555-8555-555555555555"
        let serverArticleID = "art-server-x-999001"
        let remoteDTO = LibraryItemDTO(
            id: serverID,
            articleID: serverArticleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: localItem.savedAt,
            article: ArticleSummaryDTO(
                id: serverArticleID,
                sourceType: .web,
                canonicalURL: "https://x.com/katelyn/status/999001",
                sourceDomain: "x.com",
                title: "The new set of problems for engineers to solve",
                authors: ["Katelyn Lesse"],
                publishedAt: localItem.publishedAt,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 1125,
                contentVersion: 2
            )
        )

        var backgroundQueue: [LibraryItemDTO] = []
        let merged = store.applyFetchedCloudLibraryDTOs(
            [remoteDTO],
            dtosNeedingBackgroundContent: &backgroundQueue
        )
        #expect(merged)

        let synced = try #require(store.item(for: serverID))
        #expect(synced.blocks.count == localItem.blocks.count)
        #expect(synced.bodyCompleteness == .full)
        #expect(store.selectedArticleID == serverID)
        #expect(store.selectedReaderSession?.id == initialSessionID)
        #expect(store.item(for: localID)?.id == serverID)
        #expect(store.folioMessages(for: serverID).count == 2)
        #expect(store.folioMessages(for: localID).count == 2)
        #expect(store.annotations(for: serverID).count == 1)
        #expect(store.annotations(for: serverID).first?.articleID == serverArticleID)
        #expect(store.audioPlayer.activeItem?.id == serverID)
        #expect(store.audioPlayer.activeItem?.articleID == serverArticleID)
        let readingState = store.savedReadingState(for: synced)
        #expect(readingState?.languageMode == "bilingual")
        #expect(readingState?.progressLocatorID == "client_blk_4")
    }

    @Test("reloadFromDatabase after offline flush replaces localID with serverID without stranding selectedArticleID or losing Folio/Audio")
    func reloadFromDatabaseReconcilesOpenArticleIdentity() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-reload-reconcile-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let localID = UUID().uuidString
        let localArticleID = UUID().uuidString
        let localItem = makeExtractedXArticle(
            id: localID,
            articleID: localArticleID,
            canonicalURL: "https://example.com/offline-queued-essay"
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [localItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = localID
        let initialSessionID = try #require(store.selectedReaderSession?.id)
        store.folioThreads[localID] = [FolioMessage(isUser: true, text: "Offline question")]
        store.audioPlayer.activeItem = localItem
        store.saveArticleLanguageMode(.fullTranslation, targetLanguage: .zhHans, for: localItem)

        // Simulate OfflineImportSyncEngine.flushPendingImports deleting localID in SQLite and saving serverID
        let serverID = "01966666-6666-7666-8666-666666666666"
        let serverArticleID = "art-server-offline-1"
        let libStore = LibraryStore(database: db)
        try libStore.deleteItem(id: localID)
        var serverRecord = localItem.toLocalRecord
        serverRecord.id = serverID
        serverRecord.articleID = serverArticleID
        try libStore.upsert(serverRecord)

        store.reloadFromDatabase()

        #expect(store.selectedArticleID == serverID)
        #expect(store.selectedReaderSession?.id == initialSessionID)
        #expect(store.item(for: serverID) != nil)
        #expect(store.item(for: localID)?.id == serverID)
        #expect(store.item(for: serverID)?.blocks.count == localItem.blocks.count)
        #expect(store.folioMessages(for: serverID).count == 1)
        #expect(store.audioPlayer.activeItem?.id == serverID)
        #expect(store.savedReadingState(for: try #require(store.item(for: serverID)))?.languageMode == "fullTranslation")
    }

    @Test("Whole-family background mutations (dedup, background hydration, background supplement, preview save, inFlightSaveURLKeys) never tear down or overwrite open Reader")
    func wholeFamilyBackgroundMutationsProtectOpenReaderState() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-whole-family-bg-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        // 1. deduplicateLibraryItems preserves selectedReaderSession + migrates Folio/Audio/Summary
        let loser = makeExtractedXArticle(
            id: "dedup-loser",
            articleID: "art-loser",
            canonicalURL: "https://example.com/shared-article",
            blockCount: 4
        )
        let winner = makeExtractedXArticle(
            id: "dedup-winner",
            articleID: "art-winner",
            canonicalURL: "https://example.com/shared-article",
            blockCount: 10
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.items = [loser, winner]
        store.selectedArticleID = loser.id
        let sessionID = try #require(store.selectedReaderSession?.id)
        store.folioThreads[loser.id] = [FolioMessage(isUser: true, text: "Dedup Folio question")]
        store.audioPlayer.activeItem = loser

        store.deduplicateLibraryItems(trigger: "unit_test")
        #expect(store.selectedArticleID == winner.id)
        #expect(store.selectedReaderSession?.id == sessionID)
        #expect(store.folioMessages(for: winner.id).count == 1)
        #expect(store.audioPlayer.activeItem?.id == winner.id)

        // 2. applyBackgroundHydratedContent never overwrites an actively open .full article's blocks
        let openItem = try #require(store.item(for: winner.id))
        let originalLocators = openItem.blocks.map(\.locatorID)
        let hydrateDTO = LibraryItemDTO(
            id: openItem.id,
            articleID: openItem.articleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: openItem.savedAt,
            article: ArticleSummaryDTO(
                id: openItem.articleID,
                sourceType: .web,
                canonicalURL: openItem.canonicalURL,
                sourceDomain: openItem.sourceDomain,
                title: openItem.title,
                authors: openItem.authors,
                publishedAt: openItem.publishedAt,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 900,
                contentVersion: openItem.contentVersion
            )
        )
        let differentHydratedPayload = ArticleContentPayload(
            articleID: openItem.articleID,
            contentVersion: openItem.contentVersion,
            detectedLanguage: "en",
            blocks: (0..<10).map { idx in
                ContentBlock(locatorID: "hydrated_other_\(idx)", position: idx, blockType: "paragraph", plainText: "Hydrated replacement \(idx)")
            }
        )
        store.applyBackgroundHydratedContent(differentHydratedPayload, for: hydrateDTO, preferMarkdown: true)
        #expect(store.item(for: openItem.id)?.blocks.map(\.locatorID) == originalLocators)

        // 3. applyExtractedWebArticle(showSavedBanner: true) preserves open .full blocks & migrates Summary cache on redirect
        ArticleAISummaryCache.shared.set(.init(text: "- Pre-redirect summary"), for: openItem, language: .en)
        let extractedReplacement = ExtractedWebArticle(
            title: openItem.title,
            authors: openItem.authors,
            summary: openItem.summary,
            heroImageURL: nil,
            blocks: (0..<9).map { idx in
                ContentBlock(locatorID: "reextract_\(idx)", position: idx, blockType: "paragraph", plainText: "Re-extracted paragraph \(idx) with plenty of prose text for completeness.")
            },
            estimatedReadingMinutes: 6,
            audioStreamURL: nil,
            isPodcast: false,
            publishedAt: openItem.publishedAt,
            canonicalURL: URL(string: "https://example.com/shared-article-canonical")
        )
        store.applyExtractedWebArticle(extractedReplacement, targetID: openItem.id, fallbackLocalID: openItem.id, showSavedBanner: true)
        let afterExtract = try #require(store.item(for: openItem.id))
        #expect(afterExtract.blocks.map(\.locatorID) == originalLocators)
        #expect(ArticleAISummaryCache.shared.get(for: afterExtract, language: .en)?.text == "- Pre-redirect summary")

        // 4. savePreviewItemToQueue migrates Folio thread & Audio activeItem cleanly
        let preview = makeExtractedXArticle(
            id: "preview-card-77",
            articleID: "art-preview-77",
            canonicalURL: "https://example.com/discover-preview-77"
        )
        store.folioThreads[preview.id] = [FolioMessage(isUser: true, text: "Preview Folio question")]
        store.audioPlayer.activeItem = preview
        let savedPreview = store.savePreviewItemToQueue(preview, suppressBanner: true)
        #expect(store.folioMessages(for: savedPreview.id).count == 1)
        #expect(store.audioPlayer.activeItem?.id == savedPreview.id)

        // 5. Duplicate saveURL while same URL is already in-flight does NOT trigger duplicate re-extract banner
        let queuedURL = "https://example.com/x-race-article"
        let queuedItem = LibraryItemViewModel(
            id: "queued-race-1",
            articleID: "art-race-1",
            sourceType: .web,
            canonicalURL: queuedURL,
            sourceDomain: "example.com",
            title: "Race Article",
            authors: [],
            summary: "Queued for extraction",
            state: .queue,
            queueOrder: 1,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension
        )
        store.items.insert(queuedItem, at: 0)
        let urlKey = ReaderPodAppStore.normalizedCanonicalURLKey(queuedURL)
        store.inFlightSaveURLKeys.insert(urlKey)
        defer { store.inFlightSaveURLKeys.remove(urlKey) }
        store.bannerMessage = nil
        _ = store.saveURL(queuedURL, savedVia: .shareExtension, silentDuplicateBanner: false)
        #expect(store.bannerMessage == String(localized: "Already in your Queue."))
    }

    @Test("ReaderDepthLease active-reader ownership prevents dying Reader onDisappear from assassinating a reconciled live Reader's translation")
    func dyingReaderLeaseCannotAssassinateReconciledLiveReader() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-lease-guard-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let localItem = makeExtractedXArticle(id: "local-1", articleID: "art-local-1", canonicalURL: "https://x.com/u/status/555")
        var serverItem = makeExtractedXArticle(id: "server-1", articleID: "art-server-1", canonicalURL: "https://x.com/u/status/555")
        let store = ReaderPodAppStore(database: db, seedItems: [localItem], apiBaseURL: nil, overrideOnboardingCompleted: true)

        let oldViewLease = ReaderDepthLease()
        let newViewLease = ReaderDepthLease()
        oldViewLease.acquire(store: store, item: localItem)
        store.reconcileItemIdentity(from: localItem, to: &serverItem)
        newViewLease.acquire(store: store, item: serverItem)

        // Dying old view releases its lease -> new view still owns the reconciled article!
        oldViewLease.release(isShowingAuthorDetail: false, hasPushedSimilar: false)
        #expect(store.hasActiveReader(forArticleID: "art-local-1") == true)
        #expect(store.hasActiveReader(forArticleID: "art-server-1") == true)
        #expect(store.activeReaderDepth == 1)

        // When the live view actually closes -> ownership drops to false so translation cancels cleanly.
        newViewLease.release(isShowingAuthorDetail: false, hasPushedSimilar: false)
        #expect(store.hasActiveReader(forArticleID: "art-server-1") == false)
        #expect(store.activeReaderDepth == 0)
    }

    @Test("Finding #1: Client extraction & failure callbacks completing after localID -> serverID reconciliation update the reconciled server row")
    func clientExtractionCompletingAfterIdentityReconciliationUpdatesReconciledServerItem() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-finding1-extract-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let localID = UUID().uuidString
        let localArticleID = UUID().uuidString
        let queuedLocal = LibraryItemViewModel(
            id: localID,
            articleID: localArticleID,
            sourceType: .web,
            canonicalURL: "https://t.co/finding1-race",
            sourceDomain: "x.com",
            title: "Queued X Essay",
            authors: [],
            summary: "Queued for extraction",
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .empty
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [queuedLocal],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = localID

        // Background cloud save reconciles localID -> serverID BEFORE client extraction finishes (stub empty backend blocks)
        let serverID = "01977777-7777-7777-8777-777777777777"
        let serverArticleID = "art-server-finding1"
        let stubDTO = LibraryItemDTO(
            id: serverID,
            articleID: serverArticleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .queued,
            savedAt: queuedLocal.savedAt,
            article: ArticleSummaryDTO(
                id: serverArticleID,
                sourceType: .web,
                canonicalURL: "https://x.com/author/status/1001",
                sourceDomain: "x.com",
                title: "Queued X Essay",
                authors: ["Author"],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 0,
                contentVersion: 1
            )
        )
        _ = store.applyImportedCloudLibraryItem(
            dto: stubDTO,
            content: nil,
            localID: localID,
            fallbackItem: queuedLocal,
            preferMarkdown: true
        )
        #expect(store.item(for: serverID)?.blocks.isEmpty == true)
        #expect(store.openExtractionPlan(for: localID)?.needsExtraction == true)

        // Now client extraction (which started with localID) completes -> MUST update reconciled serverID!
        let extractedBlocks = (0..<5).map { idx in
            ContentBlock(
                locatorID: "client_late_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Client extracted paragraph \(idx) with substantial readable prose to satisfy full completeness."
            )
        }
        let extracted = ExtractedWebArticle(
            title: "Full Extracted X Essay",
            authors: ["Author"],
            summary: "Extracted summary",
            heroImageURL: nil,
            blocks: extractedBlocks,
            estimatedReadingMinutes: 4,
            audioStreamURL: nil,
            isPodcast: false,
            publishedAt: nil,
            canonicalURL: URL(string: "https://x.com/author/status/1001")
        )
        store.applyExtractedWebArticle(extracted, targetID: localID, fallbackLocalID: localID, showSavedBanner: false)

        let updated = try #require(store.item(for: serverID))
        #expect(updated.blocks.map(\.locatorID) == extractedBlocks.map(\.locatorID))
        #expect(updated.bodyCompleteness == .full)
        #expect(updated.importStatus == "ready")

        // Also verify markExtractionFailed resolves reconciled localID -> serverID on another empty item
        let failLocalID = UUID().uuidString
        let failServerID = "01977777-7777-7777-8777-777777777778"
        let failLocal = LibraryItemViewModel(
            id: failLocalID,
            articleID: "art-fail-local",
            sourceType: .web,
            canonicalURL: "https://t.co/finding1-fail",
            sourceDomain: "example.com",
            title: "Unreadable Page",
            authors: [],
            summary: "Queued for extraction",
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 0,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .empty
        )
        store.items.insert(failLocal, at: 0)
        let failDTO = LibraryItemDTO(
            id: failServerID,
            articleID: "art-fail-server",
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .queued,
            savedAt: failLocal.savedAt,
            article: ArticleSummaryDTO(
                id: "art-fail-server",
                sourceType: .web,
                canonicalURL: "https://example.com/unreadable-page",
                sourceDomain: "example.com",
                title: "Unreadable Page",
                authors: [],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 0,
                contentVersion: 1
            )
        )
        _ = store.applyImportedCloudLibraryItem(
            dto: failDTO,
            content: nil,
            localID: failLocalID,
            fallbackItem: failLocal,
            preferMarkdown: true
        )
        store.markExtractionFailed(targetID: failLocalID, fallbackLocalID: failLocalID, error: .unreadableContent, showBanner: false)
        let failedRow = try #require(store.item(for: failServerID))
        #expect(failedRow.importStatus == "failed")
        #expect(failedRow.fallbackReason != nil)
    }

    @Test("Finding #2: Cloud sync web reconciliation persists preserved content_blocks to SQLite across cold restart")
    func cloudSyncWebReconciliationPersistsBodyToSQLiteAcrossColdRestart() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-finding2-cold-restart-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let localID = UUID().uuidString
        let localArticleID = UUID().uuidString
        let localItem = makeExtractedXArticle(
            id: localID,
            articleID: localArticleID,
            canonicalURL: "https://x.com/katelyn/status/202020",
            blockCount: 6
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [localItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = localID

        let serverID = "01988888-8888-7888-8888-888888888888"
        let serverArticleID = "art-server-cold-202020"
        let remoteDTO = LibraryItemDTO(
            id: serverID,
            articleID: serverArticleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: localItem.savedAt,
            article: ArticleSummaryDTO(
                id: serverArticleID,
                sourceType: .web,
                canonicalURL: "https://x.com/katelyn/status/202020",
                sourceDomain: "x.com",
                title: localItem.title,
                authors: localItem.authors,
                publishedAt: localItem.publishedAt,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 900,
                contentVersion: 2
            )
        )
        var backgroundQueue: [LibraryItemDTO] = []
        #expect(store.applyFetchedCloudLibraryDTOs([remoteDTO], dtosNeedingBackgroundContent: &backgroundQueue))

        // Simulate full cold app restart reading strictly from SQLite
        let reopenedDB = try ReaderPodDatabase.atPath(tempURL.path)
        let coldStore = ReaderPodAppStore(
            database: reopenedDB,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let reloaded = try #require(coldStore.item(for: serverID))
        #expect(reloaded.articleID == serverArticleID)
        #expect(reloaded.bodyCompleteness == .full)
        #expect(reloaded.blocks.count == localItem.blocks.count)
        #expect(reloaded.blocks.map(\.plainText) == localItem.blocks.map(\.plainText))
        #expect(coldStore.items.contains(where: { $0.id == localID }) == false)
    }

    @Test("Finding #3a: applyImportedCloudLibraryItem eliminates duplicates and reconciles localID in BOTH array orderings")
    func applyImportedCloudLibraryItemDeduplicatesBothOrderingsWithoutZombieLocalRow() throws {
        for localFirst in [true, false] {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("readerpod-finding3a-\(localFirst)-\(UUID().uuidString).sqlite")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let db = try ReaderPodDatabase.atPath(tempURL.path)

            let localID = UUID().uuidString
            let localArticleID = UUID().uuidString
            let serverID = "01999999-9999-7999-8999-99999999999\(localFirst ? "1" : "2")"
            let serverArticleID = "art-server-dup-\(localFirst ? "1" : "2")"
            let canonicalURL = "https://x.com/katelyn/status/30303\(localFirst ? "1" : "2")"

            var localItem = makeExtractedXArticle(
                id: localID,
                articleID: localArticleID,
                canonicalURL: "https://t.co/short-\(localFirst ? "1" : "2")",
                blockCount: 6
            )
            localItem.tags = ["local-tag"]
            localItem.note = "Local reader note"

            var existingRemote = makeExtractedXArticle(
                id: serverID,
                articleID: serverArticleID,
                canonicalURL: canonicalURL,
                blockCount: 2
            )
            existingRemote.isFavorite = true
            existingRemote.tags = ["remote-tag"]

            let store = ReaderPodAppStore(
                database: db,
                seedItems: [],
                apiBaseURL: nil,
                overrideOnboardingCompleted: true
            )
            store.items = localFirst ? [localItem, existingRemote] : [existingRemote, localItem]
            store.selectedArticleID = localID
            let initialSessionID = try #require(store.selectedReaderSession?.id)
            store.folioThreads[localID] = [FolioMessage(isUser: true, text: "Dup order question")]

            let dto = LibraryItemDTO(
                id: serverID,
                articleID: serverArticleID,
                state: .queue,
                savedVia: .shareExtension,
                importStatus: .ready,
                savedAt: localItem.savedAt,
                article: ArticleSummaryDTO(
                    id: serverArticleID,
                    sourceType: .web,
                    canonicalURL: canonicalURL,
                    sourceDomain: "x.com",
                    title: localItem.title,
                    authors: localItem.authors,
                    publishedAt: localItem.publishedAt,
                    detectedLanguage: "en",
                    accessState: .publicFull,
                    wordCount: 900,
                    contentVersion: 1
                )
            )
            let applied = store.applyImportedCloudLibraryItem(
                dto: dto,
                content: nil,
                localID: localID,
                fallbackItem: localItem,
                preferMarkdown: true
            )

            #expect(store.items.filter { $0.id == serverID }.count == 1)
            #expect(store.items.contains(where: { $0.id == localID }) == false)
            #expect(store.selectedArticleID == serverID)
            #expect(store.selectedReaderSession?.id == initialSessionID)
            #expect(store.item(for: localID)?.id == serverID)
            #expect(applied.synced.isFavorite == true)
            #expect(applied.synced.tags.contains("local-tag"))
            #expect(applied.synced.tags.contains("remote-tag"))
            #expect(applied.synced.note == "Local reader note")
            #expect(store.folioMessages(for: serverID).count == 1)
            #expect(store.folioMessages(for: localID).count == 1)

            // Review #2 Finding #4: deleteItem called with pre-reconciliation localID deletes the reconciled server row across memory, SQLite, Folio, and selection
            store.deleteItem(localID)
            #expect(store.selectedArticleID == nil)
            #expect(store.item(for: serverID) == nil)
            #expect(store.item(for: localID) == nil)
            #expect(store.folioMessages(for: serverID).isEmpty)
            let persistedAfterDelete = try LibraryStore(database: db).fetchItems(sort: .manual)
            #expect(persistedAfterDelete.contains(where: { $0.id == serverID || $0.id == localID }) == false)

            // Also verify bulkDelete with pre-reconciliation localID removes the reconciled server row completely
            let bulkLocalID = UUID().uuidString
            let bulkServerID = "01999999-9999-7999-8999-99999999998\(localFirst ? "1" : "2")"
            let bulkLocal = makeExtractedXArticle(
                id: bulkLocalID,
                articleID: "art-bulk-local-\(localFirst ? "1" : "2")",
                canonicalURL: "https://x.com/katelyn/status/80808\(localFirst ? "1" : "2")",
                blockCount: 4
            )
            store.items = [bulkLocal]
            store.selectedArticleID = bulkLocalID
            store.folioThreads[bulkLocalID] = [FolioMessage(isUser: true, text: "Bulk Folio")]
            let bulkDTO = LibraryItemDTO(
                id: bulkServerID,
                articleID: "art-bulk-server-\(localFirst ? "1" : "2")",
                state: .queue,
                savedVia: .shareExtension,
                importStatus: .ready,
                savedAt: bulkLocal.savedAt,
                article: ArticleSummaryDTO(
                    id: "art-bulk-server-\(localFirst ? "1" : "2")",
                    sourceType: .web,
                    canonicalURL: bulkLocal.canonicalURL,
                    sourceDomain: "x.com",
                    title: bulkLocal.title,
                    authors: bulkLocal.authors,
                    publishedAt: bulkLocal.publishedAt,
                    detectedLanguage: "en",
                    accessState: .publicFull,
                    wordCount: 600,
                    contentVersion: 1
                )
            )
            _ = store.applyImportedCloudLibraryItem(
                dto: bulkDTO,
                content: nil,
                localID: bulkLocalID,
                fallbackItem: bulkLocal,
                preferMarkdown: true
            )
            #expect(store.item(for: bulkServerID) != nil)
            store.bulkDelete([bulkLocalID])
            #expect(store.selectedArticleID == nil)
            #expect(store.item(for: bulkServerID) == nil)
            #expect(store.folioMessages(for: bulkServerID).isEmpty)
            let persistedAfterBulk = try LibraryStore(database: db).fetchItems(sort: .manual)
            #expect(persistedAfterBulk.contains(where: { $0.id == bulkServerID || $0.id == bulkLocalID }) == false)
        }
    }

    @Test("Finding #3b: Zone-C authorized items, open publicFull bodies, and private Gmail newsletters enforce strict isolation boundaries")
    func zoneCAndOpenArticlePaywallBoundariesHoldAcrossImportAndDatabaseReload() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-finding3b-boundaries-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        // 1. Zone-C .authorizedFull item is NEVER overwritten by URL-colliding or same-ID public paywall DTO
        let zoneCID = "019aaaaa-aaaa-7aaa-8aaa-aaaaaaaaaaa1"
        let zoneCURL = "https://www.wsj.com/articles/subscriber-only-story"
        var zoneCItem = makeExtractedXArticle(
            id: zoneCID,
            articleID: "art-zone-c-1",
            canonicalURL: zoneCURL,
            title: "Subscriber Full Story",
            blockCount: 6
        )
        zoneCItem.sourceDomain = "wsj.com"
        zoneCItem.savedVia = .authorizedWeb
        zoneCItem.accessState = .authorizedFull

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [zoneCItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )

        let publicPaywallDTO = LibraryItemDTO(
            id: "019aaaaa-aaaa-7aaa-8aaa-aaaaaaaaaaa2",
            articleID: "art-public-paywall-2",
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: Date(),
            article: ArticleSummaryDTO(
                id: "art-public-paywall-2",
                sourceType: .web,
                canonicalURL: zoneCURL,
                sourceDomain: "wsj.com",
                title: "Subscriber Full Story",
                authors: [],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 40,
                contentVersion: 1
            )
        )
        _ = store.applyImportedCloudLibraryItem(
            dto: publicPaywallDTO,
            content: nil,
            localID: "local-unmatched-99",
            fallbackItem: makeExtractedXArticle(id: "local-unmatched-99", articleID: "art-local-99", canonicalURL: zoneCURL, blockCount: 1),
            preferMarkdown: true
        )
        let keptZoneC = try #require(store.item(for: zoneCID))
        #expect(keptZoneC.accessState == .authorizedFull)
        #expect(keptZoneC.blocks.count == 6)

        // Same-ID downgrade attempt against Zone C MUST also be rejected
        let sameIDDowngradeDTO = LibraryItemDTO(
            id: zoneCID,
            articleID: "art-zone-c-1",
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: Date(),
            article: ArticleSummaryDTO(
                id: "art-zone-c-1",
                sourceType: .web,
                canonicalURL: zoneCURL,
                sourceDomain: "wsj.com",
                title: "Subscriber Full Story",
                authors: [],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 40,
                contentVersion: 2
            )
        )
        _ = store.applyImportedCloudLibraryItem(
            dto: sameIDDowngradeDTO,
            content: nil,
            localID: "local-same-id-attempt",
            fallbackItem: zoneCItem,
            preferMarkdown: true
        )
        let keptZoneCAfterSameID = try #require(store.item(for: zoneCID))
        #expect(keptZoneCAfterSameID.accessState == .authorizedFull)
        #expect(keptZoneCAfterSameID.blocks.count == 6)

        // 2. Actively open .publicFull X article resists server bot-block .paywallPreview downgrade
        let openLocalID = UUID().uuidString
        let openItem = makeExtractedXArticle(
            id: openLocalID,
            articleID: "art-open-x-local",
            canonicalURL: "https://x.com/katelyn/status/404040",
            blockCount: 6
        )
        store.items.insert(openItem, at: 0)
        store.selectedArticleID = openLocalID
        let botBlockDTO = LibraryItemDTO(
            id: "019aaaaa-aaaa-7aaa-8aaa-aaaaaaaaaaa3",
            articleID: "art-open-x-server",
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: openItem.savedAt,
            article: ArticleSummaryDTO(
                id: "art-open-x-server",
                sourceType: .web,
                canonicalURL: openItem.canonicalURL,
                sourceDomain: "x.com",
                title: openItem.title,
                authors: openItem.authors,
                publishedAt: openItem.publishedAt,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 20,
                contentVersion: 1
            )
        )
        let openApplied = store.applyImportedCloudLibraryItem(
            dto: botBlockDTO,
            content: nil,
            localID: openLocalID,
            fallbackItem: openItem,
            preferMarkdown: true
        )
        #expect(openApplied.preservedExistingBody == true)
        #expect(openApplied.synced.accessState == .publicFull)
        #expect(openApplied.synced.bodyCompleteness == .full)
        #expect(openApplied.synced.blocks.count == 6)
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: openApplied.synced.accessState,
            bodyCompleteness: openApplied.synced.bodyCompleteness,
            importStatus: openApplied.synced.importStatus,
            proseBlockCount: openApplied.synced.blocks.count,
            isTranscriptOrMedia: false
        )
        #expect(openAction == .renderCachedFull)

        // Non-open .publicFull item receiving authoritative .paywallPreview respects paywall without leaking full blocks
        let closedLocalID = UUID().uuidString
        let closedItem = makeExtractedXArticle(
            id: closedLocalID,
            articleID: "art-closed-x-local",
            canonicalURL: "https://example.com/paywalled-closed",
            blockCount: 6
        )
        store.items.insert(closedItem, at: 0)
        store.selectedArticleID = nil
        let closedPaywallDTO = LibraryItemDTO(
            id: "019aaaaa-aaaa-7aaa-8aaa-aaaaaaaaaaa4",
            articleID: "art-closed-x-server",
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: closedItem.savedAt,
            article: ArticleSummaryDTO(
                id: "art-closed-x-server",
                sourceType: .web,
                canonicalURL: closedItem.canonicalURL,
                sourceDomain: "example.com",
                title: closedItem.title,
                authors: closedItem.authors,
                publishedAt: closedItem.publishedAt,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 20,
                contentVersion: 1
            )
        )
        let closedApplied = store.applyImportedCloudLibraryItem(
            dto: closedPaywallDTO,
            content: nil,
            localID: closedLocalID,
            fallbackItem: closedItem,
            preferMarkdown: true
        )
        #expect(closedApplied.preservedExistingBody == false)
        #expect(closedApplied.synced.accessState == .paywallPreview)
        #expect(closedApplied.synced.blocks.isEmpty)

        // 3. reloadFromDatabase MUST NOT cross-contaminate private Gmail newsletter into public RSS sharing same URL
        let sharedURL = "https://example.com/shared-newsletter-story"
        var gmailItem = makeExtractedXArticle(
            id: "gmail-msg-private-1",
            articleID: "gmail-art-private-1",
            canonicalURL: sharedURL,
            title: "Private Gmail Edition",
            blockCount: 6
        )
        gmailItem.sourceDomain = "mail.google.com"
        gmailItem.accessState = .publicFull
        store.items = [gmailItem]
        store.selectedArticleID = nil

        let libStore = LibraryStore(database: db)
        for existing in (try? libStore.fetchItems(sort: .manual)) ?? [] {
            try? libStore.deleteItem(id: existing.id)
        }
        var rssRecord = makeExtractedXArticle(
            id: "rss-public-1",
            articleID: "rss-art-public-1",
            canonicalURL: sharedURL,
            title: "Public RSS Edition",
            blockCount: 0
        ).toLocalRecord
        rssRecord.savedVia = SavedVia.rss.rawValue
        rssRecord.bodyCompleteness = BodyCompleteness.empty.rawValue
        try libStore.upsert(rssRecord)

        store.reloadFromDatabase()
        let reloadedRSS = try #require(store.item(for: "rss-public-1"))
        #expect(reloadedRSS.blocks.isEmpty)
        #expect(store.canonicalItemID(for: "gmail-msg-private-1") != "rss-public-1")
    }

    @Test("Finding #6: rekeyArticleTranslation cancels colliding worker/cycle tasks and keeps failedArticleKeys consistent")
    func rekeyArticleTranslationCollisionCancelsReplacedTaskAndKeepsFailedKeysConsistent() async throws {
        let tempCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-finding6-rekey-collision-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempCacheURL) }

        let oldStarted = SignalLatch()
        let newStarted = SignalLatch()
        let oldGate = CancellationSafeGate()
        let newGate = CancellationSafeGate()
        let failOnceBlocks = OSAllocatedUnfairLock<Set<String>>(initialState: ["fail_target_0", "fail_old_0"])

        let transport = MockTranslationNetworkTransport(
            sseHandler: { locators, request, onResponse, onEvent in
                if let first = locators.first, failOnceBlocks.withLock({ $0.contains(first) }) {
                    throw URLError(.networkConnectionLost)
                }
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                if locators.first == "old_0" {
                    await oldStarted.signal()
                    try await oldGate.wait()
                } else if locators.first == "new_0" {
                    await newStarted.signal()
                    try await newGate.wait()
                } else if locators.first == "running_src_0" || locators.first == "running_dst_0" {
                    try await newGate.wait()
                }
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            },
            jsonHandler: { _, request in
                let url = request.url ?? URL(string: "https://example.com/v1/translations/blocks")!
                return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
            }
        )
        let cache = LiveTranslationCache(
            cacheFileURL: tempCacheURL,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )

        let oldBlocks = [
            ContentBlock(locatorID: "old_0", position: 0, blockType: "paragraph", plainText: "Old worker paragraph with enough prose to translate.")
        ]
        let newBlocks = [
            ContentBlock(locatorID: "new_0", position: 0, blockType: "paragraph", plainText: "New worker paragraph with enough prose to translate.")
        ]

        let oldTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-collide-old",
                blocks: oldBlocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "old_0",
                sourceLanguage: "en"
            )
        }
        let newTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-collide-new",
                blocks: newBlocks,
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "new_0",
                sourceLanguage: "en"
            )
        }
        defer {
            Task {
                await oldGate.open()
                await newGate.open()
            }
            oldTask.cancel()
            newTask.cancel()
        }

        await oldStarted.wait()
        await newStarted.wait()

        // Rekey while BOTH old and new have active tasks -> replaced old worker MUST be cancelled (zero leak!)
        cache.rekeyArticleTranslation(fromArticleID: "art-collide-old", toArticleID: "art-collide-new")
        await oldTask.value
        #expect(await oldGate.cancellationCount >= 1)
        #expect(cache.isTranslating(articleID: "art-collide-new", targetLanguage: .zhHans))
        #expect(!cache.hasFailed(articleID: "art-collide-new", targetLanguage: .zhHans))

        await newGate.open()
        await newTask.value
        #expect(!cache.isTranslating(articleID: "art-collide-new", targetLanguage: .zhHans))
        #expect(cache.committedTranslatedText(for: newBlocks[0], targetLanguage: .zhHans) == "译-new_0")

        // Case B: Moving an in-flight old key onto a previously failed target clears stale failedArticleKeys;
        // moving a failed old key onto an already in-flight target does NOT pollute failedArticleKeys.
        let tempCacheURL2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-finding6-rekey-failed-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempCacheURL2) }
        let gate2 = CancellationSafeGate()
        let srcStarted = SignalLatch()
        let dstStarted = SignalLatch()
        let transport2 = MockTranslationNetworkTransport(
            sseHandler: { locators, request, onResponse, onEvent in
                if locators.first == "fail_target_0" || locators.first == "fail_old_0" {
                    throw URLError(.networkConnectionLost)
                }
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                if locators.first == "running_src_0" { await srcStarted.signal() }
                if locators.first == "running_dst_0" { await dstStarted.signal() }
                try await gate2.wait()
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            },
            jsonHandler: { _, request in
                let url = request.url ?? URL(string: "https://example.com/v1/translations/blocks")!
                return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
            }
        )
        let cache2 = LiveTranslationCache(
            cacheFileURL: tempCacheURL2,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport2,
            firstBlockStallTimeout: .seconds(5)
        )
        await cache2.requestArticleTranslation(
            articleID: "art-stale-failed-target",
            blocks: [ContentBlock(locatorID: "fail_target_0", position: 0, blockType: "paragraph", plainText: "Target failed first paragraph with prose.")],
            targetLanguage: .zhHans,
            articleTitle: "",
            priorityLocatorID: "fail_target_0",
            sourceLanguage: "en"
        )
        #expect(cache2.hasFailed(articleID: "art-stale-failed-target", targetLanguage: .zhHans))

        let runningSrcTask = Task { @MainActor in
            await cache2.requestArticleTranslation(
                articleID: "art-running-src",
                blocks: [ContentBlock(locatorID: "running_src_0", position: 0, blockType: "paragraph", plainText: "Running source paragraph with enough prose.")],
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "running_src_0",
                sourceLanguage: "en"
            )
        }
        await srcStarted.wait()
        cache2.rekeyArticleTranslation(fromArticleID: "art-running-src", toArticleID: "art-stale-failed-target")
        #expect(cache2.isTranslating(articleID: "art-stale-failed-target", targetLanguage: .zhHans))
        #expect(!cache2.hasFailed(articleID: "art-stale-failed-target", targetLanguage: .zhHans))

        await cache2.requestArticleTranslation(
            articleID: "art-failed-old",
            blocks: [ContentBlock(locatorID: "fail_old_0", position: 0, blockType: "paragraph", plainText: "Failed old paragraph with prose.")],
            targetLanguage: .zhHans,
            articleTitle: "",
            priorityLocatorID: "fail_old_0",
            sourceLanguage: "en"
        )
        #expect(cache2.hasFailed(articleID: "art-failed-old", targetLanguage: .zhHans))
        let runningDstTask = Task { @MainActor in
            await cache2.requestArticleTranslation(
                articleID: "art-running-dst",
                blocks: [ContentBlock(locatorID: "running_dst_0", position: 0, blockType: "paragraph", plainText: "Running destination paragraph with prose.")],
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "running_dst_0",
                sourceLanguage: "en"
            )
        }
        await dstStarted.wait()
        cache2.rekeyArticleTranslation(fromArticleID: "art-failed-old", toArticleID: "art-running-dst")
        #expect(cache2.isTranslating(articleID: "art-running-dst", targetLanguage: .zhHans))
        #expect(!cache2.hasFailed(articleID: "art-running-dst", targetLanguage: .zhHans))

        await gate2.open()
        await runningSrcTask.value
        await runningDstTask.value
    }

    @Test("Review #2 Finding #1: markdown_v1 SQLite article_documents & projection cache are never poisoned by rejected Zone-C or discarded open-body imports across cold restart")
    func markdownV1ProjectionAndSQLiteDocumentsNeverPoisonedByRejectedOrDiscardedCloudImport() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-r2-f1-markdown-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)
        let libStore = LibraryStore(database: db)

        // Part A: Zone-C .authorizedFull item with markdown_v1 rejects same-ID paywall markdown_v1 without poisoning cache or SQLite
        let zoneCID = "019bbbbb-bbbb-7bbb-8bbb-bbbbbbbbbbb1"
        let zoneCArticleID = "art-zone-c-md-guard-1"
        let authorizedMarkdown = (0..<6).map { "Authorized subscriber paragraph \($0) with full private content." }.joined(separator: "\n\n")
        let authorizedBlocks = MarkdownBlockProjector.project(markdown: authorizedMarkdown, sidecar: nil).blocks
        var zoneCItem = makeExtractedXArticle(
            id: zoneCID,
            articleID: zoneCArticleID,
            canonicalURL: "https://www.wsj.com/articles/zone-c-markdown-guard",
            title: "Authorized Subscriber Feature",
            blockCount: 6
        )
        zoneCItem.sourceDomain = "wsj.com"
        zoneCItem.savedVia = .authorizedWeb
        zoneCItem.accessState = .authorizedFull
        zoneCItem.blocks = authorizedBlocks

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [zoneCItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        try libStore.saveArticleDocument(
            articleID: zoneCArticleID,
            contentVersion: 1,
            contentFormat: MarkdownBlockProjector.canonicalContentFormat,
            markdownBody: authorizedMarkdown,
            contentSha256: LocatorBuilder.sha256Hex(authorizedMarkdown),
            sidecar: nil
        )
        _ = ArticleDocumentProjectionCache.shared.projectAndCache(
            articleID: zoneCArticleID,
            contentVersion: 1,
            markdown: authorizedMarkdown
        )

        let paywallMarkdown = "Subscribe now to continue reading this article."
        let paywallContent = ArticleContentPayload(
            articleID: zoneCArticleID,
            contentVersion: 2,
            detectedLanguage: "en",
            blocks: [],
            contentFormat: MarkdownBlockProjector.canonicalContentFormat,
            markdownBody: paywallMarkdown,
            contentSha256: LocatorBuilder.sha256Hex(paywallMarkdown)
        )
        let rejectedPaywallDTO = LibraryItemDTO(
            id: zoneCID,
            articleID: zoneCArticleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: Date(),
            article: ArticleSummaryDTO(
                id: zoneCArticleID,
                sourceType: .web,
                canonicalURL: zoneCItem.canonicalURL,
                sourceDomain: "wsj.com",
                title: zoneCItem.title,
                authors: zoneCItem.authors,
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 7,
                contentVersion: 2
            )
        )
        _ = store.applyImportedCloudLibraryItem(
            dto: rejectedPaywallDTO,
            content: paywallContent,
            localID: "local-zone-c-attempt",
            fallbackItem: zoneCItem,
            preferMarkdown: true
        )

        #expect(ArticleDocumentProjectionCache.shared.cachedMarkdown(for: zoneCArticleID) == authorizedMarkdown)
        let storedZoneCDoc = try libStore.fetchArticleDocument(articleID: zoneCArticleID)
        #expect(storedZoneCDoc?.markdownBody == authorizedMarkdown)

        // Part B: Open .publicFull article resisting server bot-block .paywallPreview markdown_v1 stub survives cold restart
        let openLocalID = UUID().uuidString
        let openLocalArticleID = "art-open-md-local-1"
        let openServerID = "019bbbbb-bbbb-7bbb-8bbb-bbbbbbbbbbb2"
        let openServerArticleID = "art-open-md-server-1"
        let openItem = makeExtractedXArticle(
            id: openLocalID,
            articleID: openLocalArticleID,
            canonicalURL: "https://x.com/katelyn/status/515151",
            blockCount: 6
        )
        store.items.insert(openItem, at: 0)
        store.selectedArticleID = openLocalID
        let botBlockMarkdown = "Log in to X to see this post."
        let botBlockContent = ArticleContentPayload(
            articleID: openServerArticleID,
            contentVersion: 1,
            detectedLanguage: "en",
            blocks: [],
            contentFormat: MarkdownBlockProjector.canonicalContentFormat,
            markdownBody: botBlockMarkdown,
            contentSha256: LocatorBuilder.sha256Hex(botBlockMarkdown)
        )
        let botBlockDTO = LibraryItemDTO(
            id: openServerID,
            articleID: openServerArticleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: openItem.savedAt,
            article: ArticleSummaryDTO(
                id: openServerArticleID,
                sourceType: .web,
                canonicalURL: openItem.canonicalURL,
                sourceDomain: "x.com",
                title: openItem.title,
                authors: openItem.authors,
                publishedAt: openItem.publishedAt,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 7,
                contentVersion: 1
            )
        )
        let appliedOpen = store.applyImportedCloudLibraryItem(
            dto: botBlockDTO,
            content: botBlockContent,
            localID: openLocalID,
            fallbackItem: openItem,
            preferMarkdown: true
        )
        #expect(appliedOpen.preservedExistingBody == true)
        #expect(try libStore.fetchArticleDocument(articleID: openServerArticleID) == nil)

        // Part C: Same-access preserveExistingBody keeps client projection cache aligned instead of server markdown
        let sameLocalID = UUID().uuidString
        let sameLocalArt = "art-same-proj-local"
        let sameServerID = "019bbbbb-bbbb-7bbb-8bbb-bbbbbbbbbbb3"
        let sameServerArt = "art-same-proj-server"
        let clientMarkdown = (0..<6).map { "Client markdown body paragraph \($0) with rich prose." }.joined(separator: "\n\n")
        let sameLocalItem = makeExtractedXArticle(
            id: sameLocalID,
            articleID: sameLocalArt,
            canonicalURL: "https://x.com/katelyn/status/616161",
            blockCount: 6
        )
        ArticleDocumentProjectionCache.shared.cacheExtracted(
            articleID: sameLocalArt,
            blocks: sameLocalItem.blocks,
            markdownBody: clientMarkdown,
            contentSha256: LocatorBuilder.sha256Hex(clientMarkdown),
            tables: [:],
            codeLanguages: ["client_blk_0": "swift"]
        )
        store.items.insert(sameLocalItem, at: 0)
        store.selectedArticleID = sameLocalID
        let serverAltMarkdown = (0..<6).map { "Different server markdown paragraph \($0)." }.joined(separator: "\n\n")
        let serverAltContent = ArticleContentPayload(
            articleID: sameServerArt,
            contentVersion: 1,
            detectedLanguage: "en",
            blocks: [],
            contentFormat: MarkdownBlockProjector.canonicalContentFormat,
            markdownBody: serverAltMarkdown,
            contentSha256: LocatorBuilder.sha256Hex(serverAltMarkdown)
        )
        let sameAccessDTO = LibraryItemDTO(
            id: sameServerID,
            articleID: sameServerArt,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: sameLocalItem.savedAt,
            article: ArticleSummaryDTO(
                id: sameServerArt,
                sourceType: .web,
                canonicalURL: sameLocalItem.canonicalURL,
                sourceDomain: "x.com",
                title: sameLocalItem.title,
                authors: sameLocalItem.authors,
                publishedAt: sameLocalItem.publishedAt,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 900,
                contentVersion: 1
            )
        )
        let sameApplied = store.applyImportedCloudLibraryItem(
            dto: sameAccessDTO,
            content: serverAltContent,
            localID: sameLocalID,
            fallbackItem: sameLocalItem,
            preferMarkdown: true
        )
        #expect(sameApplied.preservedExistingBody == true)
        #expect(ArticleDocumentProjectionCache.shared.cachedMarkdown(for: sameServerArt) == clientMarkdown)
        #expect(ArticleDocumentProjectionCache.shared.codeLanguage(for: sameServerArt, locatorID: "client_blk_0") == "swift")

        // Cold restart verifies BOTH Zone-C item and open publicFull item reload full blocks (zero stub override!)
        let reopenedDB = try ReaderPodDatabase.atPath(tempURL.path)
        let coldStore = ReaderPodAppStore(
            database: reopenedDB,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let coldZoneC = try #require(coldStore.item(for: zoneCID))
        #expect(coldZoneC.accessState == .authorizedFull)
        #expect(coldZoneC.blocks.count == authorizedBlocks.count)
        #expect(coldZoneC.blocks.first?.plainText.contains("Authorized subscriber paragraph 0") == true)

        let coldOpen = try #require(coldStore.item(for: openServerID))
        #expect(coldOpen.accessState == .publicFull)
        #expect(coldOpen.blocks.count == openItem.blocks.count)
        #expect(coldOpen.blocks.map(\.plainText) == openItem.blocks.map(\.plainText))
    }

    @Test("Review #2 Findings #2 & #3: rekeyArticleTranslation collision preserves surviving streaming deltas, clears old deltas, and never poisons changed canonical title slots")
    func rekeyArticleTranslationCollisionPreservesSurvivingStreamAndNeverPoisonsChangedTitle() async throws {
        let tempCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-r2-f2-f3-stream-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempCacheURL) }

        let oldDeltaSent = SignalLatch()
        let newDeltaSent = SignalLatch()
        let oldGate = CancellationSafeGate()
        let newGate = CancellationSafeGate()

        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.contains("old_delta_0") {
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseDeltaEvent(locatorID: id, translatedText: "旧流式-\(id)"))
                }
                await oldDeltaSent.signal()
                try await oldGate.wait()
            } else if locators.contains("new_delta_0") {
                for id in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseDeltaEvent(locatorID: id, translatedText: "新流式-\(id)"))
                }
                await newDeltaSent.signal()
                try await newGate.wait()
            }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let cache = LiveTranslationCache(
            cacheFileURL: tempCacheURL,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: transport,
            firstBlockStallTimeout: .seconds(5)
        )

        let oldBlock = ContentBlock(locatorID: "old_delta_0", position: 0, blockType: "paragraph", plainText: "Old worker paragraph with enough prose to translate.")
        let newBlock = ContentBlock(locatorID: "new_delta_0", position: 0, blockType: "paragraph", plainText: "New worker paragraph with enough prose to translate.")

        let oldTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-stream-old",
                blocks: [oldBlock],
                targetLanguage: .zhHans,
                articleTitle: "Shared Stream Title",
                priorityLocatorID: "old_delta_0",
                sourceLanguage: "en"
            )
        }
        let newTask = Task { @MainActor in
            await cache.requestArticleTranslation(
                articleID: "art-stream-new",
                blocks: [newBlock],
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "new_delta_0",
                sourceLanguage: "en"
            )
        }
        defer {
            Task {
                await oldGate.open()
                await newGate.open()
            }
            oldTask.cancel()
            newTask.cancel()
        }

        await oldDeltaSent.wait()
        await newDeltaSent.wait()
        await Task.yield()

        // Title is index 0 in the ordered reveal frontier for art-stream-old, so its streaming delta is live;
        // new_delta_0 is index 0 for art-stream-new, so its streaming delta is live.
        let oldTitleBeforeRekey = cache.translatedTitle(
            for: "art-stream-old",
            originalTitle: "Shared Stream Title",
            targetLanguage: .zhHans
        )
        #expect(oldTitleBeforeRekey?.hasPrefix("旧流式-") == true)
        #expect(cache.isStreaming(block: newBlock, targetLanguage: .zhHans))
        #expect(cache.translatedText(for: newBlock, targetLanguage: .zhHans) == "新流式-new_delta_0")

        // Collide old -> new while BOTH are actively streaming deltas
        cache.rekeyArticleTranslation(
            fromArticleID: "art-stream-old",
            toArticleID: "art-stream-new",
            oldTitle: "Shared Stream Title",
            newTitle: "Shared Stream Title"
        )
        await oldTask.value

        // Surviving target stream MUST remain intact; cancelled old title delta MUST be cleared and NOT copied onto target!
        #expect(cache.isStreaming(block: newBlock, targetLanguage: .zhHans))
        #expect(cache.translatedText(for: newBlock, targetLanguage: .zhHans) == "新流式-new_delta_0")
        #expect(cache.translatedTitle(for: "art-stream-old", originalTitle: "Shared Stream Title", targetLanguage: .zhHans) == nil)
        #expect(cache.translatedTitle(for: "art-stream-new", originalTitle: "Shared Stream Title", targetLanguage: .zhHans) == nil)
        #expect(await oldGate.cancellationCount >= 1)

        await newGate.open()
        await newTask.value
        #expect(cache.committedTranslatedText(for: newBlock, targetLanguage: .zhHans) == "译-new_delta_0")

        // Also test block-to-block streaming delta collision (no title ahead of frontier)
        let oldBlkDeltaSent = SignalLatch()
        let newBlkDeltaSent = SignalLatch()
        let oldBlkGate = CancellationSafeGate()
        let newBlkGate = CancellationSafeGate()
        let blkTransport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            if locators.first == "old_blk_0" {
                _ = try await onEvent(MockTranslationNetworkTransport.sseDeltaEvent(locatorID: "old_blk_0", translatedText: "旧块流式"))
                await oldBlkDeltaSent.signal()
                try await oldBlkGate.wait()
            } else if locators.first == "new_blk_0" {
                _ = try await onEvent(MockTranslationNetworkTransport.sseDeltaEvent(locatorID: "new_blk_0", translatedText: "新块流式"))
                await newBlkDeltaSent.signal()
                try await newBlkGate.wait()
            }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let tempBlkCacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-r2-f2-blk-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempBlkCacheURL) }
        let blkCache = LiveTranslationCache(
            cacheFileURL: tempBlkCacheURL,
            persistenceDebounce: .milliseconds(40),
            migrateLegacyUserDefaults: false,
            networkTransport: blkTransport,
            firstBlockStallTimeout: .seconds(5)
        )
        let oldBlk = ContentBlock(locatorID: "old_blk_0", position: 0, blockType: "paragraph", plainText: "Old colliding block paragraph with prose.")
        let newBlk = ContentBlock(locatorID: "new_blk_0", position: 0, blockType: "paragraph", plainText: "New colliding block paragraph with prose.")
        let oldBlkTask = Task { @MainActor in
            await blkCache.requestArticleTranslation(
                articleID: "art-blk-old",
                blocks: [oldBlk],
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "old_blk_0",
                sourceLanguage: "en"
            )
        }
        let newBlkTask = Task { @MainActor in
            await blkCache.requestArticleTranslation(
                articleID: "art-blk-new",
                blocks: [newBlk],
                targetLanguage: .zhHans,
                articleTitle: "",
                priorityLocatorID: "new_blk_0",
                sourceLanguage: "en"
            )
        }
        defer {
            Task {
                await oldBlkGate.open()
                await newBlkGate.open()
            }
            oldBlkTask.cancel()
            newBlkTask.cancel()
        }
        await oldBlkDeltaSent.wait()
        await newBlkDeltaSent.wait()
        await Task.yield()
        #expect(blkCache.isStreaming(block: oldBlk, targetLanguage: .zhHans))
        #expect(blkCache.isStreaming(block: newBlk, targetLanguage: .zhHans))

        blkCache.rekeyArticleTranslation(fromArticleID: "art-blk-old", toArticleID: "art-blk-new")
        await oldBlkTask.value
        #expect(blkCache.isStreaming(block: newBlk, targetLanguage: .zhHans))
        #expect(blkCache.translatedText(for: newBlk, targetLanguage: .zhHans) == "新块流式")
        #expect(!blkCache.isStreaming(block: oldBlk, targetLanguage: .zhHans))
        #expect(blkCache.translatedText(for: oldBlk, targetLanguage: .zhHans) == nil)
        await newBlkGate.open()
        await newBlkTask.value
        #expect(blkCache.committedTranslatedText(for: newBlk, targetLanguage: .zhHans) == "译-new_blk_0")

        // Finding #3: Changing title from provisional slug to canonical title MUST NOT poison the canonical title's slot
        let slugBlock = ContentBlock(locatorID: "slug_blk_0", position: 0, blockType: "paragraph", plainText: "Provisional slug article paragraph with prose.")
        await cache.requestArticleTranslation(
            articleID: "art-slug-local",
            blocks: [slugBlock],
            targetLanguage: .zhHans,
            articleTitle: "status-200001",
            priorityLocatorID: "slug_blk_0",
            sourceLanguage: "en"
        )
        let slugTranslatedTitle = try #require(
            cache.translatedTitle(for: "art-slug-local", originalTitle: "status-200001", targetLanguage: .zhHans)
        )
        cache.rekeyArticleTranslation(
            fromArticleID: "art-slug-local",
            toArticleID: "art-canon-server",
            oldTitle: "status-200001",
            newTitle: "The Real Engineering Essay Title"
        )
        #expect(
            cache.translatedTitle(for: "art-canon-server", originalTitle: "The Real Engineering Essay Title", targetLanguage: .zhHans) == nil,
            "Provisional slug translation must NEVER poison a changed canonical title's content-addressed cache slot"
        )
        #expect(
            cache.translatedTitle(for: "art-canon-server", originalTitle: "status-200001", targetLanguage: .zhHans) == slugTranslatedTitle
        )

        // Matching trimmed title across IDs DOES migrate seamlessly
        let sameBlock = ContentBlock(locatorID: "same_blk_0", position: 0, blockType: "paragraph", plainText: "Matching title article paragraph with prose.")
        await cache.requestArticleTranslation(
            articleID: "art-same-local",
            blocks: [sameBlock],
            targetLanguage: .zhHans,
            articleTitle: "  Same Essay Title  ",
            priorityLocatorID: "same_blk_0",
            sourceLanguage: "en"
        )
        let expectedSameTitle = try #require(
            cache.translatedTitle(for: "art-same-local", originalTitle: "Same Essay Title", targetLanguage: .zhHans)
        )
        cache.rekeyArticleTranslation(
            fromArticleID: "art-same-local",
            toArticleID: "art-same-server",
            oldTitle: "  Same Essay Title  ",
            newTitle: "Same Essay Title"
        )
        #expect(
            cache.translatedTitle(for: "art-same-server", originalTitle: "Same Essay Title", targetLanguage: .zhHans) == expectedSameTitle
        )
    }

    @Test("Review #2 Finding #5: applyFetchedCloudLibraryDTOs preserves open .shareExtension web body when cloud DTO has .manual savedVia")
    func cloudSyncPreservesOpenShareExtensionWebBodyWhenDTOHasManualSavedVia() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-r2-f5-savedvia-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let localID = UUID().uuidString
        let localItem = makeExtractedXArticle(
            id: localID,
            articleID: "art-share-ext-local",
            canonicalURL: "https://x.com/katelyn/status/717171",
            blockCount: 6
        )
        let store = ReaderPodAppStore(
            database: db,
            seedItems: [localItem],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = localID

        let serverID = "019ccccc-cccc-7ccc-8ccc-ccccccccccc1"
        let serverArticleID = "art-manual-cloud-717171"
        let manualCloudDTO = LibraryItemDTO(
            id: serverID,
            articleID: serverArticleID,
            state: .queue,
            savedVia: .manual,
            importStatus: .ready,
            savedAt: localItem.savedAt,
            article: ArticleSummaryDTO(
                id: serverArticleID,
                sourceType: .web,
                canonicalURL: localItem.canonicalURL,
                sourceDomain: "x.com",
                title: localItem.title,
                authors: localItem.authors,
                publishedAt: localItem.publishedAt,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 900,
                contentVersion: 2
            )
        )
        var backgroundQueue: [LibraryItemDTO] = []
        #expect(store.applyFetchedCloudLibraryDTOs([manualCloudDTO], dtosNeedingBackgroundContent: &backgroundQueue))

        let synced = try #require(store.item(for: serverID))
        #expect(synced.blocks.count == localItem.blocks.count)
        #expect(synced.bodyCompleteness == .full)

        // Verify persisted to SQLite across cold restart
        let reopenedDB = try ReaderPodDatabase.atPath(tempURL.path)
        let coldStore = ReaderPodAppStore(
            database: reopenedDB,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        let coldItem = try #require(coldStore.item(for: serverID))
        #expect(coldItem.blocks.count == localItem.blocks.count)
        #expect(coldItem.bodyCompleteness == .full)
    }

    @Test("Review #3 Blocker & Hardening: partialExtraction and paywallPreview teasers never promote to .full, stay eligible for supplementation/hydration, and rekeyArticle(overwrite:) evicts stale target projection")
    func partialExtractionAndPaywallPreviewTeasersNeverPromoteToFullAndStillHydrateOrHandoff() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-r3-partial-paywall-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)

        let teaserBlocks = (0..<3).map { idx in
            ContentBlock(
                locatorID: "teaser_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Teaser paragraph \(idx) with enough characters to exceed two hundred forty total characters across three short teaser paragraphs."
            )
        }

        // 1. Open .partialExtraction with >= 2 teaser blocks: MUST NOT promote to .full, keeps preservedExistingBody == false,
        //    resolves .showSkeletonAndFetchFull across cold restart, and remains eligible for background hydration.
        let partialLocalID = UUID().uuidString
        let partialLocal = LibraryItemViewModel(
            id: partialLocalID,
            articleID: "art-partial-local-1",
            sourceType: .web,
            canonicalURL: "https://example.com/partial-story-1",
            sourceDomain: "example.com",
            title: "Partial Story",
            authors: ["Author"],
            summary: "Partial teaser",
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .partialExtraction,
            fallbackReason: "http200_incomplete",
            importStatus: "fallback",
            estimatedMinutes: 2,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: teaserBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .partial
        )
        #expect(ReaderPodAppStore.hasSubstantialExtractedBody(partialLocal) == false)

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [partialLocal],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = partialLocalID

        let partialServerID = "019ddddd-dddd-7ddd-8ddd-ddddddddddd1"
        let partialServerArt = "art-partial-server-1"
        let partialDTO = LibraryItemDTO(
            id: partialServerID,
            articleID: partialServerArt,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .fallback,
            savedAt: partialLocal.savedAt,
            article: ArticleSummaryDTO(
                id: partialServerArt,
                sourceType: .web,
                canonicalURL: partialLocal.canonicalURL,
                sourceDomain: "example.com",
                title: "Partial Story",
                authors: ["Author"],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .partialExtraction,
                wordCount: 90,
                contentVersion: 1
            )
        )
        let partialApplied = store.applyImportedCloudLibraryItem(
            dto: partialDTO,
            content: ArticleContentPayload(
                articleID: partialServerArt,
                contentVersion: 1,
                detectedLanguage: "en",
                blocks: teaserBlocks
            ),
            localID: partialLocalID,
            fallbackItem: partialLocal,
            preferMarkdown: true
        )
        #expect(partialApplied.preservedExistingBody == false)
        #expect(partialApplied.synced.accessState == .partialExtraction)
        #expect(partialApplied.synced.bodyCompleteness == .partial)
        let partialAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: partialApplied.synced.accessState,
            bodyCompleteness: partialApplied.synced.bodyCompleteness,
            importStatus: partialApplied.synced.importStatus,
            proseBlockCount: partialApplied.synced.blocks.count,
            isTranscriptOrMedia: false
        )
        #expect(partialAction == .showSkeletonAndFetchFull)

        // Open .partialExtraction item MUST still accept background hydration updates (not blocked by open-body guard!)
        let hydratedBlocks = (0..<5).map { idx in
            ContentBlock(
                locatorID: "hydrated_partial_\(idx)",
                position: idx,
                blockType: "paragraph",
                plainText: "Hydrated paragraph \(idx) replacing partial teaser with richer body content."
            )
        }
        store.applyBackgroundHydratedContent(
            ArticleContentPayload(articleID: partialServerArt, contentVersion: 1, detectedLanguage: "en", blocks: hydratedBlocks),
            for: partialDTO,
            preferMarkdown: true
        )
        #expect(store.item(for: partialServerID)?.blocks.map(\.locatorID) == hydratedBlocks.map(\.locatorID))

        // 2. Open .paywallPreview with >= 2 teaser blocks: MUST stay .partial (NEVER .full) and resolve .showPaywallHandoff
        let paywallLocalID = UUID().uuidString
        let paywallLocal = LibraryItemViewModel(
            id: paywallLocalID,
            articleID: "art-paywall-local-1",
            sourceType: .web,
            canonicalURL: "https://example.com/paywall-story-1",
            sourceDomain: "example.com",
            title: "Paywalled Story",
            authors: ["Author"],
            summary: "Paywall teaser",
            state: .queue,
            queueOrder: 1,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_domain",
            importStatus: "ready",
            estimatedMinutes: 1,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: teaserBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .partial
        )
        #expect(ReaderPodAppStore.hasSubstantialExtractedBody(paywallLocal) == false)
        store.items.insert(paywallLocal, at: 0)
        store.selectedArticleID = paywallLocalID

        let paywallServerID = "019ddddd-dddd-7ddd-8ddd-ddddddddddd2"
        let paywallServerArt = "art-paywall-server-1"
        let paywallDTO = LibraryItemDTO(
            id: paywallServerID,
            articleID: paywallServerArt,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: paywallLocal.savedAt,
            article: ArticleSummaryDTO(
                id: paywallServerArt,
                sourceType: .web,
                canonicalURL: paywallLocal.canonicalURL,
                sourceDomain: "example.com",
                title: "Paywalled Story",
                authors: ["Author"],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 90,
                contentVersion: 1
            )
        )
        let paywallApplied = store.applyImportedCloudLibraryItem(
            dto: paywallDTO,
            content: ArticleContentPayload(
                articleID: paywallServerArt,
                contentVersion: 1,
                detectedLanguage: "en",
                blocks: teaserBlocks
            ),
            localID: paywallLocalID,
            fallbackItem: paywallLocal,
            preferMarkdown: true
        )
        #expect(paywallApplied.preservedExistingBody == false)
        #expect(paywallApplied.synced.accessState == .paywallPreview)
        #expect(paywallApplied.synced.bodyCompleteness == .partial)
        let paywallAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: paywallApplied.synced.accessState,
            bodyCompleteness: paywallApplied.synced.bodyCompleteness,
            importStatus: paywallApplied.synced.importStatus,
            proseBlockCount: paywallApplied.synced.blocks.count,
            isTranscriptOrMedia: false
        )
        #expect(paywallAction == .showPaywallHandoff)

        // Cold restart confirms neither .partialExtraction nor .paywallPreview persisted as .full
        let reopenedDB = try ReaderPodDatabase.atPath(tempURL.path)
        let coldStore = ReaderPodAppStore(
            database: reopenedDB,
            seedItems: [],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        #expect(coldStore.item(for: partialServerID)?.bodyCompleteness == .partial)
        #expect(coldStore.item(for: paywallServerID)?.bodyCompleteness == .partial)

        // 3. Hardening Note A: ArticleDocumentProjectionCache.rekeyArticle(overwrite: true) evicts stale target when old has no cache entry
        let staleTargetArt = "art-stale-proj-target-\(UUID().uuidString)"
        let emptySourceArt = "art-uncached-source-\(UUID().uuidString)"
        _ = ArticleDocumentProjectionCache.shared.projectAndCache(
            articleID: staleTargetArt,
            contentVersion: 1,
            markdown: "Stale target markdown that must be evicted."
        )
        #expect(ArticleDocumentProjectionCache.shared.cachedMarkdown(for: staleTargetArt) != nil)
        ArticleDocumentProjectionCache.shared.rekeyArticle(from: emptySourceArt, to: staleTargetArt, overwrite: true)
        #expect(ArticleDocumentProjectionCache.shared.cachedMarkdown(for: staleTargetArt) == nil)
        #expect(ArticleDocumentProjectionCache.shared.cachedDocument(for: staleTargetArt) == nil)
    }

    @Test("Review #4 Blockers #1 & #2: applyBackgroundHydratedContent blocks stale downgrades & Zone-C overwrites, and hasSubstantialExtractedBody rejects empty/placeholder .full items")
    func backgroundHydrationRejectsStaleDowngradesAndZoneCOverwritesAndEmptyFullNeverCountsAsSubstantial() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("readerpod-r4-blockers-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let db = try ReaderPodDatabase.atPath(tempURL.path)
        let libStore = LibraryStore(database: db)

        // Blocker #1 Race 1: Stale .partialExtraction & .paywallPreview hydration DTOs MUST NOT downgrade
        // an open or closed .publicFull item in memory, ArticleDocumentProjectionCache, or SQLite.
        let openWebID = "019eeeee-eeee-7eee-8eee-eeeeeeeeeee1"
        let openWebArt = "art-r4-open-web-1"
        let fullMarkdown = (0..<8).map { "Full extracted article paragraph \($0) with complete prose." }.joined(separator: "\n\n")
        var openFullWeb = makeExtractedXArticle(
            id: openWebID,
            articleID: openWebArt,
            canonicalURL: "https://example.com/r4-stale-hydration-open",
            blockCount: 8
        )
        openFullWeb.contentVersion = 2
        let closedWebID = "019eeeee-eeee-7eee-8eee-eeeeeeeeeee2"
        let closedWebArt = "art-r4-closed-web-2"
        var closedFullWeb = makeExtractedXArticle(
            id: closedWebID,
            articleID: closedWebArt,
            canonicalURL: "https://example.com/r4-stale-hydration-closed",
            blockCount: 8
        )
        closedFullWeb.contentVersion = 2

        let store = ReaderPodAppStore(
            database: db,
            seedItems: [openFullWeb, closedFullWeb],
            apiBaseURL: nil,
            overrideOnboardingCompleted: true
        )
        store.selectedArticleID = openWebID
        _ = ArticleDocumentProjectionCache.shared.projectAndCache(
            articleID: openWebArt,
            contentVersion: 2,
            markdown: fullMarkdown
        )
        _ = ArticleDocumentProjectionCache.shared.projectAndCache(
            articleID: closedWebArt,
            contentVersion: 2,
            markdown: fullMarkdown
        )

        let staleTeaserMarkdown = "Teaser paragraph 1.\n\nTeaser paragraph 2."
        let staleTeaserBlocks = MarkdownBlockProjector.project(markdown: staleTeaserMarkdown, sidecar: nil).blocks
        for (targetID, targetArt, access) in [
            (openWebID, openWebArt, AccessState.partialExtraction),
            (openWebID, openWebArt, AccessState.paywallPreview),
            (closedWebID, closedWebArt, AccessState.partialExtraction),
            (closedWebID, closedWebArt, AccessState.paywallPreview)
        ] {
            let staleDTO = LibraryItemDTO(
                id: targetID,
                articleID: targetArt,
                state: .queue,
                savedVia: .shareExtension,
                importStatus: .fallback,
                savedAt: Date(),
                article: ArticleSummaryDTO(
                    id: targetArt,
                    sourceType: .web,
                    canonicalURL: "https://example.com/\(targetArt)",
                    sourceDomain: "example.com",
                    title: "Stale Teaser",
                    authors: [],
                    publishedAt: nil,
                    detectedLanguage: "en",
                    accessState: access,
                    wordCount: 40,
                    contentVersion: 1
                )
            )
            let stalePayload = ArticleContentPayload(
                articleID: targetArt,
                contentVersion: 1,
                detectedLanguage: "en",
                blocks: staleTeaserBlocks,
                contentFormat: MarkdownBlockProjector.canonicalContentFormat,
                markdownBody: staleTeaserMarkdown,
                contentSha256: LocatorBuilder.sha256Hex(staleTeaserMarkdown)
            )
            store.applyBackgroundHydratedContent(stalePayload, for: staleDTO, preferMarkdown: true)
            let after = try #require(store.item(for: targetID))
            #expect(after.blocks.count == 8)
            #expect(after.bodyCompleteness == .full)
            #expect(after.contentVersion == 2)
            #expect(ArticleDocumentProjectionCache.shared.cachedMarkdown(for: targetArt) == fullMarkdown)
            #expect(try libStore.fetchArticleDocument(articleID: targetArt) == nil)
        }

        // Blocker #1 Race 2: Zone-C .authorizedFull (both .web and non-web) MUST NEVER be overwritten or
        // mutated by a non-authorized DTO in applyBackgroundHydratedContent.
        let zoneCWebID = "019eeeee-eeee-7eee-8eee-eeeeeeeeeee3"
        let zoneCWebArt = "art-r4-zonec-web-3"
        let zoneCMarkdown = (0..<6).map { "Zone-C authorized web paragraph \($0) with private subscriber content." }.joined(separator: "\n\n")
        var zoneCWeb = makeExtractedXArticle(
            id: zoneCWebID,
            articleID: zoneCWebArt,
            canonicalURL: "https://www.wsj.com/articles/r4-zonec-web",
            blockCount: 6
        )
        zoneCWeb.sourceDomain = "wsj.com"
        zoneCWeb.savedVia = .authorizedWeb
        zoneCWeb.accessState = .authorizedFull

        let zoneCFeedID = "019eeeee-eeee-7eee-8eee-eeeeeeeeeee4"
        let zoneCFeedArt = "art-r4-zonec-feed-4"
        var zoneCFeed = makeExtractedXArticle(
            id: zoneCFeedID,
            articleID: zoneCFeedArt,
            canonicalURL: "https://www.wsj.com/articles/r4-zonec-feed",
            blockCount: 3
        )
        zoneCFeed.sourceDomain = "wsj.com"
        zoneCFeed.sourceType = .xArticle
        zoneCFeed.savedVia = .authorizedWeb
        zoneCFeed.accessState = .authorizedFull

        store.items.append(contentsOf: [zoneCWeb, zoneCFeed])
        store.persistImportedItem(zoneCWeb, includeContent: true)
        store.persistImportedItem(zoneCFeed, includeContent: true)
        _ = ArticleDocumentProjectionCache.shared.projectAndCache(
            articleID: zoneCWebArt,
            contentVersion: 1,
            markdown: zoneCMarkdown
        )

        let badZoneCWebDTO = LibraryItemDTO(
            id: zoneCWebID,
            articleID: zoneCWebArt,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: Date(),
            article: ArticleSummaryDTO(
                id: zoneCWebArt,
                sourceType: .web,
                canonicalURL: zoneCWeb.canonicalURL,
                sourceDomain: "wsj.com",
                title: zoneCWeb.title,
                authors: [],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .paywallPreview,
                wordCount: 30,
                contentVersion: 2
            )
        )
        store.applyBackgroundHydratedContent(
            ArticleContentPayload(
                articleID: zoneCWebArt,
                contentVersion: 2,
                detectedLanguage: "en",
                blocks: staleTeaserBlocks,
                contentFormat: MarkdownBlockProjector.canonicalContentFormat,
                markdownBody: staleTeaserMarkdown
            ),
            for: badZoneCWebDTO,
            preferMarkdown: true
        )
        let keptZoneCWeb = try #require(store.item(for: zoneCWebID))
        #expect(keptZoneCWeb.accessState == .authorizedFull)
        #expect(keptZoneCWeb.blocks.count == 6)
        #expect(keptZoneCWeb.bodyCompleteness == .full)
        #expect(ArticleDocumentProjectionCache.shared.cachedMarkdown(for: zoneCWebArt) == zoneCMarkdown)
        #expect(try libStore.fetchArticleDocument(articleID: zoneCWebArt) == nil)

        let badZoneCFeedDTO = LibraryItemDTO(
            id: zoneCFeedID,
            articleID: zoneCFeedArt,
            state: .queue,
            savedVia: .rss,
            importStatus: .ready,
            savedAt: Date(),
            article: ArticleSummaryDTO(
                id: zoneCFeedArt,
                sourceType: .xArticle,
                canonicalURL: zoneCFeed.canonicalURL,
                sourceDomain: "wsj.com",
                title: zoneCFeed.title,
                authors: [],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 800,
                contentVersion: 2
            )
        )
        let replacementFeedBlocks = (0..<7).map { idx in
            ContentBlock(locatorID: "bad_feed_\(idx)", position: idx, blockType: "paragraph", plainText: "Public feed block \(idx) attempting to overwrite Zone-C.")
        }
        store.applyBackgroundHydratedContent(
            ArticleContentPayload(articleID: zoneCFeedArt, contentVersion: 2, detectedLanguage: "en", blocks: replacementFeedBlocks),
            for: badZoneCFeedDTO,
            preferMarkdown: true
        )
        let keptZoneCFeed = try #require(store.item(for: zoneCFeedID))
        #expect(keptZoneCFeed.accessState == .authorizedFull)
        #expect(keptZoneCFeed.blocks.count == 3)

        // Blocker #2: bodyCompleteness == .full with empty or placeholder-only blocks MUST return false
        // from hasSubstantialExtractedBody and MUST NOT block hydration or overwrite populated rows in reloadFromDatabase / applyImportedCloudLibraryItem.
        let emptyFullItem = LibraryItemViewModel(
            id: "empty-full-1",
            articleID: "art-empty-full-1",
            sourceType: .web,
            canonicalURL: "https://example.com/r4-empty-full",
            sourceDomain: "example.com",
            title: "Empty Full Row",
            authors: [],
            summary: "",
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .full
        )
        var placeholderFullItem = emptyFullItem
        placeholderFullItem.blocks = [
            ContentBlock(locatorID: "ph_0", position: 0, blockType: "paragraph", plainText: "Queued for extraction...")
        ]
        #expect(ReaderPodAppStore.hasSubstantialExtractedBody(emptyFullItem) == false)
        #expect(ReaderPodAppStore.hasSubstantialExtractedBody(placeholderFullItem) == false)

        // Open empty-.full item MUST NOT block applyBackgroundHydratedContent
        store.items.insert(emptyFullItem, at: 0)
        store.selectedArticleID = emptyFullItem.id
        let realHydratedBlocks = (0..<5).map { idx in
            ContentBlock(locatorID: "real_hyd_\(idx)", position: idx, blockType: "paragraph", plainText: "Real hydrated body paragraph \(idx) for previously empty full row.")
        }
        let emptyFullDTO = LibraryItemDTO(
            id: emptyFullItem.id,
            articleID: emptyFullItem.articleID,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: emptyFullItem.savedAt,
            article: ArticleSummaryDTO(
                id: emptyFullItem.articleID,
                sourceType: .web,
                canonicalURL: emptyFullItem.canonicalURL,
                sourceDomain: "example.com",
                title: emptyFullItem.title,
                authors: [],
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 500,
                contentVersion: 1
            )
        )
        store.applyBackgroundHydratedContent(
            ArticleContentPayload(articleID: emptyFullItem.articleID, contentVersion: 1, detectedLanguage: "en", blocks: realHydratedBlocks),
            for: emptyFullDTO,
            preferMarkdown: true
        )
        #expect(store.item(for: emptyFullItem.id)?.blocks.map(\.locatorID) == realHydratedBlocks.map(\.locatorID))

        // applyImportedCloudLibraryItem: empty-.full localItem MUST NOT override a populated remoteItem or set preservedExistingBody = true
        let emptyLocalID = UUID().uuidString
        let emptyLocal = LibraryItemViewModel(
            id: emptyLocalID,
            articleID: "art-empty-local-dup",
            sourceType: .web,
            canonicalURL: "https://example.com/r4-empty-local-vs-remote",
            sourceDomain: "example.com",
            title: "Empty Local Full",
            authors: [],
            summary: "",
            state: .queue,
            queueOrder: 0,
            isPinned: false,
            isFavorite: false,
            tags: [],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: nil,
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            savedVia: .shareExtension,
            bodyCompleteness: .full
        )
        let populatedRemoteID = "019eeeee-eeee-7eee-8eee-eeeeeeeeeee5"
        let populatedRemoteArt = "art-populated-remote-5"
        let populatedRemote = makeExtractedXArticle(
            id: populatedRemoteID,
            articleID: populatedRemoteArt,
            canonicalURL: emptyLocal.canonicalURL,
            blockCount: 6
        )
        store.items = [emptyLocal, populatedRemote]
        store.selectedArticleID = emptyLocalID
        let popDTO = LibraryItemDTO(
            id: populatedRemoteID,
            articleID: populatedRemoteArt,
            state: .queue,
            savedVia: .shareExtension,
            importStatus: .ready,
            savedAt: Date(),
            article: ArticleSummaryDTO(
                id: populatedRemoteArt,
                sourceType: .web,
                canonicalURL: emptyLocal.canonicalURL,
                sourceDomain: "example.com",
                title: populatedRemote.title,
                authors: populatedRemote.authors,
                publishedAt: nil,
                detectedLanguage: "en",
                accessState: .publicFull,
                wordCount: 900,
                contentVersion: 1
            )
        )
        let popApplied = store.applyImportedCloudLibraryItem(
            dto: popDTO,
            content: nil,
            localID: emptyLocalID,
            fallbackItem: emptyLocal,
            preferMarkdown: true
        )
        #expect(popApplied.synced.blocks.count == 6)

        // reloadFromDatabase: vanished empty-.full oldItem MUST NOT wipe populated SQLite target.blocks with []
        store.items = [emptyLocal]
        store.selectedArticleID = emptyLocalID
        for existing in (try? libStore.fetchItems(sort: .manual)) ?? [] {
            try? libStore.deleteItem(id: existing.id)
        }
        try libStore.upsert(populatedRemote.toLocalRecord)
        try libStore.saveContentBlocks(articleID: populatedRemote.articleID, blocks: populatedRemote.blocks)
        store.reloadFromDatabase()
        let reloadedTarget = try #require(store.item(for: populatedRemoteID))
        #expect(reloadedTarget.blocks.count == 6)
    }

    @Test("Whole-family toast/banner & Reader navigation surfaces uphold structural isolation contracts")
    func wholeFamilyToastAndNavigationIsolationContracts() throws {
        let appSource = try loadAppSource("ReaderPodApp.swift")
        let mainTabSource = try loadAppSource("iPhone/MainTabView.swift")
        let iPadSource = try loadAppSource("iPad/iPadRootSplitView.swift")
        let transcriptSource = try loadAppSource("SharedUI/TranscriptReaderView.swift")
        let clipboardSource = try loadAppSource("Features/Queue/ClipboardLinkPromptBanner.swift")
        let addSourcesSource = try loadAppSource("Features/Subscriptions/AddSourcesView.swift")
        let readerSource = try loadAppSource("Features/Reader/ArticleReaderView.swift")
        let queueSource = try loadAppSource("Features/Queue/QueueListView.swift")

        // 1. AdaptiveRootView must isolate store.bannerMessage into a child overlay view (zero root .animation on bannerMessage)
        #expect(appSource.contains("RootBannerToastOverlay(store: store)"))
        #expect(!appSource.contains(".animation(.smooth(duration: 0.22), value: store.bannerMessage)\n        .onChange(of: colorScheme)"))
        // 2. MainTabView & iPadRootSplitView must bind Reader view identity to stable session identity, NOT raw articleID/selectedItem.id
        #expect(!mainTabSource.contains(".navigationDestination(item: $store.selectedArticleID)"))
        #expect(mainTabSource.contains("selectedReaderSessionBinding"))
        #expect(!iPadSource.contains("ArticleReaderView(item: selectedItem, store: store)\n                    .id(selectedItem.id)"))
        #expect(iPadSource.contains("store.selectedReaderSession"))
        // 3. MainTabView & iPadRootSplitView must isolate offline/mini-player insets with ZStack + accessibilityReduceTransparency
        #expect(mainTabSource.contains("OfflineStatusPillInset(store: store)"))
        #expect(!mainTabSource.contains(".animation(.smooth(duration: 0.25), value: store.isOfflineMode)\n            .sheet("))
        #expect(mainTabSource.contains("@Environment(\\.accessibilityReduceTransparency) private var reduceTransparency"))
        #expect(iPadSource.contains("iPadOfflineStatusPillInset(store: store)"))
        #expect(!iPadSource.contains(".animation(.smooth(duration: 0.25), value: store.isOfflineMode)\n        .safeAreaInset"))
        #expect(iPadSource.contains("@Environment(\\.accessibilityReduceTransparency) private var reduceTransparency"))
        // 4. TranscriptReaderView must resolve via store.resolvedLibraryItem and use single-offset .padding(.bottom, 12) inside .safeAreaInset
        #expect(transcriptSource.contains("store.resolvedLibraryItem(for: item)"))
        #expect(!transcriptSource.contains(".safeAreaInset(edge: .bottom, spacing: 0) {\n            VStack(spacing: 8) {\n                if let toast = toastState"))
        #expect(!transcriptSource.contains(".padding(.bottom, store.audioPlayer.hasActiveSession ? 82 : 12)"))
        // 5. ClipboardLinkPromptBanner must guard activeReaderDepth == 0 both BEFORE and AFTER async pasteboard detection
        #expect(clipboardSource.contains("store.activeReaderDepth == 0"))
        let detectRange = try #require(clipboardSource.range(of: "ClipboardPatternDetector.detectProbableWebURL()"))
        #expect(clipboardSource[detectRange.upperBound...].contains("store.activeReaderDepth == 0"))
        // 6. AddSourcesView must scope statusBanner animation inside its overlay, not on the whole NavigationStack
        #expect(!addSourcesSource.contains("statusBannerOverlay\n            }\n            .animation(.snappy, value: statusBanner)"))
        // 7. Finding #4: ArticleReaderView .onChange(of: liveItem.articleID) compares canonicalArticleID directly (not item.id)
        #expect(readerSource.contains("store.canonicalArticleID(for: oldArticleID) == store.canonicalArticleID(for: newArticleID)"))
        #expect(!readerSource.contains("articleID: oldArticleID,\n                    itemID: item.id,"))
        #expect(readerSource.contains("if !liveItem.articleID.isEmpty { candidateArticleIDs.insert(liveItem.articleID) }"))
        #expect(readerSource.contains("if let resolved = store.item(for: initialItem.id)"))
        // 8. QueueListView iPad session tracking guards selectedArticleID changes against same-item reconciliation
        #expect(queueSource.contains("!store.isSameReconciledItem(oldID, newID)"))
    }
}

#if canImport(UIKit)
@Suite("Translation admission responses", .serialized)
@MainActor
struct ReaderTranslationAdmissionTests {
    private static let articleID = "synthetic-translation-admission"
    private static let resetAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 30 * 86_400)

    @Test("Monthly refusal stops fallback and remaining batches; a translated paragraph survives")
    func monthlyArticleLimitStopsQueue() async throws {
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402, streamBody: Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED")
        )
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(20)
        cache.commitTranslationForTesting(
            locatorID: blocks[0].locatorID, text: "已翻译", targetLanguage: .zhHans, articleID: Self.articleID
        )
        await request(cache, blocks: blocks)
        try #require(QuotaTranslationURLProtocol.requests.contains(where: { $0.hasSuffix("/stream") }))
        #expect(QuotaTranslationURLProtocol.requests.count <= 2)
        #expect(QuotaTranslationURLProtocol.requests.allSatisfy { $0.hasSuffix("/stream") })
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "已翻译")
        #expect(cache.committedTranslatedText(for: blocks[1], targetLanguage: .zhHans) == nil)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        let day = Self.resetAt
        #expect(failure == .admission(.quotaExceeded(
            currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: day, retryAfterSeconds: nil,
            code: "TRANSLATION_LIMIT_EXCEEDED", serverMessage: nil
        ), retryAt: day))
        #expect(!failure.allowsRequest(userInitiated: true, now: day.addingTimeInterval(-1)))
        #expect(failure.allowsRequest(userInitiated: true, now: day))

        let requestCount = QuotaTranslationURLProtocol.requests.count
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        await request(cache, blocks: blocks, priority: blocks[9].locatorID)
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == requestCount)

        cache.rekeyArticleTranslation(fromArticleID: Self.articleID, toArticleID: "canonical-translation")
        #expect(cache.failure(articleID: "canonical-translation", targetLanguage: .zhHans) == failure)
        #expect(cache.failure(articleID: "different-article", targetLanguage: .zhHans) == nil)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .en) == nil)
        cache.clearAll()
        #expect(cache.failure(articleID: "canonical-translation", targetLanguage: .zhHans) == nil)
    }

    @Test("402 headers stop fallback even when the error body stalls past the stream watchdog")
    func stalled402BodyDoesNotFallBack() async throws {
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402, streamBody: Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED"),
            stallStreamBody: true
        )
        let (cache, fileURL) = makeCache(firstBlockStallTimeout: .milliseconds(500))
        defer { try? FileManager.default.removeItem(at: fileURL) }
        await request(cache, blocks: makeBlocks(1))
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
        #expect(QuotaTranslationURLProtocol.requests.first?.hasSuffix("/stream") == true)
        guard case .unconfirmedQuota = cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) else {
            Issue.record("A 402 without a usable body should stay an unconfirmed quota")
            return
        }
    }

    @Test("An in-flight monthly refusal takes precedence over an earlier long pacing response")
    func monthlyRefusalTakesPrecedenceOverPacing() async throws {
        let deadline = Self.resetAt
        let releaseQuota = CancellationSafeGate()
        let transport = MockTranslationNetworkTransport { locators, _, _, _ in
            if locators.first == "admission-block-0" {
                throw ReaderTranslationFailure.admission(
                    .rateLimited(retryAfterSeconds: 3600, code: "RATE_LIMITED", serverMessage: nil),
                    retryAt: Date().addingTimeInterval(3600)
                )
            }
            try await releaseQuota.wait()
            throw ReaderTranslationFailure.admission(.quotaExceeded(
                currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: deadline, retryAfterSeconds: nil,
                code: "MONTHLY_QUOTA_EXCEEDED", serverMessage: nil
            ), retryAt: deadline)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("translation-pacing-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = LiveTranslationCache(cacheFileURL: url, migrateLegacyUserDefaults: false, networkTransport: transport)
        let blocks = makeBlocks(8)
        let work = Task { await request(cache, blocks: blocks) }
        var firstWasPacing = false
        for _ in 0..<100 {
            if case .admission(.rateLimited, _) = cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) {
                firstWasPacing = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        await releaseQuota.open()
        await work.value
        #expect(firstWasPacing)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        guard case .admission(let quota, _) = failure else { Issue.record("Expected monthly quota"); return }
        #expect(quota.errorCode == "MONTHLY_QUOTA_EXCEEDED")
        #expect(failure.retryAt == deadline)
        #expect(transport.telemetry.sseBatches.count == 2)
        #expect(transport.telemetry.jsonBatches.isEmpty)
    }

    @Test("A visible Retry waits for the other admitted batch and honors a later quota refusal",
          arguments: [false, true])
    func retryWhileSiblingIsFinishing(lateQuota: Bool) async throws {
        let deadline = Self.resetAt
        let rejection = ReaderTranslationFailure.accountVerificationUnavailable
        let siblingStarted = CancellationSafeGate()
        let finishSibling = CancellationSafeGate()
        let firstAttempts = OSAllocatedUnfairLock(initialState: 0)
        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            if locators.first == "admission-block-0" {
                if firstAttempts.withLock({ $0 += 1; return $0 }) == 1 {
                    try await siblingStarted.wait()
                    throw rejection
                }
            } else {
                await siblingStarted.open()
                try await finishSibling.wait()
                if lateQuota {
                    throw ReaderTranslationFailure.admission(.quotaExceeded(
                        currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: deadline, retryAfterSeconds: nil,
                        code: "TRANSLATION_LIMIT_EXCEEDED", serverMessage: nil
                    ), retryAt: deadline)
                }
            }
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "译-\(id)"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("translation-recheck-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = LiveTranslationCache(cacheFileURL: url, migrateLegacyUserDefaults: false, networkTransport: transport)
        let blocks = makeBlocks(8)
        let work = Task { await request(cache, blocks: blocks) }
        let timeout = ContinuousClock.now + .seconds(3)
        while cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil, ContinuousClock.now < timeout {
            await Task.yield()
        }
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == rejection)
        // This main-actor task runs after the tap has registered its pending request.
        let release = Task { @MainActor in await finishSibling.open() }
        await request(cache, blocks: blocks, userInitiated: true)
        await release.value
        await work.value
        #expect(transport.telemetry.sseBatches.count == (lateQuota ? 2 : 3))
        #expect(transport.telemetry.jsonBatches.isEmpty)
        if lateQuota {
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans)?.retryAt == deadline)
        } else {
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
            #expect(blocks.allSatisfy { cache.committedTranslatedText(for: $0, targetLanguage: .zhHans) != nil })
        }
    }

    @Test("Both monthly limits survive language changes and require manual Retry after the Edge's reset",
          arguments: ["TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED"])
    func monthlyResetAllowsOneExplicitRecheck(reason: String) async throws {
        let deadline = Self.resetAt
        let now = OSAllocatedUnfairLock(initialState: deadline.addingTimeInterval(-10))
        QuotaTranslationURLProtocol.prepare(streamStatus: 402, streamBody: Self.quotaPayload(reason: reason))
        let (cache, fileURL) = makeCache(now: { now.withLock { $0 } })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        await request(cache, blocks: makeBlocks(1))
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        #expect(failure.hasConfirmedResetTime)
        #expect(failure.retryAt == Self.resetAt)
        let followUp = makeBlocks(20)
        now.withLock { $0 = deadline.addingTimeInterval(-1) }
        // The actual target-language change handler uses this default cancellation on each outgoing language.
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .ja)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == failure)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .ja) == nil)
        await request(cache, blocks: followUp)
        await request(cache, blocks: followUp, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)

        now.withLock { $0 = deadline.addingTimeInterval(1) }
        await request(cache, blocks: followUp)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
        await request(cache, blocks: followUp, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
        #expect(QuotaTranslationURLProtocol.requests.allSatisfy { $0.hasSuffix("/stream") })
        // A server still returning the expired reset does not allow an immediate loop.
        await request(cache, blocks: followUp, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
    }

    @Test("Banner Retry finds the missing paragraph from a translated prefix or a stale end anchor",
          arguments: [true, false], [true, false])
    func retrySkipsTranslatedPrefix(monthly: Bool, staleEndAnchor: Bool) async throws {
        let now = OSAllocatedUnfairLock(initialState: Self.resetAt.addingTimeInterval(-1))
        let (cache, fileURL) = makeCache(now: { now.withLock { $0 } })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(TranslationViewportPlanner.lookaheadTarget + 2)
        let missing = blocks[TranslationViewportPlanner.lookaheadTarget]
        for block in blocks where block.locatorID != missing.locatorID {
            cache.commitTranslationForTesting(
                locatorID: block.locatorID, text: "已翻译", targetLanguage: .zhHans, articleID: Self.articleID
            )
        }
        QuotaTranslationURLProtocol.prepare(
            streamStatus: monthly ? 402 : 502,
            streamBody: monthly ? Self.quotaPayload(reason: "MONTHLY_QUOTA_EXCEEDED") : ""
        )
        await request(cache, blocks: blocks, priority: missing.locatorID)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        let reset = Self.resetAt
        now.withLock { $0 = reset }

        QuotaTranslationURLProtocol.prepare(
            streamStatus: 200, streamBody: """
            data: {"type":"block","locator_id":"\(missing.locatorID)","translated_text":"补译"}

            data: {"type":"done"}


            """
        )
        // Scrolling to the banner must not erase the error, even when the last visible anchor lags.
        let anchor = staleEndAnchor ? blocks.last?.locatorID : blocks.first?.locatorID
        await request(cache, blocks: blocks, priority: anchor)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == failure)
        #expect(QuotaTranslationURLProtocol.requests.isEmpty)
        await request(cache, blocks: blocks, priority: anchor, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.submissions == [[missing.locatorID]])
        #expect(cache.committedTranslatedText(for: missing, targetLanguage: .zhHans) == "补译")
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "已翻译")
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
    }

    @Test("A required plan stays blocked across mode switches but can be checked in a fresh reading session")
    func tierRequirementSurvivesModeSwitch() async throws {
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402, streamBody: #"{"code":"TIER_REQUIRED","required_tier":"plus","current_tier":"free"}"#
        )
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(1)
        await request(cache, blocks: blocks)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        #expect(!failure.allowsRequest(userInitiated: true, now: Date()))
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        await request(cache, blocks: blocks)
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == failure)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
        cache.cancelArticleTranslation(articleID: Self.articleID)
        await request(cache, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
    }

    @Test("An inconsistent plan requirement stays neutral on stream and JSON", arguments: [true, false])
    func contradictoryTierDoesNotOfferUpgrade(fromStream: Bool) async throws {
        let now = Self.resetAt
        for (current, required) in [("plus", "plus"), ("pro", "plus"), ("pro", "pro"), ("trial", "plus")] {
            let payload = #"{"code":"TIER_REQUIRED","required_tier":"\#(required)","current_tier":"\#(current)"}"#
            QuotaTranslationURLProtocol.prepare(
                streamStatus: fromStream ? 402 : 502, streamBody: fromStream ? payload : "",
                jsonStatus: 402, jsonBody: payload
            )
            let (cache, fileURL) = makeCache(now: { now })
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blocks = makeBlocks(1)
            await request(cache, blocks: blocks)
            let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
            #expect(failure == .unconfirmedQuota(retryAt: now.addingTimeInterval(60)))
            await request(cache, blocks: blocks, userInitiated: true)
            #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 1 : 2))
        }
    }

    @Test("An upgrade only permits a manual check for a newly eligible plan or higher confirmed article limit")
    func verifiedUpgradeReleasesOnlyMatchingDenials() async throws {
        let freeArticles = #"{"code":"QUOTA_EXCEEDED","reason":"TRANSLATION_LIMIT_EXCEEDED","current_tier":"free"}"#
        let plusRequired = #"{"code":"TIER_REQUIRED","required_tier":"plus","current_tier":"free"}"#
        let proRequired = #"{"code":"TIER_REQUIRED","required_tier":"pro","current_tier":"free"}"#
        for (body, old, new, eligible): (String, SubscriptionTier, SubscriptionTier, Bool) in [
            (freeArticles, .free, .plus, true), (freeArticles, .free, .free, false),
            (freeArticles, .plus, .pro, false), (plusRequired, .free, .plus, true),
            (proRequired, .free, .plus, false), (proRequired, .free, .pro, true),
            (Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED"), .plus, .pro, true),
            (Self.quotaPayload(reason: "MONTHLY_QUOTA_EXCEEDED"), .plus, .pro, false),
            (#"{"code":"QUOTA_EXCEEDED","reason":"TRANSLATION_LIMIT_EXCEEDED","current_tier":"trial"}"#, .free, .plus, false),
            (#"{"code":"QUOTA_EXCEEDED","reason":"TRANSLATION_LIMIT_EXCEEDED"}"#, .free, .pro, false)
        ] {
            QuotaTranslationURLProtocol.prepare(streamStatus: 402, streamBody: body)
            let (cache, fileURL) = makeCache()
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blocks = makeBlocks(1)
            await request(cache, blocks: blocks)
            let denial = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
            cache.releaseTranslationDenialsAfterUpgrade(from: old, to: new)
            let pending = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
            #expect(pending == (eligible ? .planChanged : denial))
            await request(cache, blocks: blocks)
            #expect(QuotaTranslationURLProtocol.requests.count == 1)
            await request(cache, blocks: blocks, userInitiated: true)
            #expect(QuotaTranslationURLProtocol.requests.count == (eligible ? 2 : 1))
        }
    }

    @Test("Without a reset date, only an explicit retry after the local cooldown rechecks",
          arguments: [true, false])
    func unknownResetHasAControlledManualRecovery(opaqueBody: Bool) async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = OSAllocatedUnfairLock(initialState: start)
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402,
            streamBody: opaqueBody ? "" : #"{"code":"QUOTA_EXCEEDED","reason":"MONTHLY_QUOTA_EXCEEDED"}"#
        )
        let (cache, fileURL) = makeCache(now: { now.withLock { $0 } })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        await request(cache, blocks: makeBlocks(1))

        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        #expect(!failure.hasConfirmedResetTime)
        let retryAt = try #require(failure.retryAt)
        let blocks = makeBlocks(20)
        now.withLock { $0 = retryAt.addingTimeInterval(-1) }
        await request(cache, blocks: blocks, userInitiated: true)
        now.withLock { $0 = retryAt }
        await request(cache, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
    }

    @Test("The account reset clears the admission and fences a late 402 from the old worker")
    func clearingAccountDiscardsAnOldInFlightRefusal() async throws {
        let deadline = Self.resetAt
        let now = OSAllocatedUnfairLock(initialState: deadline.addingTimeInterval(-10))
        let authorization = OSAllocatedUnfairLock<[String]>(initialState: [])
        let sessionToken = OSAllocatedUnfairLock(initialState: "old-translation-fixture")
        let releaseOldResponse = SignalLatch()
        let oldQuota = ReaderTranslationFailure.admission(.quotaExceeded(
            currentTier: .plus, recommendedUpgradeTier: .pro, resetAt: deadline, retryAfterSeconds: nil,
            code: "MONTHLY_QUOTA_EXCEEDED", serverMessage: nil
        ), retryAt: deadline)
        let transport = MockTranslationNetworkTransport(token: { sessionToken.withLock { $0 } }) {
            locators, request, onResponse, onEvent in
            switch authorization.withLock({
                $0.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
                return $0.count
            }) {
            case 1:
                throw oldQuota
            case 2:
                // Model an already returned response whose delivery does not cooperate with task cancellation.
                await releaseOldResponse.wait()
                throw oldQuota
            default:
                guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
                for locator in locators {
                    _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(
                        locatorID: locator, translatedText: "新会话译文"
                    ))
                }
                _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
            }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quota-switch-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = LiveTranslationCache(
            cacheFileURL: file, migrateLegacyUserDefaults: false, networkTransport: transport,
            quotaNow: { now.withLock { $0 } }
        )
        let blocks = makeBlocks(1)
        await request(cache, blocks: blocks)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == oldQuota)
        now.withLock { $0 = deadline.addingTimeInterval(1) }
        let oldWorker = Task { await request(cache, blocks: blocks, userInitiated: true) }
        for _ in 0..<100 {
            if authorization.withLock({ $0.count }) == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard authorization.withLock({ $0.count }) == 2 else {
            oldWorker.cancel()
            await releaseOldResponse.signal()
            Issue.record("The old account never sent its explicit recheck")
            return
        }
        // This is the same boundary invoked by the app when the product account lease changes.
        cache.clearAccountTranslationRequests()
        sessionToken.withLock { $0 = "new-translation-fixture" }
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
        await request(cache, blocks: blocks)
        await releaseOldResponse.signal()
        await oldWorker.value

        #expect(authorization.withLock { $0 } == [
            "Bearer old-translation-fixture", "Bearer old-translation-fixture", "Bearer new-translation-fixture"
        ])
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "新会话译文")
    }

    @Test("Saving to an existing canonical article cannot replace its quota with a provisional failure")
    func settledRekeyPreservesTheCanonicalQuota() async throws {
        let deadline = Self.resetAt
        let now = OSAllocatedUnfairLock(initialState: deadline.addingTimeInterval(-10))
        let canonical = "quota-canonical"
        let local = "quota-preview"
        let (cache, fileURL) = makeCache(now: { now.withLock { $0 } })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(1)
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402, streamBody: Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED")
        )
        await request(cache, articleID: canonical, blocks: blocks)
        let known = try #require(cache.failure(articleID: canonical, targetLanguage: .zhHans))
        QuotaTranslationURLProtocol.prepare(streamStatus: 502, jsonStatus: 502)
        await request(cache, articleID: local, blocks: blocks)
        #expect(cache.failure(articleID: local, targetLanguage: .zhHans) == .unavailable)
        #expect(!cache.isTranslating(articleID: local, targetLanguage: .zhHans))
        #expect(!cache.isTranslating(articleID: canonical, targetLanguage: .zhHans))

        cache.rekeyArticleTranslation(fromArticleID: local, toArticleID: canonical)
        #expect(cache.failure(articleID: local, targetLanguage: .zhHans) == known)
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402, streamBody: Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED")
        )
        await request(cache, articleID: local, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.isEmpty)

        now.withLock { $0 = deadline.addingTimeInterval(1) }
        await request(cache, articleID: local, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.isEmpty)
        await request(cache, articleID: local, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
    }

    @Test("A provisional batch arriving after rekey cannot replace the canonical quota or dispatch more batches")
    func liveRekeyCannotDowngradeAdmission() async throws {
        let deadline = Self.resetAt
        let canonical = "quota-canonical"
        let local = "quota-preview"
        let gate = SignalLatch()
        let quota = ReaderTranslationFailure.admission(.quotaExceeded(
            currentTier: .pro, recommendedUpgradeTier: nil, resetAt: deadline, retryAfterSeconds: nil,
            code: "MONTHLY_QUOTA_EXCEEDED", serverMessage: nil
        ), retryAt: deadline)
        let transport = MockTranslationNetworkTransport { _, request, _, _ in
            let body = try #require(request.httpBody)
            let payload = try JSONDecoder().decode(MockEdgeBatchRequestBody.self, from: body)
            if payload.article_id == canonical { throw quota }
            await gate.wait()
            throw ReaderTranslationFailure.admission(
                .rateLimited(retryAfterSeconds: 3600, code: "RATE_LIMITED", serverMessage: nil),
                retryAt: Date().addingTimeInterval(3600)
            )
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("quota-rekey-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let cache = LiveTranslationCache(cacheFileURL: file, migrateLegacyUserDefaults: false, networkTransport: transport)
        await request(cache, articleID: canonical, blocks: makeBlocks(1))
        #expect(cache.failure(articleID: canonical, targetLanguage: .zhHans) == quota)
        let blocks = makeBlocks(24)
        let worker = Task { await request(cache, articleID: local, blocks: blocks) }
        for _ in 0..<100 {
            if transport.telemetry.sseArticleIDs.filter({ $0 == local }).count == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(transport.telemetry.sseArticleIDs.filter({ $0 == local }).count == 2)
        cache.rekeyArticleTranslation(fromArticleID: local, toArticleID: canonical)
        await gate.signal()
        await worker.value

        #expect(cache.failure(articleID: canonical, targetLanguage: .zhHans) == quota)
        await request(cache, articleID: canonical, blocks: blocks, userInitiated: true)
        #expect(transport.telemetry.sseArticleIDs.count == 3)
        #expect(transport.telemetry.jsonBatches.isEmpty)
    }

    @Test("A scroll pivot during a rejected stream body cannot open another batch")
    func pivotAfter402HeadersDoesNotOpenAnotherBatch() async throws {
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 402, streamBody: Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED"),
            stallStreamBody: true
        )
        let (cache, fileURL) = makeCache(firstBlockStallTimeout: .seconds(1))
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(24)
        let worker = Task { await request(cache, blocks: blocks) }
        var sawRefusalBeforeBody = false
        for _ in 0..<50 {
            if case .unconfirmedQuota = cache.failure(articleID: Self.articleID, targetLanguage: .zhHans),
               cache.isTranslating(articleID: Self.articleID, targetLanguage: .zhHans) {
                sawRefusalBeforeBody = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(sawRefusalBeforeBody)
        await request(cache, blocks: blocks, priority: blocks[20].locatorID)
        await worker.value
        #expect((1...2).contains(QuotaTranslationURLProtocol.requests.count))
        #expect(QuotaTranslationURLProtocol.requests.allSatisfy { $0.hasSuffix("/stream") })
    }

    @Test("JSON fallback preserves the monthly AI cap after a genuinely transient stream failure")
    func fallbackMonthlyBudgetPreservesReason() async throws {
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 502, jsonStatus: 402, jsonBody: Self.quotaPayload(reason: "MONTHLY_QUOTA_EXCEEDED")
        )
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(1)
        await request(cache, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.compactMap { $0.split(separator: "/").last.map(String.init) } == ["stream", "blocks"])
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        guard case .admission(let quota, _) = failure else { Issue.record("Expected structured quota"); return }
        #expect(quota.errorCode == "MONTHLY_QUOTA_EXCEEDED")
        #expect(quota.resetAt == Self.resetAt)
        await request(cache, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
    }

    @Test("Daily 429 never enters HTTP or reader retries, from either endpoint", arguments: [true, false])
    func dailyQuotaDoesNotRetry(fromStream: Bool) async throws {
        let body = Self.quotaPayload(reason: "DAILY_QUOTA_EXCEEDED", code: "RATE_LIMITED")
        QuotaTranslationURLProtocol.prepare(
            streamStatus: fromStream ? 429 : 502,
            streamBody: fromStream ? body : "",
            jsonStatus: 429,
            jsonBody: body,
            retryAfter: "3600"
        )
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        await request(cache, blocks: makeBlocks(1))
        #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 1 : 2))
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        guard case .admission(let quota, _) = failure else { Issue.record("Expected daily quota"); return }
        #expect(quota.errorCode == "DAILY_QUOTA_EXCEEDED")
        #expect(quota.resetAt == Self.resetAt)
        #expect(!failure.allowsRequest(userInitiated: true, now: Date()))
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        await request(cache, blocks: makeBlocks(1), userInitiated: true)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == failure)
        #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 1 : 2))
    }

    @Test("The Edge burst limiter delays translation without reporting a daily allowance",
          arguments: [true, false])
    func burstPacingWaitsForRetryAfter(fromStream: Bool) async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = OSAllocatedUnfairLock(initialState: start)
        let body = #"{"code":"RATE_LIMIT_EXCEEDED","retry_after_seconds":60}"#
        QuotaTranslationURLProtocol.prepare(
            streamStatus: fromStream ? 429 : 502, streamBody: fromStream ? body : "",
            jsonStatus: 429, jsonBody: body, retryAfter: "60"
        )
        let (cache, fileURL) = makeCache(now: { now.withLock { $0 } })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(1)
        await request(cache, blocks: blocks)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        guard case .admission(.rateLimited(let delay, _, _), let retryAt) = failure else {
            Issue.record("A burst limit must not be labeled as allowance exhaustion")
            return
        }
        #expect(delay == 60)
        #expect(retryAt == start.addingTimeInterval(60))
        #expect(!failure.hasConfirmedResetTime)
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        now.withLock { $0 = start.addingTimeInterval(59) }
        await request(cache, blocks: blocks)
        await request(cache, blocks: blocks, userInitiated: true)
        await request(cache, articleID: "another-article", blocks: blocks)
        await cache.requestArticleTranslation(
            articleID: Self.articleID, blocks: blocks, targetLanguage: .ja, sourceLanguage: "en",
            userInitiatedRetry: true
        )
        #expect(cache.failure(articleID: "another-article", targetLanguage: .zhHans)?.retryAt == retryAt)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .ja)?.retryAt == retryAt)
        #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 1 : 2))
        now.withLock { $0 = start.addingTimeInterval(60) }
        await request(cache, articleID: "another-article", blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 1 : 2))
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 2 : 4))
        cache.clearAccountTranslationRequests()
        await request(cache, articleID: "another-article", blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 3 : 6))
    }

    @Test("Unconfirmed 429s, allowance and plan denials remain scoped to their article", arguments: [true, false])
    func nonBurstDenialsDoNotBlockOtherArticles(fromStream: Bool) async throws {
        for (status, body) in [
            (429, "{}"),
            (429, Self.quotaPayload(reason: "DAILY_QUOTA_EXCEEDED", code: "RATE_LIMITED")),
            (402, Self.quotaPayload(reason: "MONTHLY_QUOTA_EXCEEDED")),
            (402, #"{"code":"TIER_REQUIRED","required_tier":"plus","current_tier":"free"}"#)
        ] {
            QuotaTranslationURLProtocol.prepare(
                streamStatus: fromStream ? status : 404, streamBody: fromStream ? body : "",
                jsonStatus: status, jsonBody: body, retryAfter: status == 429 ? "60" : nil
            )
            let (cache, fileURL) = makeCache()
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blocks = makeBlocks(1)
            await request(cache, blocks: blocks)
            let original = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
            await request(cache, articleID: "second-article", blocks: blocks)
            #expect(QuotaTranslationURLProtocol.requests.count == (fromStream ? 2 : 4))
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == original)
        }
    }

    @Test("A confirmed burst on another article stops a pending JSON retry", arguments: [true, false])
    func burstDuringAnotherArticlesBackoff(fromStream: Bool) async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = OSAllocatedUnfairLock(initialState: start)
        let body = #"{"code":"RATE_LIMIT_EXCEEDED","retry_after_seconds":60}"#
        let json = BackoffTranslationTransport(timeout: false, denial: Data(body.utf8), status: 429)
        let release = CancellationSafeGate()
        QuotaTranslationURLProtocol.prepare(streamStatus: 404)
        let (cache, fileURL) = makeCache(now: { now.withLock { $0 } }, jsonTransport: json, sleeper: { _ in
            await json.sleeping.open()
            try await release.wait()
        })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(1)
        let pending = Task { await request(cache, blocks: blocks) }
        try await json.sleeping.wait()
        if fromStream {
            QuotaTranslationURLProtocol.prepare(streamStatus: 429, streamBody: body, retryAfter: "60")
        }
        await request(cache, articleID: "burst-trigger", blocks: blocks)
        await release.open()
        await pending.value
        #expect(json.requests.withLock { $0 } == (fromStream ? 1 : 2))
        let held = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        #expect(held.retryAt == start.addingTimeInterval(60))
        #expect(!held.hasConfirmedResetTime)
        now.withLock { $0 = start.addingTimeInterval(60) }
        QuotaTranslationURLProtocol.prepare(streamStatus: 200, streamBody: """
        data: {"type":"block","locator_id":"admission-block-0","translated_text":"已恢复"}

        data: {"type":"done"}


        """)
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "已恢复")
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
    }

    @Test("Changing the translation language cannot cut a short Retry-After delay")
    func shortPauseSurvivesLanguageChange() async throws {
        let headers = SignalLatch()
        let times = OSAllocatedUnfairLock<[ContinuousClock.Instant]>(initialState: [])
        let transport = MockTranslationNetworkTransport { locators, request, onResponse, onEvent in
            let first = times.withLock { attempts in
                attempts.append(.now)
                return attempts.count == 1
            }
            if first {
                do {
                    _ = try await onResponse(MockTranslationNetworkTransport.rateLimitedHTTPResponse(for: request))
                } catch {
                    await headers.signal()
                    throw error
                }
                await headers.signal()
                return
            }
            guard try await onResponse(MockTranslationNetworkTransport.okHTTPResponse(for: request)) else { return }
            for id in locators {
                _ = try await onEvent(MockTranslationNetworkTransport.sseBlockEvent(locatorID: id, translatedText: "訳文"))
            }
            _ = try await onEvent(MockTranslationNetworkTransport.sseDoneEvent())
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("translation-language-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = LiveTranslationCache(cacheFileURL: url, migrateLegacyUserDefaults: false, networkTransport: transport)
        let blocks = makeBlocks(1)
        let old = Task { await request(cache, blocks: blocks) }
        await headers.wait()
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        await old.value
        await cache.requestArticleTranslation(
            articleID: Self.articleID, blocks: blocks, targetLanguage: .ja, sourceLanguage: "en"
        )
        let attempts = times.withLock { $0 }
        try #require(attempts.count == 2)
        #expect(attempts[0].duration(to: attempts[1]) >= .seconds(1))
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .ja) == "訳文")
        #expect(transport.telemetry.jsonBatches.isEmpty)
    }

    @Test("Access and pacing headers stop scroll pivots even while the response body stalls",
          .timeLimit(.minutes(1)), arguments: [401, 403, 429, 503])
    func pivotAfter429HeadersRespectsServerPause(status: Int) async throws {
        let headers = SignalLatch()
        QuotaTranslationURLProtocol.prepare(
            streamStatus: status, streamBody: "{}",
            retryAfter: status == 429 ? "3600" : nil, stallStreamBody: true,
            verificationHeader: status == 503 ? "MEMBERSHIP_UNAVAILABLE" : nil
        )
        let (cache, fileURL) = makeCache(firstBlockStallTimeout: .seconds(1), receivedHeaders: headers)
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(24)
        let worker = Task { await request(cache, blocks: blocks) }
        await headers.wait()
        let expected = [401: "SIGN_IN_REQUIRED", 403: "START_UNAVAILABLE", 429: "RATE_LIMITED", 503: "MEMBERSHIP_UNAVAILABLE"]
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans)?.diagnosticReason == expected[status])
        if status == 429 {
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans)?.retryAt != nil)
        }
        await request(cache, blocks: blocks, priority: blocks[20].locatorID)
        await worker.value
        #expect((1...2).contains(QuotaTranslationURLProtocol.requests.count))
        #expect(QuotaTranslationURLProtocol.requests.allSatisfy { $0.hasSuffix("/stream") })
    }

    @Test("A sibling's confirmed quota stops an already sleeping JSON retry", arguments: [false, true])
    func siblingQuotaStopsHTTPBackoff(timeout: Bool) async throws {
        QuotaTranslationURLProtocol.prepare(streamStatus: 404)
        let json = BackoffTranslationTransport(
            timeout: timeout, denial: Data(Self.quotaPayload(reason: "TRANSLATION_LIMIT_EXCEEDED").utf8)
        )
        let release = CancellationSafeGate()
        let (cache, fileURL) = makeCache(jsonTransport: json, sleeper: { _ in
            await json.sleeping.open()
            try await release.wait()
        })
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let work = Task { await request(cache, blocks: makeBlocks(8)) }
        let deadline = ContinuousClock.now + .seconds(3)
        while cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil, ContinuousClock.now < deadline {
            await Task.yield()
        }
        await release.open()
        await work.value
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans)?.retryAt == Self.resetAt)
        #expect(json.requests.withLock { $0 } == 2)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
    }

    @Test("Malformed 402 never claims a plan or causes another request", arguments: ["<html>not JSON</html>", ""])
    func opaque402BlocksWithoutTier(responseBody: String) async {
        QuotaTranslationURLProtocol.prepare(streamStatus: 402, streamBody: responseBody)
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        await request(cache, blocks: makeBlocks(1))
        guard case .unconfirmedQuota = cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) else {
            Issue.record("A 402 without a usable body should stay an unconfirmed quota")
            return
        }
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
    }

    @Test("Membership 503 has manual Retry only; ordinary 503 can fall back")
    func membership503IsNotAProviderOutage() async throws {
        QuotaTranslationURLProtocol.prepare(
            streamStatus: 503, streamBody: #"{"code":"MEMBERSHIP_UNAVAILABLE"}"#
        )
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(1)
        await request(cache, blocks: blocks)
        await request(cache, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans)
            == .admission(.membershipUnavailable(serverMessage: nil), retryAt: nil))

        QuotaTranslationURLProtocol.prepare(
            streamStatus: 503, streamBody: #"{"code":"UPSTREAM_UNAVAILABLE"}"#,
            jsonStatus: 200, jsonBody: #"{"blocks":[{"locator_id":"admission-block-0","translated_text":"回退翻译"}]}"#
        )
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 2)
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "回退翻译")
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
    }

    @Test("Account and membership verification refusals do not cause transport retries or trip the breaker",
          arguments: [true, false])
    func verificationOutagesDoNotTripBreaker(fromStream: Bool) async throws {
        let membership = ReaderTranslationFailure.admission(.membershipUnavailable(serverMessage: nil), retryAt: nil)
        for (body, header, expected): (String, String?, ReaderTranslationFailure) in [
            (#"{"code":"account_access_unavailable"}"#, nil, .accountVerificationUnavailable),
            (#"{"code":"QUOTA_LEDGER_UNAVAILABLE"}"#, nil, .quotaVerificationUnavailable),
            (#"{"code":"MEMBERSHIP_UNAVAILABLE"}"#, nil, membership),
            ("", "MEMBERSHIP_UNAVAILABLE", membership)
        ] {
            // A missing stream route takes the JSON fallback without consuming a circuit-breaker failure.
            QuotaTranslationURLProtocol.prepare(
                streamStatus: fromStream ? 503 : 404, streamBody: fromStream ? body : "",
                jsonStatus: 503, jsonBody: body, verificationHeader: header
            )
            let (cache, fileURL) = makeCache()
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blocks = makeBlocks(1)
            for attempt in 1...6 {
                await request(cache, blocks: blocks, userInitiated: attempt > 1)
                #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == expected)
                #expect(QuotaTranslationURLProtocol.requests.count == attempt * (fromStream ? 1 : 2))
            }
        }
    }

    @Test("A disconnected device avoids fallback while an interrupted stream can recover over JSON",
          arguments: [true, false])
    func networkInterruptionKeepsManualRecovery(offline: Bool) async throws {
        let transport = MockTranslationNetworkTransport(
            sseHandler: { _, _, _, _ in
                throw URLError(offline ? .notConnectedToInternet : .networkConnectionLost)
            },
            jsonHandler: { _, _ in throw URLError(.networkConnectionLost) }
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("connection-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = LiveTranslationCache(cacheFileURL: url, migrateLegacyUserDefaults: false, networkTransport: transport)
        let blocks = makeBlocks(1)
        await request(cache, blocks: blocks)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        #expect(failure == .connectionInterrupted)
        #expect(failure.allowsRequest(userInitiated: true, now: Date()))
        #expect(transport.telemetry.sseBatches.count == 1)
        #expect(transport.telemetry.jsonBatches.count == (offline ? 0 : 1))
    }

    @Test("Translation diagnostics only expose fixed reasons")
    func diagnosticsExcludePayloadAndMembershipDetails() {
        let privateMessage = "synthetic diagnostic content"
        let opaqueQuota = ReaderTranslationFailure.admission(.quotaExceeded(
            currentTier: .pro, recommendedUpgradeTier: nil, resetAt: nil, retryAfterSeconds: nil,
            code: "QUOTA_EXCEEDED_\(privateMessage)", serverMessage: privateMessage
        ), retryAt: nil)
        #expect(opaqueQuota.diagnosticReason == "QUOTA_EXCEEDED")
        for reason in ["TRANSLATION_LIMIT_EXCEEDED", "MONTHLY_QUOTA_EXCEEDED", "DAILY_QUOTA_EXCEEDED"] {
            let failure = ReaderTranslationFailure.admission(.quotaExceeded(
                currentTier: .free, recommendedUpgradeTier: .plus, resetAt: nil, retryAfterSeconds: nil,
                code: reason, serverMessage: privateMessage
            ), retryAt: nil)
            #expect(failure.diagnosticReason == reason)
        }
        let burst = ReaderTranslationFailure.admission(
            .rateLimited(retryAfterSeconds: nil, code: privateMessage, serverMessage: privateMessage), retryAt: nil
        )
        #expect(burst.diagnosticReason == "RATE_LIMITED")
    }

    @Test("Offline and temporary errors are not mislabeled as quota failures")
    func ordinaryNetworkFailureRetainsRetry() async {
        QuotaTranslationURLProtocol.prepare(streamStatus: 503, jsonStatus: 503)
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        await request(cache, blocks: makeBlocks(1))
        #expect(QuotaTranslationURLProtocol.requests.count >= 2)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == .unavailable)
        #expect(ReaderTranslationFailure.unavailable.allowsRequest(userInitiated: true, now: Date()))
        cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
    }

    @Test("Translation identifies sign-in, an expired token, and neutral 403 on either transport", arguments: [true, false])
    func accessFailureKeepsActualCause(fromStream: Bool) async throws {
        let cases: [(Int, String, ReaderTranslationFailure, String, String)] = [
            (401, "sign_in_required", .signInRequired(sessionExpired: false),
             "Sign-in required for translation", "翻译需登录"),
            (401, "TOKEN_EXPIRED", .signInRequired(sessionExpired: true),
             "Session expired", "登录已过期"),
            (403, "UNKNOWN_SKU", .startUnavailable,
             "Can’t start translation", "暂时无法开始翻译")
        ]
        for (status, code, expected, english, chinese) in cases {
            let payload = #"{"code":"\#(code)","message":"Internal diagnostic, not user copy"}"#
            QuotaTranslationURLProtocol.prepare(
                streamStatus: fromStream ? status : 502, streamBody: fromStream ? payload : "",
                jsonStatus: status, jsonBody: payload
            )
            let (cache, fileURL) = makeCache()
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blocks = makeBlocks(1)
            await request(cache, blocks: blocks)
            let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
            #expect(failure == expected)
            let notice = ReaderTranslationFailureNotice(failure: failure, isOfflineMode: false, theme: .paper, onAction: { _ in })
            #expect(localized(notice.title, "en") == english)
            #expect(localized(notice.title, "zh-Hans") == chinese)
            #expect(!notice.showsRetry(at: Date()))
            if status == 401 {
                let expired = code == "TOKEN_EXPIRED"
                let action = try #require(notice.action(at: Date()))
                #expect(action == .signIn(again: expired))
                #expect(localized(action.title, "en") == (expired ? "Sign In Again" : "Sign In"))
                #expect(localized(action.title, "zh-Hans") == (expired ? "重新登录" : "登录"))
            } else {
                #expect(notice.action(at: Date()) == nil)
            }
            let requestsPerAttempt = fromStream ? 1 : 2
            cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == expected)
            await request(cache, blocks: blocks)
            await request(cache, blocks: blocks, userInitiated: true)
            #expect(QuotaTranslationURLProtocol.requests.count == requestsPerAttempt)

            cache.releaseTranslationSignInDenials()
            cache.cancelArticleTranslation(articleID: Self.articleID, targetLanguage: .zhHans)
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans)
                == (status == 401 ? .signInCompleted : expected))
            await request(cache, blocks: blocks)
            #expect(QuotaTranslationURLProtocol.requests.count == requestsPerAttempt)
            await request(cache, blocks: blocks, userInitiated: true)
            let attempts = status == 401 ? 2 : 1
            #expect(QuotaTranslationURLProtocol.requests.count == requestsPerAttempt * attempts)

            cache.cancelArticleTranslation(articleID: Self.articleID)
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
            await request(cache, blocks: blocks)
            #expect(QuotaTranslationURLProtocol.requests.count == requestsPerAttempt * (attempts + 1))
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == expected)
            cache.clearAccountTranslationRequests()
            #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
        }
    }

    @Test("Monthly causes stay distinct and only the server tier determines plan eligibility")
    func monthlyNoticeUsesServerTierOnly() throws {
        let tiers = ["free", "trial", "plus", "pro", "unknown", ""]
        let reasons = [
            ("TRANSLATION_LIMIT_EXCEEDED", "Monthly translation limit reached", "本月翻译额度已用完"),
            ("MONTHLY_QUOTA_EXCEEDED", "Not enough AI allowance this month", "本月 AI 额度不足")
        ]
        let url = try #require(URL(string: "https://example.invalid/translations/blocks"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 402, httpVersion: nil, headerFields: nil))
        for (reason, english, chinese) in reasons {
            for tier in tiers {
                let tierField = tier.isEmpty ? "" : #","current_tier":"\#(tier)""#
                let payload = #"{"code":"QUOTA_EXCEEDED","reason":"\#(reason)","reset_at":"\#(Self.resetAt.ISO8601Format())"\#(tierField)}"#
                let failure = try #require(ReaderTranslationFailure.from(
                    response: response, data: Data(payload.utf8), now: Self.resetAt.addingTimeInterval(-3600)
                ))
                let notice = ReaderTranslationFailureNotice(
                    failure: failure, isOfflineMode: false, hasPartialTranslation: true, theme: .paper, onAction: { _ in }
                )
                #expect(localized(notice.title, "en") == english)
                #expect(localized(notice.title, "zh-Hans") == chinese)
                guard case .admission(.quotaExceeded(let current, _, _, _, _, _), _) = failure else {
                    Issue.record("Expected an article or monthly AI limit")
                    return
                }
                #expect(current == QuotaEffectiveTier(rawValue: tier))
                #expect(failure.diagnosticReason == reason)
                #expect(notice.pendingDeadline(at: Self.resetAt.addingTimeInterval(-1)) == Self.resetAt)
                #expect(notice.pendingDeadline(at: Self.resetAt) == nil)
                #expect(!notice.showsRetry(at: Self.resetAt.addingTimeInterval(-1)))
                #expect(notice.showsRetry(at: Self.resetAt))
                let plansForFreeLimit = tier == "free" && reason == "TRANSLATION_LIMIT_EXCEEDED"
                #expect(notice.action(at: Self.resetAt.addingTimeInterval(-1)) == (plansForFreeLimit ? .viewPlans(.plus) : nil))
                #expect(notice.action(at: Self.resetAt) == .retry)
            }
        }
    }

    @Test("Only a certified paid requirement names a minimum plan")
    func planRequirementDoesNotGuess() throws {
        let url = try #require(URL(string: "https://example.invalid/translations/blocks"))
        let response = try #require(HTTPURLResponse(url: url, statusCode: 402, httpVersion: nil, headerFields: nil))
        let now = Self.resetAt.addingTimeInterval(-3600)
        for (code, tier, english, chinese, canRecheck) in [
            ("TIER_REQUIRED", "pro", "This translation requires Pro", "本次翻译需开通 Pro", false),
            ("TIER_REQUIRED", "plus", "This translation requires Plus or Pro", "本次翻译需开通 Plus 或 Pro", false),
            ("TIER_REQUIRED", "unknown", "Translation request declined", "翻译请求被拒绝", true),
            ("UNRECOGNIZED", "pro", "Translation request declined", "翻译请求被拒绝", true)
        ] {
            let payload = #"{"code":"\#(code)","current_tier":"free","required_tier":"\#(tier)"}"#
            let failure = try #require(ReaderTranslationFailure.from(response: response, data: Data(payload.utf8), now: now))
            let notice = ReaderTranslationFailureNotice(failure: failure, isOfflineMode: false, theme: .paper, onAction: { _ in })
            #expect(localized(notice.title, "en") == english)
            #expect(localized(notice.title, "zh-Hans") == chinese)
            if canRecheck {
                #expect(failure == .unconfirmedQuota(retryAt: now.addingTimeInterval(60)))
                #expect(notice.action(at: now) == nil)
            } else {
                guard case .admission(.tierRequired(_, let current, _, _), _) = failure else {
                    Issue.record("Expected a confirmed plan requirement")
                    return
                }
                #expect(current == .free)
                let action = try #require(notice.action(at: now))
                #expect(action == .viewPlans(tier == "pro" ? .pro : .plus))
                #expect(localized(action.title, "en") == "View Plans")
                #expect(localized(action.title, "zh-Hans") == "查看方案")
            }
            #expect(!failure.hasConfirmedResetTime)
            #expect(!notice.showsRetry(at: now))
            #expect(notice.showsRetry(at: now.addingTimeInterval(60)) == canRecheck)
        }
    }

    @Test("Account, membership and allowance verification outages stay distinct and do not trigger fallback")
    func verificationFailureCopy() async throws {
        for (code, expected, english, chinese): (String, ReaderTranslationFailure, String, String) in [
            ("account_access_unavailable", .accountVerificationUnavailable,
             "Can’t verify your account", "暂时无法核实账号状态"),
            ("QUOTA_LEDGER_UNAVAILABLE", .quotaVerificationUnavailable,
             "Can’t check your remaining allowance", "暂时无法查询剩余额度"),
            ("MEMBERSHIP_UNAVAILABLE", .admission(.membershipUnavailable(serverMessage: nil), retryAt: nil),
             "Can’t verify your membership", "暂时无法验证会员状态")
        ] {
            QuotaTranslationURLProtocol.prepare(streamStatus: 503, streamBody: #"{"code":"\#(code)"}"#)
            let (cache, fileURL) = makeCache()
            defer { try? FileManager.default.removeItem(at: fileURL) }
            let blocks = makeBlocks(1)
            await request(cache, blocks: blocks)
            await request(cache, blocks: blocks)
            #expect(QuotaTranslationURLProtocol.requests.count == 1)
            let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
            #expect(failure == expected)
            let notice = ReaderTranslationFailureNotice(failure: failure, isOfflineMode: false, theme: .paper, onAction: { _ in })
            #expect(localized(notice.title, "en") == english)
            #expect(localized(notice.title, "zh-Hans") == chinese)
            #expect(notice.showsRetry(at: Date()))
        }
    }

    @Test("A partial 200 result keeps verified text and Retry only requests the missing paragraph",
          arguments: ["error", "done", "eof", "json"])
    func partialResponseKeepsRevealedParagraph(ending: String) async throws {
        let first = #"{"type":"block","locator_id":"admission-block-0","translated_text":"先保留这段"}"#
        let unknown = #"{"type":"block","locator_id":"not-requested","translated_text":"拒绝此段"}"#
        let suffix = switch ending {
        case "error": "data: {\"type\":\"error\",\"message\":\"Upstream interrupted the stream\"}\n\n"
        case "done": "data: {\"type\":\"done\",\"validated_count\":1}\n\n"
        default: ""
        }
        let isJSON = ending == "json"
        QuotaTranslationURLProtocol.prepare(
            streamStatus: isJSON ? 502 : 200,
            streamBody: isJSON ? "" : "data: \(first)\n\ndata: \(first)\n\ndata: \(unknown)\n\n\(suffix)",
            jsonStatus: 200, jsonBody: #"{"blocks":[\#(first),\#(first),\#(unknown)]}"#
        )
        let (cache, fileURL) = makeCache()
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let blocks = makeBlocks(2) + [ContentBlock(
            locatorID: "code-block", position: 2, blockType: "code", plainText: "let example = 1"
        )]
        await request(cache, blocks: blocks)
        #expect(QuotaTranslationURLProtocol.requests.count == (isJSON ? 2 : 1))
        #expect(QuotaTranslationURLProtocol.submissions == Array(
            repeating: ["admission-block-0", "admission-block-1"], count: isJSON ? 2 : 1
        ))
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "先保留这段")
        #expect(cache.committedTranslatedText(for: blocks[1], targetLanguage: .zhHans) == nil)
        let failure = try #require(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans))
        #expect(failure == .unavailable)
        let online = ReaderTranslationFailureNotice(
            failure: failure, isOfflineMode: false, hasPartialTranslation: true, theme: .paper, onAction: { _ in }
        )
        let offline = ReaderTranslationFailureNotice(
            failure: failure, isOfflineMode: true, hasPartialTranslation: true, theme: .paper, onAction: { _ in }
        )
        #expect(localized(online.title, "en") == "Some text is untranslated")
        #expect(localized(online.title, "zh-Hans") == "部分内容未翻译")
        #expect(online.showsRetry(at: Date()))
        #expect(localized(offline.title, "en") == "You’re offline")
        #expect(localized(offline.title, "zh-Hans") == "当前离线")
        #expect(offline.action(at: Date()) == nil)
        #expect(!offline.showsRetry(at: Date()))

        QuotaTranslationURLProtocol.prepare(
            streamStatus: 200, streamBody: """
            data: {"type":"block","locator_id":"admission-block-1","translated_text":"补完第二段"}

            data: {"type":"done"}


            """
        )
        await request(cache, blocks: blocks, userInitiated: true)
        #expect(QuotaTranslationURLProtocol.requests.count == 1)
        #expect(QuotaTranslationURLProtocol.submissions == [["admission-block-1"]])
        #expect(cache.committedTranslatedText(for: blocks[0], targetLanguage: .zhHans) == "先保留这段")
        #expect(cache.committedTranslatedText(for: blocks[1], targetLanguage: .zhHans) == "补完第二段")
        #expect(cache.failure(articleID: Self.articleID, targetLanguage: .zhHans) == nil)
    }

    private func localized(_ resource: LocalizedStringResource, _ locale: String) -> String {
        var resource = resource
        resource.locale = Locale(identifier: locale)
        return String(localized: resource)
    }

    @Test("Translation notices only offer actions that can help with the reported failure")
    func translationNoticeActions() throws {
        let now = Self.resetAt.addingTimeInterval(-60)
        let cases: [(ReaderTranslationFailure, String, String, ReaderTranslationFailureNotice.Action?)] = [
            (.admission(.quotaExceeded(
                currentTier: .free, recommendedUpgradeTier: .plus, resetAt: Self.resetAt,
                retryAfterSeconds: 60, code: "DAILY_QUOTA_EXCEEDED", serverMessage: nil
            ), retryAt: Self.resetAt), "Not enough AI allowance today",
             "今日 AI 额度不足", nil),
            (.admission(.rateLimited(
                retryAfterSeconds: 60, code: "RATE_LIMIT_EXCEEDED", serverMessage: nil
            ), retryAt: Self.resetAt), "Too many translation requests", "翻译请求过于频繁", nil),
            (.admission(.tierRequired(
                requiredTier: .plus, currentTier: nil, code: "TIER_REQUIRED", serverMessage: nil
            ), retryAt: nil), "This translation requires Plus or Pro",
             "本次翻译需开通 Plus 或 Pro", .viewPlans(.plus)),
            (.signInCompleted, "Signed in", "已登录", .retry),
            (.planChanged, "Your plan changed", "会员方案已变更", .retry),
            (.connectionInterrupted, "Can’t reach ReaderPod",
             "暂时无法连接 ReaderPod", .retry),
            (.unavailable, "Translation unavailable", "翻译暂不可用", .retry)
        ]
        for (failure, english, chinese, action) in cases {
            let notice = ReaderTranslationFailureNotice(failure: failure, isOfflineMode: false, theme: .paper, onAction: { _ in })
            #expect(localized(notice.title, "en") == english)
            #expect(localized(notice.title, "zh-Hans") == chinese)
            #expect(notice.action(at: now) == action)
            #expect(notice.pendingDeadline(at: now) == failure.retryAt)
            if failure.retryAt != nil {
                #expect(notice.action(at: Self.resetAt) == .retry)
                #expect(notice.pendingDeadline(at: Self.resetAt) == nil)
            }
            let offline = ReaderTranslationFailureNotice(failure: failure, isOfflineMode: true, theme: .paper, onAction: { _ in })
            #expect(offline.action(at: now) == nil)
            #expect(offline.action(at: Self.resetAt) == nil)
            #expect(offline.pendingDeadline(at: now) == (failure.hasConfirmedResetTime ? Self.resetAt : nil))
        }
    }

    @Test("Monthly, daily, burst, membership and transient notices render at Accessibility 3 in both launch languages")
    func refusalNoticeRendersWithLargeText() throws {
        // The failed hosted image showed 15:07:18, including seconds. The image was
        // captured near 15:06:17.797 UTC; preserve that fractional retry shape.
        let renderNow = Date(timeIntervalSince1970: 1_798_815_977.25)
        let monthlyReset = renderNow.addingTimeInterval(30 * 86_400)
        let monthly = EdgeQuotaError.quotaExceeded(
            currentTier: .pro, recommendedUpgradeTier: nil, resetAt: monthlyReset,
            retryAfterSeconds: nil, code: "TRANSLATION_LIMIT_EXCEEDED", serverMessage: nil
        )
        let freeMonthly = EdgeQuotaError.quotaExceeded(
            currentTier: .free, recommendedUpgradeTier: .plus, resetAt: monthlyReset,
            retryAfterSeconds: nil, code: "TRANSLATION_LIMIT_EXCEEDED", serverMessage: nil
        )
        let dailyReset = renderNow.addingTimeInterval(86_400)
        let daily = EdgeQuotaError.quotaExceeded(
            currentTier: .free, recommendedUpgradeTier: .plus, resetAt: dailyReset,
            retryAfterSeconds: 86_400, code: "DAILY_QUOTA_EXCEEDED", serverMessage: nil
        )
        let burst = EdgeQuotaError.rateLimited(
            retryAfterSeconds: 60, code: "RATE_LIMIT_EXCEEDED", serverMessage: nil
        )
        let burstDeadline = renderNow.addingTimeInterval(60)
        let burstFailure = ReaderTranslationFailure.admission(burst, retryAt: burstDeadline)
        let required = EdgeQuotaError.tierRequired(
            requiredTier: .plus, currentTier: .free, code: "TIER_REQUIRED", serverMessage: nil
        )
        let cases: [(String, ReaderTranslationFailure)] = [
            ("Translation limit", .admission(monthly, retryAt: monthlyReset)),
            ("Daily allowance", .admission(daily, retryAt: dailyReset)),
            ("Burst rate limit", burstFailure),
            ("Membership required", .admission(required, retryAt: nil)),
            ("Membership check unavailable", .admission(.membershipUnavailable(serverMessage: nil), retryAt: nil)),
            ("Temporary outage", .unavailable)
        ]
        let alternateTimes: [(String, Date)] = [
            ("Burst rate limit previous second", renderNow.addingTimeInterval(-1)),
            ("Burst rate limit next second", renderNow.addingTimeInterval(1)),
            ("Burst rate limit minute boundary", Date(timeIntervalSince1970: 1_798_815_960))
        ]
        for locale in ["en", "zh-Hans"] {
            // The reported 300 pt notice included partial text, a confirmed reset and a plans button.
            // Allow the reason and button to wrap, but catch a return to the 497/703 pt stack at AX3.
            let free = ReaderTranslationFailure.admission(freeMonthly, retryAt: monthlyReset)
            let label = "Free article limit with plans"
            try checkTranslationNotice(free, label: label, locale: locale, now: renderNow, maxHeight: 260)
            try checkTranslationNotice(free, label: label, locale: locale, now: renderNow, size: .large, maxHeight: 132)
            for (label, failure) in cases {
                try checkTranslationNotice(failure, label: label, locale: locale, now: renderNow)
            }
            for (label, now) in alternateTimes {
                let failure = ReaderTranslationFailure.admission(burst, retryAt: now.addingTimeInterval(60))
                try checkTranslationNotice(failure, label: label, locale: locale, now: now)
            }
            // Keep the Retry transition at the exact real deadline, not a replacement fixture.
            let notice = ReaderTranslationFailureNotice(
                failure: burstFailure, isOfflineMode: false, hasPartialTranslation: true,
                theme: .paper, currentTime: { renderNow }, onAction: { _ in }
            )
            #expect(notice.pendingDeadline(at: renderNow) == burstDeadline)
            #expect(notice.action(at: renderNow) == nil)
            #expect(notice.pendingDeadline(at: burstDeadline) == nil)
            #expect(notice.action(at: burstDeadline) == .retry)
            try checkTranslationNotice(burstFailure, label: "Burst rate limit after deadline", locale: locale, now: burstDeadline)
        }
    }

    private func checkTranslationNotice(
        _ failure: ReaderTranslationFailure, label: String, locale: String, now: Date,
        size: DynamicTypeSize = .accessibility3, maxHeight: CGFloat? = nil
    ) throws {
        let timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let renderLocale = Locale(identifier: locale)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = renderLocale
        let notice = ReaderTranslationFailureNotice(
            failure: failure, isOfflineMode: false, hasPartialTranslation: failure != .unavailable,
            theme: .paper, currentTime: { now }, onAction: { _ in }
        )
        .environment(\.locale, renderLocale)
        .environment(\.calendar, calendar)
        .environment(\.timeZone, timeZone)
        .environment(\.layoutDirection, .leftToRight)
        .environment(\.dynamicTypeSize, size)
        let width: CGFloat = 300
        let sizeName = size == .accessibility3 ? "AX3" : "Default"
        let caseName = "\(label) – \(locale) – \(sizeName)"
        let renderer = ImageRenderer(content: notice.frame(width: width))
        let image = try #require(renderer.uiImage, "\(caseName): image rendering failed")
        #expect(image.size.width == width, "\(caseName): rendered width \(image.size.width) pt")
        #expect(image.size.height > 0, "\(caseName): rendered height \(image.size.height) pt")
        if let maxHeight {
            #expect(image.size.height <= maxHeight, "\(caseName): rendered height \(image.size.height) pt, maximum \(maxHeight) pt")
        }

        // ImageRenderer and UIHostingConfiguration can wrap the same localized Text
        // differently. Keep the standalone image/cap evidence and an independent native
        // reference cell with the Reader's same vertical safe-area contract.
        Attachment.record(image, named: caseName)
        let configuration = UIHostingConfiguration { notice }.margins(.all, 0).background(.clear)
        let referenceCell = ReaderHostedSwiftUICell(frame: CGRect(x: 0, y: 0, width: width, height: 88))
        referenceCell.contentConfiguration = configuration
        // Use a separate actual hosting cell and the same estimate passed by its collection layout.
        let cell = ReaderHostedSwiftUICell(frame: CGRect(x: 0, y: 0, width: width, height: 88))
        cell.contentConfiguration = configuration
        cell.layoutIfNeeded()
        let estimate = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        estimate.size = CGSize(width: width, height: 88)
        let fitted = cell.preferredLayoutAttributesFitting(estimate)
        try checkNativeTranslationNoticeCell(
            cell, referenceCell: referenceCell, estimate: estimate, fitted: fitted,
            maxHeight: maxHeight, caseName: caseName, captureReference: label.hasPrefix("Burst rate limit")
        )
    }

    private func checkNativeTranslationNoticeCell(
        _ cell: ReaderHostedSwiftUICell, referenceCell: ReaderHostedSwiftUICell, estimate: UICollectionViewLayoutAttributes,
        fitted: UICollectionViewLayoutAttributes, maxHeight: CGFloat?, caseName: String, captureReference: Bool
    ) throws {
        let previousKeyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.compactMap(\.keyWindow).first
        let width = estimate.size.width
        let estimateFrame = CGRect(origin: .zero, size: estimate.size)
        // The reference has room to measure its own ideal native size, independent of either renderer's result.
        let windowFrame = CGRect(x: 0, y: 0, width: width, height: 600)
        let host = UIViewController()
        let window = UIWindow(frame: windowFrame)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            referenceCell.removeFromSuperview()
            cell.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        host.view.frame = windowFrame
        host.view.addSubview(referenceCell)
        referenceCell.frame = estimateFrame
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        referenceCell.setNeedsLayout()
        referenceCell.layoutIfNeeded()
        #expect(referenceCell.window === window, "\(caseName): independent native reference must be attached")
        #expect(referenceCell.safeAreaInsets.top == 0 && referenceCell.safeAreaInsets.bottom == 0,
                "\(caseName): native reference must match the Reader cell's vertical safe area")
        #expect(referenceCell.contentView.bounds.width == width, "\(caseName): native reference viewport width \(referenceCell.contentView.bounds.width) pt")
        // Measure the independent content view directly, not the production cell's preferred fitting override.
        let ideal = referenceCell.contentView.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        )
        try #require(ideal.height.isFinite && ideal.height > 0, "\(caseName): invalid native reference height \(ideal.height) pt")
        let referenceHeight = ceil(ideal.height)
        referenceCell.frame.size = CGSize(width: width, height: referenceHeight)
        referenceCell.setNeedsLayout()
        referenceCell.layoutIfNeeded()
        #expect(referenceCell.contentView.bounds.width == width, "\(caseName): laid-out native reference width \(referenceCell.contentView.bounds.width) pt")
        #expect(referenceCell.contentView.bounds.height >= referenceHeight - 1,
                "\(caseName): native reference viewport \(referenceCell.contentView.bounds.height) pt, ideal \(referenceHeight) pt")
        if captureReference {
            try captureTranslationNoticeView(referenceCell, caseName: "\(caseName) – Native reference (\(referenceHeight) pt)")
        }
        referenceCell.removeFromSuperview()

        // Attach the actual cell at the original estimate, never at the detached or reference answer.
        host.view.addSubview(cell)
        cell.frame = estimateFrame
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        #expect(cell.window === window, "\(caseName): real hosting cell must be attached")
        #expect(cell.safeAreaInsets.top == 0 && cell.safeAreaInsets.bottom == 0,
                "\(caseName): tested cell must match the Reader vertical safe area")
        let attached = cell.preferredLayoutAttributesFitting(estimate)
        let measurements = "\(caseName): attached \(attached.size.height) pt, detached \(fitted.size.height) pt, native reference \(referenceHeight) pt"
        #expect(fitted.size.width == width, "\(caseName): detached width \(fitted.size.width) pt")
        #expect(attached.size.width == width, "\(caseName): attached width \(attached.size.width) pt")
        try #require(fitted.size.height.isFinite && fitted.size.height > 0, "\(measurements): invalid detached height")
        try #require(attached.size.height.isFinite && attached.size.height > 0, "\(measurements): invalid attached height")
        // Preserve the original one-point tolerance for equivalent native renderers, not a heterogeneous image oracle.
        #expect(abs(fitted.size.height - referenceHeight) <= 1, "\(measurements)")
        #expect(abs(attached.size.height - referenceHeight) <= 1, "\(measurements)")
        #expect(abs(attached.size.height - fitted.size.height) <= 1, "\(measurements)")
        if let maxHeight {
            #expect(referenceHeight <= maxHeight, "\(measurements): maximum \(maxHeight) pt")
            #expect(fitted.size.height <= maxHeight, "\(measurements): maximum \(maxHeight) pt")
            #expect(attached.size.height <= maxHeight, "\(measurements): maximum \(maxHeight) pt")
        }
        cell.frame.size = attached.size
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        #expect(cell.contentView.bounds.width == width, "\(caseName): laid-out content width \(cell.contentView.bounds.width) pt")
        #expect(cell.contentView.bounds.height >= referenceHeight - 1, "\(measurements): content viewport \(cell.contentView.bounds.height) pt")
        try captureTranslationNoticeView(cell, caseName: "\(caseName) – Hosted cell (\(attached.size.height) pt; detached \(fitted.size.height), reference \(referenceHeight))")
    }

    private func captureTranslationNoticeView(_ view: UIView, caseName: String) throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        var didDraw = false
        let hostedImage = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { _ in
            didDraw = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        #expect(didDraw, "\(caseName): actual attached UIKit hierarchy must render")
        Attachment.record(hostedImage, named: caseName)
        // Exclude the warning icon and card edges: a blank host previously produced an all-black PNG.
        let raster = try #require(hostedImage.cgImage)
        let stride = raster.width * 4
        var pixels = [UInt8](repeating: 0, count: stride * raster.height)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: raster.width, height: raster.height,
                bitsPerComponent: 8, bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(raster, in: CGRect(x: 0, y: 0, width: raster.width, height: raster.height))
        }
        var darkest = 255
        var lightest = 0
        for y in 12..<max(12, raster.height - 12) {
            for x in (raster.width / 4)..<max(raster.width / 4, raster.width - 12) {
                let offset = y * stride + x * 4
                let brightness = (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
                darkest = min(darkest, brightness)
                lightest = max(lightest, brightness)
            }
        }
        #expect(lightest - darkest > 24, "\(caseName): actual hosted text region must not be blank")
    }

    private static func quotaPayload(reason: String, code: String = "QUOTA_EXCEEDED") -> String {
        """
        {"code":"\(code)","reason":"\(reason)","current_tier":"plus","reset_at":"\(resetAt.ISO8601Format())"}
        """
    }

    private func makeCache(
        firstBlockStallTimeout: Duration = .seconds(15), now: @escaping @Sendable () -> Date = { Date() },
        receivedHeaders: SignalLatch? = nil, jsonTransport: (any HTTPTransport)? = nil,
        sleeper: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in }
    ) -> (LiveTranslationCache, URL) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuotaTranslationURLProtocol.self]
        let session = URLSession(configuration: config)
        let client = ResilientHTTPClient(
            transport: jsonTransport ?? session, streamingSession: session, sleeper: sleeper
        )
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("translation-admission-\(UUID().uuidString).json")
        return (LiveTranslationCache(
            cacheFileURL: fileURL, migrateLegacyUserDefaults: false,
            networkTransport: FixtureTranslationTransport(client: client, now: now, receivedHeaders: receivedHeaders),
            firstBlockStallTimeout: firstBlockStallTimeout,
            quotaNow: now
        ), fileURL)
    }

    private func makeBlocks(_ count: Int) -> [ContentBlock] {
        (0..<count).map {
            ContentBlock(
                locatorID: "admission-block-\($0)", position: $0, blockType: "paragraph",
                plainText: "This is a synthetic example of a reasonably long English sentence. "
                    + String(repeating: "Translation is only needed for new paragraphs. ", count: 3)
            )
        }
    }

    private func request(
        _ cache: LiveTranslationCache, articleID: String = Self.articleID, blocks: [ContentBlock],
        priority: String? = nil, userInitiated: Bool = false
    ) async {
        await cache.requestArticleTranslation(
            articleID: articleID, blocks: blocks, targetLanguage: .zhHans, articleTitle: "",
            priorityLocatorID: priority, sourceLanguage: "en", userInitiatedRetry: userInitiated
        )
    }
}

private struct BackoffTranslationTransport: HTTPTransport {
    let timeout: Bool
    let denial: Data
    var status = 402
    let sleeping = CancellationSafeGate()
    let requests = OSAllocatedUnfairLock(initialState: 0)

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let attempt = requests.withLock { count in
            count += 1
            return count
        }
        if attempt == 2 {
            try await sleeping.wait()
        } else if timeout {
            throw URLError(.timedOut)
        }
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(
            url: url, statusCode: attempt == 2 ? status : 502, httpVersion: nil, headerFields: nil
        ))
        return (attempt == 2 ? denial : Data(), response)
    }
}

private struct FixtureTranslationTransport: LiveTranslationCache.NetworkTransport {
    let client: ResilientHTTPClient
    let now: @Sendable () -> Date
    let receivedHeaders: SignalLatch?

    func streamSSE(
        for request: URLRequest,
        onHeaders: @Sendable (URLResponse) async -> Void,
        onResponse: @Sendable (URLResponse) async throws -> Bool,
        onEvent: @Sendable (SSEEvent) async throws -> Bool
    ) async throws {
        QuotaTranslationURLProtocol.recordSubmission(request)
        try await LiveTranslationCache.DefaultNetworkTransport(client: client, now: now)
            .streamSSE(for: request, onHeaders: { response in
                await onHeaders(response)
                await receivedHeaders?.signal()
            }, onResponse: onResponse, onEvent: onEvent)
    }

    func fetchData(
        for request: URLRequest, shouldRetry: @escaping @Sendable () async -> Bool
    ) async throws -> (Data, URLResponse) {
        QuotaTranslationURLProtocol.recordSubmission(request)
        return try await LiveTranslationCache.DefaultNetworkTransport(client: client, now: now)
            .fetchData(for: request, shouldRetry: shouldRetry)
    }

    func bearerToken() async -> String? { nil }
}

private final class QuotaTranslationURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Scenario: Sendable {
        let streamStatus: Int
        let streamBody: String
        let jsonStatus: Int
        let jsonBody: String
        let retryAfter: String?
        let stallStreamBody: Bool
        let verificationHeader: String?
        var requests: [String] = []
        var submissions: [[String]] = []
    }

    private static let scenario = OSAllocatedUnfairLock<Scenario?>(initialState: nil)

    static var requests: [String] { scenario.withLock { $0?.requests ?? [] } }
    static var submissions: [[String]] { scenario.withLock { $0?.submissions ?? [] } }

    static func recordSubmission(_ request: URLRequest) {
        guard let data = request.httpBody,
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let blocks = payload["blocks"] as? [[String: Any]] else { return }
        let locatorIDs = blocks.compactMap { $0["locator_id"] as? String }
        scenario.withLock { $0?.submissions.append(locatorIDs) }
    }

    static func prepare(
        streamStatus: Int, streamBody: String = "", jsonStatus: Int = 500, jsonBody: String = "",
        retryAfter: String? = nil, stallStreamBody: Bool = false, verificationHeader: String? = nil
    ) {
        scenario.withLock {
            $0 = Scenario(
                streamStatus: streamStatus, streamBody: streamBody, jsonStatus: jsonStatus,
                jsonBody: jsonBody, retryAfter: retryAfter, stallStreamBody: stallStreamBody,
                verificationHeader: verificationHeader
            )
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "POST",
              url.path.hasSuffix("/translations/blocks") || url.path.hasSuffix("/translations/blocks/stream"),
              let fixture = Self.scenario.withLock({ state -> Scenario? in
                  state?.requests.append(url.path)
                  return state
              }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let stream = url.path.hasSuffix("/stream")
        let data = Data((stream ? fixture.streamBody : fixture.jsonBody).utf8)
        var headers = ["Content-Type": "application/json", "Content-Length": String(data.count)]
        headers["Retry-After"] = fixture.retryAfter
        headers["X-ReaderPod-Error-Code"] = fixture.verificationHeader
        guard let response = HTTPURLResponse(
            url: url, statusCode: stream ? fixture.streamStatus : fixture.jsonStatus,
            httpVersion: "HTTP/1.1", headerFields: headers
        ) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if stream && fixture.stallStreamBody {
            client?.urlProtocol(self, didLoad: Data(data.prefix(1)))
            return
        }
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif

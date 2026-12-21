import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - Per-Article Translation Continuity & Fixed-Point Centered Scroll Anchoring

extension ArticleReaderView {
    struct FrameZeroLanguageState {
        let mode: ReaderLanguageMode
        let disabledByUser: Bool
        let approvedTargetLanguage: SupportedLanguage?
        let detectedLanguage: ArticleLanguageCode
    }

    struct FrameZeroRestoreState {
        let savedLocatorID: String?
        let savedIndex: Int?
        let savedRatio: Double
    }

    static func computeDisplayBlocks(for item: LibraryItemViewModel) -> [ContentBlock] {
        var enriched = ArticleEditorialMetadata.enrichedBlocks(for: item)
            .filter { !$0.plainText.hasPrefix("Queued for extraction") }
        if let first = enriched.first,
           first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(item.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            enriched.removeFirst()
        }
        if let heroVideoID = ArticleHeroVideoDescriptor.resolve(for: item)?.locatorID {
            enriched.removeAll { $0.locatorID == heroVideoID }
        }
        if let heroURL = ArticleEditorialMetadata.heroBannerURL(for: item)?.absoluteString,
           let dupIndex = enriched.firstIndex(where: { $0.blockType == "image" && $0.mediaRef == heroURL }) {
            enriched.remove(at: dupIndex)
        }
        return enriched
    }

    static func isPlaceholderOnlyBlocks(
        for item: LibraryItemViewModel,
        blocks: [ContentBlock]
    ) -> Bool {
        let hasQueued = item.importStatus == "queued"
            || item.blocks.contains { $0.plainText.hasPrefix("Queued for extraction") }
        let hasFailed = item.importStatus == "failed"
            || item.blocks.contains { $0.plainText.hasPrefix("Extraction failed") }
        return hasQueued || hasFailed || (blocks.count == 1 && blocks.first?.locatorID == "blk_0001_summary")
    }

    static func canRunFullArticleFeatures(
        for item: LibraryItemViewModel,
        blocks: [ContentBlock]
    ) -> Bool {
        guard item.accessState != .paywallPreview,
              item.accessState != .fetchFailed,
              item.accessState != .unsupportedFormat else {
            return false
        }
        return blocks.contains {
            !["image", "cover", "video", "divider"].contains($0.blockType)
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }
    }

    static func resolveAwaitingExtraction(
        for item: LibraryItemViewModel,
        blocks: [ContentBlock],
        isExtractingContent: Bool,
        hasCompletedExtractionCheck: Bool
    ) -> Bool {
        let previewTextCount = blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }.count
        let effectiveCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: blocks,
            savedVia: item.savedVia.rawValue
        )
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: item.accessState,
            bodyCompleteness: effectiveCompleteness,
            importStatus: item.importStatus,
            proseBlockCount: previewTextCount,
            isTranscriptOrMedia: item.isTranscriptItem
        )
        return openAction == .showSkeletonAndFetchFull && (isExtractingContent || !hasCompletedExtractionCheck)
    }

    static func resolveFrameZeroLanguageState(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        explicitInitialMode: ReaderLanguageMode,
        displayBlocks precomputedBlocks: [ContentBlock]? = nil
    ) -> FrameZeroLanguageState {
        let resolvedItem = store.resolvedLibraryItem(for: item)
        let blocks = precomputedBlocks ?? computeDisplayBlocks(for: resolvedItem)
        let detected = blocks.isEmpty
            ? "en"
            : LanguagePreferences.detectArticleLanguage(title: resolvedItem.title, blocks: blocks)
        if explicitInitialMode != .original {
            return FrameZeroLanguageState(
                mode: explicitInitialMode,
                disabledByUser: false,
                approvedTargetLanguage: nil,
                detectedLanguage: detected
            )
        }
        let targetLang = store.languagePreferences.preferredReadLanguage
        let saved = store.savedReadingState(for: resolvedItem)
        let savedMode = ReaderTranslationPolicy.decodePersistedMode(saved?.languageMode)
        if savedMode == .original {
            return FrameZeroLanguageState(
                mode: .original,
                disabledByUser: true,
                approvedTargetLanguage: nil,
                detectedLanguage: detected
            )
        }
        let needsTranslation = blocks.isEmpty
            ? true
            : LanguagePreferences.needsTranslation(from: detected, to: targetLang)
        guard needsTranslation else {
            return FrameZeroLanguageState(
                mode: .original,
                disabledByUser: false,
                approvedTargetLanguage: nil,
                detectedLanguage: detected
            )
        }
        if let savedMode {
            let matchesTarget = saved?.targetLanguage == nil || saved?.targetLanguage == targetLang.rawValue
            if matchesTarget {
                return FrameZeroLanguageState(
                    mode: savedMode,
                    disabledByUser: false,
                    approvedTargetLanguage: targetLang,
                    detectedLanguage: detected
                )
            }
            let hasCompleteCache = !blocks.isEmpty && ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: resolvedItem.articleID,
                title: resolvedItem.title,
                blocks: blocks,
                targetLanguage: targetLang
            )
            return FrameZeroLanguageState(
                mode: hasCompleteCache ? savedMode : .original,
                disabledByUser: false,
                approvedTargetLanguage: nil,
                detectedLanguage: detected
            )
        }

        // No explicit per-article preference yet: resolve global/per-language Auto-Translate on Frame 0
        // so `onAppear` does NOT trigger a Frame-0 `.original -> .bilingual` layout explosion.
        let placeholderOnly = isPlaceholderOnlyBlocks(for: resolvedItem, blocks: blocks)
        guard !blocks.isEmpty, !placeholderOnly else {
            return FrameZeroLanguageState(
                mode: .original,
                disabledByUser: false,
                approvedTargetLanguage: nil,
                detectedLanguage: detected
            )
        }
        let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: detected,
            targetLanguage: targetLang,
            globalAutoTranslate: store.languagePreferences.autoTranslateArticles,
            currentMode: .original,
            hasUserDisabledTranslation: false,
            canRunFullArticleFeatures: canRunFullArticleFeatures(for: resolvedItem, blocks: blocks),
            hasPlaceholderOnlyBlocks: false,
            savedArticleLanguageMode: nil,
            savedArticleTargetLanguage: nil,
            hasCompleteCachedTranslation: false
        )
        return FrameZeroLanguageState(
            mode: decision.displayMode,
            disabledByUser: false,
            approvedTargetLanguage: decision.authorizesTranslationGeneration ? targetLang : nil,
            detectedLanguage: detected
        )
    }

    static func resolveFrameZeroRestoreState(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        blocks: [ContentBlock],
        isAwaitingExtraction: Bool
    ) -> FrameZeroRestoreState {
        guard !isAwaitingExtraction,
              !blocks.isEmpty,
              !isPlaceholderOnlyBlocks(for: item, blocks: blocks) else {
            return FrameZeroRestoreState(savedLocatorID: nil, savedIndex: nil, savedRatio: 0)
        }
        let savedRecord = store.savedReadingState(for: item)
        let savedLocator = item.progressLocatorID ?? savedRecord?.progressLocatorID
        let savedRatio = max(item.progressRatio, savedRecord?.progressRatio ?? 0)
        guard let savedLocator,
              let savedIdx = blocks.firstIndex(where: { $0.locatorID == savedLocator }),
              ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(
                  locatorIndex: savedIdx,
                  totalBlockCount: blocks.count,
                  progressRatio: savedRatio
              ) else {
            return FrameZeroRestoreState(savedLocatorID: nil, savedIndex: nil, savedRatio: savedRatio)
        }
        return FrameZeroRestoreState(savedLocatorID: savedLocator, savedIndex: savedIdx, savedRatio: savedRatio)
    }

    static func premeasureFrameZeroPrefix(
        item: LibraryItemViewModel,
        blocks: [ContentBlock],
        prefixEndExclusive: Int,
        appearance: ReaderAppearanceSettings,
        languageMode: ReaderLanguageMode,
        targetLanguage: SupportedLanguage,
        detectedLanguage: ArticleLanguageCode,
        containerWidth: CGFloat = 0
    ) {
        guard prefixEndExclusive > 0, !blocks.isEmpty else { return }
        let contentWidth = ReaderBlockHeightEngine.columnWidth(
            forContainerWidth: containerWidth,
            marginWidth: appearance.marginWidth
        )
        let stackBase = CGFloat(ReaderTypographyMetrics.listItemSpacing(fontSize: appearance.fontSize))
        let isCJK = (languageMode != .original && ReaderTypographyMetrics.isCJKLanguageCode(targetLanguage.rawValue))
            || ReaderTypographyMetrics.isCJKLanguageCode(detectedLanguage)
        let spacingByID = ReaderTypographyMetrics.blockSpacingMap(
            blocks: blocks.map { ($0.locatorID, $0.blockType) },
            fontSize: appearance.fontSize,
            userLineSpacing: appearance.lineSpacing,
            isCJKDominant: isCJK,
            isBilingual: languageMode == .bilingual,
            stackBaseSpacing: Double(stackBase)
        )
        let articleKey = item.articleID.isEmpty ? item.id : item.articleID
        let effectiveScheme: ColorScheme = appearance.theme.isDarkSwatch ? .dark : .light
        ReaderBlockHeightEngine.shared.premeasurePrefix(
            articleID: articleKey,
            blocks: blocks,
            prefixEndExclusive: prefixEndExclusive,
            contentWidth: contentWidth,
            appearance: appearance,
            languageMode: languageMode,
            targetLanguage: targetLanguage,
            systemColorScheme: effectiveScheme,
            spacingByID: spacingByID,
            imageHeightProvider: Self.cachedImageHeightProvider
        )
    }

    static var cachedImageHeightProvider: (URL, CGFloat, CGFloat) -> CGFloat? {
        { url, contentWidth, maxHeight in
            ImageAspectRatioCache.shared.fittedHeight(
                for: url,
                contentWidth: contentWidth,
                maxHeight: maxHeight
            )
        }
    }

    func activeContentColumnWidth() -> CGFloat {
        ReaderBlockHeightEngine.columnWidth(
            forContainerWidth: scrollPositionBox.containerWidth,
            marginWidth: store.appearance.marginWidth
        )
    }

    func activeHeightSnapshotKey(for currentItem: LibraryItemViewModel) -> ReaderBlockHeightEngine.SnapshotKey {
        let articleKey = currentItem.articleID.isEmpty ? currentItem.id : currentItem.articleID
        return ReaderBlockHeightEngine.makeSnapshotKey(
            articleID: articleKey,
            contentWidth: activeContentColumnWidth(),
            appearance: store.appearance,
            languageMode: languageMode,
            targetLanguage: targetLanguage
        )
    }

    func premeasurePrefixForAnchor(
        blocks: [ContentBlock],
        anchorIndex: Int,
        currentItem: LibraryItemViewModel? = nil
    ) {
        let item = currentItem ?? liveItem
        let prefixEnd = min(blocks.count, max(anchorIndex + 10, 0))
        Self.premeasureFrameZeroPrefix(
            item: item,
            blocks: blocks,
            prefixEndExclusive: prefixEnd,
            appearance: store.appearance,
            languageMode: languageMode,
            targetLanguage: targetLanguage,
            detectedLanguage: detectedArticleLanguage,
            containerWidth: scrollPositionBox.containerWidth
        )
    }

    func updateMaterializedWindowIfNeeded(blocks: [ContentBlock]) {
        guard blocks.count > 13,
              let anchorID = scrollMetrics.centeredLocatorID ?? scrollMetrics.firstVisibleLocatorID,
              let idx = blocks.firstIndex(where: { $0.locatorID == anchorID }),
              abs(idx - materializedWindowCenter) >= 3 else {
            return
        }
        premeasurePrefixForAnchor(blocks: blocks, anchorIndex: idx)
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            materializedWindowCenter = idx
        }
    }

    /// Switches `languageMode` without a competing height animation while locking the reader's
    /// centered paragraph anchor and persisting the user's choice for this article.
    func applyUserLanguageModeSelection(
        _ nextMode: ReaderLanguageMode,
        targetLanguageOverride: SupportedLanguage? = nil,
        authorizeGeneration: Bool
    ) {
        let effectiveTarget = targetLanguageOverride ?? targetLanguage
        let now = ProcessInfo.processInfo.systemUptime
        let blocks = displayBlocks
        if scrollMetrics.scrollOffsetY >= 48,
           let anchor = scrollMetrics.currentReadingAnchorLocatorID(now: now) {
            scrollMetrics.anchorCoordinator.beginLock(
                anchorLocatorID: anchor,
                reason: .languageModeSwitch,
                now: now
            )
            if let anchorIdx = blocks.firstIndex(where: { $0.locatorID == anchor }) {
                Self.premeasureFrameZeroPrefix(
                    item: liveItem,
                    blocks: blocks,
                    prefixEndExclusive: min(blocks.count, anchorIdx + 10),
                    appearance: store.appearance,
                    languageMode: nextMode,
                    targetLanguage: effectiveTarget,
                    detectedLanguage: detectedArticleLanguage,
                    containerWidth: scrollPositionBox.containerWidth
                )
            }
        } else {
            Self.premeasureFrameZeroPrefix(
                item: liveItem,
                blocks: blocks,
                prefixEndExclusive: min(blocks.count, materializedWindowCenter + 10),
                appearance: store.appearance,
                languageMode: nextMode,
                targetLanguage: effectiveTarget,
                detectedLanguage: detectedArticleLanguage,
                containerWidth: scrollPositionBox.containerWidth
            )
        }

        if nextMode == .original {
            hasUserDisabledTranslation = true
            translationGenerationApprovedTargetLanguage = nil
            LiveTranslationCache.shared.cancelArticleTranslation(
                articleID: liveItem.articleID,
                targetLanguage: effectiveTarget
            )
        } else {
            hasUserDisabledTranslation = false
            if authorizeGeneration {
                translationGenerationApprovedTargetLanguage = effectiveTarget
            }
        }

        store.saveArticleLanguageMode(nextMode, targetLanguage: effectiveTarget, for: liveItem)

        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            languageMode = nextMode
        }
    }

    /// Performs a single deterministic non-animated scroll settle to the centered anchor (`anchor: .center`),
    /// cancelling immediately if the user touches or scrolls the screen (zero `90ms` sleep race).
    func scheduleAnchorSettle(
        proxy: ScrollViewProxy,
        anchorID: String,
        reason: ReaderAnchorLockReason
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        if scrollMetrics.anchorCoordinator.lockedAnchorLocatorID != anchorID
            || !scrollMetrics.anchorCoordinator.isLocked(now: now) {
            scrollMetrics.anchorCoordinator.beginLock(
                anchorLocatorID: anchorID,
                reason: reason,
                now: now
            )
        }

        scrollMetrics.centeredLocatorID = anchorID
        scrollMetrics.activeLocatorID = anchorID

        scrollMetrics.anchorSettleTask?.cancel()
        scrollMetrics.anchorSettleTask = Task { @MainActor in
            // Single yield for immediate SwiftUI layout commit — no delayed sleep second-hop
            // that could ever race a user's first swipe.
            await Task.yield()
            guard !Task.isCancelled, !scrollMetrics.isDraggingScroll, !scrollMetrics.isScrolling else { return }
            if let lockedID = scrollMetrics.anchorCoordinator.lockedAnchorLocatorID,
               scrollMetrics.anchorCoordinator.isLocked(now: ProcessInfo.processInfo.systemUptime) {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { proxy.scrollTo(lockedID, anchor: .center) }
            }
        }
    }

    /// Restores persisted semantic reading position (`progressLocatorID` from library item or GRDB
    /// per-article reading state) once when opening an article or after async extraction completes.
    func restoreSavedReadingPositionIfNeeded(
        proxy: ScrollViewProxy,
        blocks precomputedBlocks: [ContentBlock]? = nil,
        isAwaitingExtraction: Bool = false
    ) {
        guard !hasRestoredSavedPosition, !isAwaitingExtraction, store.pendingJumpLocatorID == nil else { return }
        if isAudioActiveOnThisArticle, let activeID = activeAudioLocatorID {
            hasRestoredSavedPosition = true
            scrollMetrics.activeLocatorID = activeID
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { proxy.scrollTo(activeID, anchor: .center) }
            return
        }
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? displayBlocks
        guard !blocks.isEmpty, !Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks) else { return }
        hasRestoredSavedPosition = true
        let restore = Self.resolveFrameZeroRestoreState(
            item: currentItem,
            store: store,
            blocks: blocks,
            isAwaitingExtraction: false
        )
        guard let savedLocator = restore.savedLocatorID, let savedIdx = restore.savedIndex else {
            return
        }
        premeasurePrefixForAnchor(blocks: blocks, anchorIndex: savedIdx, currentItem: currentItem)
        scrollMetrics.activeLocatorID = savedLocator
        scrollMetrics.firstVisibleLocatorID = savedLocator
        scrollMetrics.centeredLocatorID = savedLocator
        scrollMetrics.scrollOffsetY = 64
        scrollMetrics.lastPersistedProgressRatio = restore.savedRatio
        isScrolledPastMasthead = true
        var windowTx = Transaction()
        windowTx.disablesAnimations = true
        withTransaction(windowTx) {
            materializedWindowCenter = savedIdx
        }
        scrollPositionBox.position.scrollTo(id: savedLocator, anchor: .center)
        scrollPositionSyncToken &+= 1
        var immediateTx = Transaction()
        immediateTx.disablesAnimations = true
        withTransaction(immediateTx) { proxy.scrollTo(savedLocator, anchor: .center) }
        scheduleAnchorSettle(proxy: proxy, anchorID: savedLocator, reason: .initialRestore)
    }

    func toggleOrStopTranslation() {
        if languageMode != .original || LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage) {
            applyUserLanguageModeSelection(.original, authorizeGeneration: false)
        } else {
            applyUserLanguageModeSelection(
                ReaderTranslationPolicy.preferredTranslationLayout,
                authorizeGeneration: true
            )
        }
    }

    func handleTargetLanguageChange(oldLang: SupportedLanguage, newLang: SupportedLanguage, proxy: ScrollViewProxy) {
        LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: oldLang)
        if !LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: newLang) {
            translationGenerationApprovedTargetLanguage = nil
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { languageMode = .original }
        } else if languageMode == .bilingual || languageMode == .fullTranslation {
            if translationGenerationApprovedTargetLanguage == newLang {
                Task { await requestLiveTranslationsIfNeeded() }
            } else {
                let cacheOnlyMode = ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                    currentMode: languageMode,
                    needsTranslation: true,
                    hasCompleteCachedTranslation: ReaderTranslationPolicy.hasCompleteCachedTranslation(
                        articleID: liveItem.articleID,
                        title: liveItem.title,
                        blocks: displayBlocks,
                        targetLanguage: newLang
                    )
                )
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { languageMode = cacheOnlyMode }
            }
        }
        if isAudioActiveOnThisArticle, store.languagePreferences.ttsFollowsReadingLanguage {
            store.audioPlayer.syncReadingLanguage(isTranslated: languageMode != .original, targetLanguage: newLang)
        }
        preserveReadingAnchor(proxy: proxy, reason: .appearanceChange)
    }

    func applyInitialTranslationMode(blocks precomputedBlocks: [ContentBlock]? = nil) {
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? displayBlocks
        detectedArticleLanguage = LanguagePreferences.detectArticleLanguage(title: currentItem.title, blocks: blocks)
        let savedRecord = store.savedReadingState(for: currentItem)
        let savedMode = ReaderTranslationPolicy.decodePersistedMode(savedRecord?.languageMode)
        let hasCompleteCache = (savedMode == .bilingual || savedMode == .fullTranslation)
            && savedRecord?.targetLanguage != nil
            && savedRecord?.targetLanguage != targetLanguage.rawValue
            && ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: currentItem.articleID,
                title: currentItem.title,
                blocks: blocks,
                targetLanguage: targetLanguage
            )
        let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: detectedArticleLanguage,
            targetLanguage: targetLanguage,
            globalAutoTranslate: store.languagePreferences.autoTranslateArticles,
            currentMode: languageMode,
            hasUserDisabledTranslation: hasUserDisabledTranslation,
            canRunFullArticleFeatures: Self.canRunFullArticleFeatures(for: currentItem, blocks: blocks),
            hasPlaceholderOnlyBlocks: Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks),
            savedArticleLanguageMode: savedMode,
            savedArticleTargetLanguage: savedRecord?.targetLanguage,
            hasCompleteCachedTranslation: hasCompleteCache
        )
        if decision.authorizesTranslationGeneration {
            translationGenerationApprovedTargetLanguage = targetLanguage
        } else if decision.displayMode == .original {
            translationGenerationApprovedTargetLanguage = nil
        }
        if languageMode != decision.displayMode {
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                languageMode = decision.displayMode
            }
        }
    }

    /// Re-hydrates per-article translation state when `ArticleReaderView` switches to a different
    /// article in-place (e.g., iPad split view or pull-up next article).
    func hydratePersistedLanguageStateForCurrentArticle(blocks precomputedBlocks: [ContentBlock]? = nil) {
        let frameZero = Self.resolveFrameZeroLanguageState(
            item: liveItem,
            store: store,
            explicitInitialMode: .original,
            displayBlocks: precomputedBlocks
        )
        detectedArticleLanguage = frameZero.detectedLanguage
        hasUserDisabledTranslation = frameZero.disabledByUser
        translationGenerationApprovedTargetLanguage = frameZero.approvedTargetLanguage
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            languageMode = frameZero.mode
        }
    }
}

struct ReaderTranslationUnavailableBanner: View {
    let articleID: String
    let displayBlocks: [ContentBlock]
    let targetLanguage: SupportedLanguage
    let isOfflineMode: Bool
    let theme: ReaderTheme
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    var body: some View {
        let isTranslating = LiveTranslationCache.shared.isTranslating(articleID: articleID, targetLanguage: targetLanguage)
        let hasCachedTranslations = displayBlocks.contains { block in
            LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
        }
        let isUnavailable = !isTranslating && !hasCachedTranslations
            && (LiveTranslationCache.shared.hasFailed(articleID: articleID, targetLanguage: targetLanguage) || isOfflineMode)
        if isUnavailable {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text("Translation unavailable")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                Spacer()
                Button(action: onRetry) {
                    Text("Retry")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isOfflineMode)
            }
            .padding(.horizontal, 14)
            .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

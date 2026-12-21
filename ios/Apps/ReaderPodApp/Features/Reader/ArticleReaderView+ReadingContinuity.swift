import Foundation
import ReaderPodCore
import SwiftUI

// MARK: - Per-Article Translation Continuity & Fixed-Point Centered Scroll Anchoring

extension ArticleReaderView {
    struct FrameZeroLanguageState {
        let mode: ReaderLanguageMode
        let disabledByUser: Bool
        let approvedTargetLanguage: SupportedLanguage?
    }

    static func resolveFrameZeroLanguageState(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        explicitInitialMode: ReaderLanguageMode
    ) -> FrameZeroLanguageState {
        if explicitInitialMode != .original {
            return FrameZeroLanguageState(
                mode: explicitInitialMode,
                disabledByUser: false,
                approvedTargetLanguage: nil
            )
        }
        guard let saved = store.savedReadingState(for: item),
              let savedMode = ReaderTranslationPolicy.decodePersistedMode(saved.languageMode) else {
            return FrameZeroLanguageState(
                mode: .original,
                disabledByUser: false,
                approvedTargetLanguage: nil
            )
        }
        if savedMode == .original {
            return FrameZeroLanguageState(
                mode: .original,
                disabledByUser: true,
                approvedTargetLanguage: nil
            )
        }
        let targetLang = store.languagePreferences.preferredReadLanguage
        let matchesTarget = saved.targetLanguage == nil || saved.targetLanguage == targetLang.rawValue
        let blocks = item.blocks
        let detected = blocks.isEmpty
            ? nil
            : LanguagePreferences.detectArticleLanguage(title: item.title, blocks: blocks)
        let needsTranslation = detected.map { LanguagePreferences.needsTranslation(from: $0, to: targetLang) } ?? true
        guard needsTranslation else {
            return FrameZeroLanguageState(
                mode: .original,
                disabledByUser: false,
                approvedTargetLanguage: nil
            )
        }
        if matchesTarget {
            return FrameZeroLanguageState(
                mode: savedMode,
                disabledByUser: false,
                approvedTargetLanguage: targetLang
            )
        }
        let hasCompleteCache = !blocks.isEmpty && ReaderTranslationPolicy.hasCompleteCachedTranslation(
            articleID: item.articleID,
            title: item.title,
            blocks: blocks,
            targetLanguage: targetLang
        )
        return FrameZeroLanguageState(
            mode: hasCompleteCache ? savedMode : .original,
            disabledByUser: false,
            approvedTargetLanguage: nil
        )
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
        if scrollMetrics.scrollOffsetY >= 48,
           let anchor = scrollMetrics.currentReadingAnchorLocatorID(now: now) {
            scrollMetrics.anchorCoordinator.beginLock(
                anchorLocatorID: anchor,
                reason: .languageModeSwitch,
                now: now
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
    /// cancelling immediately if the user touches or scrolls the screen.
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
            // Single yield for immediate SwiftUI layout commit, plus one short post-measurement settle
            // so LazyVStack dynamic height calculation lands cleanly without any reactive loop.
            await Task.yield()
            guard !Task.isCancelled, !scrollMetrics.isDraggingScroll, !scrollMetrics.isScrolling else { return }
            if let lockedID = scrollMetrics.anchorCoordinator.lockedAnchorLocatorID,
               scrollMetrics.anchorCoordinator.isLocked(now: ProcessInfo.processInfo.systemUptime) {
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) { proxy.scrollTo(lockedID, anchor: .center) }
            }

            try? await Task.sleep(for: .milliseconds(reason == .initialRestore ? 90 : 60))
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
    /// per-article reading state) once when opening an article.
    func restoreSavedReadingPositionIfNeeded(proxy: ScrollViewProxy) {
        guard !hasRestoredSavedPosition, store.pendingJumpLocatorID == nil else { return }
        if isAudioActiveOnThisArticle, let activeID = activeAudioLocatorID {
            hasRestoredSavedPosition = true
            scrollMetrics.activeLocatorID = activeID
            proxy.scrollTo(activeID, anchor: .center)
            return
        }
        let blocks = displayBlocks
        guard !blocks.isEmpty, !hasPlaceholderOnlyBlocks else { return }
        hasRestoredSavedPosition = true
        let savedRecord = store.savedReadingState(for: liveItem)
        let savedLocator = liveItem.progressLocatorID ?? savedRecord?.progressLocatorID
        let savedRatio = max(liveItem.progressRatio, savedRecord?.progressRatio ?? 0)
        guard let savedLocator,
              let savedIdx = blocks.firstIndex(where: { $0.locatorID == savedLocator }),
              ReaderScrollAnchorCoordinator.shouldRestoreProgressLocator(
                  locatorIndex: savedIdx,
                  totalBlockCount: blocks.count,
                  progressRatio: savedRatio
              ) else {
            return
        }
        scrollMetrics.activeLocatorID = savedLocator
        scrollMetrics.firstVisibleLocatorID = savedLocator
        scrollMetrics.centeredLocatorID = savedLocator
        scrollMetrics.scrollOffsetY = 64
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

    func applyInitialTranslationMode() {
        detectedArticleLanguage = LanguagePreferences.detectArticleLanguage(title: liveItem.title, blocks: displayBlocks)
        let savedRecord = store.savedReadingState(for: liveItem)
        let savedMode = ReaderTranslationPolicy.decodePersistedMode(savedRecord?.languageMode)
        let hasCompleteCache = (savedMode == .bilingual || savedMode == .fullTranslation)
            && savedRecord?.targetLanguage != nil
            && savedRecord?.targetLanguage != targetLanguage.rawValue
            && ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: liveItem.articleID,
                title: liveItem.title,
                blocks: displayBlocks,
                targetLanguage: targetLanguage
            )
        let decision = ReaderTranslationPolicy.resolveInitialOpenDecision(
            articleLanguage: detectedArticleLanguage,
            targetLanguage: targetLanguage,
            globalAutoTranslate: store.languagePreferences.autoTranslateArticles,
            currentMode: languageMode,
            hasUserDisabledTranslation: hasUserDisabledTranslation,
            canRunFullArticleFeatures: canRunFullArticleFeatures,
            hasPlaceholderOnlyBlocks: hasPlaceholderOnlyBlocks,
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
    func hydratePersistedLanguageStateForCurrentArticle() {
        let frameZero = Self.resolveFrameZeroLanguageState(
            item: liveItem,
            store: store,
            explicitInitialMode: .original
        )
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

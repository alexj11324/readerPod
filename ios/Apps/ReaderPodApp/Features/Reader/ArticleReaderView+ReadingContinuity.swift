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
        #if canImport(UIKit)
        let width = scrollController.containerWidth
        #else
        let width: CGFloat = 0
        #endif
        return ReaderBlockHeightEngine.columnWidth(
            forContainerWidth: width,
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

    /// Switches `languageMode` without a competing height animation while capturing the reader's
    /// exact pixel paragraph anchor and persisting the user's choice for this article.
    func applyUserLanguageModeSelection(
        _ nextMode: ReaderLanguageMode,
        targetLanguageOverride: SupportedLanguage? = nil,
        authorizeGeneration: Bool
    ) {
        let effectiveTarget = targetLanguageOverride ?? targetLanguage
        let now = ProcessInfo.processInfo.systemUptime
        #if canImport(UIKit)
        scrollController.capturePixelAnchorForUpcomingReflow(reason: .languageModeSwitch)
        #endif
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

    /// Restores persisted semantic reading position (`progressLocatorID` from library item or GRDB
    /// per-article reading state) directly via `ReaderCollectionScrollController` with zero jump
    /// when opening an article or after async extraction completes.
    func restoreSavedReadingPositionIfNeeded(
        blocks precomputedBlocks: [ContentBlock]? = nil,
        isAwaitingExtraction: Bool = false
    ) {
        guard !hasRestoredSavedPosition, !isAwaitingExtraction, store.pendingJumpLocatorID == nil else { return }
        if isAudioActiveOnThisArticle, let activeID = activeAudioLocatorID {
            hasRestoredSavedPosition = true
            scrollMetrics.activeLocatorID = activeID
            #if canImport(UIKit)
            scrollController.restoreSavedLocator(activeID)
            #endif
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
        guard let savedLocator = restore.savedLocatorID else {
            return
        }
        initialRestoreLocatorID = savedLocator
        scrollMetrics.activeLocatorID = savedLocator
        scrollMetrics.firstVisibleLocatorID = savedLocator
        scrollMetrics.centeredLocatorID = savedLocator
        scrollMetrics.scrollOffsetY = 64
        scrollMetrics.lastPersistedProgressRatio = restore.savedRatio
        scrollMetrics.anchorCoordinator.beginLock(
            anchorLocatorID: savedLocator,
            reason: .initialRestore,
            now: ProcessInfo.processInfo.systemUptime
        )
        isScrolledPastMasthead = true
        #if canImport(UIKit)
        scrollController.restoreSavedLocator(savedLocator)
        #endif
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

    func handleTargetLanguageChange(oldLang: SupportedLanguage, newLang: SupportedLanguage) {
        LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: oldLang)
        #if canImport(UIKit)
        scrollController.capturePixelAnchorForUpcomingReflow(reason: .appearanceChange)
        #endif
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
        preserveReadingAnchor(reason: .appearanceChange)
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
    let store: ReaderPodAppStore
    let articleID: String
    let targetLanguage: SupportedLanguage
    let isOfflineMode: Bool
    let hasPartialTranslation: Bool
    let theme: ReaderTheme
    let onRetry: () -> Void

    var body: some View {
        let failure = LiveTranslationCache.shared.failure(articleID: articleID, targetLanguage: targetLanguage)
            ?? .unavailable
        ReaderTranslationFailureNotice(
            failure: failure, isOfflineMode: isOfflineMode, hasPartialTranslation: hasPartialTranslation,
            theme: theme
        ) { action in
            switch action {
            case .retry:
                onRetry()
            case .viewPlans(let tier):
                store.openSubscriptionPaywall(preferredTier: tier)
            case .signIn:
                // Account-change verification signs out of Clerk. Use the normal sign-in flow here.
                NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
            }
        }
    }
}

struct ReaderTranslationFailureNotice: View {
    enum Action: Equatable {
        case retry
        case viewPlans(SubscriptionTier)
        case signIn(again: Bool)

        var title: LocalizedStringResource {
            switch self {
            case .retry: "Retry"
            case .viewPlans: "View Plans"
            case .signIn(true): "Sign In Again"
            case .signIn(false): "Sign In"
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .retry: "reader-translation-retry"
            case .viewPlans: "reader-translation-view-plans"
            case .signIn: "reader-translation-sign-in"
            }
        }
    }

    let failure: ReaderTranslationFailure
    let isOfflineMode: Bool
    var hasPartialTranslation: Bool = false
    let theme: ReaderTheme
    let onAction: (Action) -> Void

    @Environment(\.colorScheme) private var systemColorScheme
    @State private var now = Date()

    var title: LocalizedStringResource {
        switch failure {
        case .unavailable, .connectionInterrupted:
            if isOfflineMode {
                "You’re offline. Connect to the internet to translate this article."
            } else if failure == .connectionInterrupted {
                "We couldn’t reach ReaderPod right now. Check your connection and try again."
            } else if hasPartialTranslation {
                "The rest of this article hasn’t been translated."
            } else {
                "The translation service isn’t available right now."
            }
        case .signInRequired(let sessionExpired):
            if sessionExpired {
                "Your session has expired. Sign in again to translate this article."
            } else {
                "Sign in to ReaderPod to translate this article."
            }
        case .signInCompleted: "Signed in. Try translating again."
        case .startUnavailable: "ReaderPod can’t start this translation right now."
        case .accountVerificationUnavailable: "We couldn’t check your account right now."
        case .quotaVerificationUnavailable: "We couldn’t check your remaining allowance. Please try again later."
        case .planChanged: "Your plan has changed. Try translating again."
        case .unconfirmedQuota: "Translation was refused. We couldn’t confirm why."
        case .admission(let quota, _):
            switch quota {
            case .quotaExceeded:
                switch quota.errorCode {
                case "TRANSLATION_LIMIT_EXCEEDED": "You’ve reached your monthly limit for translated articles."
                case "MONTHLY_QUOTA_EXCEEDED": "Your remaining monthly AI allowance can’t cover this translation."
                case "DAILY_QUOTA_EXCEEDED": "Your remaining AI allowance today can’t cover this translation."
                default: "You’ve reached a translation usage limit."
                }
            case .rateLimited: "Too many translation requests."
            case .tierRequired(.pro, _, _, _): "This translation requires ReaderPod Pro."
            case .tierRequired(.plus, _, _, _): "This translation requires ReaderPod Plus or Pro."
            case .tierRequired: "ReaderPod can’t start this translation right now."
            case .membershipUnavailable: "We couldn’t verify your membership right now."
            }
        }
    }

    var currentPlanName: LocalizedStringResource? {
        let tier: QuotaEffectiveTier?
        switch failure {
        case .admission(.tierRequired(_, let current, _, _), _):
            tier = current
        case .admission(.quotaExceeded(let current, _, _, _, let code, _), _)
            where code == "TRANSLATION_LIMIT_EXCEEDED" || code == "MONTHLY_QUOTA_EXCEEDED":
            tier = current
        default: return nil
        }
        return switch tier {
        case .free: "Free"
        case .trial: "Trial"
        case .plus: "Plus"
        case .pro: "Pro"
        case nil: nil
        }
    }

    func showsRetry(at time: Date) -> Bool {
        !isOfflineMode && failure.allowsRequest(userInitiated: true, now: time)
    }

    func action(at time: Date) -> Action? {
        guard !isOfflineMode else { return nil }
        if showsRetry(at: time) { return .retry }
        switch failure {
        case .signInRequired(let expired):
            return .signIn(again: expired)
        case .admission(.tierRequired(let required, _, _, _), _) where required.isPaid:
            return .viewPlans(required)
        case .admission(.quotaExceeded(.free, let next?, _, _, "TRANSLATION_LIMIT_EXCEEDED", _), _) where next.isPaid:
            // Free includes translations. Only offer plans for an explicitly exhausted article count.
            return .viewPlans(next)
        default: return nil
        }
    }

    var showsPartialDetail: Bool {
        hasPartialTranslation && (failure != .unavailable || isOfflineMode)
    }

    var body: some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(DesignTokens.Colors.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(title)
                    .font(.subheadline)
                    .accessibilityIdentifier("reader-translation-failure")
                if let currentPlanName {
                    Text("Current plan: \(Text(currentPlanName))")
                        .font(.footnote)
                }
                if showsPartialDetail {
                    Text("The rest of this article hasn’t been translated.")
                        .font(.footnote)
                }
                if isOfflineMode && failure != .unavailable && failure != .connectionInterrupted {
                    Text("You’re offline. Connect to the internet to translate this article.")
                        .font(.footnote)
                }
                if let retryAt = failure.retryAt, retryAt > now, !isOfflineMode || failure.hasConfirmedResetTime {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                        if failure.hasConfirmedResetTime {
                            Text("Allowance resets")
                        } else {
                            Text("Try again after")
                        }
                        Text(retryAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    }
                    .font(.footnote)
                    .accessibilityElement(children: .combine)
                }
                if let action = action(at: now) {
                    Button {
                        onAction(action)
                    } label: {
                        Text(action.title)
                            .font(.subheadline.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(DesignTokens.Colors.readableLink(for: systemColorScheme))
                    .accessibilityIdentifier(action.accessibilityIdentifier)
                }
            }
            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(DesignTokens.Spacing.md)
        .background(
            theme.secondarySurfaceColor(for: systemColorScheme),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        )
        .task(id: failure.retryAt) {
            now = Date()
            guard let retryAt = failure.retryAt, retryAt > now else { return }
            do {
                try await Task.sleep(for: .seconds(retryAt.timeIntervalSince(now)))
                now = Date()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }
}

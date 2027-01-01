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
        if ReaderPodAppStore.hasSubstantialExtractedBody(item) { return false }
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
        let action = readerOpenAction(for: item, blocks: blocks)
        return action == .renderCachedFull || action == .renderVerifiedFullFeed
    }

    static func readerOpenAction(for item: LibraryItemViewModel, blocks: [ContentBlock]) -> ReaderOpenAction {
        let previewTextCount = blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }.count
        let readableTextCount = item.isTranscriptItem || ReaderPodAppStore.hasReadableNonPlaceholderBlock(blocks) ? previewTextCount : 0
        let effectiveCompleteness = BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: item.bodyCompleteness,
            accessState: item.accessState,
            importStatus: item.importStatus,
            blocks: blocks,
            savedVia: item.savedVia.rawValue
        )
        return BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: item.accessState,
            bodyCompleteness: effectiveCompleteness,
            importStatus: item.importStatus,
            proseBlockCount: readableTextCount,
            isTranscriptOrMedia: item.isTranscriptItem,
            transcriptSegmentCount: item.transcriptSegments.count
        )
    }

    static func resolveAwaitingExtraction(
        for item: LibraryItemViewModel,
        blocks: [ContentBlock],
        isExtractingContent: Bool,
        hasCompletedExtractionCheck: Bool,
        isOffline: Bool = false
    ) -> Bool {
        guard readerOpenAction(for: item, blocks: blocks) == .showSkeletonAndFetchFull else { return false }
        let importInFlight = !isOffline && (item.importStatus == ImportStatus.queued.rawValue || item.importStatus == ImportStatus.processing.rawValue)
        return importInFlight || isExtractingContent || !hasCompletedExtractionCheck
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
        let hasSavedPosition = savedRecord?.progressLocatorID != nil || (savedRecord?.progressRatio ?? 0) > 0
        let candidateLocator = hasSavedPosition ? savedRecord?.progressLocatorID : item.progressLocatorID
        let savedRatio = hasSavedPosition ? savedRecord?.progressRatio ?? item.progressRatio : item.progressRatio
        let aliases = ArticleDocumentProjectionCache.shared.contentVersion(for: item.articleID) == item.contentVersion
            ? ArticleDocumentProjectionCache.shared.locatorAliases(for: item.articleID) : nil
        guard let originalLocator = candidateLocator else {
            return FrameZeroRestoreState(savedLocatorID: nil, savedIndex: nil, savedRatio: savedRatio)
        }
        let savedLocator = LocatorBuilder.resolveLocator(originalLocator, aliases: aliases)
        guard let savedIdx = blocks.firstIndex(where: { $0.locatorID == savedLocator }),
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
        guard scrollMetrics.canRequestInitialRestore, !isAwaitingExtraction,
              store.pendingJumpLocatorID == nil else { return }
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? displayBlocks
        guard !blocks.isEmpty, !Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks) else { return }
        let locator: String?
        let ratio: Double?
        if isAudioActiveOnThisArticle, let activeID = activeAudioLocatorID {
            locator = activeID
            ratio = nil
        } else {
            let restore = Self.resolveFrameZeroRestoreState(
                item: currentItem, store: store, blocks: blocks, isAwaitingExtraction: false
            )
            locator = restore.savedLocatorID
            ratio = restore.savedRatio
        }
        guard let locator else { return }
        #if canImport(UIKit)
        // The collection/metrics owner arbitrates a real viewport, never overwrite it
        // with a synthetic offset just because a persisted save result arrived.
        if scrollController.restoreSavedLocator(locator, ratio: ratio, metrics: scrollMetrics) {
            initialRestoreLocatorID = locator
        }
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
    private let currentTime: @Sendable () -> Date

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.calendar) private var calendar
    @State private var now: Date

    init(
        failure: ReaderTranslationFailure, isOfflineMode: Bool, hasPartialTranslation: Bool = false,
        theme: ReaderTheme, currentTime: @escaping @Sendable () -> Date = { Date() },
        onAction: @escaping (Action) -> Void
    ) {
        self.failure = failure
        self.isOfflineMode = isOfflineMode
        self.hasPartialTranslation = hasPartialTranslation
        self.theme = theme
        self.currentTime = currentTime
        self.onAction = onAction
        _now = State(initialValue: currentTime())
    }

    var title: LocalizedStringResource {
        switch failure {
        case .unavailable, .connectionInterrupted:
            if isOfflineMode {
                "You’re offline"
            } else if failure == .connectionInterrupted {
                "Can’t reach ReaderPod"
            } else if hasPartialTranslation {
                "Some text is untranslated"
            } else {
                "Translation unavailable"
            }
        case .signInRequired(true): "Session expired"
        case .signInRequired(false): "Sign-in required for translation"
        case .signInCompleted: "Signed in"
        case .startUnavailable: "Can’t start translation"
        case .accountVerificationUnavailable: "Can’t verify your account"
        case .quotaVerificationUnavailable: "Can’t check your remaining allowance"
        case .planChanged: "Your plan changed"
        case .unconfirmedQuota: "Translation request declined"
        case .admission(let quota, _):
            switch quota {
            case .quotaExceeded:
                switch quota.errorCode {
                case "TRANSLATION_LIMIT_EXCEEDED": "Monthly translation limit reached"
                case "MONTHLY_QUOTA_EXCEEDED": "Not enough AI allowance this month"
                case "DAILY_QUOTA_EXCEEDED": "Not enough AI allowance today"
                default: "Translation limit reached"
                }
            case .rateLimited: "Too many translation requests"
            case .tierRequired(.pro, _, _, _): "This translation requires Pro"
            case .tierRequired(.plus, _, _, _): "This translation requires Plus or Pro"
            case .tierRequired: "Can’t start translation"
            case .membershipUnavailable: "Can’t verify your membership"
            }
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

    func pendingDeadline(at time: Date) -> Date? {
        guard let deadline = failure.retryAt, deadline > time,
              !isOfflineMode || failure.hasConfirmedResetTime else { return nil }
        return deadline
    }

    var body: some View {
        let action = action(at: now)
        let deadline = pendingDeadline(at: now)
        HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundStyle(DesignTokens.Colors.warning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                let reason = Text(title)
                    .font(.subheadline)
                    .accessibilityIdentifier("reader-translation-failure")
                if action != nil, let deadline {
                    reason.accessibilityValue(timeCue(deadline, detailed: true))
                } else {
                    reason
                }
                if let action {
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
                } else if let deadline {
                    timeCue(deadline)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(timeCue(deadline, detailed: true))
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
            now = currentTime()
            guard let retryAt = failure.retryAt, retryAt > now else { return }
            do {
                try await Task.sleep(for: .seconds(retryAt.timeIntervalSince(now)))
                now = currentTime()
            } catch is CancellationError {
                return
            } catch {
                return
            }
        }
    }

    private func timeCue(_ deadline: Date, detailed: Bool = false) -> Text {
        // Never round a fractional retry deadline down to an earlier second.
        let date = Date(timeIntervalSinceReferenceDate: deadline.timeIntervalSinceReferenceDate.rounded(.up))
        let today = calendar.isDate(date, inSameDayAs: now)
        let reset = failure.hasConfirmedResetTime
        var format: Date.FormatStyle = today ? .dateTime : .dateTime.month(.abbreviated).day()
        if today || !reset || detailed {
            format = format.hour().minute()
            if calendar.component(.second, from: date) != 0 { format = format.second() }
        }
        let when = Text(date, format: format)
        return reset ? Text("Resets \(when)") : Text("Retry after \(when)")
    }
}

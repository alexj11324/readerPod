import ReaderPodCore
import SafariServices
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Native long-form reader (Figma `03A`–`03E`):
/// - Top-left circular `<` Liquid Glass Back button
/// - Top-right Liquid Glass pill (`▶` Listen | `↑` Share | `🔖` Bookmark | `•••` More)
/// - Sans-serif bold title + clickable author avatar/byline (`AuthorDetailView`) + hero editorial art
/// - Full extracted English long-form content + Original / Translated / Bilingual modes
/// - Bottom floating `More like this` pill + `[Trash | Archive]` pill + dark Undo/confirmation toasts
/// - Keyboard-docked bottom In-Article Find bar (`03C`), `Add tags` sheet (`03B`), `Summary` sheet (`03E`),
///   in-article `Notebook` sheet (`03D`), `Similar Articles` sheet (`03A`), `Folio`, `Appearance`, & `FullAudioPlayerSheet`
public struct ArticleReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @Environment(\.colorScheme) var systemColorScheme
    @Environment(\.dismiss) var dismiss
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    @State var activeSheet: ReaderActiveSheet? = nil
    @State var pendingSheetAfterDismiss: ReaderActiveSheet? = nil
    @State var pendingPushArticleAfterDismiss: LibraryItemViewModel? = nil
    @State var relatedNoteMatches: [NotebookRecallMatch] = []
    @State var isRelatedNotesDismissed: Bool = false
    @State private var activeFullScreenMedia: ReaderFullScreenMedia? = nil
    @State var isShowingAuthorDetail: Bool = false
    @State var isSummaryExpanded: Bool = false
    @State var previewItem: LibraryItemViewModel? = nil
    @State var pushedReaderArticle: LibraryItemViewModel? = nil

    @State var languageMode: ReaderLanguageMode = .original
    @State var translationGenerationApprovedTargetLanguage: SupportedLanguage? = nil
    @State var hasUserDisabledTranslation: Bool = false
    @State var detectedArticleLanguage: ArticleLanguageCode = "en"
    @State var citationFlashLocatorID: String?

    @State var findController = ReaderDocumentFindController()

    @State var toastState: ReaderToastState? = nil
    @State var scrollMetrics = ReaderScrollMetrics()
    @State var scrollPositionBox = ReaderScrollPositionBox()
    @State var scrollPositionSyncToken: Int = 0
    @State var materializedWindowCenter: Int = 0
    @State var followsAudioPlayback = true
    @State var audioFollowOverlayState = ReaderAudioFollowOverlayState()
    @State private var bottomPillState = ReaderBottomPillState()
    @State var centeredBlockLocatorID: String? = nil
    @State var firstVisibleBlockLocatorID: String? = nil
    @State private var didApplyDefaultReaderMode: Bool = false
    @State var hasRestoredSavedPosition: Bool = false
    @State var isConfirmingDelete: Bool = false
    @State private var isExtractingContent: Bool = false
    @State var hasCompletedExtractionCheck: Bool = false
    @State private var heroLoadFailed: Bool = false
    @State var isScrolledPastMasthead: Bool = false
    @State var resolvedMastheadIsDarkSurface: Bool? = nil
    @State private var resolvedMastheadSiteName: String? = nil
    @State private var depthLease = ReaderDepthLease()
    @State private var completedExtractionTaskKey: String? = nil
    @State var authorAvatarRefreshToken: Int = 0
    @State var cachedAuthorProfile: AuthorEntityProfile? = nil
    @State var cachedAuthorAvatarURL: URL? = nil
    @State var openTracker = ReaderOpenTelemetryTracker()
    @State var imagePrefetchCoordinator = ImagePrefetchCoordinator()
    @State var hnStore = HackerNewsDiscussionStore()
    @Namespace var mediaZoomNamespace

    public init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        initialLanguageMode: ReaderLanguageMode = .original,
        initialShowAppearance: Bool = false,
        initialShowFolio: Bool = false
    ) {
        self.item = item
        self.store = store
        let resolvedItem = store.resolvedLibraryItem(for: item)
        let initialBlocks = Self.computeDisplayBlocks(for: resolvedItem)
        let frameZero = Self.resolveFrameZeroLanguageState(
            item: resolvedItem,
            store: store,
            explicitInitialMode: initialLanguageMode,
            displayBlocks: initialBlocks
        )
        let awaitingExtraction = Self.resolveAwaitingExtraction(
            for: resolvedItem,
            blocks: initialBlocks,
            isExtractingContent: false,
            hasCompletedExtractionCheck: false
        )
        let restore = Self.resolveFrameZeroRestoreState(
            item: resolvedItem,
            store: store,
            blocks: initialBlocks,
            isAwaitingExtraction: awaitingExtraction
        )
        self._languageMode = State(initialValue: frameZero.mode)
        self._hasUserDisabledTranslation = State(initialValue: frameZero.disabledByUser)
        self._translationGenerationApprovedTargetLanguage = State(initialValue: frameZero.approvedTargetLanguage)
        self._detectedArticleLanguage = State(initialValue: frameZero.detectedLanguage)
        self._cachedAuthorAvatarURL = State(initialValue: resolvedItem.authorAvatarURL.flatMap(URL.init(string:)))
        self._isScrolledPastMasthead = State(initialValue: restore.savedLocatorID != nil)

        let metrics = ReaderScrollMetrics()
        let posBox = ReaderScrollPositionBox(initialLocatorID: restore.savedLocatorID)
        if let savedLocator = restore.savedLocatorID, let savedIdx = restore.savedIndex {
            metrics.activeLocatorID = savedLocator
            metrics.firstVisibleLocatorID = savedLocator
            metrics.centeredLocatorID = savedLocator
            metrics.scrollOffsetY = 64
            metrics.lastPersistedProgressRatio = restore.savedRatio
            metrics.anchorCoordinator.beginLock(
                anchorLocatorID: savedLocator,
                reason: .initialRestore,
                now: ProcessInfo.processInfo.systemUptime
            )
            Self.premeasureFrameZeroPrefix(
                item: resolvedItem,
                blocks: initialBlocks,
                prefixEndExclusive: min(initialBlocks.count, savedIdx + 10),
                appearance: store.appearance,
                languageMode: frameZero.mode,
                targetLanguage: store.languagePreferences.preferredReadLanguage,
                detectedLanguage: frameZero.detectedLanguage
            )
            self._materializedWindowCenter = State(initialValue: savedIdx)
        } else {
            self._materializedWindowCenter = State(initialValue: 0)
        }
        self._hasRestoredSavedPosition = State(initialValue: false)
        self._scrollMetrics = State(initialValue: metrics)
        self._scrollPositionBox = State(initialValue: posBox)
        self._hnStore = State(initialValue: HackerNewsDiscussionStore(canonicalURL: resolvedItem.canonicalURL))

        if initialShowAppearance {
            self._activeSheet = State(initialValue: .appearance)
        } else if initialShowFolio {
            self._activeSheet = State(initialValue: .folio(selectedBlock: nil, selectedQuote: nil, initialPrompt: nil))
        } else {
            self._activeSheet = State(initialValue: nil)
        }
    }

    private func updateVisibleBlocks(_ visibleIDs: [String], blocks precomputedBlocks: [ContentBlock]? = nil) {
        guard !isShowingAuthorDetail && pushedReaderArticle == nil else { return }
        let visibleSet = Set(visibleIDs)
        scrollMetrics.hasReportedVisibility = true
        let visibilityChanged = visibleSet != scrollMetrics.visibleLocatorIDs
        scrollMetrics.visibleLocatorIDs = visibleSet
        guard !visibleIDs.isEmpty else {
            if visibilityChanged && isAudioActiveOnThisArticle { syncAudioFollowOverlayState(blocks: precomputedBlocks) }
            return
        }
        let blocks = precomputedBlocks ?? displayBlocks
        guard !blocks.isEmpty else { return }

        // Always populate `scrollMetrics.blockFrames` silently (even while an anchor lock is active)
        // so that the moment the user touches the screen and releases the lock, `firstVisibleLocatorID`
        // and `centeredLocatorID` are already accurately synced to the real visible viewport.
        let framesChanged = visibleSet != Set(scrollMetrics.blockFrames.keys)
        if framesChanged {
            let orderedVisible = blocks.filter { visibleSet.contains($0.locatorID) }
            if !orderedVisible.isEmpty {
                let proseVisible = orderedVisible.filter {
                    $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                        && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                let tracked = proseVisible.isEmpty ? orderedVisible : proseVisible
                let viewportH = Double(max(scrollMetrics.viewportHeight, 600))
                let step = viewportH / Double(tracked.count)
                var nextFrames: [String: ReaderBlockVerticalFrame] = Dictionary(minimumCapacity: tracked.count)
                for (idx, block) in tracked.enumerated() {
                    let minY = Double(idx) * step + 1.0
                    let maxY = min(viewportH - 1.0, minY + max(28.0, step - 2.0))
                    nextFrames[block.locatorID] = ReaderBlockVerticalFrame(locatorID: block.locatorID, minY: minY, maxY: maxY)
                }
                scrollMetrics.blockFrames = nextFrames
            }
        }

        // Ignore anchor-change side effects while a semantic reading anchor is locked.
        if scrollMetrics.anchorCoordinator.shouldIgnoreVisibilityDrift(now: ProcessInfo.processInfo.systemUptime) {
            if visibilityChanged && isAudioActiveOnThisArticle {
                syncAudioFollowOverlayState(blocks: blocks)
            }
            if visibilityChanged { prefetchUpcomingArticleImages(blocks: blocks) }
            return
        }

        if framesChanged {
            recomputeViewportAnchors(blocks: blocks)
            updateMaterializedWindowIfNeeded(blocks: blocks)
        }
        if visibilityChanged && isAudioActiveOnThisArticle {
            syncAudioFollowOverlayState(blocks: blocks)
        }
        if visibilityChanged { prefetchUpcomingArticleImages(blocks: blocks) }
    }

    func preserveReadingAnchor(
        proxy: ScrollViewProxy,
        reason: ReaderAnchorLockReason = .languageModeSwitch
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        guard scrollMetrics.scrollOffsetY >= 48 || scrollMetrics.anchorCoordinator.isLocked(now: now),
              let preserved = scrollMetrics.currentReadingAnchorLocatorID(now: now) else { return }
        let blocks = displayBlocks
        if let idx = blocks.firstIndex(where: { $0.locatorID == preserved }) {
            premeasurePrefixForAnchor(blocks: blocks, anchorIndex: idx)
        }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) { proxy.scrollTo(preserved, anchor: .center) }
        scheduleAnchorSettle(proxy: proxy, anchorID: preserved, reason: reason)
    }

    private func recomputeViewportAnchors(blocks precomputedBlocks: [ContentBlock]? = nil) {
        guard !isShowingAuthorDetail && pushedReaderArticle == nil else { return }
        let blocks = precomputedBlocks ?? displayBlocks
        guard !blocks.isEmpty else { return }

        // Track top-visible prose block in all modes (for viewport-first translation priority),
        // while anchoring scroll restoration & mode-toggle continuity on the fixed-point centered block.
        let topIdx = scrollMetrics.translationAnchorIndex(
            blocks: blocks,
            fallbackLocatorID: scrollMetrics.centeredLocatorID ?? scrollMetrics.activeLocatorID
        )
        let nextFirstVisible = blocks[topIdx].locatorID
        let topVisibleChanged = nextFirstVisible != scrollMetrics.firstVisibleLocatorID
        if topVisibleChanged {
            scrollMetrics.firstVisibleLocatorID = nextFirstVisible
            if isActivelyTranslatingThisArticle {
                firstVisibleBlockLocatorID = nextFirstVisible
            }
        }

        if let bestID = scrollMetrics.computeCenteredLocatorID(), bestID != scrollMetrics.centeredLocatorID {
            scrollMetrics.centeredLocatorID = bestID
            scrollMetrics.activeLocatorID = bestID
            if let block = blocks.first(where: { $0.locatorID == bestID }) {
                scrollMetrics.pendingProgressBlock = block
            }
            if isAudioActiveOnThisArticle {
                withAnimation(.snappy(duration: 0.18)) { centeredBlockLocatorID = bestID }
            }
        } else if isAudioActiveOnThisArticle,
                  let currentCentered = scrollMetrics.centeredLocatorID,
                  centeredBlockLocatorID != currentCentered {
            centeredBlockLocatorID = currentCentered
        }

        guard languageMode != .original else { return }
        if topVisibleChanged,
           hasCompletedExtractionCheck,
           translationGenerationApprovedTargetLanguage == targetLanguage {
            Task { await requestLiveTranslationsIfNeeded(blocks: blocks) }
        }
    }

    var liveItem: LibraryItemViewModel { store.resolvedLibraryItem(for: previewItem ?? item) }
    var effectiveThemeColorScheme: ColorScheme { theme == .matchSystem ? systemColorScheme : (theme.isDarkSwatch ? .dark : .light) }
    var hasPlaceholderOnlyBlocks: Bool { Self.isPlaceholderOnlyBlocks(for: liveItem, blocks: displayBlocks) }
    var displayBlocks: [ContentBlock] { Self.computeDisplayBlocks(for: liveItem) }

    func activeDisplayText(for block: ContentBlock) -> String {
        let translated = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage)
            ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        switch languageMode {
        case .original: return block.plainText
        case .fullTranslation: return translated
        case .bilingual:
            guard translated != block.plainText else { return block.plainText }
            return "\(block.plainText)\n\(translated)"
        }
    }

    private func findSnapshotKey(for currentItem: LibraryItemViewModel, blockCount: Int) -> String {
        let aid = currentItem.articleID.isEmpty ? currentItem.id : currentItem.articleID
        let ver = ArticleDocumentProjectionCache.shared.contentVersion(for: aid)
        return "\(aid)|v\(ver)|b\(blockCount)|\(languageMode.rawValue)|\(targetLanguage.rawValue)|vis\(findController.isNavigatorVisible)"
    }

    func refreshFindSnapshot(blocks precomputedBlocks: [ContentBlock]? = nil) {
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? Self.computeDisplayBlocks(for: currentItem)
        let key = findSnapshotKey(for: currentItem, blockCount: blocks.count)
        findController.updateArticleSnapshot(
            signature: key,
            blocks: blocks,
            languageMode: languageMode,
            targetLanguage: targetLanguage
        )
    }

    var readerBody: some View {
        let currentItem = liveItem
        let blocks = Self.computeDisplayBlocks(for: currentItem)
        let previewTextBlocks = blocks.filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "cover"
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }
        let articleRefererURL = ImageRefererPolicy.originReferer(forArticleURLString: currentItem.canonicalURL)
        let effectiveBodyCompleteness = resolvedBodyCompleteness(for: currentItem, blocks: blocks)
        let openAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: currentItem.accessState, bodyCompleteness: effectiveBodyCompleteness,
            importStatus: currentItem.importStatus, proseBlockCount: previewTextBlocks.count,
            isTranscriptOrMedia: currentItem.isTranscriptItem
        )
        let isPaywallHandoff = openAction == .showPaywallHandoff
        let isAwaitingExtraction = openAction == .showSkeletonAndFetchFull
            && (isExtractingContent || !hasCompletedExtractionCheck)
        let canRunFull = Self.canRunFullArticleFeatures(for: currentItem, blocks: blocks)
        return ScrollViewReader { proxy in
            let scrollLayer = readerScrollContainer(
                proxy: proxy,
                currentItem: currentItem,
                blocks: blocks,
                previewTextBlocks: previewTextBlocks,
                effectiveBodyCompleteness: effectiveBodyCompleteness,
                articleRefererURL: articleRefererURL,
                isPaywallHandoff: isPaywallHandoff,
                isAwaitingExtraction: isAwaitingExtraction
            )
            let trackedLayer = applyReaderLifecycleModifiers(
                to: scrollLayer,
                proxy: proxy,
                currentItem: currentItem,
                blocks: blocks,
                isAwaitingExtraction: isAwaitingExtraction
            )
            applyReaderPresentationModifiers(
                to: trackedLayer,
                proxy: proxy,
                currentItem: currentItem,
                blocks: blocks,
                canRunFull: canRunFull,
                isAwaitingExtraction: isAwaitingExtraction
            )
        }
        .environment(\.colorScheme, effectiveThemeColorScheme)
        .preferredColorScheme(theme.preferredColorScheme)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .alert("Delete article?", isPresented: $isConfirmingDelete) {
            Button("Delete Article", role: .destructive) { deleteCurrentArticle() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This permanently removes the article from your library.") }
    }

    private func readerScrollContainer(
        proxy: ScrollViewProxy,
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        previewTextBlocks: [ContentBlock],
        effectiveBodyCompleteness: BodyCompleteness,
        articleRefererURL: URL?,
        isPaywallHandoff: Bool,
        isAwaitingExtraction: Bool
    ) -> some View {
        let heroVideo: ArticleHeroVideoDescriptor? = (isAwaitingExtraction || isPaywallHandoff) ? nil : ArticleHeroVideoDescriptor.resolve(for: currentItem)
        let heroBannerURL: URL? = (isAwaitingExtraction || heroVideo != nil)
            ? nil
            : (isPaywallHandoff ? ArticleEditorialMetadata.heroImageURL(for: currentItem) : ArticleEditorialMetadata.heroBannerURL(for: currentItem))
        let mastheadDomain = currentItem.effectivePublisherDomain
        let mastheadTitle = (currentItem.sourceType == .web ? resolvedMastheadSiteName : nil)
            ?? ArticlePublicationMastheadView.resolvedTitle(for: currentItem)
        let showBrandMasthead = !isAwaitingExtraction && !mastheadTitle.isEmpty
        let locatorAliases = ArticleDocumentProjectionCache.shared.locatorAliases(for: currentItem.articleID)
        let articleContentVersion = ArticleDocumentProjectionCache.shared.contentVersion(for: currentItem.articleID)
        let annotationsByLocator = Dictionary(grouping: store.annotations(for: currentItem.id)) { ann in
            LocatorBuilder.resolveLocator(ann.locatorID, aliases: locatorAliases)
        }
        let reservedHeights = ReaderBlockHeightEngine.shared.reservedHeights(
            for: activeHeightSnapshotKey(for: currentItem)
        )
        let scrollPositionBinding = Binding<ScrollPosition>(
            get: {
                _ = scrollPositionSyncToken
                return scrollPositionBox.position
            },
            set: { newValue in
                scrollPositionBox.position = newValue
            }
        )
        let isArticleMode = hnStore.readerMode == .article
        return ZStack(alignment: .bottom) {
            theme.backgroundColor(for: systemColorScheme).ignoresSafeArea()

            // Keep Article ScrollView mounted across Article <-> HN mode switches so exact scroll position survives.
            ScrollView {
                VStack(spacing: 0) {
                    if showBrandMasthead {
                        ArticlePublicationMastheadView(
                            domain: mastheadDomain,
                            sourceType: currentItem.sourceType,
                            publicationTitle: mastheadTitle,
                            theme: theme,
                            onSurfacePolarityChanged: { if resolvedMastheadIsDarkSurface != $0 { resolvedMastheadIsDarkSurface = $0 } },
                            onSiteNameResolved: { if resolvedMastheadSiteName != $0 { resolvedMastheadSiteName = $0 } }
                        )
                    }
                    let stackBaseSpacing = readerStackBaseSpacing()
                    // Exact-height virtualized VStack: every above-viewport block reserves its exact
                    // TextKit 2 / ImageAspectRatioCache pixel height on Frame 0 (zero LazyVStack 70pt
                    // estimate lurches on first swipe), while keeping only ~29 UITextViews materialized.
                    VStack(alignment: .leading, spacing: stackBaseSpacing) {
                        if isAwaitingExtraction {
                            VStack(alignment: .leading, spacing: store.appearance.paragraphSpacing(isCJKDominant: false)) {
                                articleHeader(currentItem: currentItem, isPaywallHandoff: false, showsPublicationMasthead: showBrandMasthead, mastheadTitle: mastheadTitle, isLoading: true)
                                ArticleLoadingSkeletonView(appearance: store.appearance)
                            }
                            .redacted(reason: .placeholder)
                            .allowsHitTesting(false)
                            .accessibilityRepresentation {
                                Text("Loading article").accessibilityIdentifier("reader.loading")
                            }
                        } else if isPaywallHandoff {
                            articleHeader(currentItem: currentItem, isPaywallHandoff: true, showsPublicationMasthead: showBrandMasthead, mastheadTitle: mastheadTitle)
                            ArticleReaderHeroMediaSection(
                                heroVideo: nil, heroBannerURL: heroBannerURL, articleRefererURL: articleRefererURL, heroLoadFailed: heroLoadFailed,
                                caption: ArticleEditorialMetadata.heroCaption(for: currentItem), theme: theme,
                                onPlayVideo: { activeFullScreenMedia = .video($0) },
                                onImageLoadFailed: { if !isScrolledPastMasthead { heroLoadFailed = true } },
                                onOpenFullScreenImage: { activeFullScreenMedia = .image($0, referer: articleRefererURL) }
                            )
                            PaywallPreviewHandoffSection(
                                item: currentItem, previewBlocks: previewTextBlocks, appearance: store.appearance, theme: theme,
                                displayText: { activeDisplayText(for: $0) }, onOpenOriginal: { presentWebView() },
                                onArchive: { archiveCurrentArticle() }, onRemoveFromQueue: { deleteCurrentArticle() }
                            )
                            .id("paywall_handoff_cta")
                        } else {
                            articleHeader(currentItem: currentItem, isPaywallHandoff: false, showsPublicationMasthead: showBrandMasthead, mastheadTitle: mastheadTitle)

                            if isSummaryExpanded {
                                InlineArticleSummaryCard(
                                    item: currentItem,
                                    store: store,
                                    onCollapse: {
                                        withAnimation(.snappy(duration: 0.25)) {
                                            isSummaryExpanded = false
                                        }
                                    }
                                )
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }

                            ArticleReaderHeroMediaSection(
                                heroVideo: heroVideo, heroBannerURL: heroBannerURL, articleRefererURL: articleRefererURL,
                                heroLoadFailed: heroLoadFailed, caption: ArticleEditorialMetadata.heroCaption(for: currentItem), theme: theme,
                                onPlayVideo: { activeFullScreenMedia = .video($0) },
                                onImageLoadFailed: { if !isScrolledPastMasthead { heroLoadFailed = true } },
                                onOpenFullScreenImage: { activeFullScreenMedia = .image($0, referer: articleRefererURL) }
                            )

                            if languageMode != .original && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage) {
                                ReaderTranslationUnavailableBanner(
                                    articleID: currentItem.articleID,
                                    displayBlocks: blocks,
                                    targetLanguage: targetLanguage,
                                    isOfflineMode: store.isOfflineMode,
                                    theme: theme,
                                    onRetry: { Task {
                                        translationGenerationApprovedTargetLanguage = targetLanguage
                                        await requestLiveTranslationsIfNeeded(blocks: blocks)
                                    } }
                                )
                            }

                            let isVerifiedOrLegacyFull = effectiveBodyCompleteness == .full
                            let hasSubstantialBody = isVerifiedOrLegacyFull && previewTextBlocks.count >= 5
                            let showsAccessBanner = !currentItem.isTranscriptItem && !hasSubstantialBody
                                && (currentItem.accessState != .publicFull && currentItem.accessState != .authorizedFull || !isVerifiedOrLegacyFull)
                            if showsAccessBanner {
                                AccessStateBannerView(
                                    accessState: currentItem.accessState,
                                    fallbackReason: currentItem.fallbackReason,
                                    surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                                    onOpenOriginal: { presentWebView() },
                                    onRetry: { retryExtraction(proxy: proxy) }
                                )
                            }

                            if blocks.isEmpty && !showsAccessBanner {
                                ReaderUnavailableFallbackView(
                                    theme: theme,
                                    onOpenInSafari: { presentWebView() },
                                    onRetry: { retryExtraction(proxy: proxy) }
                                )
                            } else if !blocks.isEmpty {
                                let paragraphStyleContext = ReaderParagraphStyleContext(appearance: store.appearance, systemColorScheme: systemColorScheme)
                                let blockSpacingByID = readerBlockSpacingMap(for: blocks, stackBaseSpacing: stackBaseSpacing)
                                let resolvedAudioLocator = resolvedAudioLocatorID(in: blocks, aliases: locatorAliases)
                                let scrolledAwayFromAudio = isAudioActiveOnThisArticle && audioFollowOverlayState.isScrolledAway
                                let windowHalfSpan = 6
                                let windowLower = max(0, materializedWindowCenter - windowHalfSpan)
                                let windowUpper = min(blocks.count - 1, materializedWindowCenter + windowHalfSpan)
                                let blockIndexByID = Dictionary(
                                    uniqueKeysWithValues: blocks.enumerated().map { ($1.locatorID, $0) }
                                )
                                ForEach(blocks) { block in
                                    let blockIdx = blockIndexByID[block.locatorID] ?? 0
                                    let reservedMinHeight = reservedHeights[block.locatorID] ?? 0
                                    let isInActiveWindow = blockIdx >= windowLower && blockIdx <= windowUpper
                                    let canVirtualize = !isInActiveWindow
                                        && (reservedMinHeight > 0 || blockIdx > windowUpper)
                                        && resolvedAudioLocator != block.locatorID
                                        && citationFlashLocatorID != block.locatorID
                                    VStack(alignment: .leading, spacing: 0) {
                                        if canVirtualize {
                                            Color.clear
                                                .frame(maxWidth: .infinity)
                                                .frame(height: reservedMinHeight > 0 ? reservedMinHeight : 88)
                                        } else {
                                            let blockAnnotations = annotationsByLocator[block.locatorID] ?? []
                                            let annotation = blockAnnotations.first
                                            let blockSpacing = blockSpacingByID[block.locatorID] ?? .zero
                                            let isAudioActive = resolvedAudioLocator == block.locatorID
                                            let isCenteredAudioPreview = scrolledAwayFromAudio && (centeredBlockLocatorID ?? scrollMetrics.centeredLocatorID) == block.locatorID && !isAudioActive
                                            ReaderContentBlockView(
                                                block: block, languageMode: languageMode, targetLanguage: targetLanguage,
                                                articleDetectedLanguage: detectedArticleLanguage, contentVersion: articleContentVersion, locatorAliases: locatorAliases,
                                                appearance: store.appearance, annotation: annotation, paragraphAnnotations: blockAnnotations,
                                                isAudioPlayingBlock: isAudioActive, isPlayingAudio: isAudioActiveOnThisArticle && store.audioPlayer.isPlaying,
                                                audioTickState: isAudioActive ? store.audioPlayer.tickState : nil, isCenteredAudioPreview: isCenteredAudioPreview,
                                                followsSpokenLine: followsAudioPlayback && !findController.isNavigatorVisible,
                                                originalSearchMatchRanges: findController.matchRanges(for: block.locatorID, track: .original),
                                                activeOriginalSearchMatchRange: findController.activeMatchRange(for: block.locatorID, track: .original),
                                                translationSearchMatchRanges: findController.matchRanges(for: block.locatorID, track: .translation),
                                                activeTranslationSearchMatchRange: findController.activeMatchRange(for: block.locatorID, track: .translation),
                                                isCitationFlash: citationFlashLocatorID == block.locatorID,
                                                onQuickHighlight: { anchor, color, style in
                                                    let targetItem = ensurePersistedLibraryItem()
                                                    let matched = ReaderAnnotationMatcher.matchingAnnotation(in: annotationsForBlock(itemID: targetItem.id, locatorID: block.locatorID), anchor: anchor, selectedQuote: anchor.quotedText)
                                                    _ = store.upsertAnchoredAnnotation(item: targetItem, anchor: anchor, noteBody: matched?.noteBody ?? "", color: color, presentationStyle: style)
                                                },
                                                onEditNote: { activeSheet = .annotationEditor(block: block, anchor: $0, selectedQuote: $1) },
                                                onCopyText: {
                                                    #if canImport(UIKit)
                                                    let quoted = annotation?.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                                    UIPasteboard.general.string = quoted.isEmpty ? activeDisplayText(for: block) : quoted
                                                    ClipboardLinkPromptModifier.markInternalCopyHandled()
                                                    #endif
                                                    showToast(icon: "doc.on.doc", message: String(localized: "Copied passage"))
                                                },
                                                onAskFolio: { activeSheet = .folio(selectedBlock: block, selectedQuote: $0, initialPrompt: nil) },
                                                onRemoveHighlight: { if let annotation { removeHighlightWithUndo(annotation) } },
                                                onChangeHighlightColor: { store.updateAnnotationColor(id: $0.id, color: $1) },
                                                onChangeHighlightStyle: { store.updateAnnotationStyle(id: $0.id, style: $1) },
                                                onRemoveSpecificHighlight: { removeHighlightWithUndo($0) },
                                                onListenFromHere: {
                                                    followsAudioPlayback = true
                                                    startAudio(startingAt: block.locatorID, expandPlayer: false, blocks: blocks)
                                                },
                                                onOpenFullScreen: { activeFullScreenMedia = .image($0, referer: articleRefererURL) },
                                                tableData: ArticleDocumentProjectionCache.shared.tableData(for: currentItem.articleID, locatorID: block.locatorID),
                                                codeLanguage: ArticleDocumentProjectionCache.shared.codeLanguage(for: currentItem.articleID, locatorID: block.locatorID),
                                                articleRefererURL: articleRefererURL, isDeviceOffline: store.isOfflineMode, paragraphStyleContext: paragraphStyleContext,
                                                extraTopSpacing: CGFloat(blockSpacing.top), extraBottomSpacing: CGFloat(blockSpacing.bottom)
                                            )
                                            .frame(minHeight: reservedMinHeight > 0 ? reservedMinHeight : nil, alignment: .top)
                                        }
                                    }
                                    .id(block.locatorID)
                                }
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.horizontal, store.appearance.marginWidth.horizontalPadding)
                    .padding(.top, DesignTokens.Spacing.lg)
                    .padding(.bottom, 120)
                    .frame(maxWidth: 740, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .environment(\.openURL, OpenURLAction { url in
                        let isCanonicalSelf = url.absoluteString == currentItem.canonicalURL
                            || (!currentItem.canonicalURL.isEmpty
                                && ReaderPodAppStore.normalizedCanonicalURLKey(url.absoluteString)
                                    == ReaderPodAppStore.normalizedCanonicalURLKey(currentItem.canonicalURL))
                        guard let s = url.scheme?.lowercased(), s == "http" || s == "https",
                              !isCanonicalSelf,
                              let saved = store.saveURL(url.absoluteString, silentDuplicateBanner: true)?.item else {
                            return .systemAction
                        }
                        dismissFindAndKeyboardForNavigation()
                        pushedReaderArticle = saved
                        return .handled
                    })
                }
            }
            .scrollPosition(scrollPositionBinding, anchor: .center)
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.05) { visibleIDs in
                updateVisibleBlocks(visibleIDs, blocks: blocks)
            }
            .readerPodSoftScrollEdges(hideTopEdge: showBrandMasthead && !isScrolledPastMasthead && isArticleMode)
            .toolbarColorScheme(
                (isArticleMode && showBrandMasthead && !isScrolledPastMasthead)
                    ? (effectiveMastheadIsDarkSurface(for: currentItem) ? .dark : .light)
                    : theme.preferredColorScheme,
                for: .navigationBar
            )
            .onScrollGeometryChange(for: ReaderViewportScrollSnapshot.self) { geo in
                let minOffsetY = -geo.contentInsets.top
                let maxOffsetY = max(minOffsetY, geo.contentSize.height + geo.contentInsets.bottom - geo.containerSize.height)
                let scrollRange = max(0, maxOffsetY - minOffsetY)
                let scrollProgress = scrollRange > 80 ? (geo.contentOffset.y - minOffsetY) / scrollRange : 1.0
                let isNearEnd = geo.contentSize.height > 0 && scrollProgress >= 0.90
                let overscroll = max(0, geo.contentOffset.y - maxOffsetY)
                return ReaderViewportScrollSnapshot(
                    isNearEnd: isNearEnd,
                    overscroll: (overscroll * 2).rounded() / 2,
                    isScrolledPastTop: (geo.contentOffset.y - minOffsetY) >= 48,
                    viewportHeight: (geo.containerSize.height / 10).rounded() * 10,
                    containerWidth: geo.containerSize.width.rounded()
                )
            } action: { _, snapshot in
                if snapshot.viewportHeight > 0 && abs(scrollMetrics.viewportHeight - snapshot.viewportHeight) >= 10 {
                    scrollMetrics.viewportHeight = snapshot.viewportHeight
                }
                if snapshot.containerWidth > 0 && abs(scrollPositionBox.containerWidth - snapshot.containerWidth) >= 2 {
                    scrollPositionBox.containerWidth = snapshot.containerWidth
                    premeasurePrefixForAnchor(blocks: blocks, anchorIndex: materializedWindowCenter, currentItem: currentItem)
                }
                guard !isShowingAuthorDetail && pushedReaderArticle == nil else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let isAnchorLocked = scrollMetrics.anchorCoordinator.isLocked(now: now)
                let newScrollOffsetY: CGFloat = snapshot.isScrolledPastTop ? 64 : 0
                let scrollTopChanged: Bool
                if isAnchorLocked && !snapshot.isScrolledPastTop && scrollMetrics.scrollOffsetY >= 48 {
                    // Protect mid-article scrollOffsetY from Frame-0 initialRestore y=0 clobbering.
                    scrollTopChanged = false
                } else {
                    scrollTopChanged = newScrollOffsetY != scrollMetrics.scrollOffsetY
                    scrollMetrics.scrollOffsetY = newScrollOffsetY
                    if snapshot.isScrolledPastTop != isScrolledPastMasthead { isScrolledPastMasthead = snapshot.isScrolledPastTop }
                }
                if scrollTopChanged && !isAnchorLocked {
                    recomputeViewportAnchors(blocks: blocks)
                }
                if snapshot.isNearEnd != bottomPillState.isNearArticleEnd {
                    scrollMetrics.isNearArticleEnd = snapshot.isNearEnd
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { bottomPillState.isNearArticleEnd = snapshot.isNearEnd }
                    if snapshot.isNearEnd, blocks.count <= 4, let lastBlock = blocks.last {
                        scrollMetrics.activeLocatorID = lastBlock.locatorID; scrollMetrics.pendingProgressBlock = lastBlock
                        if !scrollMetrics.isScrolling { flushPendingReadingProgress(blocks: blocks) }
                    }
                }
                let nextOverscroll = scrollMetrics.isDraggingScroll ? snapshot.overscroll : 0
                if bottomPillState.bottomOverscroll != nextOverscroll { bottomPillState.bottomOverscroll = nextOverscroll }
                let shouldArm = scrollMetrics.isDraggingScroll && snapshot.overscroll >= 84 && !store.audioPlayer.hasActiveSession
                if shouldArm != bottomPillState.isArmedForNextArticle {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { bottomPillState.isArmedForNextArticle = shouldArm }
                }
            }
            .onScrollPhaseChange { oldPhase, newPhase in
                scrollMetrics.isDraggingScroll = (newPhase == .interacting)
                scrollMetrics.isScrolling = (newPhase != .idle)
                if newPhase == .idle { flushPendingReadingProgress() }
                if newPhase == .interacting || newPhase == .decelerating {
                    scrollMetrics.anchorSettleTask?.cancel()
                    scrollMetrics.anchorSettleTask = nil
                    scrollMetrics.anchorCoordinator.handleUserInteractionStarted()
                }
                if newPhase == .interacting, isAudioActiveOnThisArticle {
                    followsAudioPlayback = false
                    syncAudioFollowOverlayState(blocks: blocks)
                }
                guard oldPhase == .interacting && newPhase != .interacting else { return }
                if bottomPillState.isArmedForNextArticle && !store.audioPlayer.hasActiveSession {
                    bottomPillState.isArmedForNextArticle = false; bottomPillState.bottomOverscroll = 0
                    flushPendingReadingProgress(force: true, blocks: blocks); openNextArticle()
                } else if bottomPillState.bottomOverscroll > 0 {
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) { bottomPillState.bottomOverscroll = 0 }
                }
            }
            .opacity(isArticleMode ? 1 : 0)
            .allowsHitTesting(isArticleMode)
            .accessibilityHidden(!isArticleMode)

            if !isArticleMode {
                hackerNewsDiscussionContent
                    .toolbarColorScheme(theme.preferredColorScheme, for: .navigationBar)
            }

            // Bottom Overlay: Toast / Mini Player / Floating Pills
            VStack(spacing: 10) {
                if let toast = toastState {
                    DiscoverDarkToastBar(
                        systemImage: toast.icon, message: toast.message, undoTitle: toast.undoActionTitle,
                        onUndo: toast.undoKind.map { kind in
                            {
                                switch kind {
                                case .restoreState: store.performUndo()
                                case .restoreAnnotation(let ann):
                                    if !store.annotations.contains(where: { $0.id == ann.id }) { store.annotations.insert(ann, at: 0) }
                                case .removeSavedItem(let savedID):
                                    let snapshot = liveItem
                                    store.deleteItem(savedID)
                                    if previewItem?.id == savedID { var reverted = snapshot; reverted.state = .inbox; previewItem = reverted }
                                }
                                withAnimation(.snappy) { toastState = nil }
                            }
                        }
                    )
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if !findController.isNavigatorVisible {
                    if store.audioPlayer.hasActiveSession {
                        ReaderJumpToPlayingOverlay(
                            state: audioFollowOverlayState,
                            activeAudioLocatorID: activeAudioLocatorID
                        ) { activeID in
                            jumpToPlayingBlock(activeID, proxy: proxy)
                        }
                        AudioMiniPlayerView(controller: store.audioPlayer) {
                            store.audioPlayer.isExpandedPlayerPresented = true
                            activeSheet = .audioPlayer
                        }
                        .padding(.horizontal, 14)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else if !isAwaitingExtraction && isArticleMode {
                        bottomFloatingPills
                    }
                }
            }
            .padding(.bottom, 10)
        }
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                relatedNotesFloatingOverlay(
                    showBrandMasthead: showBrandMasthead,
                    isAwaitingExtraction: isAwaitingExtraction
                )
                hnDualCoreHeaderSwitcher
            }
        }
    }

    private func applyReaderLifecycleModifiers<Content: View>(
        to content: Content,
        proxy: ScrollViewProxy,
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        isAwaitingExtraction: Bool
    ) -> some View {
        let findKey = findSnapshotKey(for: currentItem, blockCount: blocks.count)
        let translationTaskKey = "\(readerArticleTaskKey)|\(languageMode.rawValue)|\(targetLanguage.rawValue)|\(translationGenerationApprovedTargetLanguage?.rawValue ?? "none")|\(blocks.count)|\(hasCompletedExtractionCheck)"
        return content
            .readerNativeFindHost(controller: findController)
            .task(id: findKey) {
                guard findController.isNavigatorVisible else { return }
                refreshFindSnapshot(blocks: blocks)
            }
            .task(id: notebookRecallTaskKey) { await runNotebookRecall() }
            .task(id: hnLookupTaskKey) { await runHNLookupIfEligible() }
            .task(id: translationTaskKey) { await requestLiveTranslationsIfNeeded(blocks: blocks) }
            .task(id: readerArticleTaskKey) {
                let taskKey = readerArticleTaskKey
                guard !ReaderLoadingFixture.isActive, completedExtractionTaskKey != taskKey else { return }
                isSummaryExpanded = false
                heroLoadFailed = false
                await runContentExtraction(taskKey: taskKey, forceResetAnchors: false, proxy: proxy)
            }
            .onAppear {
                depthLease.acquire(store: store)
                refreshAuthorIdentityState()
                prefetchUpcomingArticleImages(blocks: blocks)
                findController.preferredStartLocatorProvider = {
                    scrollMetrics.centeredLocatorID ?? scrollMetrics.firstVisibleLocatorID ?? scrollMetrics.activeLocatorID
                }
                findController.onNavigateToMatch = { match in
                    if let matchIdx = displayBlocks.firstIndex(where: { $0.locatorID == match.locatorID }) {
                        premeasurePrefixForAnchor(blocks: displayBlocks, anchorIndex: matchIdx)
                        var tx = Transaction()
                        tx.disablesAnimations = true
                        withTransaction(tx) { materializedWindowCenter = matchIdx }
                    }
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(match.locatorID, anchor: .center) }
                }
                if !didApplyDefaultReaderMode {
                    didApplyDefaultReaderMode = true
                    if !blocks.isEmpty && !Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks) {
                        applyInitialTranslationMode(blocks: blocks)
                    }
                    restoreSavedReadingPositionIfNeeded(
                        proxy: proxy,
                        blocks: blocks,
                        isAwaitingExtraction: isAwaitingExtraction
                    )
                }
                syncAudioFollowOverlayState(blocks: blocks)
                if let pending = store.pendingJumpLocatorID {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending, proxy: proxy)
                }
                if store.audioPlayer.isExpandedPlayerPresented, activeSheet == nil {
                    activeSheet = .audioPlayer
                }
            }
            .onDisappear {
                flushPendingReadingProgress(force: true)
                dismissFindAndKeyboardForNavigation()
                // Keep `activeReaderDepth` stable when pushing AuthorDetailView / similar article
                // so interactive swipe-back never thrashes root TabView layout.
                if !isShowingAuthorDetail && pushedReaderArticle == nil {
                    scrollMetrics.anchorSettleTask?.cancel()
                    scrollMetrics.anchorSettleTask = nil
                    scrollMetrics.anchorCoordinator.cancelLock()
                    openTracker.cancelIfPending(isOffline: store.isOfflineMode)
                    depthLease.release(isShowingAuthorDetail: isShowingAuthorDetail, hasPushedSimilar: pushedReaderArticle != nil)
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID)
                    imagePrefetchCoordinator.reset()
                    if activeFullScreenMedia == nil { activeSheet = nil }
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background || newPhase == .inactive {
                    flushPendingReadingProgress(force: true)
                    LiveTranslationCache.shared.scheduleFlushPendingPersistence()
                    Task { await ImageAspectRatioCache.shared.flushPendingPersistence() }
                }
            }
            .onChange(of: isShowingAuthorDetail) { wasShowing, isShowing in
                if isShowing { dismissFindAndKeyboardForNavigation() }
                if wasShowing && !isShowing { refreshAuthorIdentityState() }
            }
            .onChange(of: readerArticleTaskKey) { oldArticleID, _ in LiveTranslationCache.shared.cancelArticleTranslation(articleID: oldArticleID) }
            .onChange(of: item.id) { _, _ in
                previewItem = nil; completedExtractionTaskKey = nil; didApplyDefaultReaderMode = false; hasRestoredSavedPosition = false
                isScrolledPastMasthead = false; heroLoadFailed = false
                dismissFindAndKeyboardForNavigation(); findController.clearResults()
                scrollMetrics.resetForNewArticle(); scrollPositionBox.reset(); scrollPositionSyncToken &+= 1; materializedWindowCenter = 0
                bottomPillState.reset(); audioFollowOverlayState.reset(); imagePrefetchCoordinator.reset(); hnStore.resetForNewArticle()
                centeredBlockLocatorID = nil; firstVisibleBlockLocatorID = nil; resolvedMastheadSiteName = nil
                resetRelatedNotesState()
                let nextItem = liveItem
                _ = hnStore.hydrateFromMemoryCache(url: nextItem.canonicalURL)
                let nextBlocks = Self.computeDisplayBlocks(for: nextItem)
                let nextAwaiting = Self.resolveAwaitingExtraction(
                    for: nextItem,
                    blocks: nextBlocks,
                    isExtractingContent: false,
                    hasCompletedExtractionCheck: false
                )
                hydratePersistedLanguageStateForCurrentArticle(blocks: nextBlocks)
                refreshAuthorIdentityState(); prefetchUpcomingArticleImages(blocks: nextBlocks)
                if !nextBlocks.isEmpty && !Self.isPlaceholderOnlyBlocks(for: nextItem, blocks: nextBlocks) {
                    applyInitialTranslationMode(blocks: nextBlocks)
                    restoreSavedReadingPositionIfNeeded(
                        proxy: proxy,
                        blocks: nextBlocks,
                        isAwaitingExtraction: nextAwaiting
                    )
                }
            }
            .onChange(of: blocks.count) { _, newCount in
                prefetchUpcomingArticleImages(blocks: blocks)
                if newCount > 0 && !Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks) {
                    if languageMode == .original && !hasUserDisabledTranslation {
                        applyInitialTranslationMode(blocks: blocks)
                    }
                    if !hasRestoredSavedPosition && scrollMetrics.scrollOffsetY < 48 {
                        restoreSavedReadingPositionIfNeeded(
                            proxy: proxy,
                            blocks: blocks,
                            isAwaitingExtraction: isAwaitingExtraction
                        )
                    }
                }
            }
            .onChange(of: store.audioPlayer.isExpandedPlayerPresented) { _, isPresented in
                if isPresented {
                    if case .audioPlayer = activeSheet {} else { activeSheet = .audioPlayer }
                } else if case .audioPlayer = activeSheet {
                    activeSheet = nil
                }
            }
            .onChange(of: store.pendingJumpLocatorID) { _, newTarget in
                if let newTarget {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: newTarget, proxy: proxy)
                }
            }
            .onChange(of: languageMode) { _, newMode in
                if newMode == .original {
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: targetLanguage)
                } else {
                    Task { await requestLiveTranslationsIfNeeded() }
                }
                if isAudioActiveOnThisArticle, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: newMode != .original, targetLanguage: targetLanguage)
                }
                preserveReadingAnchor(proxy: proxy, reason: .languageModeSwitch)
            }
            .onChange(of: targetLanguage) { oldLang, newLang in
                handleTargetLanguageChange(oldLang: oldLang, newLang: newLang, proxy: proxy)
            }
            .onChange(of: appearanceLayoutKey) { _, _ in preserveReadingAnchor(proxy: proxy, reason: .appearanceChange) }
            .onChange(of: isAudioActiveOnThisArticle) { _, isActive in
                if isActive { followsAudioPlayback = true }
                syncAudioFollowOverlayState(blocks: blocks)
            }
            .onChange(of: followsAudioPlayback) { _, _ in syncAudioFollowOverlayState(blocks: blocks) }
            .onChange(of: store.audioPlayer.activeLocatorID) { _, _ in
                syncAudioFollowOverlayState(blocks: blocks)
                guard followsAudioPlayback, !findController.isNavigatorVisible,
                      let resolvedAudioLocator = activeAudioLocatorID,
                      !scrollMetrics.visibleLocatorIDs.contains(resolvedAudioLocator) else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(resolvedAudioLocator, anchor: .top)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("readerpod.audio.highlightActivePassage"))) { handleHeadphoneHighlightNotification($0) }
    }

    private func applyReaderPresentationModifiers<Content: View>(
        to content: Content,
        proxy: ScrollViewProxy,
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        canRunFull: Bool,
        isAwaitingExtraction: Bool
    ) -> some View {
        let isArticleMode = hnStore.readerMode == .article
        return content
            .toolbar {
                if !isAwaitingExtraction && canRunFull && isArticleMode {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .folio(selectedBlock: nil, selectedQuote: nil, initialPrompt: nil)
                        } label: {
                            Text("Ask").font(.subheadline.weight(.semibold))
                        }
                        .accessibilityLabel("Ask Folio about this article")
                        .accessibilityIdentifier("reader.toolbar.folio")
                    }
                    if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !isAwaitingExtraction {
                        if isArticleMode, canRunFull, LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage) {
                            readerTranslateButton(currentItem: currentItem, blocks: blocks)
                        }
                        if !isBookmarked { readerBookmarkButton }
                        if isArticleMode, canRunFull { readerPlayButton(currentItem: currentItem, blocks: blocks) }
                        readerMoreMenuButton(currentItem: currentItem, blocks: blocks, isArticleMode: isArticleMode)
                    }
                }
            }
            .navigationDestination(isPresented: $isShowingAuthorDetail) {
                readerAuthorDetailDestination()
            }
            .navigationDestination(item: $pushedReaderArticle) { article in
                if article.isTranscriptItem {
                    TranscriptReaderView(item: article, store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                } else {
                    ArticleReaderView(item: article, store: store)
                }
            }
            .sheet(item: $activeSheet, onDismiss: handleReaderSheetDismiss) { sheet in
                readerSheetContent(for: sheet, proxy: proxy)
            }
            .environment(\.readerMediaZoomNamespace, mediaZoomNamespace)
            .fullScreenCover(item: $activeFullScreenMedia) { media in
                readerFullScreenMediaContent(for: media)
            }
    }

    // MARK: - Top-Right Listen Button (Speaker Iconography Contract)

    @ViewBuilder
    private func readerPlayButton(currentItem: LibraryItemViewModel, blocks: [ContentBlock]) -> some View {
        let isActiveOnArticle = isAudioActiveOnThisArticle
        let isOverDarkMasthead = !isScrolledPastMasthead && effectiveMastheadIsDarkSurface(for: currentItem)
        ReaderListenToolbarButton(
            isPlaying: isActiveOnArticle && store.audioPlayer.isPlaying,
            isBuffering: isActiveOnArticle && store.audioPlayer.isBuffering,
            isSessionActiveOnArticle: isActiveOnArticle,
            isDarkSurface: isOverDarkMasthead || effectiveThemeColorScheme == .dark
        ) {
            if isActiveOnArticle {
                store.audioPlayer.togglePlayPause()
            } else {
                let startLocator = currentItem.progressRatio >= 0.95
                    ? blocks.first?.locatorID
                    : (scrollMetrics.activeLocatorID ?? scrollMetrics.centeredLocatorID)
                startAudio(startingAt: startLocator, expandPlayer: false, blocks: blocks)
            }
        }
    }

    // MARK: - Top-Right Translate Button (Visible-Only Spinner Contract)

    private func readerTranslateButton(currentItem: LibraryItemViewModel, blocks: [ContentBlock]) -> some View {
        let activelyTranslating = isActivelyTranslatingThisArticle
        if activelyTranslating { _ = firstVisibleBlockLocatorID }
        let hasVisibleUntranslated = activelyTranslating && scrollMetrics.hasVisibleUntranslatedProse(
            blocks: blocks,
            targetLanguage: targetLanguage,
            fallbackLocatorID: scrollMetrics.firstVisibleLocatorID ?? scrollMetrics.activeLocatorID
        )
        let isOverDarkMasthead = !isScrolledPastMasthead && effectiveMastheadIsDarkSurface(for: currentItem)
        return ReaderTranslateToolbarButton(
            articleLanguage: detectedArticleLanguage,
            isTranslating: hasVisibleUntranslated,
            isTranslated: languageMode != .original,
            globalAutoTranslate: store.languagePreferences.autoTranslateArticles,
            isOverDarkMasthead: isOverDarkMasthead,
            displayMode: $languageMode,
            onToggleTranslate: { toggleOrStopTranslation() },
            onSelectMode: { mode in
                if mode != .original {
                    ReaderTranslationPolicy.setPreferredTranslationLayout(mode)
                }
                applyUserLanguageModeSelection(mode, authorizeGeneration: mode != .original)
            },
            onSelectTargetLanguage: { lang in
                store.languagePreferences.preferredReadLanguage = lang
                if !LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: lang) {
                    applyUserLanguageModeSelection(.original, targetLanguageOverride: lang, authorizeGeneration: false)
                } else if languageMode == .original {
                    applyUserLanguageModeSelection(
                        ReaderTranslationPolicy.preferredTranslationLayout,
                        targetLanguageOverride: lang,
                        authorizeGeneration: true
                    )
                } else {
                    translationGenerationApprovedTargetLanguage = lang
                    store.saveArticleLanguageMode(languageMode, targetLanguage: lang, for: currentItem)
                }
            }
        )
    }

    // MARK: - Bottom Floating Control (End-of-Article Continuous Spring More like this -> Next)

    private var bottomFloatingPills: some View {
        ReaderBottomFloatingPills(
            state: bottomPillState,
            onMoreLikeThis: { activeSheet = .similar },
            onNextArticle: { flushPendingReadingProgress(force: true); openNextArticle() }
        )
    }

    var canRunFullArticleFeatures: Bool { Self.canRunFullArticleFeatures(for: liveItem, blocks: displayBlocks) }
    var canRunProseFeature: Bool {
        liveItem.accessState != .fetchFailed && liveItem.accessState != .unsupportedFormat && displayBlocks.contains { !["image", "cover", "video", "divider"].contains($0.blockType) && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText) }
    }

    func requestLiveTranslationsIfNeeded(blocks precomputedBlocks: [ContentBlock]? = nil) async {
        guard ReaderTranslationPolicy.allowsTranslationGenerationRequest(
            translationGenerationApproved: translationGenerationApprovedTargetLanguage == targetLanguage,
            languageMode: languageMode,
            needsTranslation: LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
        ) else { return }
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? Self.computeDisplayBlocks(for: currentItem)
        guard Self.canRunFullArticleFeatures(for: currentItem, blocks: blocks),
              !Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks) else { return }
        let anchorIdx = scrollMetrics.translationAnchorIndex(
            blocks: blocks,
            fallbackLocatorID: scrollMetrics.firstVisibleLocatorID ?? scrollMetrics.activeLocatorID
        )
        let priorityLocator = blocks.indices.contains(anchorIdx)
            ? blocks[anchorIdx].locatorID
            : nil
        await LiveTranslationCache.shared.requestArticleTranslation(
            articleID: currentItem.articleID,
            blocks: blocks,
            targetLanguage: targetLanguage,
            articleTitle: currentItem.title,
            priorityLocatorID: priorityLocator,
            sourceLanguage: detectedArticleLanguage
        )
    }

    @MainActor
    private func runContentExtraction(taskKey: String, forceResetAnchors: Bool, proxy: ScrollViewProxy) async {
        hasCompletedExtractionCheck = false
        let initialItem = liveItem
        let initialBlocks = Self.computeDisplayBlocks(for: initialItem)
        let initialProseCount = initialBlocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count
        let initialBodyCompleteness = resolvedBodyCompleteness(for: initialItem, blocks: initialBlocks)
        let initialAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: initialItem.accessState, bodyCompleteness: initialBodyCompleteness,
            importStatus: initialItem.importStatus, proseBlockCount: initialProseCount,
            isTranscriptOrMedia: initialItem.isTranscriptItem
        )
        let startedWithPlaceholder = forceResetAnchors || initialAction == .showSkeletonAndFetchFull || initialBlocks.isEmpty || Self.isPlaceholderOnlyBlocks(for: initialItem, blocks: initialBlocks)
        openTracker.beginOpen(item: initialItem, startedWithPlaceholder: startedWithPlaceholder, isOffline: store.isOfflineMode)
        if startedWithPlaceholder { isExtractingContent = true }
        if store.items.contains(where: { $0.id == initialItem.id }) {
            await store.ensureExtractedIfPlaceholder(for: initialItem.id)
        } else {
            previewItem = await store.extractPreviewItem(initialItem)
        }
        guard !Task.isCancelled else {
            openTracker.cancelIfPending(isOffline: store.isOfflineMode)
            return
        }
        isExtractingContent = false
        hasCompletedExtractionCheck = true
        completedExtractionTaskKey = taskKey
        refreshAuthorIdentityState()
        let updatedItem = liveItem
        let resolvedBlocks = Self.computeDisplayBlocks(for: updatedItem)
        openTracker.recordUnexpectedReplaceIfNeeded(
            startedWithPlaceholder: startedWithPlaceholder, initialItem: initialItem, updatedItem: updatedItem,
            preservedScrollAnchor: scrollMetrics.activeLocatorID != nil || scrollMetrics.firstVisibleLocatorID != nil, isOffline: store.isOfflineMode
        )
        let placeholderNow = Self.isPlaceholderOnlyBlocks(for: updatedItem, blocks: resolvedBlocks)
        if startedWithPlaceholder && (forceResetAnchors || resolvedBlocks.isEmpty || placeholderNow) {
            scrollMetrics.resetForNewArticle(); centeredBlockLocatorID = nil; firstVisibleBlockLocatorID = nil
        }
        syncAudioFollowOverlayState(blocks: resolvedBlocks)
        if !resolvedBlocks.isEmpty && !placeholderNow {
            applyInitialTranslationMode(blocks: resolvedBlocks)
            if !hasRestoredSavedPosition {
                restoreSavedReadingPositionIfNeeded(proxy: proxy, blocks: resolvedBlocks, isAwaitingExtraction: false)
            }
        }
        await openTracker.completeAfterExtraction(item: updatedItem, blocks: resolvedBlocks, hasPlaceholderOnly: placeholderNow, isOffline: store.isOfflineMode)
        if languageMode == .bilingual || languageMode == .fullTranslation { await requestLiveTranslationsIfNeeded(blocks: resolvedBlocks) }
    }

    private func retryExtraction(proxy: ScrollViewProxy) {
        guard !isExtractingContent else { return }
        completedExtractionTaskKey = nil
        Task { @MainActor in await runContentExtraction(taskKey: readerArticleTaskKey, forceResetAnchors: true, proxy: proxy) }
    }

    private func flushPendingReadingProgress(force: Bool = false, blocks precomputedBlocks: [ContentBlock]? = nil) {
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? Self.computeDisplayBlocks(for: currentItem)
        let placeholderOnly = Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks)
        guard !blocks.isEmpty, !placeholderOnly else {
            scrollMetrics.pendingProgressBlock = nil
            return
        }

        // Top-of-article exit guard: when the user is at the top of the article (`scrollOffsetY < 48`)
        // and not at the end of a short article, never flush synthetic `blk_2` from `blockFrames` as progress.
        if scrollMetrics.scrollOffsetY < 48 && !scrollMetrics.isNearArticleEnd {
            scrollMetrics.pendingProgressBlock = nil
            // User deliberately scrolled back to the top after a mid-article restore: anchor the persisted
            // position on the first block (never restorable) while keeping overall completion ratio intact.
            if hasRestoredSavedPosition && scrollMetrics.lastPersistedProgressRatio > 0, let firstBlock = blocks.first {
                scrollMetrics.lastPersistedProgressRatio = 0
                let retainedRatio = currentItem.progressRatio
                store.updateReadingProgress(itemID: currentItem.id, locatorID: firstBlock.locatorID, ratio: retainedRatio)
                store.saveArticleReadingProgress(for: currentItem, locatorID: firstBlock.locatorID, ratio: retainedRatio)
            }
            return
        }

        let effectiveBlock: ContentBlock? = {
            if let pending = scrollMetrics.pendingProgressBlock { return pending }
            guard force,
                  let anchorID = scrollMetrics.currentReadingAnchorLocatorID(now: ProcessInfo.processInfo.systemUptime) else {
                return nil
            }
            return blocks.first(where: { $0.locatorID == anchorID })
        }()
        guard let block = effectiveBlock else { return }
        scrollMetrics.activeLocatorID = block.locatorID
        let effectiveBodyCompleteness = resolvedBodyCompleteness(for: currentItem, blocks: blocks)
        let canComplete = BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
            bodyCompleteness: effectiveBodyCompleteness, accessState: currentItem.accessState, isTranscriptItem: currentItem.isTranscriptItem
        )
        guard currentItem.sourceType != .podcast, currentItem.sourceType != .youtube, canComplete,
              let idx = blocks.firstIndex(where: { $0.id == block.id }) else {
            scrollMetrics.pendingProgressBlock = nil
            return
        }
        let ratio = (scrollMetrics.isNearArticleEnd && blocks.count <= 4) ? 1.0 : min(1.0, Double(idx + 1) / Double(blocks.count))
        guard force || abs(ratio - scrollMetrics.lastPersistedProgressRatio) >= 0.08 || idx == blocks.count - 1 || ratio >= 0.99 else { return }
        scrollMetrics.pendingProgressBlock = nil
        scrollMetrics.lastPersistedProgressRatio = ratio
        store.updateReadingProgress(itemID: currentItem.id, locatorID: block.locatorID, ratio: ratio)
        store.saveArticleReadingProgress(for: currentItem, locatorID: block.locatorID, ratio: ratio)
    }
}

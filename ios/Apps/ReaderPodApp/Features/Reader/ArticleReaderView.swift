import ReaderPodCore
import SafariServices
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Native long-form reader (Figma `03A`–`03E`):
/// - Backed by a real UIKit `UICollectionView` (`ReaderArticleCollectionHostView`) with true
///   `dequeueReusableCell` TextKit 2 cell reuse (`ReaderParagraphCollectionCell`), reusable
///   `UIHostingConfiguration` cells (`ReaderHostedSwiftUICell`), and deterministic exact-height
///   layout (`ReaderArticleCollectionLayout`) with atomic above-viewport `contentOffsetAdjustment`.
/// - Top-left circular `<` Liquid Glass Back button & top-right Liquid Glass controls
/// - Sans-serif bold title + clickable author avatar/byline (`AuthorDetailView`) + hero editorial art
/// - Full extracted English long-form content + Original / Translated / Bilingual modes
/// - Bottom floating `More like this` pill + pull-up Next Article + dark Undo/confirmation toasts
/// - Native `UIFindInteraction` (`ReaderNativeFindHost`), `Add tags`, `Summary`, `Notebook`,
///   `Similar Articles`, `Folio`, `Appearance`, & `FullAudioPlayerSheet`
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
    #if canImport(UIKit)
    @State var scrollController = ReaderCollectionScrollController()
    #endif
    @State var initialRestoreLocatorID: String? = nil
    @State private var containerSafeAreaInsets: EdgeInsets = EdgeInsets()
    @State var followsAudioPlayback = true
    @State var audioFollowOverlayState = ReaderAudioFollowOverlayState()
    @State private var bottomPillState = ReaderBottomPillState()
    @State var firstVisibleBlockLocatorID: String? = nil
    @State private var didApplyDefaultReaderMode: Bool = false
    @State var isConfirmingDelete: Bool = false
    @State private var isExtractingContent: Bool = false
    @State var hasCompletedExtractionCheck: Bool = false
    @State private var heroLoadFailed: Bool = false
    @State var isScrolledPastMasthead: Bool = false
    @State var resolvedMastheadIsDarkSurface: Bool? = nil
    @State private var resolvedMastheadSiteName: String? = nil
    @State private var depthLease = ReaderDepthLease()
    @State var stableArticleSessionKey: String = ""
    @State private var ownedArticleIDs: Set<String> = []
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
            hasCompletedExtractionCheck: false,
            isOffline: store.isOfflineMode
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
        self._initialRestoreLocatorID = State(initialValue: restore.savedLocatorID)

        let metrics = ReaderScrollMetrics()
        if let savedLocator = restore.savedLocatorID, let savedIdx = restore.savedIndex {
            metrics.requestInitialRestore(savedLocator, ratio: restore.savedRatio)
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
        }
        self._scrollMetrics = State(initialValue: metrics)
        self._hnStore = State(initialValue: HackerNewsDiscussionStore(canonicalURL: resolvedItem.canonicalURL))
        let initialSessionKey = resolvedItem.articleID.isEmpty ? resolvedItem.id : resolvedItem.articleID
        self._stableArticleSessionKey = State(initialValue: initialSessionKey)
        self._ownedArticleIDs = State(initialValue: resolvedItem.articleID.isEmpty ? [] : [resolvedItem.articleID])

        if initialShowAppearance {
            self._activeSheet = State(initialValue: .appearance)
        } else if initialShowFolio {
            self._activeSheet = State(initialValue: .folio(selectedBlock: nil, selectedQuote: nil, initialPrompt: nil))
        } else {
            self._activeSheet = State(initialValue: nil)
        }
    }

    func preserveReadingAnchor(reason: ReaderAnchorLockReason = .languageModeSwitch) {
        let now = ProcessInfo.processInfo.systemUptime
        guard scrollMetrics.scrollOffsetY >= 48 || scrollMetrics.anchorCoordinator.isLocked(now: now),
              let preserved = scrollMetrics.currentReadingAnchorLocatorID(now: now) else { return }
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            scrollMetrics.centeredLocatorID = preserved
            scrollMetrics.activeLocatorID = preserved
        }
        #if canImport(UIKit)
        scrollController.capturePixelAnchorForUpcomingReflow(reason: reason)
        #endif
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

    private func handleArticleLinkOpen(_ url: URL, currentItem: LibraryItemViewModel) {
        let isCanonicalSelf = url.absoluteString == currentItem.canonicalURL
            || (!currentItem.canonicalURL.isEmpty
                && ReaderPodAppStore.normalizedCanonicalURLKey(url.absoluteString)
                    == ReaderPodAppStore.normalizedCanonicalURLKey(currentItem.canonicalURL))
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              !isCanonicalSelf,
              let saved = store.saveURL(url.absoluteString, silentDuplicateBanner: true)?.item else {
            #if canImport(UIKit)
            UIApplication.shared.open(url)
            #endif
            return
        }
        dismissFindAndKeyboardForNavigation()
        pushedReaderArticle = saved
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
        let openAction = Self.readerOpenAction(for: currentItem, blocks: blocks)
        let isPaywallHandoff = openAction == .showPaywallHandoff
        let isAwaitingExtraction = Self.resolveAwaitingExtraction(
            for: currentItem, blocks: blocks, isExtractingContent: isExtractingContent,
            hasCompletedExtractionCheck: hasCompletedExtractionCheck, isOffline: store.isOfflineMode
        )
        let readableBlocks = isAwaitingExtraction || openAction == .showHonestError
            || (openAction == .showSkeletonAndFetchFull && currentItem.accessState != .partialExtraction) ? [] : blocks
        let canRunFull = Self.canRunFullArticleFeatures(for: currentItem, blocks: readableBlocks)

        let scrollLayer = readerScrollContainer(
            currentItem: currentItem,
            blocks: readableBlocks,
            previewTextBlocks: isAwaitingExtraction ? [] : previewTextBlocks,
            effectiveBodyCompleteness: effectiveBodyCompleteness,
            articleRefererURL: articleRefererURL,
            isPaywallHandoff: isPaywallHandoff,
            isAwaitingExtraction: isAwaitingExtraction
        )
        let trackedLayer = applyReaderLifecycleModifiers(
            to: scrollLayer,
            currentItem: currentItem,
            blocks: readableBlocks,
            isAwaitingExtraction: isAwaitingExtraction
        )
        return applyReaderPresentationModifiers(
            to: trackedLayer,
            currentItem: currentItem,
            blocks: readableBlocks,
            canRunFull: canRunFull,
            isAwaitingExtraction: isAwaitingExtraction
        )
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
        let articleContentVersion = currentItem.contentVersion
        let annotationsByLocator = Dictionary(grouping: store.annotations(for: currentItem.id)) { ann in
            LocatorBuilder.resolveLocator(ann.locatorID, aliases: locatorAliases)
        }
        let stackBaseSpacing = readerStackBaseSpacing()
        let blockSpacingByID = readerBlockSpacingMap(for: blocks, stackBaseSpacing: stackBaseSpacing)
        let resolvedAudioLocator = resolvedAudioLocatorID(in: blocks, aliases: locatorAliases)
        let isArticleMode = hnStore.readerMode == .article
        let isVerifiedOrLegacyFull = effectiveBodyCompleteness == .full
        let hasSubstantialBody = isVerifiedOrLegacyFull && previewTextBlocks.count >= 5
        let showsAccessBanner = !currentItem.isTranscriptItem && !hasSubstantialBody
            && currentItem.accessState != .publicFull && currentItem.accessState != .authorizedFull

        let needsTranslation = LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
        let translationCache = LiveTranslationCache.shared
        let translationFailure = translationCache.failure(articleID: currentItem.articleID, targetLanguage: targetLanguage)
        let canShowTranslationBanner = languageMode != .original && needsTranslation && (
            translationFailure?.isAdmissionFailure == true
            || (
                !translationCache.isTranslating(articleID: currentItem.articleID, targetLanguage: targetLanguage)
                && (translationFailure != nil || store.isOfflineMode)
            )
        )
        let translatableBlocks = canShowTranslationBanner
            ? translationCache.viewportDescriptors(for: blocks, targetLanguage: targetLanguage).filter(\.isTranslatable)
            : []
        let hasUntranslatedParagraphs = translatableBlocks.contains { !$0.isTranslated }
        let readingTitle = currentItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasUntranslatedTitle = canShowTranslationBanner && translationFailure != nil && !readingTitle.isEmpty
            && translationCache.translatedTitle(
                for: currentItem.articleID, originalTitle: readingTitle, targetLanguage: targetLanguage
            ) == nil
            && ArticleTranslationHelper.translatedTitle(readingTitle, targetLanguage: targetLanguage) == readingTitle
        let showsTranslationBanner = canShowTranslationBanner && (hasUntranslatedParagraphs || hasUntranslatedTitle)
        let hasPartialTranslation = hasUntranslatedParagraphs && translatableBlocks.contains(where: \.isTranslated)

        let findHighlightSignature = findController.isNavigatorVisible
            ? "vis|\(findController.currentQuery)|\(findController.matchCount)|\(findController.highlightedMatchIndex ?? -1)"
            : "hidden"

        #if canImport(UIKit)
        let snapshot = ReaderArticleCollectionSnapshot(
            item: currentItem,
            store: store,
            blocks: blocks,
            previewTextBlocks: previewTextBlocks,
            languageMode: languageMode,
            targetLanguage: targetLanguage,
            detectedArticleLanguage: detectedArticleLanguage,
            articleContentVersion: articleContentVersion,
            locatorAliases: locatorAliases,
            annotationsByLocator: annotationsByLocator,
            annotationsRevision: store.annotationsRevision,
            appearance: store.appearance,
            appearanceLayoutKey: appearanceLayoutKey,
            systemColorScheme: systemColorScheme,
            effectiveThemeColorScheme: effectiveThemeColorScheme,
            mastheadDomain: mastheadDomain,
            mastheadTitle: mastheadTitle,
            showBrandMasthead: showBrandMasthead,
            isAwaitingExtraction: isAwaitingExtraction,
            isPaywallHandoff: isPaywallHandoff,
            isSummaryExpanded: isSummaryExpanded,
            heroVideo: heroVideo,
            heroBannerURL: heroBannerURL,
            articleRefererURL: articleRefererURL,
            heroLoadFailed: heroLoadFailed,
            showsTranslationBanner: showsTranslationBanner,
            hasPartialTranslation: hasPartialTranslation,
            showsAccessBanner: showsAccessBanner,
            isActivelyTranslating: isActivelyTranslatingThisArticle,
            isAudioActiveOnThisArticle: isAudioActiveOnThisArticle,
            isPlayingAudio: isAudioActiveOnThisArticle && store.audioPlayer.isPlaying,
            resolvedAudioLocator: resolvedAudioLocator,
            audioTickState: isAudioActiveOnThisArticle ? store.audioPlayer.tickState : nil,
            followsAudioPlayback: followsAudioPlayback,
            findController: findController,
            findHighlightSignature: findHighlightSignature,
            citationFlashLocatorID: citationFlashLocatorID,
            isDeviceOffline: store.isOfflineMode,
            safeAreaInsets: containerSafeAreaInsets,
            hideTopScrollEdge: showBrandMasthead && !isScrolledPastMasthead && isArticleMode,
            isReaderForegroundVisible: !isShowingAuthorDetail && pushedReaderArticle == nil,
            mediaZoomNamespace: mediaZoomNamespace,
            resolvedAuthorProfile: resolvedAuthorProfile,
            resolvedAuthorID: resolvedAuthorID,
            resolvedAuthorAvatarURL: resolvedAuthorAvatarURL,
            authorAvatarRefreshToken: authorAvatarRefreshToken,
            formattedPublishDate: formattedPublishDate,
            initialRestoreLocatorID: initialRestoreLocatorID,
            stackBaseSpacing: stackBaseSpacing,
            blockSpacingByID: blockSpacingByID,
            sessionArticleKeyOverride: stableArticleSessionKey
        )
        let callbacks = makeCollectionCallbacks(
            currentItem: currentItem,
            blocks: blocks,
            articleRefererURL: articleRefererURL,
            annotationsByLocator: annotationsByLocator
        )
        #endif

        return ZStack(alignment: .bottom) {
            theme.backgroundColor(for: systemColorScheme).ignoresSafeArea()

            // Keep Article UICollectionView mounted across Article <-> HN mode switches so exact pixel scroll position survives.
            #if canImport(UIKit)
            ReaderArticleCollectionHostView(
                snapshot: snapshot,
                callbacks: callbacks,
                scrollMetrics: scrollMetrics,
                bottomPillState: bottomPillState,
                audioFollowOverlayState: audioFollowOverlayState,
                scrollController: scrollController
            )
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            .readerPodSoftScrollEdges(hideTopEdge: showBrandMasthead && !isScrolledPastMasthead && isArticleMode)
            .toolbarColorScheme(
                (isArticleMode && showBrandMasthead && !isScrolledPastMasthead)
                    ? (effectiveMastheadIsDarkSurface(for: currentItem) ? .dark : .light)
                    : theme.preferredColorScheme,
                for: .navigationBar
            )
            .opacity(isArticleMode ? 1 : 0)
            .allowsHitTesting(isArticleMode)
            .accessibilityHidden(!isArticleMode)
            #endif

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
                        },
                        onDismiss: {
                            withAnimation(.snappy) { toastState = nil }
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
                            jumpToPlayingBlock(activeID)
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
        .onGeometryChange(for: EdgeInsets.self) { proxy in
            proxy.safeAreaInsets
        } action: { _, newInsets in
            if abs(containerSafeAreaInsets.top - newInsets.top) >= 0.5
                || abs(containerSafeAreaInsets.bottom - newInsets.bottom) >= 0.5
                || abs(containerSafeAreaInsets.leading - newInsets.leading) >= 0.5
                || abs(containerSafeAreaInsets.trailing - newInsets.trailing) >= 0.5 {
                containerSafeAreaInsets = newInsets
            }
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

    #if canImport(UIKit)
    private func makeCollectionCallbacks(
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        articleRefererURL: URL?,
        annotationsByLocator: [String: [ReaderAnnotation]]
    ) -> ReaderArticleCollectionCallbacks {
        ReaderArticleCollectionCallbacks(
            onSurfacePolarityChanged: { isDark in
                guard resolvedMastheadIsDarkSurface != isDark else { return }
                Task { @MainActor in
                    if resolvedMastheadIsDarkSurface != isDark { resolvedMastheadIsDarkSurface = isDark }
                }
            },
            onSiteNameResolved: { siteName in
                guard resolvedMastheadSiteName != siteName else { return }
                Task { @MainActor in
                    if resolvedMastheadSiteName != siteName { resolvedMastheadSiteName = siteName }
                }
            },
            onTapAuthor: {
                dismissFindAndKeyboardForNavigation()
                isShowingAuthorDetail = true
            },
            onToggleSummary: {
                withAnimation(.snappy(duration: 0.25)) { isSummaryExpanded.toggle() }
            },
            onCollapseSummary: {
                withAnimation(.snappy(duration: 0.25)) { isSummaryExpanded = false }
            },
            onToggleTranslate: { toggleOrStopTranslation() },
            onPlayVideo: { activeFullScreenMedia = .video($0) },
            onHeroImageLoadFailed: {
                guard !isScrolledPastMasthead && !heroLoadFailed else { return }
                Task { @MainActor in
                    if !isScrolledPastMasthead { heroLoadFailed = true }
                }
            },
            onOpenFullScreenImage: { activeFullScreenMedia = .image($0, referer: articleRefererURL) },
            onRetryTranslation: {
                Task {
                    translationGenerationApprovedTargetLanguage = targetLanguage
                    await requestLiveTranslationsIfNeeded(blocks: blocks, userInitiatedRetry: true)
                }
            },
            onOpenOriginal: { presentWebView() },
            onRetryExtraction: { retryExtraction() },
            onArchive: { archiveCurrentArticle() },
            onDelete: { deleteCurrentArticle() },
            onOpenLink: { url in handleArticleLinkOpen(url, currentItem: currentItem) },
            onQuickHighlight: { block, anchor, color, style in
                let targetItem = ensurePersistedLibraryItem()
                let matched = ReaderAnnotationMatcher.matchingAnnotation(
                    in: annotationsForBlock(itemID: targetItem.id, locatorID: block.locatorID),
                    anchor: anchor,
                    selectedQuote: anchor.quotedText
                )
                _ = store.upsertAnchoredAnnotation(
                    item: targetItem,
                    anchor: anchor,
                    noteBody: matched?.noteBody ?? "",
                    color: color,
                    presentationStyle: style
                )
            },
            onEditNote: { block, anchor, quote in
                activeSheet = .annotationEditor(block: block, anchor: anchor, selectedQuote: quote)
            },
            onCopyText: { block in
                let annotation = annotationsByLocator[block.locatorID]?.first
                let quoted = annotation?.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                UIPasteboard.general.string = quoted.isEmpty ? activeDisplayText(for: block) : quoted
                ClipboardLinkPromptModifier.markInternalCopyHandled()
                showToast(icon: "doc.on.doc", message: String(localized: "Copied passage"))
            },
            onAskFolio: { block, quote in
                activeSheet = .folio(selectedBlock: block, selectedQuote: quote, initialPrompt: nil)
            },
            onRemoveHighlight: { block in
                if let annotation = annotationsByLocator[block.locatorID]?.first {
                    removeHighlightWithUndo(annotation)
                }
            },
            onChangeHighlightColor: { store.updateAnnotationColor(id: $0.id, color: $1) },
            onChangeHighlightStyle: { store.updateAnnotationStyle(id: $0.id, style: $1) },
            onRemoveSpecificHighlight: { removeHighlightWithUndo($0) },
            onListenFromHere: { block in
                followsAudioPlayback = true
                startAudio(startingAt: block.locatorID, expandPlayer: false, blocks: blocks)
            },
            onActiveDisplayText: { activeDisplayText(for: $0) },
            onScrolledPastMastheadChanged: { isPast in
                if isScrolledPastMasthead != isPast {
                    isScrolledPastMasthead = isPast
                }
            },
            onVisibleTopBlockChangedForTranslation: { nextFirstVisible in
                if isActivelyTranslatingThisArticle {
                    firstVisibleBlockLocatorID = nextFirstVisible
                }
                guard languageMode != .original,
                      hasCompletedExtractionCheck,
                      translationGenerationApprovedTargetLanguage == targetLanguage else { return }
                Task { await requestLiveTranslationsIfNeeded(blocks: blocks) }
            },
            onSyncAudioFollowOverlay: { syncAudioFollowOverlayState(blocks: blocks) },
            onUserStartedScrollingDuringAudio: {
                followsAudioPlayback = false
                syncAudioFollowOverlayState(blocks: blocks)
            },
            onPrefetchImages: { prefetchUpcomingArticleImages(blocks: blocks) },
            onFlushReadingProgress: { force in flushPendingReadingProgress(force: force, blocks: blocks) },
            onOpenNextArticle: { openNextArticle() }
        )
    }
    #endif

    private func applyReaderLifecycleModifiers<Content: View>(
        to content: Content,
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        isAwaitingExtraction: Bool
    ) -> some View {
        let findKey = findSnapshotKey(for: currentItem, blockCount: blocks.count)
        let translationTaskKey = "\(readerArticleTaskKey)|\(languageMode.rawValue)|\(targetLanguage.rawValue)|\(translationGenerationApprovedTargetLanguage?.rawValue ?? "none")|\(blocks.count)|\(hasCompletedExtractionCheck)|\(store.isOfflineMode)"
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
                await runContentExtraction(taskKey: taskKey, isRetry: false)
            }
            .onAppear {
                depthLease.acquire(store: store, item: liveItem)
                if !liveItem.articleID.isEmpty {
                    ownedArticleIDs.insert(liveItem.articleID)
                }
                refreshAuthorIdentityState()
                prefetchUpcomingArticleImages(blocks: blocks)
                findController.preferredStartLocatorProvider = {
                    scrollMetrics.centeredLocatorID ?? scrollMetrics.firstVisibleLocatorID ?? scrollMetrics.activeLocatorID
                }
                findController.onNavigateToMatch = { match in
                    #if canImport(UIKit)
                    scrollController.scrollTo(itemID: match.locatorID, alignment: .center, animated: true)
                    #endif
                }
                if !didApplyDefaultReaderMode {
                    didApplyDefaultReaderMode = true
                    if !blocks.isEmpty && !Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks) {
                        applyInitialTranslationMode(blocks: blocks)
                    }
                    restoreSavedReadingPositionIfNeeded(
                        blocks: blocks,
                        isAwaitingExtraction: isAwaitingExtraction
                    )
                }
                syncAudioFollowOverlayState(blocks: blocks)
                if let pending = store.pendingJumpLocatorID {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending)
                }
                if store.audioPlayer.isExpandedPlayerPresented, activeSheet == nil {
                    activeSheet = .audioPlayer
                }
            }
            .onDisappear {
                flushPendingReadingProgress(force: true)
                LiveTranslationCache.shared.scheduleFlushPendingPersistence()
                dismissFindAndKeyboardForNavigation()
                // Keep `activeReaderDepth` stable when pushing AuthorDetailView / similar article
                // so interactive swipe-back never thrashes root TabView layout.
                if !isShowingAuthorDetail && pushedReaderArticle == nil {
                    scrollMetrics.anchorSettleTask?.cancel()
                    scrollMetrics.anchorSettleTask = nil
                    scrollMetrics.anchorCoordinator.cancelLock()
                    openTracker.cancelIfPending(isOffline: store.isOfflineMode)
                    depthLease.release(isShowingAuthorDetail: isShowingAuthorDetail, hasPushedSimilar: pushedReaderArticle != nil)
                    var candidateArticleIDs = ownedArticleIDs
                    if !item.articleID.isEmpty { candidateArticleIDs.insert(item.articleID) }
                    if !liveItem.articleID.isEmpty { candidateArticleIDs.insert(liveItem.articleID) }
                    for candidateID in candidateArticleIDs {
                        let canonical = store.canonicalArticleID(for: candidateID)
                        if !store.hasActiveReader(forArticleID: canonical) {
                            LiveTranslationCache.shared.cancelArticleTranslation(articleID: canonical)
                        }
                    }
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
            .onChange(of: liveItem.articleID) { oldArticleID, newArticleID in
                let isReconciled = !oldArticleID.isEmpty
                    && !newArticleID.isEmpty
                    && store.canonicalArticleID(for: oldArticleID) == store.canonicalArticleID(for: newArticleID)
                if isReconciled {
                    ownedArticleIDs.insert(newArticleID)
                    depthLease.updateItem(liveItem, in: store)
                    return
                }
                depthLease.updateItem(liveItem, in: store)
                let canonicalOld = store.canonicalArticleID(for: oldArticleID)
                if !canonicalOld.isEmpty && !store.hasActiveReader(forArticleID: canonicalOld) {
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: canonicalOld)
                }
                LiveTranslationCache.shared.scheduleFlushPendingPersistence()
                stableArticleSessionKey = newArticleID.isEmpty ? liveItem.id : newArticleID
                ownedArticleIDs = newArticleID.isEmpty ? [] : [newArticleID]
            }
            .onChange(of: item.id) { oldID, newID in
                if store.isSameReconciledItem(oldID, newID) {
                    let current = liveItem
                    if !current.articleID.isEmpty {
                        ownedArticleIDs.insert(current.articleID)
                    }
                    depthLease.updateItem(current, in: store)
                    return
                }
                let previousArticleIDs = ownedArticleIDs
                previewItem = nil; completedExtractionTaskKey = nil; didApplyDefaultReaderMode = false
                isScrolledPastMasthead = false; heroLoadFailed = false; initialRestoreLocatorID = nil
                dismissFindAndKeyboardForNavigation(); findController.clearResults()
                scrollMetrics.resetForNewArticle()
                bottomPillState.reset(); audioFollowOverlayState.reset(); imagePrefetchCoordinator.reset(); hnStore.resetForNewArticle()
                firstVisibleBlockLocatorID = nil; resolvedMastheadSiteName = nil
                resetRelatedNotesState()
                let nextItem = liveItem
                stableArticleSessionKey = nextItem.articleID.isEmpty ? nextItem.id : nextItem.articleID
                ownedArticleIDs = nextItem.articleID.isEmpty ? [] : [nextItem.articleID]
                depthLease.updateItem(nextItem, in: store)
                for prevID in previousArticleIDs {
                    let canonicalPrev = store.canonicalArticleID(for: prevID)
                    if canonicalPrev != store.canonicalArticleID(for: nextItem.articleID),
                       !store.hasActiveReader(forArticleID: canonicalPrev) {
                        LiveTranslationCache.shared.cancelArticleTranslation(articleID: canonicalPrev)
                    }
                }
                _ = hnStore.hydrateFromMemoryCache(url: nextItem.canonicalURL)
                let nextBlocks = Self.computeDisplayBlocks(for: nextItem)
                let nextAwaiting = Self.resolveAwaitingExtraction(
                    for: nextItem,
                    blocks: nextBlocks,
                    isExtractingContent: false,
                    hasCompletedExtractionCheck: false,
                    isOffline: store.isOfflineMode
                )
                hydratePersistedLanguageStateForCurrentArticle(blocks: nextBlocks)
                let nextRestore = Self.resolveFrameZeroRestoreState(
                    item: nextItem,
                    store: store,
                    blocks: nextBlocks,
                    isAwaitingExtraction: nextAwaiting
                )
                initialRestoreLocatorID = nextRestore.savedLocatorID
                #if canImport(UIKit)
                scrollController.resetForNewArticle(initialRestoreLocatorID: nextRestore.savedLocatorID)
                if let locator = nextRestore.savedLocatorID { scrollMetrics.requestInitialRestore(locator, ratio: nextRestore.savedRatio) }
                scrollMetrics.lastPersistedProgressRatio = nextRestore.savedRatio
                #endif
                refreshAuthorIdentityState(); prefetchUpcomingArticleImages(blocks: nextBlocks)
                if !nextBlocks.isEmpty && !Self.isPlaceholderOnlyBlocks(for: nextItem, blocks: nextBlocks) {
                    applyInitialTranslationMode(blocks: nextBlocks)
                    restoreSavedReadingPositionIfNeeded(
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
                    if scrollMetrics.canRequestInitialRestore {
                        restoreSavedReadingPositionIfNeeded(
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
                    jumpAndFlash(locatorID: newTarget)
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
                preserveReadingAnchor(reason: .languageModeSwitch)
            }
            .onChange(of: targetLanguage) { oldLang, newLang in
                handleTargetLanguageChange(oldLang: oldLang, newLang: newLang)
            }
            .onChange(of: appearanceLayoutKey) { _, _ in preserveReadingAnchor(reason: .appearanceChange) }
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
                #if canImport(UIKit)
                scrollController.scrollTo(itemID: resolvedAudioLocator, alignment: .top, animated: true)
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("readerpod.audio.highlightActivePassage"))) { handleHeadphoneHighlightNotification($0) }
    }

    private func applyReaderPresentationModifiers<Content: View>(
        to content: Content,
        currentItem: LibraryItemViewModel,
        blocks: [ContentBlock],
        canRunFull: Bool,
        isAwaitingExtraction: Bool
    ) -> some View {
        let isArticleMode = hnStore.readerMode == .article
        let showsTranslateToolbarItem = !isAwaitingExtraction
            && isArticleMode
            && canRunFull
            && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
        return content
            .toolbar {
                if !isAwaitingExtraction && canRunFull && isArticleMode {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .folio(selectedBlock: nil, selectedQuote: nil, initialPrompt: nil)
                        } label: {
                            Text("Ask").font(.subheadline.weight(.semibold))
                        }
                        .id("reader.toolbar.folio")
                        .accessibilityLabel("Ask Folio about this article")
                        .accessibilityIdentifier("reader.toolbar.folio")
                    }
                    if #available(iOS 26.0, *) { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
                }
                if showsTranslateToolbarItem {
                    ToolbarItem(placement: .topBarTrailing) {
                        readerTranslateButton(currentItem: currentItem, blocks: blocks)
                            .id("reader.toolbar.translate")
                    }
                }
                if !isAwaitingExtraction && !isBookmarked {
                    ToolbarItem(placement: .topBarTrailing) {
                        readerBookmarkButton
                            .id("reader.toolbar.bookmark")
                    }
                }
                if !isAwaitingExtraction && isArticleMode && canRunFull {
                    ToolbarItem(placement: .topBarTrailing) {
                        readerPlayButton(currentItem: currentItem, blocks: blocks)
                            .id("reader.toolbar.listen")
                    }
                }
                if !isAwaitingExtraction {
                    ToolbarItem(placement: .topBarTrailing) {
                        readerMoreMenuButton(currentItem: currentItem, blocks: blocks, isArticleMode: isArticleMode)
                            .id("reader.toolbar.more")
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
                readerSheetContent(for: sheet)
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
            targetLanguage: targetLanguage,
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
    var canRunProseFeature: Bool { canRunFullArticleFeatures }

    func requestLiveTranslationsIfNeeded(
        blocks precomputedBlocks: [ContentBlock]? = nil, userInitiatedRetry: Bool = false
    ) async {
        guard !store.isOfflineMode else { return }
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
            sourceLanguage: detectedArticleLanguage,
            userInitiatedRetry: userInitiatedRetry
        )
    }

    @MainActor
    private func runContentExtraction(taskKey: String, isRetry: Bool) async {
        hasCompletedExtractionCheck = false
        let initialItem = liveItem
        let account = LiveServicesManager.productReadLease
        let initialBlocks = Self.computeDisplayBlocks(for: initialItem)
        let initialProseCount = initialBlocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count
        let initialBodyCompleteness = resolvedBodyCompleteness(for: initialItem, blocks: initialBlocks)
        let initialAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: initialItem.accessState, bodyCompleteness: initialBodyCompleteness,
            importStatus: initialItem.importStatus, proseBlockCount: initialProseCount,
            isTranscriptOrMedia: initialItem.isTranscriptItem
        )
        let startedWithPlaceholder = isRetry || initialAction == .showSkeletonAndFetchFull || initialBlocks.isEmpty || Self.isPlaceholderOnlyBlocks(for: initialItem, blocks: initialBlocks)
        openTracker.beginOpen(item: initialItem, startedWithPlaceholder: startedWithPlaceholder, isOffline: store.isOfflineMode)
        if startedWithPlaceholder { isExtractingContent = true }
        if let resolved = store.item(for: initialItem.id) {
            await store.ensureExtractedIfPlaceholder(for: resolved.id)
        } else {
            let extracted = await store.extractPreviewItem(initialItem)
            guard !Task.isCancelled, readerArticleTaskKey == taskKey,
                  LiveServicesManager.productReadLease == account else { return }
            if store.item(for: initialItem.id) == nil { previewItem = extracted }
        }
        guard !Task.isCancelled, readerArticleTaskKey == taskKey,
              LiveServicesManager.productReadLease == account else {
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
        syncAudioFollowOverlayState(blocks: resolvedBlocks)
        let awaitingBody = Self.resolveAwaitingExtraction(for: updatedItem, blocks: resolvedBlocks, isExtractingContent: false, hasCompletedExtractionCheck: true, isOffline: store.isOfflineMode)
        if !awaitingBody && !resolvedBlocks.isEmpty && !placeholderNow {
            applyInitialTranslationMode(blocks: resolvedBlocks)
            restoreSavedReadingPositionIfNeeded(blocks: resolvedBlocks, isAwaitingExtraction: false)
        }
        await openTracker.completeAfterExtraction(item: updatedItem, blocks: resolvedBlocks, hasPlaceholderOnly: placeholderNow, isOffline: store.isOfflineMode)
        if !awaitingBody && (languageMode == .bilingual || languageMode == .fullTranslation) { await requestLiveTranslationsIfNeeded(blocks: resolvedBlocks) }
    }

    private func retryExtraction() {
        guard !isExtractingContent else { return }
        completedExtractionTaskKey = nil
        Task { @MainActor in await runContentExtraction(taskKey: readerArticleTaskKey, isRetry: true) }
    }

    private func flushPendingReadingProgress(force: Bool = false, blocks precomputedBlocks: [ContentBlock]? = nil) {
        let currentItem = liveItem
        let blocks = precomputedBlocks ?? Self.computeDisplayBlocks(for: currentItem)
        let placeholderOnly = Self.isPlaceholderOnlyBlocks(for: currentItem, blocks: blocks)
        guard !blocks.isEmpty, !placeholderOnly,
              !Self.resolveAwaitingExtraction(for: currentItem, blocks: blocks, isExtractingContent: isExtractingContent, hasCompletedExtractionCheck: hasCompletedExtractionCheck, isOffline: store.isOfflineMode) else {
            scrollMetrics.pendingProgressBlock = nil
            return
        }

        // Top-of-article exit guard: when the user is at the top of the article (`scrollOffsetY < 48`)
        // and not at the end of a short article, never flush early viewport blocks as mid-article progress.
        if scrollMetrics.scrollOffsetY < 48 && !scrollMetrics.isNearArticleEnd {
            scrollMetrics.pendingProgressBlock = nil
            if scrollMetrics.hasUserPositionedViewport && scrollMetrics.lastPersistedProgressRatio > 0, let firstBlock = blocks.first {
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

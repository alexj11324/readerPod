import ReaderPodCore
import SafariServices
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Matter-style native long-form Reader (Figma `03A`–`03E`):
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

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var privateDocumentLoadFailed = false
    @State private var showOriginalPDF = false
    @State private var originalPDFLease: LiveServicesManager.ProductReadLease?
    @State var activeSheet: ReaderActiveSheet? = nil
    @State private var activeFullScreenMedia: ReaderFullScreenMedia? = nil
    @State private var isShowingAuthorDetail: Bool = false
    @State private var isSummaryExpanded: Bool = false
    @State private var previewItem: LibraryItemViewModel? = nil
    @State var pushedSimilarArticle: LibraryItemViewModel? = nil

    @State private var languageMode: ReaderLanguageMode = .original
    @State private var translationGenerationApprovedTargetLanguage: SupportedLanguage? = nil
    @State private var hasUserDisabledTranslation: Bool = false
    @State private var detectedArticleLanguage: ArticleLanguageCode = "en"
    @State private var activeLocatorID: String?
    @State private var citationFlashLocatorID: String?

    @State private var findController = ReaderDocumentFindController()

    @State private var toastState: ReaderToastState? = nil
    @State private var scrollMetrics = ReaderScrollMetrics()
    @State private var centeredBlockLocatorID: String? = nil
    @State private var firstVisibleBlockLocatorID: String? = nil
    @State private var lastPersistedProgressRatio: Double = -1
    @State private var didApplyDefaultReaderMode: Bool = false
    @State private var isConfirmingDelete: Bool = false
    @State private var isExtractingContent: Bool = false
    @State private var hasCompletedExtractionCheck: Bool = false
    @State private var isNearArticleEnd: Bool = false
    @State private var bottomOverscroll: CGFloat = 0
    @State private var isArmedForNextArticle: Bool = false
    @State private var isDraggingScroll: Bool = false
    @State private var heroLoadFailed: Bool = false
    @State private var isScrolledPastMasthead: Bool = false
    @State private var resolvedMastheadIsDarkSurface: Bool? = nil
    @State private var depthLease = ReaderDepthLease()
    @State private var completedExtractionTaskKey: String? = nil
    @State private var authorAvatarRefreshToken: Int = 0
    @State private var cachedAuthorProfile: AuthorEntityProfile? = nil
    @State private var cachedAuthorAvatarURL: URL? = nil
    @State private var openTracker = ReaderOpenTelemetryTracker()

    public init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        initialLanguageMode: ReaderLanguageMode = .original,
        initialShowAppearance: Bool = false,
        initialShowFolio: Bool = false
    ) {
        self.item = item
        self.store = store
        self._languageMode = State(initialValue: initialLanguageMode)
        self._cachedAuthorAvatarURL = State(initialValue: item.authorAvatarURL.flatMap(URL.init(string:)))
        if initialShowAppearance {
            self._activeSheet = State(initialValue: .appearance)
        } else if initialShowFolio {
            self._activeSheet = State(initialValue: .folio(selectedBlock: nil, selectedQuote: nil, initialPrompt: nil))
        } else {
            self._activeSheet = State(initialValue: nil)
        }
    }

    private var isAudioActiveOnThisArticle: Bool { store.audioPlayer.hasActiveSession && store.audioPlayer.activeItem?.id == liveItem.id }
    private var activeAudioLocatorID: String? { isAudioActiveOnThisArticle ? store.audioPlayer.activeLocatorID : nil }
    private var isScrolledAwayFromAudio: Bool {
        guard isAudioActiveOnThisArticle,
              let activeID = activeAudioLocatorID,
              scrollMetrics.viewportHeight > 0,
              displayBlocks.contains(where: { $0.locatorID == activeID }) else { return false }
        guard let midY = scrollMetrics.blockFrames[activeID]?.midY else { return true }
        return !(0..<Double(scrollMetrics.viewportHeight)).contains(midY)
    }
    private var isActiveAudioAboveViewportCenter: Bool {
        guard let activeID = activeAudioLocatorID, let centeredID = centeredBlockLocatorID,
              let activeIdx = displayBlocks.firstIndex(where: { $0.locatorID == activeID }),
              let centeredIdx = displayBlocks.firstIndex(where: { $0.locatorID == centeredID }) else { return true }
        return activeIdx < centeredIdx
    }

    private func updateVisibleBlocks(_ visibleIDs: [String]) {
        guard !isShowingAuthorDetail && pushedSimilarArticle == nil, !visibleIDs.isEmpty else { return }
        let visibleSet = Set(visibleIDs)
        guard visibleSet != Set(scrollMetrics.blockFrames.keys) else { return }
        let blocks = displayBlocks
        guard !blocks.isEmpty else { return }
        let orderedVisible = blocks.filter { visibleSet.contains($0.locatorID) }
        guard !orderedVisible.isEmpty else { return }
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
        recomputeViewportAnchors(blocks: blocks)
    }

    private func preserveReadingAnchor(proxy: ScrollViewProxy) {
        guard scrollMetrics.scrollOffsetY >= 48,
              let preserved = centeredBlockLocatorID ?? activeLocatorID else { return }
        Task { @MainActor in
            await Task.yield()
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) { proxy.scrollTo(preserved, anchor: .center) }
        }
    }

    private func recomputeViewportAnchors(blocks precomputedBlocks: [ContentBlock]? = nil) {
        guard !isShowingAuthorDetail && pushedSimilarArticle == nil else { return }
        if let bestID = scrollMetrics.centeredLocatorID(), bestID != centeredBlockLocatorID {
            withAnimation(.snappy(duration: 0.18)) { centeredBlockLocatorID = bestID }
        }
        guard languageMode != .original else { return }
        let blocks = precomputedBlocks ?? displayBlocks
        guard !blocks.isEmpty else { return }
        let topIdx = scrollMetrics.translationAnchorIndex(
            blocks: blocks,
            fallbackLocatorID: centeredBlockLocatorID ?? activeLocatorID
        )
        let nextFirstVisible = blocks[topIdx].locatorID
        if nextFirstVisible != firstVisibleBlockLocatorID {
            firstVisibleBlockLocatorID = nextFirstVisible
        }
    }

    var liveItem: LibraryItemViewModel { store.resolvedLibraryItem(for: previewItem ?? item) }
    private var originalPDF: LibraryFileDocument? {
        guard store.canReadPrivateDocument(liveItem),
              let document = LibraryFileDocument(canonicalURL: liveItem.canonicalURL, sourceType: liveItem.sourceType,
                                                 savedVia: liveItem.savedVia, access: liveItem.accessState),
              document.format == .pdf else { return nil }
        return document
    }

    private func openOriginalPDF() {
        guard originalPDF != nil else { return }
        originalPDFLease = LiveServicesManager.productReadLease
        showOriginalPDF = originalPDFLease != nil
    }

    private var pdfAuthority: String {
        guard let doc = originalPDF, let lease = LiveServicesManager.productReadLease else { return "" }
        return "\(doc.id.uuidString):\(liveItem.id):\(liveItem.articleID):\(lease.generation):\(lease.session)"
    }

    private var effectiveThemeColorScheme: ColorScheme { theme == .matchSystem ? systemColorScheme : (theme.isDarkSwatch ? .dark : .light) }
    private var hasQueuedPlaceholderBlock: Bool { liveItem.importStatus == "queued" || liveItem.blocks.contains { $0.plainText.hasPrefix("Queued for extraction") } }
    private var hasFailedPlaceholderBlock: Bool { liveItem.importStatus == "failed" || liveItem.blocks.contains { $0.plainText.hasPrefix("Extraction failed") } }
    private var hasPlaceholderOnlyBlocks: Bool { hasQueuedPlaceholderBlock || hasFailedPlaceholderBlock || (displayBlocks.count == 1 && displayBlocks.first?.locatorID == "blk_0001_summary") }

    private var displayBlocks: [ContentBlock] {
        var enriched = ArticleEditorialMetadata.enrichedBlocks(for: liveItem)
            .filter { !$0.plainText.hasPrefix("Queued for extraction") }
        if let first = enriched.first,
           first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(liveItem.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            enriched.removeFirst()
        }
        if let heroVideoID = ArticleHeroVideoDescriptor.resolve(for: liveItem)?.locatorID {
            enriched.removeAll { $0.locatorID == heroVideoID }
        }
        // Avoid rendering the cover/hero image twice (only deduplicate against the actually rendered hero banner)
        if let heroURL = ArticleEditorialMetadata.heroBannerURL(for: liveItem)?.absoluteString,
           let dupIndex = enriched.firstIndex(where: { $0.blockType == "image" && $0.mediaRef == heroURL }) {
            enriched.remove(at: dupIndex)
        }
        return enriched
    }

    private func activeDisplayText(for block: ContentBlock) -> String {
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
    private var findSnapshotKey: String {
        let aid = liveItem.articleID.isEmpty ? liveItem.id : liveItem.articleID
        let ver = ArticleDocumentProjectionCache.shared.contentVersion(for: aid)
        let tCount = languageMode == .original ? 0 : LiveTranslationCache.shared.translations.count
        return "\(aid)|v\(ver)|b\(displayBlocks.count)|\(languageMode.rawValue)|\(targetLanguage.rawValue)|t\(tCount)"
    }
    private func refreshFindSnapshot() {
        findController.updateArticleSnapshot(signature: findSnapshotKey, blocks: displayBlocks, languageMode: languageMode, targetLanguage: targetLanguage)
    }

    public var body: some View {
        let resolved = liveItem
        if (resolved.savedVia == .fileImport || resolved.sourceType == .pdf || resolved.sourceType == .epub)
            && !store.canReadPrivateDocument(resolved) {
            ContentUnavailableView("Document Unavailable", systemImage: "lock.doc")
        } else {
            readerBody
        }
    }

    private var readerBody: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                theme.backgroundColor(for: systemColorScheme).ignoresSafeArea()

                let currentItem = liveItem
                let blocks = displayBlocks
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
                let heroVideo: ArticleHeroVideoDescriptor? = (isAwaitingExtraction || isPaywallHandoff) ? nil : ArticleHeroVideoDescriptor.resolve(for: currentItem)
                let heroBannerURL: URL? = (isAwaitingExtraction || heroVideo != nil)
                    ? nil
                    : (isPaywallHandoff ? ArticleEditorialMetadata.heroImageURL(for: currentItem) : ArticleEditorialMetadata.heroBannerURL(for: currentItem))
                let mastheadDomain = currentItem.effectivePublisherDomain
                let mastheadTitle = ArticlePublicationMastheadView.resolvedTitle(for: currentItem)
                let showBrandMasthead = !isAwaitingExtraction && !mastheadTitle.isEmpty
                let locatorAliases = ArticleDocumentProjectionCache.shared.locatorAliases(for: currentItem.articleID)
                let articleContentVersion = ArticleDocumentProjectionCache.shared.contentVersion(for: currentItem.articleID)
                let annotationsByLocator = Dictionary(grouping: store.annotations(for: currentItem.id)) { ann in
                    LocatorBuilder.resolveLocator(ann.locatorID, aliases: locatorAliases)
                }
                ScrollView {
                    VStack(spacing: 0) {
                        if showBrandMasthead {
                            ArticlePublicationMastheadView(
                                domain: mastheadDomain,
                                sourceType: currentItem.sourceType,
                                publicationTitle: mastheadTitle,
                                theme: theme,
                                onSurfacePolarityChanged: { if resolvedMastheadIsDarkSurface != $0 { resolvedMastheadIsDarkSurface = $0 } }
                            )
                        }
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if blocks.isEmpty, originalPDF != nil, currentItem.importStatus == "fallback" || privateDocumentLoadFailed {
                                articleHeader(isPaywallHandoff: false)
                                Button("Open Original PDF", systemImage: "doc.viewfinder", action: openOriginalPDF)
                                    .buttonStyle(.bordered)
                                    .accessibilityIdentifier("reader.openOriginalPDF")
                            } else if currentItem.savedVia == .fileImport, blocks.isEmpty {
                                articleHeader(isPaywallHandoff: false)
                                if currentItem.importStatus == "fallback" {
                                    Text("No readable text is available for this document.")
                                        .foregroundStyle(.secondary)
                                } else if privateDocumentLoadFailed {
                                    Text("Couldn’t open this document.")
                                        .foregroundStyle(.secondary)
                                } else {
                                    ProgressView("Opening document")
                                }
                            } else if isAwaitingExtraction {
                                if !currentItem.title.isEmpty {
                                    Text(currentItem.title)
                                        .font(store.appearance.fontFamily.titleFont(size: CGFloat(store.appearance.fontSize) + 8))
                                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                ArticleLoadingSkeletonView(theme: theme)
                            } else if isPaywallHandoff {
                                articleHeader(isPaywallHandoff: true)
                                ArticleReaderHeroMediaSection(
                                    heroVideo: nil,
                                    heroBannerURL: heroBannerURL,
                                    heroLoadFailed: heroLoadFailed,
                                    caption: ArticleEditorialMetadata.heroCaption(for: currentItem),
                                    theme: theme,
                                    onPlayVideo: { activeFullScreenMedia = .video($0) },
                                    onImageLoadFailed: { heroLoadFailed = true },
                                    onOpenFullScreenImage: { activeFullScreenMedia = .image($0) }
                                )
                                PaywallPreviewHandoffSection(
                                    item: currentItem, previewBlocks: previewTextBlocks, appearance: store.appearance, theme: theme,
                                    displayText: { activeDisplayText(for: $0) }, onOpenOriginal: { presentWebView() },
                                    onArchive: { archiveCurrentArticle() }, onRemoveFromQueue: { deleteCurrentArticle() }
                                )
                                .id("paywall_handoff_cta")
                            } else {
                                articleHeader(isPaywallHandoff: false)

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
                                    heroVideo: heroVideo,
                                    heroBannerURL: heroBannerURL,
                                    articleRefererURL: articleRefererURL,
                                    heroLoadFailed: heroLoadFailed,
                                    caption: ArticleEditorialMetadata.heroCaption(for: currentItem),
                                    theme: theme,
                                    onPlayVideo: { activeFullScreenMedia = .video($0) },
                                    onImageLoadFailed: { heroLoadFailed = true },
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
                                            await requestLiveTranslationsIfNeeded()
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
                                        onRetry: { retryExtraction() }
                                    )
                                }

                                if blocks.isEmpty && !showsAccessBanner {
                                    ReaderUnavailableFallbackView(
                                        theme: theme,
                                        onOpenInSafari: { presentWebView() },
                                        onRetry: { retryExtraction() }
                                    )
                                } else if !blocks.isEmpty {
                            ForEach(blocks) { block in
                                let blockAnnotations = annotationsByLocator[block.locatorID] ?? []
                                let annotation = blockAnnotations.first
                                let isAudioActive = store.audioPlayer.activeItem?.id == currentItem.id
                                    && store.audioPlayer.activeLocatorID == block.locatorID
                                let isCenteredAudioPreview = isScrolledAwayFromAudio
                                    && centeredBlockLocatorID == block.locatorID
                                    && !isAudioActive
                                let isCitationFlash = citationFlashLocatorID == block.locatorID

                                ReaderContentBlockView(
                                    block: block,
                                    languageMode: languageMode,
                                    targetLanguage: targetLanguage,
                                    articleDetectedLanguage: detectedArticleLanguage,
                                    contentVersion: articleContentVersion,
                                    locatorAliases: locatorAliases,
                                    appearance: store.appearance,
                                    annotation: annotation,
                                    paragraphAnnotations: blockAnnotations,
                                    isAudioPlayingBlock: isAudioActive,
                                    isPlayingAudio: isAudioActiveOnThisArticle && store.audioPlayer.isPlaying,
                                    audioTickState: isAudioActive ? store.audioPlayer.tickState : nil,
                                    isCenteredAudioPreview: isCenteredAudioPreview,
                                    originalSearchMatchRanges: findController.matchRanges(for: block.locatorID, track: .original),
                                    activeOriginalSearchMatchRange: findController.activeMatchRange(for: block.locatorID, track: .original),
                                    translationSearchMatchRanges: findController.matchRanges(for: block.locatorID, track: .translation),
                                    activeTranslationSearchMatchRange: findController.activeMatchRange(for: block.locatorID, track: .translation),
                                    isCitationFlash: isCitationFlash,
                                    onQuickHighlight: { anchor, color, style in
                                        let targetItem = ensurePersistedLibraryItem()
                                        let matched = ReaderAnnotationMatcher.matchingAnnotation(in: annotationsForBlock(itemID: targetItem.id, locatorID: block.locatorID), anchor: anchor, selectedQuote: anchor.quotedText)
                                        _ = store.upsertAnchoredAnnotation(item: targetItem, anchor: anchor, noteBody: matched?.noteBody ?? "", color: color, presentationStyle: style)
                                    },
                                    onEditNote: { anchor, selectedQuote in
                                        activeSheet = .annotationEditor(block: block, anchor: anchor, selectedQuote: selectedQuote)
                                    },
                                    onCopyText: {
                                        #if canImport(UIKit)
                                        let quoted = annotation?.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                        UIPasteboard.general.string = quoted.isEmpty ? activeDisplayText(for: block) : quoted
                                        #endif
                                        showToast(icon: "doc.on.doc", message: "Copied passage")
                                    },
                                    onAskFolio: { selectedQuote in
                                        activeSheet = .folio(selectedBlock: block, selectedQuote: selectedQuote, initialPrompt: nil)
                                    },
                                    onRemoveHighlight: {
                                        if let annotation { removeHighlightWithUndo(annotation) }
                                    },
                                    onChangeHighlightColor: { target, newColor in
                                        store.updateAnnotationColor(id: target.id, color: newColor)
                                    },
                                    onChangeHighlightStyle: { target, newStyle in
                                        store.updateAnnotationStyle(id: target.id, style: newStyle)
                                    },
                                    onRemoveSpecificHighlight: { target in
                                        removeHighlightWithUndo(target)
                                    },
                                    onListenFromHere: { startAudio(startingAt: block.locatorID, expandPlayer: false) },
                                    onOpenFullScreen: { activeFullScreenMedia = .image($0, referer: articleRefererURL) },
                                    tableData: ArticleDocumentProjectionCache.shared.tableData(for: currentItem.articleID, locatorID: block.locatorID),
                                    codeLanguage: ArticleDocumentProjectionCache.shared.codeLanguage(for: currentItem.articleID, locatorID: block.locatorID),
                                    articleRefererURL: articleRefererURL,
                                    isDeviceOffline: store.isOfflineMode
                                )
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
                            let isCanonicalSelf = url.absoluteString == liveItem.canonicalURL
                                || (!liveItem.canonicalURL.isEmpty
                                    && ReaderPodAppStore.normalizedCanonicalURLKey(url.absoluteString)
                                        == ReaderPodAppStore.normalizedCanonicalURLKey(liveItem.canonicalURL))
                            guard let s = url.scheme?.lowercased(), s == "http" || s == "https",
                                  !isCanonicalSelf,
                                  let saved = store.saveURL(url.absoluteString, silentDuplicateBanner: true)?.item else {
                                return .systemAction
                            }
                            pushedSimilarArticle = saved
                            return .handled
                        })
                    }
                }
                .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.05) { visibleIDs in
                    updateVisibleBlocks(visibleIDs)
                }
                .readerPodSoftScrollEdges(hideTopEdge: showBrandMasthead && !isScrolledPastMasthead)
                .toolbarColorScheme(
                    (showBrandMasthead && !isScrolledPastMasthead)
                        ? (effectiveMastheadIsDarkSurface(for: currentItem) ? .dark : .light)
                        : theme.preferredColorScheme,
                    for: .navigationBar
                )
                .onScrollGeometryChange(for: ReaderEndScrollSnapshot.self) { geo in
                    let minOffsetY = -geo.contentInsets.top
                    let maxOffsetY = max(minOffsetY, geo.contentSize.height + geo.contentInsets.bottom - geo.containerSize.height)
                    let scrollRange = max(0, maxOffsetY - minOffsetY)
                    let scrollProgress = scrollRange > 80 ? (geo.contentOffset.y - minOffsetY) / scrollRange : 1.0
                    let isNearEnd = geo.contentSize.height > 0 && scrollProgress >= 0.90
                    let overscroll = max(0, geo.contentOffset.y - maxOffsetY)
                    return ReaderEndScrollSnapshot(
                        isNearEnd: isNearEnd,
                        overscroll: (overscroll * 2).rounded() / 2,
                        isScrolledPastTop: (geo.contentOffset.y - minOffsetY) >= 48,
                        viewportHeight: (geo.containerSize.height / 10).rounded() * 10
                    )
                } action: { _, snapshot in
                    if snapshot.viewportHeight > 0 && abs(scrollMetrics.viewportHeight - snapshot.viewportHeight) >= 10 {
                        scrollMetrics.viewportHeight = snapshot.viewportHeight
                    }
                    guard !isShowingAuthorDetail && pushedSimilarArticle == nil else { return }
                    let newScrollOffsetY: CGFloat = snapshot.isScrolledPastTop ? 64 : 0
                    let scrollTopChanged = newScrollOffsetY != scrollMetrics.scrollOffsetY
                    scrollMetrics.scrollOffsetY = newScrollOffsetY
                    if snapshot.isScrolledPastTop != isScrolledPastMasthead {
                        withAnimation(.easeInOut(duration: 0.2)) { isScrolledPastMasthead = snapshot.isScrolledPastTop }
                    }
                    if scrollTopChanged { recomputeViewportAnchors() }
                    if snapshot.isNearEnd != isNearArticleEnd {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { isNearArticleEnd = snapshot.isNearEnd }
                        if snapshot.isNearEnd, displayBlocks.count <= 4, let lastBlock = displayBlocks.last { updateProgress(for: lastBlock) }
                    }
                    bottomOverscroll = isDraggingScroll ? snapshot.overscroll : 0
                    let shouldArm = isDraggingScroll && snapshot.overscroll >= 84 && !store.audioPlayer.hasActiveSession
                    if shouldArm != isArmedForNextArticle {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { isArmedForNextArticle = shouldArm }
                    }
                }
                .onScrollPhaseChange { oldPhase, newPhase in
                    isDraggingScroll = (newPhase == .interacting)
                    guard oldPhase == .interacting && newPhase != .interacting else { return }
                    if isArmedForNextArticle && !store.audioPlayer.hasActiveSession {
                        isArmedForNextArticle = false; bottomOverscroll = 0; openNextArticle()
                    } else if bottomOverscroll > 0 {
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.84)) { bottomOverscroll = 0 }
                    }
                }
                .sensoryFeedback(.impact(weight: .medium), trigger: isArmedForNextArticle) { _, newValue in newValue }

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
                            if isScrolledAwayFromAudio, let activeID = activeAudioLocatorID {
                                ReaderJumpToPlayingButton(isAboveViewportCenter: isActiveAudioAboveViewportCenter) {
                                    withAnimation(.easeInOut(duration: 0.35)) { proxy.scrollTo(activeID, anchor: .center); centeredBlockLocatorID = activeID }
                                }
                            }
                            AudioMiniPlayerView(controller: store.audioPlayer) {
                                store.audioPlayer.isExpandedPlayerPresented = true
                                activeSheet = .audioPlayer
                            }
                            .padding(.horizontal, 14)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else {
                            bottomFloatingPills
                        }
                    }
                }
                .padding(.bottom, 10)
            }
            .readerNativeFindHost(controller: findController)
            .task(id: findSnapshotKey) { refreshFindSnapshot() }
            .task(id: readerArticleTaskKey) {
                let taskKey = readerArticleTaskKey
                guard completedExtractionTaskKey != taskKey else { return }
                isSummaryExpanded = false
                heroLoadFailed = false
                await runContentExtraction(taskKey: taskKey, forceResetAnchors: false)
            }
            .onAppear {
                depthLease.acquire(store: store)
                refreshAuthorIdentityState()
                findController.preferredStartLocatorProvider = { centeredBlockLocatorID ?? firstVisibleBlockLocatorID ?? activeLocatorID }
                findController.onNavigateToMatch = { match in
                    withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(match.locatorID, anchor: .center) }
                }
                if !didApplyDefaultReaderMode {
                    didApplyDefaultReaderMode = true
                    if !displayBlocks.isEmpty && !hasPlaceholderOnlyBlocks {
                        applyInitialTranslationMode()
                    }
                    if store.pendingJumpLocatorID == nil,
                       let savedLocator = liveItem.progressLocatorID,
                       let savedIdx = displayBlocks.firstIndex(where: { $0.locatorID == savedLocator }),
                       savedIdx >= 4 {
                        activeLocatorID = savedLocator
                        firstVisibleBlockLocatorID = savedLocator
                        scrollMetrics.scrollOffsetY = 64
                        proxy.scrollTo(savedLocator, anchor: .center)
                    }
                }
                if let pending = store.pendingJumpLocatorID {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending, proxy: proxy)
                }
                if store.audioPlayer.isExpandedPlayerPresented, activeSheet == nil {
                    activeSheet = .audioPlayer
                }
            }
            .onDisappear {
                // Keep `activeReaderDepth` stable when pushing AuthorDetailView / similar article
                // so interactive swipe-back never thrashes root TabView layout.
                if !isShowingAuthorDetail && pushedSimilarArticle == nil {
                    openTracker.cancelIfPending(isOffline: store.isOfflineMode)
                    depthLease.release(isShowingAuthorDetail: isShowingAuthorDetail, hasPushedSimilar: pushedSimilarArticle != nil)
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID)
                    findController.requestDismissFindNavigator()
                    if activeFullScreenMedia == nil { activeSheet = nil }
                }
            }
            .onChange(of: isShowingAuthorDetail) { wasShowing, isShowing in
                if wasShowing && !isShowing { refreshAuthorIdentityState() }
            }
            .onChange(of: readerArticleTaskKey) { oldArticleID, _ in LiveTranslationCache.shared.cancelArticleTranslation(articleID: oldArticleID) }
            .onChange(of: item.id) { _, _ in
                previewItem = nil
                completedExtractionTaskKey = nil
                hasUserDisabledTranslation = false
                translationGenerationApprovedTargetLanguage = nil
                findController.requestDismissFindNavigator()
                findController.clearResults()
                scrollMetrics.blockFrames.removeAll()
                scrollMetrics.scrollOffsetY = 0
                centeredBlockLocatorID = nil
                firstVisibleBlockLocatorID = nil
                refreshAuthorIdentityState()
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
            .onChange(of: centeredBlockLocatorID) { _, newLocatorID in
                if let newLocatorID, let block = displayBlocks.first(where: { $0.locatorID == newLocatorID }) {
                    updateProgress(for: block)
                }
            }
            .onChange(of: firstVisibleBlockLocatorID) { _, _ in
                if hasCompletedExtractionCheck,
                   languageMode == .bilingual || languageMode == .fullTranslation {
                    Task { await requestLiveTranslationsIfNeeded() }
                }
            }
            .onChange(of: languageMode) { _, newMode in
                if newMode == .original {
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: targetLanguage)
                } else {
                    Task { await requestLiveTranslationsIfNeeded() }
                }
                if store.audioPlayer.activeItem?.id == liveItem.id, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: newMode != .original, targetLanguage: targetLanguage)
                }
                preserveReadingAnchor(proxy: proxy)
            }
            .onChange(of: targetLanguage) { oldLang, newLang in
                LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: oldLang)
                if !LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: newLang) {
                    languageMode = .original
                } else if languageMode == .bilingual || languageMode == .fullTranslation {
                    if translationGenerationApprovedTargetLanguage == newLang {
                        Task { await requestLiveTranslationsIfNeeded() }
                    } else {
                        languageMode = ReaderTranslationPolicy.cacheOnlyDisplayModeAfterTargetLanguageChange(
                            currentMode: languageMode,
                            needsTranslation: true,
                            hasCompleteCachedTranslation: ReaderTranslationPolicy.hasCompleteCachedTranslation(
                                articleID: liveItem.articleID,
                                title: liveItem.title,
                                blocks: displayBlocks,
                                targetLanguage: newLang
                            )
                        )
                    }
                }
                if store.audioPlayer.activeItem?.id == liveItem.id, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: languageMode != .original, targetLanguage: newLang)
                }
                preserveReadingAnchor(proxy: proxy)
            }
            .onChange(of: appearanceLayoutKey) { _, _ in preserveReadingAnchor(proxy: proxy) }
            .onChange(of: store.audioPlayer.activeLocatorID) { oldID, newAudioLocator in
                guard let newAudioLocator, store.audioPlayer.activeItem?.id == liveItem.id else { return }
                let oldInViewport = oldID.flatMap { scrollMetrics.blockFrames[$0]?.midY }.map {
                    scrollMetrics.viewportHeight > 0 && (0..<Double(scrollMetrics.viewportHeight)).contains($0)
                } ?? false
                guard centeredBlockLocatorID == oldID || oldInViewport || !isScrolledAwayFromAudio else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(newAudioLocator, anchor: .center)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("readerpod.audio.highlightActivePassage"))) { handleHeadphoneHighlightNotification($0) }
            .toolbar {
                if canRunFullArticleFeatures {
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
                    if canRunProseFeature, LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage) {
                        readerTranslateButton
                    }
                    if !isBookmarked { readerBookmarkButton }
                    if canRunFullArticleFeatures { readerPlayButton }
                    if originalPDF != nil {
                        Button(action: openOriginalPDF) {
                            Image(systemName: "doc.viewfinder")
                        }
                        .accessibilityLabel("Original PDF")
                        .accessibilityIdentifier("reader.originalPDF")
                    }
                    readerMoreMenuButton
                }
            }
            .navigationDestination(isPresented: $isShowingAuthorDetail) {
                AuthorDetailView(
                    authorName: resolvedAuthorDisplayName, sourceDomain: liveItem.effectivePublisherDomain,
                    sourceArticleURL: liveItem.canonicalURL, authorID: resolvedAuthorID,
                    authorAvatarURL: resolvedAuthorAvatarURL?.absoluteString, store: store,
                    onAvatarResolved: { resolvedURL in
                        if cachedAuthorAvatarURL != resolvedURL {
                            cachedAuthorAvatarURL = resolvedURL
                            authorAvatarRefreshToken += 1
                        }
                        openTracker.recordAvatarResolution(hasAvatarURL: true, isCached: false, isPersonalSite: cachedAuthorProfile?.isPersonalSite == true, isOffline: store.isOfflineMode)
                        refreshAuthorIdentityState()
                    }
                )
            }
            .navigationDestination(item: $pushedSimilarArticle) { article in
                ArticleReaderView(item: article, store: store)
            }
            .onChange(of: pdfAuthority) { _, _ in
                showOriginalPDF = false
                originalPDFLease = nil
            }
            .sheet(isPresented: $showOriginalPDF) {
                if let originalPDF, let lease = originalPDFLease, LiveServicesManager.productReadLease == lease {
                    PrivateOriginalPDFSheet(document: originalPDF, lease: lease, itemID: liveItem.id,
                                            articleID: liveItem.articleID)
                }
            }
            .sheet(item: $activeSheet, onDismiss: {
                if store.audioPlayer.isExpandedPlayerPresented { store.audioPlayer.isExpandedPlayerPresented = false }
            }) { sheet in
                switch sheet {
                case .folio(let selectedBlock, let selectedQuote, let initialPrompt):
                    let effectiveFolioBlock = selectedBlock.map { block in
                        (selectedQuote?.isEmpty == false)
                            ? ContentBlock(locatorID: block.locatorID, position: block.position, blockType: block.blockType, plainText: selectedQuote!, mediaRef: block.mediaRef)
                            : block
                    }
                    FolioSheetView(item: liveItem, store: store, selectedBlock: effectiveFolioBlock, initialPrompt: initialPrompt, onJumpToLocator: { jumpAndFlash(locatorID: $0, proxy: proxy) })
                case .audioPlayer:
                    FullAudioPlayerSheet(controller: store.audioPlayer, onSelectLocator: { jumpAndFlash(locatorID: $0, proxy: proxy) })
                case .notebook:
                    ArticleNotebookSheetView(item: liveItem, store: store, onJumpToLocator: { jumpAndFlash(locatorID: $0, proxy: proxy) })
                case .similar:
                    SimilarArticlesSheet(
                        seedTitle: liveItem.title, seedURL: liveItem.canonicalURL, candidates: similarCandidates, store: store,
                        onOpen: { card in activeSheet = nil; pushedSimilarArticle = store.makePreviewItem(from: card) }
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                case .editTags:
                    AddTagsSheetView(itemTitle: liveItem.title, existingTags: liveItem.tags, suggestedTags: store.allTags, onSave: { store.setTags($0, for: liveItem.id) })
                case .appearance:
                    AppearanceSheetView(
                        settings: $store.appearance,
                        includesChineseScript: detectedArticleLanguage.hasPrefix("zh") || (languageMode != .original && targetLanguage == .zhHans),
                        onActivateSearch: {
                            activeSheet = nil
                            Task { @MainActor in await Task.yield(); refreshFindSnapshot(); findController.requestPresentFindNavigator() }
                        }
                    )
                case .annotationEditor(let block, let anchor, let selectedQuote):
                    let existingAnnotation = ReaderAnnotationMatcher.matchingAnnotation(in: annotationsForBlock(itemID: liveItem.id, locatorID: block.locatorID), anchor: anchor, selectedQuote: selectedQuote)
                    let activeText = selectedQuote.flatMap { $0.isEmpty ? nil : $0 }
                        ?? existingAnnotation.flatMap { $0.quotedText.isEmpty ? nil : $0.quotedText }
                        ?? activeDisplayText(for: block)
                    let effectiveLanguage = anchor?.viewLanguage ?? (languageMode == .original ? detectedArticleLanguage : targetLanguage.rawValue)
                    let effectiveTrack = anchor?.track ?? (languageMode == .fullTranslation ? .translation : .original)
                    let effectiveVersion = anchor?.contentVersion ?? ArticleDocumentProjectionCache.shared.contentVersion(for: liveItem.articleID)
                    BlockAnnotationEditorSheet(
                        item: liveItem, block: block, quotedText: activeText, existing: existingAnnotation, viewLanguage: effectiveLanguage,
                        onSave: { color, note in
                            let targetItem = ensurePersistedLibraryItem()
                            if let existing = existingAnnotation, existing.itemID == targetItem.id {
                                store.updateAnnotationNote(id: existing.id, noteBody: note); store.updateAnnotationColor(id: existing.id, color: color)
                            } else {
                                _ = store.upsertAnnotation(item: targetItem, locatorID: block.locatorID, quotedText: activeText, noteBody: note, color: color, viewLanguage: effectiveLanguage, utf16Start: anchor?.utf16Start, utf16Length: anchor?.utf16Length, prefixContext: anchor?.prefixContext, suffixContext: anchor?.suffixContext, track: effectiveTrack, contentVersion: effectiveVersion)
                            }
                        },
                        onDelete: { if let existing = existingAnnotation { removeHighlightWithUndo(existing) } }
                    )
                case .safari(let url):
                    SafariFallbackView(url: url).ignoresSafeArea()
                }
            }
            .fullScreenCover(item: $activeFullScreenMedia) { ReaderFullScreenMediaView(media: $0) }
        }
        .environment(\.colorScheme, effectiveThemeColorScheme)
        .preferredColorScheme(theme.preferredColorScheme)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .confirmationDialog("Delete article?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Article", role: .destructive) { deleteCurrentArticle() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This permanently removes the article from your library.") }
    }

    // MARK: - Top-Right Liquid Glass Toolbar Group (▷ | 🌐 | 🔖 | •••)

    @ViewBuilder
    private var readerPlayButton: some View {
        let isPlayingThisArticle = store.audioPlayer.activeItem?.id == liveItem.id && store.audioPlayer.isPlaying
        Button {
            if store.audioPlayer.activeItem?.id == liveItem.id {
                store.audioPlayer.togglePlayPause()
            } else {
                let startLocator = liveItem.progressRatio >= 0.95 ? displayBlocks.first?.locatorID : activeLocatorID
                startAudio(startingAt: startLocator, expandPlayer: false)
            }
        } label: {
            Image(systemName: isPlayingThisArticle ? "pause" : "play")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel(isPlayingThisArticle ? "Pause audio" : "Listen to article")
    }

    private var isActivelyTranslatingThisArticle: Bool {
        languageMode != .original
            && LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
            && LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage)
    }

    private func toggleOrStopTranslation() {
        if languageMode != .original || LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage) {
            hasUserDisabledTranslation = true
            LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: targetLanguage)
            withAnimation(.snappy(duration: 0.2)) { languageMode = .original }
        } else {
            hasUserDisabledTranslation = false
            translationGenerationApprovedTargetLanguage = targetLanguage
            withAnimation(.snappy(duration: 0.2)) { languageMode = ReaderTranslationPolicy.preferredTranslationLayout }
        }
    }

    private func effectiveMastheadIsDarkSurface(for currentItem: LibraryItemViewModel) -> Bool {
        if let resolvedMastheadIsDarkSurface {
            return resolvedMastheadIsDarkSurface
        }
        return ArticlePublicationMastheadView.predictedIsDarkSurface(
            domain: currentItem.effectivePublisherDomain,
            sourceType: currentItem.sourceType,
            theme: theme,
            colorScheme: systemColorScheme
        )
    }

    private var readerTranslateButton: some View {
        let activelyTranslating = isActivelyTranslatingThisArticle
        let hasVisibleUntranslated = activelyTranslating && scrollMetrics.hasVisibleUntranslatedProse(
            blocks: displayBlocks,
            targetLanguage: targetLanguage,
            fallbackLocatorID: firstVisibleBlockLocatorID ?? activeLocatorID
        )
        let isOverDarkMasthead = !isScrolledPastMasthead && effectiveMastheadIsDarkSurface(for: liveItem)
        return ReaderTranslateToolbarButton(
            articleLanguage: detectedArticleLanguage,
            isTranslating: hasVisibleUntranslated,
            isTranslated: languageMode != .original,
            globalAutoTranslate: store.languagePreferences.autoTranslateArticles,
            isOverDarkMasthead: isOverDarkMasthead,
            displayMode: $languageMode,
            onToggleTranslate: { toggleOrStopTranslation() },
            onSelectMode: { mode in
                if mode == .original {
                    hasUserDisabledTranslation = true
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID, targetLanguage: targetLanguage)
                } else {
                    hasUserDisabledTranslation = false
                    translationGenerationApprovedTargetLanguage = targetLanguage
                    ReaderTranslationPolicy.setPreferredTranslationLayout(mode)
                }
                withAnimation(.snappy(duration: 0.2)) { languageMode = mode }
            },
            onSelectTargetLanguage: { lang in
                store.languagePreferences.preferredReadLanguage = lang
                if !LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: lang) {
                    LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID)
                    withAnimation(.snappy(duration: 0.2)) { languageMode = .original }
                } else if languageMode == .original {
                    hasUserDisabledTranslation = false
                    translationGenerationApprovedTargetLanguage = lang
                    withAnimation(.snappy(duration: 0.2)) { languageMode = ReaderTranslationPolicy.preferredTranslationLayout }
                } else {
                    translationGenerationApprovedTargetLanguage = lang
                }
            }
        )
    }

    private var readerBookmarkButton: some View {
        // 🔖 Save to Queue — only shown when the article is not yet in the active Queue
        // (Archive & Delete live in the bottom-right floating pill).
        Button {
            let wasAlreadyInLibrary = store.items.contains(where: { $0.id == liveItem.id })
            let saved = withAnimation(.snappy(duration: 0.2)) {
                let item = store.savePreviewItemToQueue(liveItem, suppressBanner: true)
                previewItem = item
                return item
            }
            showToast(
                icon: "bookmark.fill",
                message: "Saved to Queue",
                undoActionTitle: "Undo",
                undoKind: wasAlreadyInLibrary ? .restoreState : .removeSavedItem(saved.id)
            )
        } label: {
            Image(systemName: "bookmark")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Save to Queue")
    }

    private var readerMoreMenuButton: some View {
        ReaderMoreOptionsMenu(
            canonicalURL: liveItem.canonicalURL,
            title: liveItem.title,
            isFavorite: liveItem.isFavorite,
            isPersistedInLibrary: store.items.contains(where: { $0.id == liveItem.id }),
            isArchived: liveItem.state == .archive,
            onAppearance: { activeSheet = .appearance },
            onFindInArticle: { refreshFindSnapshot(); findController.requestPresentFindNavigator() },
            onNotebook: { activeSheet = .notebook },
            onViewOriginal: { presentWebView() },
            onToggleFavorite: {
                let targetItem = ensurePersistedLibraryItem()
                let willFavorite = !targetItem.isFavorite
                store.toggleFavorite(targetItem.id)
                showToast(icon: willFavorite ? "star.fill" : "star.slash", message: willFavorite ? "Favorited" : "Removed from Favorites")
            },
            onEditTags: { activeSheet = .editTags },
            onToggleArchive: { archiveCurrentArticle() },
            onDelete: { isConfirmingDelete = true }
        )
    }

    // MARK: - Bottom Floating Control (End-of-Article Continuous Spring More like this -> Next)

    private var bottomFloatingPills: some View {
        ReaderBottomFloatingPills(
            isNearArticleEnd: isNearArticleEnd,
            bottomOverscroll: bottomOverscroll,
            isArmedForNextArticle: isArmedForNextArticle,
            onMoreLikeThis: { activeSheet = .similar },
            onNextArticle: { openNextArticle() }
        )
    }

    // MARK: - Article Header & Hero Editorial Artwork (Figma `03A_reader_top`)

    private var resolvedAuthorProfile: AuthorEntityProfile? { cachedAuthorProfile }
    private var resolvedAuthorID: String? { liveItem.authorID ?? cachedAuthorProfile?.authorID }
    private var resolvedAuthorAvatarURL: URL? {
        _ = authorAvatarRefreshToken
        return cachedAuthorAvatarURL
            ?? liveItem.authorAvatarURL.flatMap(URL.init(string:))
            ?? cachedAuthorProfile?.avatarURL.flatMap(URL.init(string:))
    }
    private var resolvedAuthorDisplayName: String {
        let raw = liveItem.effectiveBylineDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let domain = liveItem.effectivePublisherDomain
        if let profile = cachedAuthorProfile, raw.isEmpty || raw.contains(".") || raw.caseInsensitiveCompare(domain) == .orderedSame { return profile.displayName }
        return raw.isEmpty ? liveItem.effectivePublisherDisplayName : raw
    }
    private func refreshAuthorIdentityState() {
        let current = liveItem
        let effectiveDomain = current.effectivePublisherDomain
        let nextProfile = AuthorDirectory.profile(forAuthorID: current.authorID, authorName: current.effectiveBylineDisplay, domain: effectiveDomain)
        let rawName = current.effectiveBylineDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName: String = {
            if let profile = nextProfile, rawName.isEmpty || rawName.contains(".") || rawName.caseInsensitiveCompare(effectiveDomain) == .orderedSame { return profile.displayName }
            return rawName.isEmpty ? current.effectivePublisherDisplayName : rawName
        }()
        let nextID = current.authorID ?? nextProfile?.authorID
        let nextAvatar = [
            current.authorAvatarURL.flatMap(URL.init(string:)),
            nextProfile?.avatarURL.flatMap(URL.init(string:)),
            AuthorAvatarCache.url(authorID: nextID, itemID: current.id, authorName: displayName, domain: effectiveDomain)
        ].compactMap { $0 }.first { !LiveWebArticleExtractor.isWrapperAppIconURL($0) }
        if cachedAuthorProfile != nextProfile { cachedAuthorProfile = nextProfile }
        if let nextAvatar, cachedAuthorAvatarURL != nextAvatar {
            cachedAuthorAvatarURL = nextAvatar
            authorAvatarRefreshToken += 1
        }
    }
    private func articleHeader(isPaywallHandoff: Bool) -> some View {
        ArticleReaderHeaderView(
            item: liveItem, languageMode: languageMode, targetLanguage: targetLanguage,
            detectedArticleLanguage: detectedArticleLanguage, appearance: store.appearance,
            authorDisplayName: resolvedAuthorDisplayName, authorProfile: resolvedAuthorProfile,
            authorID: resolvedAuthorID, preResolvedAvatarURL: resolvedAuthorAvatarURL,
            formattedPublishDate: formattedPublishDate,
            showReadingTime: !isPaywallHandoff,
            isSummaryExpanded: isSummaryExpanded,
            isTranslating: isActivelyTranslatingThisArticle,
            onTapAuthor: { isShowingAuthorDetail = true },
            onTapSummary: isPaywallHandoff ? nil : { withAnimation(.snappy(duration: 0.25)) { isSummaryExpanded.toggle() } },
            onToggleTranslate: isPaywallHandoff ? nil : { toggleOrStopTranslation() }
        )
    }

    // MARK: - Helpers

    private func applyInitialTranslationMode() {
        detectedArticleLanguage = LanguagePreferences.detectArticleLanguage(title: liveItem.title, blocks: displayBlocks)
        if !LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage) {
            languageMode = .original
        } else if languageMode == .original && !hasUserDisabledTranslation {
            let automaticMode = ReaderTranslationPolicy.initialDisplayMode(
                articleLanguage: detectedArticleLanguage,
                targetLanguage: targetLanguage,
                globalAutoTranslate: store.languagePreferences.autoTranslateArticles
            )
            // Auto-translate preferences may display only a complete authorized cache. Opening an
            // article is never a generation trigger; a miss stays original until the user taps Translate.
            let hasCompleteCachedTranslation = ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: liveItem.articleID,
                title: liveItem.title,
                blocks: displayBlocks,
                targetLanguage: targetLanguage
            )
            languageMode = automaticMode != .original && hasCompleteCachedTranslation ? automaticMode : .original
        }
    }

    private func presentWebView() {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            showToast(icon: "exclamationmark.triangle", message: "Original link unavailable")
            return
        }
        activeSheet = .safari(url)
    }

    private func ensurePersistedLibraryItem() -> LibraryItemViewModel {
        if store.items.contains(where: { $0.id == liveItem.id }) { return liveItem }
        let previousID = liveItem.id
        let saved = store.savePreviewItemToQueue(liveItem, suppressBanner: true)
        previewItem = saved
        if store.audioPlayer.activeItem?.id == previousID { store.audioPlayer.activeItem = saved }
        return saved
    }

    private func archiveCurrentArticle() {
        let targetItem = ensurePersistedLibraryItem()
        let targetState: LibraryState = targetItem.state == .archive ? .queue : .archive
        store.moveItem(targetItem.id, to: targetState)
        showToast(
            icon: "archivebox.fill",
            message: targetState == .archive ? "Archived" : "Moved to Queue",
            undoActionTitle: "Undo",
            undoKind: .restoreState
        )
    }

    private func deleteCurrentArticle() {
        store.deleteItem(liveItem.id)
        dismiss()
    }

    private var canRunFullArticleFeatures: Bool { liveItem.accessState != .paywallPreview && canRunProseFeature }
    private var canRunProseFeature: Bool {
        liveItem.accessState != .fetchFailed && liveItem.accessState != .unsupportedFormat && displayBlocks.contains { !["image", "cover", "video", "divider"].contains($0.blockType) && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText) }
    }
    private func requestLiveTranslationsIfNeeded() async {
        guard ReaderTranslationPolicy.allowsTranslationGenerationRequest(
            translationGenerationApproved: translationGenerationApprovedTargetLanguage == targetLanguage,
            languageMode: languageMode,
            needsTranslation: LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage)
        ) else { return }
        guard canRunProseFeature, !(hasPlaceholderOnlyBlocks && !hasCompletedExtractionCheck) else { return }
        let anchorIdx = scrollMetrics.translationAnchorIndex(
            blocks: displayBlocks,
            fallbackLocatorID: firstVisibleBlockLocatorID ?? activeLocatorID
        )
        let priorityLocator = displayBlocks.indices.contains(anchorIdx)
            ? displayBlocks[anchorIdx].locatorID
            : nil
        await LiveTranslationCache.shared.requestArticleTranslation(
            articleID: liveItem.articleID,
            blocks: displayBlocks,
            targetLanguage: targetLanguage,
            articleTitle: liveItem.title,
            priorityLocatorID: priorityLocator,
            sourceLanguage: detectedArticleLanguage
        )
    }

    private func showToast(icon: String, message: String, undoActionTitle: String? = nil, undoKind: ReaderToastState.UndoKind? = nil) {
        let next = ReaderToastState(icon: icon, message: message, undoActionTitle: undoActionTitle, undoKind: undoKind)
        withAnimation(.snappy) { toastState = next }
        let dwellSeconds: Double = undoActionTitle != nil ? 5.0 : 2.4
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(dwellSeconds))
            if toastState == next { withAnimation(.snappy) { toastState = nil } }
        }
    }

    private func removeHighlightWithUndo(_ annotation: ReaderAnnotation) {
        store.deleteAnnotation(id: annotation.id)
        showToast(icon: "trash", message: "Highlight removed", undoActionTitle: "Undo", undoKind: .restoreAnnotation(annotation))
    }

    private func startAudio(startingAt locatorID: String?, expandPlayer: Bool) {
        guard canRunProseFeature else { return }
        let effectiveLocator = (locatorID == nil && liveItem.progressRatio >= 0.95) ? displayBlocks.first?.locatorID : locatorID
        let mode: AudioTrackMode = store.languagePreferences.ttsFollowsReadingLanguage
            ? (languageMode == .original ? .original : .translated) : store.audioPlayer.audioMode
        store.audioPlayer.startListening(item: liveItem, mode: mode, targetLanguage: targetLanguage, startingAtLocatorID: effectiveLocator)
        if expandPlayer {
            store.audioPlayer.isExpandedPlayerPresented = true
            activeSheet = .audioPlayer
        }
    }

    private func jumpAndFlash(locatorID: String, proxy: ScrollViewProxy) {
        if let targetIdx = displayBlocks.firstIndex(where: { $0.locatorID == locatorID }), targetIdx >= 4 {
            scrollMetrics.scrollOffsetY = 64
        }
        activeLocatorID = locatorID
        firstVisibleBlockLocatorID = locatorID
        citationFlashLocatorID = locatorID
        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(locatorID, anchor: .center) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2000))
            if citationFlashLocatorID == locatorID { citationFlashLocatorID = nil }
        }
    }

    @MainActor
    private func runContentExtraction(taskKey: String, forceResetAnchors: Bool) async {
        hasCompletedExtractionCheck = false
        let initialItem = liveItem
        if initialItem.savedVia == .fileImport {
            privateDocumentLoadFailed = false
            if initialItem.importStatus != "fallback" {
                do {
                    try await store.loadPrivateDocumentBody(for: initialItem)
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled, store.canReadPrivateDocument(initialItem) {
                        privateDocumentLoadFailed = true
                    }
                }
            }
            hasCompletedExtractionCheck = true
            completedExtractionTaskKey = taskKey
            return
        }
        let initialProseCount = displayBlocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count
        let initialBodyCompleteness = resolvedBodyCompleteness(for: initialItem, blocks: displayBlocks)
        let initialAction = BodyCompletenessPolicy.decideReaderOpenAction(
            accessState: initialItem.accessState, bodyCompleteness: initialBodyCompleteness,
            importStatus: initialItem.importStatus, proseBlockCount: initialProseCount,
            isTranscriptOrMedia: initialItem.isTranscriptItem
        )
        let startedWithPlaceholder = forceResetAnchors || initialAction == .showSkeletonAndFetchFull || displayBlocks.isEmpty || hasPlaceholderOnlyBlocks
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
        let resolvedBlocks = displayBlocks
        openTracker.recordUnexpectedReplaceIfNeeded(
            startedWithPlaceholder: startedWithPlaceholder, initialItem: initialItem, updatedItem: updatedItem,
            preservedScrollAnchor: activeLocatorID != nil || firstVisibleBlockLocatorID != nil, isOffline: store.isOfflineMode
        )
        if startedWithPlaceholder {
            scrollMetrics.blockFrames.removeAll(); centeredBlockLocatorID = nil; firstVisibleBlockLocatorID = nil
        }
        if !resolvedBlocks.isEmpty { applyInitialTranslationMode() }
        await openTracker.completeAfterExtraction(item: updatedItem, blocks: resolvedBlocks, hasPlaceholderOnly: hasPlaceholderOnlyBlocks, isOffline: store.isOfflineMode)
        if languageMode == .bilingual || languageMode == .fullTranslation { await requestLiveTranslationsIfNeeded() }
    }

    private func retryExtraction() {
        guard !isExtractingContent else { return }
        completedExtractionTaskKey = nil
        Task { @MainActor in await runContentExtraction(taskKey: readerArticleTaskKey, forceResetAnchors: true) }
    }

    private func handleHeadphoneHighlightNotification(_ notification: Notification) {
        guard store.audioPlayer.activeItem?.id == liveItem.id,
              let locatorID = (notification.userInfo?["locatorID"] as? String) ?? store.audioPlayer.activeLocatorID else { return }
        if notification.userInfo?["alreadySaved"] as? Bool == true {
            showToast(icon: "highlighter", message: "Highlighted spoken passage")
            return
        }
        guard let block = displayBlocks.first(where: { $0.locatorID == locatorID }) else { return }
        let track: HighlightTrack = languageMode == .fullTranslation ? .translation : .original
        let trackText = track == .translation
            ? (LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage))
            : block.plainText
        let quote = trackText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return }
        let targetItem = ensurePersistedLibraryItem()
        let existing = store.annotation(for: targetItem.id, locatorID: block.locatorID)
        let anchor = HighlightAnchorResolver.makeAnchor(
            locatorID: block.locatorID, in: trackText, selectedUTF16Range: UTF16TextRange(location: 0, length: trackText.utf16.count),
            track: track, viewLanguage: track == .translation ? targetLanguage.rawValue : detectedArticleLanguage,
            contentVersion: ArticleDocumentProjectionCache.shared.contentVersion(for: targetItem.articleID)
        )
        if let anchor {
            _ = store.upsertAnchoredAnnotation(item: targetItem, anchor: anchor, noteBody: existing?.noteBody ?? "", color: existing?.color ?? .yellow, presentationStyle: existing?.presentationStyle ?? .highlight)
        }
        showToast(icon: "highlighter", message: "Highlighted spoken passage")
    }

    private func updateProgress(for block: ContentBlock) {
        activeLocatorID = block.locatorID
        let effectiveBodyCompleteness = resolvedBodyCompleteness(for: liveItem, blocks: displayBlocks)
        let canComplete = BodyCompletenessPolicy.canRecordCompletionOrAutoArchive(
            bodyCompleteness: effectiveBodyCompleteness, accessState: liveItem.accessState, isTranscriptItem: liveItem.isTranscriptItem
        )
        guard liveItem.sourceType != .podcast, liveItem.sourceType != .youtube, canComplete,
              !displayBlocks.isEmpty, !hasPlaceholderOnlyBlocks,
              let idx = displayBlocks.firstIndex(where: { $0.id == block.id }) else { return }
        let ratio = (isNearArticleEnd && displayBlocks.count <= 4) ? 1.0 : min(1.0, Double(idx + 1) / Double(displayBlocks.count))
        if abs(ratio - lastPersistedProgressRatio) >= 0.08 || idx == displayBlocks.count - 1 || ratio >= 0.99 {
            lastPersistedProgressRatio = ratio
            store.updateReadingProgress(itemID: liveItem.id, locatorID: block.locatorID, ratio: ratio)
        }
    }
}


/// Original bytes are never written to an unscoped file cache.
private struct PrivateOriginalPDFSheet: View {
    let document: LibraryFileDocument
    let lease: LiveServicesManager.ProductReadLease
    let itemID: String
    let articleID: String

    @Environment(\.dismiss) private var dismiss
    @State private var bytes: Data?
    @State private var unavailable = false

    var body: some View {
        NavigationStack {
            Group {
                if let bytes, LiveServicesManager.hasProductAdmission(lease) {
                    PDFOriginalDocumentView(preloadedPDFData: bytes, libraryItemID: itemID, articleID: articleID)
                } else if unavailable {
                    ContentUnavailableView("Original PDF Unavailable", systemImage: "doc")
                } else {
                    ProgressView("Opening original PDF")
                }
            }
            .navigationTitle("Original PDF")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            do {
                let current = try await LiveServicesManager.requireProductAdmission()
                guard current == lease else { throw CancellationError() }
                let data = try await PrivateFileTransfer.original(document, lease: lease)
                guard !Task.isCancelled, LiveServicesManager.hasProductAdmission(lease) else { return }
                bytes = data
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { unavailable = true }
            }
        }
        .onDisappear { bytes = nil }
    }
}

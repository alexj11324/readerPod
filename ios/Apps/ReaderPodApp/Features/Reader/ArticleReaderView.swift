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

    @Environment(\.dynamicTypeSize) private var readerTypeSize
    @Environment(\.colorScheme) private var systemColorScheme
    /// Reader font sizes are user-selected base points. Paired fonts already
    /// scale with SwiftUI text styles and TextKit UIFontMetrics respectively.
    /// Scaling the entire settings object here multiplies Dynamic Type twice.
    private var articleAppearance: ReaderAppearanceSettings { store.appearance }
    @Environment(\.dismiss) private var dismiss

    @State var activeSheet: ReaderActiveSheet? = nil
    @State private var activeFullScreenMedia: ReaderFullScreenMedia? = nil
    @State private var isShowingAuthorDetail: Bool = false
    @State private var isSummaryExpanded: Bool = false
    @State private var previewItem: LibraryItemViewModel? = nil
    @State var pushedSimilarArticle: LibraryItemViewModel? = nil

    @State private(set) var languageMode: ReaderLanguageMode = .original
    @State private var translationGenerationApprovedTargetLanguage: SupportedLanguage? = nil
    @State private var hasUserDisabledTranslation: Bool = false
    @State private(set) var detectedArticleLanguage: ArticleLanguageCode = "en"
    @State private(set) var activeLocatorID: String?
    @State private var citationFlashLocatorID: String?

    @State private var findController = ReaderDocumentFindController()

    @State private var toastState: ReaderToastState? = nil
    @State private(set) var scrollMetrics = ReaderScrollMetrics()
    @State private(set) var centeredBlockLocatorID: String? = nil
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

    @Environment(\.scenePhase) private var readingScenePhase
    @State private var readerOnScreen = false
    @State private var readingTextVisible = false
    @State private var visit: ForegroundReadingVisit?
    @State private var readingJourney = ForegroundReadingVisit.Journey()
    @State private var readingViewport: ReaderEndScrollSnapshot?
    @State private var bottomControlsHeight: CGFloat = 0

    // An explicit command wins for this presentation. A layout or scrolling
    // callback after Mark as Unread must not silently undo that choice.
    @State private var explicitReadEdition: ReaderPodAppStore.ReadSelection.Edition?
    private var hasExplicitReadChoice: Bool {
        guard let explicitReadEdition else { return false }
        return store.readSelection(liveItem)?.edition == explicitReadEdition
    }

    private var readingWork: ForegroundReadingVisit.Work? {
        guard !hasExplicitReadChoice, readerOnScreen, readingScenePhase == .active, readingTextVisible,
              activeSheet == nil, activeFullScreenMedia == nil, pushedSimilarArticle == nil,
              !isShowingAuthorDetail, !isSummaryExpanded, !findController.isNavigatorVisible,
              !isExtractingContent, !hasPlaceholderOnlyBlocks,
              let owner = store.signedReadingOwner, let epoch = store.readingEpoch else { return nil }
        let current = liveItem
        guard let work = validatedReadingWork(current: current, blocks: displayBlocks, owner: owner, epoch: epoch) else { return nil }
        if let publication = activeGuardedBody?.edition, publication.matches(current.canonicalURL) {
            // This is a proved foreground public visit, not a downloadable
            // full Library record. Do not claim its guarded bookmark is read.
            return .init(id: work.id, articleID: work.articleID, owner: work.owner, epoch: work.epoch,
                         version: work.version, revision: work.revision,
                         previewURL: publication.source, publicationEdition: publication)
        }
        return work
    }

    private func switchReadingWork(_ work: ForegroundReadingVisit.Work?) {
        guard work != visit?.work else { return }
        finishReadingVisit()
        guard let work else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let started = readingJourney.resume(work, now: now) else { return }
        if let viewport = readingViewport {
            started.observe(band: viewport.progressBand, short: viewport.fits, manual: false, now: now)
        }
        visit = started
    }

    private func finishReadingVisit(requireCompletion: Bool = false, historyOnly: Bool = false) {
        guard let current = visit else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let proof = current.evidence(at: now)
        if requireCompletion && (proof?.completed != true || readingWork != current.work) { return }
        readingJourney.pause(current, proof: proof, now: now)
        visit = nil
        guard let proof else { return }
        store.submitReadingVisit(current, duration: proof.seconds, completed: !historyOnly && proof.completed)
    }
    @State private var heroLoadFailed: Bool = false
    @State private var isScrolledPastMasthead: Bool = false
    @State private var resolvedMastheadIsDarkSurface: Bool? = nil
    @State private var depthLease = ReaderDepthLease()
    @State private var completedExtractionTaskKey: HydrationKey? = nil
    @State private(set) var authorAvatarRefreshToken: Int = 0
    @State private(set) var cachedAuthorProfile: AuthorEntityProfile? = nil
    @State private(set) var cachedAuthorAvatarURL: URL? = nil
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

    private func updateVisibleBlocks(_ visibleIDs: [String]) {
        guard !isShowingAuthorDetail && pushedSimilarArticle == nil, !visibleIDs.isEmpty else { return }
        let visibleSet = Set(visibleIDs)
        guard visibleSet != Set(scrollMetrics.blockFrames.keys) else { return }
        let blocks = displayBlocks
        guard !blocks.isEmpty else { return }
        guard scrollMetrics.updateVisibleBlocks(blocks, visible: visibleSet) else { return }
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

    private enum GuardedBodyPhase: Equatable { case idle, checking, ready, unavailable, retry }
    private struct GuardedBody {
        let item: LibraryItemViewModel
        let owner: String
        let epoch: UUID
        let projection: ArticleDocumentProjectionCache
        let edition: PublishedReadingEdition
    }
    @State private var guardedBodyPhase: GuardedBodyPhase = .idle
    @State private var guardedBodyRequest: UUID?
    @State private var guardedBody: GuardedBody?

    private var ordinaryItem: LibraryItemViewModel { store.resolvedLibraryItem(for: previewItem ?? item) }

    private var activeGuardedBody: GuardedBody? {
        let current = ordinaryItem
        guard let body = guardedBody, !store.isOfflineMode, store.needsGuardedPublishedBody(current),
              store.signedReadingOwner == body.owner, store.readingEpoch == body.epoch,
              current.id == body.item.id, current.articleID == body.item.articleID,
              current.contentVersion == body.item.contentVersion else { return nil }
        return body
    }

    var readerProjection: ArticleDocumentProjectionCache {
        activeGuardedBody?.projection ?? ArticleDocumentProjectionCache.shared
    }

    var liveItem: LibraryItemViewModel {
        let current = ordinaryItem
        if let checked = activeGuardedBody { return checked.item }
        return store.needsGuardedPublishedBody(current) ? current.withoutPublishedBody() : current
    }

    @ViewBuilder
    private var guardedSavedBodyNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            if store.isOfflineMode {
                Text("This saved article isn’t available offline.")
            } else if guardedBodyPhase == .checking || guardedBodyPhase == .idle {
                ProgressView("Checking saved article…")
                    .accessibilityIdentifier("reader.guarded.checking")
            } else if guardedBodyPhase == .unavailable {
                Text("Only the original page is available for this item.")
                    .accessibilityIdentifier("reader.guarded.originalOnly")
            } else {
                Text("Couldn’t check the saved article. Try again.")
                    .accessibilityIdentifier("reader.guarded.retryStatus")
                Button("Try Again") { Task { await checkGuardedSavedBody() } }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("reader.guarded.retry")
            }
            Button("Open Original") { presentWebView() }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("reader.guarded.original")
        }
        .font(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    private func clearGuardedBody(from phase: GuardedBodyPhase = .idle) {
        guardedBodyRequest = nil
        guardedBody = nil
        guardedBodyPhase = phase
    }

    private func checkGuardedSavedBody() async {
        let current = ordinaryItem
        guard guardedBodyRequest == nil, store.needsGuardedPublishedBody(current),
              !store.isOfflineMode, let owner = store.signedReadingOwner, let epoch = store.readingEpoch else { return }
        let request = UUID()
        guardedBodyRequest = request
        guardedBodyPhase = .checking
        defer {
            if guardedBodyRequest == request {
                guardedBodyRequest = nil
                if guardedBodyPhase == .checking { guardedBodyPhase = .retry }
            }
        }
        func isCurrent() -> Bool {
            !Task.isCancelled && !store.isOfflineMode && guardedBodyRequest == request &&
                store.signedReadingOwner == owner && store.readingEpoch == epoch &&
                ordinaryItem.id == current.id && ordinaryItem.articleID == current.articleID &&
                ordinaryItem.contentVersion == current.contentVersion && store.needsGuardedPublishedBody(ordinaryItem)
        }
        do {
            let approved = try await store.fetchGuardedPublishedBody(current)
            guard isCurrent() else { return }
            let projection = ArticleDocumentProjectionCache()
            let body = projection.projectAndCache(payload: approved.payload, preferMarkdown: true)
            guard body.blocks.contains(where: { !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                guardedBodyPhase = .retry
                return
            }
            var view = current
            view.blocks = body.blocks
            view.accessState = .publicFull
            view.importStatus = ImportStatus.ready.rawValue
            view.bodyCompleteness = .full
            guardedBody = .init(item: view, owner: owner, epoch: epoch, projection: projection, edition: approved.edition)
            guardedBodyPhase = .ready
        } catch ReaderPodAPIError.unexpectedStatusCode(let status, _) where status == 404 || status == 410 {
            if isCurrent() { clearGuardedBody(from: .unavailable) }
        } catch {
            if isCurrent() { clearGuardedBody(from: .retry) }
        }
    }
    // A current saved edition can temporarily lose its body without
    // changing identity. Only the exact still-renderable UTF-8 may copy.
    static func currentCodeCopyText(for rendered: ContentBlock, in blocks: [ContentBlock]) -> String? {
        guard rendered.blockType == "code",
              let current = blocks.first(where: { $0.blockType == "code" && $0.locatorID == rendered.locatorID }),
              current.plainText.utf8.elementsEqual(rendered.plainText.utf8) else { return nil }
        return current.plainText
    }

    private var effectiveThemeColorScheme: ColorScheme { theme == .matchSystem ? systemColorScheme : (theme.isDarkSwatch ? .dark : .light) }
    private func refreshFindSnapshot() {
        findController.updateArticleSnapshot(signature: findSnapshotKey, scope: liveItem.textScope, blocks: displayBlocks, languageMode: languageMode, targetLanguage: targetLanguage)
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                theme.backgroundColor(for: systemColorScheme).ignoresSafeArea()

                let currentItem = liveItem
                let renderedCopyScope = currentItem.textScope
                let renderedCopyEpoch = store.readingEpoch
                let renderedCopyOwner = currentItem.readOwnerKey
                let canOfferCodeCopy = store.canUseCurrentProductAccount && renderedCopyEpoch != nil
                    && renderedCopyOwner != nil && renderedCopyOwner == store.signedReadingOwner
                let blocks = displayBlocks
                let lastProse = blocks.last(where: { $0.representsReadingText })?.locatorID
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
                let guarded = store.needsGuardedPublishedBody(ordinaryItem)
                let passageEdits = store.supportsPassageAnnotations(currentItem)
                let isAwaitingExtraction = !guarded && openAction == .showSkeletonAndFetchFull
                    && (isExtractingContent || !hasCompletedExtractionCheck)
                let heroVideo: ArticleHeroVideoDescriptor? = (isAwaitingExtraction || isPaywallHandoff) ? nil : ArticleHeroVideoDescriptor.resolve(for: currentItem)
                let heroBannerURL: URL? = (isAwaitingExtraction || heroVideo != nil)
                    ? nil
                    : (isPaywallHandoff ? ArticleEditorialMetadata.heroImageURL(for: currentItem) : ArticleEditorialMetadata.heroBannerURL(for: currentItem))
                let mastheadDomain = currentItem.effectivePublisherDomain
                let mastheadTitle = ArticlePublicationMastheadView.resolvedTitle(for: currentItem)
                let showBrandMasthead = !isAwaitingExtraction && !mastheadTitle.isEmpty
                let locatorAliases = readerProjection.locatorAliases(for: currentItem.articleID)
                let articleContentVersion = readerProjection.contentVersion(for: currentItem.articleID)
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
                            if isAwaitingExtraction {
                                if !currentItem.title.isEmpty {
                                    Text(currentItem.title)
                                        .font(articleAppearance.fontFamily.titleFont(size: CGFloat(articleAppearance.fontSize) + 8))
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
                                    item: currentItem, previewBlocks: previewTextBlocks, appearance: articleAppearance, theme: theme,
                                    displayText: { activeDisplayText(for: $0) }, onOpenOriginal: { presentWebView() },
                                    onArchive: { archiveCurrentArticle() }, onRemoveFromQueue: { deleteCurrentArticle() }
                                )
                                .id("paywall_handoff_cta")
                            } else {
                                let hasReaderText = effectiveBodyCompleteness == .full && lastProse != nil
                                    && (currentItem.accessState == .publicFull || currentItem.accessState == .authorizedFull)
                                articleHeader(isPaywallHandoff: false, hasReaderText: hasReaderText)

                                if isSummaryExpanded && hasReaderText {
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

                                if hasReaderText && languageMode != .original &&
                                    LanguagePreferences.needsTranslation(from: detectedArticleLanguage, to: targetLanguage) {
                                    ReaderTranslationUnavailableBanner(
                                        articleID: currentItem.articleID, textScope: currentItem.textScope,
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

                                if guarded && activeGuardedBody == nil {
                                    guardedSavedBodyNotice
                                } else {
                                    ReaderAvailabilityNotices(
                                        store: store, item: currentItem, completeness: effectiveBodyCompleteness,
                                        hasBlocks: !blocks.isEmpty, theme: theme,
                                        openOriginal: { presentWebView() }, retry: { retryExtraction() }
                                    )
                                }
                                if !blocks.isEmpty {
                                    if !passageEdits {
                                        Text("Passage highlights and notes aren’t available in this reading view.")
                                            .font(.footnote)
                                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                                            .accessibilityIdentifier("reader.passageAnnotationsUnavailable")
                                    }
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
                                    block: block, textScope: currentItem.textScope,
                                    languageMode: languageMode,
                                    targetLanguage: targetLanguage,
                                    articleDetectedLanguage: detectedArticleLanguage,
                                    contentVersion: articleContentVersion,
                                    locatorAliases: locatorAliases,
                                    appearance: articleAppearance,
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
                                    allowsPassageEdits: passageEdits,
                                    onQuickHighlight: { anchor, color, style in
                                        guard store.supportsPassageAnnotations(liveItem) else { return }
                                        let targetItem = ensurePersistedLibraryItem()
                                        let matched = ReaderAnnotationMatcher.matchingAnnotation(in: annotationsForBlock(itemID: targetItem.id, locatorID: block.locatorID), anchor: anchor, selectedQuote: anchor.quotedText)
                                        _ = store.upsertAnchoredAnnotation(item: targetItem, anchor: anchor, noteBody: matched?.noteBody ?? "", color: color, presentationStyle: style)
                                    },
                                    onEditNote: { anchor, selectedQuote in
                                        guard store.supportsPassageAnnotations(liveItem) else { return }
                                        activeSheet = .annotationEditor(block: block, anchor: anchor, selectedQuote: selectedQuote)
                                    },
                                    onCopyText: {
                                        #if canImport(UIKit)
                                        let quoted = annotation?.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                        UIPasteboard.general.string = quoted.isEmpty ? activeDisplayText(for: block) : quoted
                                        #endif
                                        showToast(icon: "doc.on.doc", message: "Copied passage")
                                    },
                                    onCopyCode: block.blockType == "code" && canOfferCodeCopy ? {
                                        #if canImport(UIKit)
                                        let current = liveItem
                                        guard readerOnScreen, store.canUseCurrentProductAccount,
                                              let owner = renderedCopyOwner, owner == store.signedReadingOwner,
                                              let epoch = renderedCopyEpoch, epoch == store.readingEpoch,
                                              current.id == currentItem.id, current.readOwnerKey == owner,
                                              store.isVisibleLibraryItem(current),
                                              renderedCopyScope.isCurrent, current.textScope == renderedCopyScope,
                                              let text = Self.currentCodeCopyText(for: block, in: displayBlocks) else { return }
                                        UIPasteboard.general.string = text
                                        showToast(icon: "doc.on.doc", message: "Code copied")
                                        UIAccessibility.post(notification: .announcement, argument: "Code copied")
                                        #endif
                                    } : nil,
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
                                    tableData: readerProjection.tableData(for: currentItem.articleID, contentVersion: currentItem.contentVersion, block: block),
                                    codeLanguage: readerProjection.codeLanguage(for: currentItem.articleID, locatorID: block.locatorID),
                                    articleRefererURL: articleRefererURL,
                                    originalArticleURL: URL(string: liveItem.canonicalURL),
                                    isDeviceOffline: store.isOfflineMode
                                )
                                .modifier(ReaderInlineDestination())
                                .modifier(ReaderTerminalLine(
                                    isLast: block.locatorID == lastProse, covered: bottomControlsHeight
                                ) { visible in
                                    guard let current = visit, current.work == readingWork else { return }
                                    current.observeLastLine(visible)
                                    if visible { finishReadingVisit(requireCompletion: true) }
                                })
                                .id(block.locatorID)
                            }
                            }
                        }
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, readerTypeSize.isAccessibilitySize ? 12 : store.appearance.marginWidth.horizontalPadding)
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
                    let locators = Set(visibleIDs)
                    readingTextVisible = displayBlocks.contains { block in
                        locators.contains(block.locatorID) && block.representsReadingText
                    }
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
                    ReaderEndScrollSnapshot.measure(geo)
                } action: { _, snapshot in
                    if snapshot.viewportHeight > 0 && abs(scrollMetrics.viewportHeight - snapshot.viewportHeight) >= 10 {
                        scrollMetrics.viewportHeight = snapshot.viewportHeight
                    }
                    guard !isShowingAuthorDetail && pushedSimilarArticle == nil else { return }
                    if visit == nil || readingViewport?.fits != snapshot.fits { readingViewport = snapshot }
                    if let current = visit {
                        current.observe(band: snapshot.progressBand, short: snapshot.fits,
                                        manual: current.userMotion && readingTextVisible,
                                        now: ProcessInfo.processInfo.systemUptime)
                        if current.userMotion && snapshot.progressBand >= 95 {
                            finishReadingVisit(requireCompletion: true)
                        }
                    }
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
                        && (isArmedForNextArticle || hasNextQueueArticle)
                    if shouldArm != isArmedForNextArticle {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { isArmedForNextArticle = shouldArm }
                    }
                }
                .onScrollPhaseChange { oldPhase, newPhase, context in
                    // Sample the actual final geometry, including travel after
                    // the user's finger has lifted. Never arm Next on inertia.
                    if let current = visit, current.work == readingWork {
                        let sample = ReaderEndScrollSnapshot.measure(context.geometry)
                        current.observe(band: sample.progressBand, short: sample.fits,
                                        manual: current.userMotion && readingTextVisible,
                                        now: ProcessInfo.processInfo.systemUptime)
                        current.transition(from: oldPhase, to: newPhase)
                        if sample.progressBand >= 95 { finishReadingVisit(requireCompletion: true) }
                    }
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
                                        store.restoreDeletedAnnotation(ann)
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
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomControlsHeight = $0 }
            }
            .readerNativeFindHost(controller: findController)
            .task(id: findSnapshotKey) { refreshFindSnapshot() }
            .task(id: hydrationKey) {
                if store.needsGuardedPublishedBody(ordinaryItem) {
                    if guardedBodyPhase == .idle {
                        await checkGuardedSavedBody()
                        if activeGuardedBody != nil, !Task.isCancelled { restoreAfterHydration(proxy: proxy) }
                    }
                    return
                }
                let taskKey = hydrationKey
                guard completedExtractionTaskKey != taskKey else { return }
                isSummaryExpanded = false
                heroLoadFailed = false
                let deferred = displayBlocks.isEmpty && liveItem.readRevision != nil
                await runContentExtraction(taskKey: taskKey, forceResetAnchors: false)
                if deferred, !Task.isCancelled, hydrationKey == taskKey { restoreAfterHydration(proxy: proxy) }
            }
            .onChange(of: store.isOfflineMode) { _, offline in
                if offline, store.needsGuardedPublishedBody(ordinaryItem) {
                    if store.audioPlayer.activeItem?.id == ordinaryItem.id { store.audioPlayer.stop() }
                    clearGuardedBody(from: .retry)
                }
            }
            .onChange(of: store.readingEpoch) { _, _ in
                clearGuardedBody()
                if toastState?.message == "Code copied" { toastState = nil }
            }
            .onChange(of: readingWork, initial: true) { _, work in switchReadingWork(work) }
            .task(id: visit?.id) {
                guard let current = visit else { return }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard !Task.isCancelled, current.id == visit?.id else { return }
                finishReadingVisit(requireCompletion: true)
            }
            .onAppear {
                readerOnScreen = true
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
                if let pending = store.pendingJumpLocatorID, !displayBlocks.isEmpty || liveItem.readRevision == nil {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending, proxy: proxy)
                }
                if store.audioPlayer.isExpandedPlayerPresented, activeSheet == nil {
                    activeSheet = .audioPlayer
                }
            }
            .onDisappear {
                finishReadingVisit()
                clearGuardedBody()
                readerOnScreen = false
                if !isShowingAuthorDetail && pushedSimilarArticle == nil && activeFullScreenMedia == nil {
                    readingJourney = .init()
                }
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
                                articleID: liveItem.articleID, scope: liveItem.textScope,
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
                    if canRunProseFeature {
                        readerTranslateButton
                    }
                    if !isBookmarked { readerBookmarkButton }
                    if canRunFullArticleFeatures { readerPlayButton }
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
                ReaderContentDestination(item: article, store: store)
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
                        seed: DiscoverRelatedSeed(reader: liveItem), store: store,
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
                    let effectiveVersion = anchor?.contentVersion ?? readerProjection.contentVersion(for: liveItem.articleID)
                    BlockAnnotationEditorSheet(
                        item: liveItem, block: block, quotedText: activeText, existing: existingAnnotation, viewLanguage: effectiveLanguage,
                        onSave: { color, note in
                            guard store.supportsPassageAnnotations(liveItem) else { return }
                            let targetItem = ensurePersistedLibraryItem()
                            if let existing = existingAnnotation, existing.itemID == targetItem.id {
                                store.updateAnnotationNote(id: existing.id, noteBody: note); store.updateAnnotationColor(id: existing.id, color: color)
                            } else {
                                _ = store.upsertAnnotation(item: targetItem, locatorID: block.locatorID, quotedText: activeText, noteBody: note, color: color, viewLanguage: effectiveLanguage, utf16Start: anchor?.utf16Start, utf16Length: anchor?.utf16Length, prefixContext: anchor?.prefixContext, suffixContext: anchor?.suffixContext, track: effectiveTrack, contentVersion: effectiveVersion)
                            }
                        },
                        onDelete: { if let existing = existingAnnotation { removeHighlightWithUndo(existing) } }
                    )
                case .articleIssue:
                    SendFeedbackSheet.articleReport(ReaderArticleIssue(item: liveItem))
                        .onChange(of: liveItem.id) { activeSheet = nil }
                        .onChange(of: store.relatedSession?.epoch) { activeSheet = nil }
                case .originalPDF(let selection):
                    originalPDFSheet(selection)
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
        ReaderPlaybackButton(controller: store.audioPlayer, item: liveItem) {
            let position = liveItem.progressRatio >= 0.95 ? displayBlocks.first?.locatorID : activeLocatorID
            startAudio(startingAt: position, expandPlayer: false)
        }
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
            blocks: displayBlocks, scope: liveItem.textScope,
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
            hasOfflineTranslation: store.isOfflineMode && ReaderTranslationPolicy.hasCompleteCachedTranslation(
                articleID: liveItem.articleID, scope: liveItem.textScope, title: liveItem.title, blocks: displayBlocks, targetLanguage: targetLanguage
            ),
            isOffline: store.isOfflineMode, targetLanguage: targetLanguage,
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
                // Picking a preference does not agree to send text. Only
                // choosing a reading mode can begin a new cloud translation.
                translationGenerationApprovedTargetLanguage = nil
                LiveTranslationCache.shared.cancelArticleTranslation(articleID: liveItem.articleID)
                withAnimation(.snappy(duration: 0.2)) { languageMode = .original }
            }
        )
    }

    private var readerBookmarkButton: some View {
        // 🔖 Save to Queue — only shown when the article is not yet in the active Queue
        // (Archive & Delete live in the bottom-right floating pill).
        Button {
            let wasAlreadyInLibrary = store.items.contains(where: { $0.id == liveItem.id })
            let saved = withAnimation(.snappy(duration: 0.2)) {
                finishReadingVisit()
                let item = store.savePreviewItemToQueue(liveItem, suppressBanner: true)
                previewItem = item
                return item
            }
            guard store.isItemSavedInQueue(saved), store.isVisibleLibraryItem(saved) else {
                showToast(icon: "exclamationmark.triangle", message: "Couldn’t save to Queue. Please try again.")
                return
            }
            showToast(
                icon: "bookmark.fill",
                message: saved.queueCaptureMessage,
                undoActionTitle: "Undo",
                undoKind: wasAlreadyInLibrary ? .restoreState : .removeSavedItem(saved.id)
            )
        } label: {
            Image(systemName: "bookmark")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Save to Queue")
    }

    private func originalPDFSheet(_ selection: ReaderPodAppStore.OriginalPDFSelection) -> some View {
        let edition = selection.edition
        let url = liveItem.id == edition.itemID ? store.originalPDFURL(selection) : nil
        return Group {
            if let url {
                NavigationStack {
                    PDFOriginalDocumentView(pdfURL: url, libraryItemID: edition.itemID, articleID: edition.articleID)
                        .navigationTitle("Original PDF")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { activeSheet = nil }
                            }
                        }
                }
            } else {
                // Removing this view also cancels its PDF load when the owner/session changes.
                Color.clear
            }
        }
        .task(id: url) { if url == nil { activeSheet = nil } }
    }

    private var readerMoreMenuButton: some View {
        let displayed = liveItem
        let choice = store.readSelection(displayed)
        let pdf = store.originalPDFSelection(displayed)
        let openOriginal: (() -> Void)?
        if let pdf {
            openOriginal = { activeSheet = .originalPDF(pdf) }
        } else if Self.publisherWebsiteURL(displayed.canonicalURL) != nil {
            openOriginal = { presentWebView() }
        } else {
            openOriginal = nil
        }
        return ReaderMoreOptionsMenu(
            canonicalURL: liveItem.canonicalURL,
            title: liveItem.title,
            isFavorite: liveItem.isFavorite,
            isPersistedInLibrary: store.items.contains(where: {
                $0.id == displayed.id && $0.articleID == displayed.articleID &&
                $0.contentVersion == displayed.contentVersion && store.isVisibleLibraryItem($0)
            }),
            completed: choice?.completed,
            onToggleRead: {
                guard let choice, store.readSelection(liveItem) == choice, store.toggleReadStatus(choice) else {
                    showToast(icon: "exclamationmark.triangle", message: "Refresh your library to update read status.")
                    return
                }
                finishReadingVisit(historyOnly: true)
                explicitReadEdition = choice.edition
                let message = store.isAuthenticated ? "Syncing read status…" :
                    (choice.completed ? "Marked as unread" : "Marked as read")
                showToast(icon: "checkmark.circle", message: message)
            },
            isArchived: liveItem.state == .archive,
            onAppearance: { activeSheet = .appearance },
            onFindInArticle: { refreshFindSnapshot(); findController.requestPresentFindNavigator() },
            onNotebook: { activeSheet = .notebook },
            hasLocalPDF: pdf != nil,
            onViewOriginal: openOriginal,
            onReportIssue: { activeSheet = .articleIssue },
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

    private func refreshAuthorIdentityState() {
        let (nextProfile, nextAvatar) = ReaderHeaderIdentity.resolve(liveItem)
        if cachedAuthorProfile != nextProfile { cachedAuthorProfile = nextProfile }
        if let nextAvatar, cachedAuthorAvatarURL != nextAvatar {
            cachedAuthorAvatarURL = nextAvatar
            authorAvatarRefreshToken += 1
        }
    }
    private func articleHeader(isPaywallHandoff: Bool, hasReaderText: Bool = false) -> some View {
        ArticleReaderHeaderView(
            item: liveItem, languageMode: languageMode, targetLanguage: targetLanguage,
            detectedArticleLanguage: detectedArticleLanguage, appearance: articleAppearance,
            authorDisplayName: resolvedAuthorDisplayName, authorProfile: resolvedAuthorProfile,
            authorID: resolvedAuthorID, preResolvedAvatarURL: resolvedAuthorAvatarURL,
            formattedPublishDate: formattedPublishDate,
            showReadingTime: hasReaderText, publisherByline: isPaywallHandoff,
            isSummaryExpanded: isSummaryExpanded,
            isTranslating: isActivelyTranslatingThisArticle,
            onTapAuthor: { isShowingAuthorDetail = true },
            onTapSummary: !hasReaderText ? nil : { withAnimation(.snappy(duration: 0.25)) { isSummaryExpanded.toggle() } },
            onToggleTranslate: !hasReaderText ? nil : { toggleOrStopTranslation() }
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
                articleID: liveItem.articleID, scope: liveItem.textScope,
                title: liveItem.title,
                blocks: displayBlocks,
                targetLanguage: targetLanguage
            )
            languageMode = automaticMode != .original && hasCompleteCachedTranslation ? automaticMode : .original
        }
    }

    static func publisherWebsiteURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    private func presentWebView() {
        guard let url = Self.publisherWebsiteURL(liveItem.canonicalURL) else {
            showToast(icon: "exclamationmark.triangle", message: "Original link unavailable")
            return
        }
        activeSheet = .safari(url)
    }

    private func ensurePersistedLibraryItem() -> LibraryItemViewModel {
        if store.items.contains(where: { $0.id == liveItem.id }) { return liveItem }
        let previousID = liveItem.id
        finishReadingVisit()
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
        let priorityLocator = displayBlocks.indices.contains(anchorIdx) ? displayBlocks[anchorIdx].locatorID : nil
        await LiveTranslationCache.shared.requestArticleTranslation(
            articleID: liveItem.articleID,
            contentVersion: liveItem.contentVersion,
            onPermissionDeclined: {
                translationGenerationApprovedTargetLanguage = nil
                languageMode = .original
            },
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

    func jumpAndFlash(locatorID: String, proxy: ScrollViewProxy) {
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
    private func runContentExtraction(taskKey: HydrationKey, forceResetAnchors: Bool) async {
        hasCompletedExtractionCheck = false
        let initialItem = liveItem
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
        guard !Task.isCancelled, hydrationKey == taskKey else {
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
        Task { @MainActor in await runContentExtraction(taskKey: hydrationKey, forceResetAnchors: true) }
    }

    private func handleHeadphoneHighlightNotification(_ notification: Notification) {
        guard store.supportsPassageAnnotations(liveItem),
              store.audioPlayer.activeItem?.id == liveItem.id, let locatorID = (notification.userInfo?["locatorID"] as? String) ?? store.audioPlayer.activeLocatorID else { return }
        if notification.userInfo?["alreadySaved"] as? Bool == true {
            showToast(icon: "highlighter", message: "Highlighted spoken passage")
            return
        }
        guard let block = displayBlocks.first(where: { $0.locatorID == locatorID }) else { return }
        let track: HighlightTrack = languageMode == .fullTranslation ? .translation : .original
        let trackText = track == .translation
            ? (LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage, scope: liveItem.textScope) ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage))
            : block.plainText
        let quote = trackText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return }
        let targetItem = ensurePersistedLibraryItem()
        let existing = store.annotation(for: targetItem.id, locatorID: block.locatorID)
        let anchor = HighlightAnchorResolver.makeAnchor(
            locatorID: block.locatorID, in: trackText, selectedUTF16Range: UTF16TextRange(location: 0, length: trackText.utf16.count),
            track: track, viewLanguage: track == .translation ? targetLanguage.rawValue : detectedArticleLanguage,
            contentVersion: readerProjection.contentVersion(for: targetItem.articleID)
        )
        if let anchor {
            _ = store.upsertAnchoredAnnotation(item: targetItem, anchor: anchor, noteBody: existing?.noteBody ?? "", color: existing?.color ?? .yellow, presentationStyle: existing?.presentationStyle ?? .highlight)
        }
        showToast(icon: "highlighter", message: "Highlighted spoken passage")
    }

    private func updateProgress(for block: ContentBlock) {
        activeLocatorID = block.locatorID
        guard !hasExplicitReadChoice else { return }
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

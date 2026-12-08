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
///   in-article `Notebook` sheet (`03D`), `Similar Articles` sheet (`03A`), `Co-Reader`, `Appearance`, & `FullAudioPlayerSheet`
public struct ArticleReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    @State private var safariSheetTarget: SafariSheetTarget? = nil
    @State private var isPresentingAppearance: Bool = false
    @State private var isPresentingCoReader: Bool = false
    @State private var isPresentingAddTags: Bool = false
    @State private var isPresentingNotebook: Bool = false
    @State private var isPresentingSimilar: Bool = false
    @State private var isShowingAuthorDetail: Bool = false
    @State private var pushedSimilarArticle: LibraryItemViewModel? = nil

    @State private var coReaderSelectedBlock: ContentBlock? = nil
    @State private var coReaderSelectedQuote: String? = nil
    @State private var coReaderInitialPrompt: String? = nil
    @State private var editingAnnotationBlock: ContentBlock? = nil
    @State private var editingAnnotationSelectedQuote: String? = nil
    @State private var activeHighlightPopoverLocatorID: String? = nil

    @State private var languageMode: ReaderLanguageMode = .original
    @State private var activeLocatorID: String?
    @State private var citationFlashLocatorID: String?

    @State private var isShowingSearchBar: Bool = false
    @State private var inArticleSearchQuery: String = ""
    @State private var currentSearchMatchIndex: Int = 0
    @FocusState private var isSearchFieldFocused: Bool

    @State private var toastState: ReaderToastState? = nil
    @State private var scrollMetrics = ReaderScrollMetrics()
    @State private var centeredBlockLocatorID: String? = nil
    @State private var lastPersistedProgressRatio: Double = -1
    @State private var didApplyDefaultReaderMode: Bool = false
    @State private var isPresentingMailFallbackAlert: Bool = false
    @State private var isConfirmingDelete: Bool = false
    @State private var isExtractingContent: Bool = false
    @State private var hasCompletedExtractionCheck: Bool = false

    public init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        initialLanguageMode: ReaderLanguageMode = .original,
        initialShowAppearance: Bool = false,
        initialShowCoReader: Bool = false
    ) {
        self.item = item
        self.store = store
        self._languageMode = State(initialValue: initialLanguageMode)
        self._isPresentingAppearance = State(initialValue: initialShowAppearance)
        self._isPresentingCoReader = State(initialValue: initialShowCoReader)
    }

    private var isAudioActiveOnThisArticle: Bool { store.audioPlayer.hasActiveSession && store.audioPlayer.activeItem?.id == liveItem.id }
    private var activeAudioLocatorID: String? { isAudioActiveOnThisArticle ? store.audioPlayer.activeLocatorID : nil }
    private var isScrolledAwayFromAudio: Bool {
        guard isAudioActiveOnThisArticle,
              let activeID = activeAudioLocatorID,
              scrollMetrics.viewportHeight > 0,
              displayBlocks.contains(where: { $0.locatorID == activeID }) else { return false }
        guard let midY = scrollMetrics.blockMidYs[activeID] else { return true }
        return !(0..<scrollMetrics.viewportHeight).contains(midY)
    }
    private var isActiveAudioAboveViewportCenter: Bool {
        guard let activeID = activeAudioLocatorID, let centeredID = centeredBlockLocatorID,
              let activeIdx = displayBlocks.firstIndex(where: { $0.locatorID == activeID }),
              let centeredIdx = displayBlocks.firstIndex(where: { $0.locatorID == centeredID }) else { return true }
        return activeIdx < centeredIdx
    }

    private func updateCenteredBlock(block: ContentBlock, midY: CGFloat) {
        guard block.blockType != "image", block.blockType != "video",
              !block.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        scrollMetrics.blockMidYs[block.locatorID] = midY
        recomputeCenteredBlock()
    }

    private func recomputeCenteredBlock() {
        let viewportHeight = scrollMetrics.viewportHeight
        guard viewportHeight > 0, !scrollMetrics.blockMidYs.isEmpty else { return }
        let targetY = viewportHeight * 0.45
        let inViewport = scrollMetrics.blockMidYs.filter { $0.value > 0 && $0.value < viewportHeight }
        let candidates = inViewport.isEmpty ? scrollMetrics.blockMidYs : inViewport
        let bestID = candidates.min(by: { abs($0.value - targetY) < abs($1.value - targetY) })?.key
        if let bestID, bestID != centeredBlockLocatorID {
            withAnimation(.snappy(duration: 0.18)) { centeredBlockLocatorID = bestID }
        }
    }

    private struct SafariSheetTarget: Identifiable { let id = UUID(); let url: URL }
    private struct ReaderToastState: Equatable {
        let icon: String; let message: String; let undoActionTitle: String?; let undoKind: UndoKind?
        enum UndoKind: Equatable { case restoreState; case restoreAnnotation(ReaderAnnotation) }
    }
    private var appearanceLayoutKey: String {
        "\(store.appearance.fontFamily.rawValue)-\(store.appearance.fontSize)-\(store.appearance.lineSpacing)-\(store.appearance.marginWidth.rawValue)"
    }
    private var liveItem: LibraryItemViewModel { store.items.first(where: { $0.id == item.id }) ?? item }
    private var isBookmarked: Bool { store.items.contains(where: { $0.id == liveItem.id && $0.state == .queue }) }
    private var theme: ReaderTheme { store.appearance.theme }
    private var hasQueuedPlaceholderBlock: Bool {
        liveItem.importStatus == "queued" || liveItem.blocks.contains { $0.plainText.hasPrefix("Queued for extraction") }
    }

    private var displayBlocks: [ContentBlock] {
        var enriched = ArticleEditorialMetadata.enrichedBlocks(for: liveItem)
            .filter { !$0.plainText.hasPrefix("Queued for extraction") }
        if let first = enriched.first,
           first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(liveItem.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            enriched.removeFirst()
        }
        // Avoid rendering the cover/hero image twice (only deduplicate against the actually rendered hero banner)
        if let heroURL = ArticleEditorialMetadata.heroBannerURL(for: liveItem)?.absoluteString,
           let dupIndex = enriched.firstIndex(where: { $0.blockType == "image" && $0.mediaRef == heroURL }) {
            enriched.remove(at: dupIndex)
        }
        return enriched
    }

    private var targetLanguage: SupportedLanguage { store.languagePreferences.preferredReadLanguage }
    private func activeDisplayText(for block: ContentBlock) -> String {
        let translated = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage)
            ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
        switch languageMode {
        case .original: return block.plainText
        case .fullTranslation: return targetLanguage == .en ? block.plainText : translated
        case .bilingual:
            guard targetLanguage != .en, translated != block.plainText else { return block.plainText }
            return "\(block.plainText)\n\(translated)"
        }
    }
    private var searchMatchingBlocks: [ContentBlock] {
        let needle = inArticleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return displayBlocks.filter { activeDisplayText(for: $0).lowercased().contains(needle) }
    }
    private var currentSearchMatchLocatorID: String? {
        guard isShowingSearchBar, !searchMatchingBlocks.isEmpty else { return nil }
        return searchMatchingBlocks[min(max(0, currentSearchMatchIndex), searchMatchingBlocks.count - 1)].locatorID
    }
    private var similarCandidates: [DiscoverCardItem] {
        let filtered = DiscoverCuratedCatalog.allCards.filter { $0.title.caseInsensitiveCompare(liveItem.title) != .orderedSame }
        return filtered.isEmpty ? DiscoverCuratedCatalog.allCards : filtered
    }
    private var formattedPublishDate: String { (liveItem.publishedAt ?? liveItem.savedAt).formatted(date: .abbreviated, time: .omitted) }

    public var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                theme.backgroundColor(for: systemColorScheme).ignoresSafeArea()

                let previewTextBlocks = displayBlocks.filter { $0.blockType != "image" && $0.blockType != "video" }
                let isPaywallHandoff = !liveItem.isTranscriptItem && liveItem.accessState == .paywallPreview
                let isDirectPaywallHandoff = isPaywallHandoff && previewTextBlocks.isEmpty
                let isAwaitingExtraction = displayBlocks.isEmpty && !isPaywallHandoff && (isExtractingContent || liveItem.importStatus == "queued" || (!hasCompletedExtractionCheck && hasQueuedPlaceholderBlock))
                let heroBannerURL: URL? = (isAwaitingExtraction || isDirectPaywallHandoff) ? nil : ArticleEditorialMetadata.heroBannerURL(for: liveItem)
                ScrollView {
                    VStack(spacing: 0) {
                        if let heroBannerURL {
                            ArticleHeroBannerView(url: heroBannerURL, caption: ArticleEditorialMetadata.heroCaption(for: liveItem), theme: theme, horizontalPadding: store.appearance.marginWidth.horizontalPadding)
                        }
                        LazyVStack(alignment: .leading, spacing: 18) {
                            if isAwaitingExtraction {
                                ArticleLoadingSkeletonView(theme: theme)
                            } else if isDirectPaywallHandoff {
                                PaywallDirectHandoffView(
                                    item: liveItem,
                                    theme: theme,
                                    onOpenOriginal: { presentWebView() },
                                    onKeepInQueue: { dismiss() }
                                )
                            } else if isPaywallHandoff {
                                articleHeader
                                PaywallPreviewHandoffSection(
                                    item: liveItem,
                                    previewBlocks: previewTextBlocks,
                                    appearance: store.appearance,
                                    theme: theme,
                                    onOpenOriginal: { presentWebView() },
                                    onArchive: { archiveCurrentArticle() },
                                    onRemoveFromQueue: { deleteCurrentArticle() }
                                )
                            } else {
                                articleHeader

                                if languageMode != .original && targetLanguage != .en {
                                    mtDisclosureBanner(proxy: proxy)
                                }

                                let hasSubstantialBody = previewTextBlocks.count >= 5
                                let showsAccessBanner = !liveItem.isTranscriptItem && !hasSubstantialBody
                                    && liveItem.accessState != .publicFull && liveItem.accessState != .authorizedFull
                                if showsAccessBanner {
                                    AccessStateBannerView(
                                        accessState: liveItem.accessState,
                                        fallbackReason: liveItem.fallbackReason,
                                        surfaceColor: theme.secondarySurfaceColor(for: systemColorScheme),
                                        onOpenOriginal: { presentWebView() },
                                        onRetry: { retryExtraction() }
                                    )
                                }

                                if displayBlocks.isEmpty && !showsAccessBanner {
                            ContentUnavailableView {
                                Label("Original Page Available", systemImage: "safari")
                            } description: {
                                Text("Structured text blocks could not be extracted for this page.")
                            } actions: {
                                HStack(spacing: 10) {
                                    Button { presentWebView() } label: {
                                        Text("Open in Safari").font(.subheadline.weight(.semibold)).foregroundStyle(Color(uiColor: .systemBackground))
                                            .padding(.horizontal, 18).frame(minHeight: 44).background(Color.primary, in: Capsule()).contentShape(Capsule())
                                    }.buttonStyle(.plain)
                                    Button { retryExtraction() } label: {
                                        Text("Retry").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                            .padding(.horizontal, 18).frame(minHeight: 44).background(theme.secondarySurfaceColor(for: systemColorScheme), in: Capsule()).contentShape(Capsule())
                                    }.buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 24)
                        } else if !displayBlocks.isEmpty {
                            ForEach(displayBlocks) { block in
                                let annotation = store.annotation(for: liveItem.id, locatorID: block.locatorID)
                                let isAudioActive = store.audioPlayer.activeItem?.id == liveItem.id
                                    && store.audioPlayer.activeLocatorID == block.locatorID
                                let isCenteredAudioPreview = isScrolledAwayFromAudio
                                    && centeredBlockLocatorID == block.locatorID
                                    && !isAudioActive
                                let isCitationFlash = citationFlashLocatorID == block.locatorID
                                let isHighlightPopoverVisible = activeHighlightPopoverLocatorID == block.locatorID && annotation != nil

                                ReaderContentBlockView(
                                    block: block,
                                    languageMode: languageMode,
                                    targetLanguage: targetLanguage,
                                    appearance: store.appearance,
                                    annotation: annotation,
                                    isAudioPlayingBlock: isAudioActive,
                                    isPlayingAudio: isAudioActiveOnThisArticle && store.audioPlayer.isPlaying,
                                    audioTickState: isAudioActive ? store.audioPlayer.tickState : nil,
                                    isCenteredAudioPreview: isCenteredAudioPreview,
                                    searchQuery: isShowingSearchBar ? inArticleSearchQuery : "",
                                    isCurrentSearchMatch: currentSearchMatchLocatorID == block.locatorID,
                                    isCitationFlash: isCitationFlash,
                                    isHighlightPopoverVisible: isHighlightPopoverVisible,
                                    onToggleHighlightPopover: {
                                        scrollMetrics.lastPopoverToggleTime = ProcessInfo.processInfo.systemUptime
                                        withAnimation(.snappy(duration: 0.2)) {
                                            activeHighlightPopoverLocatorID = (annotation != nil && activeHighlightPopoverLocatorID != block.locatorID) ? block.locatorID : nil
                                        }
                                    },
                                    onQuickHighlight: { color, selectedQuote in
                                        let quote = (selectedQuote?.isEmpty == false) ? selectedQuote! : activeDisplayText(for: block)
                                        _ = store.upsertAnnotation(
                                            item: liveItem,
                                            locatorID: block.locatorID,
                                            quotedText: quote,
                                            noteBody: annotation?.noteBody ?? "",
                                            color: color,
                                            viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue
                                        )
                                        withAnimation(.snappy(duration: 0.2)) { activeHighlightPopoverLocatorID = block.locatorID }
                                    },
                                    onEditNote: { selectedQuote in
                                        activeHighlightPopoverLocatorID = nil
                                        editingAnnotationSelectedQuote = selectedQuote
                                        editingAnnotationBlock = block
                                    },
                                    onCopyText: {
                                        #if canImport(UIKit)
                                        let quoted = annotation?.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                        UIPasteboard.general.string = quoted.isEmpty ? activeDisplayText(for: block) : quoted
                                        #endif
                                        withAnimation(.snappy(duration: 0.2)) { activeHighlightPopoverLocatorID = nil }
                                        showToast(icon: "doc.on.doc", message: "Copied passage")
                                    },
                                    onAskCoReader: { selectedQuote in
                                        activeHighlightPopoverLocatorID = nil
                                        coReaderSelectedQuote = selectedQuote
                                        coReaderSelectedBlock = block
                                        coReaderInitialPrompt = nil
                                        isPresentingCoReader = true
                                    },
                                    onRemoveHighlight: {
                                        if let annotation {
                                            let removed = annotation
                                            store.deleteAnnotation(id: annotation.id)
                                            showToast(icon: "trash", message: "Highlight removed", undoActionTitle: "Undo", undoKind: .restoreAnnotation(removed))
                                        }
                                        withAnimation(.snappy(duration: 0.2)) { activeHighlightPopoverLocatorID = nil }
                                    },
                                    onListenFromHere: {
                                        startAudio(startingAt: block.locatorID, expandPlayer: false)
                                    }
                                )
                                .id(block.locatorID)
                                .onGeometryChange(for: CGFloat.self) { geo in
                                    geo.frame(in: .named("readerScroll")).midY
                                } action: { midY in
                                    updateCenteredBlock(block: block, midY: midY)
                                }
                                .onDisappear {
                                    scrollMetrics.blockMidYs.removeValue(forKey: block.locatorID)
                                    recomputeCenteredBlock()
                                }
                            }
                            }
                        }
                        }
                        .padding(.horizontal, store.appearance.marginWidth.horizontalPadding)
                        .padding(.top, heroBannerURL != nil ? 16 : 12)
                        .padding(.bottom, 120)
                        .frame(maxWidth: 740, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                }
                .ignoresSafeArea(edges: heroBannerURL != nil ? .top : [])
                .environment(\.openURL, OpenURLAction { url in
                    guard let s = url.scheme?.lowercased(), s == "http" || s == "https",
                          let saved = store.saveURL(url.absoluteString, silentDuplicateBanner: true)?.item else { return .systemAction }
                    pushedSimilarArticle = saved; return .handled
                })
                .coordinateSpace(name: "readerScroll")
                .readerPodSoftScrollEdges()
                .onGeometryChange(for: CGFloat.self) { geo in
                    geo.size.height
                } action: { newHeight in
                    scrollMetrics.viewportHeight = newHeight
                }
                .overlay(alignment: .top) {
                    if isScrolledAwayFromAudio, let activeID = activeAudioLocatorID {
                        Button {
                            withAnimation(.easeInOut(duration: 0.35)) {
                                proxy.scrollTo(activeID, anchor: .center)
                                centeredBlockLocatorID = activeID
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: isActiveAudioAboveViewportCenter ? "arrow.up" : "arrow.down")
                                    .font(.caption.weight(.bold))
                                Text("Back to current")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .frame(minHeight: 44)
                            .readerPodGlassCapsule()
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .accessibilityLabel("Back to current playing paragraph")
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard ProcessInfo.processInfo.systemUptime - scrollMetrics.lastPopoverToggleTime > 0.15 else { return }
                    if activeHighlightPopoverLocatorID != nil {
                        withAnimation(.snappy(duration: 0.2)) {
                            activeHighlightPopoverLocatorID = nil
                        }
                    }
                }

                Color.black
                    .opacity(max(0, min(0.75, (1.0 - store.appearance.brightness) * 0.75)))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                // Bottom Overlay: Toast / Mini Player / Floating Pills
                VStack(spacing: 10) {
                    if let toast = toastState {
                        DiscoverDarkToastBar(
                            systemImage: toast.icon,
                            message: toast.message,
                            undoTitle: toast.undoActionTitle,
                            onUndo: toast.undoKind.map { kind in
                                {
                                    switch kind {
                                    case .restoreState: store.performUndo()
                                    case .restoreAnnotation(let ann):
                                        if !store.annotations.contains(where: { $0.id == ann.id }) {
                                            store.annotations.insert(ann, at: 0)
                                        }
                                    }
                                    withAnimation(.snappy) { toastState = nil }
                                }
                            }
                        )
                        .padding(.horizontal, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if !isShowingSearchBar {
                        if store.audioPlayer.hasActiveSession {
                            AudioMiniPlayerView(controller: store.audioPlayer) {
                                store.audioPlayer.isExpandedPlayerPresented = true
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if isShowingSearchBar {
                    inArticleBottomSearchBar(proxy: proxy)
                }
            }
            .toolbar(.hidden, for: .tabBar)
            .task(id: liveItem.id) {
                hasCompletedExtractionCheck = false
                if displayBlocks.isEmpty { isExtractingContent = true }
                await store.ensureExtractedIfPlaceholder(for: liveItem.id)
                isExtractingContent = false
                hasCompletedExtractionCheck = true
                if languageMode == .bilingual || languageMode == .fullTranslation {
                    if store.languagePreferences.preferredReadLanguage == .en {
                        store.languagePreferences.preferredReadLanguage = .zhHans
                    }
                    await requestLiveTranslationsIfNeeded()
                }
            }
            .onAppear {
                store.activeReaderDepth += 1
                if !didApplyDefaultReaderMode {
                    didApplyDefaultReaderMode = true
                    if languageMode == .original {
                        let storedMode = UserDefaults.standard.string(forKey: "readerpod.reader.defaultMode")
                        if storedMode == "bilingual" { languageMode = .bilingual }
                        else if storedMode == "translated" || storedMode == ReaderLanguageMode.fullTranslation.rawValue { languageMode = .fullTranslation }
                        else if store.languagePreferences.autoTranslateArticles && targetLanguage != .en { languageMode = .bilingual }
                    }
                    if languageMode == .bilingual || languageMode == .fullTranslation {
                        if store.languagePreferences.preferredReadLanguage == .en {
                            store.languagePreferences.preferredReadLanguage = .zhHans
                        }
                        Task { await requestLiveTranslationsIfNeeded() }
                    }
                }
                if let pending = store.pendingJumpLocatorID {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending, proxy: proxy)
                } else if let savedLocator = liveItem.progressLocatorID,
                          let savedIdx = displayBlocks.firstIndex(where: { $0.locatorID == savedLocator }),
                          savedIdx >= 4 {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .center)
                }
            }
            .onDisappear {
                store.activeReaderDepth = max(0, store.activeReaderDepth - 1)
                isPresentingAppearance = false; isPresentingCoReader = false
                isPresentingAddTags = false
                isPresentingNotebook = false; isPresentingSimilar = false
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
            .onChange(of: languageMode) { _, newMode in
                if isShowingSearchBar { currentSearchMatchIndex = 0 }
                if newMode == .bilingual || newMode == .fullTranslation {
                    if store.languagePreferences.preferredReadLanguage == .en {
                        store.languagePreferences.preferredReadLanguage = .zhHans
                    }
                    Task { await requestLiveTranslationsIfNeeded() }
                }
                if store.audioPlayer.activeItem?.id == liveItem.id, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: newMode != .original, targetLanguage: targetLanguage)
                }
                if let preserved = activeLocatorID {
                    Task { @MainActor in await Task.yield(); proxy.scrollTo(preserved, anchor: .top) }
                }
            }
            .onChange(of: targetLanguage) { _, newLang in
                if isShowingSearchBar { currentSearchMatchIndex = 0 }
                if languageMode == .bilingual || languageMode == .fullTranslation {
                    Task { await requestLiveTranslationsIfNeeded() }
                }
                if store.audioPlayer.activeItem?.id == liveItem.id, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: languageMode != .original, targetLanguage: newLang)
                }
            }
            .onChange(of: appearanceLayoutKey) { _, _ in
                if let preserved = activeLocatorID {
                    Task { @MainActor in await Task.yield(); proxy.scrollTo(preserved, anchor: .top) }
                }
            }
            .onChange(of: store.audioPlayer.activeLocatorID) { oldID, newAudioLocator in
                guard let newAudioLocator, store.audioPlayer.activeItem?.id == liveItem.id else { return }
                let oldInViewport = oldID.flatMap { scrollMetrics.blockMidYs[$0] }.map {
                    scrollMetrics.viewportHeight > 0 && (0..<scrollMetrics.viewportHeight).contains($0)
                } ?? false
                guard centeredBlockLocatorID == oldID || oldInViewport || !isScrolledAwayFromAudio else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(newAudioLocator, anchor: .center)
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    readerToolbarButtons
                }
            }
            .navigationDestination(isPresented: $isShowingAuthorDetail) {
                AuthorDetailView(
                    authorName: resolvedAuthorDisplayName,
                    sourceDomain: liveItem.sourceDomain,
                    store: store
                )
            }
            .navigationDestination(item: $pushedSimilarArticle) { article in
                ArticleReaderView(item: article, store: store)
            }
            .sheet(isPresented: $isPresentingCoReader) {
                let effectiveCoReaderBlock = coReaderSelectedBlock.map { block in
                    (coReaderSelectedQuote?.isEmpty == false)
                        ? ContentBlock(locatorID: block.locatorID, position: block.position, blockType: block.blockType, plainText: coReaderSelectedQuote!, mediaRef: block.mediaRef)
                        : block
                }
                CoReaderSheetView(
                    item: liveItem,
                    store: store,
                    selectedBlock: effectiveCoReaderBlock,
                    initialPrompt: coReaderInitialPrompt,
                    onJumpToLocator: { locatorID in
                        jumpAndFlash(locatorID: locatorID, proxy: proxy)
                    }
                )
            }
            .sheet(isPresented: $store.audioPlayer.isExpandedPlayerPresented) {
                FullAudioPlayerSheet(
                    controller: store.audioPlayer,
                    onSelectLocator: { locatorID in
                        jumpAndFlash(locatorID: locatorID, proxy: proxy)
                    }
                )
            }
            .sheet(isPresented: $isPresentingNotebook) {
                ArticleNotebookSheetView(
                    item: liveItem,
                    store: store,
                    onJumpToLocator: { locatorID in
                        jumpAndFlash(locatorID: locatorID, proxy: proxy)
                    }
                )
            }
            .sheet(isPresented: $isPresentingAddTags) {
                AddTagsSheetView(
                    existingTags: liveItem.tags,
                    onCommit: { committedTags in
                        if Set(committedTags) != Set(liveItem.tags) {
                            store.setTags(committedTags, for: liveItem.id)
                            showToast(icon: "tag.fill", message: "Tags updated")
                        }
                    }
                )
            }
            .sheet(isPresented: $isPresentingSimilar) {
                SimilarArticlesSheet(
                    seedTitle: liveItem.title,
                    candidates: similarCandidates,
                    store: store,
                    onOpen: { card in
                        isPresentingSimilar = false
                        let saved = store.saveDiscoverCard(card)
                        pushedSimilarArticle = saved
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isPresentingAppearance) {
            AppearanceSheetView(
                settings: $store.appearance,
                searchQuery: $inArticleSearchQuery,
                onActivateSearch: {
                    isShowingSearchBar = true
                    isSearchFieldFocused = true
                }
            )
        }
        .sheet(item: $editingAnnotationBlock) { block in
            let existingAnnotation = store.annotation(for: liveItem.id, locatorID: block.locatorID)
            let activeText = (editingAnnotationSelectedQuote?.isEmpty == false)
                ? editingAnnotationSelectedQuote!
                : ((existingAnnotation?.quotedText.isEmpty == false) ? existingAnnotation!.quotedText : activeDisplayText(for: block))
            BlockAnnotationEditorSheet(
                item: liveItem,
                block: block,
                quotedText: activeText,
                existing: existingAnnotation,
                viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue,
                onSave: { color, note in
                    _ = store.upsertAnnotation(
                        item: liveItem,
                        locatorID: block.locatorID,
                        quotedText: activeText,
                        noteBody: note,
                        color: color,
                        viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue
                    )
                },
                onDelete: {
                    if let existing = store.annotation(for: liveItem.id, locatorID: block.locatorID) {
                        store.deleteAnnotation(id: existing.id)
                        showToast(icon: "trash", message: "Highlight removed", undoActionTitle: "Undo", undoKind: .restoreAnnotation(existing))
                    }
                }
            )
        }
        .sheet(item: $safariSheetTarget) { target in
            SafariFallbackView(url: target.url)
                .ignoresSafeArea()
        }
        .alert("Mail Unavailable", isPresented: $isPresentingMailFallbackAlert) {
            Button("Copy Email") {
                #if canImport(UIKit)
                UIPasteboard.general.string = "support@getreaderpod.app"
                #endif
                showToast(icon: "doc.on.doc", message: "Copied support@getreaderpod.app")
            }
            Button("OK", role: .cancel) {}
        } message: { Text("Email support@getreaderpod.app with the article URL to report an issue.") }
        .confirmationDialog("Delete article?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Article", role: .destructive) { deleteCurrentArticle() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("This permanently removes the article from your library.") }
    }

    // MARK: - Top-Right Liquid Glass Toolbar Group (▷ | 🌐 | 🔖 | •••)

    @ViewBuilder
    private var readerToolbarButtons: some View {
        // ▷ Listen (outlined play matching Figma 03A)
        Button {
            if store.audioPlayer.activeItem?.id == liveItem.id {
                store.audioPlayer.togglePlayPause()
            } else {
                startAudio(startingAt: activeLocatorID, expandPlayer: false)
            }
        } label: {
            Image(
                systemName: (store.audioPlayer.activeItem?.id == liveItem.id && store.audioPlayer.isPlaying)
                    ? "pause"
                    : "play"
            )
            .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Listen to article")

        // 🌐 Translate (replaces Share in top-level pill; Share moved to ••• menu)
        Menu {
            Section("Display Mode") {
                ForEach(ReaderLanguageMode.allCases) { mode in
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            languageMode = mode
                        }
                    } label: {
                        HStack {
                            Text(mode.fullLabel)
                            if languageMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
            Section("Target Language") {
                ForEach(SupportedLanguage.allCases.filter { $0 != .en }) { lang in
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            store.languagePreferences.preferredReadLanguage = lang
                            if languageMode == .original {
                                languageMode = .bilingual
                            }
                        }
                    } label: {
                        HStack {
                            Text(lang.humanName)
                            if targetLanguage == lang {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        } label: {
            if LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage) {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "translate")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(languageMode == .original ? .primary : Color(uiColor: .systemBlue))
            }
        }
        .accessibilityLabel("Translate article")

        // 🔖 Bookmark / Save (Figma 03B)
        Button {
            let targetState: LibraryState = isBookmarked ? .archive : .queue
            withAnimation(.snappy(duration: 0.2)) {
                store.moveItem(liveItem.id, to: targetState)
            }
            showToast(
                icon: targetState == .queue ? "bookmark.fill" : "archivebox.fill",
                message: targetState == .queue ? "Saved to Queue" : "Archived",
                undoActionTitle: "Undo",
                undoKind: .restoreState
            )
        } label: {
            Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel(isBookmarked ? "Saved in Queue" : "Save to Queue")

        // ••• More (All Figma 03B + 03C + 03E grouped items)
        Menu {
            // Group 1: Share, Web view & Report
            Section {
                if let shareURL = URL(string: liveItem.canonicalURL) {
                    ShareLink(item: shareURL, subject: Text(liveItem.title)) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }

                Button {
                    presentWebView()
                } label: {
                    Label("Web view", systemImage: "safari")
                }

                Button {
                    reportArticleIssue()
                } label: {
                    Label("Report an issue", systemImage: "exclamationmark.bubble")
                }
            }

            // Group 2: Appearance, Open in browser, Summarize
            Section {
                Button {
                    isPresentingAppearance = true
                } label: {
                    Label("Appearance", systemImage: "textformat.size")
                }

                Button {
                    openInExternalBrowser()
                } label: {
                    Label("Open in browser", systemImage: "arrow.up.right")
                }

                Button {
                    coReaderSelectedBlock = nil
                    coReaderSelectedQuote = nil
                    coReaderInitialPrompt = nil
                    isPresentingCoReader = true
                } label: {
                    Label("Summarize", systemImage: "sparkles")
                }
            }

            // Group 3: Favorite, Add tags, Open notebook, Archive, Delete
            Section {
                Button {
                    let willFavorite = !liveItem.isFavorite
                    store.toggleFavorite(liveItem.id)
                    showToast(
                        icon: willFavorite ? "star.fill" : "star.slash",
                        message: willFavorite ? "Favorited" : "Removed from Favorites"
                    )
                } label: {
                    Label(
                        liveItem.isFavorite ? "Unfavorite" : "Favorite",
                        systemImage: liveItem.isFavorite ? "star.fill" : "star"
                    )
                }

                Button {
                    isPresentingAddTags = true
                } label: {
                    Label("Add tags", systemImage: "tag")
                }

                Button {
                    isPresentingNotebook = true
                } label: {
                    Label("Open notebook", systemImage: "book.pages")
                }

                Button {
                    archiveCurrentArticle()
                } label: {
                    Label(
                        liveItem.state == .archive ? "Move to Queue" : "Archive",
                        systemImage: "archivebox"
                    )
                }

                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }

            // Group 4: More like this, Find in article, Co-Reader, Language
            Section {
                Button {
                    isPresentingSimilar = true
                } label: {
                    Label("More like this", systemImage: "square.stack")
                }

                Button {
                    isShowingSearchBar = true
                    isSearchFieldFocused = true
                } label: {
                    Label("Find in article", systemImage: "magnifyingglass")
                }

                Button {
                    coReaderSelectedBlock = nil
                    coReaderSelectedQuote = nil
                    coReaderInitialPrompt = nil
                    isPresentingCoReader = true
                } label: {
                    Label("Ask Folio", systemImage: "sparkles")
                }

                Menu {
                    Picker("Reading Mode", selection: $languageMode) {
                        ForEach(ReaderLanguageMode.allCases) { mode in
                            Label(mode.fullLabel, systemImage: mode.systemImage)
                                .tag(mode)
                        }
                    }

                    Divider()

                    ForEach(SupportedLanguage.allCases) { lang in
                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                store.languagePreferences.preferredReadLanguage = lang
                                if lang == .en {
                                    languageMode = .original
                                } else if languageMode == .original {
                                    languageMode = .bilingual
                                }
                            }
                        } label: {
                            HStack {
                                Text(lang.humanName)
                                if lang == targetLanguage {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label("Language: \(languageMode.shortLabel)", systemImage: "globe")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("More reading options")
    }

    // MARK: - Bottom Floating Controls (More like this + [Trash | Archive])

    @ViewBuilder
    private var bottomFloatingPills: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 16) {
                bottomFloatingPillsRow
            }
        } else {
            bottomFloatingPillsRow
        }
    }

    private var bottomFloatingPillsRow: some View {
        HStack {
            // Bottom-left: More like this glass pill
            Button {
                isPresentingSimilar = true
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "square.stack")
                        .font(.subheadline.weight(.medium))
                    Text("More like this")
                        .font(.subheadline.weight(.medium))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .readerPodGlassCapsule()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            // Bottom-right: [Trash | Archive] glass pill
            HStack(spacing: 4) {
                Button {
                    isConfirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete article")

                Button {
                    archiveCurrentArticle()
                } label: {
                    Image(systemName: liveItem.state == .archive ? "archivebox.fill" : "archivebox")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(liveItem.state == .archive ? "Move to Queue" : "Archive article")
            }
            .padding(.horizontal, 6)
            .readerPodGlassCapsule()
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Article Header & Hero Editorial Artwork (Figma `03A_reader_top`)

    private var resolvedAuthorProfile: AuthorEntityProfile? {
        AuthorDirectory.profile(forDomain: liveItem.sourceDomain) ?? AuthorDirectory.profile(forAuthorName: liveItem.authorsDisplay)
    }
    private var resolvedAuthorDisplayName: String {
        let raw = liveItem.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if let profile = resolvedAuthorProfile, raw.isEmpty || raw.contains(".") || raw.caseInsensitiveCompare(liveItem.sourceDomain) == .orderedSame { return profile.displayName }
        return raw.isEmpty ? liveItem.sourceDomain : raw
    }
    private var articleHeader: some View {
        ArticleReaderHeaderView(item: liveItem, languageMode: languageMode, targetLanguage: targetLanguage, appearance: store.appearance, authorDisplayName: resolvedAuthorDisplayName, authorProfile: resolvedAuthorProfile, formattedPublishDate: formattedPublishDate, onTapAuthor: { isShowingAuthorDetail = true }, onTapSummary: {
            coReaderSelectedBlock = nil; coReaderSelectedQuote = nil; coReaderInitialPrompt = nil; isPresentingCoReader = true
        })
    }

    @ViewBuilder
    private func mtDisclosureBanner(proxy: ScrollViewProxy) -> some View {
        let isTranslating = LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage)
        let hasCachedTranslations = displayBlocks.contains { block in
            LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage) != nil
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage) != block.plainText
        }
        let isUnavailable = !isTranslating && !hasCachedTranslations
            && (LiveTranslationCache.shared.hasFailed(articleID: liveItem.articleID, targetLanguage: targetLanguage) || store.isOfflineMode)
        if isUnavailable {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Text("Translation unavailable")
                    .font(.subheadline)
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                Spacer()
                Button {
                    Task { await requestLiveTranslationsIfNeeded() }
                } label: {
                    Text("Retry")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBlue))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(store.isOfflineMode)
            }
            .padding(.horizontal, 14)
            .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    // MARK: - Keyboard-Docked Bottom In-Article Find Bar (Figma `03C_in_article_search`)

    private func inArticleBottomSearchBar(proxy: ScrollViewProxy) -> some View {
        ReaderFindBarView(
            query: $inArticleSearchQuery,
            currentMatchIndex: $currentSearchMatchIndex,
            matchCount: searchMatchingBlocks.count,
            isFocused: $isSearchFieldFocused,
            backgroundColor: theme.backgroundColor(for: systemColorScheme),
            onQueryChanged: {
                currentSearchMatchIndex = 0
                if let first = searchMatchingBlocks.first {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(first.locatorID, anchor: .center)
                    }
                }
            },
            onPreviousMatch: {
                guard !searchMatchingBlocks.isEmpty else { return }
                currentSearchMatchIndex = (currentSearchMatchIndex - 1 + searchMatchingBlocks.count) % searchMatchingBlocks.count
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(searchMatchingBlocks[currentSearchMatchIndex].locatorID, anchor: .center)
                }
            },
            onNextMatch: {
                guard !searchMatchingBlocks.isEmpty else { return }
                currentSearchMatchIndex = (currentSearchMatchIndex + 1) % searchMatchingBlocks.count
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(searchMatchingBlocks[currentSearchMatchIndex].locatorID, anchor: .center)
                }
            },
            onDone: {
                isSearchFieldFocused = false
                isShowingSearchBar = false
                inArticleSearchQuery = ""
            }
        )
    }

    // MARK: - Helpers

    private func validatedArticleURL() -> URL? {
        guard let url = URL(string: liveItem.canonicalURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    private func presentWebView() {
        guard let url = validatedArticleURL() else {
            showToast(icon: "exclamationmark.triangle", message: "Invalid article URL")
            return
        }
        safariSheetTarget = SafariSheetTarget(url: url)
    }

    private func openInExternalBrowser() {
        guard let url = validatedArticleURL() else {
            showToast(icon: "exclamationmark.triangle", message: "Invalid article URL")
            return
        }
        openURL(url)
    }

    private func reportArticleIssue() {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@getreaderpod.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ReaderPod Issue Report: \(liveItem.title)"),
            URLQueryItem(name: "body", value: "Article: \(liveItem.title)\nURL: \(liveItem.canonicalURL)\n\nDescribe the issue:\n")
        ]
        guard let mailURL = components.url else { isPresentingMailFallbackAlert = true; return }
        openURL(mailURL) { accepted in if !accepted { isPresentingMailFallbackAlert = true } }
    }

    private func archiveCurrentArticle() {
        let targetState: LibraryState = liveItem.state == .archive ? .queue : .archive
        store.moveItem(liveItem.id, to: targetState)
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
        guard languageMode == .bilingual || languageMode == .fullTranslation, targetLanguage != .en else { return }
        await LiveTranslationCache.shared.requestArticleTranslation(
            articleID: liveItem.articleID,
            blocks: displayBlocks,
            targetLanguage: targetLanguage,
            articleTitle: liveItem.title,
            priorityLocatorID: centeredBlockLocatorID ?? activeLocatorID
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

    private func startAudio(startingAt locatorID: String?, expandPlayer: Bool) {
        if liveItem.progressRatio >= 0.95 { store.setReadStatus(itemID: liveItem.id, isRead: false) }
        let mode: AudioTrackMode = store.languagePreferences.ttsFollowsReadingLanguage
            ? (languageMode == .original ? .original : .translated) : store.audioPlayer.audioMode
        store.audioPlayer.startListening(item: liveItem, mode: mode, targetLanguage: targetLanguage, startingAtLocatorID: locatorID)
        if expandPlayer { store.audioPlayer.isExpandedPlayerPresented = true }
    }

    private func jumpAndFlash(locatorID: String, proxy: ScrollViewProxy) {
        activeLocatorID = locatorID
        citationFlashLocatorID = locatorID
        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(locatorID, anchor: .center) }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2000))
            if citationFlashLocatorID == locatorID { citationFlashLocatorID = nil }
        }
    }

    private func retryExtraction() {
        guard !isExtractingContent else { return }
        Task { @MainActor in
            isExtractingContent = true
            hasCompletedExtractionCheck = false
            await store.ensureExtractedIfPlaceholder(for: liveItem.id)
            isExtractingContent = false
            hasCompletedExtractionCheck = true
        }
    }

    private func updateProgress(for block: ContentBlock) {
        activeLocatorID = block.locatorID
        guard liveItem.sourceType != .podcast, liveItem.sourceType != .youtube,
              !displayBlocks.isEmpty, !hasQueuedPlaceholderBlock,
              let idx = displayBlocks.firstIndex(where: { $0.id == block.id }) else { return }
        // Don't record a mid-page resume locator while the reader is still on the opening screen.
        guard idx >= 4 else { return }
        let ratio = min(1.0, Double(idx + 1) / Double(displayBlocks.count))
        if abs(ratio - lastPersistedProgressRatio) >= 0.08 || idx == displayBlocks.count - 1 {
            lastPersistedProgressRatio = ratio
            store.updateReadingProgress(itemID: liveItem.id, locatorID: block.locatorID, ratio: ratio)
        }
    }
}

/// Plain non-observed reference holder for 120Hz scroll geometry so scrolling never triggers
/// full-view SwiftUI invalidation storms (only `centeredBlockLocatorID` changes invalidate).
private final class ReaderScrollMetrics {
    var viewportHeight: CGFloat = 0
    var blockMidYs: [String: CGFloat] = [:]
    var lastPopoverToggleTime: TimeInterval = 0
}


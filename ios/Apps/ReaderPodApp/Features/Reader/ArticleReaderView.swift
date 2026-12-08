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
    @State private var isPresentingSummary: Bool = false
    @State private var isPresentingAddTags: Bool = false
    @State private var isPresentingNotebook: Bool = false
    @State private var isPresentingSimilar: Bool = false
    @State private var isShowingAuthorDetail: Bool = false
    @State private var pushedSimilarArticle: LibraryItemViewModel? = nil

    @State private var coReaderSelectedBlock: ContentBlock? = nil
    @State private var coReaderInitialPrompt: String? = nil
    @State private var editingAnnotationBlock: ContentBlock? = nil
    @State private var activeHighlightPopoverLocatorID: String? = nil

    @State private var languageMode: ReaderLanguageMode = .original
    @State private var activeLocatorID: String?
    @State private var citationFlashLocatorID: String?

    @State private var isShowingSearchBar: Bool = false
    @State private var inArticleSearchQuery: String = ""
    @State private var currentSearchMatchIndex: Int = 0
    @FocusState private var isSearchFieldFocused: Bool

    @State private var suppressAutoExpandAudio: Bool = false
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
        guard isAudioActiveOnThisArticle, let activeID = activeAudioLocatorID, let centeredID = centeredBlockLocatorID else { return false }
        return centeredID != activeID
    }
    private var isActiveAudioAboveViewportCenter: Bool {
        guard let activeID = activeAudioLocatorID, let centeredID = centeredBlockLocatorID,
              let activeIdx = displayBlocks.firstIndex(where: { $0.locatorID == activeID }),
              let centeredIdx = displayBlocks.firstIndex(where: { $0.locatorID == centeredID }) else { return true }
        return activeIdx < centeredIdx
    }

    private func updateCenteredBlock(locatorID: String, midY: CGFloat) {
        scrollMetrics.blockMidYs[locatorID] = midY
        let viewportHeight = scrollMetrics.viewportHeight
        guard viewportHeight > 0 else { return }
        let targetY = viewportHeight * 0.45
        var bestID: String?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (id, y) in scrollMetrics.blockMidYs where y > 0 && y < viewportHeight {
            let dist = abs(y - targetY)
            if dist < bestDistance {
                bestDistance = dist
                bestID = id
            }
        }
        if let bestID, bestID != centeredBlockLocatorID {
            withAnimation(.snappy(duration: 0.2)) {
                centeredBlockLocatorID = bestID
            }
        }
    }

    private struct SafariSheetTarget: Identifiable { let id = UUID(); let url: URL }
    private struct ReaderToastState: Equatable {
        let icon: String; let message: String; let undoActionTitle: String?; let undoKind: UndoKind?
        enum UndoKind: Equatable { case restoreState }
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
        // Avoid rendering the cover/hero image twice (already displayed in `articleHeader`)
        if let heroURL = ArticleEditorialMetadata.heroImageURL(for: liveItem)?.absoluteString,
           let dupIndex = enriched.firstIndex(where: { $0.blockType == "image" && $0.mediaRef == heroURL }) {
            enriched.remove(at: dupIndex)
        }
        return enriched
    }

    private var targetLanguage: SupportedLanguage { store.languagePreferences.preferredReadLanguage }
    private var searchMatchingBlocks: [ContentBlock] {
        let needle = inArticleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return displayBlocks.filter { block in
            let translated = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLanguage)
                ?? ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
            return block.plainText.lowercased().contains(needle) || translated.lowercased().contains(needle)
        }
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

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        articleHeader

                        if languageMode != .original && targetLanguage != .en {
                            mtDisclosureBanner(proxy: proxy)
                        }

                        let hasSubstantialBody = displayBlocks.filter { $0.blockType != "image" && $0.blockType != "video" }.count >= 5
                        if !liveItem.isTranscriptItem
                            && !hasSubstantialBody
                            && liveItem.accessState != .publicFull
                            && liveItem.accessState != .authorizedFull {
                            AccessStateBannerView(
                                accessState: liveItem.accessState,
                                fallbackReason: liveItem.fallbackReason,
                                onOpenOriginal: { presentWebView() }
                            )
                        }

                        if displayBlocks.isEmpty && (isExtractingContent || (!hasCompletedExtractionCheck && hasQueuedPlaceholderBlock)) {
                            VStack(spacing: 12) {
                                ProgressView("Loading content…")
                                    .font(.subheadline)
                                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 60)
                        } else if displayBlocks.isEmpty {
                            ContentUnavailableView {
                                Label("Original Page Available", systemImage: "safari")
                            } description: {
                                Text("Structured text blocks could not be extracted for this page.")
                            } actions: {
                                Button { presentWebView() } label: {
                                    Text("Open in Safari").font(.subheadline.weight(.semibold)).foregroundStyle(Color(uiColor: .systemBackground))
                                        .padding(.horizontal, 22).frame(minHeight: 44).background(Color.primary, in: Capsule()).contentShape(Capsule())
                                }.buttonStyle(.plain)
                            }
                            .padding(.vertical, 24)
                        } else {
                            ForEach(displayBlocks) { block in
                                let annotation = store.annotation(for: liveItem.id, locatorID: block.locatorID)
                                // Keep active paragraph highlight + progressive word highlight even when paused
                                // so the reader always sees their exact listening position until dismissed.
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
                                    audioTickState: isAudioActive ? store.audioPlayer.tickState : nil,
                                    isCenteredAudioPreview: isCenteredAudioPreview,
                                    searchQuery: isShowingSearchBar ? inArticleSearchQuery : "",
                                    isCitationFlash: isCitationFlash,
                                    isHighlightPopoverVisible: isHighlightPopoverVisible,
                                    onToggleHighlightPopover: {
                                        withAnimation(.snappy(duration: 0.2)) {
                                            if annotation != nil {
                                                activeHighlightPopoverLocatorID = (activeHighlightPopoverLocatorID == block.locatorID)
                                                    ? nil
                                                    : block.locatorID
                                            } else {
                                                activeHighlightPopoverLocatorID = nil
                                            }
                                        }
                                    },
                                    onQuickHighlight: { color in
                                        _ = store.upsertAnnotation(
                                            item: liveItem,
                                            locatorID: block.locatorID,
                                            quotedText: block.plainText,
                                            noteBody: annotation?.noteBody ?? "",
                                            color: color,
                                            viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue
                                        )
                                        withAnimation(.snappy(duration: 0.2)) {
                                            activeHighlightPopoverLocatorID = block.locatorID
                                        }
                                    },
                                    onEditNote: {
                                        activeHighlightPopoverLocatorID = nil
                                        editingAnnotationBlock = block
                                    },
                                    onCopyText: {
                                        #if canImport(UIKit)
                                        UIPasteboard.general.string = block.plainText
                                        #endif
                                        withAnimation(.snappy(duration: 0.2)) {
                                            activeHighlightPopoverLocatorID = nil
                                        }
                                        showToast(icon: "doc.on.doc", message: "Copied passage")
                                    },
                                    onAskCoReader: {
                                        activeHighlightPopoverLocatorID = nil
                                        coReaderSelectedBlock = block
                                        coReaderInitialPrompt = nil
                                        isPresentingCoReader = true
                                    },
                                    onRemoveHighlight: {
                                        if let annotation {
                                            store.deleteAnnotation(id: annotation.id)
                                        }
                                        withAnimation(.snappy(duration: 0.2)) {
                                            activeHighlightPopoverLocatorID = nil
                                        }
                                    },
                                    onListenFromHere: {
                                        startAudio(startingAt: block.locatorID, expandPlayer: false)
                                    }
                                )
                                .id(block.locatorID)
                                .onGeometryChange(for: CGFloat.self) { geo in
                                    geo.frame(in: .named("readerScroll")).midY
                                } action: { midY in
                                    updateCenteredBlock(locatorID: block.locatorID, midY: midY)
                                }
                                .onAppear {
                                    updateProgress(for: block)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, store.appearance.marginWidth.horizontalPadding)
                    .padding(.top, 10)
                    .padding(.bottom, 120)
                    .frame(maxWidth: 740, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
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
                    if activeHighlightPopoverLocatorID != nil {
                        withAnimation(.snappy(duration: 0.2)) {
                            activeHighlightPopoverLocatorID = nil
                        }
                    }
                }

                // Bottom Overlay: Toast / Mini Player / Floating Pills
                VStack(spacing: 10) {
                    if let toast = toastState {
                        DiscoverDarkToastBar(
                            systemImage: toast.icon,
                            message: toast.message,
                            undoTitle: toast.undoActionTitle,
                            onUndo: toast.undoKind == .restoreState ? {
                                store.performUndo()
                                withAnimation(.snappy) {
                                    toastState = nil
                                }
                            } : nil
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

                Color.black
                    .opacity(max(0, min(0.75, (1.0 - store.appearance.brightness) * 0.75)))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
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
                } else if let savedLocator = liveItem.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    if store.audioPlayer.isPlaying && store.audioPlayer.activeItem?.id == item.id
                        && !suppressAutoExpandAudio && !isPresentingAppearance && !isPresentingCoReader {
                        isPresentingAppearance = false; isPresentingCoReader = false; isPresentingSummary = false
                        isPresentingAddTags = false; isPresentingNotebook = false
                        store.audioPlayer.isExpandedPlayerPresented = true
                    }
                }
            }
            .onDisappear {
                store.activeReaderDepth = max(0, store.activeReaderDepth - 1)
                isPresentingAppearance = false; isPresentingCoReader = false
                isPresentingSummary = false; isPresentingAddTags = false
                isPresentingNotebook = false; isPresentingSimilar = false
            }
            .onChange(of: store.pendingJumpLocatorID) { _, newTarget in
                if let newTarget {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: newTarget, proxy: proxy)
                }
            }
            .onChange(of: languageMode) { _, newMode in
                if newMode == .bilingual || newMode == .fullTranslation {
                    if store.languagePreferences.preferredReadLanguage == .en {
                        store.languagePreferences.preferredReadLanguage = .zhHans
                    }
                    Task { await requestLiveTranslationsIfNeeded() }
                }
                if let preserved = activeLocatorID {
                    Task { @MainActor in await Task.yield(); proxy.scrollTo(preserved, anchor: .top) }
                }
            }
            .onChange(of: targetLanguage) { _, newLang in
                if languageMode == .bilingual || languageMode == .fullTranslation {
                    Task { await requestLiveTranslationsIfNeeded() }
                }
                if store.audioPlayer.activeItem?.id == liveItem.id, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: languageMode != .original, targetLanguage: newLang)
                }
            }
            .onChange(of: languageMode) { _, newMode in
                if store.audioPlayer.activeItem?.id == liveItem.id, store.languagePreferences.ttsFollowsReadingLanguage {
                    store.audioPlayer.syncReadingLanguage(isTranslated: newMode != .original, targetLanguage: targetLanguage)
                }
            }
            .onChange(of: store.appearance) { _, _ in
                if let preserved = activeLocatorID {
                    Task { @MainActor in await Task.yield(); proxy.scrollTo(preserved, anchor: .top) }
                }
            }
            .onChange(of: store.audioPlayer.activeLocatorID) { _, newAudioLocator in
                guard !isScrolledAwayFromAudio else { return }
                if let newAudioLocator, store.audioPlayer.activeItem?.id == liveItem.id {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newAudioLocator, anchor: .center)
                    }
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
                    store: store
                )
            }
            .navigationDestination(item: $pushedSimilarArticle) { article in
                ArticleReaderView(item: article, store: store)
            }
            .sheet(isPresented: $isPresentingCoReader) {
                CoReaderSheetView(
                    item: liveItem,
                    store: store,
                    selectedBlock: coReaderSelectedBlock,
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
            .sheet(isPresented: $isPresentingSummary) {
                SummarySheetView(
                    item: liveItem,
                    similarCandidates: similarCandidates,
                    store: store,
                    onAskQuestion: { question in
                        isPresentingSummary = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(200))
                            coReaderSelectedBlock = nil
                            coReaderInitialPrompt = question
                            isPresentingCoReader = true
                        }
                    },
                    onOpenSimilar: { card in
                        isPresentingSummary = false
                        let saved = store.saveDiscoverCard(card)
                        pushedSimilarArticle = saved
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
            BlockAnnotationEditorSheet(
                item: liveItem,
                block: block,
                existing: store.annotation(for: liveItem.id, locatorID: block.locatorID),
                viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue,
                onSave: { color, note in
                    _ = store.upsertAnnotation(
                        item: liveItem,
                        locatorID: block.locatorID,
                        quotedText: block.plainText,
                        noteBody: note,
                        color: color,
                        viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue
                    )
                },
                onDelete: {
                    if let existing = store.annotation(for: liveItem.id, locatorID: block.locatorID) {
                        store.deleteAnnotation(id: existing.id)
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
            Image(systemName: "translate")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(languageMode == .original ? .primary : Color.accentColor)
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
                    isPresentingSummary = true
                } label: {
                    Label("Summarize", systemImage: "text.alignleft")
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
                    coReaderInitialPrompt = nil
                    isPresentingCoReader = true
                } label: {
                    Label("Ask Co-Reader", systemImage: "sparkles")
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
                            store.languagePreferences.preferredReadLanguage = lang
                            if lang != .en && languageMode == .original {
                                languageMode = .bilingual
                            }
                        } label: {
                            HStack {
                                Text(lang.displayName)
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
                .padding(.vertical, 11)
                .readerPodGlassCapsule()
            }
            .buttonStyle(.plain)

            Spacer()

            // Bottom-right: [Trash | Archive] glass pill
            HStack(spacing: 18) {
                Button {
                    isConfirmingDelete = true
                } label: {
                    Image(systemName: "trash")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete article")

                Button {
                    archiveCurrentArticle()
                } label: {
                    Image(systemName: "archivebox")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Archive article")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 11)
            .readerPodGlassCapsule()
        }
        .padding(.horizontal, 16)
    }

    // MARK: - Article Header & Hero Editorial Artwork (Figma `03A_reader_top`)

    private var publicationEyebrow: String {
        let cleaned = liveItem.sourceDomain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "ARTICLE" : cleaned.uppercased()
    }

    private var resolvedAuthorProfile: AuthorEntityProfile? {
        AuthorDirectory.profile(forDomain: liveItem.sourceDomain) ?? AuthorDirectory.profile(forAuthorName: liveItem.authorsDisplay)
    }
    private var resolvedAuthorDisplayName: String {
        let raw = liveItem.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if let profile = resolvedAuthorProfile, raw.isEmpty || raw.contains(".") || raw.caseInsensitiveCompare(liveItem.sourceDomain) == .orderedSame { return profile.displayName }
        return raw.isEmpty ? liveItem.sourceDomain : raw
    }
    private var articleHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Uppercase publication eyebrow
            Text(publicationEyebrow)
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

            // Editorial Title matching the reader's selected typeface
            Text(
                languageMode == .fullTranslation
                    ? ArticleTranslationHelper.translatedTitle(liveItem.title, targetLanguage: targetLanguage)
                    : liveItem.title
            )
            .font(store.appearance.fontFamily.titleFont(size: 28))
            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)

            if languageMode == .bilingual && targetLanguage != .en {
                Text(ArticleTranslationHelper.translatedTitle(liveItem.title, targetLanguage: targetLanguage))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Clickable Author Row (Portrait/Favicon + Real Author Name · Date · Read Time -> AuthorDetailView)
            Button {
                isShowingAuthorDetail = true
            } label: {
                HStack(spacing: 8) {
                    let resolvedAvatarURL = AuthorAvatarCache.url(
                        itemID: liveItem.id,
                        authorName: resolvedAuthorDisplayName
                    ) ?? resolvedAuthorProfile?.avatarURL.flatMap(URL.init(string:))
                    if let avatarURL = resolvedAvatarURL {
                        FixedAspectImage(url: avatarURL, height: 24, cornerRadius: 12, placeholder: {
                            SourceFaviconView(domain: liveItem.sourceDomain, fallbackTitle: resolvedAuthorDisplayName, size: 24, cornerRadius: 12)
                        }, failure: {
                            SourceFaviconView(domain: liveItem.sourceDomain, fallbackTitle: resolvedAuthorDisplayName, size: 24, cornerRadius: 12)
                        })
                        .frame(width: 24, height: 24)
                    } else {
                        SourceFaviconView(domain: liveItem.sourceDomain, fallbackTitle: resolvedAuthorDisplayName, size: 24, cornerRadius: 6)
                    }

                    Text("\(resolvedAuthorDisplayName) · \(formattedPublishDate) · \(liveItem.estimatedMinutes) min")
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Author: \(resolvedAuthorDisplayName)")

            Divider()
                .padding(.vertical, 4)

            // Render hero image ONLY when the article actually has a real extracted image
            if let heroURL = ArticleEditorialMetadata.heroImageURL(for: liveItem) {
                VStack(alignment: .leading, spacing: 10) {
                    FixedAspectImage(
                        url: heroURL,
                        height: 220,
                        cornerRadius: 10,
                        contentMode: .fill,
                        placeholder: {
                            ZStack {
                                theme.secondarySurfaceColor(for: systemColorScheme)
                                ProgressView()
                            }
                        },
                        failure: {
                            EmptyView()
                        }
                    )

                    if let caption = ArticleEditorialMetadata.heroCaption(for: liveItem) {
                        Text(caption)
                            .font(.system(size: 14, weight: .regular, design: .serif).italic())
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.bottom, 6)
            }
        }
    }

    private func mtDisclosureBanner(proxy: ScrollViewProxy) -> some View {
        let isTranslating = LiveTranslationCache.shared.isTranslating(articleID: liveItem.articleID, targetLanguage: targetLanguage)
        return HStack(spacing: 8) {
            if isTranslating {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: "globe")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
            }
            Text(isTranslating ? "Translating to \(targetLanguage.humanName)…" : "Translated to \(targetLanguage.humanName)")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .lineLimit(1)
            Spacer()
            Button("Original") {
                languageMode = .original
                if let activeLocatorID { proxy.scrollTo(activeLocatorID, anchor: .top) }
            }
            .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(3000))
            if toastState == next { withAnimation(.snappy) { toastState = nil } }
        }
    }

    private func startAudio(startingAt locatorID: String?, expandPlayer: Bool) {
        suppressAutoExpandAudio = !expandPlayer
        let mode: AudioTrackMode = store.languagePreferences.ttsFollowsReadingLanguage
            ? (languageMode == .original ? .original : .translated)
            : store.audioPlayer.audioMode
        store.audioPlayer.startListening(item: liveItem, mode: mode, targetLanguage: targetLanguage, startingAtLocatorID: locatorID)
        if expandPlayer { store.audioPlayer.isExpandedPlayerPresented = true }
    }

    private func jumpAndFlash(locatorID: String, proxy: ScrollViewProxy) {
        activeLocatorID = locatorID
        citationFlashLocatorID = locatorID
        withAnimation(.easeInOut(duration: 0.3)) {
            proxy.scrollTo(locatorID, anchor: .center)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(2000))
            if citationFlashLocatorID == locatorID { citationFlashLocatorID = nil }
        }
    }

    private func updateProgress(for block: ContentBlock) {
        activeLocatorID = block.locatorID
        let total = max(displayBlocks.count, 1)
        let ratio = min(1.0, Double(block.position + 1) / Double(total))
        if ratio > liveItem.progressRatio && (ratio - lastPersistedProgressRatio >= 0.08 || ratio >= 0.99) {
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
}


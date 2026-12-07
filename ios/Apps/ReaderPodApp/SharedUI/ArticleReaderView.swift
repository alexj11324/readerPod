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

    private var isAudioActiveOnThisArticle: Bool {
        store.audioPlayer.hasActiveSession && store.audioPlayer.activeItem?.id == liveItem.id
    }

    private var activeAudioLocatorID: String? {
        isAudioActiveOnThisArticle ? store.audioPlayer.activeLocatorID : nil
    }

    private var isScrolledAwayFromAudio: Bool {
        guard isAudioActiveOnThisArticle,
              let activeID = activeAudioLocatorID,
              let centeredID = centeredBlockLocatorID else {
            return false
        }
        return centeredID != activeID
    }

    private var isActiveAudioAboveViewportCenter: Bool {
        guard let activeID = activeAudioLocatorID,
              let centeredID = centeredBlockLocatorID,
              let activeIdx = displayBlocks.firstIndex(where: { $0.locatorID == activeID }),
              let centeredIdx = displayBlocks.firstIndex(where: { $0.locatorID == centeredID }) else {
            return true
        }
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

    private struct SafariSheetTarget: Identifiable {
        let id = UUID()
        let url: URL
    }

    private struct ReaderToastState: Equatable {
        let icon: String
        let message: String
        let undoActionTitle: String?
        let undoKind: UndoKind?

        enum UndoKind: Equatable {
            case restoreState
        }
    }

    private var liveItem: LibraryItemViewModel {
        store.items.first(where: { $0.id == item.id }) ?? item
    }

    private var isBookmarked: Bool {
        store.items.contains(where: { $0.id == liveItem.id && $0.state == .queue })
    }

    private var theme: ReaderTheme {
        store.appearance.theme
    }

    private var displayBlocks: [ContentBlock] {
        let enriched = ArticleEditorialMetadata.enrichedBlocks(for: liveItem)
        guard let first = enriched.first else { return [] }
        if first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(liveItem.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        {
            return Array(enriched.dropFirst())
        }
        return enriched
    }

    private var targetLanguage: SupportedLanguage {
        store.languagePreferences.preferredReadLanguage
    }

    private var searchMatchingBlocks: [ContentBlock] {
        let needle = inArticleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return displayBlocks.filter { block in
            block.plainText.lowercased().contains(needle)
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
                    .lowercased()
                    .contains(needle)
        }
    }

    private var similarCandidates: [DiscoverCardItem] {
        let filtered = DiscoverCuratedCatalog.allCards.filter {
            $0.title.caseInsensitiveCompare(liveItem.title) != .orderedSame
        }
        return filtered.isEmpty ? DiscoverCuratedCatalog.allCards : filtered
    }

    private var formattedPublishDate: String {
        let date = liveItem.publishedAt ?? liveItem.savedAt
        return date.formatted(date: .abbreviated, time: .omitted)
    }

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

                        if liveItem.accessState != .publicFull && liveItem.accessState != .authorizedFull {
                            AccessStateBannerView(
                                accessState: liveItem.accessState,
                                fallbackReason: liveItem.fallbackReason,
                                onOpenOriginal: { presentWebView() }
                            )
                        }

                        if displayBlocks.isEmpty {
                            ContentUnavailableView {
                                Label("Original Page Available", systemImage: "safari")
                            } description: {
                                Text("Structured text blocks could not be extracted for this page.")
                            } actions: {
                                Button("Open in Safari") {
                                    presentWebView()
                                }
                                .buttonStyle(.borderedProminent)
                            }
                            .padding(.vertical, 24)
                        } else {
                            ForEach(displayBlocks) { block in
                                let annotation = store.annotation(for: liveItem.id, locatorID: block.locatorID)
                                let isAudioActive = store.audioPlayer.activeItem?.id == liveItem.id
                                    && store.audioPlayer.activeLocatorID == block.locatorID
                                    && store.audioPlayer.isPlaying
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
                                    activeSpokenRange: isAudioActive ? store.audioPlayer.activeSpokenRange : nil,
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
                                        if annotation == nil {
                                            _ = store.upsertAnnotation(
                                                item: liveItem,
                                                locatorID: block.locatorID,
                                                quotedText: block.plainText,
                                                noteBody: "",
                                                color: .yellow,
                                                viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue
                                            )
                                        }
                                        isPresentingNotebook = true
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
                    .padding(.bottom, store.audioPlayer.hasActiveSession ? 120 : 96)
                    .frame(maxWidth: 740, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .coordinateSpace(name: "readerScroll")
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
                            .modifier(LiquidGlassCapsuleModifier())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .accessibilityLabel("Back to current playing paragraph")
                    }
                }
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
            .onAppear {
                if store.languagePreferences.autoTranslateArticles && targetLanguage != .en {
                    languageMode = .bilingual
                }
                if let pending = store.pendingJumpLocatorID {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending, proxy: proxy)
                } else if let savedLocator = liveItem.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
                // Ensure `reader_audio` route presents FullAudioPlayerSheet cleanly when audio is started externally.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    if store.audioPlayer.isPlaying
                        && store.audioPlayer.activeItem?.id == item.id
                        && !suppressAutoExpandAudio
                        && !isPresentingAppearance
                        && !isPresentingCoReader
                    {
                        isPresentingAppearance = false
                        isPresentingCoReader = false
                        isPresentingSummary = false
                        isPresentingAddTags = false
                        isPresentingNotebook = false
                        store.audioPlayer.isExpandedPlayerPresented = true
                    }
                }
            }
            .onDisappear {
                isPresentingAppearance = false
                isPresentingCoReader = false
                isPresentingSummary = false
                isPresentingAddTags = false
                isPresentingNotebook = false
                isPresentingSimilar = false
            }
            .onChange(of: store.pendingJumpLocatorID) { _, newTarget in
                if let newTarget {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: newTarget, proxy: proxy)
                }
            }
            .onChange(of: languageMode) { _, _ in
                if let preserved = activeLocatorID {
                    DispatchQueue.main.async {
                        proxy.scrollTo(preserved, anchor: .top)
                    }
                }
            }
            .onChange(of: store.appearance) { _, _ in
                if let preserved = activeLocatorID {
                    DispatchQueue.main.async {
                        proxy.scrollTo(preserved, anchor: .top)
                    }
                }
            }
            .onChange(of: store.audioPlayer.activeLocatorID) { _, newAudioLocator in
                if let newAudioLocator, store.audioPlayer.activeItem?.id == liveItem.id {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newAudioLocator, anchor: .center)
                    }
                }
            }
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel("Back")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    readerLiquidGlassPill
                }
            }
            .navigationDestination(isPresented: $isShowingAuthorDetail) {
                AuthorDetailView(
                    authorName: liveItem.authorsDisplay,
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
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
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
    }

    // MARK: - Top-Right Liquid Glass Pill (▷ | ↑ | 🔖 | •••)

    private var readerLiquidGlassPill: some View {
        HStack(spacing: 14) {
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

            // ↑ Share
            if let shareURL = URL(string: liveItem.canonicalURL) {
                ShareLink(item: shareURL, subject: Text(liveItem.title)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.medium))
                }
                .accessibilityLabel("Share article")
            }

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
                // Group 1: Web view & Report
                Section {
                    Button {
                        presentWebView()
                    } label: {
                        Label("Web view", systemImage: "safari")
                    }

                    Button {
                        showToast(icon: "checkmark.circle.fill", message: "Issue reported — thank you")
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
                        deleteCurrentArticle()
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
                .modifier(LiquidGlassCapsuleModifier())
            }
            .buttonStyle(.plain)

            Spacer()

            // Bottom-right: [Trash | Archive] glass pill
            HStack(spacing: 18) {
                Button {
                    deleteCurrentArticle()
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
            .modifier(LiquidGlassCapsuleModifier())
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

    private var articleHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Uppercase publication eyebrow
            Text(publicationEyebrow)
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

            // Bold Sans-Serif Title (matching Figma 03A_reader_top)
            Text(
                languageMode == .fullTranslation
                    ? ArticleTranslationHelper.translatedTitle(liveItem.title, targetLanguage: targetLanguage)
                    : liveItem.title
            )
            .font(.system(size: 28, weight: .bold))
            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)

            if languageMode == .bilingual && targetLanguage != .en {
                Text(ArticleTranslationHelper.translatedTitle(liveItem.title, targetLanguage: targetLanguage))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Clickable Author Row (Favicon + Name · Date · Read Time -> AuthorDetailView)
            Button {
                isShowingAuthorDetail = true
            } label: {
                HStack(spacing: 8) {
                    SourceFaviconView(
                        domain: liveItem.sourceDomain,
                        fallbackTitle: liveItem.authorsDisplay,
                        size: 24,
                        cornerRadius: 6
                    )

                    Text("\(liveItem.authorsDisplay) · \(formattedPublishDate) · \(liveItem.estimatedMinutes) min")
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Author: \(liveItem.authorsDisplay)")

            Divider()
                .padding(.vertical, 4)

            // Hero Editorial Artwork + Italic Credit Caption (Zero gray domain preview box!)
            VStack(alignment: .leading, spacing: 10) {
                Color.clear
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)
                    .overlay {
                        EditorialCardArtworkView(
                            coverImageURL: ArticleEditorialMetadata.heroImageURL(for: liveItem)?.absoluteString,
                            tone: .navy,
                            seed: liveItem.id
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                Text(ArticleEditorialMetadata.heroCaption(for: liveItem))
                    .font(.system(size: 14, weight: .regular, design: .serif).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, 6)
        }
    }

    private func mtDisclosureBanner(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "globe")
                .font(.caption.weight(.semibold))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
            Text("Translated to \(targetLanguage.humanName)")
                .font(.caption.weight(.medium))
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                .lineLimit(1)
            Spacer()
            Button("Original") {
                languageMode = .original
                if let activeLocatorID {
                    proxy.scrollTo(activeLocatorID, anchor: .top)
                }
            }
            .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Keyboard-Docked Bottom In-Article Find Bar (Figma `03C_in_article_search`)

    private func inArticleBottomSearchBar(proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                TextField("Search in article...", text: $inArticleSearchQuery)
                    .focused($isSearchFieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body)
                    .onChange(of: inArticleSearchQuery) { _, _ in
                        currentSearchMatchIndex = 0
                        if let first = searchMatchingBlocks.first {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                proxy.scrollTo(first.locatorID, anchor: .center)
                            }
                        }
                    }

                if !inArticleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(searchMatchingBlocks.isEmpty ? "0/0" : "\(currentSearchMatchIndex + 1)/\(searchMatchingBlocks.count)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Button {
                    guard !searchMatchingBlocks.isEmpty else { return }
                    currentSearchMatchIndex = (currentSearchMatchIndex - 1 + searchMatchingBlocks.count) % searchMatchingBlocks.count
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(searchMatchingBlocks[currentSearchMatchIndex].locatorID, anchor: .center)
                    }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(searchMatchingBlocks.isEmpty ? Color.secondary.opacity(0.4) : Color.accentColor)
                }
                .disabled(searchMatchingBlocks.isEmpty)

                Button {
                    guard !searchMatchingBlocks.isEmpty else { return }
                    currentSearchMatchIndex = (currentSearchMatchIndex + 1) % searchMatchingBlocks.count
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(searchMatchingBlocks[currentSearchMatchIndex].locatorID, anchor: .center)
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(searchMatchingBlocks.isEmpty ? Color.secondary.opacity(0.4) : Color.accentColor)
                }
                .disabled(searchMatchingBlocks.isEmpty)

                Button("Done") {
                    isSearchFieldFocused = false
                    isShowingSearchBar = false
                    inArticleSearchQuery = ""
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(theme.backgroundColor(for: systemColorScheme))
        }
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

    private func showToast(
        icon: String,
        message: String,
        undoActionTitle: String? = nil,
        undoKind: ReaderToastState.UndoKind? = nil
    ) {
        let next = ReaderToastState(
            icon: icon,
            message: message,
            undoActionTitle: undoActionTitle,
            undoKind: undoKind
        )
        withAnimation(.snappy) {
            toastState = next
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if toastState == next {
                withAnimation(.snappy) {
                    toastState = nil
                }
            }
        }
    }

    private func startAudio(startingAt locatorID: String?, expandPlayer: Bool) {
        suppressAutoExpandAudio = !expandPlayer
        let mode: AudioTrackMode = {
            if store.languagePreferences.ttsFollowsReadingLanguage {
                return languageMode == .original ? .original : .translated
            }
            return store.audioPlayer.audioMode
        }()
        store.audioPlayer.startListening(
            item: liveItem,
            mode: mode,
            targetLanguage: targetLanguage,
            startingAtLocatorID: locatorID
        )
        if expandPlayer {
            store.audioPlayer.isExpandedPlayerPresented = true
        }
    }

    private func jumpAndFlash(locatorID: String, proxy: ScrollViewProxy) {
        activeLocatorID = locatorID
        citationFlashLocatorID = locatorID
        withAnimation(.easeInOut(duration: 0.3)) {
            proxy.scrollTo(locatorID, anchor: .center)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if citationFlashLocatorID == locatorID {
                citationFlashLocatorID = nil
            }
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

// MARK: - Structured ContentBlock Renderer

private struct ReaderContentBlockView: View {
    let block: ContentBlock
    let languageMode: ReaderLanguageMode
    let targetLanguage: SupportedLanguage
    let appearance: ReaderAppearanceSettings
    let annotation: ReaderAnnotation?
    let isAudioPlayingBlock: Bool
    let activeSpokenRange: NSRange?
    let isCenteredAudioPreview: Bool
    let searchQuery: String
    let isCitationFlash: Bool
    let isHighlightPopoverVisible: Bool
    let onToggleHighlightPopover: () -> Void
    let onQuickHighlight: (HighlightColor) -> Void
    let onEditNote: () -> Void
    let onCopyText: () -> Void
    let onAskCoReader: () -> Void
    let onRemoveHighlight: () -> Void
    let onListenFromHere: () -> Void

    @Environment(\.colorScheme) private var systemColorScheme

    private var theme: ReaderTheme { appearance.theme }
    private var fontSize: CGFloat { CGFloat(appearance.fontSize) }

    private var translatedText: String {
        ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
    }

    private var blockBackgroundColor: Color {
        if isCitationFlash {
            return Color.accentColor.opacity(0.18)
        }
        if isAudioPlayingBlock {
            return Color.accentColor.opacity(0.10)
        }
        if isCenteredAudioPreview {
            return Color.primary.opacity(systemColorScheme == .dark ? 0.14 : 0.07)
        }
        if let annotation {
            return annotation.color.fillColor
        }
        return Color.clear
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            primaryBlockBody

            if languageMode == .bilingual
                && targetLanguage != .en
                && block.blockType != "code"
                && block.blockType != "divider"
                && block.blockType != "image"
                && translatedText != block.plainText {
                Text(highlightedAttributedString(translatedText))
                    .font(appearance.fontFamily.bodyFont(size: max(14, fontSize - 1)))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .top) {
            if isHighlightPopoverVisible {
                highlightActionPopover
                    .offset(y: -48)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }
        }
        .zIndex(isHighlightPopoverVisible ? 10 : 0)
        .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.45))
                            .frame(width: 2)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if blockBackgroundColor != .clear {
                RoundedRectangle(cornerRadius: isCenteredAudioPreview ? 12 : 6, style: .continuous)
                    .fill(blockBackgroundColor)
                    .padding(.horizontal, isCenteredAudioPreview ? -12 : -6)
                    .padding(.vertical, isCenteredAudioPreview ? -10 : -4)
            }
        }
        .overlay {
            if isCenteredAudioPreview {
                Button {
                    onListenFromHere()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "play.fill")
                            .font(.caption.weight(.bold))
                        Text("Play from here")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 18)
                    .frame(minHeight: 44)
                    .modifier(LiquidGlassCapsuleModifier())
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                .accessibilityLabel("Play from here")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if annotation != nil {
                onToggleHighlightPopover()
            }
        }
        .overlay(alignment: .top) {
            if isHighlightPopoverVisible {
                highlightActionPopover
                    .offset(y: -48)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }
        }
        .zIndex(isHighlightPopoverVisible ? 10 : 0)
        .overlay(alignment: .leading) {
            if isAudioPlayingBlock {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .offset(x: -8)
            }
        }
        .contextMenu {
            Menu {
                ForEach(HighlightColor.allCases) { color in
                    Button {
                        onQuickHighlight(color)
                    } label: {
                        Label("Highlight \(color.label)", systemImage: "highlighter")
                    }
                }
            } label: {
                Label("Highlight Passage", systemImage: "highlighter")
            }

            Button {
                onEditNote()
            } label: {
                Label(annotation == nil ? "Add Note" : "Open Note", systemImage: "square.and.pencil")
            }

            Button {
                onCopyText()
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }

            Button {
                onAskCoReader()
            } label: {
                Label("Co-Reader", systemImage: "sparkles")
            }

            Button {
                onListenFromHere()
            } label: {
                Label("Play from here", systemImage: "play")
            }

            if annotation != nil {
                Divider()
                Button(role: .destructive) {
                    onRemoveHighlight()
                } label: {
                    Label("Remove Highlight", systemImage: "trash")
                }
            }
        }
    }

    private var highlightActionPopover: some View {
        HStack(spacing: 0) {
            popoverActionButton(title: "Note", systemImage: "square.and.pencil", action: onEditNote)
            popoverDivider
            popoverActionButton(title: "Copy", systemImage: "doc.on.doc", action: onCopyText)
            popoverDivider
            popoverActionButton(title: "Co-Reader", systemImage: "sparkles", action: onAskCoReader)
            popoverDivider
            popoverActionButton(title: "Remove", systemImage: "trash", isDestructive: true, action: onRemoveHighlight)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .modifier(LiquidGlassCapsuleModifier())
        .padding(.bottom, 2)
    }

    private func popoverActionButton(
        title: String,
        systemImage: String,
        isDestructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(isDestructive ? Color.red : theme.primaryTextColor(for: systemColorScheme))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
        }
        .buttonStyle(.plain)
    }

    private var popoverDivider: some View {
        Rectangle()
            .fill(theme.secondaryTextColor(for: systemColorScheme).opacity(0.25))
            .frame(width: 0.75, height: 16)
    }

    private func highlightedAttributedString(_ text: String) -> AttributedString {
        var attr = AttributedString(text)
        if isAudioPlayingBlock {
            let primary = theme.primaryTextColor(for: systemColorScheme)
            SpokenTextHighlighter.apply(
                to: &attr,
                sourceText: text,
                spokenRange: activeSpokenRange,
                primaryColor: primary,
                dimmedColor: primary.opacity(0.36)
            )
        }
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            var searchRange = attr.startIndex..<attr.endIndex
            while let range = attr[searchRange].range(of: trimmed, options: [.caseInsensitive]) {
                attr[range].backgroundColor = Color(red: 0.96, green: 0.82, blue: 0.24)
                attr[range].foregroundColor = .black
                searchRange = range.upperBound..<attr.endIndex
            }
        }
        if let annotation, !annotation.noteBody.isEmpty {
            attr.underlineStyle = .single
            #if canImport(UIKit)
            attr.underlineColor = UIColor(annotation.color.tintColor)
            #endif
        }
        return attr
    }

    @ViewBuilder
    private var primaryBlockBody: some View {
        let displayText = (languageMode == .fullTranslation && targetLanguage != .en)
            ? translatedText
            : block.plainText

        switch block.blockType {
        case "heading":
            Text(highlightedAttributedString(displayText))
                .font(appearance.fontFamily.headingFont(level: block.level ?? 2, baseSize: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)

        case "blockquote":
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.65))
                    .frame(width: 3)
                Text(highlightedAttributedString(displayText))
                    .font(appearance.fontFamily.bodyFont(size: fontSize).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

        case "code":
            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlightedAttributedString(block.plainText))
                    .font(.footnote.monospaced())
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .padding(12)
            }
            .background(theme.secondarySurfaceColor(for: systemColorScheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

        case "list_item":
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("•")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .accessibilityHidden(true)
                Text(highlightedAttributedString(displayText))
                    .font(appearance.fontFamily.bodyFont(size: fontSize))
                    .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
            }

        case "divider":
            Divider()
                .padding(.vertical, 6)

        case "image":
            VStack(alignment: .leading, spacing: 6) {
                if let mediaRef = block.mediaRef, let url = URL(string: mediaRef) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: .infinity)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        case .failure:
                            Label("Image unavailable offline", systemImage: "photo")
                                .font(.footnote)
                                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        case .empty:
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(theme.secondarySurfaceColor(for: systemColorScheme))
                                .frame(maxWidth: .infinity)
                                .frame(height: 200)
                                .overlay { ProgressView() }
                        @unknown default:
                            EmptyView()
                        }
                    }
                }
                if !displayText.isEmpty {
                    Text(displayText)
                        .font(.caption)
                        .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                }
            }

        default:
            Text(highlightedAttributedString(displayText))
                .font(appearance.fontFamily.bodyFont(size: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineSpacing(CGFloat(appearance.lineSpacing))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Author Detail View (Figma `03C_author_detail`)

public struct AuthorDetailView: View {
    public let authorName: String
    @Bindable var store: ReaderPodAppStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var isFollowing: Bool = false
    @State private var notificationsEnabled: Bool = false
    @State private var toastMessage: String? = nil
    @State private var pushedArticle: LibraryItemViewModel? = nil

    public init(authorName: String, store: ReaderPodAppStore) {
        self.authorName = authorName
        self.store = store
    }

    private var initials: String {
        let parts = authorName.split(separator: " ")
        let chars = parts.prefix(2).compactMap { $0.first.map(String.init) }.joined()
        return chars.isEmpty ? "A" : chars.uppercased()
    }

    private var authorEssays: [DiscoverCardItem] {
        ArticleEditorialMetadata.authorEssays(for: authorName)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    // Centered Rounded-Square Author Avatar
                    ZStack {
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Color(red: 0.36, green: 0.49, blue: 0.62).opacity(0.22))
                            .frame(width: 82, height: 82)
                        Text(initials)
                            .font(.system(size: 30, weight: .bold))
                            .foregroundStyle(Color(red: 0.24, green: 0.38, blue: 0.54))
                    }
                    .padding(.top, 12)

                    Text(authorName)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)

                    Button {
                        withAnimation(.snappy) {
                            isFollowing.toggle()
                        }
                        if isFollowing {
                            showToast("Following \(authorName)")
                        } else {
                            notificationsEnabled = false
                            showToast("Unfollowed \(authorName)")
                        }
                    } label: {
                        Text(isFollowing ? "Following" : "Follow")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isFollowing ? Color(.systemBackground) : Color.primary)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 9)
                            .background(
                                isFollowing ? Color.primary : Color(.secondarySystemFill),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 12)

                    // Author's Essays List
                    LazyVStack(alignment: .leading, spacing: 20) {
                        ForEach(authorEssays) { essay in
                            Button {
                                pushedArticle = store.saveDiscoverCard(essay)
                            } label: {
                                HStack(alignment: .top, spacing: 14) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .fill(Color(.secondarySystemGroupedBackground))
                                            .frame(width: 44, height: 44)
                                        Text(String(essay.sourceName.prefix(1)).uppercased())
                                            .font(.system(.title3, design: .serif).weight(.bold))
                                            .foregroundStyle(Color(red: 0.78, green: 0.14, blue: 0.16))
                                    }

                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(essay.title)
                                            .font(.headline.weight(.bold))
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)

                                        Text(essay.summary)
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(3)
                                            .multilineTextAlignment(.leading)

                                        Text("\(essay.sourceName) · \(essay.readingTimeMinutes) min")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .padding(.top, 2)
                                    }

                                    Spacer(minLength: 0)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 40)
                }
            }

            if let toastMessage {
                DiscoverDarkToastBar(message: toastMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationBarBackButtonHidden(true)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("Back")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        isFollowing.toggle()
                        if !isFollowing {
                            notificationsEnabled = false
                        }
                        showToast(isFollowing ? "Following \(authorName)" : "Unfollowed \(authorName)")
                    } label: {
                        Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "person.badge.minus" : "person.badge.plus")
                    }

                    Button {
                        notificationsEnabled.toggle()
                        if notificationsEnabled {
                            isFollowing = true
                        }
                        showToast(notificationsEnabled ? "Notifications turned on" : "Notifications turned off")
                    } label: {
                        Label(
                            notificationsEnabled ? "Turn off Notifications" : "Get Notifications",
                            systemImage: notificationsEnabled ? "bell.slash" : "bell"
                        )
                    }

                    Divider()

                    Button {
                        showToast("Report submitted")
                    } label: {
                        Label("Report issue", systemImage: "exclamationmark.bubble")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                .accessibilityLabel("Author options")
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation(.snappy) {
            toastMessage = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            if toastMessage == message {
                withAnimation(.snappy) {
                    toastMessage = nil
                }
            }
        }
    }
}

// MARK: - Add Tags Sheet (Figma `03B_tagging_sheet`)

private struct AddTagsSheetView: View {
    let existingTags: [String]
    let onCommit: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var inputText: String = ""
    @State private var committedTags: [String]

    init(existingTags: [String], onCommit: @escaping ([String]) -> Void) {
        self.existingTags = existingTags
        self.onCommit = onCommit
        self._committedTags = State(initialValue: existingTags)
    }

    private var sheetBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.14, green: 0.14, blue: 0.15)
            : Color(red: 0.96, green: 0.96, blue: 0.97)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Add tags")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)

                Spacer()

                Button("Done") {
                    commitPendingInput()
                    onCommit(committedTags)
                    dismiss()
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
            }
            .padding(.top, 22)

            TextField("Add tags, separated by commas", text: $inputText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onChange(of: inputText) { _, newValue in
                    if newValue.contains(",") {
                        commitPendingInput()
                    }
                }
                .onSubmit {
                    commitPendingInput()
                }

            if !committedTags.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(committedTags, id: \.self) { tag in
                            HStack(spacing: 5) {
                                Text(tag)
                                    .font(.subheadline.weight(.medium))
                                Button {
                                    committedTags.removeAll { $0 == tag }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                    }
                }
            }

            Spacer()
        }
        .padding(.horizontal, 20)
        .background(sheetBackground.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(sheetBackground)
    }

    private func commitPendingInput() {
        let parts = inputText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for part in parts where !committedTags.contains(part) {
            committedTags.append(part)
        }
        inputText = ""
    }
}

// MARK: - Summary Sheet (Figma `03E_summary_sheet`)

private struct SummarySheetView: View {
    let item: LibraryItemViewModel
    let similarCandidates: [DiscoverCardItem]
    @Bindable var store: ReaderPodAppStore
    let onAskQuestion: (String) -> Void
    let onOpenSimilar: (DiscoverCardItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpandedSummary: Bool = false
    @State private var quickPrompt: String = ""

    private var sheetBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.14, green: 0.14, blue: 0.15)
            : Color(red: 0.95, green: 0.95, blue: 0.96)
    }

    private var groupedCardBackground: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.07)
            : Color.black.opacity(0.045)
    }

    private var summaryProse: String {
        let blocks = ArticleEditorialMetadata.enrichedBlocks(for: item)
        let firstTwo = blocks.prefix(2).map(\.plainText).joined(separator: " ")
        if !firstTwo.isEmpty {
            return firstTwo
        }
        return item.summary.isEmpty
            ? "A long-form essay exploring core principles, clear thinking, and enduring craft."
            : item.summary
    }

    private var relatedQuestions: [String] {
        [
            "What are the main takeaways from \"\(item.title)\"?",
            "How does \(item.authorsDisplay) support this central claim?",
            "Which counterarguments or trade-offs are worth considering?",
            "How can a reader apply these principles in daily work?",
            "What related essays expand on this perspective?"
        ]
    }

    private var entityChips: [String] {
        var chips = item.authors
        let source = item.sourceDomain.replacingOccurrences(of: "www.", with: "")
        if !source.isEmpty && !chips.contains(source) {
            chips.append(source)
        }
        for tag in item.tags.prefix(3) where !chips.contains(tag) {
            chips.append(tag)
        }
        return Array(chips.prefix(5))
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Top-left circular X button
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .background(Color(.systemBackground), in: Circle())
                            .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 14)

                    // Summary Heading + Serif Prose + Show more
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Summary")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.primary)

                        Text(summaryProse)
                            .font(.system(.body, design: .serif))
                            .lineSpacing(5)
                            .foregroundStyle(.primary)
                            .lineLimit(isExpandedSummary ? nil : 7)

                        Button(isExpandedSummary ? "Show less" : "Show more") {
                            withAnimation(.snappy) {
                                isExpandedSummary.toggle()
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .buttonStyle(.plain)
                    }

                    // Related questions + Entity Chips + Grouped Container
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Related questions")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.primary)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(entityChips, id: \.self) { chip in
                                    Button {
                                        onAskQuestion("Tell me more about \(chip) in \"\(item.title)\".")
                                    } label: {
                                        Text(chip)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 8)
                                            .background(groupedCardBackground, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(relatedQuestions.enumerated()), id: \.offset) { idx, question in
                                Button {
                                    onAskQuestion(question)
                                } label: {
                                    Text(question)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 14)
                                }
                                .buttonStyle(.plain)

                                if idx < relatedQuestions.count - 1 {
                                    Divider()
                                        .padding(.horizontal, 16)
                                }
                            }
                        }
                        .background(groupedCardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }

                    // More like this horizontal match cards
                    if !similarCandidates.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("More like this")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)

                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 12) {
                                    ForEach(Array(similarCandidates.prefix(3).enumerated()), id: \.element.id) { idx, card in
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text("\(86 - idx * 3)% match")
                                                .font(.caption.weight(.medium))
                                                .foregroundStyle(.secondary)

                                            ZStack(alignment: .bottomLeading) {
                                                EditorialCardArtworkView(
                                                    coverImageURL: card.coverImageURL,
                                                    tone: card.editorialTone,
                                                    seed: card.id
                                                )
                                                LinearGradient(
                                                    colors: [.clear, Color.black.opacity(0.84)],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                )
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(card.primaryAuthor)
                                                        .font(.caption2)
                                                        .foregroundStyle(.white.opacity(0.82))
                                                    Text(card.title)
                                                        .font(.subheadline.weight(.bold))
                                                        .foregroundStyle(.white)
                                                        .lineLimit(2)
                                                }
                                                .padding(12)
                                            }
                                            .frame(width: 200, height: 170)
                                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                            .onTapGesture {
                                                onOpenSimilar(card)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }

            // Bottom Glowing "Ask Co-Reader..." Pill
            HStack(spacing: 10) {
                TextField("Ask Co-Reader...", text: $quickPrompt)
                    .font(.body)
                    .onSubmit {
                        let clean = quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty else { return }
                        onAskQuestion(clean)
                    }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(sheetBackground, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color(red: 0.24, green: 0.56, blue: 0.98),
                                Color(red: 0.62, green: 0.34, blue: 0.96),
                                Color(red: 0.92, green: 0.32, blue: 0.66)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        lineWidth: 1.75
                    )
            )
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(sheetBackground.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(sheetBackground)
    }
}

// MARK: - Block Highlight & Note Editor Sheet

private struct BlockAnnotationEditorSheet: View {
    let item: LibraryItemViewModel
    let block: ContentBlock
    let existing: ReaderAnnotation?
    let viewLanguage: String
    let onSave: (HighlightColor, String) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedColor: HighlightColor
    @State private var noteText: String

    init(
        item: LibraryItemViewModel,
        block: ContentBlock,
        existing: ReaderAnnotation?,
        viewLanguage: String,
        onSave: @escaping (HighlightColor, String) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.item = item
        self.block = block
        self.existing = existing
        self.viewLanguage = viewLanguage
        self.onSave = onSave
        self.onDelete = onDelete
        self._selectedColor = State(initialValue: existing?.color ?? .yellow)
        self._noteText = State(initialValue: existing?.noteBody ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Highlighted Passage") {
                    Text(block.plainText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                }

                Section("Highlight Color") {
                    HStack(spacing: 14) {
                        ForEach(HighlightColor.allCases) { color in
                            Button {
                                selectedColor = color
                            } label: {
                                Circle()
                                    .fill(color.tintColor)
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(Color.primary, lineWidth: selectedColor == color ? 2.5 : 0)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(color.label)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Note") {
                    TextEditor(text: $noteText)
                        .frame(minHeight: 110)
                }

                if existing != nil {
                    Section {
                        Button("Remove Highlight & Note", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(existing == nil ? "Add Highlight" : "Edit Highlight")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(selectedColor, noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Explicit Access State Lock / Warning Banner

public struct AccessStateBannerView: View {
    public let accessState: AccessState
    public let fallbackReason: String?
    public let onOpenOriginal: () -> Void

    public init(
        accessState: AccessState,
        fallbackReason: String? = nil,
        onOpenOriginal: @escaping () -> Void
    ) {
        self.accessState = accessState
        self.fallbackReason = fallbackReason
        self.onOpenOriginal = onOpenOriginal
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: iconName)
                    .foregroundStyle(tintColor)
                    .accessibilityHidden(true)

                Text(titleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Text(detailText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button {
                onOpenOriginal()
            } label: {
                Label("Open Original in Safari", systemImage: "safari")
                    .font(.footnote.weight(.semibold))
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var iconName: String {
        switch accessState {
        case .paywallPreview: return "lock.fill"
        case .partialExtraction: return "exclamationmark.triangle.fill"
        case .fetchFailed: return "wifi.exclamationmark"
        case .unsupportedFormat: return "doc.questionmark"
        case .publicFull, .authorizedFull: return "checkmark.shield"
        }
    }

    private var tintColor: Color {
        switch accessState {
        case .paywallPreview: return .orange
        case .partialExtraction: return .yellow
        case .fetchFailed: return .red
        case .unsupportedFormat: return .secondary
        case .publicFull, .authorizedFull: return .green
        }
    }

    private var titleText: String {
        switch accessState {
        case .paywallPreview: return "Publisher Paywall — Preview Only"
        case .partialExtraction: return "Partial Extraction Detected"
        case .fetchFailed: return "Could Not Extract Full Text"
        case .unsupportedFormat: return "Unsupported Format"
        case .publicFull, .authorizedFull: return "Full Text Available"
        }
    }

    private var detailText: String {
        switch accessState {
        case .paywallPreview:
            return "ReaderPod respects publisher paywalls and never bypasses access controls. Open the original page in Safari to sign in with your own subscription."
        case .partialExtraction:
            return "The page returned incomplete content\(fallbackReason.map { " (\($0))" } ?? ""). View the original website in Safari for the full text."
        case .fetchFailed:
            return "Extraction failed\(fallbackReason.map { " (\($0))" } ?? ""). You can still read the original page directly in Safari."
        case .unsupportedFormat:
            return "PDF and EPUB imports arrive in a later milestone. Open the link directly in Safari."
        case .publicFull, .authorizedFull:
            return ""
        }
    }
}

// MARK: - SFSafariViewController Wrapper

public struct SafariFallbackView: UIViewControllerRepresentable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func makeUIViewController(context: Context) -> SFSafariViewController {
        let config = SFSafariViewController.Configuration()
        config.entersReaderIfAvailable = false
        let controller = SFSafariViewController(url: url, configuration: config)
        controller.dismissButtonStyle = .close
        return controller
    }

    public func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        ArticleReaderView(
            item: ReaderPodAppStore.sampleItems[0],
            store: ReaderPodAppStore.previewStore()
        )
    }
}

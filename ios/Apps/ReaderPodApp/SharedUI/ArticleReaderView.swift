import ReaderPodCore
import SafariServices
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Matter-style native long-form Reader:
/// - Single native iOS 26 Liquid Glass toolbar pill (`▶` Listen | `🌐` Language Toggle | `↑` Share | `•••` More)
/// - System-adaptive Dark Mode (`Match System` default) + live Appearance Sheet
/// - Seamless Original / Full Translation / Bilingual toggle
/// - Inline Liquid Glass highlight action bar (`Note | Copy | Co-Reader | Remove`)
/// - Synchronized Audio Mini Player + Full Audio Player + AI Co-Reader
public struct ArticleReaderView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore

    @Environment(\.colorScheme) private var systemColorScheme

    @State private var isPresentingSafari: Bool = false
    @State private var isPresentingAppearance: Bool = false
    @State private var isPresentingCoReader: Bool = false
    @State private var coReaderSelectedBlock: ContentBlock? = nil
    @State private var editingAnnotationBlock: ContentBlock? = nil
    @State private var activeHighlightPopoverLocatorID: String? = nil

    @State private var languageMode: ReaderLanguageMode = .original
    @State private var activeLocatorID: String?
    @State private var citationFlashLocatorID: String?

    @State private var isShowingSearchBar: Bool = false
    @State private var inArticleSearchQuery: String = ""
    @State private var currentSearchMatchIndex: Int = 0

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

    private var theme: ReaderTheme {
        store.appearance.theme
    }

    private var displayBlocks: [ContentBlock] {
        guard let first = item.blocks.first else { return [] }
        if first.blockType == "heading",
           first.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            .caseInsensitiveCompare(item.title.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        {
            return Array(item.blocks.dropFirst())
        }
        return item.blocks
    }

    private var targetLanguage: SupportedLanguage {
        store.languagePreferences.preferredReadLanguage
    }

    private var searchMatchingBlocks: [ContentBlock] {
        let needle = inArticleSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        return item.blocks.filter { block in
            block.plainText.lowercased().contains(needle)
                || ArticleTranslationHelper.translatedText(for: block, targetLanguage: targetLanguage)
                    .lowercased()
                    .contains(needle)
        }
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottom) {
                theme.backgroundColor(for: systemColorScheme).ignoresSafeArea()

                VStack(spacing: 0) {
                    if isShowingSearchBar {
                        inArticleSearchBar(proxy: proxy)
                    }

                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            articleHeader

                            if languageMode != .original {
                                mtDisclosureBanner(proxy: proxy)
                            }

                            if item.accessState != .publicFull && item.accessState != .authorizedFull {
                                AccessStateBannerView(
                                    accessState: item.accessState,
                                    fallbackReason: item.fallbackReason,
                                    onOpenOriginal: { isPresentingSafari = true }
                                )
                            }

                            if item.blocks.isEmpty {
                                ContentUnavailableView {
                                    Label("Original Page Available", systemImage: "safari")
                                } description: {
                                    Text("Structured text blocks could not be extracted for this page.")
                                } actions: {
                                    Button("Open in Safari") {
                                        isPresentingSafari = true
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                .padding(.vertical, 24)
                            } else {
                                ForEach(displayBlocks) { block in
                                    let annotation = store.annotation(for: item.id, locatorID: block.locatorID)
                                    let isAudioActive = store.audioPlayer.activeItem?.id == item.id
                                        && store.audioPlayer.activeLocatorID == block.locatorID
                                    let isSearchHit = !inArticleSearchQuery.isEmpty
                                        && searchMatchingBlocks.contains(where: { $0.locatorID == block.locatorID })
                                    let isCitationFlash = citationFlashLocatorID == block.locatorID
                                    let isHighlightPopoverVisible = activeHighlightPopoverLocatorID == block.locatorID && annotation != nil

                                    ReaderContentBlockView(
                                        block: block,
                                        languageMode: languageMode,
                                        targetLanguage: targetLanguage,
                                        appearance: store.appearance,
                                        annotation: annotation,
                                        isActiveLocator: activeLocatorID == block.locatorID,
                                        isAudioPlayingBlock: isAudioActive,
                                        isSearchHit: isSearchHit,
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
                                                item: item,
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
                                        },
                                        onAskCoReader: {
                                            activeHighlightPopoverLocatorID = nil
                                            coReaderSelectedBlock = block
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
                                            startAudio(startingAt: block.locatorID)
                                        }
                                    )
                                    .id(block.locatorID)
                                    .onAppear {
                                        updateProgress(for: block)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, store.appearance.marginWidth.horizontalPadding)
                        .padding(.top, 12)
                        .padding(.bottom, store.audioPlayer.hasActiveSession ? 110 : 40)
                        .frame(maxWidth: 740, alignment: .leading)
                        .frame(maxWidth: .infinity)
                    }
                    .onTapGesture {
                        if activeHighlightPopoverLocatorID != nil {
                            withAnimation(.snappy(duration: 0.2)) {
                                activeHighlightPopoverLocatorID = nil
                            }
                        }
                    }
                }

                // Floating Liquid Glass Audio Mini Player
                if store.audioPlayer.hasActiveSession {
                    AudioMiniPlayerView(controller: store.audioPlayer) {
                        store.audioPlayer.isExpandedPlayerPresented = true
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .onAppear {
                if store.languagePreferences.autoTranslateArticles && targetLanguage != .en {
                    languageMode = .bilingual
                }
                if let pending = store.pendingJumpLocatorID {
                    store.pendingJumpLocatorID = nil
                    jumpAndFlash(locatorID: pending, proxy: proxy)
                } else if let savedLocator = item.progressLocatorID {
                    activeLocatorID = savedLocator
                    proxy.scrollTo(savedLocator, anchor: .top)
                }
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
                if let newAudioLocator, store.audioPlayer.activeItem?.id == item.id {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(newAudioLocator, anchor: .center)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    readerLiquidGlassPill
                }
            }
            .sheet(isPresented: $isPresentingCoReader) {
                CoReaderSheetView(
                    item: item,
                    store: store,
                    selectedBlock: coReaderSelectedBlock,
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
                }
            )
        }
        .sheet(item: $editingAnnotationBlock) { block in
            BlockAnnotationEditorSheet(
                item: item,
                block: block,
                existing: store.annotation(for: item.id, locatorID: block.locatorID),
                viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue,
                onSave: { color, note in
                    _ = store.upsertAnnotation(
                        item: item,
                        locatorID: block.locatorID,
                        quotedText: block.plainText,
                        noteBody: note,
                        color: color,
                        viewLanguage: languageMode == .original ? "en" : targetLanguage.rawValue
                    )
                },
                onDelete: {
                    if let existing = store.annotation(for: item.id, locatorID: block.locatorID) {
                        store.deleteAnnotation(id: existing.id)
                    }
                }
            )
        }
        .sheet(isPresented: $isPresentingSafari) {
            if let url = URL(string: item.canonicalURL) {
                SafariFallbackView(url: url)
                    .ignoresSafeArea()
            }
        }
    }

    // MARK: - Top-Right Liquid Glass Pill (▶ | 🌐 | ↑ | •••)

    private var readerLiquidGlassPill: some View {
        HStack(spacing: 12) {
            // ▶ Listen
            Button {
                if store.audioPlayer.activeItem?.id == item.id {
                    store.audioPlayer.togglePlayPause()
                } else {
                    startAudio(startingAt: activeLocatorID)
                }
            } label: {
                Image(
                    systemName: (store.audioPlayer.activeItem?.id == item.id && store.audioPlayer.isPlaying)
                        ? "pause.fill"
                        : "play.fill"
                )
                .font(.subheadline.weight(.semibold))
            }
            .accessibilityLabel("Listen to article")

            // 🌐 Language Toggle (Original / Full Translation / Bilingual)
            Menu {
                Picker("Reading Mode", selection: $languageMode) {
                    ForEach(ReaderLanguageMode.allCases) { mode in
                        Label(mode.fullLabel, systemImage: mode.systemImage)
                            .tag(mode)
                    }
                }

                Divider()

                Menu("Target Language: \(targetLanguage.shortCode)") {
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
                }
            } label: {
                Image(systemName: "globe")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(languageMode == .original ? Color.primary : Color.accentColor)
            }
            .accessibilityLabel("Reading language mode: \(languageMode.fullLabel)")

            // ↑ Share
            if let shareURL = URL(string: item.canonicalURL) {
                ShareLink(item: shareURL, subject: Text(item.title)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("Share article")
            }

            // ••• More
            Menu {
                Button {
                    isPresentingAppearance = true
                } label: {
                    Label("Appearance & Typography", systemImage: "textformat.size")
                }

                Button {
                    isShowingSearchBar.toggle()
                } label: {
                    Label(isShowingSearchBar ? "Hide In-Article Search" : "Find in Article", systemImage: "magnifyingglass")
                }

                Button {
                    coReaderSelectedBlock = nil
                    isPresentingCoReader = true
                } label: {
                    Label("Ask AI Co-Reader", systemImage: "sparkles")
                }

                Divider()

                Button {
                    store.toggleFavorite(item.id)
                } label: {
                    Label(
                        item.isFavorite ? "Remove Favorite" : "Favorite",
                        systemImage: item.isFavorite ? "star.fill" : "star"
                    )
                }

                Button {
                    isPresentingSafari = true
                } label: {
                    Label("Open Original in Safari", systemImage: "safari")
                }

                Button {
                    store.moveItem(item.id, to: item.state == .archive ? .queue : .archive)
                } label: {
                    Label(
                        item.state == .archive ? "Move to Queue" : "Archive",
                        systemImage: item.state == .archive ? "books.vertical" : "archivebox"
                    )
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
            }
            .accessibilityLabel("More reading options")
        }
    }

    // MARK: - Subviews

    private var publicationEyebrow: String {
        let cleaned = item.sourceDomain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "ARTICLE" : cleaned.uppercased()
    }

    private var publicationMonogram: String {
        let cleaned = item.sourceDomain
            .replacingOccurrences(of: "www.", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(1)).uppercased()
    }

    private var articleHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Crisp small-caps publication eyebrow above article title
            Text(publicationEyebrow)
                .font(.caption.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

            Text(
                languageMode == .fullTranslation
                    ? ArticleTranslationHelper.translatedTitle(item.title, targetLanguage: targetLanguage)
                    : item.title
            )
            .font(store.appearance.fontFamily.headingFont(level: 1, baseSize: CGFloat(store.appearance.fontSize)))
            .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)

            if languageMode == .bilingual && targetLanguage != .en {
                Text(ArticleTranslationHelper.translatedTitle(item.title, targetLanguage: targetLanguage))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Text(item.authorsDisplay)
                    .fontWeight(.medium)
                Text("·")
                    .accessibilityHidden(true)
                Text("\(item.estimatedMinutes) min read")
            }
            .font(.subheadline)
            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))

            // Subtle editorial hero cover strip
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(theme.primaryTextColor(for: systemColorScheme).opacity(0.08))
                        .frame(width: 38, height: 38)
                    Text(publicationMonogram)
                        .font(.system(.headline, design: .serif).weight(.bold))
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.sourceDomain.replacingOccurrences(of: "www.", with: ""))
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                        .lineLimit(1)
                    if !item.summary.isEmpty {
                        Text(item.summary)
                            .font(.caption)
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                theme.secondarySurfaceColor(for: systemColorScheme).opacity(0.75),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .padding(.top, 2)

            Divider()
                .padding(.top, 4)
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

    private func inArticleSearchBar(proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search in article…", text: $inArticleSearchQuery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline)
                .onChange(of: inArticleSearchQuery) { _, _ in
                    currentSearchMatchIndex = 0
                    if let first = searchMatchingBlocks.first {
                        proxy.scrollTo(first.locatorID, anchor: .center)
                    }
                }

            if !searchMatchingBlocks.isEmpty {
                Text("\(currentSearchMatchIndex + 1)/\(searchMatchingBlocks.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)

                Button {
                    currentSearchMatchIndex = (currentSearchMatchIndex - 1 + searchMatchingBlocks.count) % searchMatchingBlocks.count
                    proxy.scrollTo(searchMatchingBlocks[currentSearchMatchIndex].locatorID, anchor: .center)
                } label: {
                    Image(systemName: "chevron.up")
                }

                Button {
                    currentSearchMatchIndex = (currentSearchMatchIndex + 1) % searchMatchingBlocks.count
                    proxy.scrollTo(searchMatchingBlocks[currentSearchMatchIndex].locatorID, anchor: .center)
                } label: {
                    Image(systemName: "chevron.down")
                }
            }

            Button("Done") {
                isShowingSearchBar = false
                inArticleSearchQuery = ""
            }
            .font(.caption.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(theme.secondarySurfaceColor(for: systemColorScheme))
    }

    // MARK: - Helpers

    private func startAudio(startingAt locatorID: String?) {
        let mode: AudioTrackMode = {
            if store.languagePreferences.ttsFollowsReadingLanguage {
                return languageMode == .original ? .original : .translated
            }
            return store.audioPlayer.audioMode
        }()
        store.audioPlayer.startListening(
            item: item,
            mode: mode,
            targetLanguage: targetLanguage,
            startingAtLocatorID: locatorID
        )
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
        let total = max(item.blocks.count, 1)
        let ratio = Double(block.position + 1) / Double(total)
        if ratio > item.progressRatio {
            store.updateReadingProgress(itemID: item.id, locatorID: block.locatorID, ratio: ratio)
        }
    }
}

// MARK: - Structured ContentBlock Renderer (Original / Translation / Bilingual + Highlights)

private struct ReaderContentBlockView: View {
    let block: ContentBlock
    let languageMode: ReaderLanguageMode
    let targetLanguage: SupportedLanguage
    let appearance: ReaderAppearanceSettings
    let annotation: ReaderAnnotation?
    let isActiveLocator: Bool
    let isAudioPlayingBlock: Bool
    let isSearchHit: Bool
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
            return Color.accentColor.opacity(0.20)
        }
        if isAudioPlayingBlock {
            return Color.accentColor.opacity(0.12)
        }
        if isSearchHit {
            return Color.orange.opacity(0.16)
        }
        if let annotation {
            return annotation.color.fillColor
        }
        return Color.clear
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if isHighlightPopoverVisible {
                highlightActionPopover
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
            }

            primaryBlockBody

            if languageMode == .bilingual
                && targetLanguage != .en
                && block.blockType != "code"
                && block.blockType != "divider"
                && block.blockType != "image" {
                Text(translatedText)
                    .font(appearance.fontFamily.bodyFont(size: max(14, fontSize - 1)))
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(Color.accentColor.opacity(0.45))
                            .frame(width: 2)
                    }
            }

            if let annotation, !annotation.noteBody.isEmpty {
                Button {
                    onEditNote()
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(annotation.color.tintColor)
                            .frame(width: 2.5)
                        Text(annotation.noteBody)
                            .font(.footnote.italic())
                            .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, blockBackgroundColor == .clear ? 0 : 6)
        .padding(.horizontal, blockBackgroundColor == .clear ? 0 : 8)
        .background(blockBackgroundColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            if annotation != nil {
                onToggleHighlightPopover()
            }
        }
        .overlay(alignment: .leading) {
            if isAudioPlayingBlock {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor)
                    .frame(width: 3)
                    .offset(x: -6)
            } else if isActiveLocator {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor.opacity(0.35))
                    .frame(width: 2)
                    .offset(x: -10)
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
                Label(annotation == nil ? "Add Highlight & Note" : "Edit Note", systemImage: "square.and.pencil")
            }

            Button {
                onCopyText()
            } label: {
                Label("Copy Passage", systemImage: "doc.on.doc")
            }

            Button {
                onAskCoReader()
            } label: {
                Label("Ask Co-Reader", systemImage: "sparkles")
            }

            Button {
                onListenFromHere()
            } label: {
                Label("Listen from Here", systemImage: "play.circle")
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

    /// Matter / Figma inline Liquid Glass floating action bar above a highlighted block.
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
        .shadow(color: Color.black.opacity(0.14), radius: 12, y: 4)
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

    @ViewBuilder
    private var primaryBlockBody: some View {
        let displayText = (languageMode == .fullTranslation && targetLanguage != .en)
            ? translatedText
            : block.plainText

        switch block.blockType {
        case "heading":
            Text(displayText)
                .font(appearance.fontFamily.headingFont(level: block.level ?? 2, baseSize: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .padding(.top, 8)
                .accessibilityAddTraits(.isHeader)

        case "blockquote":
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor.opacity(0.65))
                    .frame(width: 3)
                Text(displayText)
                    .font(appearance.fontFamily.bodyFont(size: fontSize).italic())
                    .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                    .lineSpacing(CGFloat(appearance.lineSpacing))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 4)

        case "code":
            ScrollView(.horizontal, showsIndicators: false) {
                Text(block.plainText)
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
                Text(displayText)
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
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        case .failure:
                            Label("Image unavailable offline", systemImage: "photo")
                                .font(.footnote)
                                .foregroundStyle(theme.secondaryTextColor(for: systemColorScheme))
                        case .empty:
                            ProgressView()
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
            Text(displayText)
                .font(appearance.fontFamily.bodyFont(size: fontSize))
                .foregroundStyle(theme.primaryTextColor(for: systemColorScheme))
                .lineSpacing(CGFloat(appearance.lineSpacing))
                .fixedSize(horizontal: false, vertical: true)
        }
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

import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Notebook (Figma `03D`):
/// Preserves `NotebookView(store:usesSplitDetailSelection:onJumpCompleted:)` while rendering
/// Figma's exact Notebook visual layout:
/// - Centered `Notebook` title + article title subtitle + top-right circular `...` button
/// - Top article-level note field (`| Take a note...`)
/// - Highlight blocks with reading `%` + `...` 6-item context menu (`Go to highlight`, `Copy highlight`,
///   `Delete highlight`, `Copy note`, `Edit note`, `Delete note`)
/// - Vertical yellow bar quote + inline `| Notes` editor directly below
public struct NotebookView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    public let onJumpCompleted: (() -> Void)?

    @State private var pushedArticle: LibraryItemViewModel? = nil

    public init(
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        onJumpCompleted: (() -> Void)? = nil
    ) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onJumpCompleted = onJumpCompleted
    }

    public var body: some View {
        ArticleNotebookContentView(
            item: nil,
            store: store,
            isPresentedAsSheet: false,
            onJumpToHighlight: { ann in
                guard let targetItem = store.items.first(where: { $0.id == ann.itemID || $0.articleID == ann.articleID }) else {
                    return
                }
                store.pendingJumpLocatorID = ann.locatorID
                if usesSplitDetailSelection {
                    store.selectedArticleID = targetItem.id
                    onJumpCompleted?()
                } else {
                    pushedArticle = targetItem
                }
            },
            onOpenArticle: { targetItem in
                if usesSplitDetailSelection {
                    store.selectedArticleID = targetItem.id
                    onJumpCompleted?()
                } else {
                    pushedArticle = targetItem
                }
            }
        )
        .navigationDestination(item: $pushedArticle) { article in
            if article.isTranscriptItem {
                TranscriptReaderView(item: article, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            } else {
                ArticleReaderView(item: article, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
    }
}

/// In-article Notebook modal sheet opened from `Open notebook` or highlight `Note` (Figma `03D`).
public struct ArticleNotebookSheetView: View {
    public let item: LibraryItemViewModel
    @Bindable var store: ReaderPodAppStore
    public let onJumpToLocator: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    public init(
        item: LibraryItemViewModel,
        store: ReaderPodAppStore,
        onJumpToLocator: @escaping (String) -> Void
    ) {
        self.item = item
        self.store = store
        self.onJumpToLocator = onJumpToLocator
    }

    public var body: some View {
        NavigationStack {
            ArticleNotebookContentView(
                item: item,
                store: store,
                isPresentedAsSheet: true,
                onJumpToHighlight: { ann in
                    dismiss()
                    onJumpToLocator(ann.locatorID)
                }
            )
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Shared Figma 03D Notebook Body

private struct ArticleNotebookContentView: View {
    let item: LibraryItemViewModel?
    @Bindable var store: ReaderPodAppStore
    let isPresentedAsSheet: Bool
    let onJumpToHighlight: (ReaderAnnotation) -> Void
    var onOpenArticle: ((LibraryItemViewModel) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var articleNoteDraft: String = ""
    @State private var autoSavedItemID: String? = nil
    @FocusState private var isArticleNoteFocused: Bool
    @State private var editingAnnotation: ReaderAnnotation? = nil
    @State private var editingArticleNoteItem: LibraryItemViewModel? = nil
    @State private var isConfirmingClearHighlights: Bool = false
    @State private var toastState: NotebookToastState? = nil
    @State private var reviewRecords: [String: HighlightReviewRecord] = [:]
    @State private var dailyReviewDeck: [HighlightReviewCandidate] = []
    @State private var isPresentingDailyReviewSheet: Bool = false

    private struct NotebookToastState: Equatable {
        let id = UUID()
        let icon: String
        let message: String
        let undoAction: UndoAction?

        enum UndoAction: Equatable {
            case restoreAnnotation(ReaderAnnotation)
            case restoreNote(annotationID: String, previousNote: String)
            case restoreArticleNote(itemID: String, previousNote: String)
        }
    }

    private var liveItem: LibraryItemViewModel? {
        if let autoSavedItemID,
           let saved = store.items.first(where: { $0.id == autoSavedItemID }) {
            return saved
        }
        guard let item else { return nil }
        return store.resolvedLibraryItem(for: item)
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private struct ArticleHighlightGroup: Identifiable {
        let id: String
        let articleTitle: String
        let sourceDomain: String
        let item: LibraryItemViewModel?
        let articleNote: String
        let annotations: [ReaderAnnotation]
    }

    private var scopedAnnotations: [ReaderAnnotation] {
        if !isPresentedAsSheet {
            return store.annotations
        }
        guard let target = liveItem else {
            return []
        }
        let matching = store.annotations.filter { $0.itemID == target.id || $0.articleID == target.articleID }
        return sortedInDocumentOrder(matching, for: target)
    }

    private var hasCopyableContent: Bool {
        if isPresentedAsSheet {
            let hasArticleNote = !(liveItem?.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return !scopedAnnotations.isEmpty || hasArticleNote
        }
        return !scopedAnnotations.isEmpty || groupedAnnotations.contains(where: { !$0.articleNote.isEmpty })
    }

    private var groupedAnnotations: [ArticleHighlightGroup] {
        var order: [String] = []
        var byKey: [String: [ReaderAnnotation]] = [:]

        for ann in store.annotations {
            let key = ann.articleID.isEmpty ? ann.itemID : ann.articleID
            if byKey[key] == nil {
                order.append(key)
            }
            byKey[key, default: []].append(ann)
        }

        var groups: [ArticleHighlightGroup] = order.compactMap { key in
            guard let groupAnns = byKey[key], let first = groupAnns.first else { return nil }
            let matchedItem = store.items.first(where: { $0.id == first.itemID || $0.articleID == first.articleID })
            let title = matchedItem?.title ?? (first.articleTitle.isEmpty ? String(localized: "Untitled Article") : first.articleTitle)
            let domain = matchedItem?.sourceDomain ?? first.sourceDomain
            let trimmedNote = matchedItem?.note.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return ArticleHighlightGroup(
                id: key,
                articleTitle: title,
                sourceDomain: domain,
                item: matchedItem,
                articleNote: trimmedNote,
                annotations: sortedInDocumentOrder(groupAnns, for: matchedItem)
            )
        }

        let coveredItemIDs = Set(groups.compactMap { $0.item?.id })
        let coveredArticleIDs = Set(groups.compactMap { $0.item?.articleID })
        for candidate in store.items {
            let trimmedNote = candidate.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedNote.isEmpty else { continue }
            guard !coveredItemIDs.contains(candidate.id), !coveredArticleIDs.contains(candidate.articleID) else { continue }
            let key = candidate.articleID.isEmpty ? candidate.id : candidate.articleID
            groups.append(
                ArticleHighlightGroup(
                    id: key,
                    articleTitle: candidate.title.isEmpty ? String(localized: "Untitled Article") : candidate.title,
                    sourceDomain: candidate.sourceDomain,
                    item: candidate,
                    articleNote: trimmedNote,
                    annotations: []
                )
            )
        }

        return groups
    }

    private func blockIndex(for ann: ReaderAnnotation, in blocks: [ContentBlock]) -> Int {
        if let pos = blocks.firstIndex(where: { $0.locatorID == ann.locatorID }) {
            return pos
        }
        let parts = ann.locatorID.split(separator: "_")
        if let last = parts.last, let numeric = Int(last) {
            return numeric
        }
        return Int.max
    }

    private func sortedInDocumentOrder(
        _ annotations: [ReaderAnnotation],
        for articleItem: LibraryItemViewModel?
    ) -> [ReaderAnnotation] {
        let blocks = articleItem.map { ArticleEditorialMetadata.enrichedBlocks(for: $0) } ?? []
        return annotations.sorted { lhs, rhs in
            let leftIdx = blockIndex(for: lhs, in: blocks)
            let rightIdx = blockIndex(for: rhs, in: blocks)
            if leftIdx != rightIdx {
                return leftIdx < rightIdx
            }
            return lhs.createdAt < rhs.createdAt
        }
    }

    private func readingPercent(for ann: ReaderAnnotation, in articleItem: LibraryItemViewModel?, index: Int) -> Int? {
        guard let articleItem else { return nil }
        let blocks = ArticleEditorialMetadata.enrichedBlocks(for: articleItem)
        guard let pos = blocks.firstIndex(where: { $0.locatorID == ann.locatorID }) else {
            return nil
        }
        let pct = Int(round((Double(pos + 1) / Double(max(blocks.count, 1))) * 100.0))
        return max(1, min(99, pct))
    }

    var body: some View {
        ScrollView {
            if !isPresentedAsSheet && groupedAnnotations.isEmpty {
                ContentUnavailableView(
                    "No Highlights or Notes Yet",
                    systemImage: "highlighter",
                    description: Text("Highlights and notes you capture across your library will appear here.")
                )
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical)
                .padding(.horizontal, 18)
            } else {
                VStack(alignment: .leading, spacing: 22) {
                    if isPresentedAsSheet {
                        // Top Article-Level Note Field (`| Take a note...`)
                        HStack(alignment: .center, spacing: 10) {
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(Color.secondary.opacity(0.65))
                                .frame(width: 2.5, height: 20)

                            TextField("Add a note about this article…", text: $articleNoteDraft, axis: .vertical)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .lineLimit(1...4)
                                .focused($isArticleNoteFocused)
                        }
                        .frame(minHeight: 44)

                        if scopedAnnotations.isEmpty {
                            ContentUnavailableView(
                                "No Highlights Yet",
                                systemImage: "highlighter",
                                description: Text("Highlight any passage in the article to capture quotes and margin notes here.")
                            )
                            .padding(.top, 24)
                        } else {
                            let resolutionContext = ArticleHighlightResolutionContext(item: liveItem)
                            let fallbackLang = store.languagePreferences.preferredReadLanguage
                            ForEach(Array(scopedAnnotations.enumerated()), id: \.element.id) { index, ann in
                                highlightEntryRow(
                                    ann,
                                    percent: readingPercent(for: ann, in: liveItem, index: index),
                                    canJump: liveItem != nil,
                                    isUnresolved: resolutionContext?.isUnresolved(ann, fallbackLanguage: fallbackLang) ?? false
                                )
                            }
                        }
                    } else {
                        if !dailyReviewDeck.isEmpty {
                            NotebookDailyReviewCard(
                                deck: dailyReviewDeck,
                                onStartReview: {
                                    isPresentingDailyReviewSheet = true
                                }
                            )
                        }

                        ForEach(groupedAnnotations) { group in
                            VStack(alignment: .leading, spacing: 16) {
                                Button {
                                    if let targetItem = group.item {
                                        onOpenArticle?(targetItem)
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        SourceFaviconView(
                                            domain: group.sourceDomain,
                                            fallbackTitle: group.articleTitle,
                                            size: 28,
                                            cornerRadius: 7
                                        )

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(group.articleTitle)
                                                .font(.headline.weight(.bold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)

                                            if !group.sourceDomain.isEmpty {
                                                Text(group.sourceDomain)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }

                                        Spacer(minLength: 8)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(group.item == nil || onOpenArticle == nil)

                                if !group.articleNote.isEmpty {
                                    HStack(alignment: .top, spacing: 10) {
                                        RoundedRectangle(cornerRadius: 1.5)
                                            .fill(DesignTokens.Colors.accent.opacity(0.7))
                                            .frame(width: 2.5)

                                        Button {
                                            if let targetItem = group.item {
                                                editingArticleNoteItem = targetItem
                                            }
                                        } label: {
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text("Article Note")
                                                    .font(DesignTokens.Typography.captionSemibold)
                                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                                Text(group.articleNote)
                                                    .font(DesignTokens.Typography.subheadline)
                                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                                    .multilineTextAlignment(.leading)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(group.item == nil)

                                        if let targetItem = group.item {
                                            Menu {
                                                Button {
                                                    editingArticleNoteItem = targetItem
                                                } label: {
                                                    Label("Edit Note", systemImage: "pencil")
                                                }

                                                Button {
                                                    #if canImport(UIKit)
                                                    UIPasteboard.general.string = group.articleNote
                                                    #endif
                                                    showToast(icon: "doc.on.doc", message: String(localized: "Article note copied"))
                                                } label: {
                                                    Label("Copy Note", systemImage: "doc.on.doc")
                                                }

                                                Button(role: .destructive) {
                                                    let previousNote = group.articleNote
                                                    store.updateNote("", for: targetItem.id)
                                                    showToast(
                                                        icon: "trash",
                                                        message: String(localized: "Article note deleted"),
                                                        undoAction: .restoreArticleNote(itemID: targetItem.id, previousNote: previousNote)
                                                    )
                                                } label: {
                                                    Label("Delete Note", systemImage: "trash")
                                                }
                                            } label: {
                                                Image(systemName: "ellipsis")
                                                    .font(.subheadline)
                                                    .foregroundStyle(.secondary)
                                                    .frame(minWidth: 44, minHeight: 44)
                                                    .contentShape(Rectangle())
                                            }
                                            .accessibilityLabel("Article note actions")
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }

                                let resolutionContext = ArticleHighlightResolutionContext(item: group.item)
                                let fallbackLang = store.languagePreferences.preferredReadLanguage
                                ForEach(Array(group.annotations.enumerated()), id: \.element.id) { index, ann in
                                    highlightEntryRow(
                                        ann,
                                        percent: readingPercent(for: ann, in: group.item, index: index),
                                        canJump: group.item != nil,
                                        isUnresolved: resolutionContext?.isUnresolved(ann, fallbackLanguage: fallbackLang) ?? false
                                    )
                                }
                            }
                            .padding(.bottom, 8)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, isPresentedAsSheet ? 6 : 12)
                .padding(.bottom, 32)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let toast = toastState {
                DiscoverDarkToastBar(
                    systemImage: toast.icon,
                    message: toast.message,
                    undoTitle: toast.undoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: toast.undoAction.map { action in
                        {
                            performToastUndo(action)
                            withAnimation(.snappy) {
                                toastState = nil
                            }
                        }
                    },
                    onDismiss: {
                        withAnimation(.snappy) {
                            toastState = nil
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(surfaceBackground.ignoresSafeArea())
        .navigationTitle(isPresentedAsSheet ? String(localized: "Notebook") : String(localized: "Highlights"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    isArticleNoteFocused = false
                }
                .fontWeight(.semibold)
            }
            if isPresentedAsSheet {
                if let current = liveItem {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 1) {
                            Text("Notebook")
                                .font(.headline)
                                .foregroundStyle(.primary)
                            Text(current.title)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                if hasCopyableContent {
                    ToolbarItem(placement: .topBarTrailing) {
                        notebookOptionsMenu
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            } else if hasCopyableContent {
                if !store.annotations.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            if dailyReviewDeck.isEmpty {
                                refreshDailyReviewDeck()
                            }
                            isPresentingDailyReviewSheet = true
                        } label: {
                            Label {
                                Text("Daily Review")
                            } icon: {
                                Image(systemName: "book.closed")
                                    .font(.body.weight(.semibold))
                            }
                            .labelStyle(.iconOnly)
                        }
                        .id("notebook.toolbar.dailyReview")
                        .accessibilityLabel("Daily Review")
                        .accessibilityIdentifier("notebook.toolbar.dailyReview")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    notebookOptionsMenu
                        .id("notebook.toolbar.more")
                }
            }
        }
        .onAppear {
            articleNoteDraft = liveItem?.note ?? ""
        }
        .task {
            store.hydrateHighlightsFromGRDB()
        }
        .task(id: store.annotationsRevision) {
            guard !isPresentedAsSheet else { return }
            let records = await HighlightReviewStore.shared.allRecords()
            reviewRecords = records
            refreshDailyReviewDeck()
            if !store.annotations.isEmpty {
                let activeIDs = Set(store.annotations.map(\.id))
                await HighlightReviewStore.shared.prune(keeping: activeIDs)
            }
        }
        .onChange(of: item?.id) { _, _ in
            autoSavedItemID = nil
            articleNoteDraft = liveItem?.note ?? ""
        }
        .onChange(of: articleNoteDraft) { _, newValue in
            guard let target = liveItem else { return }
            let trimmedNew = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let currentSaved = target.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmedNew != currentSaved else { return }
            let persistedItem: LibraryItemViewModel
            if store.items.contains(where: { $0.id == target.id }) {
                persistedItem = target
            } else {
                guard !trimmedNew.isEmpty else { return }
                let saved = store.savePreviewItemToQueue(target, suppressBanner: true)
                autoSavedItemID = saved.id
                persistedItem = saved
            }
            store.updateNote(newValue, for: persistedItem.id)
        }
        .alert(
            "Delete All Highlights?",
            isPresented: $isConfirmingClearHighlights
        ) {
            Button("Delete All Highlights", role: .destructive) {
                for ann in scopedAnnotations {
                    store.deleteHighlightPersisted(id: ann.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                isPresentedAsSheet
                    ? String(localized: "This removes all \(scopedAnnotations.count) highlights and notes for this article.")
                    : String(localized: "This removes all \(scopedAnnotations.count) highlights and notes across your library.")
            )
        }
        .sheet(item: $editingAnnotation) { ann in
            NotebookNoteEditSheet(
                annotation: ann,
                onSave: { updatedNote in
                    store.updateHighlightNotePersisted(id: ann.id, noteBody: updatedNote)
                }
            )
        }
        .sheet(item: $editingArticleNoteItem) { targetItem in
            ArticleNoteEditSheet(
                articleTitle: targetItem.title,
                initialNote: store.item(for: targetItem.id)?.note ?? targetItem.note,
                onSave: { updatedNote in
                    store.updateNote(updatedNote, for: targetItem.id)
                }
            )
        }
        .sheet(isPresented: $isPresentingDailyReviewSheet) {
            let candidates = buildReviewCandidates()
            let deck = dailyReviewDeck.isEmpty
                ? HighlightReviewEngine.dailyDeck(from: candidates)
                : dailyReviewDeck
            NotebookDailyReviewSheetView(
                store: store,
                initialDeck: deck,
                allCandidates: candidates,
                onOpenSource: { candidate in
                    guard let targetItem = store.items.first(where: {
                        (!candidate.itemID.isEmpty && $0.id == candidate.itemID)
                            || (!candidate.articleID.isEmpty && $0.articleID == candidate.articleID)
                    }) else {
                        return
                    }
                    store.pendingJumpLocatorID = candidate.locatorID
                    onOpenArticle?(targetItem)
                },
                onJumpToArticleLocator: { targetItem, locatorID in
                    store.pendingJumpLocatorID = locatorID
                    onOpenArticle?(targetItem)
                },
                onReviewRecorded: { annotationID, record in
                    reviewRecords[annotationID] = record
                    refreshDailyReviewDeck()
                }
            )
        }
    }

    private func buildReviewCandidates() -> [HighlightReviewCandidate] {
        let itemMetaByID = Dictionary(
            store.items.map { ($0.id, ($0.title, $0.sourceDomain)) },
            uniquingKeysWith: { first, _ in first }
        )
        let itemMetaByArticleID = Dictionary(
            store.items.compactMap { item -> (String, (String, String))? in
                guard !item.articleID.isEmpty else { return nil }
                return (item.articleID, (item.title, item.sourceDomain))
            },
            uniquingKeysWith: { first, _ in first }
        )

        let raw: [HighlightReviewCandidate] = store.annotations.map { ann in
            let fallback = itemMetaByID[ann.itemID] ?? itemMetaByArticleID[ann.articleID]
            let title = ann.articleTitle.isEmpty ? (fallback?.0 ?? "") : ann.articleTitle
            let domain = ann.sourceDomain.isEmpty ? (fallback?.1 ?? "") : ann.sourceDomain
            return HighlightReviewCandidate(
                annotationID: ann.id,
                itemID: ann.itemID,
                articleID: ann.articleID,
                quote: ann.quotedText,
                note: ann.noteBody,
                articleTitle: title,
                domain: domain,
                locatorID: ann.locatorID,
                highlightColor: ReaderPodCore.HighlightColor(rawValue: ann.color.rawValue) ?? .yellow,
                createdAt: ann.createdAt
            )
        }
        return HighlightReviewEngine.applyReviewRecords(reviewRecords, to: raw)
    }

    private func refreshDailyReviewDeck() {
        dailyReviewDeck = HighlightReviewEngine.dailyDeck(from: buildReviewCandidates())
    }

    private var notebookOptionsMenu: some View {
        Menu {
            Button {
                copyAllHighlights()
            } label: {
                Label("Copy All", systemImage: "doc.on.doc")
            }
            .disabled(!hasCopyableContent)

            if !scopedAnnotations.isEmpty {
                Button(role: .destructive) {
                    isConfirmingClearHighlights = true
                } label: {
                    Label("Delete All Highlights", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
        }
        .accessibilityLabel(isPresentedAsSheet ? String(localized: "Notebook options") : String(localized: "Highlights options"))
    }

    @MainActor
    private struct ArticleHighlightResolutionContext {
        let blocksByLocator: [String: ContentBlock]
        let aliases: [String: String]?
        let detectedLanguage: String

        init?(item: LibraryItemViewModel?) {
            guard let item, !item.blocks.isEmpty else { return nil }
            self.blocksByLocator = Dictionary(
                item.blocks.map { ($0.locatorID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            self.aliases = ArticleDocumentProjectionCache.shared.locatorAliases(for: item.articleID)
            self.detectedLanguage = LanguagePreferences.detectArticleLanguage(title: item.title, blocks: item.blocks)
        }

        func isUnresolved(_ ann: ReaderAnnotation, fallbackLanguage: SupportedLanguage) -> Bool {
            let canonicalLocatorID = LocatorBuilder.resolveLocator(ann.locatorID, aliases: aliases)
            guard let block = blocksByLocator[canonicalLocatorID] else {
                return true
            }
            let anchor = ann.highlightAnchor(articleDetectedLanguage: detectedLanguage)
            if anchor.track == .original {
                let res = HighlightAnchorResolver.resolve(
                    anchor: anchor,
                    in: block.plainText,
                    targetLocatorID: block.locatorID,
                    targetTrack: .original,
                    locatorAliases: aliases
                )
                return !res.isResolved
            }
            let targetLang = SupportedLanguage(rawValue: anchor.viewLanguage) ?? fallbackLanguage
            guard let cachedTranslation = LiveTranslationCache.shared.translatedText(for: block, targetLanguage: targetLang),
                  !cachedTranslation.isEmpty else {
                return false
            }
            let res = HighlightAnchorResolver.resolve(
                anchor: anchor,
                in: cachedTranslation,
                targetLocatorID: block.locatorID,
                targetTrack: .translation,
                targetLanguage: anchor.viewLanguage,
                locatorAliases: aliases
            )
            return !res.isResolved
        }
    }

    private func highlightEntryRow(
        _ ann: ReaderAnnotation,
        percent: Int?,
        canJump: Bool,
        isUnresolved: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Percentage + Style/Status + 6-item Context Menu (`...`)
            HStack(spacing: 8) {
                if let percent {
                    Text(Double(percent) / 100.0, format: .percent.precision(.fractionLength(0)))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                if ann.presentationStyle == .underline {
                    Text("Underline")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }

                if isUnresolved {
                    Label("Unresolved location", systemImage: "exclamationmark.circle")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                        .accessibilityIdentifier("notebook_highlight_unresolved_\(ann.id)")
                }

                Spacer()

                Menu {
                    Button {
                        onJumpToHighlight(ann)
                    } label: {
                        Label("Go to Highlight", systemImage: "arrow.turn.up.right")
                    }
                    .disabled(!canJump)

                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = ann.quotedText
                        #endif
                        showToast(icon: "doc.on.doc", message: String(localized: "Highlight copied"))
                    } label: {
                        Label("Copy Highlight", systemImage: "doc.on.doc")
                    }

                    Button(role: .destructive) {
                        let deleted = ann
                        store.deleteHighlightPersisted(id: ann.id)
                        showToast(
                            icon: "trash",
                            message: String(localized: "Highlight deleted"),
                            undoAction: .restoreAnnotation(deleted)
                        )
                    } label: {
                        Label("Delete Highlight", systemImage: "trash")
                    }

                    Divider()

                    if !ann.noteBody.isEmpty {
                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = ann.noteBody
                            #endif
                            showToast(icon: "doc.on.doc", message: String(localized: "Note copied"))
                        } label: {
                            Label("Copy Note", systemImage: "doc.on.doc")
                        }
                    }

                    Button {
                        editingAnnotation = ann
                    } label: {
                        Label(
                            ann.noteBody.isEmpty ? String(localized: "Add Note") : String(localized: "Edit Note"),
                            systemImage: "pencil"
                        )
                    }

                    if !ann.noteBody.isEmpty {
                        Button(role: .destructive) {
                            let previousNote = ann.noteBody
                            store.updateHighlightNotePersisted(id: ann.id, noteBody: "")
                            showToast(
                                icon: "trash",
                                message: String(localized: "Note deleted"),
                                undoAction: .restoreNote(annotationID: ann.id, previousNote: previousNote)
                            )
                        } label: {
                            Label("Delete Note", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Highlight actions")
            }

            // Vertical Highlight-Colored Bar Quote
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(ann.color.tintColor)
                    .frame(width: 3)

                Button {
                    onJumpToHighlight(ann)
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Text(ann.quotedText)
                            .font(.body)
                            .lineSpacing(3)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)

                        if canJump {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canJump)
            }

            // Inline `| Notes` Row Directly Below
            Button {
                editingAnnotation = ann
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.secondary.opacity(0.65))
                        .frame(width: 2.5, height: 18)

                    Text(ann.noteBody.isEmpty ? String(localized: "Add a note…") : ann.noteBody)
                        .font(.body)
                        .foregroundStyle(ann.noteBody.isEmpty ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func copyAllHighlights() {
        var sections: [String] = []
        if isPresentedAsSheet {
            let trimmedArticleNote = liveItem?.note.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedArticleNote.isEmpty {
                sections.append(String(localized: "Article Note: \(trimmedArticleNote)"))
            }
            for ann in scopedAnnotations {
                sections.append(
                    ann.noteBody.isEmpty
                        ? "> \(ann.quotedText)"
                        : "> \(ann.quotedText)\n\(String(localized: "Note: \(ann.noteBody)"))"
                )
            }
        } else {
            for group in groupedAnnotations {
                var groupLines: [String] = []
                if !group.articleNote.isEmpty {
                    groupLines.append(String(localized: "Article Note: \(group.articleNote)"))
                }
                for ann in group.annotations {
                    groupLines.append(
                        ann.noteBody.isEmpty
                            ? "> \(ann.quotedText)"
                            : "> \(ann.quotedText)\n\(String(localized: "Note: \(ann.noteBody)"))"
                    )
                }
                if !groupLines.isEmpty {
                    sections.append("\(group.articleTitle)\n" + groupLines.joined(separator: "\n\n"))
                }
            }
        }
        let joined = sections.joined(separator: "\n\n")
        guard !joined.isEmpty else { return }
        #if canImport(UIKit)
        UIPasteboard.general.string = joined
        #endif
        showToast(icon: "doc.on.doc", message: String(localized: "Copied to clipboard"))
    }

    private func showToast(
        icon: String,
        message: String,
        undoAction: NotebookToastState.UndoAction? = nil
    ) {
        let next = NotebookToastState(icon: icon, message: message, undoAction: undoAction)
        withAnimation(.snappy) {
            toastState = next
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(undoAction != nil ? 4000 : 2000))
            if toastState == next {
                withAnimation(.snappy) {
                    toastState = nil
                }
            }
        }
    }

    private func performToastUndo(_ action: NotebookToastState.UndoAction) {
        switch action {
        case .restoreAnnotation(let ann):
            store.restoreHighlightPersisted(ann)
        case .restoreNote(let annotationID, let previousNote):
            store.updateHighlightNotePersisted(id: annotationID, noteBody: previousNote)
        case .restoreArticleNote(let itemID, let previousNote):
            store.updateNote(previousNote, for: itemID)
        }
    }
}

private struct ArticleNoteEditSheet: View {
    let articleTitle: String
    let initialNote: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var noteText: String
    @State private var isConfirmingDiscard: Bool = false
    @FocusState private var isNoteFocused: Bool

    init(articleTitle: String, initialNote: String, onSave: @escaping (String) -> Void) {
        self.articleTitle = articleTitle
        self.initialNote = initialNote
        self.onSave = onSave
        self._noteText = State(initialValue: initialNote)
    }

    private var hasUnsavedChanges: Bool {
        noteText.trimmingCharacters(in: .whitespacesAndNewlines)
            != initialNote.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(DesignTokens.Colors.accent.opacity(0.75))
                        .frame(width: 3)

                    Text(articleTitle.isEmpty ? String(localized: "Untitled Article") : articleTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )

                TextField("Write a note about this article…", text: $noteText, axis: .vertical)
                    .font(.body)
                    .lineLimit(6...12)
                    .focused($isNoteFocused)
                    .padding(14)
                    .frame(minHeight: 150, alignment: .topLeading)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )

                if !noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(role: .destructive) {
                        onSave("")
                        dismiss()
                    } label: {
                        Label("Clear Note", systemImage: "trash")
                            .font(.subheadline.weight(.medium))
                            .frame(minHeight: 44)
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Article Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasUnsavedChanges {
                            isConfirmingDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .alert("Discard note changes?", isPresented: $isConfirmingDiscard) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .onAppear {
                isNoteFocused = true
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct NotebookNoteEditSheet: View {
    let annotation: ReaderAnnotation
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var noteText: String
    @State private var isConfirmingDiscard: Bool = false
    @FocusState private var isNoteFocused: Bool

    init(annotation: ReaderAnnotation, onSave: @escaping (String) -> Void) {
        self.annotation = annotation
        self.onSave = onSave
        self._noteText = State(initialValue: annotation.noteBody)
    }

    private var hasUnsavedChanges: Bool {
        noteText.trimmingCharacters(in: .whitespacesAndNewlines)
            != annotation.noteBody.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                // Quoted highlight preview with matching highlight bar
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(annotation.color.tintColor)
                        .frame(width: 3)

                    Text(annotation.quotedText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )

                // Editorial note editor
                TextField("Write a note about this passage…", text: $noteText, axis: .vertical)
                    .font(.body)
                    .lineLimit(6...12)
                    .focused($isNoteFocused)
                    .padding(14)
                    .frame(minHeight: 150, alignment: .topLeading)
                    .background(
                        Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle(annotation.noteBody.isEmpty ? String(localized: "Add Note") : String(localized: "Edit Note"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        if hasUnsavedChanges {
                            isConfirmingDiscard = true
                        } else {
                            dismiss()
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .alert("Discard note changes?", isPresented: $isConfirmingDiscard) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .onAppear {
                isNoteFocused = true
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

#Preview {
    NavigationStack {
        NotebookView(store: ReaderPodAppStore.previewStore())
    }
}

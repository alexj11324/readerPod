import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Matter / Figma `03D · Notebook` screen:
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
            }
        )
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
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
        ArticleNotebookContentView(
            item: item,
            store: store,
            isPresentedAsSheet: true,
            onJumpToHighlight: { ann in
                dismiss()
                onJumpToLocator(ann.locatorID)
            }
        )
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
    }
}

// MARK: - Shared Figma 03D Notebook Body

private struct ArticleNotebookContentView: View {
    let item: LibraryItemViewModel?
    @Bindable var store: ReaderPodAppStore
    let isPresentedAsSheet: Bool
    let onJumpToHighlight: (ReaderAnnotation) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var articleNoteDraft: String = ""
    @FocusState private var isArticleNoteFocused: Bool
    @State private var editingAnnotation: ReaderAnnotation? = nil
    @State private var isConfirmingClearHighlights: Bool = false
    @State private var toastState: NotebookToastState? = nil

    private struct NotebookToastState: Equatable {
        let id = UUID()
        let icon: String
        let message: String
        let undoAction: UndoAction?

        enum UndoAction: Equatable {
            case restoreAnnotation(ReaderAnnotation)
            case restoreNote(annotationID: String, previousNote: String)
        }
    }

    private var liveItem: LibraryItemViewModel? {
        guard let item else { return nil }
        return store.items.first(where: { $0.id == item.id }) ?? item
    }

    private var surfaceBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.11, green: 0.11, blue: 0.12)
            : Color(red: 0.96, green: 0.96, blue: 0.965)
    }

    private struct ArticleHighlightGroup: Identifiable {
        let id: String
        let articleTitle: String
        let sourceDomain: String
        let item: LibraryItemViewModel?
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

        return order.compactMap { key in
            guard let groupAnns = byKey[key], let first = groupAnns.first else { return nil }
            let matchedItem = store.items.first(where: { $0.id == first.itemID || $0.articleID == first.articleID })
            let title = matchedItem?.title ?? (first.articleTitle.isEmpty ? "Untitled Article" : first.articleTitle)
            let domain = matchedItem?.sourceDomain ?? first.sourceDomain
            return ArticleHighlightGroup(
                id: key,
                articleTitle: title,
                sourceDomain: domain,
                item: matchedItem,
                annotations: sortedInDocumentOrder(groupAnns, for: matchedItem)
            )
        }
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
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if isPresentedAsSheet {
                    // Centered Header: Notebook + Article Title Subtitle + Top-Right Circular `...`
                    ZStack {
                        VStack(spacing: 3) {
                            Text("Notebook")
                                .font(.headline.weight(.bold))
                                .foregroundStyle(.primary)

                            if let current = liveItem {
                                Text(current.title)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.horizontal, 54)

                        HStack {
                            Button {
                                dismiss()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 34, height: 34)
                                    .readerPodGlassCircle()
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Close Notebook")

                            Spacer()

                            notebookOptionsMenu
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 18)
                    .padding(.bottom, 16)
                }

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if isPresentedAsSheet {
                            // Top Article-Level Note Field (`| Take a note...`)
                            HStack(alignment: .center, spacing: 10) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Color.secondary.opacity(0.65))
                                    .frame(width: 2.5, height: 20)

                                TextField("Take a note...", text: $articleNoteDraft, axis: .vertical)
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
                                ForEach(Array(scopedAnnotations.enumerated()), id: \.element.id) { index, ann in
                                    highlightEntryRow(
                                        ann,
                                        percent: readingPercent(for: ann, in: liveItem, index: index),
                                        canJump: liveItem != nil
                                    )
                                }
                            }
                        } else if groupedAnnotations.isEmpty {
                            ContentUnavailableView(
                                "No Highlights Yet",
                                systemImage: "highlighter",
                                description: Text("Highlights and notes you capture across your library will appear here.")
                            )
                            .padding(.top, 48)
                        } else {
                            ForEach(groupedAnnotations) { group in
                                VStack(alignment: .leading, spacing: 16) {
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

                                            if !group.sourceDomain.isEmpty {
                                                Text(group.sourceDomain)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                        }

                                        Spacer(minLength: 8)
                                    }

                                    ForEach(Array(group.annotations.enumerated()), id: \.element.id) { index, ann in
                                        highlightEntryRow(
                                            ann,
                                            percent: readingPercent(for: ann, in: group.item, index: index),
                                            canJump: group.item != nil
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
                .scrollDismissesKeyboard(.interactively)
            }

            if let toast = toastState {
                DiscoverDarkToastBar(
                    systemImage: toast.icon,
                    message: toast.message,
                    undoTitle: toast.undoAction != nil ? "Undo" : nil,
                    onUndo: toast.undoAction.map { action in
                        {
                            performToastUndo(action)
                            withAnimation(.snappy) {
                                toastState = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .background(surfaceBackground.ignoresSafeArea())
        .navigationTitle(isPresentedAsSheet ? "" : "Highlights")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") {
                    isArticleNoteFocused = false
                }
                .fontWeight(.semibold)
            }
            if !isPresentedAsSheet {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            copyAllHighlights()
                        } label: {
                            Label("Copy all highlights", systemImage: "doc.on.doc")
                        }
                        .disabled(scopedAnnotations.isEmpty)

                        if !scopedAnnotations.isEmpty {
                            Button(role: .destructive) {
                                isConfirmingClearHighlights = true
                            } label: {
                                Label("Clear all highlights", systemImage: "trash")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("Highlights options")
                }
            }
        }
        .onAppear {
            articleNoteDraft = liveItem?.note ?? ""
        }
        .onChange(of: item?.id) { _, _ in
            articleNoteDraft = liveItem?.note ?? ""
        }
        .onChange(of: articleNoteDraft) { _, newValue in
            if let itemID = liveItem?.id, newValue != liveItem?.note {
                store.updateNote(newValue, for: itemID)
            }
        }
        .confirmationDialog(
            "Clear all highlights?",
            isPresented: $isConfirmingClearHighlights,
            titleVisibility: .visible
        ) {
            Button("Clear All Highlights", role: .destructive) {
                for ann in scopedAnnotations {
                    store.deleteAnnotation(id: ann.id)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                isPresentedAsSheet
                    ? "This removes all \(scopedAnnotations.count) highlights and notes for this article."
                    : "This removes all \(scopedAnnotations.count) highlights and notes across your library."
            )
        }
        .sheet(item: $editingAnnotation) { ann in
            NotebookNoteEditSheet(
                annotation: ann,
                onSave: { updatedNote in
                    store.updateAnnotationNote(id: ann.id, noteBody: updatedNote)
                }
            )
        }
    }

    private var notebookOptionsMenu: some View {
        Menu {
            Button {
                copyAllHighlights()
            } label: {
                Label("Copy all highlights", systemImage: "doc.on.doc")
            }
            .disabled(scopedAnnotations.isEmpty)

            if !scopedAnnotations.isEmpty {
                Button(role: .destructive) {
                    isConfirmingClearHighlights = true
                } label: {
                    Label("Clear all highlights", systemImage: "trash")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption.weight(.bold))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .readerPodGlassCircle()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Notebook options")
    }

    private func highlightEntryRow(_ ann: ReaderAnnotation, percent: Int?, canJump: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Percentage + 6-item Context Menu (`...`)
            HStack {
                if let percent {
                    Text("\(percent)%")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Menu {
                    Button {
                        onJumpToHighlight(ann)
                    } label: {
                        Label("Go to highlight", systemImage: "arrow.turn.up.right")
                    }
                    .disabled(!canJump)

                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = ann.quotedText
                        #endif
                        showToast(icon: "doc.on.doc", message: "Copied highlight")
                    } label: {
                        Label("Copy highlight", systemImage: "doc.on.doc")
                    }

                    Button(role: .destructive) {
                        let deleted = ann
                        store.deleteAnnotation(id: ann.id)
                        showToast(
                            icon: "trash",
                            message: "Highlight deleted",
                            undoAction: .restoreAnnotation(deleted)
                        )
                    } label: {
                        Label("Delete highlight", systemImage: "trash")
                    }

                    Divider()

                    Button {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = ann.noteBody
                        #endif
                        showToast(icon: "doc.on.doc", message: "Copied note")
                    } label: {
                        Label("Copy note", systemImage: "doc.on.doc")
                    }
                    .disabled(ann.noteBody.isEmpty)

                    Button {
                        editingAnnotation = ann
                    } label: {
                        Label("Edit note", systemImage: "pencil")
                    }

                    Button(role: .destructive) {
                        let previousNote = ann.noteBody
                        store.updateAnnotationNote(id: ann.id, noteBody: "")
                        showToast(
                            icon: "trash",
                            message: "Note deleted",
                            undoAction: .restoreNote(annotationID: ann.id, previousNote: previousNote)
                        )
                    } label: {
                        Label("Delete note", systemImage: "trash")
                    }
                    .disabled(ann.noteBody.isEmpty)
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

                    Text(ann.noteBody.isEmpty ? "Notes" : ann.noteBody)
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
        let joined = scopedAnnotations.map { ann in
            ann.noteBody.isEmpty ? "> \(ann.quotedText)" : "> \(ann.quotedText)\nNote: \(ann.noteBody)"
        }.joined(separator: "\n\n")
        #if canImport(UIKit)
        UIPasteboard.general.string = joined
        #endif
        showToast(icon: "doc.on.doc", message: "Copied")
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
            if !store.annotations.contains(where: { $0.id == ann.id }) {
                store.annotations.insert(ann, at: 0)
            }
        case .restoreNote(let annotationID, let previousNote):
            store.updateAnnotationNote(id: annotationID, noteBody: previousNote)
        }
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
                ZStack(alignment: .topLeading) {
                    if noteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Write a note about this passage…")
                            .font(.body)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                            .allowsHitTesting(false)
                    }

                    TextEditor(text: $noteText)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .focused($isNoteFocused)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                }
                .frame(minHeight: 150)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )

                Spacer(minLength: 0)
            }
            .padding(16)
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("Edit Note")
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
            .confirmationDialog("Discard note changes?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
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

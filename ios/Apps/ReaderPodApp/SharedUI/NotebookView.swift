import ReaderPodCore
import SwiftUI

/// Secondary Notebook center (never a 5th primary tab):
/// Displays all highlights and notes across articles with search, color filter,
/// inline note editing/deletion, and one-tap jump back to the exact `locatorID`.
public struct NotebookView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    public let onJumpCompleted: (() -> Void)?

    @State private var searchText: String = ""
    @State private var selectedColor: HighlightColor? = nil
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var editingAnnotation: ReaderAnnotation? = nil

    public init(
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        onJumpCompleted: (() -> Void)? = nil
    ) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onJumpCompleted = onJumpCompleted
    }

    private var filteredAnnotations: [ReaderAnnotation] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return store.annotations.filter { ann in
            if let selectedColor, ann.color != selectedColor {
                return false
            }
            if needle.isEmpty {
                return true
            }
            return ann.quotedText.lowercased().contains(needle)
                || ann.noteBody.lowercased().contains(needle)
                || ann.articleTitle.lowercased().contains(needle)
                || ann.locatorID.lowercased().contains(needle)
        }
    }

    public var body: some View {
        Group {
            if filteredAnnotations.isEmpty {
                ContentUnavailableView {
                    Label("No Highlights or Notes", systemImage: "highlighter")
                } description: {
                    Text(
                        store.annotations.isEmpty
                            ? "Saved highlights and notes from your reading."
                            : "No highlights match your current search or color filter."
                    )
                } actions: {
                    if selectedColor != nil || !searchText.isEmpty {
                        Button("Clear Filter") {
                            selectedColor = nil
                            searchText = ""
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else {
                List {
                    Section {
                        colorFilterRow
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                    }

                    Section("\(filteredAnnotations.count) Annotation\(filteredAnnotations.count == 1 ? "" : "s")") {
                        ForEach(filteredAnnotations) { ann in
                            annotationRow(ann)
                        }
                    }
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("Notebook")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search highlights, notes, or articles")
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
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

    private var colorFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    selectedColor = nil
                } label: {
                    Text("All")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            selectedColor == nil ? Color.accentColor.opacity(0.16) : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                        .foregroundStyle(selectedColor == nil ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)

                ForEach(HighlightColor.allCases) { color in
                    Button {
                        selectedColor = selectedColor == color ? nil : color
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(color.tintColor)
                                .frame(width: 8, height: 8)
                            Text(color.label)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            selectedColor == color ? color.fillColor : Color(.secondarySystemBackground),
                            in: Capsule()
                        )
                        .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func annotationRow(_ ann: ReaderAnnotation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle()
                    .fill(ann.color.tintColor)
                    .frame(width: 9, height: 9)
                Text(ann.articleTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(ann.createdAt, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(ann.color.tintColor)
                    .frame(width: 3)
                Text("“\(ann.quotedText)”")
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !ann.noteBody.isEmpty {
                Text(ann.noteBody)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack {
                Text(humanReadablePassageLabel(for: ann.locatorID))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    jumpToSource(ann)
                } label: {
                    Label("Jump to Passage", systemImage: "arrow.turn.up.right")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                store.deleteAnnotation(id: ann.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }

            Button {
                editingAnnotation = ann
            } label: {
                Label("Edit Note", systemImage: "pencil")
            }
            .tint(.blue)
        }
    }

    private func humanReadablePassageLabel(for locatorID: String) -> String {
        let parts = locatorID.split(separator: "_")
        if parts.count >= 3, let idx = Int(parts[2]) {
            return "Paragraph \(idx + 1)"
        }
        return "Saved passage"
    }

    private func jumpToSource(_ ann: ReaderAnnotation) {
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
}

private struct NotebookNoteEditSheet: View {
    let annotation: ReaderAnnotation
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var noteText: String

    init(annotation: ReaderAnnotation, onSave: @escaping (String) -> Void) {
        self.annotation = annotation
        self.onSave = onSave
        self._noteText = State(initialValue: annotation.noteBody)
    }

    private var passageLabel: String {
        let parts = annotation.locatorID.split(separator: "_")
        if parts.count >= 3, let idx = Int(parts[2]) {
            return "Paragraph \(idx + 1)"
        }
        return "Saved Passage"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(passageLabel) {
                    Text(annotation.quotedText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("Note") {
                    TextEditor(text: $noteText)
                        .frame(minHeight: 120)
                }
            }
            .navigationTitle("Edit Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

#Preview {
    NavigationStack {
        NotebookView(store: ReaderPodAppStore.previewStore())
    }
}

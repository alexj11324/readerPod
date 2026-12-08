import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import SafariServices
import UIKit
#endif

// MARK: - Add Tags Sheet (Figma `03B_tagging_sheet`)

struct AddTagsSheetView: View {
    let existingTags: [String]
    let onCommit: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var inputText: String = ""
    @State private var committedTags: [String]
    @State private var isConfirmingDiscard: Bool = false

    init(existingTags: [String], onCommit: @escaping ([String]) -> Void) {
        self.existingTags = existingTags
        self.onCommit = onCommit
        self._committedTags = State(initialValue: existingTags)
    }

    private var hasUnsavedChanges: Bool {
        Set(committedTags) != Set(existingTags)
            || !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sheetBackground: Color {
        colorScheme == .dark
            ? Color(red: 0.14, green: 0.14, blue: 0.15)
            : Color(red: 0.96, green: 0.96, blue: 0.97)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Button("Cancel") {
                    if hasUnsavedChanges {
                        isConfirmingDiscard = true
                    } else {
                        dismiss()
                    }
                }
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)

                Spacer()

                Text("Add tags")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.primary)

                Spacer()

                Button("Done") {
                    commitPendingInput()
                    onCommit(committedTags)
                    dismiss()
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(minHeight: 44)
            }
            .padding(.top, 14)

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
                            HStack(spacing: 2) {
                                Text(tag)
                                    .font(.subheadline.weight(.medium))
                                Button {
                                    committedTags.removeAll { $0 == tag }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption2.weight(.bold))
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(tag)")
                            }
                            .padding(.leading, 12)
                            .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
            }

            Spacer()
        }
        .padding(.horizontal, 20)
        .background(sheetBackground.ignoresSafeArea())
        .interactiveDismissDisabled(hasUnsavedChanges)
        .confirmationDialog("Discard tag changes?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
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

// MARK: - Shared AI Summary & Entity Cache (Single Source of Truth for Unified Folio Sheet)

@MainActor
final class ArticleAISummaryCache {
    static let shared = ArticleAISummaryCache()

    struct CachedSummary {
        let text: String
        let entities: [String]
        let followUps: [String]
    }

    private var entries: [String: CachedSummary] = [:]

    func get(itemID: String, language: SupportedLanguage) -> CachedSummary? {
        entries["\(itemID)::\(language.rawValue)"]
    }

    func set(_ value: CachedSummary, itemID: String, language: SupportedLanguage) {
        entries["\(itemID)::\(language.rawValue)"] = value
    }
}

// MARK: - Block Highlight & Note Editor Sheet

struct BlockAnnotationEditorSheet: View {
    let item: LibraryItemViewModel
    let block: ContentBlock
    let quotedText: String?
    let existing: ReaderAnnotation?
    let viewLanguage: String
    let onSave: (HighlightColor, String) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var noteText: String
    @State private var isConfirmingDiscard: Bool = false
    @FocusState private var isNoteFocused: Bool

    init(
        item: LibraryItemViewModel,
        block: ContentBlock,
        quotedText: String? = nil,
        existing: ReaderAnnotation?,
        viewLanguage: String,
        onSave: @escaping (HighlightColor, String) -> Void,
        onDelete: @escaping () -> Void
    ) {
        self.item = item
        self.block = block
        self.quotedText = quotedText
        self.existing = existing
        self.viewLanguage = viewLanguage
        self.onSave = onSave
        self.onDelete = onDelete
        self._noteText = State(initialValue: existing?.noteBody ?? "")
    }

    private var previewText: String {
        let custom = quotedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom, !custom.isEmpty { return custom }
        return block.plainText
    }

    private var hasUnsavedChanges: Bool {
        let initialNote = (existing?.noteBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return noteText.trimmingCharacters(in: .whitespacesAndNewlines) != initialNote
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Highlight") {
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(HighlightColor.yellow.tintColor)
                            .frame(width: 3.5)
                        Text(previewText)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(6)
                    }
                    .padding(.vertical, 4)
                }

                Section("Note") {
                    ZStack(alignment: .topLeading) {
                        if noteText.isEmpty {
                            Text("Add a note...")
                                .font(.body)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $noteText)
                            .font(.body)
                            .frame(minHeight: 160)
                            .scrollContentBackground(.hidden)
                            .focused($isNoteFocused)
                    }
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
            .navigationTitle(existing == nil ? "Add Note" : "Edit Note")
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
                        onSave(.yellow, noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .confirmationDialog("Discard changes?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
            .onAppear {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(120))
                    isNoteFocused = true
                }
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .presentationDetents([.large])
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }
}


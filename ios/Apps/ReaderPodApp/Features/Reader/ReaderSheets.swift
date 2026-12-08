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

// MARK: - Summary Sheet (Figma `03E_summary_sheet`)

struct SummarySheetView: View {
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

    private var summaryProse: String? {
        let trimmedSummary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSummary.isEmpty {
            return trimmedSummary
        }
        let proseBlocks = ArticleEditorialMetadata.enrichedBlocks(for: item).filter {
            $0.blockType != "image" && $0.blockType != "video" && $0.blockType != "divider" && $0.blockType != "heading"
                && !$0.plainText.hasPrefix("Queued for extraction")
                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let firstTwo = proseBlocks.prefix(2).map(\.plainText).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return firstTwo.isEmpty ? nil : firstTwo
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
                    // Top-left circular Liquid Glass X button
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 40, height: 40)
                            .readerPodGlassCircle()
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                    .padding(.top, 14)

                    // Summary Heading + Serif Prose + Show more
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Summary")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.primary)

                        if let prose = summaryProse {
                            Text(prose)
                                .font(.system(.body, design: .serif))
                                .lineSpacing(5)
                                .foregroundStyle(.primary)
                                .lineLimit(isExpandedSummary ? nil : 7)

                            if prose.count > 320 {
                                Button(isExpandedSummary ? "Show less" : "Show more") {
                                    withAnimation(.snappy) {
                                        isExpandedSummary.toggle()
                                    }
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(minHeight: 44, alignment: .leading)
                                .buttonStyle(.plain)
                            }
                        } else {
                            Text("Summary unavailable")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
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
                                            .frame(minHeight: 44)
                                            .readerPodGlassCapsule()
                                            .contentShape(Capsule())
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
                                    ForEach(Array(similarCandidates.prefix(3))) { card in
                                        Button {
                                            onOpenSimilar(card)
                                        } label: {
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
                                                        .multilineTextAlignment(.leading)
                                                }
                                                .padding(12)
                                            }
                                            .frame(width: 200, height: 170)
                                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 20)
            }

            // Bottom Liquid Glass "Ask Co-Reader..." Pill
            let cleanQuickPrompt = quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            HStack(spacing: 8) {
                TextField("Ask Co-Reader...", text: $quickPrompt)
                    .font(.body)
                    .submitLabel(.send)
                    .onSubmit {
                        guard !cleanQuickPrompt.isEmpty else { return }
                        onAskQuestion(cleanQuickPrompt)
                    }

                Button {
                    guard !cleanQuickPrompt.isEmpty else { return }
                    onAskQuestion(cleanQuickPrompt)
                } label: {
                    ZStack {
                        Circle()
                            .fill(!cleanQuickPrompt.isEmpty ? Color.primary : Color(.tertiarySystemFill))
                            .frame(width: 32, height: 32)
                        Image(systemName: "arrow.up")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(!cleanQuickPrompt.isEmpty ? Color(.systemBackground) : Color.secondary)
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(cleanQuickPrompt.isEmpty)
                .accessibilityLabel("Send question")
            }
            .padding(.leading, 18)
            .padding(.trailing, 4)
            .padding(.vertical, 4)
            .readerPodGlassCapsule(interactive: true)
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

struct BlockAnnotationEditorSheet: View {
    let item: LibraryItemViewModel
    let block: ContentBlock
    let quotedText: String?
    let existing: ReaderAnnotation?
    let viewLanguage: String
    let onSave: (HighlightColor, String) -> Void
    let onDelete: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedColor: HighlightColor
    @State private var noteText: String
    @State private var isConfirmingDiscard: Bool = false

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
        self._selectedColor = State(initialValue: existing?.color ?? .yellow)
        self._noteText = State(initialValue: existing?.noteBody ?? "")
    }

    private var previewText: String {
        let custom = quotedText?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let custom, !custom.isEmpty { return custom }
        return block.plainText
    }

    private var hasUnsavedChanges: Bool {
        let initialColor = existing?.color ?? .yellow
        let initialNote = (existing?.noteBody ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return selectedColor != initialColor || noteText.trimmingCharacters(in: .whitespacesAndNewlines) != initialNote
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Highlighted Passage") {
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(selectedColor.tintColor)
                            .frame(width: 3.5)
                        Text(previewText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(4)
                    }
                    .padding(.vertical, 2)
                }

                Section("Highlight Color") {
                    HStack(spacing: 8) {
                        ForEach(HighlightColor.allCases) { color in
                            Button {
                                selectedColor = color
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(color.tintColor)
                                        .frame(width: 30, height: 30)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(Color.primary, lineWidth: selectedColor == color ? 2.5 : 0)
                                        )
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(color.label)
                            .accessibilityAddTraits(selectedColor == color ? .isSelected : [])
                        }
                    }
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
                            .frame(minHeight: 110)
                            .scrollContentBackground(.hidden)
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
            .navigationTitle(existing == nil ? "Add Highlight" : "Edit Highlight")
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
                        onSave(selectedColor, noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .confirmationDialog("Discard changes?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .presentationDetents([.medium, .large])
    }
}


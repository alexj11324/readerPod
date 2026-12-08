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

// MARK: - Summary Sheet (Live AI Summary + Apple iOS 26 HIG Compliant Surfaces)

@MainActor
private final class ArticleAISummaryCache {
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

struct SummarySheetView: View {
    let item: LibraryItemViewModel
    let similarCandidates: [DiscoverCardItem]
    @Bindable var store: ReaderPodAppStore
    let onAskQuestion: (String) -> Void
    let onOpenSimilar: (DiscoverCardItem) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isExpandedSummary: Bool = false
    @State private var quickPrompt: String = ""
    @State private var aiSummaryText: String? = nil
    @State private var aiEntities: [String] = []
    @State private var aiFollowUps: [String] = []
    @State private var isGeneratingSummary: Bool = false
    @State private var summaryError: String? = nil

    private var targetLanguage: SupportedLanguage {
        store.languagePreferences.preferredReadLanguage
    }

    private var displayedQuestions: [String] {
        if !aiFollowUps.isEmpty {
            return Array(aiFollowUps.prefix(5))
        }
        return [
            "What are the main takeaways from \"\(item.title)\"?",
            "How does \(item.authorsDisplay) support this central claim?",
            "Which counterarguments or trade-offs are worth considering?",
            "How can a reader apply these principles in daily work?"
        ]
    }

    private var entityChips: [String] {
        Array(aiEntities.prefix(5))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Live AI Summary Section
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Summary")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.primary)

                        if isGeneratingSummary && aiSummaryText == nil {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 10) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Generating AI summary…")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                                VStack(alignment: .leading, spacing: 8) {
                                    RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(height: 14)
                                    RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(height: 14)
                                    RoundedRectangle(cornerRadius: 4).fill(Color(.tertiarySystemFill)).frame(width: 220, height: 14)
                                }
                                .redacted(reason: .placeholder)
                            }
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else if let prose = aiSummaryText, !prose.isEmpty {
                            formattedSummaryView(prose)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        } else if let summaryError {
                            VStack(alignment: .leading, spacing: 10) {
                                Label(summaryError, systemImage: "exclamationmark.triangle")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Button("Try Again") {
                                    Task { await generateLiveSummary(force: true) }
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBlue))
                                .frame(minHeight: 44, alignment: .leading)
                                .buttonStyle(.plain)
                            }
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        }
                    }

                    // Related questions + Solid HIG Content-Layer Entity Chips (Zero Liquid Glass in content!)
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Related questions")
                            .font(.title3.weight(.bold))
                            .foregroundStyle(.primary)

                        if !entityChips.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(entityChips, id: \.self) { chip in
                                        Button {
                                            onAskQuestion("Tell me more about \"\(chip)\" in the context of this article.")
                                        } label: {
                                            Text(chip)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .padding(.horizontal, 14)
                                                .frame(minHeight: 44)
                                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                                                .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 1))
                                                .contentShape(Capsule())
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(displayedQuestions.enumerated()), id: \.offset) { idx, question in
                                Button {
                                    onAskQuestion(question)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(question)
                                            .font(.subheadline)
                                            .foregroundStyle(.primary)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Image(systemName: "arrow.up.right")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(.tertiary)
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 14)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if idx < displayedQuestions.count - 1 {
                                    Divider()
                                        .padding(.horizontal, 16)
                                }
                            }
                        }
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 20)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await generateLiveSummary(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isGeneratingSummary || store.isOfflineMode)
                    .accessibilityLabel("Regenerate summary")
                }
            }
            .safeAreaInset(edge: .bottom) {
                let cleanQuickPrompt = quickPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                HStack(spacing: 8) {
                    TextField("Ask Folio...", text: $quickPrompt)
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
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: Capsule()
                )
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
                            lineWidth: 1.5
                        )
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }
        .task(id: "\(item.id)::\(targetLanguage.rawValue)") {
            await generateLiveSummary(force: false)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }

    @ViewBuilder
    private func formattedSummaryView(_ markdown: String) -> some View {
        let lines = markdown
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                if let bulletBody = stripBulletPrefix(from: line) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.body.weight(.bold))
                            .foregroundStyle(.secondary)
                        formattedSummaryText(bulletBody)
                            .font(.body)
                            .lineSpacing(4)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    formattedSummaryText(line)
                        .font(.body)
                        .lineSpacing(5)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func stripBulletPrefix(from line: String) -> String? {
        if let match = line.firstMatch(of: /^(?:[-*•]\s+|\d+[\.\)]\s+)(.+)$/) {
            return String(match.output.1).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private func formattedSummaryText(_ markdown: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: markdown,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(markdown)
    }

    @MainActor
    private func generateLiveSummary(force: Bool) async {
        if !force, let cached = ArticleAISummaryCache.shared.get(itemID: item.id, language: targetLanguage) {
            aiSummaryText = cached.text
            aiEntities = cached.entities
            aiFollowUps = cached.followUps
            summaryError = nil
            return
        }
        if store.isOfflineMode {
            summaryError = "Connect to the internet to generate an AI summary."
            return
        }

        isGeneratingSummary = true
        summaryError = nil
        let prompt = """
        Summarize this article clearly and concisely in 1 short overview paragraph followed by 3 to 5 concise bullet points of the most important takeaways.
        Then add a heading "### Key Entities" followed by 3 to 5 key people, events, organizations, or concepts mentioned in the article (one short phrase per line starting with "- ", do NOT list the website domain or author name unless they are the subject).
        Then add a heading "### Related Questions" followed by 3 short, specific follow-up questions about this article (one per line starting with "- ").
        Respond in \(targetLanguage.humanName). Do not add preamble.
        """
        let result = await CoReaderLiveClient.sendPrompt(
            prompt: prompt,
            item: item,
            selectedBlock: nil,
            allowExternalContext: false,
            responseLanguage: targetLanguage,
            existingThreadID: nil,
            history: []
        )
        isGeneratingSummary = false
        switch result {
        case .success(let live):
            let raw = live.message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                let parsed = parseSummaryEntitiesAndQuestions(from: raw)
                aiSummaryText = parsed.summary
                aiEntities = parsed.entities
                aiFollowUps = parsed.questions
                ArticleAISummaryCache.shared.set(
                    .init(text: parsed.summary, entities: parsed.entities, followUps: parsed.questions),
                    itemID: item.id,
                    language: targetLanguage
                )
            } else {
                summaryError = "Could not generate summary right now."
            }
        case .failure(let error):
            if error != .cancelled {
                summaryError = error.userFacingMessage
            }
        }
    }

    private func parseSummaryEntitiesAndQuestions(from raw: String) -> (summary: String, entities: [String], questions: [String]) {
        let entitiesMarker = "### Key Entities"
        let questionsMarker = "### Related Questions"

        let summaryEnd = raw.range(of: entitiesMarker, options: [.caseInsensitive])?.lowerBound
            ?? raw.range(of: questionsMarker, options: [.caseInsensitive])?.lowerBound
            ?? raw.endIndex
        let summaryPart = String(raw[..<summaryEnd]).trimmingCharacters(in: .whitespacesAndNewlines)

        func parseBulletLines(_ slice: String, minLength: Int, limit: Int) -> [String] {
            Array(
                slice
                    .components(separatedBy: .newlines)
                    .map { line in
                        line.trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: #"^(?:[-*•]\s+|\d+[\.\)]\s+)"#, with: "", options: .regularExpression)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    .filter { $0.count >= minLength && !$0.hasPrefix("#") }
                    .prefix(limit)
            )
        }

        var entities: [String] = []
        if let eRange = raw.range(of: entitiesMarker, options: [.caseInsensitive]) {
            let eEnd = raw.range(of: questionsMarker, options: [.caseInsensitive], range: eRange.upperBound..<raw.endIndex)?.lowerBound ?? raw.endIndex
            entities = parseBulletLines(String(raw[eRange.upperBound..<eEnd]), minLength: 2, limit: 5)
        }

        var questions: [String] = []
        if let qRange = raw.range(of: questionsMarker, options: [.caseInsensitive]) {
            questions = parseBulletLines(String(raw[qRange.upperBound...]), minLength: 8, limit: 4)
        }

        return (summaryPart.isEmpty ? raw : summaryPart, entities, questions)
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


import OSLog
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import SafariServices
import UIKit
#endif

// MARK: - Add Tags Sheet (Figma `03B_tagging_sheet`)

struct AddTagsSheetView: View {
    let itemTitle: String
    let existingTags: [String]
    let suggestedTags: [String]
    let onSave: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var inputText: String = ""
    @State private var committedTags: [String]
    @State private var isConfirmingDiscard: Bool = false

    init(
        itemTitle: String = "",
        existingTags: [String],
        suggestedTags: [String] = [],
        onSave: @escaping ([String]) -> Void
    ) {
        let normalizedExisting = Self.normalizeList(existingTags)
        self.itemTitle = itemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.existingTags = normalizedExisting
        self.suggestedTags = Self.normalizeList(suggestedTags)
        self.onSave = onSave
        self._committedTags = State(initialValue: normalizedExisting)
    }

    private var hasUnsavedChanges: Bool {
        committedTags != existingTags
            || !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasPendingInput: Bool {
        !Self.parseInput(inputText).isEmpty
    }

    private var availableSuggestedTags: [String] {
        let existingSet = Set(committedTags)
        return suggestedTags.filter { !existingSet.contains($0) }
    }

    private var sheetBackground: Color {
        DesignTokens.Colors.canvas(for: colorScheme)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                if !itemTitle.isEmpty {
                    Text(itemTitle)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(2)
                }

                tagInputField

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                        if !committedTags.isEmpty {
                            currentTagsSection
                        }

                        if !availableSuggestedTags.isEmpty {
                            suggestedTagsSection
                        }
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.xl)
            .padding(.top, DesignTokens.Spacing.sm)
            .padding(.bottom, DesignTokens.Spacing.lg)
            .background(sheetBackground.ignoresSafeArea())
            .navigationTitle("Tags")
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
                    .accessibilityIdentifier("add_tags_cancel_button")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitPendingInput()
                        onSave(committedTags)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("add_tags_save_button")
                }
            }
            .accessibilityIdentifier("add_tags_sheet")
            .alert("Discard tag changes?", isPresented: $isConfirmingDiscard) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(hasUnsavedChanges)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(sheetBackground)
    }

    private var tagInputField: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            TextField("Add tags, separated by commas", text: $inputText)
                .font(DesignTokens.Typography.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .accessibilityIdentifier("add_tags_input_field")
                .onChange(of: inputText) { _, newValue in
                    if newValue.contains(",") {
                        commitPendingInput()
                    }
                }
                .onSubmit {
                    commitPendingInput()
                }

            if hasPendingInput {
                Button {
                    commitPendingInput()
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(DesignTokens.Typography.cardTitle)
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add tag")
            }
        }
        .padding(.leading, DesignTokens.Spacing.md)
        .padding(.trailing, hasPendingInput ? DesignTokens.Spacing.xs : DesignTokens.Spacing.md)
        .frame(minHeight: 44)
        .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.md)
    }

    private var currentTagsSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("Current Tags")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.textSecondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ForEach(committedTags, id: \.self) { tag in
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Text(verbatim: "#\(tag)")
                                .font(DesignTokens.Typography.subheadlineMedium)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)

                            Button {
                                committedTags.removeAll { $0 == tag }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(DesignTokens.Typography.badge)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(tag)")
                        }
                        .padding(.leading, DesignTokens.Spacing.md)
                        .readerPodGroupedCapsule()
                    }
                }
            }
        }
    }

    private var suggestedTagsSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text("Suggested")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.textSecondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    ForEach(availableSuggestedTags, id: \.self) { tag in
                        Button {
                            addTag(tag)
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                Image(systemName: "plus")
                                    .font(DesignTokens.Typography.badge)
                                    .foregroundStyle(DesignTokens.Colors.accent)
                                Text(verbatim: "#\(tag)")
                                    .font(DesignTokens.Typography.subheadlineMedium)
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .frame(minHeight: 44)
                            .readerPodGroupedCapsule()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add suggested tag \(tag)")
                    }
                }
            }
        }
    }

    private func addTag(_ raw: String) {
        let normalized = Self.normalizeTag(raw)
        guard !normalized.isEmpty, !committedTags.contains(normalized) else { return }
        committedTags.append(normalized)
    }

    private func commitPendingInput() {
        for part in Self.parseInput(inputText) where !committedTags.contains(part) {
            committedTags.append(part)
        }
        inputText = ""
    }

    private static func parseInput(_ raw: String) -> [String] {
        normalizeList(raw.split(separator: ",").map(String.init))
    }

    private static func normalizeTag(_ raw: String) -> String {
        var clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("#") {
            clean.removeFirst()
        }
        return clean.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func normalizeList(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        return tags
            .map(normalizeTag)
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: - Shared AI Summary & Entity Cache (Single Source of Truth for Unified Folio Sheet)

@MainActor
final class ArticleAISummaryCache {
    static let shared = ArticleAISummaryCache()

    struct CachedSummary: Codable, Sendable {
        let text: String
        let updatedAt: Date

        init(text: String, updatedAt: Date = Date()) {
            self.text = text
            self.updatedAt = updatedAt
        }
    }

    private static let maxEntries = 200
    nonisolated private static let logger = Logger(subsystem: "app.readerpod.ios", category: "FolioSummaryCache")

    private let diskQueue = DispatchQueue(label: "app.readerpod.folioSummaryCache.disk", qos: .utility)
    private let cacheFileURL: URL
    private var entries: [String: CachedSummary] = [:]

    private init() {
        let cachesDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let cacheFolder = cachesDirectory.appendingPathComponent("ReaderPod", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        } catch {
            Self.logger.error("Failed to create Folio summary cache directory: \(error.localizedDescription, privacy: .public)")
        }
        try? FileManager.default.removeItem(at: cacheFolder.appendingPathComponent("folio_summaries_v2.json", isDirectory: false))
        cacheFileURL = cacheFolder.appendingPathComponent("folio_summaries_v3.json", isDirectory: false)
        entries = Self.loadFromDisk(at: cacheFileURL)
    }

    static func cacheKey(for item: LibraryItemViewModel, language: SupportedLanguage) -> String {
        cacheKey(
            canonicalURL: item.canonicalURL,
            articleID: item.articleID,
            itemID: item.id,
            language: language
        )
    }

    static func cacheKey(
        canonicalURL: String,
        articleID: String,
        itemID: String,
        language: SupportedLanguage
    ) -> String {
        let identity = normalizedArticleIdentity(
            canonicalURL: canonicalURL,
            articleID: articleID,
            itemID: itemID
        )
        return "\(identity)::\(language.rawValue)"
    }

    func get(for item: LibraryItemViewModel, language: SupportedLanguage) -> CachedSummary? {
        entries[Self.cacheKey(for: item, language: language)]
    }

    func set(_ value: CachedSummary, for item: LibraryItemViewModel, language: SupportedLanguage) {
        let key = Self.cacheKey(for: item, language: language)
        entries[key] = value
        pruneIfNeeded()
        persistToDisk()
    }

    func rekeySummary(from previous: LibraryItemViewModel, to reconciled: LibraryItemViewModel) {
        var didChange = false
        for language in SupportedLanguage.allCases {
            let oldKey = Self.cacheKey(for: previous, language: language)
            let newKey = Self.cacheKey(for: reconciled, language: language)
            guard oldKey != newKey,
                  let existing = entries[oldKey],
                  entries[newKey] == nil else { continue }
            entries[newKey] = existing
            didChange = true
        }
        if didChange {
            pruneIfNeeded()
            persistToDisk()
        }
    }

    func clearAll() {
        entries.removeAll()
        let targetURL = cacheFileURL
        diskQueue.async {
            try? FileManager.default.removeItem(at: targetURL)
        }
    }

    private static func normalizedArticleIdentity(
        canonicalURL: String,
        articleID: String,
        itemID: String
    ) -> String {
        let trimmedURL = canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            if var components = URLComponents(string: trimmedURL), let host = components.host, !host.isEmpty {
                components.scheme = components.scheme?.lowercased()
                components.host = host.lowercased()
                components.fragment = nil
                if components.path.count > 1 && components.path.hasSuffix("/") {
                    components.path.removeLast()
                }
                if let normalized = components.string, !normalized.isEmpty {
                    return "url:\(normalized)"
                }
            }
            return "url:\(trimmedURL)"
        }
        let trimmedArticleID = articleID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedArticleID.isEmpty {
            return "article:\(trimmedArticleID)"
        }
        return "item:\(itemID)"
    }

    private func pruneIfNeeded() {
        guard entries.count > Self.maxEntries else { return }
        let sortedKeys = entries
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .prefix(Self.maxEntries)
            .map(\.key)
        let retained = Set(sortedKeys)
        entries = entries.filter { retained.contains($0.key) }
    }

    private static func loadFromDisk(at fileURL: URL) -> [String: CachedSummary] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return [:]
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode([String: CachedSummary].self, from: data)
        } catch {
            logger.error("Failed to load Folio summary cache: \(error.localizedDescription, privacy: .public)")
            return [:]
        }
    }

    private func persistToDisk() {
        let snapshot = entries
        let targetURL = cacheFileURL
        diskQueue.async {
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: targetURL, options: .atomic)
            } catch {
                Self.logger.error("Failed to persist Folio summary cache: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

// MARK: - Highlight Color Preference (Scalar UserDefaults)

enum HighlightColorPreference {
    private static let storageKey = "readerpod.reader.lastHighlightColor"

    static var lastSelected: HighlightColor {
        get {
            guard let raw = UserDefaults.standard.string(forKey: storageKey),
                  let color = HighlightColor(rawValue: raw) else {
                return .yellow
            }
            return color
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: storageKey)
        }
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

    private let initialColor: HighlightColor
    @Environment(\.dismiss) private var dismiss
    @State private var selectedColor: HighlightColor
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
        let resolvedColor = existing?.color ?? HighlightColorPreference.lastSelected
        self.initialColor = resolvedColor
        self._selectedColor = State(initialValue: resolvedColor)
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
            || selectedColor != initialColor
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Highlight") {
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(selectedColor.tintColor)
                            .frame(width: 3.5)
                        Text(previewText)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(6)
                    }
                    .padding(.vertical, 4)

                    highlightColorSwatchRow
                }

                Section("Note") {
                    TextField("Add a note...", text: $noteText, axis: .vertical)
                        .font(.body)
                        .lineLimit(6...14)
                        .focused($isNoteFocused)
                }

                if existing != nil {
                    Section {
                        Button("Remove Highlight & Note", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                        .foregroundStyle(DesignTokens.Colors.destructive)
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
                        HighlightColorPreference.lastSelected = selectedColor
                        onSave(selectedColor, noteText.trimmingCharacters(in: .whitespacesAndNewlines))
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .alert("Discard changes?", isPresented: $isConfirmingDiscard) {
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

    private var highlightColorSwatchRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text("Color")
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textSecondary)

            Spacer(minLength: DesignTokens.Spacing.sm)

            HStack(spacing: DesignTokens.Spacing.xs) {
                ForEach(HighlightColor.allCases) { color in
                    let isSelected = selectedColor == color
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            selectedColor = color
                        }
                        HighlightColorPreference.lastSelected = color
                    } label: {
                        ZStack {
                            Circle()
                                .fill(color.tintColor)
                                .frame(width: 26, height: 26)
                                .overlay(
                                    Circle()
                                        .strokeBorder(
                                            isSelected ? DesignTokens.Colors.textPrimary : Color.primary.opacity(0.18),
                                            lineWidth: isSelected ? 2 : 0.75
                                        )
                                )
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(DesignTokens.Typography.badge)
                                    .foregroundStyle(color == .yellow ? Color.black : Color.white)
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(color.label) highlight")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("annotation_color_\(color.rawValue)")
                }
            }
        }
    }
}


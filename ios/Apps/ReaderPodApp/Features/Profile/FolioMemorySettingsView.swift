import ReaderPodCore
import SwiftUI

struct FolioMemorySettingsView: View {
    private enum EditorMode: String, CaseIterable, Identifiable {
        case cards
        case markdown

        var id: String { rawValue }
    }

    private struct ActiveAlert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let requiresSignIn: Bool
    }

    var store: ReaderPodAppStore?
    var showsCloseButton: Bool = false

    @Environment(\.dismiss) private var dismiss

    @State private var editorMode: EditorMode = .cards
    @State private var autoInjectEnabled: Bool = true
    @State private var markdownDraft: String = FolioMemoryDocumentCodec.starterMarkdown
    @State private var sectionsDraft: [FolioMemorySection] = FolioMemoryDocumentCodec.parseSections(
        from: FolioMemoryDocumentCodec.starterMarkdown
    )
    @State private var savedMarkdown: String = FolioMemoryDocumentCodec.starterMarkdown
    @State private var savedAutoInjectEnabled: Bool = true
    @State private var lastUpdatedAt: String?
    @State private var maxBytes: Int = FolioMemoryDocumentCodec.maxUTF8Bytes

    @State private var isLoading: Bool = false
    @State private var isSaving: Bool = false
    @State private var isDistilling: Bool = false
    @State private var didJustSave: Bool = false
    @State private var requiresSignIn: Bool = false
    @State private var hasLoadedDocument: Bool = false
    @State private var loadErrorMessage: String?
    @State private var loadErrorCategory: AppNetworkErrorCategory?
    @State private var refreshNoticeCategory: AppNetworkErrorCategory?

    @State private var isPresentingAddSheet: Bool = false
    @State private var addTargetSectionHeading: String = FolioMemoryDocumentCodec.defaultSectionHeadings[0]
    @State private var newItemText: String = ""

    @State private var distillProposal: FolioMemoryDistillResponseDTO?
    @State private var isApplyingProposal: Bool = false
    @State private var activeAlert: ActiveAlert?
    @State private var selectedSourceArticle: LibraryItemViewModel?

    private var currentMarkdownForSave: String {
        editorMode == .cards
            ? FolioMemoryDocumentCodec.serialize(sections: sectionsDraft)
            : markdownDraft
    }

    private var currentByteCount: Int {
        FolioMemoryDocumentCodec.utf8ByteCount(of: currentMarkdownForSave)
    }

    private var isOverByteLimit: Bool {
        currentByteCount > maxBytes
    }

    private var hasUnsavedChanges: Bool {
        currentMarkdownForSave != savedMarkdown || autoInjectEnabled != savedAutoInjectEnabled
    }

    private var isEditorAvailable: Bool {
        !requiresSignIn && (hasLoadedDocument || hasUnsavedChanges || loadErrorMessage == nil)
    }

    private var canSave: Bool {
        !isLoading && isEditorAvailable && !isSaving && !isOverByteLimit && hasUnsavedChanges
    }

    private var formattedByteUsage: String {
        let used = Int64(currentByteCount).formatted(.byteCount(style: .file))
        let cap = Int64(maxBytes).formatted(.byteCount(style: .file))
        return "\(used) / \(cap)"
    }

    private var availableSectionHeadings: [String] {
        var seen: Set<String> = []
        var headings: [String] = []
        for heading in FolioMemoryDocumentCodec.defaultSectionHeadings + sectionsDraft.map(\.heading) {
            let key = heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty && seen.insert(key).inserted {
                headings.append(heading)
            }
        }
        return headings
    }

    var body: some View {
        List {
            if isLoading && !hasLoadedDocument && lastUpdatedAt == nil && !hasUnsavedChanges {
                Section {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Text("Loading Folio Memory…")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                }
            } else if requiresSignIn && !hasUnsavedChanges {
                Section {
                    ContentUnavailableView {
                        Label("Sign In Required", systemImage: "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text("Sign in to your ReaderPod account to personalize Folio with your private Folio Memory.")
                    } actions: {
                        Button {
                            NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                        } label: {
                            primaryActionPill("Sign In")
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.folioMemory.signInButton")
                    }
                    .listRowBackground(Color.clear)
                }
            } else if let loadErrorMessage, !hasLoadedDocument && !hasUnsavedChanges {
                let presentation = loadErrorCategory?.presentation(context: .folioMemory)
                Section {
                    ContentUnavailableView {
                        Label(
                            presentation?.title ?? String(localized: "Couldn't Load Folio Memory"),
                            systemImage: presentation?.systemImage ?? "exclamationmark.icloud"
                        )
                    } description: {
                        Text(loadErrorMessage)
                    } actions: {
                        Button {
                            Task { await loadMemory() }
                        } label: {
                            primaryActionPill("Try Again")
                        }
                        .buttonStyle(.plain)
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                if let noticeCategory = refreshNoticeCategory, noticeCategory.shouldPresentToUser {
                    let notice = noticeCategory.presentation(context: .folioMemory)
                    Section {
                        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: notice.systemImage)
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .accessibilityHidden(true)

                            Text(notice.message)
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: DesignTokens.Spacing.xs)

                            Button("Retry") {
                                Task { await loadMemory() }
                            }
                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                            .frame(minHeight: 44)
                        }
                        .accessibilityIdentifier("settings.folioMemory.refreshNotice")
                    }
                }

                personalizationToggleSection
                modeSwitcherSection

                if editorMode == .cards {
                    cardsSections
                } else {
                    markdownEditorSection
                }

                distillSection
                saveActionSection
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Folio Memory")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .topBarLeading) {
                    SheetCloseButton(accessibilityLabel: String(localized: "Close")) {
                        dismiss()
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if isEditorAvailable {
                    Button {
                        Task { await saveMemory() }
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else if didJustSave && !hasUnsavedChanges {
                            Label("Saved", systemImage: "checkmark")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        } else {
                            Text("Save")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        }
                    }
                    .disabled(!canSave)
                    .accessibilityIdentifier("settings.folioMemory.toolbarSave")
                }
            }
        }
        .task { await loadMemory() }
        .refreshable { await loadMemory() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.authDidChange"))) { _ in
            Task { await loadMemory() }
        }
        .onChange(of: editorMode) { oldMode, newMode in
            guard oldMode != newMode else { return }
            if newMode == .markdown {
                markdownDraft = FolioMemoryDocumentCodec.serialize(sections: sectionsDraft)
            } else {
                sectionsDraft = FolioMemoryDocumentCodec.ensureStarterSections(
                    in: FolioMemoryDocumentCodec.parseSections(from: markdownDraft)
                )
            }
        }
        .sheet(isPresented: $isPresentingAddSheet) {
            addItemSheet
        }
        .sheet(item: Binding(
            get: { distillProposal.map(DistillProposalPresentation.init) },
            set: { if $0 == nil { distillProposal = nil } }
        )) { presentation in
            distillReviewSheet(presentation.proposal)
        }
        .navigationDestination(item: $selectedSourceArticle) { article in
            if let store {
                if article.isTranscriptItem {
                    TranscriptReaderView(item: article, store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                } else {
                    ArticleReaderView(item: article, store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
            }
        }
        .alert(
            activeAlert?.title ?? "",
            isPresented: Binding(get: { activeAlert != nil }, set: { if !$0 { activeAlert = nil } }),
            presenting: activeAlert
        ) { alert in
            if alert.requiresSignIn {
                Button("Sign In") {
                    activeAlert = nil
                    NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                }
                Button("Cancel", role: .cancel) { activeAlert = nil }
            } else {
                Button("OK", role: .cancel) { activeAlert = nil }
            }
        } message: { alert in
            Text(alert.message)
        }
    }

    // MARK: - Sections

    private var personalizationToggleSection: some View {
        Section {
            Toggle(isOn: $autoInjectEnabled) {
                SettingsIconLabel(
                    icon: "brain.head.profile",
                    title: "Personalize with Folio Memory"
                )
            }
            .accessibilityIdentifier("settings.folioMemory.autoInjectToggle")
        } footer: {
            Text("Folio uses your private memory notes as background context to tailor depth and framing. Your memory is stored privately and never shared.")
        }
    }

    private var modeSwitcherSection: some View {
        Section {
            Picker("View Mode", selection: $editorMode) {
                Text("Cards").tag(EditorMode.cards)
                Text("Markdown").tag(EditorMode.markdown)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            .accessibilityIdentifier("settings.folioMemory.modePicker")
        }
    }

    @ViewBuilder
    private var cardsSections: some View {
        let displaySections = FolioMemoryDocumentCodec.ensureStarterSections(in: sectionsDraft)
        ForEach(displaySections) { section in
            Section {
                if section.entries.isEmpty {
                    Text("No entries yet")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } else {
                    ForEach(Array(section.entries.enumerated()), id: \.offset) { itemIndex, entry in
                        memoryEntryRow(entry)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Delete", systemImage: "trash", role: .destructive) {
                                    removeItem(at: itemIndex, from: section.heading)
                                }
                            }
                    }
                }

                Button {
                    addTargetSectionHeading = section.heading
                    newItemText = ""
                    isPresentingAddSheet = true
                } label: {
                    Label("Add Item", systemImage: "plus.circle")
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
                .accessibilityIdentifier("settings.folioMemory.add.\(section.id)")
            } header: {
                Text(localizedHeading(for: section.heading))
            }
        }
    }

    @ViewBuilder
    private func memoryEntryRow(_ entry: FolioMemoryEntry) -> some View {
        let matchedArticle = resolvedSourceArticle(for: entry.sourceItemID)
        let provenance = provenanceSummary(
            sourceTitle: entry.sourceTitle,
            recordedAt: entry.recordedAt,
            fallbackTitle: matchedArticle?.title
        )

        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(entry.text)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if let provenance {
                if let matchedArticle {
                    Button {
                        selectedSourceArticle = matchedArticle
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.xs) {
                            Image(systemName: "book.closed")
                                .font(DesignTokens.Typography.caption)
                                .accessibilityHidden(true)
                            Text(verbatim: provenance)
                                .font(DesignTokens.Typography.caption)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Image(systemName: "chevron.right")
                                .font(DesignTokens.Typography.badge)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(DesignTokens.Colors.elevatedSurface, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Open source article \(matchedArticle.title)"))
                    .accessibilityIdentifier("settings.folioMemory.sourcePill.\(matchedArticle.id)")
                } else {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: "book.closed")
                            .font(DesignTokens.Typography.caption)
                            .accessibilityHidden(true)
                        Text(verbatim: provenance)
                            .font(DesignTokens.Typography.caption)
                            .lineLimit(2)
                    }
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func resolvedSourceArticle(for sourceItemID: String?) -> LibraryItemViewModel? {
        guard let rawID = sourceItemID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty,
              let items = store?.items else {
            return nil
        }
        return items.first { item in
            item.id.caseInsensitiveCompare(rawID) == .orderedSame
                || item.articleID.caseInsensitiveCompare(rawID) == .orderedSame
        }
    }

    private func provenanceSummary(
        sourceTitle: String?,
        recordedAt: String?,
        fallbackTitle: String?
    ) -> String? {
        let titleCandidate = sourceTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = (titleCandidate?.isEmpty == false)
            ? titleCandidate
            : fallbackTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dateCandidate = recordedAt?.trimmingCharacters(in: .whitespacesAndNewlines)

        var parts: [String] = []
        if let resolvedTitle, !resolvedTitle.isEmpty {
            parts.append(resolvedTitle)
        }
        if let dateCandidate, !dateCandidate.isEmpty {
            parts.append(dateCandidate)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var markdownEditorSection: some View {
        Section {
            TextEditor(text: $markdownDraft)
                .font(DesignTokens.Typography.footnote.monospaced())
                .frame(minHeight: 260)
                .textInputAutocapitalization(.sentences)
                .accessibilityLabel("Folio Memory Markdown Editor")
                .accessibilityIdentifier("settings.folioMemory.markdownEditor")
        } header: {
            Text("Markdown")
        } footer: {
            HStack {
                Text("Plain UTF-8 Markdown synced to your private cloud memory.")
                Spacer(minLength: DesignTokens.Spacing.sm)
                Text(verbatim: formattedByteUsage)
                    .font(DesignTokens.Typography.caption.monospacedDigit())
                    .foregroundStyle(isOverByteLimit ? DesignTokens.Colors.warning : DesignTokens.Colors.textSecondary)
            }
        }
    }

    private var distillSection: some View {
        Section {
            Button {
                Task { await suggestFromHighlights() }
            } label: {
                SettingsActionRow(
                    icon: "lightbulb",
                    title: isDistilling
                        ? "Analyzing Highlights…"
                        : "Suggest from Highlights",
                    subtitle: String(localized: "Review proposed additions before saving"),
                    isLoading: isDistilling
                )
            }
            .disabled(isDistilling || isSaving)
            .accessibilityIdentifier("settings.folioMemory.distillButton")
        } footer: {
            Text("Folio analyzes your recent highlights to suggest new memory bullets. Nothing is overwritten until you approve.")
        }
    }

    @ViewBuilder
    private var saveActionSection: some View {
        if hasUnsavedChanges || didJustSave {
            Section {
                Button {
                    Task { await saveMemory() }
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isSaving {
                            ProgressView()
                                .tint(DesignTokens.Colors.systemBackground)
                                .controlSize(.small)
                        } else if didJustSave && !hasUnsavedChanges {
                            Image(systemName: "checkmark")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        }
                        Text(saveButtonTitle)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                    }
                    .foregroundStyle(DesignTokens.Colors.systemBackground)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(
                        DesignTokens.Colors.textPrimary.opacity(canSave || (didJustSave && !hasUnsavedChanges) ? 1.0 : 0.35),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!canSave)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .accessibilityIdentifier("settings.folioMemory.saveButton")
            } footer: {
                if isOverByteLimit {
                    Text("Memory exceeds the 16 KB limit (\(formattedByteUsage)). Shorten your entries before saving.")
                }
            }
        }
    }

    private var saveButtonTitle: String {
        if isSaving {
            return String(localized: "Saving Memory…")
        }
        if didJustSave && !hasUnsavedChanges {
            return String(localized: "Memory Saved")
        }
        return String(localized: "Save Memory")
    }

    // MARK: - Sheets

    private var addItemSheet: some View {
        NavigationStack {
            List {
                Section("Section") {
                    Picker("Section", selection: $addTargetSectionHeading) {
                        ForEach(availableSectionHeadings, id: \.self) { heading in
                            Text(localizedHeading(for: heading)).tag(heading)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section {
                    TextField("e.g. Prefer concise architectural tradeoffs", text: $newItemText, axis: .vertical)
                        .font(DesignTokens.Typography.body)
                        .lineLimit(1...4)
                        .accessibilityIdentifier("settings.folioMemory.addItemField")
                } header: {
                    Text("Memory Entry")
                } footer: {
                    Text("Keep entries concise and durable so Folio can apply them across future articles.")
                }

                Section {
                    Button {
                        commitNewItem()
                    } label: {
                        Text("Add to Memory")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(
                                DesignTokens.Colors.textPrimary.opacity(
                                    newItemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.35 : 1.0
                                ),
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(newItemText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .accessibilityIdentifier("settings.folioMemory.confirmAddButton")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Add Memory Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton(accessibilityLabel: String(localized: "Cancel")) {
                        isPresentingAddSheet = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private struct DistillProposalPresentation: Identifiable {
        let id = UUID()
        let proposal: FolioMemoryDistillResponseDTO
    }

    private func distillReviewSheet(_ proposal: FolioMemoryDistillResponseDTO) -> some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Array(proposal.effectiveProposals.enumerated()), id: \.offset) { _, item in
                        distillProposalRow(item)
                    }
                } header: {
                    Text("Suggested Changes")
                } footer: {
                    Text("Review these changes before updating your Folio Memory.")
                }

                Section {
                    DisclosureGroup("Preview Updated Markdown") {
                        Text(verbatim: proposal.proposedMarkdown)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .textSelection(.enabled)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                    }
                }

                Section {
                    Button {
                        Task { await approveAndSaveProposal(proposal) }
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isApplyingProposal {
                                ProgressView()
                                    .tint(DesignTokens.Colors.systemBackground)
                                    .controlSize(.small)
                            }
                            Text(isApplyingProposal ? String(localized: "Saving…") : String(localized: "Approve & Save"))
                                .font(DesignTokens.Typography.subheadlineSemibold)
                        }
                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(DesignTokens.Colors.textPrimary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isApplyingProposal)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .accessibilityIdentifier("settings.folioMemory.approveProposalButton")

                    Button {
                        applyProposalToDraft(proposal)
                        distillProposal = nil
                    } label: {
                        Text("Load into Draft")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isApplyingProposal)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Suggested Updates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton(accessibilityLabel: String(localized: "Cancel")) {
                        distillProposal = nil
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func distillProposalRow(_ item: FolioMemoryDistillProposalDTO) -> some View {
        let isUpdate = item.action == .update
        let statusColor = isUpdate ? DesignTokens.Colors.warning : DesignTokens.Colors.accent
        let provenance = provenanceSummary(
            sourceTitle: item.sourceTitle,
            recordedAt: item.recordedAt,
            fallbackTitle: nil
        )

        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: isUpdate ? "arrow.triangle.2.circlepath" : "plus.circle.fill")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)

                if isUpdate {
                    Text("Updates previous note")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(statusColor)
                } else {
                    Text("New")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(statusColor)
                }

                Text(verbatim: "·")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .accessibilityHidden(true)

                Text(localizedHeading(for: item.section))
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }

            if isUpdate,
               let oldText = item.replacesText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !oldText.isEmpty {
                Text(oldText)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .strikethrough(true, color: DesignTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(item.text)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if let provenance {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "book.closed")
                        .font(DesignTokens.Typography.caption)
                        .accessibilityHidden(true)
                    Text(verbatim: provenance)
                        .font(DesignTokens.Typography.caption)
                        .lineLimit(2)
                }
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .padding(.top, 2)
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    // MARK: - Helpers & Networking

    private func primaryActionPill(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(DesignTokens.Typography.subheadlineSemibold)
            .foregroundStyle(DesignTokens.Colors.systemBackground)
            .padding(.horizontal, DesignTokens.Spacing.xl)
            .frame(minHeight: 44)
            .background(DesignTokens.Colors.textPrimary, in: Capsule())
            .contentShape(Capsule())
    }

    private func localizedHeading(for heading: String) -> String {
        switch heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "background": return String(localized: "Background")
        case "interests": return String(localized: "Interests")
        case "current focus": return String(localized: "Current Focus")
        case "reading style": return String(localized: "Reading Style")
        case "notes": return String(localized: "Notes")
        default: return heading
        }
    }

    private func commitNewItem() {
        let trimmed = newItemText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        sectionsDraft = FolioMemoryDocumentCodec.addingItem(
            trimmed,
            toSection: addTargetSectionHeading,
            in: sectionsDraft
        )
        markdownDraft = FolioMemoryDocumentCodec.serialize(sections: sectionsDraft)
        didJustSave = false
        newItemText = ""
        isPresentingAddSheet = false
    }

    private func removeItem(at index: Int, from heading: String) {
        sectionsDraft = FolioMemoryDocumentCodec.removingItem(at: index, fromSection: heading, in: sectionsDraft)
        markdownDraft = FolioMemoryDocumentCodec.serialize(sections: sectionsDraft)
        didJustSave = false
    }

    private func applyDocument(_ doc: FolioMemoryDocumentDTO) {
        autoInjectEnabled = doc.autoInjectEnabled
        savedAutoInjectEnabled = doc.autoInjectEnabled
        markdownDraft = doc.contentMarkdown
        savedMarkdown = doc.contentMarkdown
        sectionsDraft = FolioMemoryDocumentCodec.ensureStarterSections(
            in: doc.sections.isEmpty ? FolioMemoryDocumentCodec.parseSections(from: doc.contentMarkdown) : doc.sections
        )
        lastUpdatedAt = doc.updatedAt
        maxBytes = doc.maxBytes > 0 ? doc.maxBytes : FolioMemoryDocumentCodec.maxUTF8Bytes
        hasLoadedDocument = true
        loadErrorMessage = nil
        loadErrorCategory = nil
        refreshNoticeCategory = nil
    }

    private func applyProposalToDraft(_ proposal: FolioMemoryDistillResponseDTO) {
        markdownDraft = proposal.proposedMarkdown
        sectionsDraft = FolioMemoryDocumentCodec.ensureStarterSections(
            in: FolioMemoryDocumentCodec.parseSections(from: proposal.proposedMarkdown)
        )
        didJustSave = false
    }

    private func isUnauthorized(_ error: Error) -> Bool {
        if case .readerPodSignInRequired = error as? IntegrationsError {
            return true
        }
        if case .serverError(let code, _) = error as? IntegrationsError {
            return code == 401 || code == 403
        }
        return false
    }

    @MainActor
    private func loadMemory() async {
        guard LiveServicesManager.currentUserID != nil else {
            requiresSignIn = true
            loadErrorMessage = nil
            loadErrorCategory = nil
            refreshNoticeCategory = nil
            return
        }
        isLoading = true
        requiresSignIn = false
        if !hasLoadedDocument && !hasUnsavedChanges {
            loadErrorMessage = nil
            loadErrorCategory = nil
        }
        refreshNoticeCategory = nil
        defer { isLoading = false }

        do {
            let doc = try await IntegrationsService.shared.fetchFolioMemory()
            guard !Task.isCancelled else { return }
            applyDocument(doc)
        } catch {
            guard !Task.isCancelled, !AppNetworkErrorCategory.isCancellation(error) else { return }
            if isUnauthorized(error) {
                if hasLoadedDocument || hasUnsavedChanges {
                    refreshNoticeCategory = .unauthorized
                } else {
                    requiresSignIn = true
                }
            } else {
                let category = AppNetworkErrorCategory.classify(
                    error,
                    isDeviceOffline: store?.isOfflineMode ?? false
                )
                guard category.shouldPresentToUser else { return }
                if hasLoadedDocument || hasUnsavedChanges {
                    // Never wipe loaded editor content or hide the Save button on refresh failure.
                    refreshNoticeCategory = category
                } else {
                    loadErrorCategory = category
                    loadErrorMessage = category.presentation(context: .folioMemory).message
                }
            }
        }
    }

    @MainActor
    private func saveMemory() async {
        let payloadMarkdown = currentMarkdownForSave
        guard !FolioMemoryDocumentCodec.exceedsByteLimit(payloadMarkdown) else {
            activeAlert = ActiveAlert(
                title: String(localized: "Memory Too Large"),
                message: String(localized: "Folio Memory is limited to 16 KB. Remove a few entries and try again."),
                requiresSignIn: false
            )
            return
        }

        isSaving = true
        defer { isSaving = false }

        do {
            let saved = try await IntegrationsService.shared.saveFolioMemory(
                contentMarkdown: payloadMarkdown,
                autoInjectEnabled: autoInjectEnabled
            )
            applyDocument(saved)
            didJustSave = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.5))
                if !hasUnsavedChanges {
                    didJustSave = false
                }
            }
        } catch {
            if isUnauthorized(error) {
                requiresSignIn = true
                activeAlert = ActiveAlert(
                    title: String(localized: "Sign In Required"),
                    message: String(localized: "Sign in again to save your Folio Memory."),
                    requiresSignIn: true
                )
            } else {
                activeAlert = ActiveAlert(
                    title: String(localized: "Save Failed"),
                    message: error.localizedDescription,
                    requiresSignIn: false
                )
            }
        }
    }

    @MainActor
    private func suggestFromHighlights() async {
        isDistilling = true
        defer { isDistilling = false }

        let recentHighlights: [FolioMemoryHighlightInput] = (store?.annotations ?? [])
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(20)
            .compactMap { annotation in
                let quote = annotation.quotedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let note = annotation.noteBody.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !quote.isEmpty || !note.isEmpty else { return nil }
                return FolioMemoryHighlightInput(
                    quote: quote,
                    note: note.isEmpty ? nil : note,
                    articleTitle: annotation.articleTitle.isEmpty ? nil : annotation.articleTitle,
                    itemID: annotation.itemID.isEmpty ? nil : annotation.itemID,
                    createdAt: FolioMemoryDocumentCodec.formatISODate(annotation.createdAt)
                )
            }

        do {
            let response = try await IntegrationsService.shared.distillFolioMemory(
                recentHighlights: recentHighlights
            )
            if response.unchanged || response.effectiveProposals.isEmpty {
                activeAlert = ActiveAlert(
                    title: String(localized: "No New Suggestions"),
                    message: String(localized: "Your Folio Memory already reflects your recent highlights, or you have no highlights yet."),
                    requiresSignIn: false
                )
            } else {
                distillProposal = response
            }
        } catch {
            if isUnauthorized(error) {
                requiresSignIn = true
                activeAlert = ActiveAlert(
                    title: String(localized: "Sign In Required"),
                    message: String(localized: "Sign in again to generate Folio Memory suggestions."),
                    requiresSignIn: true
                )
            } else {
                activeAlert = ActiveAlert(
                    title: String(localized: "Suggestions Unavailable"),
                    message: error.localizedDescription,
                    requiresSignIn: false
                )
            }
        }
    }

    @MainActor
    private func approveAndSaveProposal(_ proposal: FolioMemoryDistillResponseDTO) async {
        isApplyingProposal = true
        defer { isApplyingProposal = false }

        do {
            let saved = try await IntegrationsService.shared.saveFolioMemory(
                contentMarkdown: proposal.proposedMarkdown,
                autoInjectEnabled: autoInjectEnabled
            )
            applyDocument(saved)
            distillProposal = nil
            didJustSave = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2.5))
                if !hasUnsavedChanges {
                    didJustSave = false
                }
            }
        } catch {
            distillProposal = nil
            activeAlert = ActiveAlert(
                title: String(localized: "Save Failed"),
                message: error.localizedDescription,
                requiresSignIn: isUnauthorized(error)
            )
        }
    }
}

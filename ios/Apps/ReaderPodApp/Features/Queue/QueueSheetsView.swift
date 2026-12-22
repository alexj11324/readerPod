import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Tags Bottom Sheet (Figma 30:1509 & 30:1595)

struct QueueTagsSheet: View {
    let availableTags: [String]
    @Binding var selectedTag: String?
    @Binding var noTagsOnly: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            tagChip(title: String(localized: "No tags"), isSelected: noTagsOnly) {
                                noTagsOnly.toggle()
                                if noTagsOnly {
                                    selectedTag = nil
                                }
                            }

                            ForEach(availableTags, id: \.self) { tag in
                                tagChip(title: tag, isSelected: selectedTag == tag) {
                                    if selectedTag == tag {
                                        selectedTag = nil
                                    } else {
                                        selectedTag = tag
                                        noTagsOnly = false
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if availableTags.isEmpty {
                        Text("No custom tags yet. Add tags to articles to filter your Queue.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Tags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func tagChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    isSelected ? Color.primary : Color(uiColor: .tertiarySystemFill),
                    in: Capsule()
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Import a Library Sheet (Figma 29:1030 & 29:1101)

struct ImportLibrarySheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var isPresentingFileImporter: Bool = false
    @State private var isPresentingSupportedApps: Bool = false
    @State private var isAnalyzingFile: Bool = false
    @State private var isCommittingImport: Bool = false
    @State private var pendingPreview: FileImportPreview?
    @State private var importAlertTitle: String = ""
    @State private var importAlertMessage: String = ""
    @State private var canChooseAnotherFileInAlert: Bool = false
    @State private var isPresentingImportAlert: Bool = false
    @State private var activeImportTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                    Text("Auto-detects Readwise, Pocket, Instapaper, Omnivore, Cubox, Matter, Raindrop.io, Wallabag, GoodLinks, Pinboard, Kindle, OPML, browser bookmarks, ZIP bundles, PDF, EPUB, and Markdown.")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                        stepRow(1, "Export your library as a ZIP bundle, CSV, HTML, JSON, OPML, Markdown, or Kindle Clippings")
                        stepRow(2, "Choose the file to preview detected articles, highlights, feeds, and skipped duplicates")
                        stepRow(3, "Confirm to add everything with tags, archived status, notes, and highlights preserved")
                    }
                    .padding(.top, 2)

                    importButtonsRow
                        .padding(.top, DesignTokens.Spacing.xs)

                    Button {
                        isPresentingSupportedApps = true
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "square.grid.2x2")
                                .font(DesignTokens.Typography.subheadline)
                            Text("Supported Apps (16+)")
                                .font(DesignTokens.Typography.subheadlineMedium)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(DesignTokens.Typography.captionSemibold)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.vertical, DesignTokens.Spacing.md)
                        .frame(minHeight: 44)
                        .readerPodGroupedSurface(cornerRadius: DesignTokens.Radius.md)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("queue.import.supportedApps")
                }
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Import a Library")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isPresentingFileImporter,
            allowedContentTypes: FileImportService.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                startInspectingFile(at: url)
            case .failure(let error):
                importAlertTitle = String(localized: "Couldn't Open File")
                importAlertMessage = ImportFlowPresentationHelpers.friendlyErrorMessage(for: error)
                canChooseAnotherFileInAlert = true
                isPresentingImportAlert = true
            }
        }
        .sheet(item: $pendingPreview) { preview in
            ImportPreviewConfirmationSheet(
                preview: preview,
                isImporting: isCommittingImport,
                onConfirm: {
                    commitPreview(preview)
                },
                onCancel: {
                    preview.cleanupStagedFile()
                    pendingPreview = nil
                }
            )
            .onDisappear {
                if !isCommittingImport {
                    preview.cleanupStagedFile()
                }
            }
        }
        .sheet(isPresented: $isPresentingSupportedApps) {
            SupportedImportAppsSheet()
        }
        .onDisappear {
            activeImportTask?.cancel()
            activeImportTask = nil
            pendingPreview?.cleanupStagedFile()
            pendingPreview = nil
        }
        .alert(importAlertTitle, isPresented: $isPresentingImportAlert) {
            if canChooseAnotherFileInAlert {
                Button("Choose Another File") {
                    isPresentingFileImporter = true
                }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(importAlertMessage)
        }
    }

    private func startInspectingFile(at url: URL) {
        activeImportTask?.cancel()
        pendingPreview?.cleanupStagedFile()
        pendingPreview = nil
        isAnalyzingFile = true

        activeImportTask = Task {
            defer {
                if !Task.isCancelled {
                    isAnalyzingFile = false
                    activeImportTask = nil
                }
            }
            do {
                let preview = try await store.prepareFileImportPreview(at: url)
                guard !Task.isCancelled else {
                    preview.cleanupStagedFile()
                    return
                }
                pendingPreview = preview
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                importAlertTitle = String(localized: "Couldn't Import File")
                importAlertMessage = ImportFlowPresentationHelpers.friendlyErrorMessage(for: error)
                canChooseAnotherFileInAlert = true
                isPresentingImportAlert = true
            }
        }
    }

    private func commitPreview(_ preview: FileImportPreview) {
        guard !isCommittingImport else { return }
        activeImportTask?.cancel()
        isCommittingImport = true

        activeImportTask = Task {
            defer {
                if !Task.isCancelled {
                    isCommittingImport = false
                    activeImportTask = nil
                }
            }
            do {
                let summary = try await store.commitImportPreview(preview)
                guard !Task.isCancelled else { return }
                pendingPreview = nil
                if summary.totalAdded == 0 {
                    importAlertTitle = String(localized: "Nothing Imported")
                    importAlertMessage = ImportFlowPresentationHelpers.formattedCompletionMessage(for: summary)
                    canChooseAnotherFileInAlert = summary.duplicatesSkipped == 0
                } else {
                    importAlertTitle = String(localized: "Import Complete")
                    importAlertMessage = ImportFlowPresentationHelpers.formattedCompletionMessage(for: summary)
                    canChooseAnotherFileInAlert = false
                }
                isPresentingImportAlert = true
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                pendingPreview = nil
                importAlertTitle = String(localized: "Couldn't Import File")
                importAlertMessage = ImportFlowPresentationHelpers.friendlyErrorMessage(for: error)
                canChooseAnotherFileInAlert = true
                isPresentingImportAlert = true
            }
        }
    }

    private var importButtonsRow: some View {
        Button {
            isPresentingFileImporter = true
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if isAnalyzingFile {
                    ProgressView()
                        .tint(DesignTokens.Colors.systemBackground)
                    Text("Analyzing File…")
                } else {
                    Text("Choose File")
                }
            }
            .font(DesignTokens.Typography.cardTitle)
            .foregroundStyle(DesignTokens.Colors.systemBackground)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 50)
            .background(DesignTokens.Colors.textPrimary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isAnalyzingFile || isCommittingImport)
    }

    private func stepRow(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Text(verbatim: "\(number)")
                .font(DesignTokens.Typography.badge)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 24, height: 24)
                .background(DesignTokens.Colors.textPrimary.opacity(0.08), in: Circle())
            Text(text)
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
        }
    }
}

/// Incoming URLs are entered here, never sent to an outgoing share sheet.
struct QueueSaveLinkForm: View {
    let onSave: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var invalid = false
    @FocusState private var isEditing: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        TextField("", text: $input)
                            .foregroundStyle(Color(uiColor: .label))
                            .keyboardType(.URL)
                            .textContentType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Web address")
                            .accessibilityIdentifier("queue.saveLink.url")
                            .focused($isEditing)
                            .submitLabel(.done)
                            .onSubmit(save)
                            .onChange(of: input) { _, _ in invalid = false }

                        PasteButton(payloadType: URL.self) { urls in
                            if let pasted = urls.first {
                                input = pasted.absoluteString
                                invalid = false
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                        .accessibilityIdentifier("queue.saveLink.paste")
                    }
                } header: {
                    Text("Web address")
                        .font(.headline)
                        .foregroundStyle(Color(uiColor: .label))
                        .textCase(nil)
                } footer: {
                    if invalid {
                        Text("Enter a valid web address.")
                            .foregroundStyle(.primary)
                            .accessibilityIdentifier("queue.saveLink.error")
                    }
                }
            }
            .navigationTitle("Save a link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("queue.saveLink.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("queue.saveLink.submit")
                }
            }
            .onAppear { isEditing = true }
        }
        .presentationDetents([.large])
    }

    private func save() {
        if onSave(input) { dismiss() } else { invalid = true }
    }
}

struct DarkStatusToast: View {
    let message: String
    var onDismiss: (() -> Void)? = nil
    var onDragChanged: ((Bool) -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .toastSwipeToDismiss(resetID: AnyHashable(message), onDragChanged: onDragChanged, onDismiss: onDismiss)
    }
}


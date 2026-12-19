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
                            tagChip(title: "No tags", isSelected: noTagsOnly) {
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
    @State private var importAlertTitle: String = ""
    @State private var importAlertMessage: String = ""
    @State private var canChooseAnotherFileInAlert: Bool = false
    @State private var isPresentingImportAlert: Bool = false
    @State private var activeImportTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Import from Pocket, Instapaper, Readwise, Omnivore, Kindle Clippings, or browser bookmarks. Supports CSV, HTML, OPML, JSON, PDF, EPUB, TXT, and Markdown files.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 12) {
                        stepRow(1, "Export your saved links, highlights, or feeds as CSV, HTML, OPML, JSON, or Kindle Clippings")
                        stepRow(2, "Choose the exported file—or a local PDF, EPUB, TXT, or Markdown file—from your device")
                        stepRow(3, "Articles, highlights, and OPML feeds are added directly to your library")
                    }
                    .padding(.top, 2)

                    importButtonsRow
                        .padding(.top, 6)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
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
                activeImportTask?.cancel()
                activeImportTask = Task {
                    defer {
                        if !Task.isCancelled {
                            activeImportTask = nil
                        }
                    }
                    do {
                        let summary = try await store.importSelectedFile(at: url)
                        guard !Task.isCancelled else { return }
                        if summary.totalAdded == 0 {
                            importAlertTitle = "Nothing Imported"
                            importAlertMessage = "No new articles, highlights, or feeds were found in this file."
                            canChooseAnotherFileInAlert = true
                        } else {
                            importAlertTitle = "Import Complete"
                            importAlertMessage = Self.formattedImportSummary(summary)
                            canChooseAnotherFileInAlert = false
                        }
                        isPresentingImportAlert = true
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        importAlertTitle = "Couldn't Import File"
                        importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                        canChooseAnotherFileInAlert = true
                        isPresentingImportAlert = true
                    }
                }
            case .failure(let error):
                importAlertTitle = "Couldn't Open File"
                importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                canChooseAnotherFileInAlert = true
                isPresentingImportAlert = true
            }
        }
        .onDisappear {
            activeImportTask?.cancel()
            activeImportTask = nil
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

    private static func formattedImportSummary(_ summary: FileImportSummary) -> String {
        if summary.feedsAdded > 0 && summary.itemsAdded == 0 && summary.highlightsAdded == 0 {
            return "Subscribed to \(summary.feedsAdded) \(summary.feedsAdded == 1 ? "feed" : "feeds")."
        }
        var parts: [String] = []
        if summary.itemsAdded > 0 {
            parts.append("\(summary.itemsAdded) \(summary.itemsAdded == 1 ? "item" : "items")")
        }
        if summary.highlightsAdded > 0 {
            parts.append("\(summary.highlightsAdded) \(summary.highlightsAdded == 1 ? "highlight" : "highlights")")
        }
        if summary.feedsAdded > 0 {
            parts.append("\(summary.feedsAdded) \(summary.feedsAdded == 1 ? "feed" : "feeds")")
        }
        guard !parts.isEmpty else {
            return "No new articles, highlights, or feeds were found in this file."
        }
        return "Imported \(parts.joined(separator: ", ")) into your library."
    }

    private static func friendlyImportErrorMessage(for error: Error) -> String {
        if let importError = error as? FileImportError, let description = importError.errorDescription {
            return description
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("drm") || lower.contains("encrypted") {
            return "This book is DRM-protected and can't be imported into ReaderPod."
        }
        if lower.contains("permission") || lower.contains("access") || lower.contains("denied") {
            return "ReaderPod couldn't access that file. Try copying it to Files and importing again."
        }
        if lower.contains("empty") || lower.contains("no readable") || lower.contains("unsupported") {
            return "This file format isn't supported or doesn't contain readable articles."
        }
        return "We couldn't read that file. Make sure it's a valid CSV, HTML, OPML, JSON, PDF, EPUB, TXT, or Markdown export and try again."
    }

    private var importButtonsRow: some View {
        Button {
            isPresentingFileImporter = true
        } label: {
            Text("Choose File")
                .font(.headline)
                .foregroundStyle(Color(uiColor: .systemBackground))
                .frame(maxWidth: .infinity)
                .frame(minHeight: 50)
                .background(Color.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func stepRow(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(0.08), in: Circle())
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - Native Share Sheet setup

struct SetUpLinkSavingSheet: View {
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xl) {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.title.weight(.medium))
                            .foregroundStyle(.primary)
                            .accessibilityHidden(true)
                        Text("Save links to your Queue")
                            .font(.title2.bold())
                            .accessibilityAddTraits(.isHeader)
                        Text("In Safari or another app, tap Share and choose ReaderPod.")
                            .foregroundStyle(.secondary)
                        Text("If ReaderPod isn’t visible, scroll through the apps and tap More.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    if let sampleShareURL = URL(string: "https://getreaderpod.app/") {
                        ShareLink(item: sampleShareURL) {
                            Label("Open Share Sheet", systemImage: "square.and.arrow.up")
                                .font(.headline)
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, DesignTokens.Spacing.md)
                                .padding(.vertical, DesignTokens.Spacing.sm)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Color.primary, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("queue.shareSetup.nativeSheet")
                        .accessibilityHint("Opens the system share sheet with an example link.")
                    }
                }
                .frame(maxWidth: 520, alignment: .leading)
                .padding(DesignTokens.Spacing.xxl)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Share to ReaderPod")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", action: onClose)
                }
            }
        }
    }
}

struct DarkStatusToast: View {
    let message: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(message)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(0.24), radius: 12, y: 4)
    }
}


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
                            importAlertTitle = String(localized: "Nothing Imported")
                            importAlertMessage = String(localized: "No new articles, highlights, or feeds were found in this file.")
                            canChooseAnotherFileInAlert = true
                        } else {
                            importAlertTitle = String(localized: "Import Complete")
                            importAlertMessage = Self.formattedImportSummary(summary)
                            canChooseAnotherFileInAlert = false
                        }
                        isPresentingImportAlert = true
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        importAlertTitle = String(localized: "Couldn't Import File")
                        importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                        canChooseAnotherFileInAlert = true
                        isPresentingImportAlert = true
                    }
                }
            case .failure(let error):
                importAlertTitle = String(localized: "Couldn't Open File")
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
            return String(localized: "Subscribed to \(summary.feedsAdded) feeds.")
        }
        var parts: [String] = []
        if summary.itemsAdded > 0 {
            parts.append(String(localized: "\(summary.itemsAdded) items"))
        }
        if summary.highlightsAdded > 0 {
            parts.append(String(localized: "\(summary.highlightsAdded) highlights"))
        }
        if summary.feedsAdded > 0 {
            parts.append(String(localized: "\(summary.feedsAdded) feeds"))
        }
        guard !parts.isEmpty else {
            return String(localized: "No new articles, highlights, or feeds were found in this file.")
        }
        let summaryList = parts.formatted(.list(type: .and))
        return String(localized: "Imported \(summaryList) into your library.")
    }

    private static func friendlyImportErrorMessage(for error: Error) -> String {
        if let importError = error as? FileImportError, let description = importError.errorDescription {
            return description
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("drm") || lower.contains("encrypted") {
            return String(localized: "This book is DRM-protected and can't be imported into ReaderPod.")
        }
        if lower.contains("permission") || lower.contains("access") || lower.contains("denied") {
            return String(localized: "ReaderPod couldn't access that file. Try copying it to Files and importing again.")
        }
        if lower.contains("empty") || lower.contains("no readable") || lower.contains("unsupported") {
            return String(localized: "This file format isn't supported or doesn't contain readable articles.")
        }
        return String(localized: "We couldn't read that file. Make sure it's a valid CSV, HTML, OPML, JSON, PDF, EPUB, TXT, or Markdown export and try again.")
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

    private func stepRow(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: "\(number)")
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

// MARK: - Set Up Link Saving Modal (Figma 30:2044)

struct SetUpLinkSavingSheet: View {
    let onCompleted: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Apps")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(["AirDrop", "Messages", "ReaderPod"], id: \.self) { app in
                            HStack(spacing: 10) {
                                sharePreviewIcon(for: app)
                                Text(app == "Messages" ? String(localized: "Messages") : app)
                                    .font(.subheadline.weight(app == "ReaderPod" ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if app == "ReaderPod" {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                    .padding(18)
                    .frame(width: 220)
                    .background(
                        colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.08), radius: 14, y: 6)
                    .padding(.vertical, 8)

                    VStack(alignment: .leading, spacing: 12) {
                        stepItem(1, "Open the share menu")
                        stepItem(2, "Scroll to the right and tap \"More\"")
                        stepItem(3, "Tap edit, find \"ReaderPod\", tap the + icon")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    setupBottomActionsRow
                        .padding(.top, 10)
                }
                .padding(24)
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Set Up Link Saving")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        onCompleted()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var setupBottomActionsRow: some View {
        if let sampleShareURL = URL(string: "https://paulgraham.com/read.html") {
            ShareLink(item: sampleShareURL) {
                Label("Open Share Menu", systemImage: "square.and.arrow.up")
                    .font(.headline)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 50)
                    .background(Color.primary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func sharePreviewIcon(for app: String) -> some View {
        switch app {
        case "ReaderPod":
            Image("BrandAppIcon")
                .resizable()
                .scaledToFill()
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        case "Messages":
            Image("BrandMessages")
                .resizable()
                .scaledToFill()
                .frame(width: 24, height: 24)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        default:
            ZStack {
                Circle()
                    .fill(Color(red: 0.0, green: 0.48, blue: 1.0))
                    .frame(width: 24, height: 24)
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
    }

    private func stepItem(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: 12) {
            Text(verbatim: "\(number)")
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


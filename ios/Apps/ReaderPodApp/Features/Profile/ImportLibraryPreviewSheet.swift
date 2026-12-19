import ReaderPodCore
import SwiftUI

// MARK: - Pre-Import Preview Confirmation Sheet

/// Calm, Apple-native confirmation sheet showing detected platform, exact item/highlight/feed/duplicate counts,
/// and an explicit "Import Now" button before committing parsed entries into `ReaderPodAppStore`.
struct ImportPreviewConfirmationSheet: View {
    let preview: FileImportPreview
    let isImporting: Bool
    let onConfirm: () -> Void
    let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            List {
                detectedSourceSection
                countsSection
                actionSection
            }
            .listStyle(.insetGrouped)
            .listSectionSpacing(DesignTokens.Spacing.md)
            .navigationTitle("Import Preview")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isImporting)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        onCancel()
                    }
                    .disabled(isImporting)
                    .accessibilityIdentifier("import.preview.cancel")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var detectedSourceSection: some View {
        Section {
            HStack(spacing: DesignTokens.Spacing.md) {
                ConnectionBrandIcon(
                    assetName: preview.detectedSource.brandAssetName,
                    fallbackSymbol: preview.detectedSource.symbolName
                )

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Text(preview.detectedSource.localizedDisplayName)
                            .font(DesignTokens.Typography.cardTitle)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .accessibilityIdentifier("import.preview.sourceName")

                        if preview.detectedSource.isFromZIPBundle {
                            Text("ZIP")
                                .font(DesignTokens.Typography.badge)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .padding(.horizontal, DesignTokens.Spacing.sm)
                                .padding(.vertical, 2)
                                .background(
                                    DesignTokens.Colors.elevatedSurface,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                        lineWidth: DesignTokens.Border.hairline
                                    )
                                )
                        }
                    }

                    Text(verbatim: preview.detectedSource.fileName)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
            }
            .padding(.vertical, DesignTokens.Spacing.xs)
        } header: {
            Text("Detected Source")
        }
    }

    private var countsSection: some View {
        Section {
            LabeledContent {
                Text(verbatim: preview.articlesCount.formatted())
                    .font(DesignTokens.Typography.body.monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            } label: {
                Label("Articles", systemImage: "doc.text")
            }
            .accessibilityIdentifier("import.preview.articlesCount")

            LabeledContent {
                Text(verbatim: preview.highlightsCount.formatted())
                    .font(DesignTokens.Typography.body.monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            } label: {
                Label("Highlights", systemImage: "highlighter")
            }
            .accessibilityIdentifier("import.preview.highlightsCount")

            LabeledContent {
                Text(verbatim: preview.feedsCount.formatted())
                    .font(DesignTokens.Typography.body.monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
            } label: {
                Label("Feeds", systemImage: "dot.radiowaves.up.forward")
            }
            .accessibilityIdentifier("import.preview.feedsCount")

            if preview.archivedCount > 0 {
                LabeledContent {
                    Text(verbatim: preview.archivedCount.formatted())
                        .font(DesignTokens.Typography.body.monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } label: {
                    Label("Archived", systemImage: "archivebox")
                }
                .accessibilityIdentifier("import.preview.archivedCount")
            }

            if preview.tagsCount > 0 {
                LabeledContent {
                    Text(verbatim: preview.tagsCount.formatted())
                        .font(DesignTokens.Typography.body.monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } label: {
                    Label("Tags", systemImage: "tag")
                }
                .accessibilityIdentifier("import.preview.tagsCount")
            }

            if preview.duplicateCount > 0 {
                LabeledContent {
                    Text(verbatim: preview.duplicateCount.formatted())
                        .font(DesignTokens.Typography.body.monospacedDigit())
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } label: {
                    Label("Duplicates Skipped", systemImage: "checkmark.circle")
                }
                .accessibilityIdentifier("import.preview.duplicatesCount")
            }
        } header: {
            Text("Summary")
        } footer: {
            if !preview.hasNewContent {
                Text("Everything in this file is already in your library.")
            } else if preview.duplicateCount > 0 {
                Text("Existing items are kept as-is. Any new tags or highlights will be merged cleanly.")
            } else {
                Text("Tags, archived status, notes, and highlights are preserved during import.")
            }
        }
    }

    private var actionSection: some View {
        Section {
            Button {
                onConfirm()
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if isImporting {
                        ProgressView()
                            .tint(DesignTokens.Colors.systemBackground)
                        Text("Importing…")
                    } else if preview.hasNewContent {
                        Image(systemName: "tray.and.arrow.down")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                        Text("Import Now")
                    } else {
                        Text("Already in Library")
                    }
                }
            }
            .buttonStyle(IntegrationPrimaryButtonStyle())
            .disabled(isImporting || !preview.hasNewContent)
            .accessibilityIdentifier("import.preview.confirmButton")
            .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
            .listRowBackground(Color.clear)
        }
    }
}

// MARK: - Searchable Supported Apps Sheet (16+ Formats)

/// Clean, searchable reference sheet listing all 16+ supported read-it-later apps, RSS readers, book formats,
/// and export bundles organized into 4 scannable categories.
struct SupportedImportAppsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""

    private var filteredByCategory: [(category: SupportedImportCategory, items: [SupportedImportAppEntry])] {
        let allItems = SupportedImportAppEntry.catalog
        return SupportedImportCategory.allCases.compactMap { category in
            let matches = allItems.filter { $0.category == category && $0.matches(query: searchText) }
            guard !matches.isEmpty else { return nil }
            return (category: category, items: matches)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredByCategory.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    List {
                        ForEach(filteredByCategory, id: \.category.id) { group in
                            Section(group.category.localizedTitle) {
                                ForEach(group.items) { entry in
                                    HStack(spacing: DesignTokens.Spacing.md) {
                                        ConnectionBrandIcon(
                                            assetName: entry.brandAssetName,
                                            fallbackSymbol: entry.symbolName
                                        )

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                                                Text(entry.name)
                                                    .font(DesignTokens.Typography.body)
                                                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                                                Spacer(minLength: DesignTokens.Spacing.xs)

                                                Text(verbatim: entry.fileTypesSummary)
                                                    .font(DesignTokens.Typography.caption)
                                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                                    .lineLimit(1)
                                            }

                                            Text(entry.detail)
                                                .font(DesignTokens.Typography.caption)
                                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .listSectionSpacing(DesignTokens.Spacing.md)
                }
            }
            .navigationTitle("Supported Apps")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: Text("Search apps or formats"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .accessibilityIdentifier("import.supportedApps.done")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

// MARK: - Shared Import Summary & Error Formatting

enum ImportFlowPresentationHelpers {
    static func formattedCompletionMessage(for summary: FileImportSummary) -> String {
        if summary.feedsAdded > 0 && summary.itemsAdded == 0 && summary.highlightsAdded == 0 {
            if summary.duplicatesSkipped > 0 {
                return String(localized: "Subscribed to \(summary.feedsAdded) feeds (\(summary.duplicatesSkipped) duplicates skipped).")
            }
            return String(localized: "Subscribed to \(summary.feedsAdded) feeds.")
        }

        var parts: [String] = []
        if summary.itemsAdded > 0 {
            parts.append(String(localized: "\(summary.itemsAdded) articles"))
        }
        if summary.highlightsAdded > 0 {
            parts.append(String(localized: "\(summary.highlightsAdded) highlights"))
        }
        if summary.feedsAdded > 0 {
            parts.append(String(localized: "\(summary.feedsAdded) feeds"))
        }

        guard !parts.isEmpty else {
            if summary.duplicatesSkipped > 0 {
                return String(localized: "All \(summary.duplicatesSkipped) items are already in your library.")
            }
            return String(localized: "No new articles, highlights, or feeds were found in this file.")
        }

        let summaryList = parts.formatted(.list(type: .and))
        if summary.duplicatesSkipped > 0 {
            return String(localized: "Imported \(summaryList) into your library (\(summary.duplicatesSkipped) duplicates skipped).")
        }
        return String(localized: "Imported \(summaryList) into your library.")
    }

    static func friendlyErrorMessage(for error: Error) -> String {
        if let importError = error as? FileImportError, let description = importError.errorDescription {
            return description
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileReadNoPermissionError:
                return String(localized: "ReaderPod doesn’t have permission to open this file. Move it to iCloud Drive or On My iPhone and try again.")
            case NSFileReadNoSuchFileError:
                return String(localized: "The selected file could not be found. Make sure it’s downloaded to this device and try again.")
            case NSFileReadCorruptFileError:
                return String(localized: "This file appears damaged or unreadable. Try exporting a fresh copy and importing again.")
            default:
                break
            }
        }
        return String(localized: "ReaderPod couldn’t read this file. Make sure it’s a supported export format and choose another file.")
    }
}

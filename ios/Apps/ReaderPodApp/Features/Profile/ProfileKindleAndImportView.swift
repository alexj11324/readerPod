import ReaderPodCore
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Send to Kindle Detail View (Retired — HTTP 410 INTEGRATION_RETIRED)

/// Retained only for debug-route compatibility in `ReaderPodApp.swift`.
/// Direct Send to Kindle delivery has been permanently retired on the backend.
struct SendToKindleDetailView: View {
    let store: ReaderPodAppStore

    var body: some View {
        List {
            Section {
                ContentUnavailableView(
                    "Send to Kindle Unavailable",
                    systemImage: "book.closed",
                    description: Text("Direct Send to Kindle delivery has been retired.")
                )
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Send to Kindle")
        .navigationBarTitleDisplayMode(.inline)
    }
}


// MARK: - 06C · Import a library (In-App File Importer)

struct ImportLibraryView: View {
    @Bindable var store: ReaderPodAppStore
    let forwardingAddress: String
    @State private var isPresentingFileImporter: Bool = false
    @State private var importAlertTitle: String = ""
    @State private var importAlertMessage: String = ""
    @State private var importAlertAllowRetry: Bool = false
    @State private var isPresentingImportAlert: Bool = false
    @State private var activeImportTask: Task<Void, Never>?

    private let supportedBrands: [(name: String, asset: String)] = [
        ("Instapaper", "BrandInstapaper"),
        ("Readwise", "BrandReadwise"),
        ("Kindle", "BrandKindle"),
        ("PDF", "BrandPDF")
    ]

    var body: some View {
        List {
            Section {
                VStack(spacing: DesignTokens.Spacing.md) {
                    IntegrationHeroHeader(
                        assetName: nil,
                        fallbackSymbol: "tray.and.arrow.down",
                        title: String(localized: "Import a Library"),
                        subtitle: String(localized: "Bring saved articles and highlights into ReaderPod.")
                    )

                    HStack(spacing: DesignTokens.Spacing.sm) {
                        ForEach(supportedBrands, id: \.name) { brand in
                            ConnectionBrandIcon(assetName: brand.asset, fallbackSymbol: "doc")
                        }
                    }
                    .padding(.bottom, DesignTokens.Spacing.xs)
                }
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section {
                Button {
                    isPresentingFileImporter = true
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Image(systemName: "doc.badge.plus")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                        Text("Choose File to Import")
                    }
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            } footer: {
                Text("Import directly on this device from Pocket, Instapaper, Readwise, Omnivore, Kindle Clippings, OPML, JSON, HTML, PDF, EPUB, TXT, or Markdown.")
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }

            Section {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ImportStepCardHeader(number: "1", title: "Export from your current app")
                    Text("Download your saved links, highlights, or feeds as CSV, HTML, OPML, JSON, or Kindle My Clippings.txt from Pocket, Instapaper, Readwise, Omnivore, or your RSS reader.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ImportStepCardHeader(number: "2", title: "Choose the file in ReaderPod")
                    Text("Tap Choose File to Import above and pick your export file—or any local PDF, EPUB, Markdown, or text document—from the Files app.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ImportStepCardHeader(number: "3", title: "Read right away in your library")
                    Text("Articles, highlights, notes, PDFs, EPUBs, and OPML feed subscriptions are parsed locally and added directly to your Queue and Feeds.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)
            } header: {
                Text("How In-App Import Works")
            } footer: {
                Text("Want to receive email newsletters instead? Forward newsletter issues from Newsletters in Imports & Connections.")
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(DesignTokens.Spacing.md)
        .navigationTitle("Import a Library")
        .navigationBarTitleDisplayMode(.inline)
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
                            importAlertAllowRetry = true
                        } else {
                            importAlertTitle = String(localized: "Import Complete")
                            importAlertMessage = Self.formattedImportSummary(
                                articlesAdded: summary.itemsAdded,
                                highlightsAdded: summary.highlightsAdded,
                                feedsAdded: summary.feedsAdded
                            )
                            importAlertAllowRetry = false
                        }
                        isPresentingImportAlert = true
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !Task.isCancelled else { return }
                        importAlertTitle = String(localized: "Couldn’t Import File")
                        importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                        importAlertAllowRetry = true
                        isPresentingImportAlert = true
                    }
                }
            case .failure:
                importAlertTitle = String(localized: "Couldn’t Import File")
                importAlertMessage = String(localized: "ReaderPod couldn’t open the selected file. Please choose another file.")
                importAlertAllowRetry = true
                isPresentingImportAlert = true
            }
        }
        .onDisappear {
            activeImportTask?.cancel()
            activeImportTask = nil
        }
        .alert(importAlertTitle, isPresented: $isPresentingImportAlert) {
            if importAlertAllowRetry {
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

    private static func friendlyImportErrorMessage(for error: Error) -> String {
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

    private static func formattedImportSummary(articlesAdded: Int, highlightsAdded: Int, feedsAdded: Int = 0) -> String {
        if feedsAdded > 0 && articlesAdded == 0 && highlightsAdded == 0 {
            return String(localized: "Subscribed to \(feedsAdded) feeds.")
        }
        var parts: [String] = []
        if articlesAdded > 0 {
            parts.append(String(localized: "\(articlesAdded) articles"))
        }
        if highlightsAdded > 0 {
            parts.append(String(localized: "\(highlightsAdded) highlights"))
        }
        if feedsAdded > 0 {
            parts.append(String(localized: "\(feedsAdded) feeds"))
        }
        guard !parts.isEmpty else {
            return String(localized: "No new articles, highlights, or feeds were found in this file.")
        }
        let summaryList = parts.formatted(.list(type: .and))
        return String(localized: "Imported \(summaryList) into your library.")
    }
}

struct ImportStepCardHeader: View {
    let number: String
    let title: LocalizedStringKey

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(verbatim: number)
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.systemBackground)
                .frame(width: 22, height: 22)
                .background(DesignTokens.Colors.textPrimary, in: Circle())

            Text(title)
                .font(DesignTokens.Typography.body.weight(.medium))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
        }
    }
}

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
    @State private var isPresentingSupportedApps: Bool = false
    @State private var isAnalyzingFile: Bool = false
    @State private var isCommittingImport: Bool = false
    @State private var pendingPreview: FileImportPreview?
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
                        subtitle: String(localized: "Bring saved articles, highlights, and feeds from 16+ apps into ReaderPod.")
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
                        if isAnalyzingFile {
                            ProgressView()
                                .tint(DesignTokens.Colors.systemBackground)
                            Text("Analyzing File…")
                        } else {
                            Image(systemName: "doc.badge.plus")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                            Text("Choose File to Import")
                        }
                    }
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .disabled(isAnalyzingFile || isCommittingImport)
                .accessibilityIdentifier("import.library.chooseFile")
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            } footer: {
                Text("Auto-detects Readwise, Pocket, Instapaper, Omnivore, Cubox, Matter, Raindrop.io, Wallabag, GoodLinks, Pinboard, Kindle, OPML, browser bookmarks, ZIP bundles, PDF, EPUB, and Markdown.")
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
            }

            Section {
                Button {
                    isPresentingSupportedApps = true
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: nil, fallbackSymbol: "square.grid.2x2")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Supported Apps (16+)")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            Text("Readwise, Pocket, Instapaper, Omnivore, Cubox, Matter, and more")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        Image(systemName: "chevron.right")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("import.library.supportedApps")
            }

            Section {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ImportStepCardHeader(number: "1", title: "Export from your current app")
                    Text("Export your library as a ZIP archive, CSV, HTML, JSON, OPML, Markdown, or Kindle My Clippings.txt from any supported reading or RSS app.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ImportStepCardHeader(number: "2", title: "Preview detected items")
                    Text("Choose the file from Files. ReaderPod inspects it locally on this device and shows exact article, highlight, feed, and duplicate counts before importing.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.vertical, DesignTokens.Spacing.xs)

                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    ImportStepCardHeader(number: "3", title: "Read right away in your library")
                    Text("Tags, archived state, notes, highlights, PDFs, EPUBs, and OPML subscriptions are preserved cleanly in your Queue, Archive, Notebook, and Feeds.")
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
                startInspectingFile(at: url)
            case .failure:
                importAlertTitle = String(localized: "Couldn’t Import File")
                importAlertMessage = String(localized: "ReaderPod couldn’t open the selected file. Please choose another file.")
                importAlertAllowRetry = true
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
                importAlertTitle = String(localized: "Couldn’t Import File")
                importAlertMessage = ImportFlowPresentationHelpers.friendlyErrorMessage(for: error)
                importAlertAllowRetry = true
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
                    importAlertAllowRetry = summary.duplicatesSkipped == 0
                } else {
                    importAlertTitle = String(localized: "Import Complete")
                    importAlertMessage = ImportFlowPresentationHelpers.formattedCompletionMessage(for: summary)
                    importAlertAllowRetry = false
                }
                isPresentingImportAlert = true
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                pendingPreview = nil
                importAlertTitle = String(localized: "Couldn’t Import File")
                importAlertMessage = ImportFlowPresentationHelpers.friendlyErrorMessage(for: error)
                importAlertAllowRetry = true
                isPresentingImportAlert = true
            }
        }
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

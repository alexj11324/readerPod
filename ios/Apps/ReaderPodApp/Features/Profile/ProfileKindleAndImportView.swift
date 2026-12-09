import ReaderPodCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Send to Kindle Detail View

struct SendToKindleDetailView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var draftKindleEmail: String = ""
    @State private var savedConfirmation: Bool = false
    @State private var copiedSender: Bool = false
    @State private var isSetupGuideExpanded: Bool = false
    @State private var isConfirmingDisconnect: Bool = false
    @State private var isSending: Bool = false
    @State private var isKindleVerified: Bool = IntegrationsService.isKindleVerified
    @State private var retryKindleArticle: LibraryItemViewModel?
    @State private var deliveryStatusMessage: String?
    @State private var preparedHTMLFileURL: URL?
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var trimmedDraft: String {
        draftKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDraftValid: Bool {
        KindleEmailValidator.isValidKindleEmail(trimmedDraft)
    }

    private var isConfigured: Bool {
        KindleEmailValidator.isValidKindleEmail(store.userKindleEmail)
    }

    private var canSaveDraft: Bool {
        isDraftValid && trimmedDraft.lowercased() != store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var activeKindleEmail: String {
        store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var approvedKindleSender: String {
        let configured = store.kindleDeliveryEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if configured.isEmpty || configured.lowercased().hasPrefix("kindle_delivery_") {
            return "kindle@getreaderpod.app"
        }
        return configured
    }

    private var latestQueueArticle: LibraryItemViewModel? {
        store.items
            .filter { $0.state == .queue }
            .sorted { $0.queueOrder < $1.queueOrder }
            .first ?? store.items.first
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )
    }

    private func buildHTML(for item: LibraryItemViewModel) -> String {
        let paragraphs = item.blocks.map(\.plainText).filter { !$0.isEmpty }
        let effective = paragraphs.isEmpty ? [item.summary].filter { !$0.isEmpty } : paragraphs
        return KindleHTMLFormatter.buildHTML(
            title: item.title,
            author: item.authors.joined(separator: ", "),
            url: item.canonicalURL,
            paragraphs: effective
        )
    }

    var body: some View {
        List {
            Section {
                IntegrationHeroHeader(
                    assetName: "BrandKindle",
                    fallbackSymbol: "book",
                    title: "Send to Kindle",
                    subtitle: "Deliver formatted articles directly to your Kindle library.",
                    isConnected: isConfigured ? true : nil,
                    connectedLabel: isKindleVerified ? "Connected" : "Configured",
                    disconnectedLabel: "Not Connected",
                    badgeTint: isKindleVerified ? DesignTokens.Colors.success : DesignTokens.Colors.textSecondary
                )
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    TextField("yourname@kindle.com", text: $draftKindleEmail)
                        .font(DesignTokens.Typography.body)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit {
                            saveKindleEmail()
                        }
                    if isDraftValid {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(DesignTokens.Colors.success)
                            .accessibilityHidden(true)
                    }
                }
            } header: {
                Text("Kindle Email")
            } footer: {
                if !trimmedDraft.isEmpty && !isDraftValid {
                    Text("Enter a valid @kindle.com or @free.kindle.com address.")
                        .foregroundStyle(DesignTokens.Colors.destructive)
                } else {
                    Text("Find your Kindle email in Amazon Send-to-Kindle Settings.")
                }
            }

            if !isConfigured || canSaveDraft || savedConfirmation {
                Section {
                    Button {
                        saveKindleEmail()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if savedConfirmation {
                                Image(systemName: "checkmark")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                            Text(savedConfirmation ? "Kindle Email Saved" : "Save Kindle Email")
                        }
                    }
                    .buttonStyle(
                        IntegrationPrimaryButtonStyle(
                            fillColor: savedConfirmation ? DesignTokens.Colors.success : DesignTokens.Colors.textPrimary
                        )
                    )
                    .disabled(!canSaveDraft && !savedConfirmation)
                    .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }

            Section {
                DisclosureGroup("Amazon Send-to-Kindle Settings", isExpanded: $isSetupGuideExpanded) {
                    Text("Approve this sender in Amazon Send-to-Kindle Settings so your Kindle accepts deliveries:")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.vertical, DesignTokens.Spacing.xs)

                    CopyableAddressRow(
                        address: approvedKindleSender,
                        isCopied: copiedSender
                    ) {
                        UIPasteboard.general.string = approvedKindleSender
                        ClipboardLinkPromptModifier.markInternalCopyHandled()
                        copiedSender = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedSender = false
                        }
                    }

                    if let amazonURL = URL(string: "https://www.amazon.com/hz/mycd/myx#/home/settings/pdoc") {
                        Link(destination: amazonURL) {
                            Label("Open Amazon Send-to-Kindle Settings", systemImage: "arrow.up.right.square")
                                .font(DesignTokens.Typography.subheadlineMedium)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }

            if isConfigured {
                Section {
                    if let article = latestQueueArticle {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                            Text(article.title)
                                .font(DesignTokens.Typography.subheadlineSemibold)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .lineLimit(2)
                            Text(article.authorsDisplay)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                        .padding(.vertical, 2)

                        Button {
                            sendArticleToKindle(article)
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isSending {
                                    ProgressView()
                                } else {
                                    Image(systemName: "paperplane.fill")
                                }
                                Text(isSending ? "Sending to Kindle..." : "Send Latest Article")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                        }
                        .disabled(isSending)

                        if let deliveryStatusMessage {
                            Label(deliveryStatusMessage, systemImage: "checkmark.circle.fill")
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(DesignTokens.Colors.success)
                        }

                        if let fileURL = preparedHTMLFileURL {
                            ShareLink(item: fileURL) {
                                Label("Share to Kindle App", systemImage: "square.and.arrow.up")
                            }
                        }
                    } else {
                        Text("Save an article to your Queue to send it to Kindle.")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                } header: {
                    Text("Test Delivery")
                } footer: {
                    Text("Sends articles directly to \(activeKindleEmail).")
                }

                Section {
                    Button("Disconnect Kindle", role: .destructive) {
                        isConfirmingDisconnect = true
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(DesignTokens.Spacing.md)
        .navigationTitle("Send to Kindle")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            draftKindleEmail = store.userKindleEmail
            isKindleVerified = IntegrationsService.isKindleVerified
            isSetupGuideExpanded = !isConfigured
        }
        .task(id: "\(isConfigured)-\(latestQueueArticle?.articleID ?? "")") {
            guard isConfigured, let article = latestQueueArticle else {
                preparedHTMLFileURL = nil
                return
            }
            preparedHTMLFileURL = try? KindleHTMLFormatter.writeTemporaryHTMLFile(
                title: article.title,
                htmlContent: buildHTML(for: article)
            )
        }
        .confirmationDialog(
            "Disconnect Kindle?",
            isPresented: $isConfirmingDisconnect,
            titleVisibility: .visible
        ) {
            Button("Disconnect Kindle", role: .destructive) {
                store.userKindleEmail = ""
                IntegrationsService.setKindleVerified(false)
                isKindleVerified = false
                draftKindleEmail = ""
                deliveryStatusMessage = nil
                preparedHTMLFileURL = nil
                isSetupGuideExpanded = true
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your saved Kindle email will be removed from ReaderPod.")
        }
        .alert(alertTitle, isPresented: isShowingAlert) {
            if let article = retryKindleArticle {
                Button("Try Again") {
                    retryKindleArticle = nil
                    sendArticleToKindle(article)
                }
                Button("Cancel", role: .cancel) { retryKindleArticle = nil }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func saveKindleEmail() {
        guard canSaveDraft else { return }
        store.userKindleEmail = trimmedDraft
        IntegrationsService.setKindleVerified(false)
        isKindleVerified = false
        savedConfirmation = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            savedConfirmation = false
        }
    }

    private func sendArticleToKindle(_ article: LibraryItemViewModel) {
        let recipient = activeKindleEmail
        guard KindleEmailValidator.isValidKindleEmail(recipient) else {
            retryKindleArticle = nil
            alertTitle = "Invalid Kindle Email"
            alertMessage = "Please save a valid @kindle.com or @free.kindle.com address first."
            return
        }
        isSending = true
        deliveryStatusMessage = nil
        retryKindleArticle = nil
        let html = buildHTML(for: article)

        Task { @MainActor in
            defer { isSending = false }
            do {
                _ = try await IntegrationsService.shared.sendToKindle(
                    email: recipient,
                    title: article.title,
                    author: article.authors.joined(separator: ", "),
                    url: article.canonicalURL,
                    htmlContent: html
                )
                IntegrationsService.setKindleVerified(true)
                isKindleVerified = true
                deliveryStatusMessage = "Sent to \(recipient)."
            } catch {
                preparedHTMLFileURL = try? KindleHTMLFormatter.writeTemporaryHTMLFile(
                    title: article.title,
                    htmlContent: html
                )
                retryKindleArticle = article
                alertTitle = "Couldn’t Send to Kindle"
                alertMessage = "ReaderPod couldn’t deliver this article right now. You can try again or use Share to Kindle App below."
            }
        }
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
                        title: "Import a Library",
                        subtitle: "Bring saved articles and highlights into ReaderPod."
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
                    Text("Articles, highlights, notes, PDFs, EPUBs, and OPML feed subscriptions are parsed locally and added directly to your Queue and Inbox.")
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
                        let entries = try await FileImportService.importFileAsync(at: url)
                        guard !Task.isCancelled else { return }
                        let summary = store.importParsedEntries(entries)
                        if summary.totalAdded == 0 {
                            importAlertTitle = "Nothing Imported"
                            importAlertMessage = "No new articles, highlights, or feeds were found in this file."
                            importAlertAllowRetry = true
                        } else {
                            importAlertTitle = "Import Complete"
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
                        importAlertTitle = "Couldn’t Import File"
                        importAlertMessage = Self.friendlyImportErrorMessage(for: error)
                        importAlertAllowRetry = true
                        isPresentingImportAlert = true
                    }
                }
            case .failure:
                importAlertTitle = "Couldn’t Import File"
                importAlertMessage = "ReaderPod couldn’t open the selected file. Please choose another file."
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
                return "ReaderPod doesn’t have permission to open this file. Move it to iCloud Drive or On My iPhone and try again."
            case NSFileReadNoSuchFileError:
                return "The selected file could not be found. Make sure it’s downloaded to this device and try again."
            case NSFileReadCorruptFileError:
                return "This file appears damaged or unreadable. Try exporting a fresh copy and importing again."
            default:
                break
            }
        }
        return "ReaderPod couldn’t read this file. Make sure it’s a supported export format and choose another file."
    }

    private static func formattedImportSummary(articlesAdded: Int, highlightsAdded: Int, feedsAdded: Int = 0) -> String {
        if feedsAdded > 0 && articlesAdded == 0 && highlightsAdded == 0 {
            return "Subscribed to \(feedsAdded == 1 ? "1 feed" : "\(feedsAdded) feeds")."
        }
        var parts: [String] = []
        if articlesAdded > 0 {
            parts.append(articlesAdded == 1 ? "1 article" : "\(articlesAdded) articles")
        }
        if highlightsAdded > 0 {
            parts.append(highlightsAdded == 1 ? "1 highlight" : "\(highlightsAdded) highlights")
        }
        if feedsAdded > 0 {
            parts.append(feedsAdded == 1 ? "1 feed" : "\(feedsAdded) feeds")
        }
        guard !parts.isEmpty else {
            return "No new articles, highlights, or feeds were found in this file."
        }
        return "Imported \(parts.joined(separator: ", ")) into your library."
    }
}

struct ImportStepCardHeader: View {
    let number: String
    let title: String

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(number)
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

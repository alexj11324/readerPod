import ClerkKit
import ReaderPodCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 06C · Connections, Import a library & API and CLI (`33:422`–`33:1163`)

struct ConnectionsSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @State private var copiedSaveAddress: Bool = false
    @State private var copiedSubsAddress: Bool = false
    @State private var isPresentingInboxForwardingInfo: Bool = false

    private var forwardingAddress: String {
        store.newsletterForwardingAddress
    }

    private struct HighlightProvider: Identifiable {
        let id: String
        let name: String
        let brandAsset: String?
        let fallbackSymbol: String
    }

    private let highlightProviders: [HighlightProvider] = [
        HighlightProvider(id: "notion", name: "Notion", brandAsset: "BrandNotion", fallbackSymbol: "doc.text"),
        HighlightProvider(id: "obsidian", name: "Obsidian", brandAsset: "BrandObsidian", fallbackSymbol: "diamond"),
        HighlightProvider(id: "readwise", name: "Readwise", brandAsset: "BrandReadwise", fallbackSymbol: "book.closed"),
        HighlightProvider(id: "roam", name: "Roam Research", brandAsset: nil, fallbackSymbol: "point.3.connected.trianglepath.dotted"),
        HighlightProvider(id: "logseq", name: "Logseq", brandAsset: nil, fallbackSymbol: "square.stack.3d.up")
    ]

    var body: some View {
        List {
            // Section 1: Queue
            Section("Queue") {
                NavigationLink {
                    ImportLibraryView(store: store, forwardingAddress: forwardingAddress)
                } label: {
                    HStack(spacing: 12) {
                        ConnectionBrandIcon(assetName: "BrandInstapaper", fallbackSymbol: "tray.and.arrow.down")
                        Text("Import a library")
                            .foregroundStyle(.primary)
                    }
                }
            }

            Section {
                CopyableAddressRow(
                    address: forwardingAddress,
                    isCopied: copiedSaveAddress
                ) {
                    UIPasteboard.general.string = forwardingAddress
                    copiedSaveAddress = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedSaveAddress = false
                    }
                }
            } footer: {
                Text("Forward individual newsletters to this address to save them to your Queue.")
            }

            // Section 2: Inbox
            Section {
                NavigationLink {
                    GmailConnectionDetailView(forwardingAddress: forwardingAddress)
                } label: {
                    HStack(spacing: 12) {
                        ConnectionBrandIcon(assetName: "BrandGmail", fallbackSymbol: "envelope")
                        Text("Connect Gmail")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("Coming Soon")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Inbox")
            } footer: {
                Text("Recommended way to sync newsletters.")
            }

            Section {
                CopyableAddressRow(
                    address: forwardingAddress,
                    isCopied: copiedSubsAddress
                ) {
                    UIPasteboard.general.string = forwardingAddress
                    copiedSubsAddress = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedSubsAddress = false
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("As an alternative to connecting Gmail, you can forward newsletters to this address to sync them to your Inbox.")
                    Button {
                        isPresentingInboxForwardingInfo = true
                    } label: {
                        Text("Learn More")
                            .font(.footnote.weight(.medium))
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                }
            }

            // Section 3: Send to Kindle
            Section("Send to Kindle") {
                NavigationLink {
                    SendToKindleDetailView(store: store)
                } label: {
                    HStack(spacing: 12) {
                        ConnectionBrandIcon(assetName: "BrandKindle", fallbackSymbol: "book")
                        Text("Send to Kindle")
                            .foregroundStyle(.primary)
                    }
                }
            }

            // Section 4: Sync Highlights Out (5 NavigationLink rows with real Brand assets)
            Section("Sync Highlights Out") {
                ForEach(highlightProviders) { provider in
                    NavigationLink {
                        HighlightSyncProviderView(
                            store: store,
                            providerName: provider.name,
                            brandAsset: provider.brandAsset
                        )
                    } label: {
                        HStack(spacing: 12) {
                            ConnectionBrandIcon(
                                assetName: provider.brandAsset,
                                fallbackSymbol: provider.fallbackSymbol
                            )
                            Text(provider.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("Manual Export")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Newsletter Forwarding", isPresented: $isPresentingInboxForwardingInfo) {
            Button("Copy Address") {
                UIPasteboard.general.string = forwardingAddress
            }
            Button("Done", role: .cancel) {}
        } message: {
            Text("Set up an auto-forwarding rule in your email client to send newsletters to \(forwardingAddress). ReaderPod will parse new issues and deliver them directly to your Inbox.")
        }
    }
}

struct CopyableAddressRow: View {
    let address: String
    let isCopied: Bool
    let onCopy: () -> Void

    var body: some View {
        Button(action: onCopy) {
            HStack(spacing: 10) {
                Text(address)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(.subheadline)
                    .foregroundStyle(isCopied ? .green : .secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Copy \(address)")
    }
}

struct ConnectionBrandIcon: View {
    let assetName: String?
    let fallbackSymbol: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            if let assetName {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(colorScheme == .dark ? Color(white: 0.94) : Color.white)
                    Image(assetName)
                        .resizable()
                        .scaledToFit()
                        .padding(4)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                )
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color(.tertiarySystemFill))
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 28, height: 28)
        .accessibilityHidden(true)
    }
}

struct GmailConnectionDetailView: View {
    let forwardingAddress: String
    @State private var isPresentingOAuthNotice: Bool = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    ConnectionBrandIcon(assetName: "BrandGmail", fallbackSymbol: "envelope")
                    Text("Gmail")
                        .font(.body.weight(.medium))
                    Spacer()
                    Text("Not Connected")
                        .foregroundStyle(.secondary)
                }

                Button("Connect Gmail") {
                    isPresentingOAuthNotice = true
                }
            } footer: {
                Text("Direct Gmail OAuth sync is rolling out. You can forward newsletters immediately to \(forwardingAddress) to receive them in your Inbox.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Connect Gmail")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Gmail Sync Setup", isPresented: $isPresentingOAuthNotice) {
            Button("Copy Forwarding Address") {
                UIPasteboard.general.string = forwardingAddress
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Direct Gmail OAuth is not yet enabled on this build. Copy \(forwardingAddress) and add an auto-forwarding rule in Gmail to sync newsletters right now.")
        }
    }
}

struct SendToKindleDetailView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.openURL) private var openURL
    @State private var draftKindleEmail: String = ""
    @State private var savedConfirmation: Bool = false
    @State private var copiedSender: Bool = false
    @State private var mailUnavailableAlert: Bool = false
    @State private var invalidEmailAlert: Bool = false

    private var trimmedDraft: String {
        draftKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isDraftValid: Bool {
        isValidEmailAddress(trimmedDraft)
    }

    private var activeKindleEmail: String {
        let saved = store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidEmailAddress(saved) { return saved }
        return isDraftValid ? trimmedDraft : ""
    }

    private var latestQueueArticle: LibraryItemViewModel? {
        store.items
            .filter { $0.state == .queue }
            .sorted { $0.queueOrder < $1.queueOrder }
            .first ?? store.items.first
    }

    private func formattedArticlePayload(for item: LibraryItemViewModel) -> String {
        var lines: [String] = [item.title]
        if !item.authors.isEmpty {
            lines.append("By \(item.authors.joined(separator: ", "))")
        }
        if !item.canonicalURL.isEmpty {
            lines.append(item.canonicalURL)
        }
        lines.append("")
        let bodyBlocks = item.blocks.map(\.plainText).filter { !$0.isEmpty }
        if !bodyBlocks.isEmpty {
            let joined = bodyBlocks.joined(separator: "\n\n")
            // Keep mailto body within practical URL length bounds while preserving real article text.
            lines.append(String(joined.prefix(6000)))
        } else if !item.summary.isEmpty {
            lines.append(item.summary)
        }
        return lines.joined(separator: "\n")
    }

    private func kindleMailtoURL(for item: LibraryItemViewModel, recipient: String) -> URL? {
        guard !recipient.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = recipient
        components.queryItems = [
            URLQueryItem(name: "subject", value: item.title),
            URLQueryItem(name: "body", value: formattedArticlePayload(for: item))
        ]
        return components.url
    }

    var body: some View {
        List {
            Section {
                TextField("yourname@kindle.com", text: $draftKindleEmail)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                Button(savedConfirmation ? "Saved" : "Save Kindle Email") {
                    guard isDraftValid else {
                        invalidEmailAlert = true
                        return
                    }
                    store.userKindleEmail = trimmedDraft
                    savedConfirmation = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        savedConfirmation = false
                    }
                }
                .disabled(trimmedDraft.isEmpty)
            } header: {
                Text("Kindle Email Address")
            } footer: {
                Text("Add \(store.kindleDeliveryEmail) to your Amazon Approved Personal Document E-mail List to send long-form articles to Kindle.")
            }

            Section("Approved Sender Address") {
                CopyableAddressRow(
                    address: store.kindleDeliveryEmail,
                    isCopied: copiedSender
                ) {
                    UIPasteboard.general.string = store.kindleDeliveryEmail
                    copiedSender = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedSender = false
                    }
                }
            }

            Section {
                if let article = latestQueueArticle {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(article.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        Text(article.authorsDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 2)

                    Button {
                        if let mailURL = kindleMailtoURL(for: article, recipient: activeKindleEmail) {
                            openURL(mailURL) { accepted in
                                if !accepted {
                                    mailUnavailableAlert = true
                                }
                            }
                        }
                    } label: {
                        Label("Send Latest Queue Article to Kindle", systemImage: "paperplane.fill")
                    }
                    .disabled(activeKindleEmail.isEmpty)

                    ShareLink(
                        item: formattedArticlePayload(for: article),
                        subject: Text(article.title),
                        message: Text(article.canonicalURL)
                    ) {
                        Label("Share to Kindle App or Mail", systemImage: "square.and.arrow.up")
                    }
                } else {
                    Text("Save an article to your Queue to send it to Kindle.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Send Now")
            } footer: {
                if activeKindleEmail.isEmpty {
                    Text("Save your @kindle.com address above to enable one-tap email handoff, or use Share to send directly to the Kindle app.")
                } else {
                    Text("Opens a pre-filled email to \(activeKindleEmail) with the article title, URL, and text, or lets you hand off directly via the iOS Share Sheet.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Send to Kindle")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            draftKindleEmail = store.userKindleEmail
        }
        .alert("Mail App Unavailable", isPresented: $mailUnavailableAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Apple Mail is not configured on this device. Use \"Share to Kindle App or Mail\" to hand off the article directly.")
        }
        .alert("Invalid Kindle Email", isPresented: $invalidEmailAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Please enter a valid Kindle email address, such as yourname@kindle.com.")
        }
    }
}

struct HighlightSyncProviderView: View {
    @Bindable var store: ReaderPodAppStore
    let providerName: String
    let brandAsset: String?
    @State private var isPresentingExportSheet: Bool = false

    var body: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    ConnectionBrandIcon(assetName: brandAsset, fallbackSymbol: "arrow.triangle.2.circlepath")
                    Text(providerName)
                        .font(.body.weight(.medium))
                    Spacer()
                    Text("Manual Export")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Button("Export Highlights (Markdown / JSON)") {
                    isPresentingExportSheet = true
                }
            } footer: {
                Text("Automatic cloud sync to \(providerName) is rolling out soon. Export your highlights now as Markdown or JSON to import directly into \(providerName).")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(providerName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isPresentingExportSheet) {
            PersonalDataExportSheet(store: store)
        }
    }
}

// MARK: - 06C · Import a library (`33:777`, pushed 4-card email-CSV guide)

struct ImportLibraryView: View {
    @Bindable var store: ReaderPodAppStore
    let forwardingAddress: String
    @State private var copiedAddress: Bool = false
    @State private var isPresentingFileImporter: Bool = false
    @State private var importAlertTitle: String = ""
    @State private var importAlertMessage: String = ""
    @State private var isPresentingImportAlert: Bool = false

    private let supportedBrands: [(name: String, asset: String)] = [
        ("Instapaper", "BrandInstapaper"),
        ("Readwise", "BrandReadwise"),
        ("Kindle", "BrandKindle"),
        ("PDF", "BrandPDF")
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                // Supported sources strip with real bundled Brand icons
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        ForEach(supportedBrands, id: \.name) { brand in
                            ConnectionBrandIcon(assetName: brand.asset, fallbackSymbol: "doc")
                        }
                    }

                    Text("Import a library from Instapaper, Readwise, Kindle My Clippings.txt, CSV, HTML, PDF, or EPUB. Choose a file directly on this device or forward it to your ReaderPod address.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )

                // Direct native file picker CTA
                Button {
                    isPresentingFileImporter = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.badge.plus")
                            .font(.body.weight(.semibold))
                        Text("Choose File (Kindle Clippings, CSV, HTML, PDF, EPUB)")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .opacity(0.8)
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 15)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)

                // Step 1 card
                VStack(alignment: .leading, spacing: 0) {
                    ImportStepCardHeader(number: "1", title: "Copy your ReaderPod import address")
                    Divider()
                        .padding(.vertical, 12)
                    CopyableAddressRow(
                        address: forwardingAddress,
                        isCopied: copiedAddress
                    ) {
                        UIPasteboard.general.string = forwardingAddress
                        copiedAddress = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedAddress = false
                        }
                    }
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )

                // Step 2 card
                VStack(alignment: .leading, spacing: 0) {
                    ImportStepCardHeader(number: "2", title: "Email your CSV or export file")
                    Divider()
                        .padding(.vertical, 12)
                    Text("Send an email to your ReaderPod address with your exported CSV or HTML bookmarks file attached, or use Choose File above for instant on-device import.")
                        .font(.body)
                        .foregroundStyle(.secondary)
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )

                // Step 3 card
                VStack(alignment: .leading, spacing: 0) {
                    ImportStepCardHeader(number: "3", title: "Review imported items")
                    Divider()
                        .padding(.vertical, 12)
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Files imported on-device appear in your Queue immediately.")
                        Text("Note: Only the first 500 items will be imported to your Queue. The remainder will be imported to your Archive.")
                    }
                    .font(.body)
                    .foregroundStyle(.secondary)
                }
                .padding(18)
                .background(
                    Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("Import a library")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(
            isPresented: $isPresentingFileImporter,
            allowedContentTypes: FileImportService.supportedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    let entries = try FileImportService.importFile(at: url)
                    let summary = store.importParsedEntries(entries)
                    importAlertTitle = "Import Complete"
                    importAlertMessage = "Imported \(summary.itemsAdded) items and \(summary.highlightsAdded) highlights into your Queue"
                    isPresentingImportAlert = true
                } catch {
                    importAlertTitle = "Import Failed"
                    importAlertMessage = error.localizedDescription
                    isPresentingImportAlert = true
                }
            case .failure(let error):
                importAlertTitle = "Import Failed"
                importAlertMessage = error.localizedDescription
                isPresentingImportAlert = true
            }
        }
        .alert(importAlertTitle, isPresented: $isPresentingImportAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importAlertMessage)
        }
    }
}

struct ImportStepCardHeader: View {
    let number: String
    let title: String

    var body: some View {
        HStack(spacing: 10) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(Color(.systemBackground))
                .frame(width: 22, height: 22)
                .background(Color.primary, in: Circle())

            Text(title)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
        }
    }
}

// MARK: - 06C · API and CLI (`33:956`, `33:1016`, `33:1090`, `33:1163`)

struct APIAndCLISettingsView: View {
    var body: some View {
        List {
            // Section 1: API Token
            Section {
                HStack {
                    Text("Generate Token")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("Coming Soon")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("API Token")
            } footer: {
                Text("Personal tokens for the ReaderPod Public API require a verified server session and are coming soon.")
            }

            // Section 2: CLI
            Section {
                HStack {
                    Text("ReaderPod CLI")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("Coming Soon")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("CLI")
            } footer: {
                Text("CLI and interactive TUI for ReaderPod are in development for macOS and Linux. Designed for humans and agents.")
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(12)
        .navigationTitle("API and CLI")
        .navigationBarTitleDisplayMode(.inline)
    }
}


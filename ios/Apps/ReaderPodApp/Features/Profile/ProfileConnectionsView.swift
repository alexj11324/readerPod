import AuthenticationServices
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

    @State private var copiedForwardingAddress: Bool = false
    @State private var isPresentingInboxForwardingInfo: Bool = false
    @State private var gmailHealth: GmailConnectionHealth = IntegrationsService.gmailConnectionHealth
    @State private var gmailAccountEmail: String? = IntegrationsService.gmailProductAvailable ? IntegrationCredentialStore.load(.gmailAccountEmail) : nil


    private var forwardingAddress: String {
        store.newsletterForwardingAddress
    }

    private struct HighlightProvider: Identifiable {
        let id: String
        let name: String
        let brandAsset: String?
        let fallbackSymbol: String
        let kind: HighlightProviderKind
    }

    private let highlightProviders: [HighlightProvider] = [
        HighlightProvider(id: "readwise", name: "Readwise", brandAsset: "BrandReadwise", fallbackSymbol: "book.closed", kind: .readwise),
        HighlightProvider(id: "obsidian", name: "Obsidian", brandAsset: "BrandObsidian", fallbackSymbol: "diamond", kind: .markdown(.obsidian)),
        HighlightProvider(id: "roam", name: "Roam Research", brandAsset: nil, fallbackSymbol: "point.3.connected.trianglepath.dotted", kind: .markdown(.roam)),
        HighlightProvider(id: "logseq", name: "Logseq", brandAsset: nil, fallbackSymbol: "square.stack.3d.up", kind: .markdown(.logseq))
    ]

    var body: some View {
        List {
            // Section 1: Newsletters
            Section {
                NavigationLink {
                    GmailConnectionDetailView(store: store, forwardingAddress: forwardingAddress)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: "BrandGmail", fallbackSymbol: "envelope")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Gmail")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            if gmailHealth != .disconnected, let gmailAccountEmail, !gmailAccountEmail.isEmpty {
                                Text(gmailAccountEmail)
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        switch gmailHealth {
                        case .connected:
                            ConnectionStatusIndicator()
                        case .sessionExpired:
                            ConnectionStatusIndicator(
                                label: "Session Expired",
                                dotColor: DesignTokens.Colors.warning,
                                textColor: DesignTokens.Colors.warning
                            )
                        case .disconnected:
                            if !IntegrationsService.gmailProductAvailable {
                                Text("Unavailable").font(DesignTokens.Typography.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                if IntegrationsService.forwardingProductAvailable && !forwardingAddress.isEmpty {
                    CopyableAddressRow(
                        title: "ReaderPod Email",
                        leadingSymbol: "envelope.badge",
                        address: forwardingAddress,
                        isCopied: copiedForwardingAddress
                    ) {
                        UIPasteboard.general.string = forwardingAddress
                        ClipboardLinkPromptModifier.markInternalCopyHandled()
                        copiedForwardingAddress = true
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2))
                            copiedForwardingAddress = false
                        }
                    }

                    Button {
                        isPresentingInboxForwardingInfo = true
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            ConnectionBrandIcon(assetName: nil, fallbackSymbol: "questionmark.circle")
                            Text("How Forwarding Works")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                        }
                        .padding(.vertical, 2)
                    }
                } else {
                    ForwardingUnavailableNotice()
                }
            } header: {
                Text("Newsletters")
            } footer: {
                Text("Sync newsletters automatically from Gmail or forward issues to your ReaderPod email.")
            }

            // Notes & Highlights
            Section("Notes & Highlights") {
                ForEach(highlightProviders) { provider in
                    NavigationLink {
                        HighlightSyncProviderView(
                            store: store,
                            providerName: provider.name,
                            brandAsset: provider.brandAsset,
                            kind: provider.kind
                        )
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            ConnectionBrandIcon(
                                assetName: provider.brandAsset,
                                fallbackSymbol: provider.fallbackSymbol
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.name)
                                    .font(DesignTokens.Typography.body)
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                if case .markdown = provider.kind {
                                    Text("Export")
                                        .font(DesignTokens.Typography.caption)
                                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                                }
                            }
                            Spacer(minLength: DesignTokens.Spacing.sm)
                            if isProviderConnected(provider.kind) {
                                ConnectionStatusIndicator(label: "Configured")
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // Section 4: Import
            Section("Import") {
                NavigationLink {
                    ImportLibraryView(store: store, forwardingAddress: forwardingAddress)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: nil, fallbackSymbol: "tray.and.arrow.down")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Import a Library")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            Text("Instapaper, Readwise, and other files")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // Section 5: Advanced (progressive disclosure — moved out of root Profile)
            Section("Advanced") {
                NavigationLink {
                    APIAndCLISettingsView()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: nil, fallbackSymbol: "terminal")
                        Text("API Access")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(DesignTokens.Spacing.md)
        .navigationTitle("Imports & Connections")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshConnectionBadges()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            refreshConnectionBadges()
        }
        .sheet(isPresented: $isPresentingInboxForwardingInfo) {
            ForwardNewslettersView(forwardingAddress: forwardingAddress, store: store)
        }
    }

    private func refreshConnectionBadges() {
        gmailHealth = IntegrationsService.gmailConnectionHealth
        gmailAccountEmail = IntegrationsService.gmailProductAvailable ? IntegrationCredentialStore.load(.gmailAccountEmail) : nil
    }

    private func isProviderConnected(_ kind: HighlightProviderKind) -> Bool {
        switch kind {
        case .readwise: return store.integrationConfigured(.readwise)
        case .markdown: return false
        }
    }
}

private struct ConnectionStatusIndicator: View {
    var label: String = "Connected"
    var dotColor: Color = DesignTokens.Colors.success
    var textColor: Color = DesignTokens.Colors.textSecondary

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(textColor)
        }
        .accessibilityElement(children: .combine)
    }
}

enum HighlightProviderKind: Equatable {
    case readwise
    case markdown(MarkdownExportDialect)
}

struct CopyableAddressRow: View {
    var title: String? = nil
    var leadingSymbol: String? = nil
    let address: String
    let isCopied: Bool
    let onCopy: () -> Void

    var body: some View {
        Button(action: onCopy) {
            HStack(spacing: DesignTokens.Spacing.md) {
                if let leadingSymbol {
                    ConnectionBrandIcon(assetName: nil, fallbackSymbol: leadingSymbol)
                }

                VStack(alignment: .leading, spacing: 2) {
                    if let title {
                        Text(title)
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                        Text(address)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(address)
                            .font(DesignTokens.Typography.subheadline.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: DesignTokens.Spacing.sm)
                if isCopied {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Image(systemName: "checkmark")
                            .font(DesignTokens.Typography.captionSemibold)
                        Text("Copied")
                            .font(DesignTokens.Typography.captionSemibold)
                    }
                    .foregroundStyle(DesignTokens.Colors.success)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .background(DesignTokens.Colors.success.opacity(0.12), in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.94)))
                } else {
                    Image(systemName: "doc.on.doc")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            .animation(.easeInOut(duration: 0.18), value: isCopied)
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
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Group {
            if let assetName {
                Image(assetName)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(shape)
            } else {
                ZStack {
                    shape
                        .fill(Color(.tertiarySystemFill))
                    Image(systemName: fallbackSymbol)
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                }
                .frame(width: 28, height: 28)
                .clipShape(shape)
            }
        }
        .overlay(
            shape.strokeBorder(
                DesignTokens.Colors.hairlineBorder(for: colorScheme),
                lineWidth: DesignTokens.Border.hairline
            )
        )
        .accessibilityHidden(true)
    }
}

// MARK: - Notes & Highlights (Readwise and Markdown)

struct HighlightSyncProviderView: View {
    @Bindable var store: ReaderPodAppStore
    let providerName: String
    let brandAsset: String?
    let kind: HighlightProviderKind

    @State private var viewGeneration = UUID()
    @State private var readwiseToken: String = ""
    @State private var isAuthInvalid: Bool = false
    @State private var isValidatingCredentials: Bool = false
    @State private var isShowingSetupForm: Bool = false
    @State private var isCredentialsExpanded: Bool = false
    @State private var isMarkdownPreviewExpanded: Bool = false
    @State private var preparedMarkdownFileURL: URL?
    @State private var isSyncing: Bool = false
    @State private var syncStatusMessage: String?
    @State private var syncStatusIsNeutral: Bool = false
    @State private var copiedMarkdown: Bool = false
    @State private var isConfirmingDisconnect: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var isProviderConnected: Bool {
        switch kind {
        case .readwise: return store.integrationConfigured(.readwise)
        case .markdown: return false
        }
    }

    private func resetConnectionPresentation() {
        viewGeneration = UUID()
        readwiseToken = ""
        isAuthInvalid = false
        isShowingSetupForm = false
        isCredentialsExpanded = false
        isConfirmingDisconnect = false
        isValidatingCredentials = false
        isSyncing = false
        alertMessage = nil
        syncStatusMessage = nil
        preparedMarkdownFileURL = nil
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )
    }

    var body: some View {
        List {
            switch kind {
            case .readwise:
                readwiseContent
            case .markdown(let dialect):
                markdownExportContent(for: dialect)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(DesignTokens.Spacing.md)
        .navigationTitle(providerName)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: store.relatedSession?.epoch) { _, _ in resetConnectionPresentation() }
        .onDisappear { resetConnectionPresentation() }
        .task(id: store.annotations) {
            if case .markdown(let dialect) = kind, !store.annotations.isEmpty {
                let rendered = IntegrationMarkdownExporter.render(
                    dialect: dialect,
                    items: store.items,
                    annotations: store.annotations
                )
                preparedMarkdownFileURL = try? IntegrationMarkdownExporter.writeTemporaryMarkdownFile(
                    dialect: dialect,
                    markdown: rendered
                )
            } else {
                preparedMarkdownFileURL = nil
            }
        }
        .confirmationDialog("Disconnect \(providerName)?", isPresented: $isConfirmingDisconnect, titleVisibility: .visible) {
            Button("Disconnect \(providerName)", role: .destructive) { disconnectCurrentProvider() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("ReaderPod will stop syncing with \(providerName). Your highlights in ReaderPod won’t be affected.")
        }
        .alert(alertTitle, isPresented: isShowingAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func disconnectCurrentProvider() {
        guard let scope = store.localLibraryScope else { return }
        switch kind {
        case .readwise: store.disconnectConnection(.readwise, in: scope)
        case .markdown: return
        }
        resetConnectionPresentation()
    }

    @ViewBuilder
    private var readwiseContent: some View {
        Section {
            IntegrationHeroHeader(
                assetName: brandAsset,
                fallbackSymbol: "book.closed",
                title: "Readwise",
                subtitle: "Keep highlights and margin notes synced with Readwise.",
                isConnected: isProviderConnected ? true : nil,
                connectedLabel: isAuthInvalid ? "Check Credentials" : "Configured",
                badgeTint: isAuthInvalid ? DesignTokens.Colors.warning : nil
            )
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(Color.clear)
        }

        if !isProviderConnected && !isShowingSetupForm {
            Section {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { isShowingSetupForm = true }
                } label: {
                    Text("Connect Readwise")
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            }
        } else if !isProviderConnected {
            let hasReadwiseToken = !readwiseToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            Section {
                SecureField("Readwise Access Token", text: $readwiseToken)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if let tokenURL = URL(string: "https://readwise.io/access_token") {
                    Link(destination: tokenURL) {
                        Label("Find your token on Readwise", systemImage: "arrow.up.right.square")
                            .font(DesignTokens.Typography.subheadlineMedium)
                    }
                }
            } header: {
                Text("Access Token")
            } footer: {
                Text("Stored securely on this device.")
            }

            Section {
                Button {
                    saveAndConnectReadwise(collapseDisclosure: false)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isValidatingCredentials { ProgressView() }
                        Text(isValidatingCredentials ? "Verifying Readwise..." : "Save & Connect")
                    }
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .disabled(!hasReadwiseToken || isValidatingCredentials)
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            }
        } else {
            Section("Sync") {
                if HighlightExport(store: store).readwise.isEmpty {
                    Text("Highlight passages in any article to sync them to Readwise.")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } else {
                    Button {
                        syncToReadwise()
                    } label: {
                        let highlightCount = HighlightExport(store: store).readwise.count
                        let highlightLabel = highlightCount == 1 ? "1 Highlight" : "\(highlightCount) Highlights"
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isSyncing {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(isSyncing ? "Syncing to Readwise..." : "Sync \(highlightLabel)")
                        }
                    }
                    .disabled(isSyncing || isValidatingCredentials || HighlightExport(store: store).readwise.isEmpty)
                    Text("Sends your saved highlights, attached notes, titles, authors and source links to Readwise via ReaderPod.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let syncStatusMessage {
                    Label(syncStatusMessage, systemImage: syncStatusIsNeutral ? "info.circle" : "checkmark.circle.fill")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(syncStatusIsNeutral ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.success)
                }
            }

            Section {
                DisclosureGroup("Connection Settings", isExpanded: $isCredentialsExpanded) {
                    SecureField("Readwise Access Token", text: $readwiseToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        saveAndConnectReadwise(collapseDisclosure: true)
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isValidatingCredentials { ProgressView().controlSize(.small) }
                            Text(isValidatingCredentials ? "Verifying..." : "Save Changes")
                        }
                    }
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .disabled(isValidatingCredentials || readwiseToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section {
                Button("Disconnect Readwise", role: .destructive) {
                    isConfirmingDisconnect = true
                }
            }
        }
    }

    private func presentAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    private func saveAndConnectReadwise(collapseDisclosure: Bool) {
        let key = readwiseToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isValidatingCredentials, !isSyncing else { return }
        guard !key.isEmpty, key.rangeOfCharacter(from: .controlCharacters) == nil else {
            presentAlert(title: "Check Credentials", message: "Enter a valid Readwise access token.")
            return
        }
        let viewID = viewGeneration
        guard let action = IntegrationAction.capture(store, for: .readwise, matching: {
            viewGeneration == viewID && readwiseToken.trimmingCharacters(in: .whitespacesAndNewlines) == key
        }) else { unavailable(); return }
        isValidatingCredentials = true
        syncStatusMessage = nil
        Task { @MainActor in
            defer { if viewGeneration == viewID { isValidatingCredentials = false } }
            do {
                try await IntegrationsService.shared.validateReadwiseToken(key, action: action)
                guard action.isCurrent() else { return }
                let installed = try await action.install(.init(token: key), in: store)
                guard viewID == viewGeneration, action.scope == store.localLibraryScope,
                      store.connectionGenerations[.readwise] == installed else { return }
                readwiseToken = ""
                isAuthInvalid = false
                isShowingSetupForm = false
                if collapseDisclosure { isCredentialsExpanded = false }
                syncStatusIsNeutral = false
                syncStatusMessage = "Readwise connection verified."
            } catch {
                guard action.isCurrent() else { return }
                let message = (error as? IntegrationActionError)?.localizedDescription ??
                    "Check your credentials, access and internet connection. No new credentials were saved."
                presentAlert(title: "Couldn’t Verify Readwise", message: message)
            }
        }
    }

    private func unavailable() {
        presentAlert(title: "Connection Unavailable", message: "Check the current account and unlock this device before continuing.")
    }

    private func failure(_ error: Error, progress: ProviderBatchProgress, noun: String) {
        if case .serverError(let code, _) = error as? IntegrationsError, code == 401 || code == 403 {
            isAuthInvalid = true
        }
        let report = progress.stopped(error, noun: noun)
        syncStatusIsNeutral = true
        syncStatusMessage = report
        presentAlert(title: "Export Stopped", message: report)
    }

    @ViewBuilder
    private func markdownExportContent(for dialect: MarkdownExportDialect) -> some View {
        Section {
            IntegrationHeroHeader(
                assetName: brandAsset,
                fallbackSymbol: "doc.richtext",
                title: providerName,
                subtitle: "Export your highlights formatted for \(providerName)."
            )
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(Color.clear)
        }

        if store.annotations.isEmpty {
            Section {
                Text("Highlight passages in any article to export them for \(providerName).")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }
        } else {
            if let exportedFileURL = preparedMarkdownFileURL {
                Section {
                    ShareLink(item: exportedFileURL) {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "square.and.arrow.up")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                            Text("Export for \(providerName)")
                        }
                    }
                    .buttonStyle(IntegrationPrimaryButtonStyle())
                    .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                    .listRowBackground(Color.clear)
                }
            }

            Section {
                Button {
                    let rendered = IntegrationMarkdownExporter.render(
                        dialect: dialect,
                        items: store.items,
                        annotations: store.annotations
                    )
                    UIPasteboard.general.string = rendered
                    ClipboardLinkPromptModifier.markInternalCopyHandled()
                    copiedMarkdown = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(2))
                        copiedMarkdown = false
                    }
                } label: {
                    Label(
                        copiedMarkdown ? "Copied" : "Copy as Markdown",
                        systemImage: copiedMarkdown ? "checkmark" : "doc.on.doc"
                    )
                }

                DisclosureGroup("Preview Export", isExpanded: $isMarkdownPreviewExpanded) {
                    let rendered = IntegrationMarkdownExporter.render(
                        dialect: dialect,
                        items: store.items,
                        annotations: store.annotations
                    )
                    Text(String(rendered.prefix(1200)))
                        .font(DesignTokens.Typography.caption.monospaced())
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .textSelection(.enabled)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                }
            }
        }
    }

    private func syncToReadwise() {
        guard !isSyncing, !isValidatingCredentials else { return }
        let payloads = HighlightExport(store: store).readwise
        let excluded = max(0, store.annotations.count - payloads.count)
        guard !payloads.isEmpty else {
            presentAlert(title: "No Highlights to Export", message: "Select text in a saved item first.")
            return
        }
        let viewID = viewGeneration
        guard let action = IntegrationAction.capture(store, for: .readwise, matching: { viewGeneration == viewID })
        else { unavailable(); return }
        isSyncing = true
        syncStatusMessage = nil
        Task { @MainActor in
            defer { if viewID == viewGeneration { isSyncing = false } }
            guard let secret = await action.savedSecret(), HighlightExport(store: store).readwise == payloads else {
                if action.isCurrent() { unavailable() }
                return
            }
            do {
                let receipt = try await IntegrationsService.shared.syncToReadwise(
                    action: action, token: secret.token, highlights: payloads
                )
                guard action.isCurrent() else { return }
                isAuthInvalid = false
                let changed = receipt.changedHighlights
                syncStatusIsNeutral = changed == 0 || excluded > 0
                let message = changed == 0 ? "No highlights changed in Readwise." : "Highlights changed in Readwise: \(changed)."
                let skipped = excluded > 0 ? " Unlinked or note-only entries not sent: \(excluded)." : ""
                syncStatusMessage = message + skipped
            } catch {
                guard action.isCurrent() else { return }
                failure(error, progress: .init(count: 1), noun: "Readwise requests")
            }
        }
    }
}

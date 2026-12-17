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
    @State private var gmailAccountEmail: String? = IntegrationCredentialStore.load(.gmailAccountEmail)
    @State private var isNotionConnected: Bool = IntegrationCredentialStore.hasCredential(.notionAPIKey)
        && IntegrationCredentialStore.hasCredential(.notionDatabaseID)
    @State private var isNotionAuthInvalid: Bool = IntegrationsService.isNotionAuthInvalid
    @State private var isReadwiseConnected: Bool = IntegrationCredentialStore.hasCredential(.readwiseToken)
    @State private var isReadwiseAuthInvalid: Bool = IntegrationsService.isReadwiseAuthInvalid
    @State private var isKindleVerified: Bool = IntegrationsService.isKindleVerified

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
        HighlightProvider(id: "notion", name: "Notion", brandAsset: "BrandNotion", fallbackSymbol: "doc.text", kind: .notion),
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
                            EmptyView()
                        }
                    }
                    .padding(.vertical, 2)
                }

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
            } header: {
                Text("Newsletters")
            } footer: {
                Text("Sync newsletters automatically from Gmail or forward issues to your ReaderPod email.")
            }

            // Section 2: Kindle
            Section("Kindle") {
                NavigationLink {
                    SendToKindleDetailView(store: store)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: "BrandKindle", fallbackSymbol: "book")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Send to Kindle")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            if KindleEmailValidator.isValidKindleEmail(store.userKindleEmail) {
                                Text(store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines))
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer(minLength: DesignTokens.Spacing.sm)
                        if KindleEmailValidator.isValidKindleEmail(store.userKindleEmail) {
                            if isKindleVerified {
                                ConnectionStatusIndicator()
                            } else {
                                ConnectionStatusIndicator(
                                    label: "Configured",
                                    dotColor: DesignTokens.Colors.textSecondary,
                                    textColor: DesignTokens.Colors.textSecondary
                                )
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // Section 3: Notes & Highlights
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
                                if isProviderAuthInvalid(provider.kind) {
                                    ConnectionStatusIndicator(
                                        label: "Reconnect",
                                        dotColor: DesignTokens.Colors.warning,
                                        textColor: DesignTokens.Colors.warning
                                    )
                                } else {
                                    ConnectionStatusIndicator()
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            // Section 4: Import (gated behind external_app_import_enabled; underlying code preserved)
            if LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled) {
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
                                Text("Instapaper, Readwise, Kindle, and files")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 2)
                    }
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
        .navigationTitle(
            LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled)
                ? "Imports & Connections"
                : "Connections"
        )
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
        gmailAccountEmail = IntegrationCredentialStore.load(.gmailAccountEmail)
        isNotionConnected = IntegrationCredentialStore.hasCredential(.notionAPIKey)
            && IntegrationCredentialStore.hasCredential(.notionDatabaseID)
        isNotionAuthInvalid = IntegrationsService.isNotionAuthInvalid
        isReadwiseConnected = IntegrationCredentialStore.hasCredential(.readwiseToken)
        isReadwiseAuthInvalid = IntegrationsService.isReadwiseAuthInvalid
        isKindleVerified = IntegrationsService.isKindleVerified
    }

    private func isProviderConnected(_ kind: HighlightProviderKind) -> Bool {
        switch kind {
        case .notion: return isNotionConnected
        case .readwise: return isReadwiseConnected
        case .markdown: return false
        }
    }

    private func isProviderAuthInvalid(_ kind: HighlightProviderKind) -> Bool {
        switch kind {
        case .notion: return isNotionAuthInvalid
        case .readwise: return isReadwiseAuthInvalid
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
    case notion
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

// MARK: - Highlight Sync Providers (Notion, Readwise, Obsidian, Roam, Logseq)

struct HighlightSyncProviderView: View {
    @Bindable var store: ReaderPodAppStore
    let providerName: String
    let brandAsset: String?
    let kind: HighlightProviderKind

    private enum ProviderRetryKind {
        case notionValidate(collapseDisclosure: Bool)
        case readwiseValidate(collapseDisclosure: Bool)
        case notionSync
        case notionImport
        case readwiseSync
    }

    private enum ProviderAlertAction {
        case none
        case retry(ProviderRetryKind)
        case editCredentialsAndRetry(ProviderRetryKind)
    }

    @State private var notionAPIKey: String = ""
    @State private var notionDatabaseID: String = ""
    @State private var readwiseToken: String = ""
    @State private var isConnectedState: Bool = false
    @State private var isAuthInvalid: Bool = false
    @State private var isValidatingCredentials: Bool = false
    @State private var isShowingSetupForm: Bool = false
    @State private var isCredentialsExpanded: Bool = false
    @State private var isMarkdownPreviewExpanded: Bool = false
    @State private var preparedMarkdownFileURL: URL?
    @State private var isSyncing: Bool = false
    @State private var syncProgressLabel: String?
    @State private var isImportingFromNotion: Bool = false
    @State private var syncStatusMessage: String?
    @State private var syncStatusIsNeutral: Bool = false
    @State private var copiedMarkdown: Bool = false
    @State private var isConfirmingDisconnect: Bool = false
    @State private var alertAction: ProviderAlertAction = .none
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var isProviderConnected: Bool {
        isConnectedState
    }

    private func refreshConnectedState() {
        switch kind {
        case .notion:
            isConnectedState = IntegrationCredentialStore.hasCredential(.notionAPIKey)
                && IntegrationCredentialStore.hasCredential(.notionDatabaseID)
            isAuthInvalid = isConnectedState && IntegrationsService.isNotionAuthInvalid
        case .readwise:
            isConnectedState = IntegrationCredentialStore.hasCredential(.readwiseToken)
            isAuthInvalid = isConnectedState && IntegrationsService.isReadwiseAuthInvalid
        case .markdown:
            isConnectedState = false
            isAuthInvalid = false
        }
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
            case .notion:
                notionContent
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
        .onAppear {
            notionAPIKey = IntegrationCredentialStore.load(.notionAPIKey) ?? ""
            notionDatabaseID = IntegrationCredentialStore.load(.notionDatabaseID) ?? ""
            readwiseToken = IntegrationCredentialStore.load(.readwiseToken) ?? ""
            refreshConnectedState()
        }
        .task(id: store.annotations.count) {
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
            switch alertAction {
            case .editCredentialsAndRetry(let retryKind):
                Button("Edit Credentials") { alertAction = .none; withAnimation(.easeInOut(duration: 0.2)) { isCredentialsExpanded = true } }
                Button("Retry") { alertAction = .none; performRetry(retryKind) }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .retry(let retryKind):
                Button("Retry") { alertAction = .none; performRetry(retryKind) }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func performRetry(_ retryKind: ProviderRetryKind) {
        switch retryKind {
        case .notionValidate(let collapse): saveAndConnectNotion(collapseDisclosure: collapse)
        case .readwiseValidate(let collapse): saveAndConnectReadwise(collapseDisclosure: collapse)
        case .notionSync: syncToNotion()
        case .notionImport: importFromNotion()
        case .readwiseSync: syncToReadwise()
        }
    }

    private func disconnectCurrentProvider() {
        switch kind {
        case .notion:
            IntegrationCredentialStore.delete(.notionAPIKey)
            IntegrationCredentialStore.delete(.notionDatabaseID)
            IntegrationsService.setNotionAuthInvalid(false)
            notionAPIKey = ""; notionDatabaseID = ""
        case .readwise:
            IntegrationCredentialStore.delete(.readwiseToken)
            IntegrationsService.setReadwiseAuthInvalid(false)
            readwiseToken = ""
        case .markdown: break
        }
        syncStatusMessage = nil
        isShowingSetupForm = false
        refreshConnectedState()
    }

    @ViewBuilder
    private var notionContent: some View {
        Section {
            IntegrationHeroHeader(
                assetName: brandAsset,
                fallbackSymbol: "doc.text",
                title: "Notion",
                subtitle: "Sync highlights to a Notion database or bring saved pages into your Queue.",
                isConnected: isProviderConnected ? true : nil,
                connectedLabel: isAuthInvalid ? "Credentials Invalid" : "Connected",
                badgeTint: isAuthInvalid ? DesignTokens.Colors.warning : nil
            )
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowBackground(Color.clear)
        }

        if !isProviderConnected && !isShowingSetupForm {
            Section {
                Button { withAnimation(.easeInOut(duration: 0.2)) { isShowingSetupForm = true } } label: {
                    Text("Connect Notion")
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            }
        } else if !isProviderConnected {
            let hasNotionCredentials = !notionAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !notionDatabaseID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

            Section {
                SecureField("Notion Secret Key", text: $notionAPIKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("Database URL or ID", text: $notionDatabaseID).textInputAutocapitalization(.never).autocorrectionDisabled()
                if let notionURL = URL(string: "https://www.notion.so/profile/integrations") {
                    Link(destination: notionURL) {
                        Label("Open Notion Integrations", systemImage: "arrow.up.right.square").font(DesignTokens.Typography.subheadlineMedium)
                    }
                }
            } header: { Text("Notion Setup") } footer: {
                Text("Create an integration in Notion, share your database with it, then paste your secret key and database link above.")
            }

            Section {
                Button { saveAndConnectNotion(collapseDisclosure: false) } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isValidatingCredentials { ProgressView() }
                        Text(isValidatingCredentials ? "Verifying Notion..." : "Save & Connect")
                    }
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .disabled(!hasNotionCredentials || isValidatingCredentials)
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            }
        } else {
            let isBusy = isSyncing || isImportingFromNotion || isValidatingCredentials

            Section("Sync") {
                Button { syncToNotion() } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isSyncing { ProgressView() } else { Image(systemName: "arrow.triangle.2.circlepath") }
                        Text(isSyncing ? (syncProgressLabel ?? "Syncing to Notion...") : "Sync Highlights to Notion")
                    }
                }
                .disabled(isBusy)

                Button { importFromNotion() } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isImportingFromNotion { ProgressView() } else { Image(systemName: "square.and.arrow.down") }
                        Text(isImportingFromNotion ? "Importing from Notion..." : "Import from Notion")
                    }
                }
                .disabled(isBusy)

                if let syncStatusMessage {
                    Label(syncStatusMessage, systemImage: syncStatusIsNeutral ? "info.circle" : "checkmark.circle.fill")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(syncStatusIsNeutral ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.success)
                }
            }

            Section {
                DisclosureGroup("Connection Settings", isExpanded: $isCredentialsExpanded) {
                    SecureField("Notion Secret Key", text: $notionAPIKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Database URL or ID", text: $notionDatabaseID).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button { saveAndConnectNotion(collapseDisclosure: true) } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isValidatingCredentials { ProgressView().controlSize(.small) }
                            Text(isValidatingCredentials ? "Verifying..." : "Save Changes")
                        }
                    }
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .disabled(isValidatingCredentials
                              || notionAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || notionDatabaseID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            Section {
                Button("Disconnect Notion", role: .destructive) { isConfirmingDisconnect = true }
            }
        }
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
                connectedLabel: isAuthInvalid ? "Credentials Invalid" : "Connected",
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
                if store.annotations.isEmpty {
                    Text("Highlight passages in any article to sync them to Readwise.")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } else {
                    Button {
                        syncToReadwise()
                    } label: {
                        let highlightCount = store.annotations.count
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
                    .disabled(isSyncing || isValidatingCredentials)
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

    private func presentAlert(title: String, message: String, action: ProviderAlertAction = .none) {
        alertAction = action
        alertTitle = title
        alertMessage = message
    }

    private func saveAndConnectNotion(collapseDisclosure: Bool) {
        let key = notionAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let dbID = IntegrationsService.normalizeNotionDatabaseID(notionDatabaseID)
        guard !key.isEmpty, !dbID.isEmpty, !isValidatingCredentials else { return }
        isValidatingCredentials = true
        syncStatusMessage = nil
        Task { @MainActor in
            defer { isValidatingCredentials = false }
            do {
                try await IntegrationsService.shared.validateNotionCredentials(apiKey: key, databaseID: dbID)
                IntegrationCredentialStore.save(key, for: .notionAPIKey)
                IntegrationCredentialStore.save(dbID, for: .notionDatabaseID)
                notionDatabaseID = dbID
                IntegrationsService.setNotionAuthInvalid(false)
                refreshConnectedState()
                isShowingSetupForm = false
                if collapseDisclosure { isCredentialsExpanded = false }
                syncStatusIsNeutral = false
                syncStatusMessage = "Notion connection verified."
            } catch {
                let authFailed = isAuthFailure(error, includeNotFound: true)
                presentAlert(
                    title: authFailed ? "Invalid Notion Credentials" : "Couldn’t Verify Notion",
                    message: authFailed
                        ? "Notion couldn’t verify your secret key or database access. Make sure your integration is shared with this database and try again."
                        : "We couldn’t reach Notion right now. Check your internet connection and try again.",
                    action: .retry(.notionValidate(collapseDisclosure: collapseDisclosure))
                )
            }
        }
    }

    private func saveAndConnectReadwise(collapseDisclosure: Bool) {
        let clean = readwiseToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !isValidatingCredentials else { return }
        isValidatingCredentials = true
        syncStatusMessage = nil
        Task { @MainActor in
            defer { isValidatingCredentials = false }
            do {
                try await IntegrationsService.shared.validateReadwiseToken(clean)
                IntegrationCredentialStore.save(clean, for: .readwiseToken)
                IntegrationsService.setReadwiseAuthInvalid(false)
                refreshConnectedState()
                isShowingSetupForm = false
                if collapseDisclosure { isCredentialsExpanded = false }
                syncStatusIsNeutral = false
                syncStatusMessage = "Readwise connection verified."
            } catch {
                let authFailed = isAuthFailure(error, includeNotFound: false)
                presentAlert(
                    title: authFailed ? "Invalid Readwise Token" : "Couldn’t Verify Readwise",
                    message: authFailed
                        ? "Readwise rejected this access token. Check your token at readwise.io/access_token and try again."
                        : "We couldn’t reach Readwise right now. Check your internet connection and try again.",
                    action: .retry(.readwiseValidate(collapseDisclosure: collapseDisclosure))
                )
            }
        }
    }

    private func isAuthFailure(_ error: Error, includeNotFound: Bool) -> Bool {
        guard case .serverError(let code, _) = error as? IntegrationsError else { return false }
        return code == 401 || code == 403 || (includeNotFound && (code == 404 || code == 400))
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

    private func syncToNotion() {
        guard let key = IntegrationCredentialStore.load(.notionAPIKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let rawDB = IntegrationCredentialStore.load(.notionDatabaseID)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty, !rawDB.isEmpty else {
            presentAlert(title: "Notion Not Connected", message: "Save your Notion secret key and database ID in Connection Settings first.", action: .editCredentialsAndRetry(.notionSync))
            return
        }
        let dbID = IntegrationsService.normalizeNotionDatabaseID(rawDB)

        let payloads = buildNotionSyncPayloads()
        guard !payloads.isEmpty else {
            presentAlert(title: "No Articles Yet", message: "Save an article or highlight a passage before syncing to Notion.")
            return
        }

        isSyncing = true
        syncProgressLabel = payloads.count > 1 ? "Syncing 1 of \(payloads.count) to Notion..." : "Syncing to Notion..."
        syncStatusMessage = nil
        syncStatusIsNeutral = false
        Task { @MainActor in
            defer { isSyncing = false; syncProgressLabel = nil }
            var syncedArticles = 0
            var syncedHighlights = 0
            var failedCount = 0
            var encounteredAuthError = false

            for (index, payload) in payloads.enumerated() {
                if payloads.count > 1 { syncProgressLabel = "Syncing \(index + 1) of \(payloads.count) to Notion..." }
                do {
                    _ = try await IntegrationsService.shared.syncToNotion(apiKey: key, databaseID: dbID, article: payload)
                    syncedArticles += 1
                    syncedHighlights += payload.highlights.count
                } catch {
                    failedCount += 1
                    if isAuthFailure(error, includeNotFound: true) { encounteredAuthError = true; break }
                }
            }

            if syncedArticles == 0 {
                if encounteredAuthError {
                    IntegrationsService.setNotionAuthInvalid(true)
                    isAuthInvalid = true
                    presentAlert(
                        title: "Notion Authorization Failed",
                        message: "Your Notion secret key or database access was rejected. Update your credentials or try again.",
                        action: .editCredentialsAndRetry(.notionSync)
                    )
                } else {
                    presentAlert(
                        title: "Couldn’t Sync to Notion",
                        message: "We couldn’t reach Notion right now. Check your internet connection and try again.",
                        action: .retry(.notionSync)
                    )
                }
                return
            }

            isAuthInvalid = false
            syncStatusIsNeutral = false
            let articleWord = syncedArticles == 1 ? "article" : "articles"
            if payloads.count == 1, let only = payloads.first {
                syncStatusMessage = "Synced \"\(only.title)\" to Notion."
            } else if syncedHighlights > 0 {
                let highlightWord = syncedHighlights == 1 ? "highlight" : "highlights"
                syncStatusMessage = "Synced \(syncedArticles) \(articleWord) (\(syncedHighlights) \(highlightWord)) to Notion."
            } else {
                syncStatusMessage = "Synced \(syncedArticles) \(articleWord) to Notion."
            }

            if failedCount > 0 {
                let failedWord = failedCount == 1 ? "article" : "articles"
                presentAlert(
                    title: "Partial Notion Sync",
                    message: "Synced \(syncedArticles) of \(payloads.count) articles. \(failedCount) \(failedWord) couldn’t be delivered — try again shortly.",
                    action: .retry(.notionSync)
                )
            }
        }
    }

    private static func deduplicatedNotes(topNote: String = "", annotations: [ReaderAnnotation]) -> [String] {
        var notes: [String] = []
        var seen = Set<String>()
        let trimmedTop = topNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTop.isEmpty && seen.insert(trimmedTop).inserted { notes.append(trimmedTop) }
        for ann in annotations {
            let trimmed = ann.noteBody.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted { notes.append(trimmed) }
        }
        return notes
    }

    private func buildNotionSyncPayloads() -> [NotionArticleSyncPayload] {
        var payloads: [NotionArticleSyncPayload] = []
        var coveredAnnotationIDs = Set<String>()

        for item in store.items {
            let matching = store.annotations.filter { $0.articleID == item.articleID || $0.itemID == item.id }
            let trimmedTopNote = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !matching.isEmpty || !trimmedTopNote.isEmpty else { continue }
            matching.forEach { coveredAnnotationIDs.insert($0.id) }
            let highlights = matching.map { $0.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            payloads.append(NotionArticleSyncPayload(
                title: item.title, url: item.canonicalURL, author: item.authors.joined(separator: ", "),
                highlights: highlights, notes: Self.deduplicatedNotes(topNote: trimmedTopNote, annotations: matching)
            ))
        }

        let orphans = store.annotations.filter { !coveredAnnotationIDs.contains($0.id) }
        for (_, group) in Dictionary(grouping: orphans, by: \.articleID).sorted(by: { $0.key < $1.key }) {
            guard let first = group.first else { continue }
            let highlights = group.map { $0.quotedText.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            payloads.append(NotionArticleSyncPayload(
                title: first.articleTitle.isEmpty ? "Untitled Article" : first.articleTitle, url: "",
                author: first.sourceDomain, highlights: highlights, notes: Self.deduplicatedNotes(annotations: group)
            ))
        }

        if payloads.isEmpty {
            for item in store.items.prefix(10) {
                let trimmedNote = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
                payloads.append(NotionArticleSyncPayload(
                    title: item.title, url: item.canonicalURL, author: item.authors.joined(separator: ", "),
                    highlights: [], notes: trimmedNote.isEmpty ? [] : [trimmedNote]
                ))
            }
        }
        return payloads
    }

    private func importFromNotion() {
        guard let key = IntegrationCredentialStore.load(.notionAPIKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let rawDB = IntegrationCredentialStore.load(.notionDatabaseID)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty, !rawDB.isEmpty else {
            presentAlert(title: "Notion Not Connected", message: "Save your Notion secret key and database ID in Connection Settings first.", action: .editCredentialsAndRetry(.notionImport))
            return
        }
        let dbID = IntegrationsService.normalizeNotionDatabaseID(rawDB)

        isImportingFromNotion = true
        syncStatusMessage = nil
        syncStatusIsNeutral = false
        Task { @MainActor in
            defer { isImportingFromNotion = false }
            do {
                let response = try await IntegrationsService.shared.importFromNotion(apiKey: key, databaseID: dbID, pageSize: 50)
                isAuthInvalid = false
                let summary = store.importParsedEntries(response.pages.map(Self.importedEntry(from:)))
                if response.pages.isEmpty {
                    syncStatusIsNeutral = true
                    syncStatusMessage = "No pages found in this Notion database."
                } else if summary.itemsAdded > 0 {
                    let noun = summary.itemsAdded == 1 ? "page" : "pages"
                    syncStatusIsNeutral = false
                    syncStatusMessage = "Imported \(summary.itemsAdded) \(noun) from Notion into your Queue."
                } else {
                    let noun = response.pages.count == 1 ? "page" : "pages"
                    syncStatusIsNeutral = true
                    syncStatusMessage = "Checked \(response.pages.count) Notion \(noun) — already in your library."
                }
            } catch {
                if isAuthFailure(error, includeNotFound: true) {
                    IntegrationsService.setNotionAuthInvalid(true)
                    isAuthInvalid = true
                    presentAlert(
                        title: "Notion Authorization Failed",
                        message: "Your Notion secret key or database access was rejected. Update your credentials or try again.",
                        action: .editCredentialsAndRetry(.notionImport)
                    )
                } else {
                    presentAlert(
                        title: "Couldn’t Import from Notion",
                        message: "We couldn’t reach Notion right now. Check your internet connection and try again.",
                        action: .retry(.notionImport)
                    )
                }
            }
        }
    }

    private static func importedEntry(from page: NotionImportedPage) -> ImportedLibraryEntry {
        let trimmedSource = page.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedPageURL = page.url.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasExternalSource = trimmedSource.lowercased().hasPrefix("http://") || trimmedSource.lowercased().hasPrefix("https://")
        let effectiveURL = hasExternalSource ? trimmedSource : (!trimmedPageURL.isEmpty ? trimmedPageURL : "https://www.notion.so/\(page.id.replacingOccurrences(of: "-", with: ""))")
        let rawHost = URL(string: effectiveURL)?.host ?? "notion.so"
        let domain = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let trimmedSummary = page.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let blocks: [ContentBlock] = (!hasExternalSource && !trimmedSummary.isEmpty)
            ? [ContentBlock(locatorID: LocatorBuilder.blockLocator(position: 0, plainText: trimmedSummary), position: 0, blockType: "paragraph", plainText: trimmedSummary)]
            : []
        return ImportedLibraryEntry(
            id: page.id,
            title: page.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled Notion Page" : page.title,
            author: "Notion", domain: domain, sourceURL: effectiveURL,
            tags: page.tags.isEmpty ? ["notion"] : page.tags, note: trimmedSummary, blocks: blocks
        )
    }

    private func syncToReadwise() {
        guard let token = IntegrationCredentialStore.load(.readwiseToken)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            presentAlert(title: "Readwise Not Connected", message: "Save your Readwise access token in Connection Settings first.", action: .editCredentialsAndRetry(.readwiseSync))
            return
        }

        let itemsByArticleID = Dictionary(store.items.map { ($0.articleID, $0) }, uniquingKeysWith: { first, _ in first })
        let payloads: [ReadwiseHighlightPayload] = store.annotations.enumerated().map { idx, ann in
            let item = itemsByArticleID[ann.articleID]
            let blockIndex = item?.blocks.firstIndex(where: { $0.locatorID == ann.locatorID })
            let loc = ReadwiseHighlightPayload.numericLocationString(from: ann.locatorID, fallbackIndex: blockIndex ?? (idx + 1))
            let validSourceURL: String? = {
                guard let raw = item?.canonicalURL.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty,
                      let parsed = URL(string: raw),
                      let scheme = parsed.scheme?.lowercased(),
                      scheme == "http" || scheme == "https" else {
                    return nil
                }
                return raw
            }()
            return ReadwiseHighlightPayload(
                text: ann.quotedText, title: item?.title ?? ann.articleTitle,
                author: item?.authors.joined(separator: ", "), sourceURL: validSourceURL,
                note: ann.noteBody.isEmpty ? nil : ann.noteBody, location: loc
            )
        }
        guard !payloads.isEmpty else {
            presentAlert(title: "No Highlights to Sync", message: "Highlight at least one passage in any article before syncing to Readwise.")
            return
        }

        isSyncing = true
        syncStatusMessage = nil
        syncStatusIsNeutral = false
        Task { @MainActor in
            defer { isSyncing = false }
            do {
                let result = try await IntegrationsService.shared.syncToReadwise(token: token, highlights: payloads)
                isAuthInvalid = false
                let noun = result.syncedCount == 1 ? "highlight" : "highlights"
                syncStatusIsNeutral = false
                syncStatusMessage = "Synced \(result.syncedCount) \(noun) to Readwise."
            } catch {
                if isAuthFailure(error, includeNotFound: false) {
                    IntegrationsService.setReadwiseAuthInvalid(true)
                    isAuthInvalid = true
                    presentAlert(
                        title: "Readwise Authorization Failed",
                        message: "Your Readwise access token was rejected. Update your credentials or try again.",
                        action: .editCredentialsAndRetry(.readwiseSync)
                    )
                } else {
                    presentAlert(
                        title: "Couldn’t Sync to Readwise",
                        message: "We couldn’t reach Readwise right now. Check your internet connection and try again.",
                        action: .retry(.readwiseSync)
                    )
                }
            }
        }
    }
}


import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 06C · Connections, Import a library & AI Agents (MCP) (`33:422`–`33:1163`)

struct ConnectionsSettingsView: View {
    @Bindable var store: ReaderPodAppStore

    @State private var copiedForwardingAddress: Bool = false
    @State private var isPresentingInboxForwardingInfo: Bool = false
    @State private var gmailHealth: GmailConnectionHealth = .disconnected
    @State private var gmailAccountEmail: String? = nil
    @State private var isReadwiseConnected: Bool = false
    @State private var isReadwiseAuthInvalid: Bool = false
    @State private var serverForwardingAddress: String? = nil
    @State private var isLoadingForwardingAddress: Bool = false
    @State private var forwardingAddressRequiresSignIn: Bool = false
    @State private var forwardingAddressLoadFailed: Bool = false

    private struct NewsletterAliasResponseDTO: Decodable {
        let address: String
        let status: String?
    }

    private var isGmailSyncEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled)
    }

    private var isDataExportEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.dataExportEnabled)
    }

    private var isExternalAppImportEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled)
    }

    private var resolvedForwardingAddress: String? {
        guard store.hasPlusAccess,
              let currentUserID = LiveServicesManager.currentUserID,
              !currentUserID.isEmpty,
              !forwardingAddressRequiresSignIn else {
            return nil
        }
        if let server = Self.validatedServerForwardingAddress(serverForwardingAddress) {
            return server
        }
        if let cachedOwner = UserDefaults.standard.string(forKey: Self.forwardingAliasOwnerDefaultsKey),
           !cachedOwner.isEmpty,
           cachedOwner != currentUserID {
            return nil
        }
        return Self.validatedServerForwardingAddress(store.newsletterForwardingAddress)
    }

    private static let forwardingAliasDefaultsKey = "readerpod.forwarding.inboxAlias"
    private static let forwardingAliasOwnerDefaultsKey = "readerpod.forwarding.inboxAliasOwnerID"

    private static func validatedServerForwardingAddress(_ raw: String?) -> String? {
        ReaderPodAppStore.validatedServerForwardingAddress(raw)
    }

    private struct HighlightProvider: Identifiable {
        let id: String
        let name: String
        let brandAsset: String?
        let fallbackSymbol: String
        let kind: HighlightProviderKind
    }

    private var visibleHighlightProviders: [HighlightProvider] {
        var providers: [HighlightProvider] = [
            HighlightProvider(
                id: "readwise",
                name: "Readwise",
                brandAsset: "BrandReadwise",
                fallbackSymbol: "book.closed",
                kind: .readwise
            )
        ]
        if isDataExportEnabled {
            providers.append(contentsOf: [
                HighlightProvider(
                    id: "obsidian",
                    name: "Obsidian",
                    brandAsset: "BrandObsidian",
                    fallbackSymbol: "diamond",
                    kind: .markdown(.obsidian)
                ),
                HighlightProvider(
                    id: "roam",
                    name: "Roam Research",
                    brandAsset: nil,
                    fallbackSymbol: "point.3.connected.trianglepath.dotted",
                    kind: .markdown(.roam)
                ),
                HighlightProvider(
                    id: "logseq",
                    name: "Logseq",
                    brandAsset: nil,
                    fallbackSymbol: "square.stack.3d.up",
                    kind: .markdown(.logseq)
                )
            ])
        }
        return providers
    }

    var body: some View {
        List {
            // Section 1: Newsletters
            Section {
                if isGmailSyncEnabled {
                    if store.hasPlusAccess {
                        NavigationLink {
                            GmailConnectionDetailView(store: store, forwardingAddress: resolvedForwardingAddress ?? "")
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.md) {
                                ConnectionBrandIcon(assetName: "BrandGmail", fallbackSymbol: "envelope")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: "Gmail")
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
                    } else {
                        lockedNewsletterRow(
                            title: String(localized: "Gmail"),
                            subtitle: String(localized: "Sync newsletters with Plus or Pro"),
                            assetName: "BrandGmail",
                            fallbackSymbol: "envelope",
                            identifier: "settings.connections.gmailLocked"
                        )
                    }
                }

                forwardingAddressRow

                Button {
                    if store.hasPlusAccess {
                        isPresentingInboxForwardingInfo = true
                    } else {
                        presentNewsletterPaywall()
                    }
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: nil, fallbackSymbol: "questionmark.circle")
                        Text("How Forwarding Works")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                        if !store.hasPlusAccess {
                            Spacer(minLength: DesignTokens.Spacing.sm)
                            plusTierBadge
                        }
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Newsletters")
            } footer: {
                Text(
                    isGmailSyncEnabled
                        ? String(localized: "Connect Gmail or forward issues to your personal ReaderPod email.")
                        : String(localized: "Forward newsletter issues to your personal ReaderPod email to read them in your Feeds.")
                )
            }

            // Section 2: Notes & Highlights
            Section("Notes & Highlights") {
                ForEach(visibleHighlightProviders) { provider in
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
                                Text(verbatim: provider.name)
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

            // Section 3: Import (gated behind external_app_import_enabled; underlying code preserved)
            if isExternalAppImportEnabled {
                Section("Import") {
                    NavigationLink {
                        ImportLibraryView(store: store, forwardingAddress: resolvedForwardingAddress ?? "")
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

            // Section 4: Advanced (progressive disclosure — moved out of root Profile)
            Section("Advanced") {
                NavigationLink {
                    MCPAgentSettingsView()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        ConnectionBrandIcon(assetName: nil, fallbackSymbol: "link")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Connect AI Agents (MCP)")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                            Text("Claude Code, Cursor & Antigravity")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .accessibilityIdentifier("settings.connections.mcp")
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(DesignTokens.Spacing.md)
        .navigationTitle(
            isExternalAppImportEnabled
                ? String(localized: "Imports & Connections")
                : String(localized: "Connections")
        )
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            refreshConnectionBadges()
        }
        .task {
            guard store.hasPlusAccess else { return }
            await loadGmailBadgeIfEnabled()
            await loadServerForwardingAddress()
        }
        .onChange(of: store.hasPlusAccess) { _, hasAccess in
            if hasAccess {
                Task {
                    await loadGmailBadgeIfEnabled()
                    await loadServerForwardingAddress()
                }
            } else {
                gmailHealth = .disconnected
                gmailAccountEmail = nil
                serverForwardingAddress = nil
                isPresentingInboxForwardingInfo = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            guard store.hasPlusAccess else { return }
            Task { await loadGmailBadgeIfEnabled() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.authDidChange"))) { _ in
            guard store.hasPlusAccess else { return }
            Task { await loadServerForwardingAddress() }
        }
        .sheet(isPresented: $isPresentingInboxForwardingInfo) {
            ForwardNewslettersView(forwardingAddress: resolvedForwardingAddress ?? "", store: store)
        }
    }

    private func presentNewsletterPaywall() {
        store.paywallPreferredTier = .plus
        store.isPresentingProPaywall = true
    }

    private var plusTierBadge: some View {
        Text("Plus")
            .font(DesignTokens.Typography.badge)
            .foregroundStyle(DesignTokens.Colors.accent)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, 3)
            .background(DesignTokens.Colors.accent.opacity(0.14), in: Capsule())
    }

    private func lockedNewsletterRow(
        title: String,
        subtitle: String,
        assetName: String?,
        fallbackSymbol: String,
        identifier: String
    ) -> some View {
        Button {
            presentNewsletterPaywall()
        } label: {
            HStack(spacing: DesignTokens.Spacing.md) {
                ConnectionBrandIcon(assetName: assetName, fallbackSymbol: fallbackSymbol)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Text(subtitle)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                plusTierBadge
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private var forwardingAddressRow: some View {
        if !store.hasPlusAccess {
            lockedNewsletterRow(
                title: String(localized: "ReaderPod Email"),
                subtitle: String(localized: "Forward newsletters with Plus or Pro"),
                assetName: nil,
                fallbackSymbol: "envelope.badge",
                identifier: "settings.connections.forwardingLocked"
            )
        } else if let address = resolvedForwardingAddress {
            CopyableAddressRow(
                title: "ReaderPod Email",
                leadingSymbol: "envelope.badge",
                address: address,
                isCopied: copiedForwardingAddress
            ) {
                UIPasteboard.general.string = address
                ClipboardLinkPromptModifier.markInternalCopyHandled()
                copiedForwardingAddress = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(2))
                    copiedForwardingAddress = false
                }
            }
        } else if isLoadingForwardingAddress {
            HStack(spacing: DesignTokens.Spacing.md) {
                ConnectionBrandIcon(assetName: nil, fallbackSymbol: "envelope.badge")
                VStack(alignment: .leading, spacing: 2) {
                    Text("ReaderPod Email")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Text("Loading forwarding address…")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                ProgressView()
                    .controlSize(.small)
            }
            .padding(.vertical, 2)
        } else if forwardingAddressRequiresSignIn || LiveServicesManager.currentUserID == nil {
            Button {
                NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    ConnectionBrandIcon(assetName: nil, fallbackSymbol: "envelope.badge")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ReaderPod Email")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                        Text("Sign in to get your personal forwarding address")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    Text("Sign In")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(DesignTokens.Colors.accent)
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("settings.connections.forwardingSignIn")
        } else {
            Button {
                Task { await loadServerForwardingAddress() }
            } label: {
                HStack(spacing: DesignTokens.Spacing.md) {
                    ConnectionBrandIcon(assetName: nil, fallbackSymbol: "envelope.badge")
                    VStack(alignment: .leading, spacing: 2) {
                        Text("ReaderPod Email")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                        Text(
                            forwardingAddressLoadFailed
                                ? String(localized: "Couldn’t load forwarding address. Tap to refresh.")
                                : String(localized: "Tap to load your personal forwarding address")
                        )
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    Image(systemName: "arrow.clockwise")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .padding(.vertical, 2)
            }
            .accessibilityIdentifier("settings.connections.forwardingRefresh")
        }
    }

    private func refreshConnectionBadges() {
        isReadwiseConnected = IntegrationCredentialStore.hasCredential(.readwiseToken)
        isReadwiseAuthInvalid = IntegrationsService.isReadwiseAuthInvalid
    }

    @MainActor
    private func loadGmailBadgeIfEnabled() async {
        guard store.hasPlusAccess, isGmailSyncEnabled else {
            gmailHealth = .disconnected
            gmailAccountEmail = nil
            return
        }
        let snapshot = await IntegrationsService.shared.gmailConnectionSnapshot()
        guard !Task.isCancelled else { return }
        gmailHealth = snapshot.health
        gmailAccountEmail = snapshot.email
    }

    @MainActor
    private func loadServerForwardingAddress() async {
        guard store.hasPlusAccess else {
            serverForwardingAddress = nil
            forwardingAddressRequiresSignIn = false
            forwardingAddressLoadFailed = false
            isLoadingForwardingAddress = false
            return
        }
        guard LiveServicesManager.currentUserID != nil else {
            serverForwardingAddress = nil
            forwardingAddressRequiresSignIn = true
            forwardingAddressLoadFailed = false
            isLoadingForwardingAddress = false
            return
        }

        isLoadingForwardingAddress = true
        forwardingAddressRequiresSignIn = false
        forwardingAddressLoadFailed = false
        defer { isLoadingForwardingAddress = false }

        do {
            guard let bearerToken = try await ClerkAuthTokenProvider().bearerToken(),
                  !bearerToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                guard !Task.isCancelled else { return }
                serverForwardingAddress = nil
                forwardingAddressRequiresSignIn = true
                return
            }

            let endpoint = LiveServicesManager.apiBaseURL.appendingPathComponent("extended/newsletters/alias")
            var request = URLRequest(url: endpoint)
            request.httpMethod = "GET"
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            if let userID = LiveServicesManager.currentUserID, !userID.isEmpty {
                request.setValue(userID, forHTTPHeaderField: "X-ReaderPod-User-Id")
            }

            let (data, response) = try await ResilientHTTPClient.shared.data(for: request)
            guard !Task.isCancelled else { return }
            guard let http = response as? HTTPURLResponse else {
                forwardingAddressLoadFailed = true
                return
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                serverForwardingAddress = nil
                forwardingAddressRequiresSignIn = true
                return
            }
            guard (200...299).contains(http.statusCode),
                  let decoded = try? JSONDecoder().decode(NewsletterAliasResponseDTO.self, from: data),
                  decoded.status?.lowercased() != "disabled",
                  let validAddress = Self.validatedServerForwardingAddress(decoded.address) else {
                forwardingAddressLoadFailed = true
                return
            }

            serverForwardingAddress = validAddress
            store.newsletterForwardingAddress = validAddress
            UserDefaults.standard.set(validAddress, forKey: Self.forwardingAliasDefaultsKey)
            if let userID = LiveServicesManager.currentUserID, !userID.isEmpty {
                UserDefaults.standard.set(userID, forKey: Self.forwardingAliasOwnerDefaultsKey)
            }
        } catch is CancellationError {
            return
        } catch {
            if let urlError = error as? URLError, urlError.code == .userAuthenticationRequired {
                serverForwardingAddress = nil
                forwardingAddressRequiresSignIn = true
            } else {
                forwardingAddressLoadFailed = true
            }
        }
    }

    private func isProviderConnected(_ kind: HighlightProviderKind) -> Bool {
        switch kind {
        case .notion: return false
        case .readwise: return isReadwiseConnected
        case .markdown: return false
        }
    }

    private func isProviderAuthInvalid(_ kind: HighlightProviderKind) -> Bool {
        switch kind {
        case .notion: return false
        case .readwise: return isReadwiseAuthInvalid
        case .markdown: return false
        }
    }
}

private struct ConnectionStatusIndicator: View {
    var label: LocalizedStringKey = "Connected"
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
    /// Retired (HTTP 410 INTEGRATION_RETIRED); kept only for debug route compatibility in `ReaderPodApp.swift`.
    case notion
    case readwise
    case markdown(MarkdownExportDialect)
}

struct CopyableAddressRow: View {
    var title: LocalizedStringKey? = nil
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
                        Text(verbatim: address)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(verbatim: address)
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
        .accessibilityLabel(String(localized: "Copy \(address)"))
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

// MARK: - Highlight Sync Providers (Readwise & Markdown Export)

struct HighlightSyncProviderView: View {
    @Bindable var store: ReaderPodAppStore
    let providerName: String
    let brandAsset: String?
    let kind: HighlightProviderKind

    private enum ProviderRetryKind {
        case readwiseValidate(collapseDisclosure: Bool)
        case readwiseSync
    }

    private enum ProviderAlertAction {
        case none
        case signIn
        case retry(ProviderRetryKind)
        case editCredentialsAndRetry(ProviderRetryKind)
    }

    @State private var readwiseToken: String = ""
    @State private var isConnectedState: Bool = false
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
    @State private var alertAction: ProviderAlertAction = .none
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var isProviderConnected: Bool {
        isConnectedState
    }

    private func refreshConnectedState() {
        switch kind {
        case .notion, .markdown:
            isConnectedState = false
            isAuthInvalid = false
        case .readwise:
            isConnectedState = IntegrationCredentialStore.hasCredential(.readwiseToken)
            isAuthInvalid = isConnectedState && IntegrationsService.isReadwiseAuthInvalid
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
                Section {
                    ContentUnavailableView(
                        "Notion Sync Unavailable",
                        systemImage: "doc.text",
                        description: Text("Direct Notion integration has been retired.")
                    )
                    .listRowBackground(Color.clear)
                }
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
            if case .readwise = kind {
                readwiseToken = IntegrationCredentialStore.load(.readwiseToken) ?? ""
            }
            refreshConnectedState()
        }
        .task(id: store.annotationsRevision) {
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
        .background(
            Color.clear.alert("Disconnect \(providerName)?", isPresented: $isConfirmingDisconnect) {
                Button("Disconnect \(providerName)", role: .destructive) { disconnectCurrentProvider() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("ReaderPod will stop syncing with \(providerName). Your highlights in ReaderPod won’t be affected.")
            }
        )
        .alert(alertTitle, isPresented: isShowingAlert) {
            switch alertAction {
            case .signIn:
                Button("Sign In") {
                    alertAction = .none
                    NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .editCredentialsAndRetry(let retryKind):
                Button("Edit Credentials") {
                    alertAction = .none
                    withAnimation(.easeInOut(duration: 0.2)) { isCredentialsExpanded = true }
                }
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
        case .readwiseValidate(let collapse): saveAndConnectReadwise(collapseDisclosure: collapse)
        case .readwiseSync: syncToReadwise()
        }
    }

    private func disconnectCurrentProvider() {
        switch kind {
        case .readwise:
            IntegrationCredentialStore.delete(.readwiseToken)
            IntegrationsService.setReadwiseAuthInvalid(false)
            readwiseToken = ""
        case .notion, .markdown:
            break
        }
        syncStatusMessage = nil
        isShowingSetupForm = false
        refreshConnectedState()
    }

    @ViewBuilder
    private var readwiseContent: some View {
        Section {
            IntegrationHeroHeader(
                assetName: brandAsset,
                fallbackSymbol: "book.closed",
                title: "Readwise",
                subtitle: String(localized: "Keep highlights and margin notes synced with Readwise."),
                isConnected: isProviderConnected ? true : nil,
                connectedLabel: isAuthInvalid ? String(localized: "Credentials Invalid") : String(localized: "Connected"),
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
                        Text(isValidatingCredentials ? String(localized: "Verifying Readwise...") : String(localized: "Save & Connect"))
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
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isSyncing {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(
                                isSyncing
                                    ? String(localized: "Syncing to Readwise...")
                                    : String(localized: "Sync \(highlightCount) Highlights")
                            )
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
                            Text(isValidatingCredentials ? String(localized: "Verifying...") : String(localized: "Save Changes"))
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
                syncStatusMessage = String(localized: "Readwise connection verified.")
            } catch {
                let authFailed = isAuthFailure(error)
                presentAlert(
                    title: authFailed ? String(localized: "Invalid Readwise Token") : String(localized: "Couldn’t Verify Readwise"),
                    message: authFailed
                        ? String(localized: "Readwise rejected this access token. Check your token at readwise.io/access_token and try again.")
                        : String(localized: "We couldn’t reach Readwise right now. Check your internet connection and try again."),
                    action: .retry(.readwiseValidate(collapseDisclosure: collapseDisclosure))
                )
            }
        }
    }

    private func isReaderPodSignInFailure(_ error: Error) -> Bool {
        if let urlError = error as? URLError, urlError.code == .userAuthenticationRequired {
            return true
        }
        guard case .serverError(let code, let message) = error as? IntegrationsError,
              code == 401 else {
            return false
        }
        let lowered = message.lowercased()
        return lowered.contains("sign_in_required")
            || lowered.contains("sign in")
            || lowered.contains("authentication required")
            || lowered.contains("readerpod account")
    }

    private func isAuthFailure(_ error: Error) -> Bool {
        guard case .serverError(let code, _) = error as? IntegrationsError else { return false }
        return code == 401 || code == 403
    }

    @ViewBuilder
    private func markdownExportContent(for dialect: MarkdownExportDialect) -> some View {
        Section {
            IntegrationHeroHeader(
                assetName: brandAsset,
                fallbackSymbol: "doc.richtext",
                title: providerName,
                subtitle: String(localized: "Export your highlights formatted for \(providerName).")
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
                        copiedMarkdown ? String(localized: "Copied") : String(localized: "Copy as Markdown"),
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
        guard LiveServicesManager.currentUserID != nil else {
            presentAlert(
                title: String(localized: "Sign In Required"),
                message: String(localized: "Sign in to your ReaderPod account before syncing highlights to Readwise."),
                action: .signIn
            )
            return
        }
        guard let token = IntegrationCredentialStore.load(.readwiseToken)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            presentAlert(
                title: String(localized: "Readwise Not Connected"),
                message: String(localized: "Save your Readwise access token in Connection Settings first."),
                action: .editCredentialsAndRetry(.readwiseSync)
            )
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
            presentAlert(
                title: String(localized: "No Highlights to Sync"),
                message: String(localized: "Highlight at least one passage in any article before syncing to Readwise.")
            )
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
                syncStatusIsNeutral = false
                syncStatusMessage = String(localized: "Synced \(result.syncedCount) highlights to Readwise.")
            } catch {
                if isReaderPodSignInFailure(error) {
                    presentAlert(
                        title: String(localized: "Sign In Required"),
                        message: String(localized: "Sign in to your ReaderPod account to sync highlights with Readwise."),
                        action: .signIn
                    )
                } else if isAuthFailure(error) {
                    IntegrationsService.setReadwiseAuthInvalid(true)
                    isAuthInvalid = true
                    presentAlert(
                        title: String(localized: "Readwise Authorization Failed"),
                        message: String(localized: "Your Readwise access token was rejected. Update your credentials or try again."),
                        action: .editCredentialsAndRetry(.readwiseSync)
                    )
                } else {
                    presentAlert(
                        title: String(localized: "Couldn’t Sync to Readwise"),
                        message: String(localized: "We couldn’t reach Readwise right now. Check your internet connection and try again."),
                        action: .retry(.readwiseSync)
                    )
                }
            }
        }
    }
}


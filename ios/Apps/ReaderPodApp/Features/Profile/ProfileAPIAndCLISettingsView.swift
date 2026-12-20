import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 06C · API and CLI (`33:956`, `33:1016`, `33:1090`, `33:1163`)

struct APIAndCLISettingsView: View {
    @State private var tokens: [PersonalAPITokenDTO] = []
    @State private var newTokenName: String = ""
    @State private var newlyCreatedToken: CreatedAPITokenDTO?
    @State private var isPresentingCreateSheet: Bool = false
    @State private var copiedNewToken: Bool = false
    @State private var copiedCLISnippet: Bool = false
    @State private var isQuickstartExpanded: Bool = false
    @State private var isMCPExpanded: Bool = false
    @State private var selectedMCPClient: MCPAgentClientKind = .claudeCode
    @State private var copiedMCPEndpoint: Bool = false
    @State private var copiedMCPConfig: Bool = false
    @State private var isLoading: Bool = false
    @State private var isCreating: Bool = false
    @State private var requiresSignIn: Bool = false
    @State private var hasLoadedTokens: Bool = false
    @State private var loadErrorMessage: String?
    @State private var loadErrorCategory: AppNetworkErrorCategory?
    @State private var createErrorMessage: String?
    @State private var pendingRevokeToken: PersonalAPITokenDTO?
    @State private var failedRevokeToken: PersonalAPITokenDTO?
    @State private var alertRequiresSignIn: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    private var isCreateDisabled: Bool {
        requiresSignIn
            || (!hasLoadedTokens && tokens.isEmpty && (loadErrorMessage != nil || isLoading))
    }
    private var isGenerateDisabled: Bool { newTokenName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCreating }
    private var isShowingAlert: Binding<Bool> { Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } }) }
    private var cliCurlSnippet: String? {
        let baseURL = LiveServicesManager.apiBaseURL
        guard baseURL.scheme?.lowercased() == "https" else { return nil }
        let url = baseURL.appendingPathComponent("library").absoluteString.replacingOccurrences(of: "'", with: "%27")
        return "curl -H 'Authorization: Bearer <YOUR_API_TOKEN>' '\(url)'"
    }
    private var mcpEndpointURL: URL? {
        MCPAgentConfigurationBuilder.mcpEndpointURL(from: LiveServicesManager.apiBaseURL)
    }

    var body: some View {
        List {
            Section("API Tokens") {
                if isLoading && tokens.isEmpty {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Text("Loading tokens…").font(DesignTokens.Typography.subheadline).foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                } else if requiresSignIn && tokens.isEmpty {
                    ContentUnavailableView {
                        Label("Sign In Required", systemImage: "person.crop.circle.badge.exclamationmark")
                    } description: {
                        Text("Sign in to your ReaderPod account to create and manage personal API tokens.")
                    } actions: {
                        Button {
                            NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                        } label: { primaryActionPill("Sign In") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.api.signInButton")
                    }
                    .listRowBackground(Color.clear)
                } else if let loadErrorMessage, tokens.isEmpty {
                    let presentation = loadErrorCategory?.presentation(context: .apiTokens)
                    ContentUnavailableView {
                        Label(
                            presentation?.title ?? String(localized: "Couldn't Load API Tokens"),
                            systemImage: presentation?.systemImage ?? "exclamationmark.icloud"
                        )
                    } description: {
                        Text(loadErrorMessage)
                    } actions: {
                        Button { Task { await loadTokens() } } label: { primaryActionPill("Try Again") }
                            .buttonStyle(.plain)
                    }
                    .listRowBackground(Color.clear)
                } else if tokens.isEmpty {
                    ContentUnavailableView {
                        Label("No API Tokens", systemImage: "key")
                    } description: {
                        Text("Create a personal token to access your ReaderPod library from REST API scripts, cURL, or AI agents.")
                    } actions: {
                        Button { presentCreateTokenSheet() } label: { primaryActionPill("Create Token") }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("settings.api.createButton")
                    }
                    .listRowBackground(Color.clear)
                } else {
                    if let errorCategory = loadErrorCategory, errorCategory.shouldPresentToUser {
                        let notice = errorCategory.presentation(context: .apiTokens)
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: notice.systemImage)
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .accessibilityHidden(true)
                            Text(notice.message)
                                .font(DesignTokens.Typography.footnote)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: DesignTokens.Spacing.xs)
                            Button("Retry") { Task { await loadTokens() } }
                                .font(DesignTokens.Typography.footnote.weight(.semibold))
                                .frame(minHeight: 44)
                        }
                    }
                    ForEach(tokens) { token in tokenRow(token) }
                }
            }

            if let cliCurlSnippet {
                Section {
                    DisclosureGroup("Example Request", isExpanded: $isQuickstartExpanded) {
                        Text(verbatim: cliCurlSnippet)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .textSelection(.enabled)
                            .padding(.vertical, DesignTokens.Spacing.xs)

                        Button {
                            copyText(cliCurlSnippet) { copiedCLISnippet = $0 }
                        } label: {
                            Label(copiedCLISnippet ? String(localized: "Copied Command") : String(localized: "Copy Command"), systemImage: copiedCLISnippet ? "checkmark" : "doc.on.doc")
                                .font(DesignTokens.Typography.subheadlineMedium)
                        }
                    }
                    .accessibilityIdentifier("settings.api.quickstart")
                }
            }

            if let mcpEndpointURL {
                let configSnippet = MCPAgentConfigurationBuilder.configurationSnippet(
                    for: selectedMCPClient,
                    endpointURL: mcpEndpointURL
                )
                Section {
                    DisclosureGroup("Connect AI Agents (MCP)", isExpanded: $isMCPExpanded) {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                            Text("MCP Endpoint")
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)

                            Text(verbatim: mcpEndpointURL.absoluteString)
                                .font(DesignTokens.Typography.caption.monospaced())
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .textSelection(.enabled)

                            Button {
                                copyText(mcpEndpointURL.absoluteString) { copiedMCPEndpoint = $0 }
                            } label: {
                                Label(
                                    copiedMCPEndpoint ? String(localized: "Copied Endpoint") : String(localized: "Copy Endpoint"),
                                    systemImage: copiedMCPEndpoint ? "checkmark" : "doc.on.doc"
                                )
                                .font(DesignTokens.Typography.subheadlineMedium)
                            }
                            .accessibilityIdentifier("settings.api.mcpCopyEndpoint")
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)

                        Picker("AI Agent Client", selection: $selectedMCPClient) {
                            ForEach(MCPAgentClientKind.allCases) { client in
                                Text(verbatim: client.displayName).tag(client)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("settings.api.mcpClientPicker")

                        Text(verbatim: configSnippet)
                            .font(DesignTokens.Typography.caption.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .textSelection(.enabled)
                            .padding(.vertical, DesignTokens.Spacing.xs)

                        Button {
                            copyText(configSnippet) { copiedMCPConfig = $0 }
                        } label: {
                            Label(
                                copiedMCPConfig ? String(localized: "Copied Configuration") : String(localized: "Copy Configuration"),
                                systemImage: copiedMCPConfig ? "checkmark" : "doc.on.doc"
                            )
                            .font(DesignTokens.Typography.subheadlineMedium)
                        }
                        .accessibilityIdentifier("settings.api.mcpCopyConfig")
                    }
                    .accessibilityIdentifier("settings.api.mcpSection")
                } footer: {
                    Text("Connect Claude Code, Cursor, or Antigravity to your ReaderPod library, highlights, and Folio Memory. Replace <YOUR_API_TOKEN> with a personal API token created above.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("API Access")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { presentCreateTokenSheet() } label: {
                    Image(systemName: "plus").font(DesignTokens.Typography.body.weight(.semibold))
                }
                .disabled(isCreateDisabled)
                .accessibilityLabel("Create Token")
                .accessibilityIdentifier("settings.api.toolbarAdd")
            }
        }
        .sheet(isPresented: $isPresentingCreateSheet) { createTokenSheet }
        .task { await loadTokens() }
        .refreshable { await loadTokens() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.authDidChange"))) { _ in
            Task { await loadTokens() }
        }
        .background(
            Color.clear.alert(
                "Revoke \"\(pendingRevokeToken?.name ?? String(localized: "API Token"))\"?",
                isPresented: Binding(get: { pendingRevokeToken != nil }, set: { if !$0 { pendingRevokeToken = nil } }),
                presenting: pendingRevokeToken
            ) { token in
                Button("Revoke", role: .destructive) { pendingRevokeToken = nil; revokeToken(token) }
                Button("Cancel", role: .cancel) { pendingRevokeToken = nil }
            } message: { _ in
                Text("Any script, integration, or agent using this token will immediately lose access to your ReaderPod account.")
            }
        )
        .alert(alertTitle, isPresented: isShowingAlert) {
            if alertRequiresSignIn {
                Button("Sign In") {
                    alertRequiresSignIn = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    }
                }
                Button("Cancel", role: .cancel) { alertRequiresSignIn = false }
            } else if let token = failedRevokeToken {
                Button("Retry") { failedRevokeToken = nil; revokeToken(token) }
                Button("Cancel", role: .cancel) { failedRevokeToken = nil }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func primaryActionPill(_ title: LocalizedStringKey) -> some View {
        Text(title).font(DesignTokens.Typography.subheadlineSemibold).foregroundStyle(DesignTokens.Colors.systemBackground)
            .padding(.horizontal, DesignTokens.Spacing.xl).frame(minHeight: 44)
            .background(DesignTokens.Colors.textPrimary, in: Capsule()).contentShape(Capsule())
    }

    private func tokenRow(_ token: PersonalAPITokenDTO) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            SettingsRowIcon(systemName: "key")
            VStack(alignment: .leading, spacing: 2) {
                Text(token.name).font(DesignTokens.Typography.body.weight(.medium)).foregroundStyle(DesignTokens.Colors.textPrimary)
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text(verbatim: "\(token.prefix)••••••••").font(DesignTokens.Typography.caption.monospaced()).foregroundStyle(DesignTokens.Colors.textSecondary).lineLimit(1)
                    if let formattedDate = Self.formattedCreatedDate(from: token.createdAt) {
                        Text(verbatim: "· \(formattedDate)").font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.textSecondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("Revoke", systemImage: "trash", role: .destructive) { pendingRevokeToken = token }
        }
        .contextMenu {
            Button("Revoke Token", systemImage: "trash", role: .destructive) { pendingRevokeToken = token }
        }
    }

    private static func formattedCreatedDate(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let date = (try? Date(trimmed, strategy: .iso8601))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed))
        return date?.formatted(date: .abbreviated, time: .omitted)
    }

    private func copyText(_ value: String, setCopied: @escaping @MainActor (Bool) -> Void) {
        UIPasteboard.general.string = value
        ClipboardLinkPromptModifier.markInternalCopyHandled()
        setCopied(true)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            setCopied(false)
        }
    }

    private var createTokenSheet: some View {
        NavigationStack {
            List {
                if let created = newlyCreatedToken {
                    Section {
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                            SettingsIconLabel(icon: "key.fill", verbatimTitle: created.name)
                            Text(verbatim: created.token)
                                .font(DesignTokens.Typography.caption.monospaced())
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .padding(DesignTokens.Spacing.md)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
                                .textSelection(.enabled)
                            Button {
                                copyText(created.token) { copiedNewToken = $0 }
                            } label: {
                                Label(copiedNewToken ? String(localized: "Copied Token") : String(localized: "Copy Token"), systemImage: copiedNewToken ? "checkmark" : "doc.on.doc")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                                    .foregroundStyle(DesignTokens.Colors.systemBackground)
                                    .frame(maxWidth: .infinity, minHeight: 46)
                                    .background(DesignTokens.Colors.textPrimary, in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.vertical, DesignTokens.Spacing.xs)
                    } header: { Text("Your API Token") } footer: {
                        Text("Store this token somewhere safe. You won't be able to view the full secret again after closing.")
                    }
                } else {
                    Section {
                        TextField("Token name (e.g. Personal Script, AI Agent)", text: $newTokenName)
                            .font(DesignTokens.Typography.body)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                    } header: { Text("Token Name") } footer: {
                        Text("Give this token a descriptive name so you know where it's used.")
                    }

                    Section {
                        Button { createToken() } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isCreating {
                                    ProgressView().tint(DesignTokens.Colors.systemBackground).controlSize(.small)
                                }
                                Text(isCreating ? String(localized: "Creating Token…") : String(localized: "Create Token"))
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(DesignTokens.Colors.textPrimary.opacity(isGenerateDisabled ? 0.35 : 1.0), in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isGenerateDisabled)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        if let createErrorMessage {
                            Text(createErrorMessage).foregroundStyle(DesignTokens.Colors.destructive)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(newlyCreatedToken == nil ? String(localized: "New API Token") : String(localized: "Token Created"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    SheetCloseButton(accessibilityLabel: newlyCreatedToken == nil ? String(localized: "Cancel") : String(localized: "Done")) {
                        isPresentingCreateSheet = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func presentCreateTokenSheet() {
        newTokenName = ""; newlyCreatedToken = nil; createErrorMessage = nil; isPresentingCreateSheet = true
    }

    private func isUnauthorizedError(_ error: Error) -> Bool {
        guard case .serverError(let code, _) = error as? IntegrationsError else { return false }
        return code == 401 || code == 403
    }

    private func markSignInRequired() {
        requiresSignIn = true
        hasLoadedTokens = false
        tokens = []
    }

    @MainActor
    private func loadTokens() async {
        guard LiveServicesManager.currentUserID != nil else {
            markSignInRequired()
            loadErrorMessage = nil
            loadErrorCategory = nil
            return
        }
        isLoading = true
        requiresSignIn = false
        loadErrorMessage = nil
        loadErrorCategory = nil
        defer { isLoading = false }
        do {
            let fetched = try await IntegrationsService.shared.listAPITokens()
            guard !Task.isCancelled else { return }
            tokens = fetched
            hasLoadedTokens = true
        } catch {
            guard !Task.isCancelled, !AppNetworkErrorCategory.isCancellation(error) else { return }
            if isUnauthorizedError(error) {
                markSignInRequired()
            } else {
                let category = AppNetworkErrorCategory.classify(
                    error,
                    isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                )
                guard category.shouldPresentToUser else { return }
                loadErrorCategory = category
                loadErrorMessage = category.presentation(context: .apiTokens).message
            }
        }
    }

    private func createToken() {
        let name = newTokenName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        isCreating = true; createErrorMessage = nil
        Task { @MainActor in
            defer { isCreating = false }
            do {
                newlyCreatedToken = try await IntegrationsService.shared.createAPIToken(name: name)
                newTokenName = ""
                await loadTokens()
            } catch {
                guard !AppNetworkErrorCategory.isCancellation(error) else { return }
                if isUnauthorizedError(error) {
                    markSignInRequired()
                    createErrorMessage = String(localized: "Sign in to your account to create an API token.")
                } else {
                    let category = AppNetworkErrorCategory.classify(
                        error,
                        isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                    )
                    createErrorMessage = category.presentation(context: .apiTokens).message
                }
            }
        }
    }

    private func revokeToken(_ token: PersonalAPITokenDTO) {
        Task { @MainActor in
            do {
                try await IntegrationsService.shared.revokeAPIToken(id: token.id)
                tokens.removeAll { $0.id == token.id }
                if newlyCreatedToken?.id == token.id { newlyCreatedToken = nil }
            } catch {
                guard !AppNetworkErrorCategory.isCancellation(error) else { return }
                if isUnauthorizedError(error) {
                    markSignInRequired(); alertRequiresSignIn = true; failedRevokeToken = nil
                    alertTitle = String(localized: "Sign In Required")
                    alertMessage = String(localized: "Sign in again to revoke API tokens.")
                } else {
                    let category = AppNetworkErrorCategory.classify(
                        error,
                        isDeviceOffline: ReaderPodAppStore.current?.isOfflineMode ?? false
                    )
                    alertRequiresSignIn = false; failedRevokeToken = token
                    alertTitle = String(localized: "Revoke Failed")
                    alertMessage = category.presentation(context: .apiTokens).message
                }
            }
        }
    }
}

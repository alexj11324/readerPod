import AuthenticationServices
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct IntegrationStatusBadge: View {
    let isConnected: Bool
    var connectedLabel: String = String(localized: "Connected")
    var disconnectedLabel: String = String(localized: "Not Connected")
    var badgeTint: Color? = nil

    private var resolvedTint: Color {
        badgeTint ?? (isConnected ? DesignTokens.Colors.success : DesignTokens.Colors.textSecondary)
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(isConnected || badgeTint != nil ? resolvedTint : resolvedTint.opacity(0.5))
                .frame(width: 7, height: 7)
            Text(isConnected ? connectedLabel : disconnectedLabel)
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(resolvedTint)
        }
        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
        .padding(.vertical, DesignTokens.Spacing.xs + 1)
        .background(resolvedTint.opacity(0.14), in: Capsule())
    }
}

struct IntegrationPrimaryButtonStyle: ButtonStyle {
    var fillColor: Color = DesignTokens.Colors.textPrimary
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(DesignTokens.Typography.cardTitle)
            .foregroundStyle(isEnabled ? DesignTokens.Colors.systemBackground : DesignTokens.Colors.textSecondary)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
                isEnabled ? fillColor : Color(.tertiarySystemFill),
                in: Capsule()
            )
            .opacity(configuration.isPressed && isEnabled ? 0.85 : 1.0)
            .scaleEffect(configuration.isPressed && isEnabled ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct IntegrationHeroHeader: View {
    let assetName: String?
    let fallbackSymbol: String
    let title: String
    let subtitle: String
    var isConnected: Bool? = nil
    var connectedLabel: String = String(localized: "Connected")
    var disconnectedLabel: String = String(localized: "Not Connected")
    var badgeTint: Color? = nil

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            ZStack {
                if let assetName {
                    Image(assetName)
                        .resizable()
                        .scaledToFill()
                        .clipped()
                } else {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                        .fill(Color(.tertiarySystemFill))
                    Image(systemName: fallbackSymbol)
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: DesignTokens.Border.hairline)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.3 : 0.08), radius: 8, y: 3)
            .accessibilityHidden(true)

            VStack(spacing: DesignTokens.Spacing.xs + 2) {
                Text(title)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                Text(subtitle)
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let isConnected {
                IntegrationStatusBadge(
                    isConnected: isConnected,
                    connectedLabel: connectedLabel,
                    disconnectedLabel: disconnectedLabel,
                    badgeTint: badgeTint
                )
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.md)
    }
}

// MARK: - Opt-In Followed Senders Store

enum GmailFollowedSendersStore {
    static let storageKey = "readerpod.gmail.followedSendersJSON"

    static func decode(_ json: String) -> Set<String> {
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(decoded.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
    }

    static func loadCurrent() -> Set<String> {
        decode(UserDefaults.standard.string(forKey: storageKey) ?? "[]")
    }

    static func encode(_ senders: Set<String>) -> String {
        let sorted = senders.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }.sorted()
        guard let data = try? JSONEncoder().encode(sorted), let encoded = String(data: data, encoding: .utf8) else { return "[]" }
        return encoded
    }
}

// MARK: - Gmail Sender Row Brand Icon (Favicon + Colorful 2-Letter Initials Tile)

private struct GmailSenderIconView: View {
    let sender: GmailSenderDTO

    @Environment(\.colorScheme) private var colorScheme

    private static let mailRelaySubdomainPrefixes: [String] = [
        "updates.", "mail.", "edm.", "emcom.", "email.", "mg.", "bounce.",
        "send.", "mailer.", "e.", "m.", "mktg.", "notify.", "comms.",
        "campaign.", "newsletter.", "newsletters.", "reply.", "noreply."
    ]

    private var cleanDomain: String {
        let raw = sender.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !raw.isEmpty {
            return raw.hasPrefix("www.") ? String(raw.dropFirst(4)) : raw
        }
        let email = sender.senderEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let atIdx = email.lastIndex(of: "@") {
            let domain = String(email[email.index(after: atIdx)...])
            return domain.hasPrefix("www.") ? String(domain.dropFirst(4)) : domain
        }
        return ""
    }

    private var hasBundledBrand: Bool {
        SourceFaviconView.hasBundledBrand(for: cleanDomain)
    }

    private var isMailRelaySubdomain: Bool {
        Self.mailRelaySubdomainPrefixes.contains { cleanDomain.hasPrefix($0) }
    }

    private var faviconURL: URL? {
        guard !cleanDomain.isEmpty, cleanDomain.contains("."), !isMailRelaySubdomain else { return nil }
        let encoded = cleanDomain.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? cleanDomain
        return URL(string: "https://www.google.com/s2/favicons?domain=\(encoded)&sz=128")
    }

    private var initialsText: String {
        let cleanedName = sender.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokens = cleanedName.split(whereSeparator: { $0.isWhitespace || $0 == "-" || $0 == "_" }).compactMap { part -> String? in
            part.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() }
        }
        if tokens.count >= 2 { return tokens[0] + tokens[1] }
        let alnum = cleanedName.filter { $0.isLetter || $0.isNumber }
        if alnum.count >= 2 { return String(alnum.prefix(2)).uppercased() }
        if let first = alnum.first { return String(first).uppercased() }
        let domainAlnum = cleanDomain.filter { $0.isLetter || $0.isNumber }
        return domainAlnum.isEmpty ? "NL" : String(domainAlnum.prefix(2)).uppercased()
    }

    private var tileTint: Color {
        let palette: [Color] = [.red, .teal, .green, .mint, .orange, .indigo, .cyan, .pink]
        let key = sender.id.isEmpty ? sender.senderName.lowercased() : sender.id
        let hash = key.unicodeScalars.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1.value) }
        return palette[abs(hash) % palette.count]
    }

    private var tileShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    var body: some View {
        Group {
            if hasBundledBrand {
                SourceFaviconView(
                    domain: cleanDomain,
                    fallbackTitle: sender.senderName,
                    size: 44,
                    cornerRadius: 10
                )
            } else if let faviconURL {
                CachedRemoteImage(
                    url: faviconURL,
                    content: { image in
                        image
                            .resizable()
                            .interpolation(.high)
                            .scaledToFill()
                            .frame(width: 44, height: 44)
                            .background(Color.white)
                            .clipShape(tileShape)
                            .overlay(
                                tileShape.strokeBorder(
                                    DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                    lineWidth: DesignTokens.Border.hairline
                                )
                            )
                    },
                    placeholder: { senderInitialsSquare },
                    failure: { senderInitialsSquare }
                )
            } else {
                senderInitialsSquare
            }
        }
        .frame(width: 44, height: 44)
        .accessibilityHidden(true)
    }

    private var senderInitialsSquare: some View {
        ZStack {
            tileShape
                .fill(tileTint.opacity(colorScheme == .dark ? 0.78 : 0.24))
            Text(initialsText)
                .font(.headline.weight(.bold))
                .fontDesign(.rounded)
                .foregroundStyle(colorScheme == .dark ? DesignTokens.Colors.obsidianCanvas : tileTint)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
        }
        .frame(width: 44, height: 44)
        .clipShape(tileShape)
        .overlay(
            tileShape.strokeBorder(
                DesignTokens.Colors.hairlineBorder(for: colorScheme),
                lineWidth: DesignTokens.Border.hairline
            )
        )
    }
}

// MARK: - Manage Gmail sync and opt in to following senders

struct GmailConnectionDetailView: View {
    @Bindable var store: ReaderPodAppStore
    let forwardingAddress: String
    var previewConnectedOverride: Bool? = nil

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @State private var oauthCoordinator = GmailOAuthSessionCoordinator()
    @State private var isConnected: Bool = IntegrationsService.gmailConnectionHealth != .disconnected
    @State private var accountEmail: String? = IntegrationCredentialStore.load(.gmailAccountEmail)
    private enum GmailScanState: Equatable {
        case idle, scanning, loaded, sessionExpired, failed(String)
    }

    private enum GmailAlertRecoveryAction {
        case none, reconnectGmail, retryScan, retrySyncAll, retrySyncSender(GmailSenderDTO), copyForwarding, openSafari(URL)
    }

    @State private var isConnecting: Bool = false
    @State private var isScanningSenders: Bool = false
    @State private var isSyncingFollowed: Bool = false
    @State private var syncingSenderIDs: Set<String> = []
    @State private var discoveredSenders: [GmailSenderDTO] = []
    @State private var scanState: GmailScanState = IntegrationsService.gmailConnectionHealth == .sessionExpired ? .sessionExpired : .idle
    @State private var suppressNextAuthChangeScan: Bool = false
    @State private var searchQuery: String = ""
    @State private var isConfirmingDisconnect: Bool = false
    @State private var alertRecoveryAction: GmailAlertRecoveryAction = .none
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?
    @State private var copiedUnavailableForwarding: Bool = false

    @AppStorage("readerpod.gmail.lastSyncTimestamp") private var lastSyncTimestamp: Double = 0
    @AppStorage("readerpod.gmail.lastSyncCount") private var lastSyncCount: Int = 0
    @AppStorage(GmailFollowedSendersStore.storageKey) private var followedSendersJSON: String = "[]"

    private var isGmailSyncEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled)
    }

    private var sanitizedForwardingAddress: String? {
        AddSourcesForwardingAliasValidator.sanitizedAuthoritativeAddress(forwardingAddress)
    }

    private var effectiveConnected: Bool {
        previewConnectedOverride ?? isConnected
    }

    private var isBusySyncing: Bool {
        isScanningSenders || isSyncingFollowed || !syncingSenderIDs.isEmpty
    }

    private var followedSenderSet: Set<String> {
        GmailFollowedSendersStore.decode(followedSendersJSON)
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )
    }

    private var displayedSenders: [GmailSenderDTO] {
        var baseList: [GmailSenderDTO]
        if !discoveredSenders.isEmpty {
            baseList = discoveredSenders
        } else if previewConnectedOverride == true && !IntegrationsService.hasGmailCredentials() {
            baseList = Self.previewSampleSenders
        } else {
            baseList = []
        }

        let existingIDs = Set(baseList.map(\.id))
        let missingFollowed = followedSenderSet
            .filter { !existingIDs.contains($0) }
            .sorted()
            .map(Self.syntheticFollowedSender(for:))
        if !missingFollowed.isEmpty {
            baseList = missingFollowed + baseList
        }

        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return baseList }
        return baseList.filter { sender in
            sender.senderName.lowercased().contains(needle)
                || sender.senderEmail.lowercased().contains(needle)
                || sender.domain.lowercased().contains(needle)
        }
    }

    private static func syntheticFollowedSender(for key: String) -> GmailSenderDTO {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let atIdx = clean.lastIndex(of: "@") else {
            return GmailSenderDTO(senderEmail: "", senderName: clean, domain: clean)
        }
        let local = String(clean[..<atIdx])
        let domain = String(clean[clean.index(after: atIdx)...])
        let generic: Set<String> = ["newsletter", "newsletters", "updates", "noreply", "no-reply", "hello", "info", "digest", "mail", "team"]
        let domainStem = domain.split(separator: ".").first.map { String($0).capitalized } ?? domain
        let name = (local.isEmpty || generic.contains(local)) ? domainStem : local.replacingOccurrences(of: ".", with: " ").capitalized
        return GmailSenderDTO(senderEmail: clean, senderName: name, domain: domain)
    }

    private var isSessionExpired: Bool {
        scanState == .sessionExpired
    }

    private var shouldShowFindSenderBar: Bool {
        !isSessionExpired && (!displayedSenders.isEmpty || !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var surfaceBackground: Color {
        DesignTokens.Colors.canvas(for: colorScheme)
    }

    var body: some View {
        Group {
            if !isGmailSyncEnabled {
                gmailSyncUnavailableView
            } else if effectiveConnected {
                connectedManageSyncView
            } else {
                disconnectedConnectView
            }
        }
        .navigationTitle(isGmailSyncEnabled && effectiveConnected ? String(localized: "Manage Gmail Sync") : "Gmail")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isGmailSyncEnabled && effectiveConnected {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Manage Gmail Sync")
                            .font(DesignTokens.Typography.cardTitle)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(1)

                        if isBusySyncing {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.mini)
                                Text("Gmail is syncing")
                                    .font(DesignTokens.Typography.caption)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                            }
                        } else if isSessionExpired {
                            Text("Session expired · \(displayedConnectedEmail)")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.warning)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else if case .failed = scanState {
                            Text("Sync paused · \(displayedConnectedEmail)")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.warning)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Connected · \(displayedConnectedEmail)")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if isSessionExpired {
                            Button("Reconnect Gmail", systemImage: "arrow.clockwise.circle") { startGmailOAuth() }
                                .disabled(isConnecting)
                        } else {
                            Button("Re-scan Senders", systemImage: "arrow.clockwise") {
                                Task { @MainActor in await scanSenders(forceRefresh: true) }
                            }
                            .disabled(isScanningSenders || isConnecting)

                            Button(
                                followedSenderSet.isEmpty ? "Sync Followed Now" : "Sync Followed (\(followedSenderSet.count))",
                                systemImage: "arrow.triangle.2.circlepath"
                            ) {
                                Task { @MainActor in await syncAllFollowedSenders() }
                            }
                            .disabled(isSyncingFollowed || isConnecting || followedSenderSet.isEmpty)

                            Button("Reconnect Gmail", systemImage: "arrow.clockwise.circle") { startGmailOAuth() }
                                .disabled(isConnecting || isBusySyncing)
                        }

                        Button("Switch Google Account", systemImage: "arrow.left.arrow.right") { startGmailOAuth() }
                            .disabled(isConnecting || isBusySyncing)

                        Divider()

                        Button("Disconnect Gmail", systemImage: "minus.circle", role: .destructive) {
                            isConfirmingDisconnect = true
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(DesignTokens.Typography.body.weight(.semibold))
                    }
                    .accessibilityLabel("Gmail sync options")
                    .accessibilityIdentifier("gmail.manage.moreMenu")
                }
            }
        }
        .onAppear {
            refreshConnectionState()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            let wasConnected = isConnected
            let wasExpired = isSessionExpired
            refreshConnectionState()
            guard isGmailSyncEnabled else { return }
            if suppressNextAuthChangeScan {
                suppressNextAuthChangeScan = false
                return
            }
            if effectiveConnected && !isSessionExpired && (!wasConnected || wasExpired) {
                Task { @MainActor in
                    await scanSenders(forceRefresh: true)
                }
            }
        }
        .task {
            refreshConnectionState()
            guard isGmailSyncEnabled else { return }
            if effectiveConnected && !isSessionExpired {
                await scanSenders(forceRefresh: false)
                await hydrateConnectedAccountEmailIfNeeded()
            }
        }
        .confirmationDialog("Disconnect Gmail?", isPresented: $isConfirmingDisconnect, titleVisibility: .visible) {
            Button("Disconnect Gmail", role: .destructive) { disconnectGmail() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your Gmail newsletters will no longer sync to ReaderPod. Previously synced issues will remain in your Feeds.")
        }
        .alert(alertTitle, isPresented: isShowingAlert) {
            switch alertRecoveryAction {
            case .reconnectGmail:
                if isGmailSyncEnabled {
                    Button("Reconnect Gmail") { alertRecoveryAction = .none; startGmailOAuth() }
                    Button("Later", role: .cancel) { alertRecoveryAction = .none }
                } else {
                    Button("OK", role: .cancel) { alertRecoveryAction = .none }
                }
            case .retryScan:
                Button("Try Again") { alertRecoveryAction = .none; Task { @MainActor in await scanSenders(forceRefresh: true) } }
                Button("Cancel", role: .cancel) { alertRecoveryAction = .none }
            case .retrySyncAll:
                Button("Try Again") { alertRecoveryAction = .none; Task { @MainActor in await syncAllFollowedSenders() } }
                Button("Cancel", role: .cancel) { alertRecoveryAction = .none }
            case .retrySyncSender(let sender):
                Button("Try Again") { alertRecoveryAction = .none; retryFollowSender(sender) }
                Button("Cancel", role: .cancel) { alertRecoveryAction = .none }
            case .copyForwarding:
                if let validAddress = sanitizedForwardingAddress {
                    Button("Copy ReaderPod Email") {
                        #if canImport(UIKit)
                        UIPasteboard.general.string = validAddress
                        ClipboardLinkPromptModifier.markInternalCopyHandled()
                        #endif
                        alertRecoveryAction = .none
                    }
                }
                Button("OK", role: .cancel) { alertRecoveryAction = .none }
            case .openSafari(let fallbackURL):
                Button("Open in Safari") { alertRecoveryAction = .none; openURL(fallbackURL) }
                Button("Cancel", role: .cancel) { alertRecoveryAction = .none }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Unavailable State (Remote Flag Disabled)

    private var gmailSyncUnavailableView: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()
            ContentUnavailableView {
                Label("Gmail Sync Unavailable", systemImage: "envelope.badge")
            } description: {
                Text(
                    "Direct Gmail sync is temporarily unavailable. You can still receive all your newsletters in Feeds by forwarding them to your personal ReaderPod email."
                )
            } actions: {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    if let validAddress = sanitizedForwardingAddress {
                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = validAddress
                            ClipboardLinkPromptModifier.markInternalCopyHandled()
                            #endif
                            copiedUnavailableForwarding = true
                        } label: {
                            Text(copiedUnavailableForwarding ? "Copied ReaderPod Email" : "Copy ReaderPod Email")
                        }
                        .buttonStyle(IntegrationPrimaryButtonStyle())
                        .accessibilityIdentifier("gmail.unavailable.copyForwardingButton")
                    }
                    if isConnected {
                        Button(role: .destructive) {
                            isConfirmingDisconnect = true
                        } label: {
                            Text("Disconnect Gmail")
                                .font(DesignTokens.Typography.subheadlineMedium)
                        }
                        .padding(.top, DesignTokens.Spacing.xs)
                    }
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.xl)
        }
        .accessibilityIdentifier("gmail.unavailableView")
    }

    // MARK: - Connected Gmail account

    private var connectedManageSyncView: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if isScanningSenders && displayedSenders.isEmpty {
                VStack(spacing: DesignTokens.Spacing.md) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("Scanning Gmail for newsletters…")
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isSessionExpired && displayedSenders.isEmpty {
                ContentUnavailableView {
                    Label("Gmail Session Expired", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(
                        "Your Google authorization for \(displayedConnectedEmail) has expired. Reconnect Gmail to continue syncing — your followed senders will be preserved."
                    )
                } actions: {
                    VStack(spacing: DesignTokens.Spacing.sm) {
                        Button {
                            startGmailOAuth()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isConnecting {
                                    ProgressView()
                                }
                                Text(isConnecting ? "Reconnecting Gmail..." : "Reconnect Gmail")
                            }
                        }
                        .buttonStyle(IntegrationPrimaryButtonStyle())
                        .disabled(isConnecting)
                        .accessibilityIdentifier("gmail.manage.reconnectButton")

                        Button(role: .destructive) {
                            isConfirmingDisconnect = true
                        } label: {
                            Text("Disconnect Gmail")
                                .font(DesignTokens.Typography.subheadlineMedium)
                        }
                        .padding(.top, DesignTokens.Spacing.xs)
                        .disabled(isConnecting)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.xl)
            } else if case .failed(let errorDescription) = scanState, displayedSenders.isEmpty {
                ContentUnavailableView {
                    Label("Couldn't Reach Gmail", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(errorDescription)
                } actions: {
                    Button("Try Again") { Task { @MainActor in await scanSenders(forceRefresh: true) } }
                        .buttonStyle(IntegrationPrimaryButtonStyle())
                        .accessibilityIdentifier("gmail.manage.retryScanButton")
                }
                .padding(.horizontal, DesignTokens.Spacing.xl)
            } else if displayedSenders.isEmpty && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: searchQuery)
            } else if displayedSenders.isEmpty && scanState == .loaded {
                ContentUnavailableView {
                    Label("No Newsletter Senders Found", systemImage: "envelope.open")
                } description: {
                    Text("We scanned recent Gmail messages and didn't find newsletter senders yet.")
                } actions: {
                    Button("Re-scan Senders") { Task { @MainActor in await scanSenders(forceRefresh: true) } }
                        .buttonStyle(IntegrationPrimaryButtonStyle())
                        .accessibilityIdentifier("gmail.manage.rescanEmptyButton")
                }
                .padding(.horizontal, DesignTokens.Spacing.xl)
            } else {
                List {
                    if isSessionExpired {
                        Section {
                            HStack(spacing: DesignTokens.Spacing.md) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(DesignTokens.Colors.warning)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Session Expired")
                                        .font(DesignTokens.Typography.subheadlineSemibold)
                                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                                    Text("Reconnect Gmail to sync new issues.")
                                        .font(DesignTokens.Typography.footnote)
                                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                                }
                                Spacer(minLength: DesignTokens.Spacing.sm)
                                Button {
                                    startGmailOAuth()
                                } label: {
                                    Text(isConnecting ? "…" : String(localized: "Reconnect"))
                                        .font(DesignTokens.Typography.subheadlineSemibold)
                                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                                        .padding(.horizontal, 14)
                                        .frame(height: 32)
                                        .background(DesignTokens.Colors.textPrimary, in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(isConnecting)
                            }
                            .padding(DesignTokens.Spacing.md)
                            .background(
                                DesignTokens.Colors.warning.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                            )
                            .listRowBackground(surfaceBackground)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.sm, leading: DesignTokens.Spacing.lg, bottom: DesignTokens.Spacing.sm, trailing: DesignTokens.Spacing.lg))
                        }
                    }

                    ForEach(displayedSenders) { sender in
                        let isFollowing = followedSenderSet.contains(sender.id)
                        let isSyncingRow = syncingSenderIDs.contains(sender.id)
                        gmailSenderRow(
                            sender: sender,
                            isFollowing: isFollowing,
                            isSyncingRow: isSyncingRow
                        )
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.sm, leading: DesignTokens.Spacing.lg, bottom: DesignTokens.Spacing.sm, trailing: DesignTokens.Spacing.lg))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .background(surfaceBackground)
                .readerPodSoftScrollEdges()
                .refreshable {
                    await scanSenders(forceRefresh: true)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if shouldShowFindSenderBar {
                floatingFindSenderBar
            }
        }
    }

    private func gmailSenderRow(
        sender: GmailSenderDTO,
        isFollowing: Bool,
        isSyncingRow: Bool
    ) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            GmailSenderIconView(sender: sender)

            VStack(alignment: .leading, spacing: 2) {
                Text(sender.senderName)
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(sender.senderEmail.isEmpty ? sender.domain : sender.senderEmail)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            Button {
                toggleFollow(for: sender)
            } label: {
                HStack(spacing: 5) {
                    if isSyncingRow {
                        ProgressView()
                            .controlSize(.mini)
                    } else if isFollowing {
                        Image(systemName: "checkmark")
                            .font(DesignTokens.Typography.captionSemibold)
                    }
                    Text(isFollowing ? "Following" : "Follow")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                }
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .padding(.horizontal, isFollowing ? 14 : 18)
                .frame(height: 34)
                .background(
                    isFollowing ? Color.clear : Color(.tertiarySystemFill),
                    in: Capsule()
                )
                .overlay {
                    if isFollowing {
                        Capsule()
                            .strokeBorder(
                                DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                lineWidth: 1
                            )
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSyncingRow)
            .sensoryFeedback(.selection, trigger: isFollowing)
            .accessibilityLabel(isFollowing ? "Following \(sender.senderName)" : "Follow \(sender.senderName)")
            .accessibilityIdentifier("gmail.sender.follow.\(sender.id)")
        }
        .animation(.snappy(duration: 0.2), value: isFollowing)
    }

    private var floatingFindSenderBar: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "magnifyingglass")
                .font(DesignTokens.Typography.body.weight(.medium))
                .foregroundStyle(DesignTokens.Colors.textSecondary)

            TextField("Find Sender", text: $searchQuery)
                .font(DesignTokens.Typography.body)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("gmail.manage.findSenderField")

            if !searchQuery.isEmpty {
                Button {
                    searchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .frame(minHeight: 48)
        // Multi-control container (TextField + Clear Button): keep glass non-interactive so it never steals touches (Rule 70).
        .readerPodGlassCapsule(interactive: false)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.sm)
        .padding(.bottom, DesignTokens.Spacing.md)
    }

    // MARK: - Disconnected State

    private var disconnectedConnectView: some View {
        List {
            Section {
                IntegrationHeroHeader(
                    assetName: "BrandGmail",
                    fallbackSymbol: "envelope",
                    title: String(localized: "Sync your newsletters"),
                    subtitle: String(localized: "Connect Gmail securely and choose exactly which senders arrive in your ReaderPod Feeds.")
                )
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section {
                Button {
                    startGmailOAuth()
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isConnecting {
                            ProgressView()
                        }
                        Text(isConnecting ? "Connecting Gmail..." : "Continue with Google")
                    }
                }
                .buttonStyle(IntegrationPrimaryButtonStyle())
                .disabled(isConnecting)
                .accessibilityIdentifier("gmail.connect.primaryButton")
                .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section {
                privacyReassuranceLine(
                    symbol: "lock.shield",
                    text: "Read-only access — ReaderPod only imports newsletters you follow"
                )
                privacyReassuranceLine(
                    symbol: "eye.slash",
                    text: "Personal emails and unfollowed senders never enter your Feeds"
                )
                privacyReassuranceLine(
                    symbol: "hand.raised",
                    text: "Disconnect anytime in one tap"
                )
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(DesignTokens.Spacing.md)
    }

    private func privacyReassuranceLine(symbol: String, text: LocalizedStringKey) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: symbol)
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 22)
            Text(text)
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Spacer(minLength: 0)
        }
    }

    // MARK: - State & Network Actions

    private var displayedConnectedEmail: String {
        if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return email
        }
        return String(localized: "Gmail Account")
    }

    private func refreshConnectionState() {
        let health = IntegrationsService.gmailConnectionHealth
        isConnected = health != .disconnected
        accountEmail = IntegrationCredentialStore.load(.gmailAccountEmail)
        if health == .sessionExpired {
            scanState = .sessionExpired
        } else if health == .disconnected {
            scanState = .idle
            discoveredSenders = []
        } else if scanState == .sessionExpired {
            scanState = .idle
        }
    }

    @MainActor
    private func hydrateConnectedAccountEmailIfNeeded() async {
        guard isConnected, !isSessionExpired else { return }
        if let existing = accountEmail, !existing.isEmpty { return }
        guard let token = IntegrationCredentialStore.load(.gmailAccessToken) else { return }
        if let fetched = await IntegrationsService.shared.fetchGmailAccountEmail(accessToken: token) {
            IntegrationCredentialStore.save(fetched, for: .gmailAccountEmail)
            accountEmail = fetched
        }
    }

    private func disconnectGmail() {
        isConnected = false
        accountEmail = nil
        discoveredSenders = []
        scanState = .idle
        syncingSenderIDs.removeAll()
        lastSyncTimestamp = 0
        lastSyncCount = 0
        IntegrationsService.clearGmailCredentials()
    }

    private func toggleFollow(for sender: GmailSenderDTO) {
        let senderKey = sender.id
        guard !syncingSenderIDs.contains(senderKey) else { return }
        var current = followedSenderSet
        let willFollow = !current.contains(senderKey)
        if willFollow {
            current.insert(senderKey)
        } else {
            current.remove(senderKey)
        }
        followedSendersJSON = GmailFollowedSendersStore.encode(current)

        if willFollow {
            Task { @MainActor in
                await syncSingleSender(sender, rollbackOnFailure: true)
            }
        }
    }

    private func retryFollowSender(_ sender: GmailSenderDTO) {
        var current = followedSenderSet
        current.insert(sender.id)
        followedSendersJSON = GmailFollowedSendersStore.encode(current)
        Task { @MainActor in
            await syncSingleSender(sender, rollbackOnFailure: true)
        }
    }

    private func rollbackFollow(for senderKey: String) {
        var current = followedSenderSet
        guard current.remove(senderKey) != nil else { return }
        followedSendersJSON = GmailFollowedSendersStore.encode(current)
    }

    @MainActor
    private func scanSenders(forceRefresh: Bool) async {
        guard !isScanningSenders else { return }
        if !forceRefresh && scanState == .loaded && !discoveredSenders.isEmpty { return }
        let accessToken = IntegrationCredentialStore.load(.gmailAccessToken) ?? ""
        let refreshToken = IntegrationCredentialStore.load(.gmailRefreshToken)
        guard !accessToken.isEmpty || (refreshToken?.isEmpty == false) else {
            scanState = .sessionExpired
            return
        }

        isScanningSenders = true
        if displayedSenders.isEmpty { scanState = .scanning }
        defer { isScanningSenders = false }
        do {
            let scanned = try await IntegrationsService.shared.discoverGmailSenders(
                accessToken: accessToken,
                refreshToken: refreshToken
            )
            discoveredSenders = scanned
            scanState = .loaded
            await hydrateConnectedAccountEmailIfNeeded()
        } catch let error as IntegrationsError {
            if case .serverError(let statusCode, _) = error, statusCode == 401 {
                scanState = .sessionExpired
                if !displayedSenders.isEmpty { presentReconnectAlert() }
            } else {
                handleScanFailure()
            }
        } catch {
            handleScanFailure()
        }
    }

    private func presentAlert(_ title: String, _ message: String, action: GmailAlertRecoveryAction = .none) {
        alertRecoveryAction = action
        alertTitle = title
        alertMessage = message
    }

    private func handleScanFailure() {
        let message = String(localized: "We couldn't reach Gmail right now. Check your connection and try again.")
        scanState = .failed(message)
        if !displayedSenders.isEmpty {
            presentAlert(String(localized: "Couldn't Scan Gmail Senders"), message, action: .retryScan)
        }
    }

    private func presentReconnectAlert() {
        presentAlert(
            String(localized: "Gmail Session Expired"),
            String(localized: "Your Google authorization for \(displayedConnectedEmail) has expired. Reconnect now to resume syncing newsletters."),
            action: .reconnectGmail
        )
    }

    @MainActor
    private func syncSingleSender(_ sender: GmailSenderDTO, rollbackOnFailure: Bool = false) async {
        let senderKey = sender.id
        guard !syncingSenderIDs.contains(senderKey) else { return }
        let accessToken = IntegrationCredentialStore.load(.gmailAccessToken) ?? ""
        let refreshToken = IntegrationCredentialStore.load(.gmailRefreshToken)
        guard !accessToken.isEmpty || (refreshToken?.isEmpty == false) else {
            if rollbackOnFailure { rollbackFollow(for: senderKey) }
            scanState = .sessionExpired
            presentReconnectAlert()
            return
        }

        syncingSenderIDs.insert(senderKey)
        defer { syncingSenderIDs.remove(senderKey) }

        do {
            let newsletters = try await IntegrationsService.shared.syncGmailNewsletters(
                accessToken: accessToken,
                refreshToken: refreshToken,
                followedSenders: [senderKey],
                maxResults: 10
            )
            guard followedSenderSet.contains(senderKey) else { return }
            let added = store.ingestGmailNewsletters(newsletters)
            lastSyncTimestamp = Date().timeIntervalSince1970
            lastSyncCount = max(lastSyncCount, added)
        } catch let error as IntegrationsError {
            if rollbackOnFailure { rollbackFollow(for: senderKey) }
            if case .serverError(let statusCode, _) = error, statusCode == 401 {
                scanState = .sessionExpired
                presentReconnectAlert()
            } else {
                presentAlert(
                    String(localized: "Couldn't Sync \(sender.senderName)"),
                    String(localized: "We couldn't fetch recent issues right now. Try syncing again in a moment."),
                    action: .retrySyncSender(sender)
                )
            }
        } catch {
            if rollbackOnFailure { rollbackFollow(for: senderKey) }
            presentAlert(
                String(localized: "Couldn't Sync \(sender.senderName)"),
                String(localized: "We couldn't fetch recent issues right now. Try syncing again in a moment."),
                action: .retrySyncSender(sender)
            )
        }
    }

    @MainActor
    private func syncAllFollowedSenders() async {
        let followed = Array(followedSenderSet)
        guard !followed.isEmpty else {
            presentAlert(
                String(localized: "No Followed Senders"),
                String(localized: "Tap Follow next to any newsletter sender below to start bringing their issues into your Feeds.")
            )
            return
        }
        let accessToken = IntegrationCredentialStore.load(.gmailAccessToken) ?? ""
        let refreshToken = IntegrationCredentialStore.load(.gmailRefreshToken)
        guard !accessToken.isEmpty || (refreshToken?.isEmpty == false) else {
            presentAlert(String(localized: "Gmail Not Connected"), String(localized: "Connect Gmail first to sync followed newsletters."), action: .reconnectGmail)
            return
        }
        guard !isSyncingFollowed else { return }

        isSyncingFollowed = true
        defer { isSyncingFollowed = false }
        do {
            let newsletters = try await IntegrationsService.shared.syncGmailNewsletters(
                accessToken: accessToken,
                refreshToken: refreshToken,
                followedSenders: followed,
                maxResults: 25
            )
            let added = store.ingestGmailNewsletters(newsletters)
            lastSyncTimestamp = Date().timeIntervalSince1970
            lastSyncCount = added
        } catch let error as IntegrationsError {
            if case .serverError(let statusCode, _) = error, statusCode == 401 {
                scanState = .sessionExpired
                presentReconnectAlert()
            } else {
                presentAlert(String(localized: "Couldn't Sync Newsletters"), String(localized: "We couldn't reach Gmail right now. Please try again in a moment."), action: .retrySyncAll)
            }
        } catch {
            presentAlert(String(localized: "Couldn't Sync Newsletters"), String(localized: "We couldn't reach Gmail right now. Please try again in a moment."), action: .retrySyncAll)
        }
    }

    private func startGmailOAuth() {
        guard isGmailSyncEnabled else {
            presentAlert(
                String(localized: "Gmail Sync Unavailable"),
                String(localized: "Direct Gmail sync is currently unavailable. Use Email Forwarding to receive newsletters in ReaderPod."),
                action: sanitizedForwardingAddress != nil ? .copyForwarding : .none
            )
            return
        }
        isConnecting = true
        Task { @MainActor in
            defer { isConnecting = false }
            do {
                guard let connectURL = try await IntegrationsService.shared.fetchGmailConnectURL() else {
                    if let validAddress = sanitizedForwardingAddress {
                        presentAlert(
                            String(localized: "Gmail Sign-In Unavailable"),
                            String(localized: "Gmail sign-in isn’t available right now. In the meantime, you can forward newsletters to your ReaderPod email (\(validAddress))."),
                            action: .copyForwarding
                        )
                    } else {
                        presentAlert(
                            String(localized: "Gmail Sign-In Unavailable"),
                            String(localized: "Gmail sign-in isn’t available right now. You can forward newsletters using your personal ReaderPod email in Add Sources.")
                        )
                    }
                    return
                }
                do {
                    let callbackURL = try await oauthCoordinator.startOAuth(url: connectURL)
                    switch GmailOAuthCallbackParser.parse(callbackURL) {
                    case .token(let token):
                        suppressNextAuthChangeScan = true
                        if let payload = GmailOAuthCallbackParser.parseTokenPayload(callbackURL) {
                            IntegrationsService.storeGmailTokens(payload)
                            accountEmail = payload.accountEmail
                        } else {
                            IntegrationCredentialStore.save(token, for: .gmailAccessToken)
                            IntegrationsService.setGmailSessionExpired(false)
                        }
                        suppressNextAuthChangeScan = false
                        isConnected = true
                        scanState = .idle
                        await scanSenders(forceRefresh: true)
                    case .error:
                        presentAlert(String(localized: "Couldn’t Connect Gmail"), String(localized: "Google sign-in didn’t complete. Please try again."), action: .reconnectGmail)
                    case .missingToken:
                        presentAlert(String(localized: "Couldn’t Finish Sign-In"), String(localized: "Google sign-in didn’t finish connecting your account. Please try again."), action: .reconnectGmail)
                    }
                } catch let authError as ASWebAuthenticationSessionError where authError.code == .canceledLogin {
                    return
                } catch {
                    presentAlert(String(localized: "Unable to Open Google Sign-In"), String(localized: "In-app sign-in couldn't start. You can continue in Safari instead."), action: .openSafari(connectURL))
                }
            } catch {
                presentAlert(String(localized: "Couldn't Connect Gmail"), String(localized: "Please check your internet connection and try again."), action: .reconnectGmail)
            }
        }
    }

    private static let previewSampleSenders: [GmailSenderDTO] = [
        GmailSenderDTO(senderEmail: "speedrun@substack.com", senderName: "a16z speedrun", domain: "substack.com", issueCount: 6, hasListHeader: true),
        GmailSenderDTO(senderEmail: "updates@stratechery.com", senderName: "Stratechery", domain: "stratechery.com", issueCount: 12, hasListHeader: true),
        GmailSenderDTO(senderEmail: "newsletter@pragmaticengineer.com", senderName: "The Pragmatic Engineer", domain: "pragmaticengineer.com", issueCount: 8, hasListHeader: true),
        GmailSenderDTO(senderEmail: "morning@nytimes.com", senderName: "The Morning", domain: "nytimes.com", issueCount: 14, hasListHeader: true)
    ]
}

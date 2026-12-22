import AuthenticationServices
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Unified Newsletter Setup Tab ([ Gmail | Forwarding ])

enum NewsletterSetupTab: String, CaseIterable, Identifiable {
    case gmail
    case forwarding

    var id: String { rawValue }
}

// MARK: - Newsletter setup via Gmail or forwarding

struct SyncNewslettersView: View {
    let store: ReaderPodAppStore?
    let explicitForwardingAddress: String?
    let initialTab: NewsletterSetupTab

    init(
        store: ReaderPodAppStore,
        initialTab: NewsletterSetupTab = .gmail
    ) {
        self.store = store
        self.explicitForwardingAddress = nil
        self.initialTab = initialTab
    }

    init(
        forwardingAddress: String,
        store: ReaderPodAppStore? = nil,
        initialTab: NewsletterSetupTab = .forwarding
    ) {
        self.store = store
        self.explicitForwardingAddress = forwardingAddress
        self.initialTab = initialTab
    }

    var body: some View {
        let isGmailSyncEnabled = LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled)
        let resolvedStore = store ?? ReaderPodAppStore.current
        let initialAuthoritativeAddress: String? = {
            guard resolvedStore?.hasPlusAccess == true, LiveServicesManager.isSignedIn else { return nil }
            return IntegrationsService.normalizedAuthoritativeForwardingAddress(explicitForwardingAddress)
                ?? IntegrationsService.normalizedAuthoritativeForwardingAddress(resolvedStore?.newsletterForwardingAddress)
        }()

        UnifiedNewsletterSetupSheet(
            store: resolvedStore,
            initialForwardingAddress: initialAuthoritativeAddress,
            initialTab: isGmailSyncEnabled ? initialTab : .forwarding,
            isGmailSyncEnabled: isGmailSyncEnabled
        )
    }
}

private struct UnifiedNewsletterSetupSheet: View {
    private enum ForwardingAliasState: Equatable {
        case signedOut
        case loading
        case loaded(String)
        case disabled
        case failed(String)
    }

    private enum NewsletterAlertAction {
        case none
        case switchToForwarding
        case retryConnectGmail
        case retryRotateAlias
    }

    let store: ReaderPodAppStore?
    let isGmailSyncEnabled: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    @State private var activeTab: NewsletterSetupTab
    @State private var aliasState: ForwardingAliasState
    @State private var oauthCoordinator = GmailOAuthSessionCoordinator()
    @State private var gmailHealth: GmailConnectionHealth = .disconnected
    @State private var accountEmail: String?
    @State private var isConnecting: Bool = false
    @State private var isPushingManageGmail: Bool = false
    @State private var isRotatingAlias: Bool = false
    @State private var isConfirmingRotateAlias: Bool = false
    @State private var isPresentingSignIn: Bool = false
    @State private var copiedAddress: Bool = false
    @State private var rotatedNoticeVisible: Bool = false
    @State private var isShowingInstructions: Bool = false
    @State private var alertAction: NewsletterAlertAction = .none
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    init(
        store: ReaderPodAppStore?,
        initialForwardingAddress: String?,
        initialTab: NewsletterSetupTab,
        isGmailSyncEnabled: Bool
    ) {
        self.store = store
        self.isGmailSyncEnabled = isGmailSyncEnabled
        self._activeTab = State(initialValue: isGmailSyncEnabled ? initialTab : .forwarding)
        if !(store?.hasPlusAccess ?? false) || !LiveServicesManager.isSignedIn {
            self._aliasState = State(initialValue: .signedOut)
        } else if let valid = IntegrationsService.normalizedAuthoritativeForwardingAddress(initialForwardingAddress) {
            self._aliasState = State(initialValue: .loaded(valid))
        } else {
            self._aliasState = State(initialValue: .loading)
        }
    }

    private var isNewsletterLocked: Bool {
        !(store?.hasPlusAccess ?? false)
    }

    private var effectiveTab: NewsletterSetupTab {
        isGmailSyncEnabled ? activeTab : .forwarding
    }

    private var currentAuthoritativeAddress: String? {
        if case .loaded(let address) = aliasState {
            return address
        }
        return nil
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )
    }

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        // Top Hero Mosaic Half
                        VStack(spacing: 0) {
                            Spacer(minLength: DesignTokens.Spacing.xxl)

                            publisherMosaic
                                .padding(.horizontal, DesignTokens.Spacing.xxl)

                            Spacer(minLength: DesignTokens.Spacing.xxl)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: max(300, proxy.size.height * 0.50))
                        .background(DesignTokens.Colors.canvas(for: colorScheme))

                        // Bottom Elevated Action Half
                        VStack(spacing: DesignTokens.Spacing.xl) {
                            if effectiveTab == .gmail {
                                gmailPanelContent
                                    .transition(.opacity)
                            } else {
                                forwardingPanelContent
                                    .transition(.opacity)
                            }
                        }
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                        .padding(.top, DesignTokens.Spacing.xxxl)
                        .padding(.bottom, DesignTokens.Spacing.xxxl)
                        .frame(maxWidth: .infinity, alignment: .top)
                        .frame(minHeight: max(260, proxy.size.height * 0.50), alignment: .top)
                        .background(DesignTokens.Colors.groupedSurface)
                        .overlay(alignment: .top) {
                            Rectangle()
                                .fill(DesignTokens.Colors.hairlineBorder(for: colorScheme))
                                .frame(height: DesignTokens.Border.hairline)
                        }
                    }
                    .frame(minHeight: proxy.size.height)
                    .animation(.smooth(duration: 0.24), value: effectiveTab)
                }
            }
            .background(DesignTokens.Colors.groupedSurface.ignoresSafeArea())
            .proFeatureGate(
                isLocked: isNewsletterLocked,
                title: String(localized: "Newsletters require Plus or Pro"),
                subtitle: String(localized: "Forward email newsletters and connect Gmail\nstraight into your Feeds."),
                onUpgrade: {
                    dismiss()
                    if let targetStore = store ?? ReaderPodAppStore.current {
                        targetStore.paywallPreferredTier = .plus
                        targetStore.isPresentingProPaywall = true
                    }
                }
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(DesignTokens.Typography.body.weight(.semibold))
                    }
                    .accessibilityLabel("Close")
                    .accessibilityIdentifier("newsletters.setup.closeButton")
                }

                if isGmailSyncEnabled {
                    ToolbarItem(placement: .principal) {
                        Picker("Newsletter setup mode", selection: $activeTab) {
                            Text(verbatim: "Gmail").tag(NewsletterSetupTab.gmail)
                            Text("Forwarding").tag(NewsletterSetupTab.forwarding)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 220)
                        .accessibilityIdentifier("newsletters.setup.modePicker")
                    }
                }
            }
            .navigationDestination(isPresented: $isPushingManageGmail) {
                if isGmailSyncEnabled, let store {
                    GmailConnectionDetailView(
                        store: store,
                        forwardingAddress: currentAuthoritativeAddress ?? ""
                    )
                }
            }
        }
        .task(id: !isNewsletterLocked) {
            guard !isNewsletterLocked else { return }
            if isGmailSyncEnabled {
                await refreshGmailConnectionStateAsync()
            }
            await loadAuthoritativeAlias(forceReload: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.authDidChange"))) { _ in
            guard !isNewsletterLocked else { return }
            Task { @MainActor in
                await loadAuthoritativeAlias(forceReload: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            guard !isNewsletterLocked, isGmailSyncEnabled else { return }
            Task { @MainActor in
                await refreshGmailConnectionStateAsync()
            }
        }
        .sheet(isPresented: $isShowingInstructions) {
            if let address = currentAuthoritativeAddress {
                ForwardingInstructionsSheet(
                    forwardingAddress: address,
                    store: store
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $isPresentingSignIn) {
            if let store {
                SignInSheet(store: store) {
                    isPresentingSignIn = false
                    Task { @MainActor in
                        await loadAuthoritativeAlias(forceReload: true)
                    }
                }
            }
        }
        .background(
            Color.clear.alert(
                "Rotate Forwarding Address?",
                isPresented: $isConfirmingRotateAlias
            ) {
                Button("Rotate Address", role: .destructive) {
                    rotateAuthoritativeAlias()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("ReaderPod will generate a new @mail.getreaderpod.app address. Emails sent to your previous address will stop arriving, so update any forwarding rules.")
            }
        )
        .alert(alertTitle, isPresented: isShowingAlert) {
            switch alertAction {
            case .switchToForwarding:
                Button("Switch to Forwarding") {
                    alertAction = .none
                    withAnimation(.smooth(duration: 0.24)) {
                        activeTab = .forwarding
                    }
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .retryConnectGmail:
                Button("Try Again") {
                    alertAction = .none
                    connectGmail()
                }
                Button("Switch to Forwarding") {
                    alertAction = .none
                    withAnimation(.smooth(duration: 0.24)) {
                        activeTab = .forwarding
                    }
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .retryRotateAlias:
                Button("Try Again") {
                    alertAction = .none
                    rotateAuthoritativeAlias()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - 7-Tile Publisher Mosaic (Center Switches Smoothly Between Gmail & ReaderPod)

    private var publisherMosaic: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                brandMosaicTile(assetName: "BrandWSJ", size: 80, cornerRadius: 20)

                brandMosaicTile(assetName: "BrandEconomist", size: 66, cornerRadius: 16)
                    .offset(y: 6)
            }

            HStack(spacing: 14) {
                brandMosaicTile(assetName: "BrandNYT", size: 80, cornerRadius: 20)

                ZStack {
                    if effectiveTab == .gmail {
                        brandMosaicTile(assetName: "BrandGmail", size: 106, cornerRadius: 24)
                            .transition(.opacity.combined(with: .scale(scale: 0.90)))
                    } else {
                        brandMosaicTile(assetName: "BrandAppIcon", size: 106, cornerRadius: 24)
                            .transition(.opacity.combined(with: .scale(scale: 0.90)))
                    }
                }
                .frame(width: 106, height: 106)
                .animation(.spring(duration: 0.34, bounce: 0.16), value: effectiveTab)

                brandMosaicTile(assetName: "BrandSubstack", size: 80, cornerRadius: 20)
            }

            HStack(spacing: 14) {
                brandMosaicTile(assetName: "BrandNewYorker", size: 64, cornerRadius: 16)
                    .offset(y: -8)

                brandMosaicTile(assetName: "BrandAtlantic", size: 80, cornerRadius: 20)

                brandMosaicTile(assetName: "BrandBloomberg", size: 64, cornerRadius: 16)
                    .offset(y: -6)
            }
        }
        .accessibilityHidden(true)
    }

    private func brandMosaicTile(
        assetName: String,
        size: CGFloat,
        cornerRadius: CGFloat
    ) -> some View {
        Image(assetName)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: 0.75)
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 4)
    }

    // MARK: - Gmail Tab Content (Feature-Flag Gated)

    private var gmailPanelContent: some View {
        VStack(spacing: DesignTokens.Spacing.xl) {
            VStack(spacing: DesignTokens.Spacing.md) {
                Text("Sync your newsletters")
                    .font(DesignTokens.Typography.screenTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                if gmailHealth == .sessionExpired {
                    Label("Gmail Session Expired", systemImage: "exclamationmark.triangle.fill")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(DesignTokens.Colors.warning)
                }

                Text(gmailSubtitle)
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
            }

            primaryCapsuleButton(
                title: gmailButtonTitle,
                identifier: "newsletters.gmail.primaryButton",
                isBusy: isConnecting
            ) {
                switch gmailHealth {
                case .connected where store != nil:
                    isPushingManageGmail = true
                default:
                    connectGmail()
                }
            }
        }
    }

    private var gmailSubtitle: String {
        switch gmailHealth {
        case .connected:
            if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return String(localized: "Connected as \(email). Choose which senders arrive in your Feeds.")
            }
            return String(localized: "Gmail is connected. Choose which senders arrive in your Feeds.")
        case .sessionExpired:
            if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return String(localized: "Reconnect \(email) to continue syncing your newsletters into your Feeds.")
            }
            return String(localized: "Reconnect Gmail to continue syncing your newsletters into your Feeds.")
        case .disconnected:
            return String(localized: "Connect Gmail securely, and new posts arrive in your Feeds.")
        }
    }

    private var gmailButtonTitle: String {
        if isConnecting {
            return gmailHealth == .sessionExpired
                ? String(localized: "Reconnecting Gmail...")
                : String(localized: "Connecting Gmail...")
        }
        switch gmailHealth {
        case .connected: return String(localized: "Manage Gmail Sync")
        case .sessionExpired: return String(localized: "Reconnect Gmail")
        case .disconnected: return String(localized: "Connect Gmail")
        }
    }

    // MARK: - Forwarding Tab Content

    private var forwardingPanelContent: some View {
        VStack(spacing: DesignTokens.Spacing.xl) {
            VStack(spacing: DesignTokens.Spacing.md) {
                Text("Forward newsletters")
                    .font(DesignTokens.Typography.screenTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                Text("Set up forwarding rules in about five minutes. New posts arrive in your Feeds.")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DesignTokens.Spacing.xs)
            }

            switch aliasState {
            case .signedOut:
                forwardingStatusCallout(
                    title: "Sign in for your ReaderPod email",
                    systemImage: "envelope.badge",
                    titleColor: DesignTokens.Colors.textPrimary,
                    message: String(localized: "Sign in to receive your personal @mail.getreaderpod.app address so forwarded newsletters route privately to your Feeds."),
                    buttonTitle: String(localized: "Sign In to ReaderPod"),
                    buttonIdentifier: "newsletters.forwarding.signInButton",
                    action: presentSignIn
                )

            case .loading:
                loadingForwardingCard

            case .loaded(let address):
                loadedForwardingSection(address: address)

            case .disabled:
                forwardingStatusCallout(
                    title: "Forwarding address is paused",
                    systemImage: "pause.circle",
                    titleColor: DesignTokens.Colors.textPrimary,
                    message: String(localized: "Generate a new personal @mail.getreaderpod.app address to start receiving forwarded newsletters again."),
                    buttonTitle: isRotatingAlias ? String(localized: "Generating Address...") : String(localized: "Generate New Address"),
                    buttonIdentifier: "newsletters.forwarding.generateButton",
                    isBusy: isRotatingAlias,
                    action: rotateAuthoritativeAlias
                )

            case .failed(let message):
                forwardingStatusCallout(
                    title: "Couldn't load forwarding email",
                    systemImage: "exclamationmark.triangle",
                    titleColor: DesignTokens.Colors.warning,
                    message: message,
                    buttonTitle: String(localized: "Try Again"),
                    buttonIdentifier: "newsletters.forwarding.retryButton"
                ) {
                    Task { @MainActor in
                        await loadAuthoritativeAlias(forceReload: true)
                    }
                }
            }
        }
    }

    private func forwardingStatusCallout(
        title: LocalizedStringKey,
        systemImage: String,
        titleColor: Color,
        message: String,
        buttonTitle: String,
        buttonIdentifier: String,
        isBusy: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                Label(title, systemImage: systemImage)
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(titleColor)
                    .multilineTextAlignment(.center)

                Text(message)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(DesignTokens.Spacing.lg)
            .background(
                DesignTokens.Colors.canvas(for: colorScheme),
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: 1)
            )

            primaryCapsuleButton(
                title: buttonTitle,
                identifier: buttonIdentifier,
                isBusy: isBusy,
                action: action
            )
        }
    }

    private func primaryCapsuleButton(
        title: String,
        identifier: String,
        isBusy: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if isBusy {
                    ProgressView()
                        .tint(DesignTokens.Colors.systemBackground)
                }
                Text(title)
                    .font(DesignTokens.Typography.cardTitle)
            }
            .foregroundStyle(DesignTokens.Colors.systemBackground)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 52)
            .background(DesignTokens.Colors.textPrimary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityIdentifier(identifier)
    }

    private var loadingForwardingCard: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            ProgressView()
            Text("Loading your personal ReaderPod email...")
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.xl)
        .background(
            DesignTokens.Colors.canvas(for: colorScheme),
            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: 1)
        )
        .accessibilityIdentifier("newsletters.forwarding.loadingState")
    }

    private func loadedForwardingSection(address: String) -> some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            // Adaptive Forwarding Email Card with Inline Copy & Share
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(forwardingStatusCaption)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(
                            (copiedAddress || rotatedNoticeVisible)
                                ? DesignTokens.Colors.success
                                : DesignTokens.Colors.textSecondary
                        )

                    Text(address)
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("newsletters.forwarding.addressText")
                }
                .padding(.leading, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Button {
                    copyForwardingAddress(address)
                } label: {
                    Image(systemName: copiedAddress ? "checkmark" : "doc.on.doc")
                        .font(DesignTokens.Typography.body.weight(.medium))
                        .foregroundStyle(copiedAddress ? DesignTokens.Colors.success : DesignTokens.Colors.textPrimary.opacity(0.82))
                        .contentTransition(.symbolEffect(.replace))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copiedAddress)
                .accessibilityLabel("Copy ReaderPod forwarding email")
                .accessibilityIdentifier("newsletters.forwarding.copyButton")

                Rectangle()
                    .fill(DesignTokens.Colors.hairlineBorder(for: colorScheme))
                    .frame(width: 1, height: 28)
                    .accessibilityHidden(true)

                ShareLink(item: address) {
                    Image(systemName: "square.and.arrow.up")
                        .font(DesignTokens.Typography.body.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.textPrimary.opacity(0.82))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share ReaderPod forwarding email")
                .accessibilityIdentifier("newsletters.forwarding.shareButton")
                .padding(.trailing, DesignTokens.Spacing.xs)
            }
            .background(
                DesignTokens.Colors.canvas(for: colorScheme),
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.hairlineBorder(for: colorScheme), lineWidth: 1)
            )

            primaryCapsuleButton(
                title: String(localized: "View Instructions"),
                identifier: "newsletters.forwarding.instructionsButton"
            ) {
                isShowingInstructions = true
            }

            Button {
                isConfirmingRotateAlias = true
            } label: {
                HStack(spacing: DesignTokens.Spacing.xs) {
                    if isRotatingAlias {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(DesignTokens.Typography.footnote.weight(.semibold))
                    }
                    Text(isRotatingAlias ? "Rotating Address..." : "Rotate Forwarding Address")
                        .font(DesignTokens.Typography.subheadlineMedium)
                }
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(minHeight: 44)
                .padding(.horizontal, DesignTokens.Spacing.md)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRotatingAlias)
            .accessibilityIdentifier("newsletters.forwarding.rotateButton")
        }
    }

    private var forwardingStatusCaption: String {
        if copiedAddress {
            return String(localized: "Copied to clipboard")
        }
        if rotatedNoticeVisible {
            return String(localized: "New forwarding address ready")
        }
        return String(localized: "Your ReaderPod email:")
    }

    // MARK: - Actions

    @MainActor
    private func loadAuthoritativeAlias(forceReload: Bool) async {
        guard !isNewsletterLocked else { return }
        guard LiveServicesManager.isSignedIn else {
            store?.clearCachedServerNewsletterForwardingAddress()
            aliasState = .signedOut
            return
        }

        if !forceReload, let cached = store?.hydrateCachedServerNewsletterForwardingAddress() {
            aliasState = .loaded(cached)
        } else if case .loaded = aliasState, !forceReload {
            // Keep displaying the validated cached address while confirming with the server.
        } else {
            aliasState = .loading
        }

        do {
            let alias: NewsletterAliasDTO
            if let store {
                alias = try await store.loadServerNewsletterAlias()
            } else {
                alias = try await IntegrationsService.shared.fetchNewsletterAlias()
            }
            if alias.isUsableAuthoritativeAddress {
                aliasState = .loaded(alias.address)
            } else if alias.status == .disabled {
                aliasState = .disabled
            } else {
                aliasState = .failed(
                    String(localized: "Your ReaderPod forwarding address isn't active right now. Generate a new address or try again.")
                )
            }
        } catch IntegrationsError.readerPodSignInRequired {
            aliasState = .signedOut
        } catch {
            if case .loaded = aliasState {
                return
            }
            aliasState = .failed(
                String(localized: "We couldn't reach ReaderPod right now. Check your connection and try again.")
            )
        }
    }

    private func rotateAuthoritativeAlias() {
        guard !isNewsletterLocked, !isRotatingAlias else { return }
        guard LiveServicesManager.isSignedIn else {
            aliasState = .signedOut
            return
        }
        isRotatingAlias = true
        Task { @MainActor in
            defer { isRotatingAlias = false }
            do {
                let rotated: NewsletterAliasDTO
                if let store {
                    rotated = try await store.rotateServerNewsletterAlias()
                } else {
                    rotated = try await IntegrationsService.shared.rotateNewsletterAlias()
                }
                guard rotated.isUsableAuthoritativeAddress else {
                    alertAction = .retryRotateAlias
                    alertTitle = String(localized: "Couldn't Rotate Address")
                    alertMessage = String(localized: "ReaderPod returned an inactive forwarding address. Please try again.")
                    return
                }
                aliasState = .loaded(rotated.address)
                copiedAddress = false
                withAnimation(.easeInOut(duration: 0.18)) {
                    rotatedNoticeVisible = true
                }
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(3.0))
                    withAnimation(.easeInOut(duration: 0.18)) {
                        rotatedNoticeVisible = false
                    }
                }
            } catch IntegrationsError.readerPodSignInRequired {
                aliasState = .signedOut
            } catch {
                alertAction = .retryRotateAlias
                alertTitle = String(localized: "Couldn't Rotate Address")
                alertMessage = String(localized: "We couldn't generate a new forwarding address right now. Check your connection and try again.")
            }
        }
    }

    private func presentSignIn() {
        if store != nil {
            isPresentingSignIn = true
        } else {
            dismiss()
            NotificationCenter.default.post(
                name: Notification.Name("app.readerpod.presentSignIn"),
                object: nil
            )
        }
    }

    private func copyForwardingAddress(_ address: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = address
        #endif
        ClipboardLinkPromptModifier.markInternalCopyHandled()
        rotatedNoticeVisible = false
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedAddress = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.0))
            withAnimation(.easeInOut(duration: 0.18)) {
                copiedAddress = false
            }
        }
    }

    @MainActor
    private func refreshGmailConnectionStateAsync() async {
        guard !isNewsletterLocked, isGmailSyncEnabled else { return }
        let snapshot = await IntegrationsService.shared.gmailConnectionSnapshot()
        gmailHealth = snapshot.health
        accountEmail = snapshot.email
        if snapshot.health == .connected,
           snapshot.email?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
           let token = IntegrationCredentialStore.load(.gmailAccessToken) {
            if let fetched = await IntegrationsService.shared.fetchGmailAccountEmail(accessToken: token) {
                IntegrationCredentialStore.save(fetched, for: .gmailAccountEmail)
                accountEmail = fetched
            }
        }
    }

    private func connectGmail() {
        guard !isNewsletterLocked else { return }
        guard isGmailSyncEnabled else {
            activeTab = .forwarding
            return
        }
        isConnecting = true
        Task { @MainActor in
            defer { isConnecting = false }
            do {
                guard let connectURL = try await IntegrationsService.shared.fetchGmailConnectURL() else {
                    alertAction = .switchToForwarding
                    alertTitle = String(localized: "Gmail Sync Unavailable")
                    alertMessage = String(localized: "Gmail sync isn't available right now. Switch to the Forwarding tab to use your ReaderPod email address instead.")
                    return
                }
                do {
                    let callbackURL = try await oauthCoordinator.startOAuth(url: connectURL)
                    switch GmailOAuthCallbackParser.parse(callbackURL) {
                    case .token(let token):
                        if let payload = GmailOAuthCallbackParser.parseTokenPayload(callbackURL) {
                            IntegrationsService.storeGmailTokens(payload)
                            accountEmail = payload.accountEmail
                        } else {
                            IntegrationCredentialStore.save(token, for: .gmailAccessToken)
                            IntegrationsService.setGmailSessionExpired(false)
                        }
                        gmailHealth = .connected
                        if accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
                           let fetched = await IntegrationsService.shared.fetchGmailAccountEmail(accessToken: token) {
                            IntegrationCredentialStore.save(fetched, for: .gmailAccountEmail)
                            accountEmail = fetched
                        }
                        if store != nil {
                            isPushingManageGmail = true
                        }
                    case .error:
                        alertAction = .retryConnectGmail
                        alertTitle = String(localized: "Couldn't Connect Gmail")
                        alertMessage = String(localized: "Gmail authorization didn't complete. Please try again.")
                    case .missingToken:
                        alertAction = .retryConnectGmail
                        alertTitle = String(localized: "Couldn't Finish Sign-In")
                        alertMessage = String(localized: "Google sign-in didn't finish connecting your account. Please try again.")
                    }
                } catch let authError as ASWebAuthenticationSessionError where authError.code == .canceledLogin {
                    return
                } catch {
                    openURL(connectURL)
                }
            } catch {
                alertAction = .retryConnectGmail
                alertTitle = String(localized: "Couldn't Connect Gmail")
                alertMessage = String(localized: "We couldn't connect to Gmail right now. Please check your connection and try again.")
            }
        }
    }
}

// MARK: - Forwarding Setup Instructions Sheet (Gmail / Apple Mail / Outlook + Check Forwarded Issues)

private struct ForwardingInstructionsSheet: View {
    let forwardingAddress: String
    let store: ReaderPodAppStore?

    @Environment(\.dismiss) private var dismiss
    @State private var copiedAddress: Bool = false
    @State private var isCheckingForwarded: Bool = false
    @State private var checkStatusMessage: String?
    @State private var checkStatusIsNeutral: Bool = false
    @State private var checkErrorTitle: String = String(localized: "Couldn't Check Forwarded Issues")
    @State private var checkErrorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Your ReaderPod Email") {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        Text(forwardingAddress)
                            .font(DesignTokens.Typography.subheadline.monospaced())
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: DesignTokens.Spacing.sm)

                        Button {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = forwardingAddress
                            #endif
                            ClipboardLinkPromptModifier.markInternalCopyHandled()
                            copiedAddress = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2.0))
                                copiedAddress = false
                            }
                        } label: {
                            Image(systemName: copiedAddress ? "checkmark" : "doc.on.doc")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                                .foregroundStyle(copiedAddress ? DesignTokens.Colors.success : DesignTokens.Colors.accent)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Copy forwarding email")
                    }

                    ShareLink(item: forwardingAddress) {
                        Label("Share Forwarding Email", systemImage: "square.and.arrow.up")
                    }
                }

                Section {
                    Button {
                        checkForwardedInbox()
                    } label: {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            if isCheckingForwarded {
                                ProgressView()
                            } else {
                                Image(systemName: "tray.and.arrow.down")
                            }
                            Text(isCheckingForwarded ? "Checking Forwarded Issues..." : "Check for Forwarded Issues")
                        }
                    }
                    .buttonStyle(IntegrationPrimaryButtonStyle())
                    .disabled(isCheckingForwarded)
                    .accessibilityIdentifier("newsletters.forwarding.checkIssuesButton")
                    .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.xs, leading: 0, bottom: DesignTokens.Spacing.xs, trailing: 0))
                    .listRowBackground(Color.clear)

                    if let checkStatusMessage {
                        Label(
                            checkStatusMessage,
                            systemImage: checkStatusIsNeutral ? "info.circle" : "checkmark.circle.fill"
                        )
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(checkStatusIsNeutral ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.success)
                    }
                } footer: {
                    Text("Pull any newsletters already forwarded to your ReaderPod address directly into your Feeds.")
                }

                Section("Gmail (Desktop)") {
                    instructionStep(number: 1, text: "Open Gmail Settings → See all settings → Forwarding and POP/IMAP.")
                    instructionStep(number: 2, text: "Click Add a forwarding address and paste \(forwardingAddress).")
                    instructionStep(number: 3, text: "Open Filters and Blocked Addresses → Create a new filter matching your newsletter senders.")
                    instructionStep(number: 4, text: "Choose Forward it to your ReaderPod address and save the filter.")
                }

                Section("Apple Mail / iCloud Mail") {
                    instructionStep(number: 1, text: "Sign in at icloud.com/mail and open Settings → Rules.")
                    instructionStep(number: 2, text: "Click Add a Rule and match emails from your favorite newsletter senders.")
                    instructionStep(number: 3, text: "Set the action to Forward to \(forwardingAddress) and click Done.")
                }

                Section("Outlook") {
                    instructionStep(number: 1, text: "Open Outlook on the web → Settings → Mail → Rules.")
                    instructionStep(number: 2, text: "Select Add new rule and match incoming newsletters by sender or subject.")
                    instructionStep(number: 3, text: "Under Add an action, pick Forward to and enter \(forwardingAddress).")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Forwarding Instructions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .alert(
                checkErrorTitle,
                isPresented: Binding(
                    get: { checkErrorMessage != nil },
                    set: { if !$0 { checkErrorMessage = nil } }
                )
            ) {
                Button("Try Again") {
                    checkErrorMessage = nil
                    checkForwardedInbox()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(checkErrorMessage ?? "")
            }
        }
    }

    private func instructionStep(number: Int, text: LocalizedStringKey) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
            Text(verbatim: "\(number)")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 22, height: 22)
                .background(Color(.tertiarySystemFill), in: Circle())
                .accessibilityHidden(true)

            Text(text)
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 2)
    }

    private func checkForwardedInbox() {
        isCheckingForwarded = true
        checkStatusMessage = nil
        checkStatusIsNeutral = false
        Task { @MainActor in
            defer { isCheckingForwarded = false }
            do {
                let forwarded = try await IntegrationsService.shared.fetchForwardedNewsletters(
                    forwardingAddress: forwardingAddress
                )
                if forwarded.isEmpty {
                    checkStatusIsNeutral = true
                    checkStatusMessage = String(localized: "No new forwarded issues yet. Forward a newsletter and check again.")
                } else if let targetStore = store ?? ReaderPodAppStore.current {
                    let added = targetStore.ingestGmailNewsletters(forwarded)
                    if added > 0 {
                        checkStatusIsNeutral = false
                        checkStatusMessage = String(localized: "Added \(added) new forwarded issues to your Feeds.")
                    } else {
                        checkStatusIsNeutral = true
                        checkStatusMessage = String(localized: "Checked \(forwarded.count) forwarded issues — already in your Feeds.")
                    }
                } else {
                    checkStatusIsNeutral = false
                    checkStatusMessage = String(localized: "Found \(forwarded.count) forwarded issues.")
                }
            } catch IntegrationsError.readerPodSignInRequired(let detail) {
                checkErrorTitle = String(localized: "Sign In Required")
                checkErrorMessage = detail
            } catch IntegrationsError.serverError(let statusCode, _) where statusCode == 403 {
                checkErrorTitle = String(localized: "Forwarding Address Inactive")
                checkErrorMessage = String(localized: "This forwarding address isn't active for your signed-in account. Return to Forward Newsletters to refresh or rotate your address.")
            } catch {
                checkErrorTitle = String(localized: "Couldn't Check Forwarded Issues")
                checkErrorMessage = String(localized: "We couldn't reach your forwarding inbox right now. Please try again in a moment.")
            }
        }
    }
}

struct GmailBrandIcon: View {
    let size: CGFloat

    var body: some View {
        Image("BrandGmail")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

// MARK: - Manage Gmail Sync Sheet (Feature-Flag Gated)

struct ManageGmailSyncView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var isShowingForwardingSetup: Bool = false

    var body: some View {
        if isShowingForwardingSetup && !LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled) {
            ForwardNewslettersView(store: store)
        } else {
            NavigationStack {
                Group {
                    if LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled) {
                        GmailConnectionDetailView(
                            store: store,
                            forwardingAddress: store.hasPlusAccess
                                ? (IntegrationsService.normalizedAuthoritativeForwardingAddress(
                                    store.newsletterForwardingAddress
                                ) ?? "")
                                : ""
                        )
                    } else {
                        ContentUnavailableView {
                            Label("Gmail Sync Unavailable", systemImage: "envelope.badge")
                        } description: {
                            Text("Forward newsletters directly to your personal @mail.getreaderpod.app address instead.")
                        } actions: {
                            Button("Set Up Email Forwarding") {
                                isShowingForwardingSetup = true
                            }
                            .buttonStyle(IntegrationPrimaryButtonStyle())
                            .accessibilityIdentifier("newsletters.gmail.switchToForwardingButton")
                        }
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(DesignTokens.Typography.body.weight(.semibold))
                        }
                        .accessibilityLabel("Close")
                    }
                }
            }
        }
    }
}

// MARK: - Forward Newsletters Sheet (Authoritative Server Alias + Feature-Flagged Gmail)

struct ForwardNewslettersView: View {
    let forwardingAddress: String
    var store: ReaderPodAppStore?

    init(
        forwardingAddress: String = "",
        store: ReaderPodAppStore? = nil
    ) {
        self.forwardingAddress = forwardingAddress
        self.store = store
    }

    var body: some View {
        SyncNewslettersView(
            forwardingAddress: forwardingAddress,
            store: store,
            initialTab: .forwarding
        )
    }
}

#Preview {
    NavigationStack {
        InboxListView(store: ReaderPodAppStore.previewStore())
    }
}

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

// MARK: - Unified Matter [ Gmail | Forwarding ] Newsletter Setup Sheet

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
        UnifiedNewsletterSetupSheet(
            store: store ?? ReaderPodAppStore.current,
            forwardingAddress: explicitForwardingAddress
                ?? store?.newsletterForwardingAddress
                ?? ReaderPodAppStore.current?.newsletterForwardingAddress
                ?? ReaderPodAppStore.loadOrCreateForwardingAddress(),
            initialTab: initialTab
        )
    }
}

private struct UnifiedNewsletterSetupSheet: View {
    let store: ReaderPodAppStore?
    let forwardingAddress: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    private enum NewsletterAlertAction {
        case none
        case switchToForwarding
        case retryConnectGmail
    }

    @State private var activeTab: NewsletterSetupTab
    @State private var oauthCoordinator = GmailOAuthSessionCoordinator()
    @State private var gmailHealth: GmailConnectionHealth = IntegrationsService.gmailConnectionHealth
    @State private var accountEmail: String? = IntegrationCredentialStore.load(.gmailAccountEmail)
    @State private var isConnecting: Bool = false
    @State private var isPushingManageGmail: Bool = false
    @State private var copiedAddress: Bool = false
    @State private var isShowingInstructions: Bool = false
    @State private var alertAction: NewsletterAlertAction = .none
    @State private var alertTitle: String = ""
    @State private var alertMessage: String?

    init(
        store: ReaderPodAppStore?,
        forwardingAddress: String,
        initialTab: NewsletterSetupTab
    ) {
        self.store = store
        self.forwardingAddress = forwardingAddress
        self._activeTab = State(initialValue: initialTab)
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
                            if activeTab == .gmail {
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
                    .animation(.smooth(duration: 0.24), value: activeTab)
                }
            }
            .background(DesignTokens.Colors.groupedSurface.ignoresSafeArea())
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

                ToolbarItem(placement: .principal) {
                    Picker("Newsletter setup mode", selection: $activeTab) {
                        Text("Gmail").tag(NewsletterSetupTab.gmail)
                        Text("Forwarding").tag(NewsletterSetupTab.forwarding)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                    .accessibilityIdentifier("newsletters.setup.modePicker")
                }
            }
            .navigationDestination(isPresented: $isPushingManageGmail) {
                if let store {
                    GmailConnectionDetailView(
                        store: store,
                        forwardingAddress: forwardingAddress
                    )
                }
            }
        }
        .onAppear {
            refreshGmailConnectionState()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            refreshGmailConnectionState()
        }
        .sheet(isPresented: $isShowingInstructions) {
            ForwardingInstructionsSheet(
                forwardingAddress: forwardingAddress,
                store: store
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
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
                    if activeTab == .gmail {
                        brandMosaicTile(assetName: "BrandGmail", size: 106, cornerRadius: 24)
                            .transition(.opacity.combined(with: .scale(scale: 0.90)))
                    } else {
                        brandMosaicTile(assetName: "BrandAppIcon", size: 106, cornerRadius: 24)
                            .transition(.opacity.combined(with: .scale(scale: 0.90)))
                    }
                }
                .frame(width: 106, height: 106)
                .animation(.spring(duration: 0.34, bounce: 0.16), value: activeTab)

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

    // MARK: - Gmail Tab Content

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

            Button {
                switch gmailHealth {
                case .connected:
                    if store != nil {
                        isPushingManageGmail = true
                    } else {
                        connectGmail()
                    }
                case .sessionExpired, .disconnected:
                    connectGmail()
                }
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if isConnecting {
                        ProgressView()
                            .tint(DesignTokens.Colors.systemBackground)
                    }
                    Text(gmailButtonTitle)
                        .font(DesignTokens.Typography.cardTitle)
                }
                .foregroundStyle(DesignTokens.Colors.systemBackground)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(DesignTokens.Colors.textPrimary, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isConnecting)
            .accessibilityIdentifier("newsletters.gmail.primaryButton")
        }
    }

    private var gmailSubtitle: String {
        switch gmailHealth {
        case .connected:
            if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return "Connected as \(email). Choose which senders arrive in your Inbox."
            }
            return "Gmail is connected. Choose which senders arrive in your Inbox."
        case .sessionExpired:
            if let email = accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return "Reconnect \(email) to continue syncing your newsletters into your Inbox."
            }
            return "Reconnect Gmail to continue syncing your newsletters into your Inbox."
        case .disconnected:
            return "Connect Gmail securely, and new posts arrive in your Inbox."
        }
    }

    private var gmailButtonTitle: String {
        if isConnecting {
            return gmailHealth == .sessionExpired ? "Reconnecting Gmail..." : "Connecting Gmail..."
        }
        switch gmailHealth {
        case .connected: return "Manage Gmail Sync"
        case .sessionExpired: return "Reconnect Gmail"
        case .disconnected: return "Connect Gmail"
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

                Text("Set up forwarding rules in about five minutes. New posts arrive in your Inbox.")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, DesignTokens.Spacing.xs)
            }

            // Adaptive Forwarding Email Card with Inline Copy & Share
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(copiedAddress ? "Copied to clipboard" : "Your ReaderPod email:")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(copiedAddress ? DesignTokens.Colors.success : DesignTokens.Colors.textSecondary)

                    Text(forwardingAddress)
                        .font(DesignTokens.Typography.subheadlineMedium)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.leading, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)

                Spacer(minLength: DesignTokens.Spacing.sm)

                Button {
                    copyForwardingAddress()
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

                ShareLink(item: forwardingAddress) {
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

            Button {
                isShowingInstructions = true
            } label: {
                Text("View Instructions")
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.systemBackground)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 52)
                    .background(DesignTokens.Colors.textPrimary, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("newsletters.forwarding.instructionsButton")
        }
    }

    // MARK: - Actions

    private func copyForwardingAddress() {
        UIPasteboard.general.string = forwardingAddress
        ClipboardLinkPromptModifier.markInternalCopyHandled()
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

    private func refreshGmailConnectionState() {
        let health = IntegrationsService.gmailConnectionHealth
        gmailHealth = health
        if health != .disconnected {
            accountEmail = IntegrationCredentialStore.load(.gmailAccountEmail)
            if health == .connected,
               accountEmail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
               let token = IntegrationCredentialStore.load(.gmailAccessToken) {
                Task { @MainActor in
                    if let fetched = await IntegrationsService.shared.fetchGmailAccountEmail(accessToken: token) {
                        IntegrationCredentialStore.save(fetched, for: .gmailAccountEmail)
                        accountEmail = fetched
                    }
                }
            }
        } else {
            accountEmail = nil
        }
    }

    private func connectGmail() {
        isConnecting = true
        Task { @MainActor in
            defer { isConnecting = false }
            do {
                guard let connectURL = try await IntegrationsService.shared.fetchGmailConnectURL() else {
                    alertAction = .switchToForwarding
                    alertTitle = "Gmail Sync Unavailable"
                    alertMessage = "Gmail sync isn't available right now. Switch to the Forwarding tab to use your ReaderPod email address instead."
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
                        alertTitle = "Couldn't Connect Gmail"
                        alertMessage = "Gmail authorization didn't complete. Please try again."
                    case .missingToken:
                        alertAction = .retryConnectGmail
                        alertTitle = "Couldn't Finish Sign-In"
                        alertMessage = "Google sign-in didn't finish connecting your account. Please try again."
                    }
                } catch let authError as ASWebAuthenticationSessionError where authError.code == .canceledLogin {
                    return
                } catch {
                    openURL(connectURL)
                }
            } catch {
                alertAction = .retryConnectGmail
                alertTitle = "Couldn't Connect Gmail"
                alertMessage = "We couldn't connect to Gmail right now. Please check your connection and try again."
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
                            UIPasteboard.general.string = forwardingAddress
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
                    Text("Pull any newsletters already forwarded to your ReaderPod address directly into your Inbox.")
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
                "Couldn't Check Forwarded Issues",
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

    private func instructionStep(number: Int, text: String) -> some View {
        HStack(alignment: .top, spacing: DesignTokens.Spacing.md) {
            Text("\(number)")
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
                    checkStatusMessage = "No new forwarded issues yet. Forward a newsletter and check again."
                } else if let targetStore = store ?? ReaderPodAppStore.current {
                    let added = targetStore.ingestGmailNewsletters(forwarded)
                    if added > 0 {
                        let noun = added == 1 ? "issue" : "issues"
                        checkStatusIsNeutral = false
                        checkStatusMessage = "Added \(added) new forwarded \(noun) to your Inbox."
                    } else {
                        let noun = forwarded.count == 1 ? "issue" : "issues"
                        checkStatusIsNeutral = true
                        checkStatusMessage = "Checked \(forwarded.count) forwarded \(noun) — already in your Inbox."
                    }
                } else {
                    let noun = forwarded.count == 1 ? "issue" : "issues"
                    checkStatusIsNeutral = false
                    checkStatusMessage = "Found \(forwarded.count) forwarded \(noun)."
                }
            } catch {
                checkErrorMessage = "We couldn't reach your forwarding inbox right now. Please try again in a moment."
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

// MARK: - Manage Gmail Sync Sheet (Unified with Profile GmailConnectionDetailView)

struct ManageGmailSyncView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GmailConnectionDetailView(
                store: store,
                forwardingAddress: store.newsletterForwardingAddress
            )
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

// MARK: - Forward Newsletters Sheet (Unified Matter [ Gmail | Forwarding ] Experience)

struct ForwardNewslettersView: View {
    let forwardingAddress: String
    var store: ReaderPodAppStore? = nil

    var body: some View {
        SyncNewslettersView(
            forwardingAddress: forwardingAddress,
            store: store,
            initialTab: .forwarding
        )
    }
}

// MARK: - Gmail Sync Complete Banner (Figma 32:4221)

struct GmailSyncCompleteBanner: View {
    let newsletterCount: Int
    let onManage: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text("Newsletters synced")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Gmail sync banner")
            }

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(red: 0.87, green: 0.27, blue: 0.34))
                        .frame(width: 40, height: 40)

                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Text("\(newsletterCount) \(newsletterCount == 1 ? "newsletter" : "newsletters")")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer()

                Button(action: onManage) {
                    Text("Manage")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(Color.primary, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(
            colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.05), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 10, y: 3)
    }
}

#Preview {
    NavigationStack {
        InboxListView(store: ReaderPodAppStore.previewStore())
    }
}

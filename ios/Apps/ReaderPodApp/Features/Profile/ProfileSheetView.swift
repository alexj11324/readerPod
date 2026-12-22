import ClerkKit
import ReaderPodCore
import ReaderPodShaders
import RevenueCat
import StoreKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Profile and related screens in Figma:
/// - 06A Profile & Account (`34:1569`–`34:2561`)
/// - 06B Subscription Status (`33:1848`)
/// - 06C Connections, Import a library & API and CLI (`33:422`–`33:1163`)
/// - 06D Dark Mode, Interface Color & App Icon (`34:396`–`34:1375`)
/// - 06E Customize, Notifications Overview & Writer Notifications (`33:1971`–`33:2682`)
/// - 13 Language & Audio Settings
public struct ProfileSheetView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.requestReview) private var requestReview
    @Environment(\.colorScheme) private var colorScheme

    private enum ProfileNestedSheet: Identifiable, Equatable {
        case feedback
        case paywall(ProPaywallView.PaywallTier)
        case signIn
        case reauthenticate

        var id: String {
            switch self {
            case .feedback: return "feedback"
            case .paywall(let tier): return "paywall-\(tier.rawValue)"
            case .signIn: return "signIn"
            case .reauthenticate: return "reauthenticate"
            }
        }
    }

    @AppStorage("readerpod.account.email") private var userEmail: String = ""
    @State private var activeNestedSheet: ProfileNestedSheet? = nil
    @State private var isAnalyticsEnabled: Bool = LiveServicesManager.isTelemetryEnabled
    @State private var isConfirmingSignOut: Bool = false
    @State private var isSigningOut: Bool = false

    private var isSignedIn: Bool { store.isAuthenticated && LiveServicesManager.isSignedIn }

    private var defaultPaywallTier: ProPaywallView.PaywallTier {
        store.paidSubscriptionTier == .plus ? .pro : (store.paywallPreferredTier == .plus ? .plus : .pro)
    }

    public init(store: ReaderPodAppStore) { self.store = store }

    private var displayedEmail: String {
        guard store.isAuthenticated && LiveServicesManager.isSignedIn else { return String(localized: "Not signed in") }
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !liveEmail.isEmpty {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? String(localized: "Signed in") : stored
    }

    private var todayReadMinutes: Int {
        let calendar = Calendar.current
        let total = store.items.reduce(0.0) { partial, item in
            guard item.progressRatio > 0,
                  let readDate = store.lastReadDate(for: item),
                  calendar.isDateInToday(readDate) else { return partial }
            return partial + Double(item.estimatedMinutes) * item.progressRatio
        }
        return Int(total.rounded())
    }

    private var thisWeekReadMinutes: Int {
        let weekAgo = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let total = store.items.reduce(0.0) { partial, item in
            guard item.progressRatio > 0,
                  let readDate = store.lastReadDate(for: item),
                  readDate >= weekAgo else { return partial }
            return partial + Double(item.estimatedMinutes) * item.progressRatio
        }
        return max(todayReadMinutes, Int(total.rounded()))
    }

    private var subscriptionSubtitle: String {
        if let verified = store.subscriptionVerification, verified.tier.isPaid {
            return verified.tier.displayName
        }
        if store.isReverseTrialActive {
            return String(localized: "Trial · \(store.trialDaysRemaining)d left")
        }
        if store.isConfirmedFree { return String(localized: "Free") }
        return store.isSubscriptionStatusUnavailable
            ? String(localized: "Status unavailable")
            : String(localized: "Checking subscription…")
    }

    public var body: some View {
        NavigationStack {
            List {
                // Compact editorial Plus / Pro banner (hidden when Pro is active)
                if store.paidSubscriptionTier != .pro {
                    Section {
                        proMembershipCard
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(proBannerBackground)
                    }
                }

                // Unified Reading Activity card (hidden when both are 0 min so settings stay above the fold)
                if todayReadMinutes > 0 || thisWeekReadMinutes > 0 {
                    Section {
                        ReadingActivityCard(
                            todayMinutes: todayReadMinutes,
                            thisWeekMinutes: thisWeekReadMinutes
                        )
                        .listRowInsets(EdgeInsets())
                    }
                }

                // Section 1: Account & Subscription
                Section {
                    NavigationLink {
                        AccountSettingsView(store: store, userEmail: $userEmail) { dismiss() }
                    } label: {
                        ProfileSettingsRow(icon: "person.circle", title: "Account", subtitle: displayedEmail)
                    }

                    NavigationLink {
                        SubscriptionStatusView(store: store) { activeNestedSheet = .paywall(defaultPaywallTier) }
                    } label: {
                        ProfileSettingsRow(
                            icon: "creditcard",
                            title: "Subscription",
                            subtitle: subscriptionSubtitle
                        )
                    }
                }

                // Section 2: Preferences
                Section {
                    NavigationLink { AppAppearanceSettingsView(store: store) } label: {
                        ProfileSettingsRow(icon: "circle.lefthalf.filled", title: "Appearance")
                    }
                    NavigationLink {
                        LanguageAudioSettingsView(store: store) { tier in
                            activeNestedSheet = .paywall(tier)
                        }
                    } label: {
                        ProfileSettingsRow(icon: "globe", title: "Language & Audio")
                    }
                    NavigationLink {
                        FolioMemorySettingsView(store: store)
                    } label: {
                        ProfileSettingsRow(icon: "brain.head.profile", title: "Folio Memory")
                    }
                    NavigationLink {
                        DiscoverPreferencesView(store: store)
                    } label: {
                        ProfileSettingsRow(icon: "safari", title: "Discover")
                    }
                    NavigationLink { NotificationsOverviewView(store: store) } label: {
                        ProfileSettingsRow(icon: "bell", title: "Notifications")
                    }
                    NavigationLink { CustomizeSettingsView(store: store) } label: {
                        ProfileSettingsRow(icon: "slider.horizontal.3", title: "General")
                    }
                }

                // Section 3: Connections (or Imports & Connections when external import is enabled)
                Section {
                    NavigationLink { ConnectionsSettingsView(store: store) } label: {
                        ProfileSettingsRow(
                            icon: "powerplug",
                            title: LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled)
                                ? "Imports & Connections"
                                : "Connections"
                        )
                    }
                }

                // Section 4: Privacy
                Section {
                    Toggle(
                        isOn: Binding(
                            get: { isAnalyticsEnabled },
                            set: { newValue in
                                isAnalyticsEnabled = newValue
                                LiveServicesManager.setTelemetryEnabled(newValue)
                            }
                        )
                    ) {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            Image(systemName: "hand.raised")
                                .font(.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .frame(width: 24, alignment: .center)
                                .accessibilityHidden(true)

                            Text("Share Usage Analytics")
                                .font(DesignTokens.Typography.body)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                        }
                    }
                    .accessibilityIdentifier("settings.privacy.analytics")
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("Share product usage analytics and crash diagnostics to help improve ReaderPod. Your saved articles, highlights, and notes are never included.")
                }

                // Section 5: Support & Share
                Section {
                    Button { activeNestedSheet = .feedback } label: {
                        ProfileSettingsRow(icon: "text.bubble", title: "Help & Feedback")
                    }
                    Button {
                        if let writeReviewURL = InAppReviewPolicyEngine.writeReviewURL(
                            appStoreID: LiveServicesManager.appStoreID
                        ) {
                            LiveServicesManager.track(
                                "settings_write_review_tapped",
                                properties: ["mode": "app_store_url"]
                            )
                            openURL(writeReviewURL)
                        } else {
                            LiveServicesManager.track(
                                "settings_write_review_tapped",
                                properties: ["mode": "storekit_fallback"]
                            )
                            requestReview()
                        }
                    } label: {
                        ProfileSettingsRow(icon: "star", title: "Rate ReaderPod")
                    }
                    if let shareURL = URL(string: "https://getreaderpod.app") {
                        ShareLink(
                            item: shareURL,
                            message: Text("Check out ReaderPod for reading and listening to articles.")
                        ) {
                            ProfileSettingsRow(icon: "square.and.arrow.up", title: "Share ReaderPod")
                        }
                    }
                } footer: {
                    if !isSignedIn {
                        settingsLegalFooter
                    }
                }

                // Section 6: Sign Out (standard iOS Settings bottom placement)
                if isSignedIn {
                    Section {
                        Button(role: .destructive) {
                            isConfirmingSignOut = true
                        } label: {
                            SettingsActionRow(
                                icon: "rectangle.portrait.and.arrow.right",
                                title: isSigningOut ? "Signing Out…" : "Sign Out",
                                isLoading: isSigningOut,
                                isDestructive: true
                            )
                        }
                        .disabled(isSigningOut)
                        .accessibilityIdentifier("settings.signOut")
                    } footer: {
                        settingsLegalFooter
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSigningOut)
            .alert("Sign Out?", isPresented: $isConfirmingSignOut) {
                Button("Sign Out", role: .destructive) {
                    guard !isSigningOut else { return }
                    isSigningOut = true
                    Task { @MainActor in
                        defer { isSigningOut = false }
                        await store.signOut()
                        dismiss()
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("You can sign back in anytime to access your library and highlights.")
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("Close")
                }
            }
            .onAppear {
                store.reconcileAuthenticationState()
                isAnalyticsEnabled = LiveServicesManager.isTelemetryEnabled
                if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !liveEmail.isEmpty, userEmail != liveEmail {
                    userEmail = liveEmail
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.presentSignIn"))) { note in
                let reauth = (note.userInfo?["reauthenticate"] as? Bool) ?? false
                activeNestedSheet = reauth ? .reauthenticate : .signIn
            }
        }
        .sheet(item: $activeNestedSheet) { sheet in
            switch sheet {
            case .feedback:
                SendFeedbackSheet()
            case .paywall(let tier):
                ProPaywallView(
                    currentPaidTier: store.paidSubscriptionTier,
                    initialTier: tier,
                    onActivateTier: { activatedTier in
                        store.applyPaidSubscriptionTier(activatedTier)
                        activeNestedSheet = nil
                    },
                    onDismiss: { activeNestedSheet = nil }
                )
            case .signIn, .reauthenticate:
                SignInSheet(store: store, reauthenticate: sheet == .reauthenticate) {
                    activeNestedSheet = nil
                    if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !liveEmail.isEmpty { userEmail = liveEmail }
                }
            }
        }
    }

    private var settingsLegalFooter: some View {
        VStack(alignment: .center, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.md) {
                if let privacyURL = URL(string: "https://getreaderpod.app/privacy") {
                    Link("Privacy Policy", destination: privacyURL)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                Text(verbatim: "·")
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                if let termsURL = URL(string: "https://getreaderpod.app/terms") {
                    Link("Terms of Service", destination: termsURL)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .font(DesignTokens.Typography.footnote)

            Text(verbatim: appVersionLabel)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, DesignTokens.Spacing.md)
    }

    private var appVersionLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "ReaderPod \(version) (\(build))"
    }

    private var proBannerBackground: some View {
        LinearGradient(
            colors: [
                DesignTokens.Colors.obsidianSurface,
                DesignTokens.Colors.obsidianCanvas
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .overlay(
            LinearGradient(
                colors: [
                    DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.24 : 0.18),
                    Color.clear
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
    }

    private var proMembershipCard: some View {
        let showUpgrade = store.canCheckOutSubscription && !store.isReverseTrialActive
        return HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text(
                    showUpgrade && store.paidSubscriptionTier == .plus
                        ? String(localized: "Upgrade to Pro")
                        : (store.isReverseTrialActive ? String(localized: "ReaderPod Trial") : String(localized: "ReaderPod Plus & Pro"))
                )
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(.white)

                Text(
                    showUpgrade && store.paidSubscriptionTier == .plus
                        ? String(localized: "Unlock access to frontier TTS models")
                        : (
                            store.isReverseTrialActive
                                ? String(localized: "\(store.trialDaysRemaining) days left · Ends automatically with no charge")
                                : (showUpgrade
                                    ? String(localized: "Discover, newsletters, unlimited TTS, frontier voices & translation")
                                    : String(localized: "Compare plans or restore an existing subscription"))
                        )
                )
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            Button {
                activeNestedSheet = .paywall(defaultPaywallTier)
            } label: {
                Text(showUpgrade ? String(localized: "Upgrade") : String(localized: "View Plans"))
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.obsidianCanvas)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .frame(minHeight: 36)
                    .background(Color.white, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showUpgrade ? String(localized: "Upgrade to Pro") : String(localized: "View Plans"))
            .accessibilityIdentifier("profile.subscription.plans")
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Shared Profile Primitives

struct ReadingActivityCard: View {
    let todayMinutes: Int
    let thisWeekMinutes: Int

    var body: some View {
        HStack(spacing: 0) {
            statColumn(
                icon: "clock",
                title: String(localized: "Today"),
                minutes: todayMinutes
            )

            Divider()
                .padding(.vertical, DesignTokens.Spacing.xs)

            statColumn(
                icon: "calendar",
                title: String(localized: "This Week"),
                minutes: thisWeekMinutes
            )
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity)
    }

    private func statColumn(icon: String, title: String, minutes: Int) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: icon)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Text(title)
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }

            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
                Text(minutes, format: .number)
                    .font(.title.weight(.semibold).monospacedDigit())
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .contentTransition(.numericText())
                Text("min")
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "\(title), \(minutes) minutes"))
    }
}

struct ProfileSettingsRow: View {
    let icon: String
    let title: LocalizedStringKey
    var subtitle: String? = nil

    var body: some View {
        SettingsActionRow(icon: icon, title: title, subtitle: subtitle)
    }
}

struct SettingsActionRow: View {
    let icon: String
    let title: LocalizedStringKey
    var subtitle: String? = nil
    var trailingSystemImage: String? = nil
    var isLoading: Bool = false
    var isDestructive: Bool = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Group {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: icon)
                        .font(.body)
                        .foregroundStyle(
                            isDestructive
                                ? DesignTokens.Colors.destructive
                                : DesignTokens.Colors.textPrimary
                        )
                }
            }
            .frame(width: 24, alignment: .center)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(
                        isDestructive
                            ? DesignTokens.Colors.destructive
                            : DesignTokens.Colors.textPrimary
                    )

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            if let trailingSystemImage {
                Image(systemName: trailingSystemImage)
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

// MARK: - 06A · Account Settings (`34:2050`–`34:2561`)

struct AccountSettingsView: View {
    private enum AccountRetryTarget: Equatable { case requestEmailChange(String), verifyEmail, deleteAccount }
    private enum AccountInfoAlert: Identifiable {
        case invalidEmail
        case actionError(AccountErrorPresentation, retryTarget: AccountRetryTarget)
        case message(title: String, message: String)
        var id: String {
            switch self {
            case .invalidEmail: "invalidEmail"
            case .actionError(let p, _): "err-\(p.title)-\(p.message)"
            case .message(let title, let message): "msg-\(title)-\(message)"
            }
        }
        var title: String {
            switch self {
            case .invalidEmail: String(localized: "Invalid Email Address")
            case .actionError(let p, _): p.title
            case .message(let title, _): title
            }
        }
        var message: String {
            switch self {
            case .invalidEmail: String(localized: "Enter a valid email address.")
            case .actionError(let p, _): p.message
            case .message(_, let message): message
            }
        }
    }

    private var deleteAccountAlertMessage: String {
        if isSignedInWithApple {
            return String(localized: "This permanently deletes your ReaderPod account, synced library, highlights, notes, API tokens, and local data. Deleting your account does not cancel an active App Store subscription. You can also revoke Sign in with Apple in iOS Settings › Apple Account. This action cannot be undone.")
        }
        return String(localized: "This permanently deletes your ReaderPod account, synced library, highlights, notes, API tokens, and local data. Deleting your account does not cancel an active App Store subscription. This action cannot be undone.")
    }

    private enum AuthProvider {
        case apple
        case google
        case email
    }

    @Bindable var store: ReaderPodAppStore
    @Binding var userEmail: String
    let onAccountClosed: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    @State private var isPresentingChangeEmailAlert: Bool = false
    @State private var pendingEmailInput: String = ""
    @State private var isPresentingVerifyEmailAlert: Bool = false
    @State private var pendingEmailAddress: EmailAddress? = nil
    @State private var pendingEmailTarget: String = ""
    @State private var emailVerificationCode: String = ""
    @State private var isSendingEmailCode: Bool = false
    @State private var isVerifyingEmailCode: Bool = false
    @State private var isDeletingAccount: Bool = false
    @State private var isPresentingExportSheet: Bool = false
    @State private var activeInfoAlert: AccountInfoAlert? = nil
    @State private var isConfirmingDeleteAccount: Bool = false

    private var isPresentingInfoAlert: Binding<Bool> {
        Binding(get: { activeInfoAlert != nil }, set: { if !$0 { activeInfoAlert = nil } })
    }

    private var isSignedIn: Bool { store.isAuthenticated && LiveServicesManager.isSignedIn }
    private var isDataExportEnabled: Bool { LiveServicesManager.isFeatureEnabled(.dataExportEnabled) }
    private var isSignedInWithApple: Bool { authProvider == .apple }

    private var deleteAccountFooterText: String {
        if isSignedInWithApple {
            return String(localized: "Permanently deletes your ReaderPod account, synced library, highlights, notes, API tokens, and local data. Deleting your account does not cancel an active App Store subscription. To revoke Sign in with Apple access, remove ReaderPod in iOS Settings › Apple Account › Sign in with Apple.")
        }
        return String(localized: "Permanently deletes your ReaderPod account, synced library, highlights, notes, API tokens, and local data. Deleting your account does not cancel an active App Store subscription.")
    }

    private var displayedEmail: String {
        guard isSignedIn else { return String(localized: "Not signed in") }
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !liveEmail.isEmpty {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? String(localized: "Signed in") : stored
    }

    private var authProvider: AuthProvider? {
        guard isSignedIn else { return nil }
        guard LiveServicesManager.currentUserID != nil, let user = Clerk.shared.user else {
            return nil
        }
        let accounts = user.verifiedExternalAccounts.isEmpty
            ? user.externalAccounts
            : user.verifiedExternalAccounts
        let providers = accounts.map { $0.provider.lowercased() }
        if providers.contains(where: { $0.contains("apple") }) {
            return .apple
        }
        if providers.contains(where: { $0.contains("google") }) {
            return .google
        }
        if user.primaryEmailAddress != nil || !user.emailAddresses.isEmpty {
            return .email
        }
        return nil
    }

    private var authProviderCaption: String? {
        switch authProvider {
        case .apple: return String(localized: "Signed in with Apple")
        case .google: return String(localized: "Signed in with Google")
        case .email: return String(localized: "Signed in with Email")
        case nil: return nil
        }
    }

    private var monogramInitials: String? {
        guard isSignedIn else { return nil }
        let localPart = displayedEmail.split(separator: "@").first.map(String.init) ?? displayedEmail
        let tokens = localPart
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        if tokens.count >= 2,
           let first = tokens[0].first,
           let second = tokens[1].first
        {
            return "\(first)\(second)".uppercased()
        }
        if let first = localPart.first(where: { $0.isLetter || $0.isNumber }) {
            return String(first).uppercased()
        }
        return nil
    }

    var body: some View {
        List {
            Section {
                identityHeader
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            }

            if isSignedIn || isDataExportEnabled {
                Section {
                    if isSignedIn {
                        Button {
                            pendingEmailInput = ""
                            isPresentingChangeEmailAlert = true
                        } label: {
                            SettingsActionRow(
                                icon: "envelope",
                                title: isSendingEmailCode
                                    ? "Sending Verification Code…"
                                    : (isVerifyingEmailCode ? "Verifying Email…" : "Change Email"),
                                isLoading: isSendingEmailCode || isVerifyingEmailCode
                            )
                        }
                        .disabled(isSendingEmailCode || isVerifyingEmailCode)
                    }

                    if isDataExportEnabled {
                        Button {
                            isPresentingExportSheet = true
                        } label: {
                            SettingsActionRow(
                                icon: "square.and.arrow.up",
                                title: "Export Data"
                            )
                        }
                    }
                } footer: {
                    if isDataExportEnabled {
                        Text("Download a copy of your saved articles, highlights, notes, and followed feeds.")
                    }
                }
            }

            if isSignedIn {
                Section {
                    Button(role: .destructive) {
                        isConfirmingDeleteAccount = true
                    } label: {
                        SettingsActionRow(
                            icon: "trash",
                            title: isDeletingAccount ? "Deleting Account…" : "Delete Account",
                            isLoading: isDeletingAccount,
                            isDestructive: true
                        )
                    }
                    .disabled(isDeletingAccount)
                } footer: {
                    Text(deleteAccountFooterText)
                }
            } else {
                Section {
                    Button {
                        NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil)
                    } label: {
                        SettingsActionRow(icon: "person.crop.circle.badge.plus", title: "Sign In")
                    }
                } footer: {
                    Text("Sign in to sync your library and highlights across devices.")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(isDeletingAccount || isSendingEmailCode || isVerifyingEmailCode)
        .sheet(isPresented: $isPresentingExportSheet) {
            PersonalDataExportSheet(store: store)
        }
        .background(
            Color.clear.alert("Delete Account?", isPresented: $isConfirmingDeleteAccount) {
                Button("Delete Account", role: .destructive) {
                    deleteAccount()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(deleteAccountAlertMessage)
            }
        )
        .alert(
            activeInfoAlert?.title ?? "",
            isPresented: isPresentingInfoAlert,
            presenting: activeInfoAlert
        ) { alert in
            switch alert {
            case .invalidEmail:
                Button("Edit Email") { reopenChangeEmailAlert() }
                Button("Cancel", role: .cancel) {}
            case .actionError(let presentation, let target):
                switch presentation.recovery {
                case .signInAgain:
                    Button("Sign In Again") {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(300))
                            NotificationCenter.default.post(name: Notification.Name("app.readerpod.presentSignIn"), object: nil, userInfo: ["reauthenticate": true])
                        }
                    }
                case .editEmail:
                    Button("Edit Email") { reopenChangeEmailAlert() }
                case .resendCode:
                    Button("Send New Code") {
                        if !pendingEmailTarget.isEmpty { requestEmailChange(to: pendingEmailTarget) }
                    }
                case .retry:
                    Button("Retry") { retryAccountMutation(target) }
                }
                Button("Cancel", role: .cancel) {}
            case .message:
                Button("OK", role: .cancel) {}
            }
        } message: { Text($0.message) }
        .background(
            Color.clear.alert("Change Email", isPresented: $isPresentingChangeEmailAlert) {
                TextField("name@example.com", text: $pendingEmailInput)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Send Code") {
                    let trimmed = pendingEmailInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isValidEmailAddress(trimmed) else {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            activeInfoAlert = .invalidEmail
                        }
                        return
                    }
                    requestEmailChange(to: trimmed)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("We'll send a verification code to confirm your new email address.")
            }
        )
        .background(
            Color.clear.alert("Verify New Email", isPresented: $isPresentingVerifyEmailAlert) {
                TextField("6-digit code", text: $emailVerificationCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                Button("Verify") {
                    verifyPendingEmailChange()
                }
                .disabled(isVerifyingEmailCode)
                Button("Cancel", role: .cancel) {
                    emailVerificationCode = ""
                }
            } message: {
                Text("Enter the verification code sent to \(pendingEmailTarget).")
            }
        )
    }

    private var identityHeader: some View {
        let borderWidth = contrast == .increased
            ? DesignTokens.Border.highContrast
            : DesignTokens.Border.hairline

        return VStack(spacing: DesignTokens.Spacing.sm) {
            ZStack {
                Circle()
                    .fill(Color(.tertiarySystemFill))
                Circle()
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: contrast),
                        lineWidth: borderWidth
                    )
                if let initials = monogramInitials {
                    Text(verbatim: initials)
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                } else {
                    Image(systemName: "person")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
            }
            .frame(width: 64, height: 64)
            .accessibilityHidden(true)

            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(displayedEmail)
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if let authProviderCaption {
                    Text(authProviderCaption)
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .accessibilityElement(children: .combine)
    }

    @MainActor
    private func waitForAlertTransitionIfNeeded(since startedAt: ContinuousClock.Instant) async {
        let elapsed = ContinuousClock.now - startedAt
        let minimumDelay: Duration = .milliseconds(350)
        if elapsed < minimumDelay {
            try? await Task.sleep(for: minimumDelay - elapsed)
        }
    }

    private func reopenChangeEmailAlert() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            isPresentingChangeEmailAlert = true
        }
    }

    private func retryAccountMutation(_ target: AccountRetryTarget) {
        switch target {
        case .requestEmailChange(let email): requestEmailChange(to: email)
        case .verifyEmail:
            emailVerificationCode = ""
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                if pendingEmailAddress != nil { isPresentingVerifyEmailAlert = true }
            }
        case .deleteAccount: deleteAccount()
        }
    }

    private func requestEmailChange(to newEmail: String) {
        guard !isSendingEmailCode else { return }
        isSendingEmailCode = true
        let startedAt = ContinuousClock.now
        Task { @MainActor in
            defer { isSendingEmailCode = false }
            do {
                let created = try await LiveServicesManager.requestEmailChange(to: newEmail)
                pendingEmailAddress = created; pendingEmailTarget = newEmail; emailVerificationCode = ""
                await waitForAlertTransitionIfNeeded(since: startedAt)
                isPresentingVerifyEmailAlert = true
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(
                    error,
                    defaultTitle: String(localized: "Unable to Update Email")
                )
                activeInfoAlert = .actionError(presentation, retryTarget: .requestEmailChange(newEmail))
            }
        }
    }

    private func verifyPendingEmailChange() {
        guard !isVerifyingEmailCode else { return }
        let code = emailVerificationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let target = pendingEmailAddress, !code.isEmpty else {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                let p = AccountErrorPresentation(
                    title: String(localized: "Verification Required"),
                    message: String(localized: "Please enter the verification code sent to your new email."),
                    recovery: .retry
                )
                activeInfoAlert = .actionError(p, retryTarget: .verifyEmail)
            }
            return
        }
        isVerifyingEmailCode = true
        let startedAt = ContinuousClock.now
        Task { @MainActor in
            defer { isVerifyingEmailCode = false }
            do {
                try await LiveServicesManager.verifyEmailChange(code: code, emailAddress: target)
                userEmail = pendingEmailTarget; pendingEmailAddress = nil; emailVerificationCode = ""
                await waitForAlertTransitionIfNeeded(since: startedAt)
                activeInfoAlert = .message(
                    title: String(localized: "Email Verified"),
                    message: String(localized: "Your email has been updated to \(pendingEmailTarget).")
                )
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(
                    error,
                    defaultTitle: String(localized: "Verification Failed")
                )
                activeInfoAlert = .actionError(presentation, retryTarget: .verifyEmail)
            }
        }
    }

    private func deleteAccount() {
        guard !isDeletingAccount else { return }
        isDeletingAccount = true
        let startedAt = ContinuousClock.now
        Task { @MainActor in
            defer { isDeletingAccount = false }
            do {
                let deletedAccount = try await LiveServicesManager.deleteCurrentAccount()
                guard LiveServicesManager.currentUserID == nil || LiveServicesManager.currentUserID == deletedAccount else { return }
                userEmail = ""
                await store.signOut()
                guard LiveServicesManager.currentUserID == nil || LiveServicesManager.currentUserID == deletedAccount else { return }
                store.deleteAccountAndWipeLocalData()
                onAccountClosed()
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(
                    error,
                    defaultTitle: String(localized: "Account Deletion Failed")
                )
                activeInfoAlert = .actionError(presentation, retryTarget: .deleteAccount)
            }
        }
    }
}

func isValidEmailAddress(_ raw: String) -> Bool {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
    let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
    guard parts.count == 2, !parts[0].isEmpty else { return false }
    let domain = parts[1]
    guard let dotIndex = domain.lastIndex(of: "."),
          dotIndex > domain.startIndex,
          domain.distance(from: domain.index(after: dotIndex), to: domain.endIndex) >= 2 else {
        return false
    }
    return true
}


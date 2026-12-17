import ClerkKit
import ReaderPodCore
import ReaderPodShaders
import RevenueCat
import StoreKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
/// Mobbin Matter & Figma Profile + sub-screens:
/// - 06A Profile & Account (`34:1569`–`34:2561`)
/// - 06B Subscription Status (`33:1848`)
/// - 06C Connections, Import a library & API and CLI (`33:422`–`33:1163`)
/// - 06D Dark Mode, Interface Color & App Icon (`34:396`–`34:1375`)
/// - 06E Customize, Notifications Overview & Writer Notifications (`33:1971`–`33:2682`)
/// - 13 Language & Audio Settings
public struct ProfileSheetView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.requestReview) private var requestReview
    @Environment(\.colorScheme) private var colorScheme
    private enum ProfileNestedSheet: String, Identifiable {
        case feedback, paywall, signIn, reauthenticate
        var id: String { rawValue }
    }
    @AppStorage("readerpod.account.email") private var userEmail: String = ""
    @State private var activeNestedSheet: ProfileNestedSheet? = nil
    public init(store: ReaderPodAppStore) { self.store = store }
    private var displayedEmail: String {
        guard store.isAuthenticated && LiveServicesManager.isSignedIn else { return "Not signed in" }
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !liveEmail.isEmpty {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? "Signed in" : stored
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
    public var body: some View {
        NavigationStack {
            List {
                // Compact editorial PRO banner (hidden when Pro is active per Figma 34:1672)
                if !store.isProEntitled {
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
                        SubscriptionStatusView(store: store) { activeNestedSheet = .paywall }
                    } label: {
                        ProfileSettingsRow(icon: "creditcard", title: "Subscription", subtitle: store.isProEntitled ? "Pro" : "Free")
                    }
                }
                // Section 2: Preferences
                Section {
                    NavigationLink { AppAppearanceSettingsView(store: store) } label: {
                        ProfileSettingsRow(icon: "circle.lefthalf.filled", title: "Appearance")
                    }
                    NavigationLink { LanguageAudioSettingsView(store: store) } label: {
                        ProfileSettingsRow(icon: "globe", title: "Language & Audio")
                    }
                    NavigationLink { NotificationsOverviewView(store: store) } label: {
                        ProfileSettingsRow(icon: "bell", title: "Notifications")
                    }
                    NavigationLink { CustomizeSettingsView(store: store) } label: {
                        ProfileSettingsRow(icon: "slider.horizontal.3", title: "General")
                    }
                }
                // Section 3: Imports & Connections
                Section {
                    NavigationLink { ConnectionsSettingsView(store: store) } label: {
                        ProfileSettingsRow(icon: "powerplug", title: "Imports & Connections")
                    }
                }
                // Section 4: Support & Share
                Section {
                    Button { activeNestedSheet = .feedback } label: {
                        ProfileSettingsRow(icon: "text.bubble", title: "Help & Feedback")
                    }
                    Button { requestReview() } label: {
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
                    VStack(alignment: .center, spacing: DesignTokens.Spacing.xs) {
                        HStack(spacing: DesignTokens.Spacing.md) {
                            if let privacyURL = URL(string: "https://getreaderpod.app/privacy") {
                                Link("Privacy Policy", destination: privacyURL)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            Text("·")
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                            if let termsURL = URL(string: "https://getreaderpod.app/terms") {
                                Link("Terms of Service", destination: termsURL)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                        }
                        .font(DesignTokens.Typography.footnote)
                        Text(appVersionLabel)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, DesignTokens.Spacing.md)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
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
                if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !liveEmail.isEmpty, userEmail != liveEmail {
                    userEmail = liveEmail
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.presentSignIn"))) { note in
                let reauth = (note.userInfo?["reauthenticate"] as? Bool) ?? false
                activeNestedSheet = reauth ? .reauthenticate : .signIn
            }
            .sheet(item: $activeNestedSheet) { sheet in
                switch sheet {
                case .feedback:
                    SendFeedbackSheet()
                case .paywall:
                    ProPaywallView(
                        isProEntitled: store.isProEntitled,
                        onActivatePro: {
                            store.isProEntitled = true
                            activeNestedSheet = nil
                            if !store.hasCompletedOnboarding { store.completeOnboarding() }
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
        HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                Text("ReaderPod Pro")
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(.white)
                Text("Natural audio, translation & AI reading tools")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DesignTokens.Spacing.sm)

            Button {
                activeNestedSheet = .paywall
            } label: {
                Text("Upgrade")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.obsidianCanvas)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .frame(minHeight: 36)
                    .background(Color.white, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Upgrade to Pro")
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 06B · Subscription Status (`33:1848`)

struct SubscriptionStatusView: View {
    private struct ProHighlight: Identifiable {
        let id: String
        let icon: String
        let title: String
    }

    @Bindable var store: ReaderPodAppStore
    var onRequestProPaywall: (() -> Void)? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var planLabel: String = ""
    @State private var isTrialPeriod: Bool = false
    @State private var renewalDetail: String? = nil
    @State private var isLoadingStatus: Bool = true
    @State private var didFailStatusVerification: Bool = false
    @State private var isRestoring: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var canRetryRestore: Bool = false
    @State private var isPresentingAlert: Bool = false

    private static let proHighlights: [ProHighlight] = [
        ProHighlight(id: "translate", icon: "globe", title: "Side-by-side article translation"),
        ProHighlight(id: "audio", icon: "waveform", title: "Natural AI voices & synced audio"),
        ProHighlight(id: "ai", icon: "text.alignleft", title: "Article summaries & Q&A")
    ]

    private var statusBadgeTitle: String? {
        guard store.isProEntitled else { return nil }
        return isTrialPeriod ? "Trial" : "Active"
    }

    private var billingSummaryCopy: String? {
        if let renewalDetail {
            return renewalDetail
        }
        if store.isProEntitled {
            return "All Pro features are unlocked on your account."
        }
        return "Current plan: Free · Unlock natural audio, translation, and AI reading tools."
    }

    private var isDarkCard: Bool {
        colorScheme == .dark
    }

    private var cardPrimaryText: Color {
        isDarkCard ? .white : DesignTokens.Colors.textPrimary
    }

    private var cardSecondaryText: Color {
        isDarkCard ? .white.opacity(0.72) : DesignTokens.Colors.textSecondary
    }

    private var planCardBackground: some View {
        ZStack(alignment: .top) {
            if isDarkCard {
                LinearGradient(
                    colors: [DesignTokens.Colors.obsidianSurface, DesignTokens.Colors.obsidianCanvas],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                DesignTokens.Colors.groupedSurface
            }

            RadialGradient(
                colors: [
                    DesignTokens.Colors.accent.opacity(isDarkCard ? 0.22 : 0.12),
                    DesignTokens.Colors.accent.opacity(isDarkCard ? 0.06 : 0.03),
                    Color.clear
                ],
                center: .topLeading,
                startRadius: isDarkCard ? 12 : 8,
                endRadius: isDarkCard ? 280 : 260
            )

            LinearGradient(
                colors: isDarkCard
                    ? [Color.white.opacity(0.26), DesignTokens.Colors.accent.opacity(0.32), Color.white.opacity(0.06)]
                    : [DesignTokens.Colors.accent.opacity(0.26), DesignTokens.Colors.accent.opacity(0.08), Color.clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 1)
        }
    }

    var body: some View {
        List {
            Section {
                planSummaryCard
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(planCardBackground)
            }

            Section {
                if didFailStatusVerification {
                    Button {
                        isLoadingStatus = true
                        Task { await refreshEntitlementDetails() }
                    } label: {
                        SettingsActionRow(icon: "exclamationmark.triangle", title: "Couldn't verify subscription status · Retry", isLoading: isLoadingStatus)
                    }
                    .disabled(isLoadingStatus)
                }
                if store.isProEntitled {
                    Button {
                        if let url = URL(string: "https://apps.apple.com/account/subscriptions") { openURL(url) }
                    } label: {
                        SettingsActionRow(icon: "creditcard", title: "Manage Subscription", subtitle: "App Store", trailingSystemImage: "arrow.up.right")
                    }
                }
                Button { restorePurchases() } label: {
                    SettingsActionRow(icon: "arrow.clockwise", title: isRestoring ? "Restoring…" : "Restore Purchases", isLoading: isRestoring)
                }
                .disabled(isRestoring)
            } footer: {
                Text("Subscriptions are billed and managed through your Apple Account in App Store settings.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Subscription")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshEntitlementDetails() }
        .refreshable { await refreshEntitlementDetails() }
        .onChange(of: store.isProEntitled) { _, _ in Task { await refreshEntitlementDetails() } }
        .alert(alertTitle, isPresented: $isPresentingAlert) {
            if canRetryRestore {
                Button("Try Again") { restorePurchases() }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: { Text(alertMessage) }
    }

    private var planSummaryCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                Image("BrandAppIcon")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                            .strokeBorder(
                                isDarkCard
                                    ? Color.white.opacity(0.18)
                                    : DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                lineWidth: DesignTokens.Border.hairline
                            )
                    )
                    .accessibilityHidden(true)

                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("ReaderPod")
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(cardPrimaryText)

                    LiquidMetalProBadge(label: "PRO", isAnimated: !reduceMotion)
                }

                Spacer(minLength: DesignTokens.Spacing.sm)

                if isLoadingStatus {
                    ProgressView()
                        .controlSize(.small)
                        .tint(isDarkCard ? .white : nil)
                } else if let statusBadgeTitle {
                    Text(statusBadgeTitle)
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(DesignTokens.Colors.success)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(
                            DesignTokens.Colors.success.opacity(isDarkCard ? 0.20 : 0.14),
                            in: Capsule()
                        )
                }
            }

            if let billingSummaryCopy {
                Text(billingSummaryCopy)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(cardSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Rectangle()
                .fill(isDarkCard ? Color.white.opacity(0.12) : DesignTokens.Colors.hairlineBorder(for: colorScheme))
                .frame(height: DesignTokens.Border.hairline)

            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                ForEach(Self.proHighlights) { feature in
                    HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                        ZStack {
                            Circle()
                                .fill(DesignTokens.Colors.accent.opacity(isDarkCard ? 0.20 : 0.12))
                                .frame(width: 28, height: 28)

                            Image(systemName: feature.icon)
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(DesignTokens.Colors.accent)
                        }
                        .accessibilityHidden(true)

                        Text(feature.title)
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(cardPrimaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if !store.isProEntitled {
                Button {
                    openProPaywall()
                } label: {
                    Text("Upgrade to Pro")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(isDarkCard ? DesignTokens.Colors.obsidianCanvas : .white)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .background(
                            isDarkCard ? Color.white : DesignTokens.Colors.accent,
                            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                        )
                        .shadow(
                            color: DesignTokens.Colors.accent.opacity(isDarkCard ? 0.30 : 0.24),
                            radius: 12,
                            y: 4
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.top, DesignTokens.Spacing.xs)
                .accessibilityLabel("Upgrade to Pro")
            }
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func openProPaywall() {
        if let onRequestProPaywall {
            onRequestProPaywall()
        } else {
            store.isPresentingProPaywall = true
            store.isPresentingProfileSheet = false
        }
    }

    @MainActor
    private func refreshEntitlementDetails() async {
        defer { isLoadingStatus = false }
        didFailStatusVerification = false
        LiveServicesManager.configureIfNeeded()
        guard Purchases.isConfigured else {
            planLabel = store.isProEntitled ? "ReaderPod Pro" : "Free"
            isTrialPeriod = false
            renewalDetail = nil
            return
        }
        do {
            let info = try await Purchases.shared.customerInfo()
            if let activeEntitlement = info.entitlements.active.values.first {
                store.isProEntitled = true
                isTrialPeriod = activeEntitlement.periodType == .trial
                planLabel = "ReaderPod Pro"
                if let expDate = activeEntitlement.expirationDate {
                    let formatted = expDate.formatted(date: .abbreviated, time: .omitted)
                    renewalDetail = activeEntitlement.willRenew ? "Renews \(formatted)" : "Ends \(formatted)"
                } else {
                    renewalDetail = nil
                }
            } else {
                store.isProEntitled = false
                isTrialPeriod = false
                planLabel = "Free"
                renewalDetail = nil
            }
        } catch {
            didFailStatusVerification = true
            planLabel = store.isProEntitled ? "ReaderPod Pro" : "Free"
            isTrialPeriod = false
            renewalDetail = nil
        }
    }

    private func restorePurchases() {
        guard !isRestoring else { return }
        isRestoring = true
        Task { @MainActor in
            defer { isRestoring = false }
            do {
                let restored = try await LiveServicesManager.restoreProPurchases()
                canRetryRestore = false
                if restored {
                    store.isProEntitled = true
                    await refreshEntitlementDetails()
                    alertTitle = "Purchases Restored"
                    alertMessage = "Your ReaderPod Pro subscription is now active."
                } else {
                    alertTitle = "No Active Subscription"
                    alertMessage = "We didn't find an active ReaderPod Pro subscription for this Apple Account."
                }
                isPresentingAlert = true
            } catch {
                canRetryRestore = true
                alertTitle = "Restore Failed"
                alertMessage = "Couldn’t restore your purchases. Check your connection and try again."
                isPresentingAlert = true
            }
        }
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
                title: "Today",
                minutes: todayMinutes
            )

            Divider()
                .padding(.vertical, DesignTokens.Spacing.xs)

            statColumn(
                icon: "calendar",
                title: "This Week",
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
                Text("\(minutes)")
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
        .accessibilityLabel("\(title), \(minutes) minutes")
    }
}

struct ProfileSettingsRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil

    var body: some View {
        SettingsActionRow(icon: icon, title: title, subtitle: subtitle)
    }
}

struct SettingsActionRow: View {
    let icon: String
    let title: String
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
    private enum AccountRetryTarget: Equatable { case requestEmailChange(String), verifyEmail, deleteAccount(LiveServicesManager.ProductReadLease) }
    private enum AccountInfoAlert: Identifiable {
        case invalidEmail
        case actionError(AccountErrorPresentation, retryTarget: AccountRetryTarget)
        case message(title: String, message: String)
        case deletionSuccess(LiveServicesManager.ProductReadLease, appleManual: Bool)
        var id: String {
            switch self {
            case .invalidEmail: "invalidEmail"
            case .actionError(let p, _): "err-\(p.title)-\(p.message)"
            case .message(let title, let message): "msg-\(title)-\(message)"
            case .deletionSuccess(let lease, _): "deletionSuccess-\(lease.session)"
            }
        }
        var title: String {
            switch self {
            case .invalidEmail: "Invalid Email Address"
            case .actionError(let p, _): p.title
            case .message(let title, _): title
            case .deletionSuccess: "Account Deleted"
            }
        }
        var message: String {
            switch self {
            case .invalidEmail: "Enter a valid email address."
            case .actionError(let p, _): p.message
            case .message(_, let message): message
            case .deletionSuccess(_, let appleManual):
                appleManual ? LiveServicesManager.AccountDeletionOutcome.appleRevocationInstructions
                    : "ReaderPod confirmed account and server data deletion. Data on this device has not been verified removed."
            }
        }
    }
    private enum AccountConfirmation: Identifiable {
        case signOut
        case deleteAccount(LiveServicesManager.ProductReadLease)
        var id: String {
            switch self { case .signOut: "signOut"; case .deleteAccount: "deleteAccount" }
        }
        var title: String {
            switch self { case .signOut: "Sign Out?"; case .deleteAccount: "Delete Account?" }
        }
        var message: String {
            switch self {
            case .signOut:
                "You can sign back in anytime to access your library and highlights."
            case .deleteAccount:
                "This permanently deletes your ReaderPod account and data. Deleting your account does not cancel an active App Store subscription. This action cannot be undone."
            }
        }
    }
    @Bindable var store: ReaderPodAppStore
    @Binding var userEmail: String
    let onAccountClosed: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.openURL) private var openURL
    @State private var isPresentingChangeEmailAlert: Bool = false
    @State private var pendingEmailInput: String = ""
    @State private var isPresentingVerifyEmailAlert: Bool = false
    @State private var pendingEmailAddress: EmailAddress? = nil
    @State private var pendingEmailTarget: String = ""
    @State private var emailVerificationCode: String = ""
    @State private var isSendingEmailCode: Bool = false
    @State private var isVerifyingEmailCode: Bool = false
    @State private var isDeletingAccount: Bool = false
    @State private var deletionNoticeReplaced = false
    @State private var deletionNoticeObserver: Task<Void, Never>?
    @State private var isSigningOut: Bool = false
    @State private var isPresentingExportSheet: Bool = false
    @State private var activeInfoAlert: AccountInfoAlert? = nil
    @State private var activeConfirmation: AccountConfirmation? = nil
    private var visibleInfoAlert: AccountInfoAlert? {
        switch activeInfoAlert {
        case .deletionSuccess(let lease, _): return canPresentDeletionNotice(lease) ? activeInfoAlert : nil
        case .actionError(_, .deleteAccount(let lease)):
            return LiveServicesManager.productReadLease == lease ? activeInfoAlert : nil
        default: return activeInfoAlert
        }
    }
    static func recordDeletionNoticeSession(_ session: String?, original: String, replaced: Bool) -> Bool {
        replaced || (session != nil && session != original)
    }
    static func canPresentDeletionNotice(confirmedSubject: String, currentSubject: String?, exactLease: Bool,
                                         uninterrupted: Bool = true) -> Bool {
        uninterrupted && (currentSubject == nil || (currentSubject == confirmedSubject && exactLease))
    }
    private func canPresentDeletionNotice(_ lease: LiveServicesManager.ProductReadLease) -> Bool {
        Self.canPresentDeletionNotice(confirmedSubject: lease.subject, currentSubject: LiveServicesManager.currentUserID,
                                      exactLease: LiveServicesManager.productReadLease == lease,
                                      uninterrupted: !deletionNoticeReplaced && LiveServicesManager.hasUnchangedProductGeneration(lease))
    }
    private var isPresentingInfoAlert: Binding<Bool> {
        Binding(get: { visibleInfoAlert != nil }, set: { if !$0 { activeInfoAlert = nil } })
    }
    private var isPresentingConfirmation: Binding<Bool> {
        Binding(get: { activeConfirmation != nil }, set: { if !$0 { activeConfirmation = nil } })
    }
    private var isSignedIn: Bool { store.isAuthenticated && LiveServicesManager.isSignedIn }
    private var displayedEmail: String {
        guard isSignedIn else { return "Not signed in" }
        if let liveEmail = LiveServicesManager.currentUserEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !liveEmail.isEmpty {
            return liveEmail
        }
        let stored = userEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored.isEmpty ? "Signed in" : stored
    }
    private var authProviderCaption: String? {
        guard isSignedIn else { return nil }
        guard LiveServicesManager.currentUserID != nil, let user = Clerk.shared.user else {
            return nil
        }
        let accounts = user.verifiedExternalAccounts.isEmpty
            ? user.externalAccounts
            : user.verifiedExternalAccounts
        let providers = accounts.map { $0.provider.lowercased() }
        if providers.contains(where: { $0.contains("apple") }) {
            return "Signed in with Apple"
        }
        if providers.contains(where: { $0.contains("google") }) {
            return "Signed in with Google"
        }
        if user.primaryEmailAddress != nil || !user.emailAddresses.isEmpty {
            return "Signed in with Email"
        }
        return nil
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
                Button {
                    isPresentingExportSheet = true
                } label: {
                    SettingsActionRow(
                        icon: "square.and.arrow.up",
                        title: "Export Data"
                    )
                }
            } footer: {
                Text("Download a copy of your saved articles, highlights, and notes.")
            }
            if isSignedIn {
                Section {
                    Button {
                        activeConfirmation = .signOut
                    } label: {
                        SettingsActionRow(
                            icon: "rectangle.portrait.and.arrow.right",
                            title: isSigningOut ? "Signing Out…" : "Sign Out",
                            isLoading: isSigningOut,
                            isDestructive: false
                        )
                    }
                    .disabled(isSigningOut || isDeletingAccount)
                }
                Section {
                    Button(role: .destructive) {
                        guard let lease = LiveServicesManager.productReadLease else { return }
                        activeConfirmation = .deleteAccount(lease)
                    } label: {
                        SettingsActionRow(
                            icon: "trash",
                            title: isDeletingAccount ? "Deleting Account…" : "Delete Account",
                            isLoading: isDeletingAccount,
                            isDestructive: true
                        )
                    }
                    .disabled(isDeletingAccount || isSigningOut)
                } footer: {
                    Text("Permanently deletes your ReaderPod account and data. Deleting your account does not cancel an active App Store subscription.")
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
        .interactiveDismissDisabled(isDeletingAccount || isSigningOut || isSendingEmailCode || isVerifyingEmailCode)
        .sheet(isPresented: $isPresentingExportSheet) {
            PersonalDataExportSheet(store: store)
        }
        .confirmationDialog(
            activeConfirmation?.title ?? "",
            isPresented: isPresentingConfirmation,
            titleVisibility: .visible,
            presenting: activeConfirmation
        ) { confirmation in
            switch confirmation {
            case .signOut:
                Button("Sign Out") {
                    guard !isSigningOut else { return }
                    isSigningOut = true
                    Task { @MainActor in
                        defer { isSigningOut = false }
                        await store.signOut()
                        onAccountClosed()
                    }
                }
            case .deleteAccount(let lease):
                Button("Delete Account", role: .destructive) {
                    deleteAccount(confirmedLease: lease)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.message)
        }
        .alert(
            visibleInfoAlert?.title ?? "",
            isPresented: isPresentingInfoAlert,
            presenting: visibleInfoAlert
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
            case .deletionSuccess(let lease, let appleManual):
                if appleManual {
                    Button("Open Settings") {
                        guard canPresentDeletionNotice(lease) else { return }
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        onAccountClosed()
                    }
                }
                Button("Done", role: .cancel) { if canPresentDeletionNotice(lease) { onAccountClosed() } }
            }
        } message: { Text($0.message) }
        .onDisappear { deletionNoticeObserver?.cancel(); deletionNoticeReplaced = true }
        .onChange(of: LiveServicesManager.currentUserID) { _, subject in
            if case .deletionSuccess(let lease, _) = activeInfoAlert, let subject, subject != lease.subject {
                activeInfoAlert = nil
            }
        }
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
                    Text(initials)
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
        case .deleteAccount(let lease): deleteAccount(confirmedLease: lease)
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
                let presentation = LiveServicesManager.classifyAccountMutationError(error, defaultTitle: "Unable to Update Email")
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
                let p = AccountErrorPresentation(title: "Verification Required", message: "Please enter the verification code sent to your new email.", recovery: .retry)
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
                activeInfoAlert = .message(title: "Email Verified", message: "Your email has been updated to \(pendingEmailTarget).")
            } catch {
                await waitForAlertTransitionIfNeeded(since: startedAt)
                let presentation = LiveServicesManager.classifyAccountMutationError(error, defaultTitle: "Verification Failed")
                activeInfoAlert = .actionError(presentation, retryTarget: .verifyEmail)
            }
        }
    }

    private func deleteAccount(confirmedLease: LiveServicesManager.ProductReadLease) {
                guard !isDeletingAccount, LiveServicesManager.productReadLease == confirmedLease else { return }
                isDeletingAccount = true
                deletionNoticeReplaced = false
                deletionNoticeObserver?.cancel()
                let events = Clerk.shared.auth.events
                deletionNoticeObserver = Task { @MainActor in
                    for await event in events {
                        guard !Task.isCancelled else { return }
                        if case .sessionChanged(_, let next) = event {
                            deletionNoticeReplaced = Self.recordDeletionNoticeSession(
                                next?.id, original: confirmedLease.session, replaced: deletionNoticeReplaced)
                        }
                    }
                }
                let startedAt = ContinuousClock.now
                Task { @MainActor in
                    defer { isDeletingAccount = false }
                    do {
                        let outcome = try await LiveServicesManager.deleteCurrentAccount(confirmedLease: confirmedLease)
                        if outcome.appleManualRevocationRequired { await waitForAlertTransitionIfNeeded(since: startedAt) }
                        guard !Task.isCancelled, canPresentDeletionNotice(confirmedLease) else { return }
                        activeInfoAlert = .deletionSuccess(confirmedLease, appleManual: outcome.appleManualRevocationRequired)
                    } catch {
                        await waitForAlertTransitionIfNeeded(since: startedAt)
                        guard !Task.isCancelled, LiveServicesManager.productReadLease == confirmedLease else { return }
                        let presentation = LiveServicesManager.classifyAccountMutationError(error, defaultTitle: "Account Deletion Failed")
                        activeInfoAlert = .actionError(presentation, retryTarget: .deleteAccount(confirmedLease))
                    }
                }
    }
}


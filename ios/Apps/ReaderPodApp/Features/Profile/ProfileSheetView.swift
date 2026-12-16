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

                Section {
                    NavigationLink {
                        RecentReadingList(store: store)
                    } label: {
                        ProfileSettingsRow(icon: "clock.arrow.circlepath", title: "Recently read")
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
                        ProfileSettingsRow(icon: "creditcard", title: "Subscription", subtitle: store.isProEntitled ? "Pro" : nil)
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

                AnalyticsConsentSection()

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

                Text("View plans and subscription details")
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
    @Bindable var store: ReaderPodAppStore
    var onRequestProPaywall: (() -> Void)? = nil
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isTrialPeriod: Bool = false
    @State private var renewalDetail: String? = nil
    @State private var isLoadingStatus: Bool = true
    @State private var didFailStatusVerification: Bool = false
    @State private var isRestoring: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var canRetryRestore: Bool = false
    @State private var isPresentingAlert: Bool = false

    private var statusBadgeTitle: String? {
        guard store.isProEntitled, !didFailStatusVerification else { return nil }
        return isTrialPeriod ? "Trial" : "Active"
    }

    private var billingSummaryCopy: String? {
        if isLoadingStatus { return nil }
        if didFailStatusVerification {
            return "We couldn’t verify your subscription. You can retry, restore purchases, or check your subscriptions with Apple."
        }
        if let renewalDetail { return renewalDetail }
        return store.isProEntitled ? "ReaderPod Pro is active." : "Current plan: Free"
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
                Button {
                    if let url = URL(string: "https://apps.apple.com/account/subscriptions") { openURL(url) }
                } label: {
                    SettingsActionRow(icon: "creditcard", title: "Manage Subscription", subtitle: "App Store", trailingSystemImage: "arrow.up.right")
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
        isLoadingStatus = true
        defer { isLoadingStatus = false }
        didFailStatusVerification = false
        LiveServicesManager.configureIfNeeded()
        do {
            let info = try await LiveServicesManager.withBillingAuthority { try await Purchases.shared.customerInfo() }
            if let activeEntitlement = try ReaderPodProPolicy.entitlement(in: info) {
                store.isProEntitled = true
                isTrialPeriod = activeEntitlement.periodType == .trial
                if let expDate = activeEntitlement.expirationDate {
                    let formatted = expDate.formatted(date: .abbreviated, time: .omitted)
                    renewalDetail = activeEntitlement.willRenew ? "Renews \(formatted)" : "Ends \(formatted)"
                } else {
                    renewalDetail = nil
                }
            } else {
                store.isProEntitled = false
                isTrialPeriod = false
                renewalDetail = nil
            }
        } catch {
            didFailStatusVerification = true
            store.isProEntitled = false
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
                    await refreshEntitlementDetails()
                    if store.isProEntitled && !didFailStatusVerification {
                        alertTitle = "Purchases Restored"
                        alertMessage = "Your ReaderPod Pro subscription is now active."
                    } else {
                        alertTitle = "Subscription Status Unavailable"
                        alertMessage = "We couldn’t verify an active ReaderPod Pro plan. Check your subscriptions with Apple before trying again."
                    }
                } else {
                    store.isProEntitled = false
                    renewalDetail = nil
                    alertTitle = "No Active Subscription"
                    alertMessage = "We didn't find an active ReaderPod Pro subscription for this Apple Account."
                }
                isPresentingAlert = true
            } catch LiveServicesManager.ProPurchaseError.approvalPending {
                canRetryRestore = false
                alertTitle = "Purchase Pending"
                alertMessage = "Follow Apple’s instructions to complete or approve this purchase."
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

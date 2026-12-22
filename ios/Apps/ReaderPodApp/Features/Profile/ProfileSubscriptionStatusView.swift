import ReaderPodCore
import ReaderPodShaders
import StoreKit
import SwiftUI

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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isLoadingStatus = false
    @State private var isRestoring: Bool = false
    @State private var isPresentingManageSubscriptions: Bool = false
    @State private var isPresentingOfferCodeSheet: Bool = false
    @State private var offerCodeAccount: LiveServicesManager.ProductReadLease?
    @State private var isRedeemingOfferCode: Bool = false
    @State private var offerCodeSheetOpenedAt: Date = Date()
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var canRetryRestore: Bool = false
    @State private var isPresentingAlert: Bool = false

    private static var proHighlights: [ProHighlight] {
        [
            ProHighlight(id: "audio", icon: "waveform", title: String(localized: "Unlimited Standard AI voices & Pro Frontier voices (5h/mo)")),
            ProHighlight(id: "translate", icon: "globe", title: String(localized: "Expanded bilingual translation (up to 500/mo)")),
            ProHighlight(id: "ai", icon: "text.alignleft", title: String(localized: "Expanded Folio AI assistant (up to 600/mo)")),
            ProHighlight(id: "discover", icon: "dot.radiowaves.up.forward", title: String(localized: "Discover picks, newsletters, Gmail sync & unlimited MCP"))
        ]
    }

    private var statusBadgeTitle: String? {
        if store.paidSubscriptionTier.isPaid {
            return store.subscriptionVerification?.isIntroductoryTrial == true
                ? String(localized: "Trial")
                : String(localized: "Active")
        }
        if store.isReverseTrialActive {
            return String(localized: "7-Day Trial")
        }
        return nil
    }

    private var activeBadgeLabel: String {
        store.paidSubscriptionTier == .plus ? "PLUS" : "PRO"
    }

    private var billingSummaryCopy: String? {
        if let verification = store.subscriptionVerification, verification.tier.isPaid,
           let expiresAt = verification.expiresAt {
            let date = expiresAt.formatted(date: .abbreviated, time: .omitted)
            return verification.willRenew ? String(localized: "Renews \(date)") : String(localized: "Ends \(date)")
        }
        if store.paidSubscriptionTier == .pro {
            return String(localized: "All Plus features, 5h/mo of Frontier AI voices, and our highest limits are active on your account.")
        }
        if store.paidSubscriptionTier == .plus {
            return String(localized: "ReaderPod Plus is active. Upgrade to Pro anytime for 5h/mo of Frontier AI voices and higher limits.")
        }
        if store.isReverseTrialActive {
            let days = store.trialDaysRemaining
            if let expiresAt = store.reverseTrialExpiresAt {
                let endDate = expiresAt.formatted(date: .abbreviated, time: .omitted)
                return String(localized: "Complimentary Pro trial · \(days) days left (ends \(endDate)). Stops automatically with no charge.")
            }
            return String(localized: "Complimentary Pro trial · \(days) days left. Stops automatically with no charge.")
        }
        if store.isConfirmedFree {
            return String(localized: "Current plan: Free · Upgrade to Plus for Discover, newsletters, unlimited Standard AI voices & higher limits, or Pro for Frontier AI voices.")
        }
        return store.isSubscriptionStatusUnavailable
            ? String(localized: "We couldn’t verify your subscription. Try again or restore an existing purchase.")
            : String(localized: "Checking your subscription…")
    }

    private var isDarkCard: Bool {
        colorScheme == .dark
    }

    private var cardPrimaryText: Color {
        isDarkCard ? .white : DesignTokens.Colors.textPrimary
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
                if store.isSubscriptionStatusUnavailable {
                    Button {
                        Task { await refreshEntitlementDetails() }
                    } label: {
                        SettingsActionRow(icon: "exclamationmark.triangle", title: "Couldn't verify subscription status · Retry", isLoading: isLoadingStatus)
                    }
                    .disabled(isLoadingStatus)
                }
                if store.paidSubscriptionTier.isPaid {
                    Button {
                        isPresentingManageSubscriptions = true
                    } label: {
                        SettingsActionRow(icon: "creditcard", title: "Manage Subscription")
                    }
                    .accessibilityIdentifier("subscription_manage_button")
                }
                Button { restorePurchases() } label: {
                    SettingsActionRow(icon: "arrow.clockwise", title: isRestoring ? "Restoring…" : "Restore Purchases", isLoading: isRestoring)
                }
                .disabled(isRestoring || isRedeemingOfferCode)
                if LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled) {
                    Button {
                        guard let account = LiveServicesManager.productReadLease else {
                            canRetryRestore = false
                            alertTitle = LiveServicesManager.CheckoutBlock.signInRequired.title
                            alertMessage = LiveServicesManager.offerCodeSignInRequiredMessage
                            isPresentingAlert = true
                            return
                        }
                        offerCodeAccount = account
                        offerCodeSheetOpenedAt = Date()
                        LiveServicesManager.track(
                            "offer_code_sheet_opened",
                            properties: ["source": "profile_subscription"]
                        )
                        isPresentingOfferCodeSheet = true
                    } label: {
                        SettingsActionRow(
                            icon: "tag",
                            title: isRedeemingOfferCode ? "Redeeming Offer Code…" : "Redeem Offer Code",
                            isLoading: isRedeemingOfferCode
                        )
                    }
                    .disabled(isRedeemingOfferCode || isRestoring)
                    .accessibilityIdentifier("subscription_redeem_offer_code_button")
                }
                Text("Subscriptions are billed and managed through your Apple Account in App Store settings.")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(cardPrimaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Subscription")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshEntitlementDetails() }
        .refreshable { await refreshEntitlementDetails() }
        .manageSubscriptionsSheet(isPresented: $isPresentingManageSubscriptions)
        .onChange(of: isPresentingManageSubscriptions) { wasPresented, isPresented in
            if wasPresented && !isPresented {
                Task { await refreshEntitlementDetails() }
            }
        }
        .offerCodeRedemption(isPresented: $isPresentingOfferCodeSheet) { result in
            Task { @MainActor in
                guard let account = offerCodeAccount, LiveServicesManager.productReadLease == account else { return }
                offerCodeAccount = nil
                switch result {
                case .success:
                    isRedeemingOfferCode = true
                    defer { isRedeemingOfferCode = false }

                    if let resolvedTier = await LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption(for: account, since: offerCodeSheetOpenedAt),
                       LiveServicesManager.productReadLease == account, resolvedTier.isPaid {
                        LiveServicesManager.track(
                            "offer_code_redeemed",
                            properties: [
                                "source": "profile_subscription",
                                "tier": resolvedTier.rawValue
                            ]
                        )
                        canRetryRestore = false
                        alertTitle = String(localized: "Offer Code Redeemed")
                        alertMessage = String(localized: "Your ReaderPod \(resolvedTier.displayName) access is available on this account.")
                        isPresentingAlert = true
                    }
                case .failure(let error):
                    LiveServicesManager.track(
                        "offer_code_redemption_failed",
                        properties: [
                            "source": "profile_subscription",
                            "error_category": ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(
                                String(describing: type(of: error))
                            )
                        ]
                    )
                    canRetryRestore = false
                    alertTitle = String(localized: "Redemption Unavailable")
                    alertMessage = String(localized: "Couldn’t open the App Store offer code sheet right now. Please try again later.")
                    isPresentingAlert = true
                }
            }
        }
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
            let headerLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.sm))
                : AnyLayout(HStackLayout(spacing: DesignTokens.Spacing.sm))
            headerLayout {
                HStack(spacing: DesignTokens.Spacing.md) {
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

                    Text(verbatim: "ReaderPod")
                        .font(DesignTokens.Typography.sectionHeader)
                        .foregroundStyle(cardPrimaryText)
                }
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if statusBadgeTitle != nil {
                        LiquidMetalProBadge(label: activeBadgeLabel, isAnimated: !reduceMotion)
                            .id(activeBadgeLabel)
                    }
                    if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: DesignTokens.Spacing.sm) }
                    if isLoadingStatus {
                        ProgressView()
                            .controlSize(.small)
                            .tint(isDarkCard ? .white : nil)
                    } else if let statusBadgeTitle {
                        Text(statusBadgeTitle)
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(cardPrimaryText)
                            .padding(.horizontal, DesignTokens.Spacing.sm)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                            .background(
                                DesignTokens.Colors.success.opacity(isDarkCard ? 0.20 : 0.14),
                                in: Capsule()
                            )
                    }
                }
            }

            if let billingSummaryCopy {
                Text(billingSummaryCopy)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(cardPrimaryText)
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

            if store.paidSubscriptionTier != .pro {
                let ctaLabel: String = {
                    if !store.canCheckOutSubscription {
                        return String(localized: "View Plans")
                    }
                    if store.paidSubscriptionTier == .plus {
                        return String(localized: "Upgrade to Pro")
                    }
                    return store.isReverseTrialActive
                        ? String(localized: "View Plans")
                        : String(localized: "Upgrade to Plus or Pro")
                }()
                Button {
                    openProPaywall()
                } label: {
                    Text(ctaLabel)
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
                .accessibilityIdentifier("subscription_status.plans_button")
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
        guard !isLoadingStatus else { return }
        isLoadingStatus = true
        defer { isLoadingStatus = false }
        await store.refreshSubscriptionStatus()
    }

    private func restorePurchases() {
        guard !isRestoring else { return }
        isRestoring = true
        Task { @MainActor in
            defer { isRestoring = false }
            do {
                let restoredTier = try await LiveServicesManager.restoreSubscriptionTier()
                canRetryRestore = false
                if restoredTier.isPaid {
                    store.applyPaidSubscriptionTier(restoredTier)
                    alertTitle = String(localized: "Access Restored")
                    alertMessage = String(localized: "Your ReaderPod \(restoredTier.displayName) access is available on this account.")
                } else {
                    alertTitle = String(localized: "No Active Subscription")
                    alertMessage = String(localized: "We didn't find an active ReaderPod Plus or Pro subscription for this Apple Account.")
                }
                isPresentingAlert = true
            } catch {
                let presentation = LiveServicesManager.classifyPurchaseError(error, isRestore: true)
                guard presentation.shouldShowAlert else { return }
                canRetryRestore = presentation.isRetryable
                alertTitle = presentation.title
                alertMessage = presentation.message
                isPresentingAlert = true
            }
        }
    }
}

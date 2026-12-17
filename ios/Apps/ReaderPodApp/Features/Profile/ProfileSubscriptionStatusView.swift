import ReaderPodCore
import ReaderPodShaders
import RevenueCat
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var planLabel: String = ""
    @State private var isTrialPeriod: Bool = false
    @State private var renewalDetail: String? = nil
    @State private var isLoadingStatus: Bool = true
    @State private var didFailStatusVerification: Bool = false
    @State private var isRestoring: Bool = false
    @State private var isPresentingOfferCodeSheet: Bool = false
    @State private var isRedeemingOfferCode: Bool = false
    @State private var offerCodeSheetOpenedAt: Date = Date()
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var canRetryRestore: Bool = false
    @State private var isPresentingAlert: Bool = false

    private static let proHighlights: [ProHighlight] = [
        ProHighlight(id: "audio", icon: "waveform", title: "Unlimited standard TTS & access to frontier TTS models"),
        ProHighlight(id: "translate", icon: "globe", title: "Side-by-side translation"),
        ProHighlight(id: "ai", icon: "text.alignleft", title: "Folio AI reader, summaries & cited Q&A"),
        ProHighlight(id: "discover", icon: "dot.radiowaves.up.forward", title: "Discover, Feeds, newsletters & transcripts")
    ]

    private var statusBadgeTitle: String? {
        if store.paidSubscriptionTier.isPaid {
            return isTrialPeriod ? "Trial" : "Active"
        }
        if store.isReverseTrialActive {
            return "7-Day Trial"
        }
        return nil
    }

    private var activeBadgeLabel: String {
        store.paidSubscriptionTier == .plus ? "PLUS" : "PRO"
    }

    private var billingSummaryCopy: String? {
        if let renewalDetail {
            return renewalDetail
        }
        if store.paidSubscriptionTier == .pro {
            return "All Plus features and frontier TTS models are unlocked on your account."
        }
        if store.paidSubscriptionTier == .plus {
            return "ReaderPod Plus is active. Upgrade to Pro anytime for access to frontier TTS models."
        }
        if store.isReverseTrialActive {
            let daysLabel = store.trialDaysRemaining == 1 ? "1 day left" : "\(store.trialDaysRemaining) days left"
            if let expiresAt = store.reverseTrialExpiresAt {
                let endDate = expiresAt.formatted(date: .abbreviated, time: .omitted)
                return "Complimentary Pro trial · \(daysLabel) (ends \(endDate)). Stops automatically with no charge."
            }
            return "Complimentary Pro trial · \(daysLabel). Stops automatically with no charge."
        }
        return "Current plan: Free · Choose Plus for unlimited standard TTS & all reading tools, or Pro for frontier TTS models."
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
                if store.paidSubscriptionTier.isPaid {
                    Button {
                        if let url = URL(string: "https://apps.apple.com/account/subscriptions") { openURL(url) }
                    } label: {
                        SettingsActionRow(icon: "creditcard", title: "Manage Subscription", subtitle: "App Store", trailingSystemImage: "arrow.up.right")
                    }
                }
                Button { restorePurchases() } label: {
                    SettingsActionRow(icon: "arrow.clockwise", title: isRestoring ? "Restoring…" : "Restore Purchases", isLoading: isRestoring)
                }
                .disabled(isRestoring || isRedeemingOfferCode)
                if LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled) {
                    Button {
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
            } footer: {
                Text("Subscriptions are billed and managed through your Apple Account in App Store settings.")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Subscription")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refreshEntitlementDetails() }
        .refreshable { await refreshEntitlementDetails() }
        .onChange(of: store.paidSubscriptionTier) { _, _ in Task { await refreshEntitlementDetails() } }
        .offerCodeRedemption(isPresented: $isPresentingOfferCodeSheet) { result in
            Task { @MainActor in
                switch result {
                case .success:
                    isRedeemingOfferCode = true
                    defer { isRedeemingOfferCode = false }

                    let previousTier = store.paidSubscriptionTier
                    let resolvedTier = await LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption()
                    if resolvedTier.isPaid {
                        store.applyPaidSubscriptionTier(resolvedTier)
                        let didActivateOrUpgrade = resolvedTier > previousTier
                        let didRedeemSameTierCode: Bool
                        if didActivateOrUpgrade {
                            didRedeemSameTierCode = false
                        } else {
                            didRedeemSameTierCode = await LiveServicesManager.hasVerifiedOfferCodeTransaction(since: offerCodeSheetOpenedAt)
                        }
                        await refreshEntitlementDetails()
                        if didActivateOrUpgrade || didRedeemSameTierCode {
                            LiveServicesManager.track(
                                "offer_code_redeemed",
                                properties: [
                                    "source": "profile_subscription",
                                    "tier": resolvedTier.rawValue
                                ]
                            )
                            canRetryRestore = false
                            alertTitle = "Offer Code Redeemed"
                            alertMessage = "Your ReaderPod \(resolvedTier.displayName) subscription is now active."
                            isPresentingAlert = true
                        }
                    } else {
                        await refreshEntitlementDetails()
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
                    alertTitle = "Redemption Unavailable"
                    alertMessage = "Couldn’t open the App Store offer code sheet right now. Please try again later."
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

                    LiquidMetalProBadge(label: activeBadgeLabel, isAnimated: !reduceMotion)
                        .id(activeBadgeLabel)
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

            if store.paidSubscriptionTier != .pro {
                Button {
                    openProPaywall()
                } label: {
                    Text(
                        store.paidSubscriptionTier == .plus
                            ? "Upgrade to Pro"
                            : (store.isReverseTrialActive ? "View Plans" : "Upgrade to Plus or Pro")
                    )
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
            planLabel = store.paidSubscriptionTier.isPaid ? "ReaderPod \(store.paidSubscriptionTier.displayName)" : "Free"
            isTrialPeriod = false
            renewalDetail = nil
            return
        }
        do {
            let info = try await Purchases.shared.customerInfo()
            let resolvedTier = LiveServicesManager.resolvePaidSubscriptionTier(from: info)
            if resolvedTier.isPaid, let activeEntitlement = info.entitlements.active.values.first {
                store.applyPaidSubscriptionTier(resolvedTier)
                isTrialPeriod = activeEntitlement.periodType == .trial
                planLabel = "ReaderPod \(resolvedTier.displayName)"
                if let expDate = activeEntitlement.expirationDate {
                    let formatted = expDate.formatted(date: .abbreviated, time: .omitted)
                    renewalDetail = activeEntitlement.willRenew ? "Renews \(formatted)" : "Ends \(formatted)"
                } else {
                    renewalDetail = nil
                }
            } else {
                store.applyPaidSubscriptionTier(.free)
                isTrialPeriod = false
                planLabel = "Free"
                renewalDetail = nil
            }
        } catch {
            didFailStatusVerification = true
            planLabel = store.paidSubscriptionTier.isPaid ? "ReaderPod \(store.paidSubscriptionTier.displayName)" : "Free"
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
                let restoredTier = try await LiveServicesManager.restoreSubscriptionTier()
                canRetryRestore = false
                if restoredTier.isPaid {
                    store.applyPaidSubscriptionTier(restoredTier)
                    await refreshEntitlementDetails()
                    alertTitle = "Purchases Restored"
                    alertMessage = "Your ReaderPod \(restoredTier.displayName) subscription is now active."
                } else {
                    alertTitle = "No Active Subscription"
                    alertMessage = "We didn't find an active ReaderPod Plus or Pro subscription for this Apple Account."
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

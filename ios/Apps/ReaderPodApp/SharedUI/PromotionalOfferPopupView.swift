import ReaderPodCore
import ReaderPodShaders
import StoreKit
import SwiftUI

/// Remote-controlled, Apple App Store Guideline 3.1.2(c)-compliant promotional offer popup.
///
/// Key Apple StoreKit & HIG guarantees:
/// - Displays ONLY real localized StoreKit 2 / RevenueCat prices (zero hardcoded currency literals or fake discounts).
/// - Clearly discloses promotional/trial duration, regular renewal price, billing cadence, and 24h cancellation terms.
/// - Retains Restore Purchases, native StoreKit 2 Offer Code Redemption, Privacy Policy, and Terms of Service links.
/// - Provides unobscured close (`xmark`) and "Not Now" dismissal actions (zero dark patterns or fake countdown timers).
public struct PromotionalOfferPopupView: View {
    private struct HighlightRow: Identifiable {
        let id: String
        let icon: String
        let title: String
        let subtitle: String
    }

    private enum RetryAction {
        case purchase
        case restore
        case restoreExisting

        var buttonTitle: String {
            if case .restoreExisting = self { return "Restore Purchases" }
            return "Try Again"
        }
    }

    public let offer: ResolvedStoreKitPromoOffer
    public let isProEntitled: Bool
    public let onActivateTier: (SubscriptionTier) -> Void
    public let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var isPurchasing: Bool = false
    @State private var isCheckingSubscription: Bool = false
    @State private var isRestoring: Bool = false
    @State private var isPresentingOfferCodeSheet: Bool = false
    @State private var offerCodeSheetOpenedAt = Date()
    @State private var offerCodeAccount: LiveServicesManager.ProductReadLease?
    @State private var isSyncingOfferCode: Bool = false
    @State private var pendingRetryAction: RetryAction? = nil
    @State private var feedbackAlertTitle: String = ""
    @State private var feedbackAlertMessage: String = ""
    @State private var isPresentingFeedbackAlert: Bool = false
    @State private var ctaTapCount: Int = 0

    private let highlights: [HighlightRow] = [
        HighlightRow(
            id: "tts",
            icon: "waveform",
            title: "Unlimited Text-to-Speech",
            subtitle: "Unlimited standard voices plus access to frontier TTS models."
        ),
        HighlightRow(
            id: "translate",
            icon: "globe",
            title: "Side-by-Side Translation",
            subtitle: "Read original and translated text together as you scroll."
        ),
        HighlightRow(
            id: "ai",
            icon: "text.alignleft",
            title: "Folio AI, Discover & Feeds",
            subtitle: "Cited Q&A, personalized picks, newsletters, and feeds."
        )
    ]

    public init(
        offer: ResolvedStoreKitPromoOffer,
        isProEntitled: Bool = false,
        onActivateTier: @escaping (SubscriptionTier) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.offer = offer
        self.isProEntitled = isProEntitled
        self.onActivateTier = onActivateTier
        self.onDismiss = onDismiss
    }

    public init(
        offer: ResolvedStoreKitPromoOffer,
        isProEntitled: Bool = false,
        onActivatePro: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.init(
            offer: offer,
            isProEntitled: isProEntitled,
            onActivateTier: { _ in onActivatePro() },
            onDismiss: onDismiss
        )
    }

    private var presentation: PromoOfferPresentationModel {
        offer.presentation
    }

    public var body: some View {
        ZStack {
            DesignTokens.Colors.obsidianCanvas
                .ignoresSafeArea()

            PaperDitheringView(
                colorBack: DesignTokens.Colors.obsidianCanvas,
                colorFront: Color.white.opacity(0.86),
                shape: .simplex,
                type: .bayer8x8,
                pixelSize: 2.2,
                scale: 0.78,
                speed: reduceMotion ? 0.0 : 0.10
            )
            .opacity(0.14)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0.0),
                        .init(color: .white.opacity(0.50), location: 0.48),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            RadialGradient(
                colors: [
                    Color.white.opacity(0.14),
                    Color.white.opacity(0.04),
                    Color.clear
                ],
                center: UnitPoint(x: 0.5, y: 0.24),
                startRadius: 16,
                endRadius: 320
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: DesignTokens.Spacing.md) {
                    offerBadgePill

                    VStack(spacing: DesignTokens.Spacing.xs) {
                        Text(presentation.headline)
                            .font(DesignTokens.Typography.editorialTitle(size: 28))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineSpacing(1)

                        Text(presentation.subheadline)
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.xl)

                    offerPriceCard
                        .padding(.horizontal, DesignTokens.Spacing.xl)

                    benefitsCard
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                }
                .padding(.top, DesignTokens.Spacing.xs)
                .padding(.bottom, DesignTokens.Spacing.md)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                topBar
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                pinnedBottomDock
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(isPurchasing || isRestoring || isSyncingOfferCode)
        .task {
            // Verify status up front so the claim CTA can proceed straight into checkout when tapped.
            if ReaderPodAppStore.current?.canCheckOutSubscription != true {
                await ReaderPodAppStore.current?.refreshSubscriptionStatus()
            }
        }
        .offerCodeRedemption(isPresented: $isPresentingOfferCodeSheet) { result in
            Task { @MainActor in
                guard let account = offerCodeAccount, LiveServicesManager.productReadLease == account else { return }
                offerCodeAccount = nil
                switch result {
                case .success:
                    isSyncingOfferCode = true
                    defer { isSyncingOfferCode = false }

                    if let resolvedTier = await LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption(for: account, since: offerCodeSheetOpenedAt),
                       LiveServicesManager.productReadLease == account, resolvedTier.isPaid {
                        pendingRetryAction = nil
                        LiveServicesManager.track(
                            "offer_code_redeemed",
                            properties: [
                                "source": "promo_popup",
                                "campaign_id": presentation.campaignID,
                                "tier": resolvedTier.rawValue
                            ]
                        )
                        onActivateTier(resolvedTier)
                    }
                case .failure(let error):
                    pendingRetryAction = nil
                    LiveServicesManager.track(
                        "offer_code_redemption_failed",
                        properties: [
                            "source": "promo_popup",
                            "campaign_id": presentation.campaignID,
                            "error_category": ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(
                                String(describing: type(of: error))
                            )
                        ]
                    )
                    feedbackAlertTitle = "Redemption Unavailable"
                    feedbackAlertMessage = "Couldn’t open the App Store offer code sheet right now. Please try again later."
                    isPresentingFeedbackAlert = true
                }
            }
        }
        .alert(feedbackAlertTitle, isPresented: $isPresentingFeedbackAlert) {
            if let retryAction = pendingRetryAction {
                Button(retryAction.buttonTitle) {
                    pendingRetryAction = nil
                    Task {
                        switch retryAction {
                        case .purchase:
                            await startClaim()
                        case .restore, .restoreExisting:
                            await restorePurchases()
                        }
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingRetryAction = nil
                }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(feedbackAlertMessage)
        }
        .accessibilityIdentifier("promoOfferPopupView")
    }

    // MARK: - Top Header

    private var topBar: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image("BrandAppIcon")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: DesignTokens.Border.hairline)
                    )
                    .accessibilityHidden(true)

                Text("ReaderPod")
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(.white)

                LiquidMetalProBadge(label: "PRO", isAnimated: !reduceMotion)
            }

            Spacer(minLength: DesignTokens.Spacing.sm)

            Button(action: closePopup) {
                Image(systemName: "xmark")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(.white.opacity(0.90))
                    .frame(width: 36, height: 36)
                    .readerPodGlassCircle(interactive: false)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPurchasing || isRestoring || isSyncingOfferCode)
            .accessibilityLabel("Close offer")
            .accessibilityIdentifier("promo.close_button")
        }
        .padding(.leading, DesignTokens.Spacing.xl)
        .padding(.trailing, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.md)
        .padding(.bottom, DesignTokens.Spacing.sm)
        .background {
            LinearGradient(
                stops: [
                    .init(color: DesignTokens.Colors.obsidianCanvas, location: 0.0),
                    .init(color: DesignTokens.Colors.obsidianCanvas.opacity(0.92), location: 0.72),
                    .init(color: DesignTokens.Colors.obsidianCanvas.opacity(0.0), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
    }

    private func closePopup() {
        onDismiss()
        dismiss()
    }

    private var offerBadgePill: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Image(systemName: "tag.fill")
                .font(DesignTokens.Typography.captionSemibold)
                .accessibilityHidden(true)

            Text(presentation.badgeTitle)
                .font(DesignTokens.Typography.captionSemibold)

            if let endDate = presentation.campaignEndDate {
                Text("·")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                    .accessibilityHidden(true)
                Text("Ends \(endDate.formatted(date: .abbreviated, time: .omitted))")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.xs + 2)
        .background(Color.white.opacity(0.11), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(Color.white.opacity(0.22), lineWidth: DesignTokens.Border.hairline)
        )
    }

    // MARK: - Verified StoreKit Pricing Card

    private var offerPriceCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(presentation.planTitle)
                        .font(DesignTokens.Typography.cardTitle)
                        .foregroundStyle(.white)
                    Text(presentation.billingPeriodLabel)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                }

                Spacer(minLength: DesignTokens.Spacing.sm)

                if let savings = presentation.savingsBadgeText {
                    Text(savings)
                        .font(DesignTokens.Typography.badge)
                        .tracking(0.3)
                        .foregroundStyle(.black)
                        .padding(.horizontal, DesignTokens.Spacing.sm + 2)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(
                            LinearGradient(
                                colors: [.white, .white.opacity(0.84)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: Capsule()
                        )
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
                Text(presentation.primaryPriceDisplay)
                    .font(DesignTokens.Typography.screenTitle)
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Text(presentation.primaryPriceSuffix)
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                    .lineLimit(1)

                if let struckRegular = presentation.struckThroughRegularPrice {
                    Text(struckRegular)
                        .font(DesignTokens.Typography.subheadline)
                        .strikethrough(true, color: DesignTokens.Colors.obsidianMutedText)
                        .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }

            Text(presentation.offerTermSummary)
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .fill(DesignTokens.Colors.obsidianSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Compact Pro Highlights

    private var benefitsCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm + 2) {
            ForEach(highlights) { row in
                HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 32, height: 32)
                        Image(systemName: row.icon)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white)
                        Text(row.subtitle)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .fill(DesignTokens.Colors.obsidianSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
        )
    }

    // MARK: - Pinned Bottom Dock (CTA + Guideline 3.1.2(c) Disclosure + Legal)

    private var pinnedBottomDock: some View {
        VStack(spacing: DesignTokens.Spacing.xs + 2) {
            Button {
                ctaTapCount &+= 1
                Task { await startClaim() }
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    if isPurchasing || isCheckingSubscription {
                        ProgressView()
                            .tint(.black)
                    }
                    Text(isProEntitled ? "ReaderPod Pro Active" : presentation.ctaTitle)
                        .font(DesignTokens.Typography.cardTitle)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .foregroundStyle(.black)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 52)
                .background(.white, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isProEntitled || isPurchasing || isCheckingSubscription || isRestoring || isSyncingOfferCode)
            .opacity(isProEntitled ? 0.72 : 1.0)
            .sensoryFeedback(.impact(weight: .medium), trigger: ctaTapCount)
            .accessibilityIdentifier("promoPopupClaimButton")

            Button(action: closePopup) {
                Text("Not Now")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isPurchasing || isRestoring || isSyncingOfferCode)
            .accessibilityIdentifier("promoPopupDismissButton")

            Text(presentation.renewalDisclosureText)
                .font(.caption2)
                .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button {
                    Task { await restorePurchases() }
                } label: {
                    Text(isRestoring ? "Restoring…" : "Restore Purchases")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRestoring || isPurchasing || isSyncingOfferCode)

                if presentation.allowsOfferCodeRedemption && LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled) {
                    dotSeparator
                    Button {
                        guard let account = LiveServicesManager.productReadLease else {
                            pendingRetryAction = nil
                            feedbackAlertTitle = LiveServicesManager.CheckoutBlock.signInRequired.title
                            feedbackAlertMessage = LiveServicesManager.offerCodeSignInRequiredMessage
                            isPresentingFeedbackAlert = true
                            return
                        }
                        offerCodeAccount = account
                        offerCodeSheetOpenedAt = Date()
                        LiveServicesManager.track(
                            "promo_popup_redeem_code_tapped",
                            properties: ["campaign_id": presentation.campaignID]
                        )
                        LiveServicesManager.track(
                            "offer_code_sheet_opened",
                            properties: [
                                "source": "promo_popup",
                                "campaign_id": presentation.campaignID
                            ]
                        )
                        isPresentingOfferCodeSheet = true
                    } label: {
                        Text(isSyncingOfferCode ? "Redeeming…" : "Redeem Code")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                            .lineLimit(1)
                            .minimumScaleFactor(0.78)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRestoring || isPurchasing || isSyncingOfferCode)
                }

                dotSeparator

                if let privacyURL = ReaderPodLegalURLs.privacy {
                    Link(destination: privacyURL) {
                        Text("Privacy")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }

                dotSeparator

                if let termsURL = ReaderPodLegalURLs.terms {
                    Link(destination: termsURL) {
                        Text("Terms")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .padding(.top, DesignTokens.Spacing.md)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(
                stops: [
                    .init(color: DesignTokens.Colors.obsidianCanvas.opacity(0.0), location: 0.0),
                    .init(color: DesignTokens.Colors.obsidianCanvas, location: 0.14),
                    .init(color: DesignTokens.Colors.obsidianCanvas, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private var dotSeparator: some View {
        Text("·")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
            .accessibilityHidden(true)
    }

    // MARK: - Purchase & Restore Actions

    /// Verifies subscription status inline when needed, then proceeds straight into the claim purchase.
    @MainActor
    private func startClaim() async {
        guard !isPurchasing, !isCheckingSubscription else { return }
        if ReaderPodAppStore.current?.canCheckOutSubscription != true {
            isCheckingSubscription = true
            await ReaderPodAppStore.current?.refreshSubscriptionStatus()
            isCheckingSubscription = false
        }
        guard ReaderPodAppStore.current?.canCheckOutSubscription == true else {
            let block = LiveServicesManager.currentCheckoutBlock
            switch block {
            case .signInRequired: pendingRetryAction = nil
            case .existingStoreKitSubscription: pendingRetryAction = .restoreExisting
            case .unverified: pendingRetryAction = .purchase
            }
            feedbackAlertTitle = block.title
            feedbackAlertMessage = block.message
            isPresentingFeedbackAlert = true
            return
        }
        await claimOffer()
    }

    @MainActor
    private func claimOffer() async {
        guard !isPurchasing else { return }
        isPurchasing = true
        defer { isPurchasing = false }

        LiveServicesManager.track(
            "promo_popup_cta_tapped",
            properties: [
                "campaign_id": presentation.campaignID,
                "offer_kind": presentation.offerKind.rawValue,
                "product_id": presentation.productID
            ]
        )

        do {
            guard let package = offer.package else {
                throw LiveServicesManager.PurchaseConfigurationError.packageUnavailable
            }
            let outcome = try await LiveServicesManager.purchasePackage(package, strategy: offer.strategy)
            switch outcome {
            case .activated(let resolvedTier):
                pendingRetryAction = nil
                onActivateTier(resolvedTier)
            case .pendingApproval:
                pendingRetryAction = nil
                feedbackAlertTitle = "Purchase Pending"
                feedbackAlertMessage = "Your App Store purchase is awaiting approval or confirmation."
                isPresentingFeedbackAlert = true
            case .cancelled:
                pendingRetryAction = nil
            }
        } catch {
            let errorPresentation = LiveServicesManager.classifyPurchaseError(error, isRestore: false)
            guard errorPresentation.shouldShowAlert else {
                pendingRetryAction = nil
                return
            }
            pendingRetryAction = errorPresentation.isRetryable ? .purchase : nil
            feedbackAlertTitle = errorPresentation.title
            feedbackAlertMessage = errorPresentation.message
            isPresentingFeedbackAlert = true
        }
    }

    @MainActor
    private func restorePurchases() async {
        guard !isRestoring else { return }
        isRestoring = true
        defer { isRestoring = false }

        LiveServicesManager.track(
            "promo_popup_restore_tapped",
            properties: ["campaign_id": presentation.campaignID]
        )

        do {
            let restoredTier = try await LiveServicesManager.restoreSubscriptionTier()
            pendingRetryAction = nil
            if restoredTier.isPaid {
                onActivateTier(restoredTier)
            } else {
                feedbackAlertTitle = "No Active Subscription"
                feedbackAlertMessage = "No active ReaderPod Plus or Pro subscription was found for this Apple Account."
                isPresentingFeedbackAlert = true
            }
        } catch {
            let errorPresentation = LiveServicesManager.classifyPurchaseError(error, isRestore: true)
            guard errorPresentation.shouldShowAlert else {
                pendingRetryAction = nil
                return
            }
            pendingRetryAction = errorPresentation.isRetryable ? .restore : nil
            feedbackAlertTitle = errorPresentation.title
            feedbackAlertMessage = errorPresentation.message
            isPresentingFeedbackAlert = true
        }
    }
}

#if DEBUG
extension ResolvedStoreKitPromoOffer {
    /// Deterministic local QA preview fixture using locale-formatted StoreKit test decimals
    /// (zero hardcoded currency string literals).
    static func debugPreviewFixture() -> ResolvedStoreKitPromoOffer {
        let currencyCode = Locale.current.currency?.identifier ?? "USD"
        let regularDecimal = Decimal(string: "89.99") ?? 89.99
        let promoDecimal = Decimal(string: "59.99") ?? 59.99
        let product = PromoStoreProductSnapshot(
            productID: ReaderPodSubscriptionCatalog.proAnnualProductID,
            displayName: "ReaderPod Pro Annual",
            localizedPriceString: regularDecimal.formatted(.currency(code: currencyCode)),
            price: regularDecimal,
            period: PromoBillingPeriod(value: 1, unit: .year)
        )
        let discount = PromoDiscountSnapshot(
            offerIdentifier: "readerpod_pro_annual_promo_30",
            localizedPriceString: promoDecimal.formatted(.currency(code: currencyCode)),
            price: promoDecimal,
            paymentMode: .payUpFront,
            period: PromoBillingPeriod(value: 1, unit: .year),
            numberOfPeriods: 1
        )
        let config = PromoPopupRemoteConfig(
            campaignID: "debug_preview",
            allowOfferCodeRedemption: true
        )
        let presentation = PromoPopupPolicyEngine.buildDiscountPresentation(
            kind: .promotional,
            product: product,
            discount: discount,
            config: config
        ) ?? PromoOfferPresentationModel(
            campaignID: "debug_preview",
            offerKind: .promotional,
            offerIdentifier: "readerpod_pro_annual_promo_30",
            productID: product.productID,
            badgeTitle: "Member Offer",
            headline: "Special savings on ReaderPod Pro",
            subheadline: "Natural voices, instant translation, and Folio AI on every article.",
            planTitle: product.displayName,
            billingPeriodLabel: "Yearly",
            primaryPriceDisplay: discount.localizedPriceString,
            primaryPriceSuffix: "for 1 year",
            struckThroughRegularPrice: "\(product.localizedPriceString)/yr",
            savingsBadgeText: nil,
            offerTermSummary: "\(discount.localizedPriceString) for 1 year, then \(product.localizedPriceString)/yr",
            ctaTitle: "Claim Offer",
            renewalDisclosureText: "Automatically renews at \(product.localizedPriceString)/yr unless canceled at least 24 hours before renewal. Manage or cancel anytime in App Store Settings.",
            campaignEndDate: nil,
            allowsOfferCodeRedemption: true
        )
        return ResolvedStoreKitPromoOffer(
            id: "debug-preview-promo-offer",
            package: nil,
            strategy: .packageOnly,
            presentation: presentation
        )
    }
}
#endif

import ReaderPodCore
import ReaderPodShaders
import RevenueCat
import StoreKit
import SwiftUI

/// Grok-inspired obsidian monochrome Plus / Pro Subscription Paywall with GPU-native
/// `@paper-design/shaders` silver Liquid Metal tier badge, smooth sliding `Plus` / `Pro`
/// tier switcher, side-by-side Annual / Monthly plan selector, live StoreKit 2 / RevenueCat
/// pricing (zero hardcoded prices), fail-closed trial eligibility, 3-column `Free | Plus | Pro`
/// comparison sheet, and App Store Guideline 3.1.2(c) auto-renewal + Restore · Privacy · Terms.
public struct ProPaywallView: View {
    public enum PlanOption: String, CaseIterable, Identifiable, Sendable {
        case annual
        case monthly

        public var id: String { rawValue }

        var title: String {
            switch self {
            case .annual: return String(localized: "Yearly")
            case .monthly: return String(localized: "Monthly")
            }
        }
    }

    public enum PaywallTier: String, CaseIterable, Identifiable, Sendable {
        case plus
        case pro

        public var id: String { rawValue }

        var title: String {
            switch self {
            case .plus: return String(localized: "Plus")
            case .pro: return String(localized: "Pro")
            }
        }

        var badgeLabel: String {
            switch self {
            case .plus: return "PLUS"
            case .pro: return "PRO"
            }
        }

        var subscriptionTier: SubscriptionTier {
            switch self {
            case .plus: return .plus
            case .pro: return .pro
            }
        }
    }

    private struct LoadedPlan: Identifiable {
        let tier: PaywallTier
        let option: PlanOption
        let package: Package
        let headlinePrice: String
        let periodSuffix: String
        let subCaption: String
        let savingsBadge: String?
        let trialNote: String?

        var id: String { "\(tier.rawValue)_\(option.rawValue)" }
    }

    private enum OfferingLoadState {
        case loading
        case loaded([PaywallTier: [LoadedPlan]])
        case unavailable(String)
    }

    private let comparisonRows: [PaywallComparisonRow] = [
        PaywallComparisonRow(feature: "Queue, offline reader & highlights", free: .included, plus: .included, pro: .included),
        PaywallComparisonRow(feature: "RSS feeds & Following", free: .count(50), plus: .count(500), pro: .count(2000)),
        PaywallComparisonRow(feature: "Newsletter forwarding & Gmail sync", free: .unavailable, plus: .included, pro: .included),
        PaywallComparisonRow(feature: "Discover editorial picks", free: .unavailable, plus: .included, pro: .included),
        PaywallComparisonRow(feature: "MCP access (OAuth)", free: .perDay(5), plus: .unlimited, pro: .unlimited),
        PaywallComparisonRow(feature: "Bilingual translation", free: .perMonth(15), plus: .perMonth(150), pro: .perMonth(500)),
        PaywallComparisonRow(feature: "Folio AI assistant", free: .perMonth(30), plus: .perMonth(200), pro: .perMonth(600)),
        PaywallComparisonRow(feature: "Standard AI voices", free: .unavailable, plus: .unlimited, pro: .unlimited),
        PaywallComparisonRow(feature: "Frontier AI voices", free: .unavailable, plus: .unavailable, pro: .hoursPerMonth(5))
    ]

    public let currentPaidTier: SubscriptionTier
    public let initialTier: PaywallTier
    public let initialShowComparison: Bool
    public let onActivateTier: (SubscriptionTier) -> Void
    public let onDismiss: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var offeringState: OfferingLoadState = .loading
    @State private var selectedTier: PaywallTier
    @State private var selectedPlan: PlanOption = .annual
    @State private var tierTrackWidth: CGFloat = 0
    @State private var planTrackWidth: CGFloat = 0
    @State private var purchasingPlan: PlanOption? = nil
    @State private var isRestoring: Bool = false
    @State private var isPresentingOfferCodeSheet: Bool = false
    @State private var offerCodeAccount: LiveServicesManager.ProductReadLease?
    @State private var isSyncingOfferCode: Bool = false
    @State private var offerCodeSheetOpenedAt: Date = Date()
    @State private var redemptionToastMessage: String? = nil
    @State private var pendingConfirmation: (tier: SubscriptionTier, account: LiveServicesManager.ProductReadLease)?
    @State private var redemptionSuccessTrigger: Int = 0
    @State private var dismissAfterRedemptionTask: Task<Void, Never>? = nil
    @State private var isShowingComparisonSheet: Bool
    private enum PaywallRetryAction {
        case purchase(LoadedPlan)
        case restore
        case restoreExisting

        var buttonTitle: String {
            if case .restoreExisting = self { return String(localized: "Restore Purchases") }
            return String(localized: "Try Again")
        }
    }

    @State private var pendingRetryAction: PaywallRetryAction? = nil
    @State private var feedbackAlertTitle: String = ""
    @State private var feedbackAlertMessage: String = ""
    @State private var isPresentingFeedbackAlert: Bool = false

    private let marqueeWordmarks: [(asset: String, height: CGFloat)] = [
        ("WordmarkWSJ", 17),
        ("WordmarkNewYorker", 18),
        ("WordmarkAtlantic", 21),
        ("WordmarkNYT", 21),
        ("WordmarkFastCompany", 17),
        ("WordmarkBloomberg", 18)
    ]

    private let plusBenefits: [PaywallTierBenefit] = [
        PaywallTierBenefit(
            id: "discover_editorial",
            icon: "safari",
            title: "Discover Editorial Picks",
            subtitle: "Curated daily picks and personalized recommendations."
        ),
        PaywallTierBenefit(
            id: "newsletter_forwarding",
            icon: "envelope.badge",
            title: "Newsletter Forwarding & Gmail Sync",
            subtitle: "Forward email newsletters or connect Gmail straight to your Feeds."
        ),
        PaywallTierBenefit(
            id: "standard_voices",
            icon: "waveform",
            title: "Unlimited Standard AI Voices",
            subtitle: "Listen to articles hands-free with unlimited Standard AI voices."
        ),
        PaywallTierBenefit(
            id: "ai_and_limits",
            icon: "text.alignleft",
            title: "Higher AI, Translation & Feed Limits",
            subtitle: "Up to 500 RSS feeds, 150 translations/mo, 200 Folio prompts/mo & unlimited MCP."
        )
    ]

    private let proBenefits: [PaywallTierBenefit] = [
        PaywallTierBenefit(
            id: "tts_frontier",
            icon: "waveform.badge.mic",
            title: "Frontier AI Voices (5h/mo)",
            subtitle: "Lifelike frontier models for immersive long-form listening."
        ),
        PaywallTierBenefit(
            id: "discover_editorial",
            icon: "tray.full",
            title: "Everything in Plus",
            subtitle: "Discover, newsletter forwarding, Gmail sync & unlimited Standard AI voices."
        ),
        PaywallTierBenefit(
            id: "ai_and_translation",
            icon: "text.alignleft",
            title: "Highest AI, Translation & Feed Limits",
            subtitle: "Up to 2,000 RSS feeds, 500 translations/mo & 600 Folio prompts/mo."
        ),
        PaywallTierBenefit(
            id: "daily_listening",
            icon: "headphones",
            title: "Seamless Audio Continuity",
            subtitle: "Automatic fallback to unlimited Standard AI voices after 5h/mo of Frontier listening."
        )
    ]

    public init(
        currentPaidTier: SubscriptionTier = .free,
        initialTier: PaywallTier = .pro,
        initialShowComparison: Bool = false,
        onActivateTier: @escaping (SubscriptionTier) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.currentPaidTier = currentPaidTier
        self.initialTier = initialTier
        self.initialShowComparison = initialShowComparison
        self.onActivateTier = onActivateTier
        self.onDismiss = onDismiss
        _selectedTier = State(initialValue: initialTier)
        _isShowingComparisonSheet = State(initialValue: initialShowComparison)
    }

    public init(
        isProEntitled: Bool = false,
        onActivatePro: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.init(
            currentPaidTier: isProEntitled ? .pro : .free,
            initialTier: .pro,
            initialShowComparison: false,
            onActivateTier: { _ in onActivatePro() },
            onDismiss: onDismiss
        )
    }

    private var activeBenefits: [PaywallTierBenefit] {
        selectedTier == .pro ? proBenefits : plusBenefits
    }

    private var activePlansForSelectedTier: [LoadedPlan] {
        guard case .loaded(let plansByTier) = offeringState else { return [] }
        return plansByTier[selectedTier] ?? plansByTier[.pro] ?? plansByTier[.plus] ?? []
    }

    private var activeLoadedPlan: LoadedPlan? {
        let plans = activePlansForSelectedTier
        return plans.first(where: { $0.option == selectedPlan }) ?? plans.first
    }

    private var hasBothTiersLoaded: Bool {
        guard case .loaded(let plansByTier) = offeringState else { return true }
        return !(plansByTier[.plus]?.isEmpty ?? true) && !(plansByTier[.pro]?.isEmpty ?? true)
    }

    @State private var isCheckingSubscription = false

    private var canCheckOut: Bool {
        ReaderPodAppStore.current?.canCheckOutSubscription == true
    }

    private var isSelectedTierAlreadyActive: Bool {
        currentPaidTier == selectedTier.subscriptionTier
    }

    private var headlineTitle: String {
        if isSelectedTierAlreadyActive {
            return selectedTier == .pro ? String(localized: "ReaderPod Pro Active") : String(localized: "ReaderPod Plus Active")
        }
        return selectedTier == .pro ? String(localized: "Unlock ReaderPod Pro") : String(localized: "Unlock ReaderPod Plus")
    }

    private var pressMarqueeHeader: some View {
        VStack(spacing: DesignTokens.Spacing.xs) {
            Text("Read and listen to articles you save from")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, DesignTokens.Spacing.xl)

            ContinuousPressMarquee(wordmarks: marqueeWordmarks, isAnimated: !reduceMotion)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Read and listen to articles you save from across the web")
    }

    public var body: some View {
        ZStack {
            PaywallBackdropView(reduceMotion: reduceMotion)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: DesignTokens.Spacing.md) {
                    pressMarqueeHeader

                    VStack(spacing: DesignTokens.Spacing.xs) {
                        Text(headlineTitle)
                            .font(DesignTokens.Typography.editorialTitle(size: 26))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)

                        if let trialNote = activeLoadedPlan?.trialNote {
                            Text(trialNote)
                                .font(DesignTokens.Typography.subheadlineMedium)
                                .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                        }
                    }
                    .padding(.horizontal, DesignTokens.Spacing.xl)

                    if hasBothTiersLoaded {
                        tierSelectorTrack
                            .padding(.horizontal, DesignTokens.Spacing.xl)
                    }

                    benefitsCard
                        .padding(.horizontal, DesignTokens.Spacing.xl)

                    comparePlansButton
                        .padding(.bottom, DesignTokens.Spacing.md)

                    // At accessibility sizes a pinned checkout can consume the entire viewport.
                    if dynamicTypeSize.isAccessibilitySize { pinnedBottomDock }
                }
                .padding(.top, DesignTokens.Spacing.md)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                topHeaderBar
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !dynamicTypeSize.isAccessibilitySize { pinnedBottomDock }
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(purchasingPlan != nil || isRestoring || isSyncingOfferCode)
        .overlay(alignment: .top) {
            if let message = redemptionToastMessage {
                PaywallRedemptionToastBanner(message: message) {
                    completeOfferCodeDismissalImmediately()
                }
                .padding(.top, 64)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.22), value: redemptionToastMessage)
        .sensoryFeedback(.success, trigger: redemptionSuccessTrigger)
        .onDisappear {
            dismissAfterRedemptionTask?.cancel()
        }
        .task {
            await loadOfferings()
        }
        .task {
            // Refresh alongside offerings so the real purchase CTA is ready by the time the user taps it.
            if !canCheckOut { await ReaderPodAppStore.current?.refreshSubscriptionStatus() }
        }
        .offerCodeRedemption(isPresented: $isPresentingOfferCodeSheet) { result in
            Task { @MainActor in
                await handleOfferCodeRedemptionResult(result)
            }
        }
        .sheet(isPresented: $isShowingComparisonSheet) {
            ProComparisonSheetView(rows: comparisonRows) { isShowingComparisonSheet = false }
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .alert(feedbackAlertTitle, isPresented: $isPresentingFeedbackAlert) {
            if let retryAction = pendingRetryAction {
                Button(retryAction.buttonTitle) {
                    pendingRetryAction = nil
                    Task {
                        switch retryAction {
                        case .purchase(let plan):
                            await startCheckout(plan)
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
    }

    // MARK: - Brand Header with GPU Silver Liquid Metal Tier Badge

    private var topHeaderBar: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            brandHeader
            Spacer(minLength: DesignTokens.Spacing.sm)
            closeButton
        }
        .padding(.leading, DesignTokens.Spacing.xl)
        .padding(.trailing, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.md)
        .padding(.bottom, DesignTokens.Spacing.md)
        .background {
            LinearGradient(
                stops: [
                    .init(color: DesignTokens.Colors.obsidianCanvas, location: 0.0),
                    .init(color: DesignTokens.Colors.obsidianCanvas.opacity(0.92), location: 0.78),
                    .init(color: DesignTokens.Colors.obsidianCanvas.opacity(0.0), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
    }

    private var brandHeader: some View {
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

            Text(verbatim: "ReaderPod")
                .font(DesignTokens.Typography.sectionHeader)
                .foregroundStyle(.white)

            LiquidMetalProBadge(label: selectedTier.badgeLabel, isAnimated: !reduceMotion)
                .id(selectedTier.badgeLabel)
        }
    }

    private var closeButton: some View {
        Button {
            if pendingConfirmation != nil {
                completeOfferCodeDismissalImmediately()
            } else {
                onDismiss()
                dismiss()
            }
        } label: {
            Image(systemName: "xmark")
                .font(DesignTokens.Typography.subheadlineSemibold)
                .foregroundStyle(.white.opacity(0.90))
                .frame(width: 36, height: 36)
                .readerPodGlassCircle(interactive: false)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(purchasingPlan != nil || isRestoring || isSyncingOfferCode)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("paywall.close_button")
    }

    // MARK: - Smooth Sliding Plus / Pro Tier Switcher

    private var tierSelectorTrack: some View {
        let spacing: CGFloat = DesignTokens.Spacing.xs
        let thumbWidth = max(0, (tierTrackWidth - spacing) / 2)
        let selectedIndex = selectedTier == .plus ? 0 : 1
        let thumbOffset = CGFloat(selectedIndex) * (thumbWidth + spacing)

        return HStack(spacing: spacing) {
            ForEach(PaywallTier.allCases) { tier in
                let isSelected = selectedTier == tier
                Button {
                    guard purchasingPlan == nil, !isRestoring, !isSyncingOfferCode else { return }
                    withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82)) {
                        selectedTier = tier
                    }
                } label: {
                    let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: DesignTokens.Spacing.xs))
                    layout {
                        Text(tier.title)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(isSelected ? .black : DesignTokens.Colors.obsidianSecondaryText)

                        Text(tier == .pro ? "Frontier TTS" : "Discover & AI")
                            .font(DesignTokens.Typography.captionSemibold)
                            .foregroundStyle(isSelected ? .black : DesignTokens.Colors.obsidianSecondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 40)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("paywall_tier_\(tier.rawValue)")
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0 { tierTrackWidth = width }
        }
        .background(alignment: .leading) {
            if thumbWidth > 0 {
                Capsule()
                    .fill(Color.white)
                    .frame(width: thumbWidth)
                    .frame(maxHeight: .infinity)
                    .offset(x: thumbOffset)
                    .animation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.82), value: selectedTier)
            }
        }
        .padding(DesignTokens.Spacing.xs)
        .background(
            Capsule()
                .fill(DesignTokens.Colors.obsidianSurface)
                .overlay(
                    Capsule()
                        .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
                )
        )
        .sensoryFeedback(.selection, trigger: selectedTier)
    }

    // MARK: - Unified Grok-Style Feature Card

    private var benefitsCard: some View {
        PaywallBenefitsCardView(benefits: activeBenefits)
    }

    // MARK: - Side-by-Side 2-Column Plan Selector & Primary CTA

    @ViewBuilder
    private var pricingSection: some View {
        switch offeringState {
        case .loading:
            VStack(spacing: DesignTokens.Spacing.md) {
                ProgressView()
                    .tint(.white)
                Text("Loading plans…")
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 84)
            .background(
                DesignTokens.Colors.obsidianSurface,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
            )

        case .unavailable(let reason):
            VStack(spacing: DesignTokens.Spacing.md) {
                Text("Subscription Plans Unavailable")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(.white)
                Text(reason)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                    .multilineTextAlignment(.center)
                Button {
                    Task { await loadOfferings() }
                } label: {
                    Text("Try Again")
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                        .frame(minHeight: 44)
                        .background(Color.white.opacity(0.14), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity)
            .background(
                DesignTokens.Colors.obsidianSurface,
                in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                    .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
            )

        case .loaded:
            planSelectorTrack(activePlansForSelectedTier)
        }
    }

    @ViewBuilder
    private func planSelectorTrack(_ plans: [LoadedPlan]) -> some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ForEach(plans) { plan in
                    planTileButton(plan)
                        .background(
                            selectedPlan == plan.option ? Color.white.opacity(0.13) : DesignTokens.Colors.obsidianSurface,
                            in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg)
                        )
                }
            }
        } else {
            horizontalPlanTrack(plans)
        }
    }

    private func horizontalPlanTrack(_ plans: [LoadedPlan]) -> some View {
        let tileSpacing: CGFloat = DesignTokens.Spacing.sm
        let isTwoColumn = plans.count >= 2
        let thumbWidth: CGFloat = isTwoColumn
            ? max(0, (planTrackWidth - tileSpacing) / 2)
            : max(0, planTrackWidth)
        let travelDistance: CGFloat = isTwoColumn ? (thumbWidth + tileSpacing) : 0
        let selectedIndex = plans.firstIndex(where: { $0.option == selectedPlan }) ?? 0
        let thumbOffset = isTwoColumn ? CGFloat(selectedIndex) * travelDistance : 0

        return HStack(spacing: tileSpacing) {
            ForEach(plans) { plan in
                planTileButton(plan)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0 { planTrackWidth = width }
        }
        .background(alignment: .leading) {
            if thumbWidth > 0 {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                    .fill(Color.white.opacity(0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.30), lineWidth: 1)
                    )
                    .frame(width: thumbWidth)
                    .frame(maxHeight: .infinity)
                    .offset(x: thumbOffset)
                    .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.80), value: selectedPlan)
            }
        }
        .padding(DesignTokens.Spacing.xs)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .fill(DesignTokens.Colors.obsidianSurface)
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                        .stroke(DesignTokens.Colors.obsidianBorder, lineWidth: 1)
                )
        )
        .sensoryFeedback(.selection, trigger: selectedPlan)
    }

    private func planTileButton(_ plan: LoadedPlan) -> some View {
        let isSelected = selectedPlan == plan.option
        return Button {
            guard purchasingPlan == nil, !isRestoring, !isSyncingOfferCode else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.80)) {
                selectedPlan = plan.option
            }
        } label: {
            PaywallPlanTileContentView(
                title: plan.option.title,
                headlinePrice: plan.headlinePrice,
                periodSuffix: plan.periodSuffix,
                subCaption: plan.subCaption,
                savingsBadge: plan.savingsBadge,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .disabled(purchasingPlan != nil || isRestoring || isSyncingOfferCode)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(plan.tier.title) \(plan.option.title), \(plan.headlinePrice) \(plan.periodSuffix), \(plan.subCaption)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    private func ctaTitle(for plan: LoadedPlan) -> String {
        // Always the real purchase action; status verification happens inline when tapped.
        if isSelectedTierAlreadyActive {
            return String(localized: "ReaderPod \(plan.tier.title) Active")
        }
        if currentPaidTier == .plus && plan.tier == .pro {
            return String(localized: "Upgrade to Pro · \(plan.headlinePrice)\(plan.periodSuffix)")
        }
        if currentPaidTier == .pro && plan.tier == .plus {
            return String(localized: "Switch to Plus · \(plan.headlinePrice)\(plan.periodSuffix)")
        }
        if plan.trialNote != nil {
            return String(localized: "Start Free Trial")
        }
        return String(localized: "Subscribe to \(plan.tier.title) · \(plan.headlinePrice)\(plan.periodSuffix)")
    }

    // MARK: - Pinned Bottom Dock

    private var pinnedBottomDock: some View {
        VStack(spacing: DesignTokens.Spacing.xs + 2) {
            pricingSection

            if let activePlan = activeLoadedPlan {
                Button {
                    Task { await startCheckout(activePlan) }
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isSelectedTierAlreadyActive {
                            Image(systemName: "checkmark.circle.fill")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                                .accessibilityHidden(true)
                        } else if isCheckingSubscription || purchasingPlan != nil {
                            ProgressView()
                                .tint(.black)
                        }
                        Text(ctaTitle(for: activePlan))
                            .font(DesignTokens.Typography.cardTitle)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(isSelectedTierAlreadyActive ? .white.opacity(0.88) : .black)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 50)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .background(
                        isSelectedTierAlreadyActive ? DesignTokens.Colors.obsidianSurface : Color.white,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isSelectedTierAlreadyActive ? DesignTokens.Colors.obsidianBorder : Color.clear,
                                lineWidth: DesignTokens.Border.hairline
                            )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(
                    isSelectedTierAlreadyActive || isCheckingSubscription || purchasingPlan != nil
                        || isRestoring || isSyncingOfferCode
                )
                .accessibilityIdentifier("paywall.purchase_button")
            }

            Text(
                activeLoadedPlan.map { String(localized: "Renews at \($0.headlinePrice)\($0.periodSuffix). Cancel anytime in App Store Settings.") }
                    ?? String(localized: "Auto-renews until canceled. Cancel anytime in App Store Settings.")
            )
            .font(DesignTokens.Typography.footnote)
            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier("paywall.renewal_disclosure")

            let footerLayout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: DesignTokens.Spacing.xs + 2))
            footerLayout {
                Button {
                    Task { await restorePurchases() }
                } label: {
                    Text(isRestoring ? "Restoring…" : "Restore Purchases")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 45)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRestoring || purchasingPlan != nil || isSyncingOfferCode)
                .accessibilityIdentifier("paywall.restore_purchases")

                if LiveServicesManager.isFeatureEnabled(.offerCodeRedemptionEnabled) {
                    if !dynamicTypeSize.isAccessibilitySize { footerDotSeparator }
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
                            "offer_code_sheet_opened",
                            properties: [
                                "source": "paywall",
                                "selected_tier": selectedTier.rawValue
                            ]
                        )
                        isPresentingOfferCodeSheet = true
                    } label: {
                        Text(isSyncingOfferCode ? "Redeeming…" : "Redeem Code")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRestoring || purchasingPlan != nil || isSyncingOfferCode)
                    .accessibilityIdentifier("paywall_redeem_code_button")
                }

                if !dynamicTypeSize.isAccessibilitySize { footerDotSeparator }

                if let privacyURL = ReaderPodLegalURLs.privacy {
                    Link(destination: privacyURL) {
                        Text("Privacy")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }

                if !dynamicTypeSize.isAccessibilitySize { footerDotSeparator }

                if let termsURL = ReaderPodLegalURLs.terms {
                    Link(destination: termsURL) {
                        Text("Terms")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                            .fixedSize(horizontal: false, vertical: true)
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
                    .init(color: DesignTokens.Colors.obsidianCanvas, location: 0.12),
                    .init(color: DesignTokens.Colors.obsidianCanvas, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        }
    }

    private var footerDotSeparator: some View {
        PaywallFooterDot()
    }

    private var comparePlansButton: some View {
        Button {
            isShowingComparisonSheet = true
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text("Compare Free, Plus & Pro")
                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                Image(systemName: "chevron.right")
                    .font(DesignTokens.Typography.captionSemibold)
                    .accessibilityHidden(true)
            }
            .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("paywall.compare_plans_button")
    }

    // MARK: - RevenueCat Offerings & Purchase Flow

    @MainActor
    private func loadOfferings() async {
        offeringState = .loading
        LiveServicesManager.configureIfNeeded()

        guard Purchases.isConfigured else {
            offeringState = .unavailable(String(localized: "Check your connection and try again."))
            return
        }

        do {
            let offerings = try await Purchases.shared.offerings()
            guard let current = LiveServicesManager.subscriptionOffering(from: offerings) else {
                offeringState = .unavailable(String(localized: "Check your connection and try again."))
                return
            }

            let allPackages = current.availablePackages
            let proAnnual = current.annual
                ?? allPackages.first(where: { $0.storeProduct.productIdentifier == ReaderPodSubscriptionCatalog.proAnnualProductID })
            let proMonthly = current.monthly
                ?? allPackages.first(where: { $0.storeProduct.productIdentifier == ReaderPodSubscriptionCatalog.proMonthlyProductID })
            let plusAnnual = allPackages.first(where: {
                $0.identifier == ReaderPodSubscriptionCatalog.plusAnnualPackageID
                    || $0.storeProduct.productIdentifier == ReaderPodSubscriptionCatalog.plusAnnualProductID
            })
            let plusMonthly = allPackages.first(where: {
                $0.identifier == ReaderPodSubscriptionCatalog.plusMonthlyPackageID
                    || $0.storeProduct.productIdentifier == ReaderPodSubscriptionCatalog.plusMonthlyProductID
            })

            // Fail-closed trial eligibility check: ONLY show introductory/trial copy when StoreKit confirms `.eligible`
            let productIDs = [proAnnual, proMonthly, plusAnnual, plusMonthly].compactMap {
                $0?.storeProduct.productIdentifier
            }
            let eligibilityMap = if LiveServicesManager.usesRevenueCatTestStore {
                [String: IntroEligibility]()
            } else {
                await Purchases.shared.checkTrialOrIntroDiscountEligibility(productIdentifiers: productIDs)
            }

            var plansByTier: [PaywallTier: [LoadedPlan]] = [:]

            var proPlans: [LoadedPlan] = []
            if let annual = proAnnual {
                let isEligible = eligibilityMap[annual.storeProduct.productIdentifier]?.status == .eligible
                proPlans.append(makeLoadedPlan(tier: .pro, option: .annual, package: annual, monthlyReference: proMonthly, isTrialEligible: isEligible))
            }
            if let monthly = proMonthly {
                let isEligible = eligibilityMap[monthly.storeProduct.productIdentifier]?.status == .eligible
                proPlans.append(makeLoadedPlan(tier: .pro, option: .monthly, package: monthly, monthlyReference: nil, isTrialEligible: isEligible))
            }
            if !proPlans.isEmpty {
                plansByTier[.pro] = proPlans
            }

            var plusPlans: [LoadedPlan] = []
            if let annual = plusAnnual {
                let isEligible = eligibilityMap[annual.storeProduct.productIdentifier]?.status == .eligible
                plusPlans.append(makeLoadedPlan(tier: .plus, option: .annual, package: annual, monthlyReference: plusMonthly, isTrialEligible: isEligible))
            }
            if let monthly = plusMonthly {
                let isEligible = eligibilityMap[monthly.storeProduct.productIdentifier]?.status == .eligible
                plusPlans.append(makeLoadedPlan(tier: .plus, option: .monthly, package: monthly, monthlyReference: nil, isTrialEligible: isEligible))
            }
            if !plusPlans.isEmpty {
                plansByTier[.plus] = plusPlans
            }

            if plansByTier.isEmpty {
                offeringState = .unavailable(String(localized: "Check your connection and try again."))
            } else {
                if plansByTier[selectedTier] == nil, let fallbackTier = plansByTier.keys.first {
                    selectedTier = fallbackTier
                }
                offeringState = .loaded(plansByTier)
            }
        } catch {
            let presentation = LiveServicesManager.classifyPurchaseError(error, isRestore: false)
            offeringState = .unavailable(
                presentation.shouldShowAlert
                    ? presentation.message
                    : String(localized: "Check your connection and try again.")
            )
        }
    }

    private func makeLoadedPlan(
        tier: PaywallTier,
        option: PlanOption,
        package: Package,
        monthlyReference: Package?,
        isTrialEligible: Bool
    ) -> LoadedPlan {
        let product = package.storeProduct
        let trialNote = isTrialEligible ? Self.formattedTrialNote(for: product) : nil

        switch option {
        case .annual:
            let monthlyEquivalent = Self.formattedMonthlyEquivalent(for: product)
            let savingsBadge = Self.formattedSavingsBadge(annual: product, monthly: monthlyReference?.storeProduct)
            let caption = monthlyEquivalent.map { String(localized: "\($0)/mo") } ?? String(localized: "Billed yearly")
            return LoadedPlan(
                tier: tier,
                option: .annual,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: String(localized: "/yr"),
                subCaption: caption,
                savingsBadge: savingsBadge,
                trialNote: trialNote
            )

        case .monthly:
            return LoadedPlan(
                tier: tier,
                option: .monthly,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: String(localized: "/mo"),
                subCaption: String(localized: "Billed monthly"),
                savingsBadge: nil,
                trialNote: trialNote
            )
        }
    }

    private static func formattedMonthlyEquivalent(for product: StoreProduct) -> String? {
        let annualDecimal = product.price as Decimal
        guard annualDecimal > 0 else { return nil }
        let monthlyDecimal = annualDecimal / Decimal(12)
        if let currencyCode = product.currencyCode, !currencyCode.isEmpty {
            return monthlyDecimal.formatted(.currency(code: currencyCode))
        }
        return monthlyDecimal.formatted(.currency(code: Locale.current.currency?.identifier ?? "USD"))
    }

    private static func formattedSavingsBadge(annual: StoreProduct, monthly: StoreProduct?) -> String? {
        guard let monthly else { return nil }
        let annualCost = Double("\(annual.price)") ?? 0
        let yearlyMonthlyCost = (Double("\(monthly.price)") ?? 0) * 12.0
        guard yearlyMonthlyCost > 0, annualCost > 0, annualCost < yearlyMonthlyCost else { return nil }
        let percentSaved = Int(((1.0 - (annualCost / yearlyMonthlyCost)) * 100.0).rounded())
        guard percentSaved >= 5 else { return nil }
        return String(localized: "Save \(percentSaved)%")
    }

    private static func formattedTrialNote(for product: StoreProduct) -> String? {
        guard let intro = product.introductoryDiscount,
              intro.paymentMode == .freeTrial
        else {
            return nil
        }
        let unit = intro.subscriptionPeriod.unit
        let value = intro.subscriptionPeriod.value
        switch unit {
        case .day: return String(localized: "Try free for \(value) days")
        case .week: return String(localized: "Try free for \(value) weeks")
        case .month: return String(localized: "Try free for \(value) months")
        case .year: return String(localized: "Try free for \(value) years")
        @unknown default: return String(localized: "Try free for \(value) days")
        }
    }

    /// Primary CTA entrypoint: verifies status inline when needed, then proceeds straight into checkout.
    @MainActor
    private func startCheckout(_ plan: LoadedPlan) async {
        guard !isCheckingSubscription, purchasingPlan == nil else { return }
        if !canCheckOut {
            isCheckingSubscription = true
            await ReaderPodAppStore.current?.refreshSubscriptionStatus()
            isCheckingSubscription = false
        }
        guard canCheckOut else {
            let block = LiveServicesManager.currentCheckoutBlock
            switch block {
            case .signInRequired: pendingRetryAction = nil
            case .existingStoreKitSubscription: pendingRetryAction = .restoreExisting
            case .unverified: pendingRetryAction = .purchase(plan)
            }
            feedbackAlertTitle = block.title
            feedbackAlertMessage = block.message
            isPresentingFeedbackAlert = true
            return
        }
        await purchase(plan)
    }

    @MainActor
    private func purchase(_ plan: LoadedPlan) async {
        purchasingPlan = plan.option
        defer { purchasingPlan = nil }

        do {
            let outcome = try await LiveServicesManager.purchasePackage(plan.package)
            switch outcome {
            case .activated(let resolvedTier):
                pendingRetryAction = nil
                onActivateTier(resolvedTier)
            case .pendingApproval:
                pendingRetryAction = nil
                feedbackAlertTitle = String(localized: "Purchase Pending")
                feedbackAlertMessage = String(localized: "Your App Store purchase is awaiting approval or confirmation.")
                isPresentingFeedbackAlert = true
            case .cancelled:
                pendingRetryAction = nil
            }
        } catch {
            let presentation = LiveServicesManager.classifyPurchaseError(error, isRestore: false)
            guard presentation.shouldShowAlert else {
                pendingRetryAction = nil
                return
            }
            pendingRetryAction = presentation.isRetryable ? .purchase(plan) : nil
            feedbackAlertTitle = presentation.title
            feedbackAlertMessage = presentation.message
            isPresentingFeedbackAlert = true
        }
    }

    @MainActor
    private func restorePurchases() async {
        isRestoring = true
        defer { isRestoring = false }

        do {
            let restoredTier = try await LiveServicesManager.restoreSubscriptionTier()
            pendingRetryAction = nil
            if restoredTier.isPaid {
                onActivateTier(restoredTier)
            } else {
                feedbackAlertTitle = String(localized: "No Active Subscription")
                feedbackAlertMessage = String(localized: "No active ReaderPod Plus or Pro subscription was found for this Apple Account.")
                isPresentingFeedbackAlert = true
            }
        } catch {
            let presentation = LiveServicesManager.classifyPurchaseError(error, isRestore: true)
            guard presentation.shouldShowAlert else {
                pendingRetryAction = nil
                return
            }
            pendingRetryAction = presentation.isRetryable ? .restore : nil
            feedbackAlertTitle = presentation.title
            feedbackAlertMessage = presentation.message
            isPresentingFeedbackAlert = true
        }
    }

    @MainActor
    private func handleOfferCodeRedemptionResult(_ result: Result<Void, any Error>) async {
        guard let account = offerCodeAccount, LiveServicesManager.productReadLease == account else { return }
        offerCodeAccount = nil
        switch result {
        case .success:
            isSyncingOfferCode = true
            defer { isSyncingOfferCode = false }

            guard let resolvedTier = await LiveServicesManager.refreshSubscriptionTierAfterOfferCodeRedemption(for: account, since: offerCodeSheetOpenedAt),
                  resolvedTier.isPaid else { return }

            guard LiveServicesManager.productReadLease == account else { return }

            pendingRetryAction = nil
            LiveServicesManager.track(
                "offer_code_redeemed",
                properties: [
                    "source": "paywall",
                    "tier": resolvedTier.rawValue
                ]
            )
            pendingConfirmation = (resolvedTier, account)
            redemptionToastMessage = String(localized: "Offer code redeemed · ReaderPod \(resolvedTier.displayName) is active.")
            redemptionSuccessTrigger &+= 1

            dismissAfterRedemptionTask?.cancel()
            dismissAfterRedemptionTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled else { return }
                completeOfferCodeDismissalImmediately()
            }

        case .failure(let error):
            pendingRetryAction = nil
            LiveServicesManager.track(
                "offer_code_redemption_failed",
                properties: [
                    "source": "paywall",
                    "error_category": ReliabilityPrivacySanitizer.sanitizeDiagnosticSummary(
                        String(describing: type(of: error))
                    )
                ]
            )
            feedbackAlertTitle = String(localized: "Redemption Unavailable")
            feedbackAlertMessage = String(localized: "Couldn’t open the App Store offer code sheet right now. Please try again later.")
            isPresentingFeedbackAlert = true
        }
    }

    @MainActor
    private func completeOfferCodeDismissalImmediately() {
        dismissAfterRedemptionTask?.cancel()
        dismissAfterRedemptionTask = nil
        guard let confirmation = pendingConfirmation else { return }
        pendingConfirmation = nil
        redemptionToastMessage = nil
        guard LiveServicesManager.productReadLease == confirmation.account else {
            onDismiss()
            return
        }
        onActivateTier(confirmation.tier)
    }
}


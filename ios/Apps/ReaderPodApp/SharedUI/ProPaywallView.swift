import ReaderPodShaders
import RevenueCat
import SwiftUI

/// Display only verified ReaderPod subscriptions, using App Store metadata for this storefront.
public struct ProPaywallView: View {
    public enum PlanOption: String, CaseIterable, Identifiable, Sendable {
        case annual
        case monthly

        public var id: String { rawValue }

        var title: String {
            switch self {
            case .annual: return "Yearly"
            case .monthly: return "Monthly"
            }
        }
    }

    private struct LoadedPlan: Identifiable {
        let option: PlanOption
        let package: Package
        let headlinePrice: String
        let periodSuffix: String
        let subCaption: String
        let trialNote: String?

        var id: String { option.id }
    }

    private enum OfferingLoadState {
        case loading
        case loaded([LoadedPlan])
        case unavailable(String)
        case awaitingApproval
    }

    public let isProEntitled: Bool
    public let onActivatePro: () -> Void
    public let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offeringState: OfferingLoadState = .loading
    @State private var selectedPlan: PlanOption = .annual
    @State private var planTrackWidth: CGFloat = 0
    @State private var purchasingPlan: PlanOption? = nil
    @State private var isRestoring: Bool = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @State private var loadedForSubject: String?
    private var inlineActions: Bool { typeSize.isAccessibilitySize || verticalSize == .compact }
    private enum PaywallRetryAction {
        case restore
    }

    @State private var pendingRetryAction: PaywallRetryAction? = nil
    @State private var feedbackAlertTitle: String = ""
    @State private var feedbackAlertMessage: String = ""
    @State private var isPresentingFeedbackAlert: Bool = false

    public init(
        isProEntitled: Bool = false,
        onActivatePro: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.isProEntitled = isProEntitled
        self.onActivatePro = onActivatePro
        self.onDismiss = onDismiss
    }

    private var awaitingApproval: Bool {
        if case .awaitingApproval = offeringState { return true }
        return false
    }

    private var activeLoadedPlan: LoadedPlan? {
        guard case .loaded(let plans) = offeringState else { return nil }
        return plans.first(where: { $0.option == selectedPlan }) ?? plans.first
    }

    public var body: some View {
        ZStack {
            // Pure obsidian monochrome canvas with restrained silver-graphite ambient dithering at top
            DesignTokens.Colors.obsidianCanvas
                .ignoresSafeArea()

            // Ambient silver-starlight glow + full-height subtle dithering behind the smoked glass cards
            // so real iOS 26 Liquid Glass has visible depth and specular edge refraction (Grok look)
            PaperDitheringView(
                colorBack: DesignTokens.Colors.obsidianCanvas,
                colorFront: Color.white.opacity(0.88),
                shape: .simplex,
                type: .bayer8x8,
                pixelSize: 2.2,
                scale: 0.78,
                speed: reduceMotion ? 0.0 : 0.12
            )
            .opacity(0.14)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .white, location: 0.0),
                        .init(color: .white.opacity(0.55), location: 0.45),
                        .init(color: .white.opacity(0.22), location: 0.80),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            // Soft luminous ambient spotlight behind the upper-center glass cards so the smoked glass refracts visibly
            RadialGradient(
                colors: [
                    Color.white.opacity(0.14),
                    Color.white.opacity(0.05),
                    Color.clear
                ],
                center: UnitPoint(x: 0.5, y: 0.34),
                startRadius: 20,
                endRadius: 340
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    if let plan = activeLoadedPlan {
                        VStack(spacing: DesignTokens.Spacing.md) {
                            Text("ReaderPod Pro · \(plan.option.title)")
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(.white)
                            Text(verbatim: plan.package.storeProduct.localizedDescription)
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.90))
                            Text("Your subscription doesn’t include paid access to publishers.")
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.75))
                            if let trial = plan.trialNote {
                                Text("\(trial), then \(plan.headlinePrice)\(plan.periodSuffix).")
                                    .font(.headline)
                                    .foregroundStyle(.white)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                    }
                    if inlineActions { pinnedBottomDock }
                }
                .padding(.top, DesignTokens.Spacing.xs)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                topHeaderBar
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !inlineActions { pinnedBottomDock }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await loadOfferings()
        }
        .alert(feedbackAlertTitle, isPresented: $isPresentingFeedbackAlert) {
            if let retryAction = pendingRetryAction {
                Button("Try Again") {
                    pendingRetryAction = nil
                    Task {
                        switch retryAction {
                        case .restore:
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

    // MARK: - Brand Header with GPU Silver Liquid Metal PRO Tag

    private var topHeaderBar: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            brandHeader
            Spacer(minLength: DesignTokens.Spacing.sm)
            closeButton
        }
        .padding(.leading, DesignTokens.Spacing.xl)
        .padding(.trailing, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.sm)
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

            Text("ReaderPod")
                .font(DesignTokens.Typography.sectionHeader)
                .foregroundStyle(.white)

            LiquidMetalProBadge(label: "PRO", isAnimated: !reduceMotion)
        }
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(DesignTokens.Typography.subheadlineSemibold)
                .foregroundStyle(.white.opacity(0.90))
                .frame(width: 36, height: 36)
                .readerPodGlassCircle()
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Close")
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
                    .foregroundStyle(.white.opacity(0.60))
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

        case .awaitingApproval:
            VStack(spacing: DesignTokens.Spacing.md) {
                Text("Purchase Pending").font(.headline)
                Text("Follow Apple’s instructions to complete or approve this purchase. ReaderPod Pro will be available once the subscription is verified.")
                    .font(.caption)
                    .multilineTextAlignment(.center)
                Button("Check Subscription Status") {
                    Task { await loadOfferings(checkPending: true) }
                }
                .frame(minHeight: 44)
            }
            .foregroundStyle(.white)
            .padding(DesignTokens.Spacing.md)
            .frame(maxWidth: .infinity)

        case .unavailable(let reason):
            VStack(spacing: DesignTokens.Spacing.md) {
                Text("Subscription Plans Unavailable")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(.white)
                Text(reason)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.white.opacity(0.62))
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

        case .loaded(let plans):
            planSelectorContainer(plans)
        }
    }

    @ViewBuilder
    private func planSelectorContainer(_ plans: [LoadedPlan]) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(spacing: DesignTokens.Spacing.xs) {
                ForEach(plans) { plan in
                    planTileButton(plan)
                        .background(Color.white.opacity(plan.option == selectedPlan ? 0.15 : 0.06),
                                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.lg))
                }
            }
        } else {
            planSelectorTrack(plans)
        }
    }

    private func planSelectorTrack(_ plans: [LoadedPlan]) -> some View {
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
            if width > 0 {
                planTrackWidth = width
            }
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
            guard purchasingPlan == nil, !isRestoring else { return }
            withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.80)) {
                selectedPlan = plan.option
            }
        } label: {
            planLabelContent(plan, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .disabled(purchasingPlan != nil || isRestoring)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(plan.option.title), \(plan.headlinePrice) \(plan.periodSuffix), \(plan.subCaption)")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
    }

    private func planLabelContent(_ plan: LoadedPlan, isSelected: Bool) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(plan.option.title)
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.68))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: DesignTokens.Spacing.xs)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.white)
                        .accessibilityHidden(true)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.xs) {
                Text(plan.headlinePrice)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(isSelected ? .white : .white.opacity(0.76))
                    .monospacedDigit()
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)

                Text(plan.periodSuffix)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.white.opacity(0.74))
                    .lineLimit(1)
            }

            Text(plan.subCaption)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.white.opacity(0.74))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
    }

    // MARK: - Pinned Bottom Dock (Plan Selector + CTA + Guideline 3.1.2(c) Disclosure + Legal)

    private var pinnedBottomDock: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            pricingSection

            if let activePlan = activeLoadedPlan {
                let isPurchasing = purchasingPlan != nil
                Button {
                    Task { await purchase(activePlan) }
                } label: {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        if isPurchasing {
                            ProgressView()
                                .tint(.black)
                        }
                        Text(
                            isProEntitled
                                ? "ReaderPod Pro Active"
                                : (
                                    activePlan.trialNote != nil
                                        ? "Start Trial · then \(activePlan.headlinePrice)\(activePlan.periodSuffix)"
                                        : "Subscribe for \(activePlan.headlinePrice)\(activePlan.periodSuffix)"
                                )
                        )
                        .font(DesignTokens.Typography.cardTitle)
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                    .padding(.vertical, DesignTokens.Spacing.sm)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .frame(minHeight: 52)
                    .background(.white, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isProEntitled || purchasingPlan != nil || isRestoring)
                .opacity(isProEntitled ? 0.72 : 1.0)
            }

            if let plan = activeLoadedPlan {
                Text("Renews at \(plan.headlinePrice)\(plan.periodSuffix) unless canceled at least 24 hours before renewal. Manage in App Store Settings.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)
            } else {
                Text("Auto-renews unless canceled at least 24 hours before renewal. Manage or cancel anytime in App Store Settings.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.68))
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Button {
                    Task { await restorePurchases() }
                } label: {
                    Text(isRestoring ? "Restoring…" : "Restore Purchases")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(.white.opacity(0.76))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRestoring || purchasingPlan != nil || awaitingApproval || LiveServicesManager.hasPendingPurchaseApproval)

                Text("·")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.white.opacity(0.45))
                    .accessibilityHidden(true)

                if let privacyURL = URL(string: "https://getreaderpod.app/privacy") {
                    Link(destination: privacyURL) {
                        Text("Privacy")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.white.opacity(0.76))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }

                Text("·")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(.white.opacity(0.45))
                    .accessibilityHidden(true)

                if let termsURL = URL(string: "https://getreaderpod.app/terms") {
                    Link(destination: termsURL) {
                        Text("Terms")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.white.opacity(0.76))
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

    // MARK: - RevenueCat Offerings & Purchase Flow

    @MainActor
    private func loadOfferings(checkPending: Bool = false) async {
        offeringState = .loading
        LiveServicesManager.configureIfNeeded()
        loadedForSubject = nil
        guard let subject = LiveServicesManager.currentUserID, !subject.isEmpty else {
            offeringState = .unavailable("Sign in to ReaderPod to check your subscription and view plans.")
            return
        }
        do {
            let info = try await LiveServicesManager.withBillingAuthority {
                // An explicit status check should not repeat a cached denial.
                // This is read-only: never invoke purchase or restore here.
                if checkPending { return try await Purchases.shared.customerInfo(fetchPolicy: .fetchCurrent) }
                return try await Purchases.shared.customerInfo()
            }
            let lease = LiveServicesManager.paywallBillingLease
            guard subject == LiveServicesManager.currentUserID, let lease else {
                throw ReaderPodProPolicy.Failure.unverified
            }
            if try ReaderPodProPolicy.entitlement(in: info) != nil {
                LiveServicesManager.clearPendingPurchaseApproval(lease)
                onActivatePro()
                return
            }
            if LiveServicesManager.hasPendingPurchaseApproval {
                offeringState = .awaitingApproval
                return
            }
            let offerings = try await LiveServicesManager.withBillingAuthority { try await Purchases.shared.offerings() }
            guard let current = offerings.current else {
                offeringState = .unavailable("No subscription plans are currently available.")
                return
            }

            let annualPackage = current.availablePackages.first { $0.packageType == .annual && ReaderPodProPolicy.canOffer($0) }
            let monthlyPackage = current.availablePackages.first { $0.packageType == .monthly && ReaderPodProPolicy.canOffer($0) }
            guard annualPackage != nil || monthlyPackage != nil else {
                offeringState = .unavailable("No ReaderPod plans are available in this storefront right now.")
                return
            }

            // Fail-closed trial eligibility check: ONLY show introductory/trial copy when StoreKit confirms `.eligible`
            let productIDs = [annualPackage, monthlyPackage].compactMap { $0?.storeProduct.productIdentifier }
            let eligibilityMap = try await LiveServicesManager.withBillingAuthority {
                await Purchases.shared.checkTrialOrIntroDiscountEligibility(productIdentifiers: productIDs)
            }

            var builtPlans: [LoadedPlan] = []
            if let annual = annualPackage {
                let isTrialEligible = eligibilityMap[annual.storeProduct.productIdentifier]?.status == .eligible
                builtPlans.append(makeLoadedPlan(option: .annual, package: annual, isTrialEligible: isTrialEligible))
            }
            if let monthly = monthlyPackage {
                let isTrialEligible = eligibilityMap[monthly.storeProduct.productIdentifier]?.status == .eligible
                builtPlans.append(makeLoadedPlan(option: .monthly, package: monthly, isTrialEligible: isTrialEligible))
            }

            guard let first = builtPlans.first, subject == LiveServicesManager.currentUserID,
                  LiveServicesManager.billingIdentityIsCurrent else {
                throw ReaderPodProPolicy.Failure.unverified
            }
            selectedPlan = first.option
            loadedForSubject = subject
            offeringState = .loaded(builtPlans)
        } catch {
            offeringState = LiveServicesManager.hasPendingPurchaseApproval
                ? .awaitingApproval
                : .unavailable("We couldn’t verify your account and available plans. Check your connection and try again.")
        }
    }

    private func makeLoadedPlan(
        option: PlanOption,
        package: Package,
        isTrialEligible: Bool
    ) -> LoadedPlan {
        let product = package.storeProduct
        let trialNote = isTrialEligible ? Self.formattedTrialNote(for: product) : nil

        switch option {
        case .annual:
            return LoadedPlan(
                option: .annual,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: "/yr",
                subCaption: "Billed yearly",
                trialNote: trialNote
            )

        case .monthly:
            return LoadedPlan(
                option: .monthly,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: "/mo",
                subCaption: "Billed monthly",
                trialNote: trialNote
            )
        }
    }

    private static func formattedTrialNote(for product: StoreProduct) -> String? {
        guard let intro = product.introductoryDiscount,
              intro.paymentMode == .freeTrial
        else {
            return nil
        }
        let unit = intro.subscriptionPeriod.unit
        let (value, overflow) = intro.subscriptionPeriod.value.multipliedReportingOverflow(by: intro.numberOfPeriods)
        guard !overflow, value > 0, intro.numberOfPeriods > 0 else { return nil }
        let unitLabel: String
        switch unit {
        case .day: unitLabel = value == 1 ? "day" : "days"
        case .week: unitLabel = value == 1 ? "week" : "weeks"
        case .month: unitLabel = value == 1 ? "month" : "months"
        case .year: unitLabel = value == 1 ? "year" : "years"
        @unknown default: return nil
        }
        return "Try free for \(value) \(unitLabel)"
    }

    @MainActor
    private func purchase(_ plan: LoadedPlan) async {
        guard purchasingPlan == nil, !isRestoring, !isProEntitled, !awaitingApproval,
              !LiveServicesManager.hasPendingPurchaseApproval else { return }
        guard let subject = loadedForSubject, subject == LiveServicesManager.currentUserID,
              let lease = LiveServicesManager.paywallBillingLease,
              activeLoadedPlan?.option == plan.option else {
            offeringState = .unavailable("Your sign-in changed. Reload plans before purchasing.")
            return
        }
        purchasingPlan = plan.option
        defer { purchasingPlan = nil }

        let observed: PaywallPurchaseResolution.Observation
        do {
            switch try await LiveServicesManager.purchasePro(package: plan.package) {
            case .some(true): observed = .verifiedActive
            case .some(false): observed = .notVerified
            case .none: observed = .cancelled
            }
        } catch LiveServicesManager.ProPurchaseError.approvalPending {
            observed = .approvalPending
        } catch let error as RevenueCat.ErrorCode where error == .paymentPendingError {
            observed = .approvalPending
        } catch let error as RevenueCat.ErrorCode where error == .purchaseCancelledError {
            observed = .cancelled
        } catch {
            observed = .notVerified
        }

        switch PaywallPurchaseResolution.resolve(observed, started: lease, current: LiveServicesManager.paywallBillingLease) {
        case .changedAccount:
            loadedForSubject = nil
            offeringState = .unavailable("Your sign-in changed. Reload plans for your current account.")
        case .pendingApproval:
            LiveServicesManager.recordPendingPurchaseApproval(lease)
            pendingRetryAction = nil
            loadedForSubject = nil
            offeringState = .awaitingApproval
        case .cancelled:
            break
        case .active:
            pendingRetryAction = nil
            onActivatePro()
        case .unverified:
            showUnverifiedPurchase()
        }
    }

    private func showUnverifiedPurchase() {
        // A network failure can occur after App Store confirmation. Never retry a charge here.
        pendingRetryAction = nil
        loadedForSubject = nil
        offeringState = .unavailable("Check your Apple subscriptions or restore purchases before trying again.")
        feedbackAlertTitle = "Subscription Not Verified"
        feedbackAlertMessage = "We couldn’t verify an active ReaderPod Pro subscription. Check your subscriptions with Apple or restore purchases before you try again."
        isPresentingFeedbackAlert = true
    }

    @MainActor
    private func restorePurchases() async {
        guard purchasingPlan == nil, !isRestoring, !awaitingApproval,
              !LiveServicesManager.hasPendingPurchaseApproval else { return }
        isRestoring = true
        defer { isRestoring = false }

        do {
            let active = try await LiveServicesManager.restoreProPurchases()
            pendingRetryAction = nil
            if active {
                onActivatePro()
            } else {
                feedbackAlertTitle = "No Active Subscription"
                feedbackAlertMessage = "No active ReaderPod Pro subscription was found for this Apple Account."
                isPresentingFeedbackAlert = true
            }
        } catch {
            pendingRetryAction = .restore
            feedbackAlertTitle = "Restore Failed"
            feedbackAlertMessage = "Sign in to ReaderPod and check your connection, then try again."
            isPresentingFeedbackAlert = true
        }
    }
}

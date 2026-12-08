import ReaderPodShaders
import RevenueCat
import SwiftUI

/// Mobbin Matter & Figma 06B Pro Paywall (`33:1326`–`33:1560`):
/// Dark obsidian canvas with Metal dithering + protective contrast scrim, left-aligned ReaderPod [PRO] lockup
/// with Liquid Glass close button, editorial display publication marquee, bold SF Pro headline,
/// dynamically-priced StoreKit 2 / RevenueCat plan cards (zero hardcoded prices),
/// and full 11-row Features | Free | Pro comparison matrix (`33:1433`) with Restore · Privacy · Terms footer.
public struct ProPaywallView: View {
    public enum PlanOption: String, CaseIterable, Identifiable, Sendable {
        case annual
        case monthly

        public var id: String { rawValue }

        var badgeText: String {
            switch self {
            case .annual: return "MOST POPULAR"
            case .monthly: return "MOST FLEXIBLE"
            }
        }

        var showsCrown: Bool {
            self == .annual
        }

        var title: String {
            switch self {
            case .annual: return "Pro Annual"
            case .monthly: return "Pro Monthly"
            }
        }

        var highlights: [String] {
            [
                "Ultra-realistic text to speech",
                "Tailored recommendations",
                "Full access to all benefits"
            ]
        }
    }

    private struct LoadedPlan: Identifiable {
        let option: PlanOption
        let package: Package
        let headlinePrice: String
        let periodSuffix: String
        let billingCaption: String
        let savingsBadge: String?
        let trialNote: String?

        var id: String { option.id }
    }

    private enum OfferingLoadState {
        case loading
        case loaded([LoadedPlan])
        case unavailable(String)
    }

    private struct ComparisonRow: Identifiable {
        let id = UUID()
        let feature: String
        let inFree: Bool
        let inPro: Bool
    }

    public let isProEntitled: Bool
    public let onActivatePro: () -> Void
    public let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offeringState: OfferingLoadState = .loading
    @State private var selectedPlan: PlanOption = .annual
    @State private var purchasingPlan: PlanOption? = nil
    @State private var isRestoring: Bool = false
    @State private var feedbackAlertTitle: String = ""
    @State private var feedbackAlertMessage: String = ""
    @State private var isPresentingFeedbackAlert: Bool = false

    private let marqueeWordmarks: [(asset: String, height: CGFloat)] = [
        ("WordmarkWSJ", 19),
        ("WordmarkNewYorker", 20),
        ("WordmarkAtlantic", 24),
        ("WordmarkNYT", 24),
        ("WordmarkFastCompany", 20),
        ("WordmarkBloomberg", 21)
    ]

    private let comparisonRows: [ComparisonRow] = [
        ComparisonRow(feature: "Unlimited saves", inFree: true, inPro: true),
        ComparisonRow(feature: "Offline reader mode", inFree: true, inPro: true),
        ComparisonRow(feature: "Tags", inFree: true, inPro: true),
        ComparisonRow(feature: "Text to speech", inFree: false, inPro: true),
        ComparisonRow(feature: "Co-Reader", inFree: false, inPro: true),
        ComparisonRow(feature: "Recommendations", inFree: false, inPro: true),
        ComparisonRow(feature: "Highlights & annotations", inFree: false, inPro: true),
        ComparisonRow(feature: "Sync newsletters", inFree: false, inPro: true),
        ComparisonRow(feature: "Follow writers and feeds", inFree: false, inPro: true),
        ComparisonRow(feature: "Podcast & YouTube transcription", inFree: false, inPro: true),
        ComparisonRow(feature: "API & CLI", inFree: false, inPro: true)
    ]

    public init(
        isProEntitled: Bool = false,
        onActivatePro: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.isProEntitled = isProEntitled
        self.onActivatePro = onActivatePro
        self.onDismiss = onDismiss
    }

    public var body: some View {
        ZStack {
            // Pure OLED black base + full-screen 8x8 Bayer simplex Metal Dithering + contrast scrim
            Color.black
                .ignoresSafeArea()

            PaperDitheringView(
                colorBack: .black,
                colorFront: Color(red: 0.412, green: 0.824, blue: 1.0),
                shape: .simplex,
                type: .bayer8x8,
                pixelSize: 1.9,
                scale: 1.83,
                speed: reduceMotion ? 0 : 0.40
            )
            .opacity(0.65)
            .blendMode(.screen)
            .ignoresSafeArea()
            .accessibilityHidden(true)

            // Protective gradient scrim so headline, marquee, cards, and footer maintain WCAG contrast
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.45), location: 0.0),
                    .init(color: Color.black.opacity(0.62), location: 0.42),
                    .init(color: Color.black.opacity(0.86), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        // MARK: Page 1 — Plans Hero (strictly 1 full viewport page)
                        VStack(spacing: 0) {
                            topBar
                                .padding(.horizontal, 20)
                                .padding(.top, 14)

                            // Authentic publication masthead wordmarks (real bundled SVG-rasterized assets)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 34) {
                                    ForEach(marqueeWordmarks, id: \.asset) { item in
                                        Image(item.asset)
                                            .renderingMode(.template)
                                            .resizable()
                                            .scaledToFit()
                                            .frame(height: item.height)
                                            .foregroundStyle(.white.opacity(0.78))
                                    }
                                }
                                .padding(.horizontal, 22)
                            }
                            .padding(.top, 20)
                            .accessibilityHidden(true)

                            Spacer(minLength: 14)

                            // Bold SF Pro sans-serif Hero Headline
                            Text("Get your reading\nsuperpowers with Pro")
                                .font(.system(size: 32, weight: .bold))
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.45), radius: 10, y: 2)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 28)

                            // Dynamic StoreKit 2 / RevenueCat plan cards
                            plansSection

                            // App Store Guideline 3.1.2(c): auto-renewal disclosure + Restore · Privacy · Terms visible on Page 1
                            VStack(spacing: 6) {
                                Text("Subscriptions automatically renew unless canceled at least 24 hours before the end of the current period. Manage or cancel anytime in App Store Account Settings.")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.68))
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.horizontal, 24)

                                legalLinksRow
                            }
                            .padding(.top, 12)

                            Spacer(minLength: 10)

                            // See benefits anchor (>= 44pt height touch target)
                            Button {
                                withAnimation(.easeInOut(duration: 0.35)) {
                                    proxy.scrollTo("benefits-section", anchor: .top)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.down")
                                        .font(.caption.weight(.semibold))
                                    Text("See benefits")
                                        .font(.subheadline.weight(.medium))
                                    Image(systemName: "arrow.down")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(.white.opacity(0.84))
                                .frame(minHeight: 44)
                                .padding(.horizontal, 18)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 24)
                        }
                        .containerRelativeFrame(.vertical, alignment: .top)
                        .id("plans-section")

                        // MARK: Page 2 — Free vs Pro Benefits Comparison Matrix (`33:1433`)
                        VStack(spacing: 22) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.35)) {
                                    proxy.scrollTo("plans-section", anchor: .top)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "arrow.up")
                                        .font(.caption.weight(.semibold))
                                    Text("Return to Plans")
                                        .font(.subheadline.weight(.medium))
                                    Image(systemName: "arrow.up")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(.white.opacity(0.84))
                                .frame(minHeight: 44)
                                .padding(.horizontal, 18)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)

                            VStack(spacing: 8) {
                                Text("Remove all limits")
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundStyle(.white)
                                Text("One full-featured account, no limits")
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.76))
                            }
                            .multilineTextAlignment(.center)

                            // 11-row Features | Free | Pro table
                            VStack(spacing: 0) {
                                HStack {
                                    Text("Features")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.72))
                                    Spacer()
                                    Text("Free")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.72))
                                        .frame(width: 50, alignment: .center)
                                    Text("Pro")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 50, alignment: .center)
                                }
                                .padding(.horizontal, 18)
                                .padding(.top, 18)
                                .padding(.bottom, 12)

                                ForEach(comparisonRows) { row in
                                    HStack {
                                        Text(row.feature)
                                            .font(.subheadline)
                                            .foregroundStyle(.white.opacity(0.92))
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 8)
                                        Group {
                                            if row.inFree {
                                                Image(systemName: "checkmark")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.white.opacity(0.86))
                                            } else {
                                                Color.clear.frame(width: 12, height: 12)
                                            }
                                        }
                                        .frame(width: 50, alignment: .center)

                                        Group {
                                            if row.inPro {
                                                Image(systemName: "checkmark")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.white)
                                            } else {
                                                Color.clear.frame(width: 12, height: 12)
                                            }
                                        }
                                        .frame(width: 50, alignment: .center)
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 11)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(
                                        "\(row.feature): \(row.inFree ? "included in Free" : "not in Free"), \(row.inPro ? "included in Pro" : "not in Pro")"
                                    )
                                }
                            }
                            .padding(.bottom, 10)
                            .background(
                                Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                            .padding(.horizontal, 20)

                            // Bottom footer: Restore Purchase · Privacy · Terms
                            legalLinksRow
                                .padding(.top, 8)
                                .padding(.bottom, 36)
                        }
                        .padding(.top, 20)
                        .id("benefits-section")
                    }
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await loadOfferings()
        }
        .alert(feedbackAlertTitle, isPresented: $isPresentingFeedbackAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(feedbackAlertMessage)
        }
    }

    @ViewBuilder
    private var plansSection: some View {
        switch offeringState {
        case .loading:
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text("Loading subscription plans…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.80))
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 300)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .padding(.horizontal, 20)

        case .unavailable(let reason):
            VStack(spacing: 16) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 32, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))

                VStack(spacing: 6) {
                    Text("Subscription plans unavailable")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(reason)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.76))
                        .multilineTextAlignment(.center)
                }

                Button {
                    Task {
                        await loadOfferings()
                    }
                } label: {
                    Text("Try Again")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .frame(minHeight: 44)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(24)
            .frame(maxWidth: .infinity)
            .frame(minHeight: 300)
            .background(
                Color(uiColor: .secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
            )
            .padding(.horizontal, 20)

        case .loaded(let plans):
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(plans) { loadedPlan in
                        PaywallHeroPlanCard(
                            plan: loadedPlan.option,
                            headlinePrice: loadedPlan.headlinePrice,
                            periodSuffix: loadedPlan.periodSuffix,
                            billingCaption: loadedPlan.billingCaption,
                            savingsBadge: loadedPlan.savingsBadge,
                            trialNote: loadedPlan.trialNote,
                            isProEntitled: isProEntitled,
                            isPurchasing: purchasingPlan == loadedPlan.option,
                            anyPurchasing: purchasingPlan != nil || isRestoring,
                            onSubscribe: {
                                selectedPlan = loadedPlan.option
                                triggerSubscribe(for: loadedPlan)
                            }
                        )
                        .containerRelativeFrame(.horizontal) { width, _ in
                            min(max(width - 44, 290), 345)
                        }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
        }
    }

    private var legalLinksRow: some View {
        HStack(spacing: 24) {
            Button(isRestoring ? "Restoring..." : "Restore Purchase") {
                triggerRestore()
            }
            .disabled(isRestoring || purchasingPlan != nil)
            .frame(minHeight: 44)

            if let privacyURL = URL(string: "https://getreaderpod.app/privacy") {
                Link("Privacy", destination: privacyURL)
                    .frame(minHeight: 44)
            }

            if let termsURL = URL(string: "https://getreaderpod.app/terms") {
                Link("Terms", destination: termsURL)
                    .frame(minHeight: 44)
            }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.white.opacity(0.76))
    }

    private var topBar: some View {
        HStack(alignment: .center) {
            // Left-aligned ReaderPod [PRO] lockup
            HStack(spacing: 10) {
                Image("BrandAppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text("ReaderPod")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                Text("PRO")
                    .font(.system(size: 12, weight: .heavy))
                    .tracking(0.8)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.white.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.72, green: 0.42, blue: 0.90),
                                        Color(red: 0.94, green: 0.38, blue: 0.66)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 1.5
                            )
                    )
            }

            Spacer()

            // Right-aligned Liquid Glass circular close button (>= 44x44pt hit target)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 36, height: 36)
                    .readerPodGlassCircle()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
    }

    @MainActor
    private func loadOfferings() async {
        offeringState = .loading
        LiveServicesManager.configureIfNeeded()

        guard Purchases.isConfigured else {
            offeringState = .unavailable("Check your connection or try again later.")
            return
        }

        do {
            let offerings = try await Purchases.shared.offerings()
            guard let current = offerings.current else {
                offeringState = .unavailable("Check your connection or try again.")
                return
            }

            let annualPackage = current.annual ?? current.availablePackages.first(where: { $0.packageType == .annual })
            let monthlyPackage = current.monthly ?? current.availablePackages.first(where: { $0.packageType == .monthly })

            // Fail-closed trial eligibility check: ONLY show introductory/trial copy when StoreKit confirms `.eligible`
            // (`.unknown` and `.ineligible` are treated as NOT eligible so returning users are never misled).
            let productIDs = [annualPackage, monthlyPackage].compactMap { $0?.storeProduct.productIdentifier }
            let eligibilityMap = await Purchases.shared.checkTrialOrIntroDiscountEligibility(productIdentifiers: productIDs)

            var builtPlans: [LoadedPlan] = []
            if let annual = annualPackage {
                let isTrialEligible = eligibilityMap[annual.storeProduct.productIdentifier]?.status == .eligible
                builtPlans.append(makeLoadedPlan(option: .annual, package: annual, monthlyReference: monthlyPackage, isTrialEligible: isTrialEligible))
            }
            if let monthly = monthlyPackage {
                let isTrialEligible = eligibilityMap[monthly.storeProduct.productIdentifier]?.status == .eligible
                builtPlans.append(makeLoadedPlan(option: .monthly, package: monthly, monthlyReference: nil, isTrialEligible: isTrialEligible))
            }

            if builtPlans.isEmpty {
                offeringState = .unavailable("Check your connection or try again.")
            } else {
                offeringState = .loaded(builtPlans)
            }
        } catch {
            offeringState = .unavailable("Check your connection or try again.")
        }
    }

    private func makeLoadedPlan(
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
            let caption = monthlyEquivalent.map { "\($0) / month · Billed annually" } ?? "Billed annually"
            return LoadedPlan(
                option: .annual,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: "/ year",
                billingCaption: caption,
                savingsBadge: savingsBadge,
                trialNote: trialNote
            )

        case .monthly:
            return LoadedPlan(
                option: .monthly,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: "/ month",
                billingCaption: "Billed monthly, cancel anytime",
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
        return "SAVE \(percentSaved)%"
    }

    private static func formattedTrialNote(for product: StoreProduct) -> String? {
        guard let intro = product.introductoryDiscount,
              intro.paymentMode == .freeTrial
        else {
            return nil
        }
        let value = intro.subscriptionPeriod.value
        let unitLabel: String
        switch intro.subscriptionPeriod.unit {
        case .day: unitLabel = value == 1 ? "day" : "days"
        case .week: unitLabel = value == 1 ? "week" : "weeks"
        case .month: unitLabel = value == 1 ? "month" : "months"
        case .year: unitLabel = value == 1 ? "year" : "years"
        @unknown default: unitLabel = "days"
        }
        return "Includes \(value)-\(unitLabel) free trial · Cancel anytime"
    }

    private func triggerSubscribe(for loadedPlan: LoadedPlan) {
        guard !isProEntitled, purchasingPlan == nil, !isRestoring else { return }
        purchasingPlan = loadedPlan.option
        Task { @MainActor in
            defer { purchasingPlan = nil }
            do {
                let result = try await Purchases.shared.purchase(package: loadedPlan.package)
                if result.userCancelled {
                    return
                }
                if !result.customerInfo.entitlements.active.isEmpty {
                    onActivatePro()
                } else {
                    feedbackAlertTitle = "Purchase Processing"
                    feedbackAlertMessage = "Your purchase completed, but your Pro entitlement isn't active yet. Tap Restore Purchase if it doesn't unlock shortly."
                    isPresentingFeedbackAlert = true
                }
            } catch {
                #if canImport(RevenueCat)
                if (error as? RevenueCat.ErrorCode) == .paymentPendingError ||
                    ((error as NSError).domain == RevenueCat.ErrorCode.errorDomain &&
                     (error as NSError).code == RevenueCat.ErrorCode.paymentPendingError.rawValue)
                {
                    feedbackAlertTitle = "Purchase Pending Approval"
                    feedbackAlertMessage = "Your purchase is pending approval (Ask to Buy). Pro will unlock automatically once approved."
                    isPresentingFeedbackAlert = true
                    return
                }
                #endif
                feedbackAlertTitle = "Purchase Failed"
                feedbackAlertMessage = error.localizedDescription
                isPresentingFeedbackAlert = true
            }
        }
    }

    private func triggerRestore() {
        guard purchasingPlan == nil, !isRestoring else { return }
        isRestoring = true
        Task { @MainActor in
            defer { isRestoring = false }
            do {
                let restored = try await LiveServicesManager.restoreProPurchases()
                if restored {
                    onActivatePro()
                    feedbackAlertTitle = "Purchases Restored"
                    feedbackAlertMessage = "Your ReaderPod Pro subscription is now active."
                } else {
                    feedbackAlertTitle = "No Active Subscription"
                    feedbackAlertMessage = "We didn't find an active ReaderPod Pro subscription for this App Store account."
                }
                isPresentingFeedbackAlert = true
            } catch {
                feedbackAlertTitle = "Restore Failed"
                feedbackAlertMessage = error.localizedDescription
                isPresentingFeedbackAlert = true
            }
        }
    }
}

private struct PaywallHeroPlanCard: View {
    let plan: ProPaywallView.PlanOption
    let headlinePrice: String
    let periodSuffix: String
    let billingCaption: String
    let savingsBadge: String?
    let trialNote: String?
    let isProEntitled: Bool
    let isPurchasing: Bool
    let anyPurchasing: Bool
    let onSubscribe: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Badge pill
            HStack(spacing: 6) {
                if plan.showsCrown {
                    Image(systemName: "crown.fill")
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(plan.badgeText)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.8)
            }
            .foregroundStyle(.white.opacity(0.86))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.10), in: Capsule())

            // Plan title
            Text(plan.title)
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.white)
                .padding(.top, 16)

            // 3 checkmark feature bullets
            VStack(alignment: .leading, spacing: 10) {
                ForEach(plan.highlights, id: \.self) { bullet in
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white.opacity(0.90))
                        Text(bullet)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
            }
            .padding(.top, 14)

            Spacer(minLength: 20)

            // Dynamic StoreKit price row + computed savings pill
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(headlinePrice)
                            .font(.system(size: 24, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                        Text(periodSuffix)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.80))
                    }

                    Text(billingCaption)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.70))
                }

                Spacer()

                if let savings = savingsBadge {
                    Text(savings)
                        .font(.system(size: 11, weight: .heavy))
                        .tracking(0.4)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            Color(red: 0.90, green: 0.30, blue: 0.62),
                            in: Capsule()
                        )
                }
            }

            // In-card full-width Subscribe pill
            Button(action: onSubscribe) {
                Group {
                    if isPurchasing {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text(isProEntitled ? "ReaderPod Pro Active" : "Subscribe")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(
                                isProEntitled
                                    ? Color.white.opacity(0.75)
                                    : Color(uiColor: .systemBackground)
                            )
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(
                    (!isPurchasing && !isProEntitled) ? Color.primary : Color(uiColor: .tertiarySystemFill),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(isProEntitled || anyPurchasing)
            .padding(.top, 16)

            if let trialNote {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.caption)
                    Text(trialNote)
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.white.opacity(0.78))
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            }
        }
        .padding(20)
        .frame(minHeight: 322, alignment: .topLeading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

#Preview {
    ProPaywallView(isProEntitled: false, onActivatePro: {}, onDismiss: {})
}

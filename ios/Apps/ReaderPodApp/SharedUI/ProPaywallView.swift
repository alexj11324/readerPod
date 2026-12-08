import ReaderPodShaders
import RevenueCat
import SwiftUI

/// Grok-inspired obsidian monochrome Pro Paywall with GPU-native `@paper-design/shaders`
/// silver Liquid Metal `PRO` badge, continuous auto-scrolling publication marquee,
/// unified 5-benefit obsidian feature card, side-by-side Annual / Monthly plan selector,
/// live StoreKit 2 / RevenueCat pricing (zero hardcoded prices), fail-closed trial eligibility,
/// and App Store Guideline 3.1.2(c) auto-renewal + Restore · Privacy · Terms compliance.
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
        let savingsBadge: String?
        let trialNote: String?

        var id: String { option.id }
    }

    private enum OfferingLoadState {
        case loading
        case loaded([LoadedPlan])
        case unavailable(String)
    }

    private struct ProBenefit: Identifiable {
        let id: String
        let icon: String
        let title: String
        let subtitle: String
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
    @Namespace private var planSlideNamespace
    @State private var offeringState: OfferingLoadState = .loading
    @State private var selectedPlan: PlanOption = .annual
    @State private var planTrackWidth: CGFloat = 320
    @State private var purchasingPlan: PlanOption? = nil
    @State private var isRestoring: Bool = false
    @State private var isShowingComparisonSheet: Bool = false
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

    private let proBenefits: [ProBenefit] = [
        ProBenefit(
            id: "tts",
            icon: "waveform",
            title: "Ultra-realistic AI narration",
            subtitle: "Listen to any article with studio neural voices"
        ),
        ProBenefit(
            id: "coreader",
            icon: "sparkles",
            title: "AI Co-Reader & grounded citations",
            subtitle: "Ask questions anchored to exact paragraphs"
        ),
        ProBenefit(
            id: "translate",
            icon: "globe",
            title: "Instant bilingual translation",
            subtitle: "Read global essays side-by-side in 10+ languages"
        ),
        ProBenefit(
            id: "transcripts",
            icon: "mic.fill",
            title: "Podcast & YouTube transcripts",
            subtitle: "Full synced transcripts with tap-to-seek audio"
        ),
        ProBenefit(
            id: "sync",
            icon: "books.vertical",
            title: "Unlimited highlights & sync",
            subtitle: "Export notes to Readwise, Notion, and Obsidian"
        )
    ]

    private let comparisonRows: [ComparisonRow] = [
        ComparisonRow(feature: "Unlimited saves", inFree: true, inPro: true),
        ComparisonRow(feature: "Offline reader mode", inFree: true, inPro: true),
        ComparisonRow(feature: "Tags & folders", inFree: true, inPro: true),
        ComparisonRow(feature: "Studio AI text to speech", inFree: false, inPro: true),
        ComparisonRow(feature: "AI Co-Reader with citations", inFree: false, inPro: true),
        ComparisonRow(feature: "Bilingual parallel translation", inFree: false, inPro: true),
        ComparisonRow(feature: "Podcast & YouTube transcripts", inFree: false, inPro: true),
        ComparisonRow(feature: "Tailored recommendations", inFree: false, inPro: true),
        ComparisonRow(feature: "Highlights & annotations", inFree: false, inPro: true),
        ComparisonRow(feature: "Newsletter & RSS sync", inFree: false, inPro: true),
        ComparisonRow(feature: "Readwise / Notion / Obsidian export", inFree: false, inPro: true)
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

    private var activeLoadedPlan: LoadedPlan? {
        guard case .loaded(let plans) = offeringState else { return nil }
        return plans.first(where: { $0.option == selectedPlan }) ?? plans.first
    }

    public var body: some View {
        ZStack {
            // Pure obsidian monochrome canvas with restrained silver-graphite ambient dithering at top
            Color(red: 0.035, green: 0.035, blue: 0.042)
                .ignoresSafeArea()

            // Ambient silver-starlight glow + full-height subtle dithering behind the smoked glass cards
            // so real iOS 26 Liquid Glass has visible depth and specular edge refraction (Grok look)
            PaperDitheringView(
                colorBack: Color(red: 0.035, green: 0.035, blue: 0.042),
                colorFront: Color(red: 0.80, green: 0.83, blue: 0.90),
                shape: .simplex,
                type: .bayer8x8,
                pixelSize: 2.2,
                scale: 0.78,
                speed: reduceMotion ? 0.0 : 0.12
            )
            .opacity(0.26)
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
                    Color(red: 0.72, green: 0.76, blue: 0.86).opacity(0.22),
                    Color(red: 0.46, green: 0.50, blue: 0.62).opacity(0.08),
                    Color.clear
                ],
                center: UnitPoint(x: 0.5, y: 0.34),
                startRadius: 20,
                endRadius: 340
            )
            .ignoresSafeArea()
            .allowsHitTesting(false)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 18) {
                    brandHeader
                        .padding(.horizontal, 20)
                        .padding(.top, 14)

                    ContinuousPressMarquee(
                        wordmarks: marqueeWordmarks,
                        isAnimated: !reduceMotion
                    )

                    // Editorial Headline
                    VStack(spacing: 6) {
                        Text("Read & listen without limits")
                            .font(.custom("NewsreaderRoman-Bold", size: 30, relativeTo: .title))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineSpacing(2)

                        if let trialNote = activeLoadedPlan?.trialNote {
                            Text(trialNote)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color(red: 0.80, green: 0.82, blue: 0.88))
                        } else {
                            Text("Everything you need to read deeper, faster.")
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.58))
                        }
                    }
                    .padding(.horizontal, 24)

                    // Grok-style Single Obsidian Benefits Card
                    benefitsCard
                        .padding(.horizontal, 20)

                    // Grok-style Side-by-Side 2-Column Plan Picker + Solid White CTA
                    pricingSection
                        .padding(.horizontal, 20)

                    // Guideline 3.1.2(c) Auto-renewal + Legal + Compare
                    footerSection
                        .padding(.horizontal, 24)
                        .padding(.bottom, 28)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await loadOfferings()
        }
        .sheet(isPresented: $isShowingComparisonSheet) {
            comparisonMatrixSheet
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .alert(feedbackAlertTitle, isPresented: $isPresentingFeedbackAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(feedbackAlertMessage)
        }
    }

    // MARK: - Brand Header with GPU Silver Liquid Metal PRO Tag

    private var brandHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image("BrandAppIcon")
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(.white.opacity(0.16), lineWidth: 0.5)
                    )
                    .accessibilityHidden(true)

                Text("ReaderPod")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(.white)

                LiquidMetalProBadge(label: "PRO", isAnimated: !reduceMotion)
            }

            Spacer()

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.90))
                    .frame(width: 36, height: 36)
                    .readerPodGlassCircle()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
    }

    // MARK: - Unified Grok-Style Feature Card

    private var benefitsCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            ForEach(proBenefits) { benefit in
                HStack(alignment: .center, spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 36, height: 36)
                        Image(systemName: benefit.icon)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(benefit.title)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(benefit.subtitle)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.56))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.white.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .readerPodGlassRoundedRect(cornerRadius: 24, interactive: false)
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [.white.opacity(0.30), .white.opacity(0.08), .white.opacity(0.16)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
        )
        .shadow(color: .black.opacity(0.42), radius: 18, y: 8)
    }

    // MARK: - Side-by-Side 2-Column Plan Selector & Primary CTA

    @ViewBuilder
    private var pricingSection: some View {
        switch offeringState {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                    .tint(.white)
                Text("Loading App Store plans…")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.60))
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 150)
            .background(
                Color(red: 0.082, green: 0.084, blue: 0.095),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
            )

        case .unavailable(let reason):
            VStack(spacing: 12) {
                Text("Subscription Plans Unavailable")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.62))
                    .multilineTextAlignment(.center)
                Button {
                    Task { await loadOfferings() }
                } label: {
                    Text("Try Again")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 20)
                        .frame(minHeight: 40)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(
                Color(red: 0.082, green: 0.084, blue: 0.095),
                in: RoundedRectangle(cornerRadius: 20, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
            )

        case .loaded(let plans):
            VStack(spacing: 14) {
                // Interactive drag-to-slide 2-column Liquid Glass selector (Grok layout)
                HStack(spacing: 6) {
                    ForEach(plans) { plan in
                        planTile(plan)
                    }
                }
                .padding(5)
                .background(
                    Color.white.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .readerPodGlassRoundedRect(cornerRadius: 20, interactive: true)
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.28), .white.opacity(0.08), .white.opacity(0.14)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1
                        )
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
                    if w > 1 { planTrackWidth = w }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 10)
                        .onChanged { value in
                            guard purchasingPlan == nil, !isRestoring, plans.count == 2 else { return }
                            let target: PlanOption = value.location.x < (planTrackWidth / 2.0) ? plans[0].option : plans[1].option
                            if selectedPlan != target {
                                withAnimation(.spring(duration: 0.34, bounce: 0.18)) {
                                    selectedPlan = target
                                }
                            }
                        }
                )
                .sensoryFeedback(.selection, trigger: selectedPlan)

                if let activePlan = activeLoadedPlan {
                    let isPurchasing = purchasingPlan != nil
                    Button {
                        Task { await purchase(activePlan) }
                    } label: {
                        HStack(spacing: 8) {
                            if isPurchasing {
                                ProgressView()
                                    .tint(.black)
                            }
                            Text(
                                isProEntitled
                                    ? "ReaderPod Pro Active"
                                    : (activePlan.trialNote != nil ? "Start Free Trial" : "Continue")
                            )
                            .font(.system(size: 17, weight: .semibold))
                        }
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(.white, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isProEntitled || purchasingPlan != nil || isRestoring)
                    .opacity(isProEntitled ? 0.72 : 1.0)
                }
            }
        }
    }

    private func planTile(_ plan: LoadedPlan) -> some View {
        let isSelected = selectedPlan == plan.option
        return Button {
            withAnimation(.spring(duration: 0.34, bounce: 0.18)) {
                selectedPlan = plan.option
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(plan.option.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.60))

                    Spacer(minLength: 2)

                    if let savings = plan.savingsBadge {
                        Text(savings)
                            .font(.system(size: 10, weight: .bold))
                            .tracking(0.3)
                            .foregroundStyle(.black)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                LinearGradient(
                                    colors: [Color(red: 0.95, green: 0.96, blue: 0.99), Color(red: 0.76, green: 0.79, blue: 0.86)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                in: Capsule()
                            )
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(plan.headlinePrice)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.74))
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)

                    Text(plan.periodSuffix)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.54))
                        .lineLimit(1)
                }

                Text(plan.subCaption)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.48))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .fill(Color.white.opacity(0.11))
                        .overlay(
                            RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .strokeBorder(
                                    LinearGradient(
                                        colors: [.white.opacity(0.68), .white.opacity(0.18), .white.opacity(0.42)],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    lineWidth: 1.25
                                )
                        )
                        .matchedGeometryEffect(id: "activePlanGlass", in: planSlideNamespace)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(purchasingPlan != nil || isRestoring)
        .accessibilityLabel("\(plan.option.title), \(plan.headlinePrice) \(plan.periodSuffix)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    // MARK: - Footer (Guideline 3.1.2(c) Disclosure + Legal + Full Comparison)

    private var footerSection: some View {
        VStack(spacing: 12) {
            if let plan = activeLoadedPlan {
                Text("Renews at \(plan.headlinePrice) \(plan.periodSuffix) unless canceled at least 24 hours before the end of the current period. Manage anytime in App Store Settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.46))
                    .multilineTextAlignment(.center)
            } else {
                Text("Subscriptions automatically renew unless canceled at least 24 hours before the end of the current period. Manage or cancel anytime in App Store Account Settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.46))
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 18) {
                Button {
                    Task { await restorePurchases() }
                } label: {
                    Text(isRestoring ? "Restoring…" : "Restore Purchase")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.74))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRestoring || purchasingPlan != nil)

                if let privacyURL = URL(string: "https://getreaderpod.app/privacy") {
                    Link(destination: privacyURL) {
                        Text("Privacy")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.74))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }

                if let termsURL = URL(string: "https://getreaderpod.app/terms") {
                    Link(destination: termsURL) {
                        Text("Terms")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.74))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                }
            }

            Button {
                isShowingComparisonSheet = true
            } label: {
                Text("Compare Free vs Pro")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.62))
                    .padding(.horizontal, 14)
                    .frame(minHeight: 32)
                    .background(Color.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Full Comparison Sheet

    private var comparisonMatrixSheet: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Feature")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer()
                        Text("Free")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(width: 56)
                        Text("Pro")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 56)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)

                    Divider().overlay(Color.white.opacity(0.12))

                    ForEach(Array(comparisonRows.enumerated()), id: \.element.id) { index, row in
                        HStack {
                            Text(row.feature)
                                .font(.subheadline)
                                .foregroundStyle(.white.opacity(0.90))
                            Spacer()
                            Image(systemName: row.inFree ? "checkmark" : "minus")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(row.inFree ? .white.opacity(0.72) : .white.opacity(0.24))
                                .frame(width: 56)
                            Image(systemName: row.inPro ? "checkmark" : "minus")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 56)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 13)

                        if index < comparisonRows.count - 1 {
                            Divider().overlay(Color.white.opacity(0.08)).padding(.leading, 18)
                        }
                    }
                }
                .background(
                    Color(red: 0.082, green: 0.084, blue: 0.095),
                    in: RoundedRectangle(cornerRadius: 20, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.75)
                )
                .padding(18)
            }
            .background(Color(red: 0.035, green: 0.035, blue: 0.042).ignoresSafeArea())
            .navigationTitle("Free vs Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { isShowingComparisonSheet = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - RevenueCat Offerings & Purchase Flow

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
            let caption = monthlyEquivalent.map { "\($0)/mo" } ?? "Billed annually"
            return LoadedPlan(
                option: .annual,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: "/yr",
                subCaption: caption,
                savingsBadge: savingsBadge,
                trialNote: trialNote
            )

        case .monthly:
            return LoadedPlan(
                option: .monthly,
                package: package,
                headlinePrice: package.localizedPriceString,
                periodSuffix: "/mo",
                subCaption: "Cancel anytime",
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
        let unit = intro.subscriptionPeriod.unit
        let value = intro.subscriptionPeriod.value
        let unitLabel: String
        switch unit {
        case .day: unitLabel = value == 1 ? "day" : "days"
        case .week: unitLabel = value == 1 ? "week" : "weeks"
        case .month: unitLabel = value == 1 ? "month" : "months"
        case .year: unitLabel = value == 1 ? "year" : "years"
        @unknown default: unitLabel = "days"
        }
        return "Try free for \(value) \(unitLabel)"
    }

    @MainActor
    private func purchase(_ plan: LoadedPlan) async {
        purchasingPlan = plan.option
        defer { purchasingPlan = nil }

        do {
            let result = try await Purchases.shared.purchase(package: plan.package)
            if result.userCancelled {
                return
            }
            if !result.customerInfo.entitlements.active.isEmpty {
                onActivatePro()
            } else {
                feedbackAlertTitle = "Purchase Pending"
                feedbackAlertMessage = "Your App Store purchase is awaiting approval or confirmation."
                isPresentingFeedbackAlert = true
            }
        } catch {
            feedbackAlertTitle = "Purchase Failed"
            feedbackAlertMessage = error.localizedDescription
            isPresentingFeedbackAlert = true
        }
    }

    @MainActor
    private func restorePurchases() async {
        isRestoring = true
        defer { isRestoring = false }

        do {
            let active = try await LiveServicesManager.restoreProPurchases()
            if active {
                onActivatePro()
            } else {
                feedbackAlertTitle = "No Active Subscription"
                feedbackAlertMessage = "No active ReaderPod Pro subscription was found for this Apple ID."
                isPresentingFeedbackAlert = true
            }
        } catch {
            feedbackAlertTitle = "Restore Failed"
            feedbackAlertMessage = error.localizedDescription
            isPresentingFeedbackAlert = true
        }
    }
}

// MARK: - Smooth 60fps Auto-Scrolling Press Marquee

private struct ContinuousPressMarquee: View {
    let wordmarks: [(asset: String, height: CGFloat)]
    let isAnimated: Bool

    @State private var singleTrackWidth: CGFloat = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimated)) { context in
            let speed: CGFloat = 32.0 // points per second
            let elapsed = context.date.timeIntervalSinceReferenceDate
            let offset: CGFloat = {
                guard isAnimated, singleTrackWidth > 1 else { return 0 }
                let raw = CGFloat(elapsed) * speed
                return -raw.truncatingRemainder(dividingBy: singleTrackWidth)
            }()

            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .overlay(alignment: .leading) {
                    HStack(spacing: 0) {
                        wordmarkRow
                            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                                if width > 1 { singleTrackWidth = width }
                            }
                        wordmarkRow
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: offset)
                }
                .clipped()
        }
        .frame(height: 28)
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .white, location: 0.10),
                    .init(color: .white, location: 0.90),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
        .accessibilityHidden(true)
    }

    private var wordmarkRow: some View {
        HStack(spacing: 34) {
            ForEach(Array(wordmarks.enumerated()), id: \.offset) { _, mark in
                Image(mark.asset)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: mark.height)
                    .foregroundStyle(.white.opacity(0.68))
            }
        }
        .padding(.trailing, 34)
    }
}

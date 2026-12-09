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
    @State private var offeringState: OfferingLoadState = .loading
    @State private var selectedPlan: PlanOption = .annual
    @State private var planTrackWidth: CGFloat = 0
    @State private var purchasingPlan: PlanOption? = nil
    @State private var isRestoring: Bool = false
    @State private var isShowingComparisonSheet: Bool = false
    private enum PaywallRetryAction {
        case purchase(LoadedPlan)
        case restore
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

    private let proBenefits: [ProBenefit] = [
        ProBenefit(
            id: "tts",
            icon: "waveform",
            title: "Natural Audio Voices",
            subtitle: "Listen to articles in 75+ languages with lifelike narration."
        ),
        ProBenefit(
            id: "ai",
            icon: "text.alignleft",
            title: "Folio AI Summaries & Q&A",
            subtitle: "Ask Folio questions, get key takeaways, and cite exact passages."
        ),
        ProBenefit(
            id: "translate",
            icon: "globe",
            title: "Side-by-Side Translation",
            subtitle: "Read original and translated text together as you scroll."
        ),
        ProBenefit(
            id: "transcripts",
            icon: "mic",
            title: "Podcast & Video Transcripts",
            subtitle: "Read along with synced transcripts and tap any line to jump."
        ),
        ProBenefit(
            id: "sync",
            icon: "highlighter",
            title: "Unlimited Highlights & Exports",
            subtitle: "Save highlights and notes, and take them anywhere."
        )
    ]

    private let comparisonRows: [ComparisonRow] = [
        ComparisonRow(feature: "Offline reading", inFree: true, inPro: true),
        ComparisonRow(feature: "Tags, feeds & newsletters", inFree: true, inPro: true),
        ComparisonRow(feature: "Natural audio voices", inFree: false, inPro: true),
        ComparisonRow(feature: "Studio AI voices & monthly AI allowance", inFree: false, inPro: true),
        ComparisonRow(feature: "Side-by-side translation", inFree: false, inPro: true),
        ComparisonRow(feature: "Folio AI Q&A with passage quotes", inFree: false, inPro: true),
        ComparisonRow(feature: "Podcast & video transcripts", inFree: false, inPro: true),
        ComparisonRow(feature: "Unlimited highlights & exports", inFree: false, inPro: true)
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
                    VStack(spacing: DesignTokens.Spacing.sm) {
                        Text("Read and listen to articles you save from")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.white.opacity(0.70))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, DesignTokens.Spacing.xl)

                        ContinuousPressMarquee(
                            wordmarks: marqueeWordmarks,
                            isAnimated: !reduceMotion
                        )
                    }

                    // Editorial Headline
                    VStack(spacing: DesignTokens.Spacing.xs) {
                        Text("Get the most out of every article")
                            .font(DesignTokens.Typography.editorialTitle(size: 30))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineSpacing(2)

                        if let trialNote = activeLoadedPlan?.trialNote {
                            Text(trialNote)
                                .font(DesignTokens.Typography.subheadlineMedium)
                                .foregroundStyle(.white.opacity(0.84))
                        } else {
                            Text("Natural voices, instant translation, and AI reading tools.")
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(.white.opacity(0.76))
                        }
                    }
                    .padding(.horizontal, DesignTokens.Spacing.xxl)

                    // Grok-style Single Obsidian Benefits Card
                    benefitsCard
                        .padding(.horizontal, DesignTokens.Spacing.xl)

                    comparePlansButton
                        .padding(.bottom, DesignTokens.Spacing.lg)
                }
                .padding(.top, DesignTokens.Spacing.xs)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                topHeaderBar
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                pinnedBottomDock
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
            if let retryAction = pendingRetryAction {
                Button("Try Again") {
                    pendingRetryAction = nil
                    Task {
                        switch retryAction {
                        case .purchase(let plan):
                            await purchase(plan)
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

    // MARK: - Unified Grok-Style Feature Card

    private var benefitsCard: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            ForEach(proBenefits) { benefit in
                HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 36, height: 36)
                        Image(systemName: benefit.icon)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(benefit.title)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white)
                        Text(benefit.subtitle)
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(.white.opacity(0.76))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .fill(DesignTokens.Colors.obsidianSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
        )
        .shadow(color: .black.opacity(0.42), radius: 18, y: 8)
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

    private func planSelectorContainer(_ plans: [LoadedPlan]) -> some View {
        planSelectorTrack(plans)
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

                if let savings = plan.savingsBadge {
                    Text(savings)
                        .font(DesignTokens.Typography.badge)
                        .tracking(0.3)
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .padding(.vertical, DesignTokens.Spacing.xs)
                        .background(
                            LinearGradient(
                                colors: [.white, .white.opacity(0.82)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: Capsule()
                        )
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
                                        ? "Start Free Trial"
                                        : "Subscribe for \(activePlan.headlinePrice)\(activePlan.periodSuffix)"
                                )
                        )
                        .font(DesignTokens.Typography.cardTitle)
                    }
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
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
                .disabled(isRestoring || purchasingPlan != nil)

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

    private var comparePlansButton: some View {
        Button {
            isShowingComparisonSheet = true
        } label: {
            Text("Compare Free vs Pro")
                .font(DesignTokens.Typography.captionSemibold)
                .foregroundStyle(.white.opacity(0.76))
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .frame(minHeight: 44)
                .background(Color.white.opacity(0.08), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Full Comparison Sheet

    private var comparisonMatrixSheet: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: 0) {
                    HStack {
                        Text("Feature")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer()
                        Text("Free")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(width: 56)
                        Text("Pro")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white)
                            .frame(width: 56)
                    }
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .padding(.vertical, DesignTokens.Spacing.md)

                    Divider().overlay(Color.white.opacity(0.12))

                    ForEach(Array(comparisonRows.enumerated()), id: \.element.id) { index, row in
                        HStack {
                            Text(row.feature)
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(.white.opacity(0.90))
                            Spacer()
                            Image(systemName: row.inFree ? "checkmark" : "minus")
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(row.inFree ? .white.opacity(0.72) : .white.opacity(0.24))
                                .frame(width: 56)
                            Image(systemName: row.inPro ? "checkmark" : "minus")
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(.white)
                                .frame(width: 56)
                        }
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.vertical, DesignTokens.Spacing.md)

                        if index < comparisonRows.count - 1 {
                            Divider()
                                .overlay(Color.white.opacity(0.08))
                                .padding(.leading, DesignTokens.Spacing.lg)
                        }
                    }
                }
                .background(
                    DesignTokens.Colors.obsidianSurface,
                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
                )
                .padding(DesignTokens.Spacing.lg)
            }
            .background(DesignTokens.Colors.obsidianCanvas.ignoresSafeArea())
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
            offeringState = .unavailable("Check your connection and try again.")
            return
        }

        do {
            let offerings = try await Purchases.shared.offerings()
            guard let current = offerings.current else {
                offeringState = .unavailable("Check your connection and try again.")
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
                offeringState = .unavailable("Check your connection and try again.")
            } else {
                offeringState = .loaded(builtPlans)
            }
        } catch {
            offeringState = .unavailable("Check your connection and try again.")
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
            let caption = monthlyEquivalent.map { "\($0)/mo" } ?? "Billed yearly"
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
                subCaption: "Billed monthly",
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
        return "Save \(percentSaved)%"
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
                pendingRetryAction = nil
                onActivatePro()
            } else {
                pendingRetryAction = nil
                feedbackAlertTitle = "Purchase Pending"
                feedbackAlertMessage = "Your App Store purchase is awaiting approval or confirmation."
                isPresentingFeedbackAlert = true
            }
        } catch {
            pendingRetryAction = .purchase(plan)
            feedbackAlertTitle = "Purchase Failed"
            feedbackAlertMessage = "Couldn’t complete your purchase. Check your connection and try again."
            isPresentingFeedbackAlert = true
        }
    }

    @MainActor
    private func restorePurchases() async {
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
            feedbackAlertMessage = "Couldn’t restore your purchases. Check your connection and try again."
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
        HStack(spacing: DesignTokens.Spacing.xxxl) {
            ForEach(Array(wordmarks.enumerated()), id: \.offset) { _, mark in
                Image(mark.asset)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: mark.height)
                    .foregroundStyle(.white.opacity(0.68))
            }
        }
        .padding(.trailing, DesignTokens.Spacing.xxxl)
    }
}

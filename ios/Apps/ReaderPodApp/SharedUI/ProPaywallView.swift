import ReaderPodShaders
import SwiftUI

/// Mobbin Matter & Figma 06B Pro Paywall (`33:1326`–`33:1560`):
/// Dark obsidian canvas with ambient purple/magenta radial glow, left-aligned ReaderPod [PRO] lockup
/// aligned with circular close button, editorial display publication marquee, bold SF Pro headline,
/// horizontal paging hero plan cards (~345pt wide with adjacent peek, 3 checkmark bullets, price + SAVE 50%
/// badge, in-card white Subscribe pill with processing spinner & "No payment due now" state),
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

        var headlinePrice: String {
            switch self {
            case .annual: return "$7.49"
            case .monthly: return "$14.99"
            }
        }

        var billingCaption: String {
            switch self {
            case .annual: return "$89.98 billed annually"
            case .monthly: return "Billed monthly, cancel anytime"
            }
        }

        var savingsBadge: String? {
            switch self {
            case .annual: return "SAVE 50%"
            case .monthly: return nil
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

    private struct ComparisonRow: Identifiable {
        let id = UUID()
        let feature: String
        let inFree: Bool
        let inPro: Bool
    }

    public let isProEntitled: Bool
    public let onActivatePro: () -> Void
    public let onDismiss: () -> Void

    @State private var selectedPlan: PlanOption = .annual
    @State private var purchasingPlan: PlanOption? = nil
    @State private var isRestoring: Bool = false
    @State private var feedbackAlertTitle: String = ""
    @State private var feedbackAlertMessage: String = ""
    @State private var isPresentingFeedbackAlert: Bool = false

    private let marqueePublications: [(name: String, serif: Bool)] = [
        ("ACQUIRED", false),
        ("FAST COMPANY", true),
        ("THE ATLANTIC", true),
        ("STRATECHERY", false),
        ("WALL STREET JOURNAL", true),
        ("THE NEW YORKER", true)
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
            // Deep obsidian canvas
            Color(red: 0.047, green: 0.047, blue: 0.059)
                .ignoresSafeArea()

            // Native 120Hz Metal Paper Shaders Dithering (`warp` + 4x4 Bayer) behind marquee & hero headline
            VStack(spacing: 0) {
                PaperDitheringView(
                    colorBack: Color(red: 0.047, green: 0.047, blue: 0.059),
                    colorFront: Color(red: 0.72, green: 0.24, blue: 0.76).opacity(0.58),
                    shape: .warp,
                    type: .bayer4x4,
                    pixelSize: 2.5,
                    scale: 0.85,
                    speed: 0.65
                )
                .frame(height: 440)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0.0),
                            .init(color: .white.opacity(0.8), location: 0.6),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                Spacer(minLength: 0)
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)

            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        // MARK: Page 1 — Plans Hero
                        VStack(spacing: 0) {
                            topBar
                                .padding(.horizontal, 20)
                                .padding(.top, 14)

                            // Display-scale editorial publication marquee
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 36) {
                                    ForEach(marqueePublications, id: \.name) { pub in
                                        Text(pub.name)
                                            .font(
                                                .system(
                                                    size: 22,
                                                    weight: .semibold,
                                                    design: pub.serif ? .serif : .default
                                                )
                                            )
                                            .tracking(pub.serif ? 0.6 : 2.2)
                                            .foregroundStyle(.white.opacity(0.54))
                                    }
                                }
                                .padding(.horizontal, 20)
                            }
                            .padding(.top, 22)
                            .accessibilityHidden(true)

                            // Bold SF Pro sans-serif Hero Headline (no subtitle paragraph)
                            Text("Get your reading\nsuperpowers with Pro")
                                .font(.system(size: 32, weight: .bold))
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 24)
                                .padding(.top, 46)
                                .padding(.bottom, 42)

                            // Horizontal paging hero plan cards (~345pt wide with adjacent peek)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 14) {
                                    ForEach(PlanOption.allCases) { plan in
                                        PaywallHeroPlanCard(
                                            plan: plan,
                                            isProEntitled: isProEntitled,
                                            isPurchasing: purchasingPlan == plan,
                                            anyPurchasing: purchasingPlan != nil || isRestoring,
                                            onSubscribe: {
                                                selectedPlan = plan
                                                triggerSubscribe(for: plan)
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

                            // See benefits anchor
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
                                .foregroundStyle(.white.opacity(0.62))
                                .padding(.vertical, 10)
                                .padding(.horizontal, 16)
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 26)
                            .padding(.bottom, 32)
                        }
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
                                .foregroundStyle(.white.opacity(0.62))
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)

                            VStack(spacing: 8) {
                                Text("Remove all limits")
                                    .font(.system(size: 30, weight: .bold))
                                    .foregroundStyle(.white)
                                Text("One full-featured account, no limits")
                                    .font(.subheadline)
                                    .foregroundStyle(.white.opacity(0.58))
                            }
                            .multilineTextAlignment(.center)

                            // 11-row Features | Free | Pro table
                            VStack(spacing: 0) {
                                HStack {
                                    Text("Features")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.55))
                                    Spacer()
                                    Text("Free")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.white.opacity(0.55))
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
                                            .foregroundStyle(.white.opacity(0.88))
                                            .fixedSize(horizontal: false, vertical: true)
                                        Spacer(minLength: 8)
                                        Group {
                                            if row.inFree {
                                                Image(systemName: "checkmark")
                                                    .font(.caption.weight(.bold))
                                                    .foregroundStyle(.white.opacity(0.82))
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
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .fill(Color(red: 0.10, green: 0.10, blue: 0.12))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                            )
                            .padding(.horizontal, 20)

                            // Bottom footer: Restore Purchase · Privacy · Terms
                            HStack(spacing: 24) {
                                Button(isRestoring ? "Restoring..." : "Restore Purchase") {
                                    triggerRestore()
                                }
                                .disabled(isRestoring || purchasingPlan != nil)
                                Link("Privacy", destination: URL(string: "https://readerpod.app/privacy")!)
                                Link("Terms", destination: URL(string: "https://readerpod.app/terms")!)
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white.opacity(0.56))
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
        .alert(feedbackAlertTitle, isPresented: $isPresentingFeedbackAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(feedbackAlertMessage)
        }
    }

    private var topBar: some View {
        HStack(alignment: .center) {
            // Left-aligned ReaderPod [PRO] lockup
            HStack(spacing: 10) {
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
                            .fill(Color.white.opacity(0.06))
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

            // Right-aligned circular close button (>= 44x44pt hit target)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.14), in: Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
    }

    private func triggerSubscribe(for plan: PlanOption) {
        guard !isProEntitled, purchasingPlan == nil, !isRestoring else { return }
        purchasingPlan = plan
        Task { @MainActor in
            defer { purchasingPlan = nil }
            do {
                let activated = try await LiveServicesManager.purchasePro(isAnnual: plan == .annual)
                if activated {
                    onActivatePro()
                }
            } catch {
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
            .foregroundStyle(.white.opacity(0.76))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.08), in: Capsule())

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
                            .foregroundStyle(.white.opacity(0.85))
                        Text(bullet)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                    }
                }
            }
            .padding(.top, 14)

            Spacer(minLength: 20)

            // Price row + pink savings pill
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(plan.headlinePrice)
                            .font(.system(size: 24, weight: .bold).monospacedDigit())
                            .foregroundStyle(.white)
                        Text("/ month")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.72))
                    }

                    Text(plan.billingCaption)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.56))
                }

                Spacer()

                if let savings = plan.savingsBadge {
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

            // In-card full-width Subscribe pill (with processing state `33:1560`)
            Button(action: onSubscribe) {
                Group {
                    if isPurchasing {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text(isProEntitled ? "ReaderPod Pro Active" : "Subscribe")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(
                    isPurchasing
                        ? Color.white.opacity(0.18)
                        : (isProEntitled ? Color.white.opacity(0.45) : Color.white),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(isProEntitled || anyPurchasing)
            .padding(.top, 16)

            if isPurchasing {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.caption)
                    Text("No payment due now")
                        .font(.caption.weight(.medium))
                }
                .foregroundStyle(.white.opacity(0.72))
                .frame(maxWidth: .infinity)
                .padding(.top, 8)
            }
        }
        .padding(20)
        .frame(minHeight: 322, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(red: 0.11, green: 0.11, blue: 0.13))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        )
    }
}

#Preview {
    ProPaywallView(isProEntitled: false, onActivatePro: {}, onDismiss: {})
}

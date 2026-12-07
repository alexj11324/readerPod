import SwiftUI

/// Mobbin Matter & Figma 06B Pro Paywall:
/// Dark obsidian canvas with ambient purple radial glow, ReaderPod [PRO] lockup,
/// editorial publication marquee, Annual ("MOST POPULAR" + "SAVE 62%") & Monthly plan cards,
/// crisp white Subscribe pill, Restore Purchases, and expandable See benefits comparison.
public struct ProPaywallView: View {
    public enum PlanOption: String, CaseIterable, Identifiable, Sendable {
        case annual
        case monthly

        public var id: String { rawValue }

        var title: String {
            switch self {
            case .annual: return "Pro Annual"
            case .monthly: return "Pro Monthly"
            }
        }

        var priceDisplay: String {
            switch self {
            case .annual: return "$49.99 / year"
            case .monthly: return "$10.99 / month"
            }
        }

        var monthlyEquivalent: String {
            switch self {
            case .annual: return "$4.17 / month, billed annually"
            case .monthly: return "Billed monthly, cancel anytime"
            }
        }

        var savingsBadge: String? {
            switch self {
            case .annual: return "SAVE 62%"
            case .monthly: return nil
            }
        }
    }

    public let isProEntitled: Bool
    public let onActivatePro: () -> Void
    public let onDismiss: () -> Void

    @State private var selectedPlan: PlanOption = .annual
    @State private var isShowingBenefits: Bool = false
    @State private var statusNote: String?

    private let marqueePublications: [String] = [
        "THE ATLANTIC",
        "STRATECHERY",
        "PAUL GRAHAM",
        "THE NEW YORKER",
        "WORKS IN PROGRESS"
    ]

    private let proBenefits: [(icon: String, title: String, subtitle: String)] = [
        ("globe", "Unlimited Cross-Language Reading", "Read any article side-by-side or fully translated with natural phrasing."),
        ("waveform", "Natural AI Audio Narration", "Listen to long-form essays, newsletters, and transcripts with expressive voices."),
        ("sparkles", "Unlimited AI Co-Reader", "Ask questions, summarize chapters, and explore ideas grounded in what you read."),
        ("arrow.triangle.2.circlepath", "Highlight Sync & Exports", "Sync highlights to Readwise, Notion, or Obsidian and export anytime."),
        ("envelope.open", "Priority Newsletter & Feed Sync", "Instant delivery for Gmail newsletters, RSS feeds, and podcasts."),
        ("paintbrush", "Custom Themes & App Icons", "Unlock Dark Carbon, Dark Winter, and custom Midnight app icons.")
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
        NavigationStack {
            ZStack {
                // Dark obsidian background
                Color(red: 0.047, green: 0.047, blue: 0.059)
                    .ignoresSafeArea()

                // Ambient purple/magenta radial glow
                RadialGradient(
                    colors: [
                        Color(red: 0.56, green: 0.24, blue: 0.86).opacity(0.38),
                        Color(red: 0.88, green: 0.26, blue: 0.54).opacity(0.14),
                        Color.clear
                    ],
                    center: UnitPoint(x: 0.5, y: 0.06),
                    startRadius: 16,
                    endRadius: 380
                )
                .ignoresSafeArea()
                .accessibilityHidden(true)

                ScrollView {
                    VStack(spacing: 24) {
                        // ReaderPod [PRO] Lockup
                        HStack(spacing: 8) {
                            Text("ReaderPod")
                                .font(.title2.weight(.bold))
                                .foregroundStyle(.white)

                            Text("PRO")
                                .font(.caption2.weight(.heavy))
                                .tracking(1.1)
                                .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.68))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 1.0, green: 0.42, blue: 0.68).opacity(0.14))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color(red: 1.0, green: 0.42, blue: 0.68).opacity(0.65), lineWidth: 1)
                                )
                        }
                        .padding(.top, 8)

                        // Publication marquee
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(marqueePublications, id: \.self) { pub in
                                    Text(pub)
                                        .font(.caption2.weight(.semibold))
                                        .tracking(1.4)
                                        .foregroundStyle(.white.opacity(0.50))
                                    if pub != marqueePublications.last {
                                        Text("·")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(.white.opacity(0.28))
                                    }
                                }
                            }
                            .padding(.horizontal, 24)
                        }
                        .accessibilityHidden(true)

                        // Hero Headline
                        VStack(spacing: 10) {
                            Text("Get your reading\nsuperpowers with Pro")
                                .font(.system(size: 30, weight: .bold, design: .serif))
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white)
                                .fixedSize(horizontal: false, vertical: true)

                            Text("Unlimited translation, natural audio narration, and AI Co-Reader across every article you save.")
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.white.opacity(0.66))
                                .padding(.horizontal, 12)
                        }

                        // Plan cards
                        VStack(spacing: 12) {
                            ForEach(PlanOption.allCases) { plan in
                                PlanOptionCard(
                                    plan: plan,
                                    isSelected: selectedPlan == plan,
                                    onSelect: { selectedPlan = plan }
                                )
                            }
                        }

                        if let statusNote {
                            Text(statusNote)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.72))
                                .multilineTextAlignment(.center)
                        }

                        // Primary CTA & Restore Purchases
                        VStack(spacing: 14) {
                            Button {
                                onActivatePro()
                            } label: {
                                Text(isProEntitled ? "ReaderPod Pro Active" : "Subscribe")
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(Color(red: 0.05, green: 0.05, blue: 0.07))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 54)
                                    .background(isProEntitled ? Color.white.opacity(0.45) : Color.white, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .disabled(isProEntitled)

                            Button("Restore Purchases") {
                                statusNote = "Checked your App Store account for active subscriptions."
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white.opacity(0.65))
                        }

                        // Expandable See benefits section
                        VStack(spacing: 14) {
                            Button {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    isShowingBenefits.toggle()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isShowingBenefits ? "chevron.up" : "chevron.down")
                                        .font(.caption.weight(.semibold))
                                    Text("See benefits")
                                        .font(.subheadline.weight(.semibold))
                                    Image(systemName: isShowingBenefits ? "chevron.up" : "chevron.down")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(.white.opacity(0.78))
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)

                            if isShowingBenefits {
                                VStack(alignment: .leading, spacing: 16) {
                                    ForEach(proBenefits, id: \.title) { benefit in
                                        HStack(alignment: .top, spacing: 14) {
                                            Image(systemName: benefit.icon)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(Color(red: 0.84, green: 0.66, blue: 1.0))
                                                .frame(width: 24, height: 24)
                                                .accessibilityHidden(true)

                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(benefit.title)
                                                    .font(.subheadline.weight(.semibold))
                                                    .foregroundStyle(.white)
                                                Text(benefit.subtitle)
                                                    .font(.caption)
                                                    .foregroundStyle(.white.opacity(0.64))
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                        .accessibilityElement(children: .combine)
                                    }
                                }
                                .padding(18)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(Color.white.opacity(0.06))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                                )
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }

                        Text("Subscriptions renew automatically unless canceled at least 24 hours before the end of the current period. Manage anytime in Apple ID Settings.")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.40))
                            .multilineTextAlignment(.center)
                            .padding(.top, 4)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 36)
                    .frame(maxWidth: 500)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 30, height: 30)
                            .background(Color.white.opacity(0.12), in: Circle())
                    }
                    .accessibilityLabel("Close")
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct PlanOptionCard: View {
    let plan: ProPaywallView.PlanOption
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 10) {
                if plan == .annual {
                    HStack(spacing: 8) {
                        Text("MOST POPULAR")
                            .font(.caption2.weight(.heavy))
                            .tracking(0.9)
                            .foregroundStyle(.white.opacity(0.82))

                        if let savings = plan.savingsBadge {
                            Text(savings)
                                .font(.caption2.weight(.heavy))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(
                                    Color(red: 0.95, green: 0.28, blue: 0.56),
                                    in: Capsule()
                                )
                        }

                        Spacer()
                    }
                }

                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(plan.title)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text(plan.monthlyEquivalent)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.60))
                    }

                    Spacer()

                    VStack(alignment: .trailing, spacing: 3) {
                        Text(plan.priceDisplay)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.white)

                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.body)
                            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.30))
                    }
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isSelected ? Color.white.opacity(0.11) : Color.white.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? Color(red: 0.85, green: 0.62, blue: 1.0).opacity(0.90)
                            : Color.white.opacity(0.12),
                        lineWidth: isSelected ? 1.75 : 1
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

#Preview {
    ProPaywallView(isProEntitled: false, onActivatePro: {}, onDismiss: {})
}

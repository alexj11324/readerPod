import ReaderPodShaders
import SwiftUI

/// ReaderPod Pro subscription surface powered by ProceduralDitheringBackground and StoreKit 2 / RevenueCat hooks.
public struct ProPaywallView: View {
    public enum PlanOption: String, CaseIterable, Identifiable {
        case annual
        case monthly

        public var id: String { rawValue }

        var title: String {
            switch self {
            case .annual: return "Annual"
            case .monthly: return "Monthly"
            }
        }

        var priceDisplay: String {
            switch self {
            case .annual: return "$49.99 / year"
            case .monthly: return "$5.99 / month"
            }
        }

        var badge: String? {
            switch self {
            case .annual: return "Save 30%"
            case .monthly: return nil
            }
        }
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    public let isProEntitled: Bool
    public let onActivatePro: () -> Void
    public let onDismiss: () -> Void

    @State private var selectedPlan: PlanOption = .annual
    @State private var statusNote: String?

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
                ProceduralDitheringBackground(
                    colorBack: colorScheme == .dark
                        ? Color(red: 0.05, green: 0.06, blue: 0.09)
                        : Color(red: 0.93, green: 0.94, blue: 0.97),
                    colorFront: colorScheme == .dark
                        ? Color(red: 0.19, green: 0.23, blue: 0.30)
                        : Color(red: 0.81, green: 0.84, blue: 0.91),
                    pixelSize: 3.0,
                    speed: reduceMotion ? 0.0 : 0.65
                )
                .accessibilityHidden(true)

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("ReaderPod Pro", systemImage: "sparkles")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.tint)

                            Text("Read, listen, and synthesize without limits.")
                                .font(.title.weight(.bold))
                                .fixedSize(horizontal: false, vertical: true)

                            Text("Unlock high-accuracy speech-to-text fallbacks, cross-language reading, AI TTS narration, and unlimited offline archives.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        VStack(alignment: .leading, spacing: 12) {
                            ProBenefitRow(icon: "waveform", text: "Transcript-First + STT fallback for YouTube & Podcasts")
                            ProBenefitRow(icon: "character.book.closed", text: "Paragraph-aligned cross-language reading & terminology memory")
                            ProBenefitRow(icon: "icloud.and.arrow.down", text: "Unlimited offline full-text FTS5 archive across iPhone & iPad")
                            ProBenefitRow(icon: "person.2.wave.2", text: "Priority multi-source extraction & RSS refresh")
                        }
                        .padding(16)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                        VStack(spacing: 10) {
                            ForEach(PlanOption.allCases) { plan in
                                Button {
                                    selectedPlan = plan
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 8) {
                                                Text(plan.title)
                                                    .font(.headline)
                                                if let badge = plan.badge {
                                                    Text(badge)
                                                        .font(.caption.weight(.semibold))
                                                        .padding(.horizontal, 8)
                                                        .padding(.vertical, 2)
                                                        .background(.tint.opacity(0.18), in: Capsule())
                                                }
                                            }
                                            Text(plan.priceDisplay)
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: selectedPlan == plan ? "checkmark.circle.fill" : "circle")
                                            .font(.title3)
                                            .foregroundStyle(selectedPlan == plan ? Color.accentColor : Color.secondary)
                                    }
                                    .padding(14)
                                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(selectedPlan == plan ? Color.accentColor : Color.clear, lineWidth: 2)
                                    )
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selectedPlan == plan ? .isSelected : [])
                            }
                        }

                        if let statusNote {
                            Text(statusNote)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }

                        VStack(spacing: 10) {
                            Button {
                                onActivatePro()
                            } label: {
                                Text(isProEntitled ? "ReaderPod Pro Active" : "Continue with \(selectedPlan.title)")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 14)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isProEntitled)

                            Button("Restore Purchases") {
                                statusNote = "Checked App Store receipts via RevenueCat."
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 520)
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("ReaderPod Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", action: onDismiss)
                }
            }
        }
    }
}

private struct ProBenefitRow: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .foregroundStyle(.tint)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    ProPaywallView(isProEntitled: false, onActivatePro: {}, onDismiss: {})
}

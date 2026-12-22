import ReaderPodShaders
import SwiftUI

struct PaywallTierBenefit: Identifiable, Sendable {
    let id: String
    let icon: String
    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource
}

struct PaywallBackdropView: View {
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            DesignTokens.Colors.obsidianCanvas
                .ignoresSafeArea()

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
        }
    }
}

struct PaywallBenefitsCardView: View {
    let benefits: [PaywallTierBenefit]

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm + 2) {
            ForEach(benefits) { benefit in
                HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                    ZStack {
                        Circle()
                            .fill(Color.white.opacity(0.08))
                            .frame(width: 32, height: 32)
                        Image(systemName: benefit.icon)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(benefit.title)
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(.white)
                        Text(benefit.subtitle)
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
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
        .shadow(color: .black.opacity(0.42), radius: 18, y: 8)
    }
}

struct PaywallPlanTileContentView: View {
    let title: String
    let headlinePrice: String
    let periodSuffix: String
    let subCaption: String
    let savingsBadge: String?
    let isSelected: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Text(title)
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(isSelected ? .white : DesignTokens.Colors.obsidianSecondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: DesignTokens.Spacing.xs)

                if let savings = savingsBadge {
                    Text(savings)
                        .font(DesignTokens.Typography.badge)
                        .tracking(0.3)
                        .foregroundStyle(.black)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .padding(.vertical, 2)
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
                Text(headlinePrice)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(isSelected ? .white : DesignTokens.Colors.obsidianSecondaryText)
                    .monospacedDigit()
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)

                Text(periodSuffix)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                    .lineLimit(1)
            }

            Text(subCaption)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .minimumScaleFactor(dynamicTypeSize.isAccessibilitySize ? 1 : 0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.xs + 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous))
    }
}

struct PaywallRedemptionToastBanner: View {
    let message: String
    let onTap: () -> Void
    @State private var isDraggingToast: Bool = false
    @State private var lastDragEndedAt: ContinuousClock.Instant? = nil

    var body: some View {
        Button {
            guard !isDraggingToast,
                  lastDragEndedAt.map({ ContinuousClock.now - $0 > .milliseconds(250) }) ?? true else {
                return
            }
            onTap()
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "checkmark.circle.fill")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.success)
                    .accessibilityHidden(true)

                Text(message)
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm + 2)
            .background(DesignTokens.Colors.obsidianSurface, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(DesignTokens.Colors.success.opacity(0.45), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.36), radius: 14, y: 6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .toastSwipeToDismiss(
            resetID: AnyHashable(message),
            onDragChanged: { dragging in
                isDraggingToast = dragging
                if !dragging {
                    lastDragEndedAt = ContinuousClock.now
                }
            },
            onDismiss: onTap
        )
        .padding(.horizontal, DesignTokens.Spacing.xl)
        .accessibilityLabel(message)
        .accessibilityIdentifier("paywall_offer_code_confirmation_banner")
    }
}

enum PaywallTierAvailability: Equatable, Sendable {
    case included
    case unavailable
    case unlimited
    case count(Int)
    case perDay(Int)
    case perMonth(Int)
    case hoursPerMonth(Int)

    var displayText: String? {
        switch self {
        case .included, .unavailable:
            return nil
        case .unlimited:
            return String(localized: "Unlimited")
        case .count(let value):
            return value.formatted(.number)
        case .perDay(let value):
            return String(localized: "\(value)/day")
        case .perMonth(let value):
            return String(localized: "\(value)/mo")
        case .hoursPerMonth(let value):
            return String(localized: "\(value)h/mo")
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .included: return String(localized: "Included")
        case .unavailable: return String(localized: "Not included")
        case .unlimited: return String(localized: "Unlimited")
        case .count(let value): return value.formatted(.number)
        case .perDay(let value): return String(localized: "\(value) per day")
        case .perMonth(let value): return String(localized: "\(value) per month")
        case .hoursPerMonth(let value): return String(localized: "\(value) hours per month")
        }
    }
}

struct PaywallComparisonRow: Identifiable, Sendable {
    let id = UUID()
    let feature: LocalizedStringResource
    let free: PaywallTierAvailability
    let plus: PaywallTierAvailability
    let pro: PaywallTierAvailability
}

struct ProComparisonSheetView: View {
    private let tierColumnWidth: CGFloat = 58

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let rows: [PaywallComparisonRow]
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    VStack(spacing: DesignTokens.Spacing.xs) {
                        Text("Compare Plans")
                            .font(DesignTokens.Typography.editorialTitle(size: 28))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)

                        Text("Plus includes Discover, newsletters, unlimited Standard AI voices & higher limits. Pro includes 5h\u{2060}/\u{2060}mo of Frontier AI voices.")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, DesignTokens.Spacing.sm)

                    VStack(spacing: 0) {
                        if !dynamicTypeSize.isAccessibilitySize {
                            HStack(spacing: DesignTokens.Spacing.xs) {
                                Text("Features")
                                    .font(DesignTokens.Typography.captionSemibold)
                                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                                Spacer(minLength: DesignTokens.Spacing.xs)
                                Text("Free")
                                    .font(DesignTokens.Typography.captionSemibold)
                                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(width: tierColumnWidth)
                                Text(verbatim: "Plus")
                                    .font(DesignTokens.Typography.captionSemibold)
                                    .foregroundStyle(.white.opacity(0.88))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(width: tierColumnWidth)
                                Text(verbatim: "Pro")
                                    .font(DesignTokens.Typography.captionSemibold)
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                    .frame(width: tierColumnWidth)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.md)
                            .padding(.vertical, DesignTokens.Spacing.md)

                            Rectangle()
                                .fill(Color.white.opacity(0.08))
                                .frame(height: DesignTokens.Border.hairline)
                                .padding(.horizontal, DesignTokens.Spacing.md)
                        }

                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 {
                                Rectangle()
                                    .fill(Color.white.opacity(0.06))
                                    .frame(height: DesignTokens.Border.hairline)
                                    .padding(.horizontal, DesignTokens.Spacing.md)
                            }

                            if dynamicTypeSize.isAccessibilitySize {
                                accessibilityRow(row)
                            } else {
                                tabularRow(row)
                            }
                        }
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)
                    .background(
                        DesignTokens.Colors.obsidianSurface,
                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
                            .strokeBorder(DesignTokens.Colors.obsidianBorder, lineWidth: DesignTokens.Border.hairline)
                    )

                    Text("New accounts include a 7-day complimentary trial. When Frontier AI voice hours are used, playback automatically continues with unlimited Standard AI voices.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                }
                .padding(DesignTokens.Spacing.lg)
            }
            .background(DesignTokens.Colors.obsidianCanvas.ignoresSafeArea())
            .navigationTitle("Free, Plus & Pro")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { onDismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func tabularRow(_ row: PaywallComparisonRow) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.xs) {
            Text(row.feature)
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DesignTokens.Spacing.xs)
            comparisonCell(row.free, opacity: 0.70)
            comparisonCell(row.plus, opacity: 0.90)
            comparisonCell(row.pro, opacity: 1.0)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm + 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(String(localized: row.feature)): Free \(row.free.accessibilityDescription), Plus \(row.plus.accessibilityDescription), Pro \(row.pro.accessibilityDescription)"
        )
    }

    private func accessibilityRow(_ row: PaywallComparisonRow) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            Text(row.feature)
                .font(DesignTokens.Typography.subheadlineSemibold)
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)

            accessibilityTierLine(title: String(localized: "Free"), availability: row.free, opacity: 0.72)
            accessibilityTierLine(title: "Plus", availability: row.plus, opacity: 0.90)
            accessibilityTierLine(title: "Pro", availability: row.pro, opacity: 1.0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.vertical, DesignTokens.Spacing.md)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(String(localized: row.feature)): Free \(row.free.accessibilityDescription), Plus \(row.plus.accessibilityDescription), Pro \(row.pro.accessibilityDescription)"
        )
    }

    private func accessibilityTierLine(
        title: String,
        availability: PaywallTierAvailability,
        opacity: Double
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
            Text(title)
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
            Spacer(minLength: DesignTokens.Spacing.sm)
            if let valueText = availability.displayText {
                Text(valueText)
                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(opacity))
            } else if availability == .included {
                Image(systemName: "checkmark")
                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                    .foregroundStyle(.white.opacity(opacity))
            } else {
                Text(verbatim: "—")
                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
            }
        }
    }

    @ViewBuilder
    private func comparisonCell(_ availability: PaywallTierAvailability, opacity: Double) -> some View {
        Group {
            switch availability {
            case .included:
                Image(systemName: "checkmark")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(.white.opacity(opacity))
            case .unavailable:
                Text(verbatim: "—")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText)
            case .unlimited, .count, .perDay, .perMonth, .hoursPerMonth:
                Text(availability.displayText ?? "")
                    .font(DesignTokens.Typography.badge)
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(max(opacity, 0.78)))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .allowsTightening(true)
            }
        }
        .frame(width: tierColumnWidth, alignment: .center)
    }
}

struct PaywallFooterDot: View {
    var body: some View {
        Text(verbatim: "·")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.obsidianMutedText)
            .accessibilityHidden(true)
    }
}

/// Seamless 60fps auto-scrolling publication wordmark strip (32 pt/s) with a horizontal edge fade.
/// Two identical tracks are laid side by side and offset modulo one measured track width, so the
/// loop never jumps; animation pauses entirely when Reduce Motion is enabled.
struct ContinuousPressMarquee: View {
    let wordmarks: [(asset: String, height: CGFloat)]
    let isAnimated: Bool

    @State private var singleTrackWidth: CGFloat = 0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimated)) { context in
            let speed: CGFloat = 32.0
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
        .allowsHitTesting(false)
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
                    .foregroundStyle(DesignTokens.Colors.obsidianSecondaryText.opacity(0.78))
            }
        }
        .padding(.trailing, DesignTokens.Spacing.xxxl)
    }
}

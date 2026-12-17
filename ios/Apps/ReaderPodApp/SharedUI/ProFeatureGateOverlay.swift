import ReaderPodShaders
import SwiftUI

/// Matter-inspired blurred Pro gate overlay for locked Pro surfaces (Discover, Inbox, Following).
/// Keeps the underlying surface softly blurred and non-interactive while presenting a restrained,
/// centered PRO badge, editorial headline + subtitle, and side-by-side `Upgrade` / `Go to Queue` pills.
public struct ProFeatureGateOverlay: View {
    public let title: String
    public let subtitle: String
    public let onUpgrade: () -> Void
    public let onGoToQueue: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(
        title: String,
        subtitle: String,
        onUpgrade: @escaping () -> Void,
        onGoToQueue: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.onUpgrade = onUpgrade
        self.onGoToQueue = onGoToQueue
    }

    private var scrimOpacity: Double {
        if reduceTransparency {
            return colorScheme == .dark ? 0.88 : 0.92
        }
        return colorScheme == .dark ? 0.44 : 0.62
    }

    public var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .opacity(scrimOpacity)
                .ignoresSafeArea()

            VStack(spacing: DesignTokens.Spacing.md) {
                LiquidMetalProBadge(label: "PRO", isAnimated: !reduceMotion)
                    .scaleEffect(1.12)
                    .padding(.bottom, DesignTokens.Spacing.xs)

                Text(title)
                    .font(DesignTokens.Typography.sectionHeader)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                Text(subtitle)
                    .font(DesignTokens.Typography.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300)

                HStack(spacing: DesignTokens.Spacing.md) {
                    Button(action: onUpgrade) {
                        Text("Upgrade")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(colorScheme == .dark ? DesignTokens.Colors.obsidianCanvas : .white)
                            .frame(minWidth: 132, minHeight: 48)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .background(
                                colorScheme == .dark ? Color.white : DesignTokens.Colors.textPrimary,
                                in: Capsule()
                            )
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pro_gate_upgrade_button")

                    Button(action: onGoToQueue) {
                        Text("Go to Queue")
                            .font(DesignTokens.Typography.subheadlineSemibold)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .frame(minWidth: 132, minHeight: 48)
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .readerPodGlassCapsule(prominent: false)
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("pro_gate_go_to_queue_button")
                }
                .padding(.top, DesignTokens.Spacing.sm)
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
        }
        .accessibilityElement(children: .contain)
    }
}

public extension View {
    /// Softly blurs the underlying surface and overlays `ProFeatureGateOverlay` when `isLocked` is `true`.
    func proFeatureGate(
        isLocked: Bool,
        title: String,
        subtitle: String,
        onUpgrade: @escaping () -> Void,
        onGoToQueue: @escaping () -> Void
    ) -> some View {
        ZStack {
            self
                .blur(radius: isLocked ? 18 : 0)
                .allowsHitTesting(!isLocked)
                .accessibilityHidden(isLocked)

            if isLocked {
                ProFeatureGateOverlay(
                    title: title,
                    subtitle: subtitle,
                    onUpgrade: onUpgrade,
                    onGoToQueue: onGoToQueue
                )
                .transition(.opacity)
            }
        }
    }
}

import SwiftUI

/// Blurred subscription overlay for paid features such as Discover and Newsletters.
/// Keeps the underlying surface softly blurred and non-interactive while presenting a restrained,
/// centered `PLUS & PRO` badge, accurate headline + subtitle, and an `Upgrade` (plus optional `Go to Queue`) pill.
public struct ProFeatureGateOverlay: View {
    public nonisolated static let defaultBadgeLabel = "PLUS & PRO"

    public let badgeLabel: String
    public let title: String
    public let subtitle: String
    public let onUpgrade: () -> Void
    public let onGoToQueue: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(
        badgeLabel: String = Self.defaultBadgeLabel,
        title: String,
        subtitle: String,
        onUpgrade: @escaping () -> Void,
        onGoToQueue: (() -> Void)? = nil
    ) {
        self.badgeLabel = badgeLabel
        self.title = title
        self.subtitle = subtitle
        self.onUpgrade = onUpgrade
        self.onGoToQueue = onGoToQueue
    }

    /// Rewrites legacy `"<Surface> is a Pro feature"` headlines on Plus-and-Pro surfaces
    /// (Discover, Newsletters) into accurate `"<Surface> requires Plus or Pro"` copy so
    /// Plus buyers are never misled into thinking these surfaces require Pro.
    public nonisolated static func normalizedTitle(
        for rawTitle: String,
        badgeLabel: String = defaultBadgeLabel
    ) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard badgeLabel == defaultBadgeLabel else { return trimmed }

        let legacySuffix = " is a Pro feature"
        if trimmed.hasSuffix(legacySuffix) {
            let surface = String(trimmed.dropLast(legacySuffix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !surface.isEmpty {
                return String(localized: "\(surface) requires Plus or Pro")
            }
        }
        return trimmed
    }

    private var displayTitle: String {
        Self.normalizedTitle(for: title, badgeLabel: badgeLabel)
    }

    private var scrimOpacity: Double {
        if reduceTransparency {
            return colorScheme == .dark ? 0.88 : 0.92
        }
        return colorScheme == .dark ? 0.44 : 0.62
    }

    private var tierBadge: some View {
        let borderWidth = colorSchemeContrast == .increased
            ? DesignTokens.Border.highContrast
            : DesignTokens.Border.hairline

        return Text(badgeLabel)
            .font(DesignTokens.Typography.badge)
            .tracking(0.8)
            .foregroundStyle(colorScheme == .dark ? DesignTokens.Colors.obsidianCanvas : .white)
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, DesignTokens.Spacing.xs + 2)
            .background(
                colorScheme == .dark ? Color.white : DesignTokens.Colors.textPrimary,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: colorSchemeContrast),
                        lineWidth: borderWidth
                    )
            )
            .accessibilityIdentifier("pro_gate_tier_badge")
            .accessibilityLabel(badgeLabel)
    }

    public var body: some View {
        ZStack {
            ReaderPodPalette.surfaceBackground(for: colorScheme)
                .opacity(scrimOpacity)
                .ignoresSafeArea()

            VStack(spacing: DesignTokens.Spacing.md) {
                tierBadge
                    .padding(.bottom, DesignTokens.Spacing.xs)

                Text(displayTitle)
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

                    if let onGoToQueue {
                        Button(action: onGoToQueue) {
                            Text("Go to Queue")
                                .font(DesignTokens.Typography.subheadlineSemibold)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .frame(minWidth: 132, minHeight: 48)
                                .padding(.horizontal, DesignTokens.Spacing.lg)
                                .contentShape(Capsule())
                        }
                        // Non-interactive glass + press feedback at the ButtonStyle level (Rule 70):
                        // interactive glass inside a `.plain` label steals the tap on iOS 26/27.
                        .buttonStyle(.readerPodGlassCapsule)
                        .accessibilityIdentifier("pro_gate_go_to_queue_button")
                    }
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
        badgeLabel: String = ProFeatureGateOverlay.defaultBadgeLabel,
        title: String,
        subtitle: String,
        onUpgrade: @escaping () -> Void,
        onGoToQueue: (() -> Void)? = nil
    ) -> some View {
        ZStack {
            self
                .blur(radius: isLocked ? 18 : 0)
                .allowsHitTesting(!isLocked)
                .accessibilityHidden(isLocked)

            if isLocked {
                ProFeatureGateOverlay(
                    badgeLabel: badgeLabel,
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

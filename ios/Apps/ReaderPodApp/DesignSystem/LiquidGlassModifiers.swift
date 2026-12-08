import SwiftUI

/// Shared iOS 26+ Liquid Glass helpers used consistently across ReaderPodApp & ShareExtension.
public extension View {
    @ViewBuilder
    func readerPodGlassCapsule(prominent: Bool = false, interactive: Bool = true) -> some View {
        if prominent {
            // Solid high-contrast primary pill (white/black in Dark Mode, black/white in Light Mode):
            // never dims to dark-on-dark in iOS 26/27 App Switcher and guarantees WCAG AAA contrast.
            self
                .foregroundStyle(Color(uiColor: .systemBackground))
                .background(Color.primary, in: Capsule())
        } else if #available(iOS 26, *) {
            if interactive {
                self
                    .glassEffect(.regular.interactive(), in: .capsule)
            } else {
                self
                    .glassEffect(.regular, in: .capsule)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    func readerPodGlassCircle(interactive: Bool = true) -> some View {
        if #available(iOS 26, *) {
            if interactive {
                self
                    .glassEffect(.regular.interactive(), in: .circle)
            } else {
                self
                    .glassEffect(.regular, in: .circle)
            }
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    func readerPodGlassRoundedRect(cornerRadius: CGFloat = 16, interactive: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if interactive {
                self
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
            } else {
                self
                    .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )
        }
    }

    /// Applies iOS 26's native soft progressive scroll-edge dissolution under floating toolbars
    /// and navigation headers, eliminating harsh horizontal clip seams.
    @ViewBuilder
    func readerPodSoftScrollEdges() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }

    /// Flat matte capsule for the borderless tab bar's floating resting selection pill
    /// (`#1C1C1C` in dark mode, no glass rim — matches ChatGPT & native resting tab pill).
    func readerPodTabPillGlass(restingTint: Color) -> some View {
        self
            .background(restingTint, in: Capsule())
    }
}

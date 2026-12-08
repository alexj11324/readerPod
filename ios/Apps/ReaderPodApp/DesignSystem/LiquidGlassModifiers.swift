import SwiftUI

/// Shared iOS 26+ Liquid Glass helpers used consistently across ReaderPodApp & ShareExtension.
public extension View {
    @ViewBuilder
    func readerPodGlassCapsule(prominent: Bool = false, interactive: Bool = true) -> some View {
        let darkInk = Color(red: 0.08, green: 0.08, blue: 0.09)
        if #available(iOS 26, *) {
            if prominent {
                if interactive {
                    self
                        .foregroundStyle(darkInk)
                        .glassEffect(.regular.tint(.white).interactive(), in: .capsule)
                } else {
                    self
                        .foregroundStyle(darkInk)
                        .glassEffect(.regular.tint(.white), in: .capsule)
                }
            } else {
                if interactive {
                    self
                        .glassEffect(.regular.interactive(), in: .capsule)
                } else {
                    self
                        .glassEffect(.regular, in: .capsule)
                }
            }
        } else {
            if prominent {
                self
                    .foregroundStyle(darkInk)
                    .background(Color.white, in: Capsule())
            } else {
                self
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.20), lineWidth: 1)
                    )
            }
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
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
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
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
        }
    }

    /// Interactive Liquid Glass capsule for the borderless tab bar's floating selection pill:
    /// - At rest: flat matte capsule (`#1C1C1C` in dark mode, no glass rim — matches ChatGPT & native resting tab pill).
    /// - While dragging: clear refractive `.clear` Liquid Glass lens that optically bends and magnifies
    ///   the icons underneath as the user scrubs across tabs, then returns to flat matte on release.
    @ViewBuilder
    func readerPodTabPillGlass(isDragging: Bool, restingTint: Color) -> some View {
        if isDragging {
            if #available(iOS 26, *) {
                self
                    .glassEffect(.clear, in: .capsule)
            } else {
                self
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.24), lineWidth: 0.75)
                    )
            }
        } else {
            self
                .background(restingTint, in: Capsule())
        }
    }
}

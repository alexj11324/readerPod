import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Shared iOS 26+ Liquid Glass helpers used consistently across ReaderPodApp & ShareExtension.
///
/// Apple iOS 26 HIG Compliance:
/// - Strictly reserved for floating navigation, toolbar, and control chrome (never scrolling content cards).
/// - Every glass modifier honors `@Environment(\.accessibilityReduceTransparency)` and
///   `@Environment(\.colorSchemeContrast)`, degrading cleanly to crisp opaque system surfaces.
public extension View {
    func readerPodGlassCapsule(prominent: Bool = false, interactive: Bool = true) -> some View {
        modifier(ReaderPodGlassCapsuleModifier(prominent: prominent, interactive: interactive))
    }

    func readerPodGlassCircle(interactive: Bool = true) -> some View {
        modifier(ReaderPodGlassCircleModifier(interactive: interactive))
    }

    func readerPodGlassRoundedRect(cornerRadius: CGFloat = 16, interactive: Bool = false) -> some View {
        modifier(ReaderPodGlassRoundedRectModifier(cornerRadius: cornerRadius, interactive: interactive))
    }

    /// Interactive iOS 26 Liquid Glass thumb for sliding/draggable segmented controls
    /// (e.g., paywall plan selector), honoring Reduce Transparency and Increased Contrast.
    func readerPodGlassInteractiveTab(cornerRadius: CGFloat = 17) -> some View {
        modifier(ReaderPodGlassInteractiveTabModifier(cornerRadius: cornerRadius))
    }

    /// Translucent iOS 26 Liquid Glass container surface for dark modal overlays and paywall surfaces,
    /// honoring Reduce Transparency and Increased Contrast.
    func readerPodGlassSurface(cornerRadius: CGFloat = 24) -> some View {
        modifier(ReaderPodGlassSurfaceModifier(cornerRadius: cornerRadius))
    }

    /// Applies iOS 26's native soft progressive scroll-edge dissolution under floating toolbars
    /// and navigation headers, eliminating harsh horizontal clip seams.
    /// Pass `hideTopEdge: true` while a solid brand masthead sits behind the navigation bar at rest
    /// so milky top fog never washes out the masthead, then smoothly re-enable once scrolled past it.
    @ViewBuilder
    func readerPodSoftScrollEdges(hideTopEdge: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self
                .scrollEdgeEffectStyle(.soft, for: .all)
                .scrollEdgeEffectHidden(hideTopEdge, for: .top)
        } else {
            self
        }
    }

    /// Flat matte capsule for the borderless tab bar's floating resting selection pill
    /// (`#1C1C1C` in dark mode, no glass rim — matches ChatGPT & native resting tab pill),
    /// with high-contrast border reinforcement when Increased Contrast or Reduce Transparency is active.
    func readerPodTabPillGlass(restingTint: Color) -> some View {
        modifier(ReaderPodTabPillModifier(restingTint: restingTint))
    }
}

// MARK: - Accessibility-Aware Liquid Glass Modifiers

private enum GlassFallbackSurface {
    static var opaqueFill: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.primary.opacity(0.10)
        #endif
    }

    static var systemBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #else
        Color.white
        #endif
    }

    static func borderColor(for contrast: ColorSchemeContrast, opaque: Bool) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(0.45)
        }
        return Color.primary.opacity(opaque ? 0.16 : 0.12)
    }

    static func borderWidth(for contrast: ColorSchemeContrast, opaque: Bool) -> CGFloat {
        if contrast == .increased {
            return 1.25
        }
        return opaque ? 0.5 : 1.0
    }
}

private struct ReaderPodGlassCapsuleModifier: ViewModifier {
    let prominent: Bool
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if prominent {
            // Solid high-contrast primary pill (white/black in Dark Mode, black/white in Light Mode):
            // never dims to dark-on-dark in iOS 26/27 App Switcher and guarantees WCAG AAA contrast.
            content
                .foregroundStyle(GlassFallbackSurface.systemBackground)
                .background(Color.primary, in: Capsule())
                .overlay {
                    if contrast == .increased {
                        Capsule()
                            .strokeBorder(GlassFallbackSurface.systemBackground.opacity(0.35), lineWidth: 1)
                    }
                }
        } else if reduceTransparency {
            content
                .background(GlassFallbackSurface.opaqueFill, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: true),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: true)
                    )
                )
        } else if #available(iOS 26, *) {
            Group {
                if interactive {
                    content
                        .glassEffect(.regular.interactive(), in: .capsule)
                } else {
                    content
                        .glassEffect(.regular, in: .capsule)
                }
            }
            .overlay {
                if contrast == .increased {
                    Capsule()
                        .strokeBorder(GlassFallbackSurface.borderColor(for: contrast, opaque: false), lineWidth: 1)
                }
            }
        } else {
            content
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: false)
                    )
                )
        }
    }
}

private struct ReaderPodGlassCircleModifier: ViewModifier {
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(GlassFallbackSurface.opaqueFill, in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: true),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: true)
                    )
                )
        } else if #available(iOS 26, *) {
            Group {
                if interactive {
                    content
                        .glassEffect(.regular.interactive(), in: .circle)
                } else {
                    content
                        .glassEffect(.regular, in: .circle)
                }
            }
            .overlay {
                if contrast == .increased {
                    Circle()
                        .strokeBorder(GlassFallbackSurface.borderColor(for: contrast, opaque: false), lineWidth: 1)
                }
            }
        } else {
            content
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle().strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: false)
                    )
                )
        }
    }
}

private struct ReaderPodGlassRoundedRectModifier: ViewModifier {
    let cornerRadius: CGFloat
    let interactive: Bool

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(GlassFallbackSurface.opaqueFill, in: shape)
                .overlay(
                    shape.strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: true),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: true)
                    )
                )
        } else if #available(iOS 26, *) {
            Group {
                if interactive {
                    content
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
                } else {
                    content
                        .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
                }
            }
            .overlay {
                if contrast == .increased {
                    shape
                        .strokeBorder(GlassFallbackSurface.borderColor(for: contrast, opaque: false), lineWidth: 1)
                }
            }
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: false)
                    )
                )
        }
    }
}

private struct ReaderPodTabPillModifier: ViewModifier {
    let restingTint: Color

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content
            .background(reduceTransparency ? GlassFallbackSurface.opaqueFill : restingTint, in: Capsule())
            .overlay {
                if reduceTransparency || contrast == .increased {
                    Capsule().strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: reduceTransparency),
                        lineWidth: contrast == .increased ? 1.0 : 0.5
                    )
                }
            }
    }
}

private struct ReaderPodGlassInteractiveTabModifier: ViewModifier {
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(GlassFallbackSurface.opaqueFill, in: shape)
                .overlay(
                    shape.strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: true),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: true)
                    )
                )
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular.interactive(), in: shape)
                .overlay {
                    if contrast == .increased {
                        shape.strokeBorder(
                            GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                            lineWidth: 1
                        )
                    }
                }
        } else {
            content
                .background(.thinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: false)
                    )
                )
        }
    }
}

private struct ReaderPodGlassSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency {
            content
                .background(GlassFallbackSurface.opaqueFill, in: shape)
                .overlay(
                    shape.strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: true),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: true)
                    )
                )
        } else if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay {
                    if contrast == .increased {
                        shape.strokeBorder(
                            GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                            lineWidth: 1
                        )
                    }
                }
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        GlassFallbackSurface.borderColor(for: contrast, opaque: false),
                        lineWidth: GlassFallbackSurface.borderWidth(for: contrast, opaque: false)
                    )
                )
        }
    }
}

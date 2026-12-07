import SwiftUI

/// Shared iOS 26+ Liquid Glass helpers used consistently across ReaderPodApp & ShareExtension.
public extension View {
    @ViewBuilder
    func readerPodGlassCapsule(prominent: Bool = false, interactive: Bool = true) -> some View {
        if #available(iOS 26, *) {
            if prominent {
                if interactive {
                    self
                        .glassEffect(.regular.tint(.white).interactive(), in: .capsule)
                } else {
                    self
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
                self.background(Color.white, in: Capsule())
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
}

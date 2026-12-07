import SwiftUI

/// Clean static colorful gradient orb icon for each TTS voice (iOS 18+ native `MeshGradient`).
/// Zero continuous rotation or animation — calm, crisp, and zero GPU churn.
public struct VoiceOrbView: View {
    public let primaryColor: Color
    public let secondaryColor: Color
    public let accentColor: Color
    public let size: CGFloat

    public init(
        primaryColor: Color,
        secondaryColor: Color,
        accentColor: Color,
        size: CGFloat = 28,
        isAnimating: Bool = false
    ) {
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.accentColor = accentColor
        self.size = size
    }

    public var body: some View {
        ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
                    [0.0, 0.5], [0.46, 0.44], [1.0, 0.5],
                    [0.0, 1.0], [0.5, 1.0], [1.0, 1.0]
                ],
                colors: [
                    primaryColor, accentColor.opacity(0.92), secondaryColor,
                    secondaryColor.opacity(0.85), .white.opacity(0.92), primaryColor,
                    accentColor, primaryColor.opacity(0.90), secondaryColor
                ]
            )
            .clipShape(Circle())

            // Soft specular highlight for subtle spherical depth
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            .white.opacity(0.45),
                            .white.opacity(0.05),
                            .clear
                        ],
                        center: UnitPoint(x: 0.30, y: 0.25),
                        startRadius: 0,
                        endRadius: size * 0.55
                    )
                )

            Circle()
                .strokeBorder(Color.white.opacity(0.35), lineWidth: 0.75)
        }
        .frame(width: size, height: size)
        .shadow(color: primaryColor.opacity(0.22), radius: size * 0.14, y: size * 0.04)
    }
}

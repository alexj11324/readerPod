import SwiftUI

/// 2026 iOS 18+ fluid animated Orb sphere for TTS voices (inspired by ElevenLabs `OrbView`
/// and Fish Audio's colorful gradient voice spheres, implemented natively with SwiftUI
/// `MeshGradient` for 120fps zero-dependency performance).
public struct VoiceOrbView: View {
    public let primaryColor: Color
    public let secondaryColor: Color
    public let accentColor: Color
    public let size: CGFloat
    public let isAnimating: Bool

    @State private var phase: Double = 0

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
        self.isAnimating = isAnimating
    }

    public var body: some View {
        ZStack {
            MeshGradient(
                width: 3,
                height: 3,
                points: [
                    [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
                    [0.0, 0.5], [Float(0.5 + 0.14 * sin(phase)), Float(0.5 + 0.14 * cos(phase))], [1.0, 0.5],
                    [0.0, 1.0], [0.5, 1.0], [1.0, 1.0]
                ],
                colors: [
                    primaryColor, accentColor.opacity(0.9), secondaryColor,
                    secondaryColor.opacity(0.85), .white.opacity(0.92), primaryColor,
                    accentColor, primaryColor.opacity(0.9), secondaryColor
                ]
            )
            .rotationEffect(.degrees(isAnimating ? phase * 28 : 0))
            .clipShape(Circle())

            // Subtle specular glass rim for 3D orb depth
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
        .shadow(color: primaryColor.opacity(0.28), radius: size * 0.18, y: size * 0.06)
        .onAppear {
            if isAnimating {
                startOrbMotion()
            }
        }
        .onChange(of: isAnimating) { _, active in
            if active {
                startOrbMotion()
            } else {
                withAnimation(.easeOut(duration: 0.3)) {
                    phase = 0
                }
            }
        }
    }

    private func startOrbMotion() {
        withAnimation(.linear(duration: 4.5).repeatForever(autoreverses: false)) {
            phase = .pi * 2
        }
    }
}

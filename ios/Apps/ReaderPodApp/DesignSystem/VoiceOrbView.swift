import ReaderPodShaders
import SwiftUI

/// Static ElevenLabs-style marbled fluid orb icon for each TTS voice.
/// Rendered statically at a unique per-voice seed with zero continuous animation churn.
public struct VoiceOrbView: View {
    public let primaryColor: Color
    public let secondaryColor: Color
    public let accentColor: Color
    public let seed: Float
    public let size: CGFloat

    public init(
        primaryColor: Color,
        secondaryColor: Color,
        accentColor: Color,
        size: CGFloat = 28,
        seed: Float? = nil,
        isAnimating: Bool = false
    ) {
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.accentColor = accentColor
        self.size = size
        if let seed {
            self.seed = seed
        } else {
            // Deterministic per-palette seed when caller doesn't pass an explicit voice ID seed
            var hasher = Hasher()
            hasher.combine(primaryColor.description)
            hasher.combine(secondaryColor.description)
            hasher.combine(accentColor.description)
            let hashVal = abs(hasher.finalize() % 1000)
            self.seed = Float(hashVal) / 100.0 + 0.37
        }
    }

    public var body: some View {
        ElevenLabsStaticOrbView(
            primaryColor: primaryColor,
            secondaryColor: secondaryColor,
            accentColor: accentColor,
            seed: seed,
            size: size
        )
    }
}

import ReaderPodShaders
import SwiftUI
import UIKit

@MainActor
private enum VoiceOrbImageCache {
    private static var cache: [String: UIImage] = [:]

    static func image(for voiceID: String) -> UIImage? {
        if let cached = cache[voiceID] {
            return cached
        }
        let url = Bundle.main.url(forResource: voiceID, withExtension: "png")
            ?? Bundle.main.url(forResource: voiceID, withExtension: "png", subdirectory: "VoiceOrbs")
        guard let url, let img = UIImage(contentsOfFile: url.path) else {
            return nil
        }
        cache[voiceID] = img
        return img
    }
}

/// Static ElevenReader-style atmospheric bokeh orb icon for each TTS voice.
/// Uses pre-rendered high-res PNG artwork bundled per voice ID (zero runtime GPU/shader overhead).
public struct VoiceOrbView: View {
    public let voiceID: String?
    public let primaryColor: Color
    public let secondaryColor: Color
    public let accentColor: Color
    public let seed: Float
    public let size: CGFloat

    public init(
        voiceID: String? = nil,
        primaryColor: Color,
        secondaryColor: Color,
        accentColor: Color,
        size: CGFloat = 28,
        seed: Float? = nil,
        isAnimating: Bool = false
    ) {
        self.voiceID = voiceID
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.accentColor = accentColor
        self.size = size
        if let seed {
            self.seed = seed
        } else {
            var hasher = Hasher()
            hasher.combine(primaryColor.description)
            hasher.combine(secondaryColor.description)
            hasher.combine(accentColor.description)
            let hashVal = abs(hasher.finalize() % 1000)
            self.seed = Float(hashVal) / 100.0 + 0.37
        }
    }

    public var body: some View {
        if let voiceID, let uiImage = VoiceOrbImageCache.image(for: voiceID) {
            Image(uiImage: uiImage)
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            ElevenLabsStaticOrbView(
                primaryColor: primaryColor,
                secondaryColor: secondaryColor,
                accentColor: accentColor,
                seed: seed,
                size: size
            )
        }
    }
}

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
            // Deterministic FNV-1a hash from voiceID (stable across launches & unique per voice across 75+ languages)
            let key = voiceID ?? "\(primaryColor.description)|\(secondaryColor.description)|\(accentColor.description)"
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in key.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 1_099_511_628_211
            }
            self.seed = Float(hash % 10_000) / 100.0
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
            // Soft atmospheric bokeh sphere for any dynamically fetched remote voice across 75+ languages
            let angle = Double(seed) * 0.6180339887 * .pi * 2.0
            let dx1 = CGFloat(cos(angle)) * size * 0.24
            let dy1 = CGFloat(sin(angle)) * size * 0.24
            let dx2 = CGFloat(cos(angle + 2.2)) * size * 0.22
            let dy2 = CGFloat(sin(angle + 2.2)) * size * 0.22
            ZStack {
                Circle().fill(primaryColor)
                Circle()
                    .fill(secondaryColor.opacity(0.88))
                    .frame(width: size * 0.84, height: size * 0.84)
                    .offset(x: dx1, y: dy1)
                    .blur(radius: max(3, size * 0.16))
                Circle()
                    .fill(accentColor.opacity(0.82))
                    .frame(width: size * 0.58, height: size * 0.58)
                    .offset(x: dx2, y: dy2)
                    .blur(radius: max(2.5, size * 0.14))
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        }
    }
}

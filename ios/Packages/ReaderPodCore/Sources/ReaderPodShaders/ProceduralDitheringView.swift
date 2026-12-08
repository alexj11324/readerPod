import SwiftUI

public enum PaperDitheringShape: Float, Sendable, CaseIterable {
    case simplex = 1
    case warp = 2
    case dots = 3
    case wave = 4
    case ripple = 5
    case swirl = 6
    case sphere = 7
}

public enum PaperDitheringType: Float, Sendable, CaseIterable {
    case random = 1
    case bayer2x2 = 2
    case bayer4x4 = 3
    case bayer8x8 = 4
}

/// 1:1 Native Metal SwiftUI port of @paper-design/shaders `dithering` (https://shaders.paper.design/dithering).
/// Runs at native 120Hz ProMotion GPU speed and automatically pauses when Reduce Motion is enabled.
public struct PaperDitheringView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let colorBack: Color
    public let colorFront: Color
    public let shape: PaperDitheringShape
    public let type: PaperDitheringType
    public let pixelSize: Float
    public let scale: Float
    public let speed: Double

    public init(
        colorBack: Color = Color(red: 0.05, green: 0.05, blue: 0.06),
        colorFront: Color = Color(red: 0.0, green: 0.70, blue: 1.0),
        shape: PaperDitheringShape = .sphere,
        type: PaperDitheringType = .bayer4x4,
        pixelSize: Float = 2.0,
        scale: Float = 0.6,
        speed: Double = 1.0
    ) {
        self.colorBack = colorBack
        self.colorFront = colorFront
        self.shape = shape
        self.type = type
        self.pixelSize = pixelSize
        self.scale = scale
        self.speed = speed
    }

    public var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { context in
            let elapsed = reduceMotion ? 0.0 : context.date.timeIntervalSinceReferenceDate * speed
            GeometryReader { proxy in
                Rectangle()
                    .fill(colorBack)
                    .colorEffect(
                        ShaderLibrary.bundle(.module).paperDithering(
                            .float2(proxy.size),
                            .float(Float(elapsed.truncatingRemainder(dividingBy: 1000.0))),
                            .float(pixelSize),
                            .float(scale),
                            .float(shape.rawValue),
                            .float(type.rawValue),
                            .color(colorBack),
                            .color(colorFront)
                        )
                    )
            }
        }
    }
}

/// Backwards-compatible wrapper for existing callers.
public struct ProceduralDitheringBackground: View {
    public let colorBack: Color
    public let colorFront: Color
    public let pixelSize: Float
    public let speed: Double

    public init(
        colorBack: Color = Color(red: 0.06, green: 0.06, blue: 0.07),
        colorFront: Color = Color(red: 0.22, green: 0.22, blue: 0.26),
        pixelSize: Float = 3.0,
        speed: Double = 1.0
    ) {
        self.colorBack = colorBack
        self.colorFront = colorFront
        self.pixelSize = pixelSize
        self.speed = speed
    }

    public var body: some View {
        PaperDitheringView(
            colorBack: colorBack,
            colorFront: colorFront,
            shape: .warp,
            type: .bayer4x4,
            pixelSize: pixelSize,
            scale: 0.8,
            speed: speed
        )
        .ignoresSafeArea()
    }
}

private struct HorizontalGlassLensModifier: ViewModifier, @preconcurrency Animatable {
    var centerX: CGFloat
    let centerY: CGFloat
    let halfWidth: CGFloat
    let halfHeight: CGFloat
    var strength: CGFloat
    let isDarkMode: Bool

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(centerX, strength) }
        set {
            centerX = newValue.first
            strength = newValue.second
        }
    }

    func body(content: Content) -> some View {
        let shader = ShaderLibrary.bundle(.module).horizontalGlassLens(
            .float2(Float(centerX), Float(centerY)),
            .float2(Float(halfWidth), Float(halfHeight)),
            .float(Float(strength)),
            .float(isDarkMode ? 1.0 : 0.0)
        )
        return content.layerEffect(shader, maxSampleOffset: CGSize(width: 22, height: 2))
    }
}

public extension View {
    /// Applies a GPU-native horizontal-only Liquid Glass refraction + RGB chromatic dispersion lens
    /// (mathematically zero top/bottom refraction; crisp blue/gold prism dispersion on left/right caps).
    func readerPodHorizontalGlassLens(
        centerX: CGFloat,
        centerY: CGFloat,
        halfWidth: CGFloat = 42,
        halfHeight: CGFloat = 24,
        strength: CGFloat,
        isDarkMode: Bool = true
    ) -> some View {
        self.modifier(
            HorizontalGlassLensModifier(
                centerX: centerX,
                centerY: centerY,
                halfWidth: halfWidth,
                halfHeight: halfHeight,
                strength: strength,
                isDarkMode: isDarkMode
            )
        )
    }
}

/// GPU-native `@paper-design/shaders` Liquid Metal silver chrome pill badge (e.g. `PRO`).
/// Renders flowing molten chrome around a crisp obsidian core so `PRO` is always razor-sharp.
public struct LiquidMetalProBadge: View {
    public let label: String
    public let isAnimated: Bool

    public init(label: String = "PRO", isAnimated: Bool = true) {
        self.label = label
        self.isAnimated = isAnimated
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimated)) { context in
            let t = Float(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600))
            GeometryReader { geo in
                Rectangle()
                    .fill(.white)
                    .colorEffect(
                        ShaderLibrary.bundle(.module).liquidMetalChrome(
                            .float2(Float(max(geo.size.width, 1)), Float(max(geo.size.height, 1))),
                            .float(t)
                        )
                    )
            }
        }
        .frame(width: 56, height: 26)
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.08, green: 0.08, blue: 0.10), Color(red: 0.04, green: 0.04, blue: 0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .padding(2.5)
        }
        .overlay {
            Text(label)
                .font(.system(size: 11, weight: .heavy, design: .rounded))
                .tracking(1.3)
                .foregroundStyle(
                    LinearGradient(
                        colors: [.white, Color(red: 0.84, green: 0.87, blue: 0.92)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .shadow(color: .white.opacity(0.22), radius: 8, y: 1)
    }
}

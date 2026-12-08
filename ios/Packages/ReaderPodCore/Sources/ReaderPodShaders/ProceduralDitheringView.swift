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

/// GPU-native `@paper-design/shaders` / `libraries.dev` MetalFx-style Liquid Metal silver pill badge:
/// - Wandering soft white halo bloom orbiting the pill
/// - Flowing molten chrome outer rim (`liquidMetalChrome` Metal shader)
/// - Luminous brushed pearl-silver inner surface with crisp high-contrast dark `PRO` typography
public struct LiquidMetalProBadge: View {
    public let label: String
    public let isAnimated: Bool

    public init(label: String = "PRO", isAnimated: Bool = true) {
        self.label = label
        self.isAnimated = isAnimated
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isAnimated)) { context in
            let t = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600)
            let haloX = CGFloat(cos(t * 1.4)) * 12
            let haloY = CGFloat(sin(t * 1.1)) * 4

            ZStack {
                // Wandering halo glow (libraries.dev MetalFx signature)
                Capsule()
                    .fill(Color.white.opacity(0.32))
                    .frame(width: 44, height: 18)
                    .blur(radius: 10)
                    .offset(x: haloX, y: haloY)

                // Molten chrome outer shell
                GeometryReader { geo in
                    Rectangle()
                        .fill(.white)
                        .colorEffect(
                            ShaderLibrary.bundle(.module).liquidMetalChrome(
                                .float2(Float(max(geo.size.width, 1)), Float(max(geo.size.height, 1))),
                                .float(Float(t))
                            )
                        )
                }
                .frame(width: 54, height: 24)
                .clipShape(Capsule())
                .overlay {
                    // Luminous pearl-silver satin interior so dark text has 15:1 crisp contrast (matching libraries.dev `New` badge)
                    Capsule()
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.white.opacity(0.92), location: 0.0),
                                    .init(color: Color(red: 0.90, green: 0.92, blue: 0.95).opacity(0.84), location: 0.55),
                                    .init(color: Color(red: 0.78, green: 0.81, blue: 0.86).opacity(0.76), location: 1.0)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .padding(2.0)
                }
                .overlay {
                    Text(label)
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                }
                .overlay(
                    Capsule()
                        .strokeBorder(.white.opacity(0.65), lineWidth: 0.5)
                )
            }
            .frame(width: 54, height: 24)
        }
    }
}

/// Static ElevenLabs-style marbled fluid orb rendered once on GPU with a deterministic per-voice seed.
/// Zero `TimelineView` / continuous animation — crisp, unique per voice, zero idle GPU churn.
public struct ElevenLabsStaticOrbView: View {
    public let primaryColor: Color
    public let secondaryColor: Color
    public let accentColor: Color
    public let seed: Float
    public let size: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    public init(
        primaryColor: Color,
        secondaryColor: Color,
        accentColor: Color,
        seed: Float,
        size: CGFloat = 40
    ) {
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.accentColor = accentColor
        self.seed = seed
        self.size = size
    }

    public var body: some View {
        Rectangle()
            .fill(.white)
            .colorEffect(
                ShaderLibrary.bundle(.module).elevenLabsOrb(
                    .float2(Float(max(size, 1)), Float(max(size, 1))),
                    .float(seed),
                    .float(colorScheme == .dark ? 1.0 : 0.0),
                    .color(primaryColor),
                    .color(secondaryColor)
                )
            )
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(
                Circle()
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.5)
            )
            .shadow(color: primaryColor.opacity(0.24), radius: size * 0.12, y: size * 0.04)
            .drawingGroup()
    }
}

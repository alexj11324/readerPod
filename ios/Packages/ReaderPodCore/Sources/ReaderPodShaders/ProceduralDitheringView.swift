import SwiftUI

/// Native SwiftUI wrapper for the procedural Bayer 4x4 dithering Metal shader.
/// Automatically freezes animation when the user enables Reduce Motion.
public struct ProceduralDitheringBackground: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        TimelineView(.animation(paused: reduceMotion)) { context in
            let elapsed = reduceMotion ? 0.0 : context.date.timeIntervalSinceReferenceDate * speed
            GeometryReader { proxy in
                Rectangle()
                    .fill(colorBack)
                    .colorEffect(
                        Shader(
                            function: ShaderFunction(library: .bundle(.module), name: "proceduralDithering"),
                            arguments: [
                                .float2(proxy.size),
                                .float(Float(elapsed.truncatingRemainder(dividingBy: 1000.0))),
                                .float(pixelSize),
                                .color(colorBack),
                                .color(colorFront)
                            ]
                        )
                    )
            }
        }
        .ignoresSafeArea()
    }
}

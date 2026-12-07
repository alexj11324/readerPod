import ReaderPodShaders
import SwiftUI

/// Single-screen dark editorial onboarding with native `NavigationStack` transitions:
/// - Full-screen native Metal Paper Shaders Dithering (`simplex`, exact Default `#000000` + `#00b2ff`, 4x4 Bayer)
/// - Enrichment Orbit hero (circular ReaderPod App Icon + 8 upright orbiting real brand icons)
/// - Direct 3 iOS 26+ Liquid Glass sign-in buttons (Apple, Google, Email) with native HIG `.alert` error handling
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let onContinue: () -> Void
    public let onExplorePro: () -> Void
    public let onDismiss: (() -> Void)?

    @State private var authMode: OnboardingAuthMode = .getStarted
    @State private var navPath: [OnboardingFlowStep] = []

    #if DEBUG
    @State private var ditherColor: Color = Color(red: 0.337, green: 0.416, blue: 0.620)
    @State private var ditherHex: String = "#566A9E"
    @State private var ditherOpacity: Double = 0.45
    @State private var ditherScale: Float = 1.6
    @State private var ditherPixelSize: Float = 2.0
    @State private var ditherSpeed: Double = 0.40
    @State private var ditherShape: PaperDitheringShape = .simplex
    @State private var ditherType: PaperDitheringType = .bayer8x8
    @State private var isShowingDitherTuner: Bool = false
    #endif

    public init(
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void,
        onDismiss: (() -> Void)? = nil
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack(path: $navPath) {
            welcomeScreen
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: OnboardingFlowStep.self) { initialStep in
                    OnboardingPostCarouselFlow(
                        mode: authMode,
                        initialStep: initialStep,
                        onDismissToCarousel: {
                            navPath.removeAll()
                        },
                        onComplete: onContinue,
                        onExplorePro: onExplorePro
                    )
                    .toolbar(.hidden, for: .navigationBar)
                }
        }
        .overlay(alignment: .topTrailing) {
            if let onDismiss, navPath.isEmpty {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .readerPodGlassCircle()
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
                .padding(.trailing, 16)
                .accessibilityLabel("Dismiss onboarding")
            }
        }
        .overlay(alignment: .topLeading) {
            #if DEBUG
            if navPath.isEmpty {
                Button {
                    isShowingDitherTuner = true
                } label: {
                    Image(systemName: "paintpalette.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .readerPodGlassCircle()
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
                .padding(.leading, 16)
                .accessibilityLabel("Tune dithering palette")
            }
            #endif
        }
        #if DEBUG
        .sheet(isPresented: $isShowingDitherTuner) {
            OnboardingDitherTunerSheet(
                color: $ditherColor,
                hexLabel: $ditherHex,
                opacity: $ditherOpacity,
                scale: $ditherScale,
                pixelSize: $ditherPixelSize,
                speed: $ditherSpeed,
                shape: $ditherShape,
                ditherType: $ditherType
            )
            .presentationDetents([.medium, .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            .presentationDragIndicator(.visible)
        }
        #endif
        .preferredColorScheme(.dark)
    }

    // MARK: - Single-Screen Welcome (Queue Any Format + Direct 3 Liquid Glass Sign-In Buttons)

    private var welcomeScreen: some View {
        ZStack(alignment: .bottom) {
            // Pure OLED black base + full-screen 8x8 Bayer simplex Metal Dithering (#566a9e slate ink, restrained screen blend)
            Color.black
                .ignoresSafeArea()

            #if DEBUG
            PaperDitheringView(
                colorBack: .black,
                colorFront: ditherColor,
                shape: ditherShape,
                type: ditherType,
                pixelSize: ditherPixelSize,
                scale: ditherScale,
                speed: ditherSpeed
            )
            .opacity(ditherOpacity)
            .blendMode(.screen)
            .ignoresSafeArea()
            .accessibilityHidden(true)
            #else
            PaperDitheringView(
                colorBack: .black,
                colorFront: Color(red: 0.337, green: 0.416, blue: 0.620),
                shape: .simplex,
                type: .bayer8x8,
                pixelSize: 2.0,
                scale: 1.6,
                speed: 0.40
            )
            .opacity(0.45)
            .blendMode(.screen)
            .ignoresSafeArea()
            .accessibilityHidden(true)
            #endif

            VStack(spacing: 0) {
                queueAnyFormatHero
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(spacing: 0) {
                    Text("Queue any format")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.top, 16)

                    Text("Save articles, PDFs, X Posts, and more\nfor offline readability")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.top, 10)
                        .padding(.horizontal, 32)
                        .fixedSize(horizontal: false, vertical: true)

                    OnboardingDirectAuthButtons(
                        onSuccessOAuth: {
                            navPath = [.survey]
                        },
                        onSelectEmail: {
                            authMode = .getStarted
                            navPath = [.email]
                        }
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 26)
                    .padding(.bottom, 22)
                    .frame(maxWidth: 460)
                }
            }
        }
    }

    // MARK: - Queue Any Format Enrichment Orbit (Native SwiftUI Port of affectUI EnrichmentOrbit)

    private var queueAnyFormatHero: some View {
        EnrichmentOrbitHeroView(
            centerAsset: "BrandAppIcon",
            orbitAssets: [
                "BrandMedium",
                "BrandSubstack",
                "BrandX",
                "BrandPDF",
                "BrandYouTube",
                "BrandNYT",
                "BrandPodcasts",
                "BrandWikipedia"
            ],
            reduceMotion: reduceMotion
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}

// MARK: - Native SwiftUI Port of affectUI Enrichment Orbit

private struct EnrichmentOrbitHeroView: View {
    let centerAsset: String
    let orbitAssets: [String]
    let reduceMotion: Bool

    private let innerRadius: CGFloat = 86
    private let outerRadius: CGFloat = 136
    private let cometPeriod: Double = 7.0
    private let orbitPeriod: Double = 22.0

    private var cometGradient: AngularGradient {
        AngularGradient(
            gradient: Gradient(stops: [
                .init(color: Color(red: 1.0, green: 0.42, blue: 0.36).opacity(0.0), location: 0.0),
                .init(color: Color(red: 1.0, green: 0.72, blue: 0.62).opacity(0.95), location: 0.05),
                .init(color: Color(red: 0.78, green: 0.66, blue: 0.90).opacity(0.95), location: 0.11),
                .init(color: Color(red: 0.66, green: 0.71, blue: 1.0).opacity(0.95), location: 0.16),
                .init(color: Color(red: 0.66, green: 0.71, blue: 1.0).opacity(0.0), location: 0.21),
                .init(color: .clear, location: 1.0)
            ]),
            center: .center
        )
    }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let elapsed = reduceMotion ? 0.0 : timeline.date.timeIntervalSinceReferenceDate
            let outerCometDeg = (elapsed.truncatingRemainder(dividingBy: cometPeriod) / cometPeriod) * 360.0
            let innerCometDeg = -outerCometDeg
            let orbitPhase = (elapsed.truncatingRemainder(dividingBy: orbitPeriod) / orbitPeriod) * 2.0 * .pi

            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.14), lineWidth: 1.2)
                    .frame(width: innerRadius * 2, height: innerRadius * 2)

                Circle()
                    .stroke(Color.white.opacity(0.22), lineWidth: 1.2)
                    .frame(width: outerRadius * 2, height: outerRadius * 2)

                Circle()
                    .trim(from: 0.0, to: 0.21)
                    .stroke(
                        cometGradient,
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
                    )
                    .frame(width: outerRadius * 2, height: outerRadius * 2)
                    .rotationEffect(.degrees(outerCometDeg - 90))

                Circle()
                    .trim(from: 0.0, to: 0.21)
                    .stroke(
                        cometGradient,
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                    )
                    .frame(width: innerRadius * 2, height: innerRadius * 2)
                    .rotationEffect(.degrees(innerCometDeg - 90))

                Image(centerAsset)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 88, height: 88)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.25), lineWidth: 1.2)
                    )
                    .shadow(color: Color.black.opacity(0.65), radius: 16, x: 0, y: 6)

                ForEach(Array(orbitAssets.enumerated()), id: \.offset) { index, assetName in
                    let baseAngle = (Double(index) / Double(max(orbitAssets.count, 1))) * 2.0 * .pi - .pi / 2.0
                    let angle = baseAngle + orbitPhase
                    let x = cos(angle) * outerRadius
                    let y = sin(angle) * outerRadius

                    Image(assetName)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.25), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.55), radius: 10, x: 0, y: 4)
                        .offset(x: x, y: y)
                }
            }
            .frame(width: (outerRadius + 34) * 2, height: (outerRadius + 34) * 2)
        }
    }
}

// MARK: - Supporting Models

enum OnboardingAuthMode: Equatable, Sendable {
    case getStarted
    case logIn
}

enum OnboardingFlowStep: Hashable, Equatable, Sendable {
    case email
    case otp
    case verifying
    case survey
    case importLibrary
    case linkSaving
    case syncNewsletters
    case proIntro
    case proReminder
    case proWelcomeGift
}

// MARK: - iOS 26+ Liquid Glass Helpers (with iOS 18+ fallback)

extension View {
    @ViewBuilder
    func readerPodGlassCapsule(prominent: Bool = false) -> some View {
        if #available(iOS 26, *) {
            if prominent {
                self
                    .background(Color.white, in: Capsule())
                    .glassEffect(.regular.interactive(), in: .capsule)
            } else {
                self
                    .glassEffect(.regular.interactive(), in: .capsule)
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
    func readerPodGlassCircle() -> some View {
        if #available(iOS 26, *) {
            self
                .glassEffect(.regular.interactive(), in: .circle)
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                )
        }
    }
}

// MARK: - Direct 3-Button Liquid Glass Auth Stack (Apple, Google, Email + HIG Native Alert)

struct OnboardingDirectAuthButtons: View {
    private enum OAuthProvider {
        case apple
        case google
    }

    let onSuccessOAuth: () -> Void
    let onSelectEmail: () -> Void

    @State private var loadingProvider: OAuthProvider? = nil
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var isShowingAlert: Bool = false

    private var isLoading: Bool {
        loadingProvider != nil
    }

    var body: some View {
        Group {
            if #available(iOS 26, *) {
                GlassEffectContainer(spacing: 12) {
                    buttonStack
                }
            } else {
                buttonStack
            }
        }
        .alert(alertTitle, isPresented: $isShowingAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
        }
    }

    private var buttonStack: some View {
        VStack(spacing: 12) {
            // 1. Continue with Apple
            Button {
                Task {
                    loadingProvider = .apple
                    do {
                        let signedIn = try await LiveServicesManager.signInWithApple()
                        if signedIn {
                            onSuccessOAuth()
                        }
                    } catch {
                        alertTitle = "Apple Sign In Failed"
                        alertMessage = error.localizedDescription
                        isShowingAlert = true
                    }
                    loadingProvider = nil
                }
            } label: {
                HStack(spacing: 10) {
                    if loadingProvider == .apple {
                        ProgressView()
                            .tint(Color(red: 0.08, green: 0.08, blue: 0.09))
                    } else {
                        Image(systemName: "apple.logo")
                            .font(.system(size: 17, weight: .semibold))
                        Text("Continue with Apple")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .readerPodGlassCapsule(prominent: true)
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            // 2. Continue with Google (real 4-color Google G icon + Liquid Glass)
            Button {
                Task {
                    loadingProvider = .google
                    do {
                        let signedIn = try await LiveServicesManager.signInWithGoogle()
                        if signedIn {
                            onSuccessOAuth()
                        }
                    } catch {
                        alertTitle = "Google Sign In Failed"
                        alertMessage = error.localizedDescription
                        isShowingAlert = true
                    }
                    loadingProvider = nil
                }
            } label: {
                HStack(spacing: 10) {
                    if loadingProvider == .google {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image("BrandGoogle")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                        Text("Continue with Google")
                            .font(.system(size: 16, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .readerPodGlassCapsule()
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            // 3. Continue with Email (Apple SF Symbol envelope.fill + Liquid Glass)
            Button {
                onSelectEmail()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "envelope.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Continue with Email")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .readerPodGlassCapsule()
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
        }
    }
}

#if DEBUG
private struct OnboardingDitherTunerSheet: View {
    @Binding var color: Color
    @Binding var hexLabel: String
    @Binding var opacity: Double
    @Binding var scale: Float
    @Binding var pixelSize: Float
    @Binding var speed: Double
    @Binding var shape: PaperDitheringShape
    @Binding var ditherType: PaperDitheringType

    private let presets: [(name: String, hex: String, color: Color)] = [
        ("Slate", "#566A9E", Color(red: 0.337, green: 0.416, blue: 0.620)),
        ("Cyan", "#00B2FF", Color(red: 0.0, green: 0.698, blue: 1.0)),
        ("Violet", "#8B5CD6", Color(red: 0.545, green: 0.361, blue: 0.839)),
        ("Coral", "#E07A5F", Color(red: 0.878, green: 0.478, blue: 0.373)),
        ("Emerald", "#2D9F7C", Color(red: 0.176, green: 0.624, blue: 0.486)),
        ("Silver", "#9AA0A6", Color(red: 0.604, green: 0.627, blue: 0.651))
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // Quick preset swatches
                    HStack(spacing: 12) {
                        ForEach(presets, id: \.hex) { preset in
                            Button {
                                color = preset.color
                                hexLabel = preset.hex
                            } label: {
                                VStack(spacing: 4) {
                                    Circle()
                                        .fill(preset.color)
                                        .frame(width: 34, height: 34)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(
                                                    hexLabel == preset.hex ? Color.white : Color.white.opacity(0.2),
                                                    lineWidth: hexLabel == preset.hex ? 2.5 : 1
                                                )
                                        )
                                    Text(preset.name)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    // Native iOS full-spectrum ColorPicker + Hex readout
                    HStack {
                        ColorPicker("Color (\(hexLabel))", selection: $color, supportsOpacity: false)
                            .font(.subheadline.weight(.medium))
                            .onChange(of: color) { _, newColor in
                                hexLabel = Self.hexString(from: newColor)
                            }
                    }

                    // Shape & Bayer matrix pickers
                    HStack(spacing: 12) {
                        Picker("Shape", selection: $shape) {
                            Text("Simplex").tag(PaperDitheringShape.simplex)
                            Text("Warp").tag(PaperDitheringShape.warp)
                            Text("Ripple").tag(PaperDitheringShape.ripple)
                            Text("Swirl").tag(PaperDitheringShape.swirl)
                            Text("Sphere").tag(PaperDitheringShape.sphere)
                            Text("Wave").tag(PaperDitheringShape.wave)
                            Text("Dots").tag(PaperDitheringShape.dots)
                        }
                        .pickerStyle(.menu)

                        Spacer()

                        Picker("Bayer", selection: $ditherType) {
                            Text("2×2").tag(PaperDitheringType.bayer2x2)
                            Text("4×4").tag(PaperDitheringType.bayer4x4)
                            Text("8×8").tag(PaperDitheringType.bayer8x8)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 150)
                    }

                    // Parameter sliders
                    tunerSlider(title: "Opacity", value: $opacity, range: 0.10...1.00, format: "%.2f")
                    tunerSlider(
                        title: "Scale",
                        value: Binding(get: { Double(scale) }, set: { scale = Float($0) }),
                        range: 0.40...2.50,
                        format: "%.2f"
                    )
                    tunerSlider(
                        title: "Pixel Size",
                        value: Binding(get: { Double(pixelSize) }, set: { pixelSize = Float($0) }),
                        range: 1.0...5.0,
                        format: "%.1f"
                    )
                    tunerSlider(title: "Speed", value: $speed, range: 0.0...1.5, format: "%.2f")
                }
                .padding(20)
            }
            .navigationTitle("Dithering Palette")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
    }

    private func tunerSlider(title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
            }
            Slider(value: value, in: range)
                .tint(color)
        }
    }

    private static func hexString(from color: Color) -> String {
        #if canImport(UIKit)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "#%02X%02X%02X", Int(round(r * 255)), Int(round(g * 255)), Int(round(b * 255)))
        #else
        return "#CUSTOM"
        #endif
    }
}
#endif

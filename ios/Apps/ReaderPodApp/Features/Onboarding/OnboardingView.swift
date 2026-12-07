import ReaderPodShaders
import SwiftUI

/// Single-screen dark charcoal editorial onboarding:
/// - "Queue any format" hero with a circular ring of 8 real brand app icons
/// - Headline & subtitle
/// - Direct 3 sign-in options below: Apple, Google (official 4-color G icon), and Email (envelope icon)
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let onContinue: () -> Void
    public let onExplorePro: () -> Void
    public let onDismiss: (() -> Void)?

    @State private var authMode: OnboardingAuthMode = .getStarted
    @State private var activeFlowStep: OnboardingFlowStep? = nil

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
        ZStack {
            if let step = activeFlowStep {
                OnboardingPostCarouselFlow(
                    mode: authMode,
                    step: Binding(
                        get: { step },
                        set: { activeFlowStep = $0 }
                    ),
                    onDismissToCarousel: {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            activeFlowStep = nil
                        }
                    },
                    onComplete: onContinue,
                    onExplorePro: onExplorePro
                )
                .transition(.move(edge: .trailing))
            } else {
                welcomeScreen
            }
        }
        .overlay(alignment: .topTrailing) {
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Color.white.opacity(0.12), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
                .padding(.trailing, 16)
                .accessibilityLabel("Dismiss onboarding")
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Single-Screen Welcome (Queue Any Format + Direct 3 Sign-In Buttons)

    private var welcomeScreen: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.055, green: 0.055, blue: 0.059)
                .ignoresSafeArea()

            // Native 120Hz Metal Paper Shaders Dithering (`sphere` + 4x4 Bayer)
            VStack(spacing: 0) {
                PaperDitheringView(
                    colorBack: Color(red: 0.055, green: 0.055, blue: 0.059),
                    colorFront: Color(red: 0.0, green: 0.66, blue: 1.0).opacity(0.32),
                    shape: .sphere,
                    type: .bayer4x4,
                    pixelSize: 2.2,
                    scale: 0.78,
                    speed: 0.85
                )
                .frame(height: 460)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .white, location: 0.0),
                            .init(color: .white.opacity(0.85), location: 0.68),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                Spacer(minLength: 0)
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)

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
                        .foregroundStyle(Color.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.top, 10)
                        .padding(.horizontal, 32)
                        .fixedSize(horizontal: false, vertical: true)

                    OnboardingDirectAuthButtons(
                        onSuccessOAuth: {
                            activeFlowStep = .survey
                        },
                        onSelectEmail: {
                            authMode = .getStarted
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                activeFlowStep = .email
                            }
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
                // Two concentric rings
                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 1.2)
                    .frame(width: innerRadius * 2, height: innerRadius * 2)

                Circle()
                    .stroke(Color.white.opacity(0.15), lineWidth: 1.2)
                    .frame(width: outerRadius * 2, height: outerRadius * 2)

                // Outer ring comet (clockwise, 7s period)
                Circle()
                    .trim(from: 0.0, to: 0.21)
                    .stroke(
                        cometGradient,
                        style: StrokeStyle(lineWidth: 2.0, lineCap: .round)
                    )
                    .frame(width: outerRadius * 2, height: outerRadius * 2)
                    .rotationEffect(.degrees(outerCometDeg - 90))

                // Inner ring comet (counter-clockwise, 7s period)
                Circle()
                    .trim(from: 0.0, to: 0.21)
                    .stroke(
                        cometGradient,
                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
                    )
                    .frame(width: innerRadius * 2, height: innerRadius * 2)
                    .rotationEffect(.degrees(innerCometDeg - 90))

                // Central circular ReaderPod App Icon
                Image(centerAsset)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 88, height: 88)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.white.opacity(0.20), lineWidth: 1.2)
                    )
                    .shadow(color: Color.black.opacity(0.55), radius: 16, x: 0, y: 6)

                // Orbiting real brand icons staying upright on the outer ring (22s period)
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
                                .strokeBorder(Color.white.opacity(0.20), lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(0.45), radius: 10, x: 0, y: 4)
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

enum OnboardingFlowStep: Equatable, Sendable {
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

// MARK: - Direct 3-Button Auth Stack (Apple, Google, Email with Real Icons)

struct OnboardingDirectAuthButtons: View {
    private enum OAuthProvider {
        case apple
        case google
    }

    let onSuccessOAuth: () -> Void
    let onSelectEmail: () -> Void

    @State private var loadingProvider: OAuthProvider? = nil
    @State private var errorMessage: String? = nil

    private var isLoading: Bool {
        loadingProvider != nil
    }

    var body: some View {
        VStack(spacing: 12) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 4)
            }

            // 1. Continue with Apple
            Button {
                Task {
                    loadingProvider = .apple
                    errorMessage = nil
                    do {
                        try await LiveServicesManager.signInWithApple()
                        onSuccessOAuth()
                    } catch {
                        errorMessage = error.localizedDescription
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
                .background(Color(red: 0.95, green: 0.95, blue: 0.96), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            // 2. Continue with Google (real 4-color Google G icon)
            Button {
                Task {
                    loadingProvider = .google
                    errorMessage = nil
                    do {
                        try await LiveServicesManager.signInWithGoogle()
                        onSuccessOAuth()
                    } catch {
                        errorMessage = error.localizedDescription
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
                            .font(.system(size: 16, weight: .medium))
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Color.white.opacity(0.12), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            // 3. Continue with Email (envelope icon)
            Button {
                onSelectEmail()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "envelope.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Continue with Email")
                        .font(.system(size: 16, weight: .medium))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Color.white.opacity(0.12), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
        }
    }
}

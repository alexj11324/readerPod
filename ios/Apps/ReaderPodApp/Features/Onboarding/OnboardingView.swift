import ReaderPodCore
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
    public let onImportFile: ((URL) async throws -> FileImportSummary)?
    public let onDismiss: (() -> Void)?

    @State private var authMode: OnboardingAuthMode = .getStarted
    @State private var navPath: [OnboardingFlowStep] = []

    public init(
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void,
        onImportFile: ((URL) async throws -> FileImportSummary)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
        self.onImportFile = onImportFile
        self.onDismiss = onDismiss
    }

    public var body: some View {
        NavigationStack(path: $navPath) {
            welcomeScreen
                .toolbar(.hidden, for: .navigationBar)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let onDismiss {
                        HStack {
                            Spacer()
                            Button(action: onDismiss) {
                                Image(systemName: "xmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .readerPodGlassCircle(interactive: true)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss onboarding")
                            .accessibilityIdentifier("onboarding.dismiss")
                        }
                        .padding(.top, 12)
                        .padding(.trailing, 16)
                    }
                }
                .navigationDestination(for: OnboardingFlowStep.self) { initialStep in
                    OnboardingPostCarouselFlow(
                        mode: authMode,
                        initialStep: initialStep,
                        onDismissToCarousel: {
                            navPath.removeAll()
                        },
                        onComplete: onContinue,
                        onExplorePro: onExplorePro,
                        onImportFile: onImportFile
                    )
                    .toolbar(.hidden, for: .navigationBar)
                }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - Single-Screen Welcome (Queue Any Format + Direct 3 Liquid Glass Sign-In Buttons)

    private var welcomeScreen: some View {
        ZStack(alignment: .bottom) {
            // Pure OLED black base + full-screen 8x8 Bayer simplex Metal Dithering (#69D2FF, opacity 0.77, scale 1.83, size 1.9)
            Color.black
                .ignoresSafeArea()

            PaperDitheringView(
                colorBack: .black,
                colorFront: Color(red: 0.412, green: 0.824, blue: 1.0),
                shape: .simplex,
                type: .bayer8x8,
                pixelSize: 1.9,
                scale: 1.83,
                speed: reduceMotion ? 0.0 : 0.40
            )
            .opacity(0.77)
            .blendMode(.screen)
            .ignoresSafeArea()
            .accessibilityHidden(true)

            GeometryReader { proxy in
                let orbitDiameter: CGFloat = 340
                let reservedFooterHeight: CGFloat = 368
                let availableHeroHeight = max(210, min(orbitDiameter, proxy.size.height - reservedFooterHeight))
                let availableHeroWidth = max(210, proxy.size.width - DesignTokens.Spacing.xxxl)
                let heroScale = min(CGFloat(1.0), min(availableHeroHeight, availableHeroWidth) / orbitDiameter)

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        queueAnyFormatHero(scale: heroScale)

                        VStack(spacing: 0) {
                            Text("Queue any format")
                                .font(DesignTokens.Typography.screenTitle)
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, DesignTokens.Spacing.xxl)

                            Text(welcomeSubtitle)
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(Color.white.opacity(0.82))
                                .multilineTextAlignment(.center)
                                .lineSpacing(3)
                                .padding(.top, 10)
                                .padding(.horizontal, DesignTokens.Spacing.xxxl)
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
                            .padding(.horizontal, DesignTokens.Spacing.xl)
                            .padding(.top, DesignTokens.Spacing.xxl)
                            .padding(.bottom, DesignTokens.Spacing.xxl)
                            .frame(maxWidth: 460)
                        }
                        .frame(maxWidth: .infinity)
                        .background(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.black.opacity(0.0), location: 0.0),
                                    .init(color: Color.black.opacity(0.68), location: 0.24),
                                    .init(color: Color.black.opacity(0.88), location: 0.65),
                                    .init(color: Color.black.opacity(0.96), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .ignoresSafeArea(edges: .bottom)
                            .allowsHitTesting(false)
                        )
                    }
                    .frame(minHeight: proxy.size.height)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }

    // MARK: - Queue Any Format Enrichment Orbit (Native SwiftUI Port of affectUI EnrichmentOrbit)

    private var isFileImportEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled)
    }

    private var welcomeSubtitle: String {
        if isFileImportEnabled {
            return "Save links & articles from Safari and any app, or import PDFs & EPUBs from Files inside ReaderPod"
        }
        return "Save articles, newsletters, and X Posts\nfrom Safari & any app to read offline"
    }

    private var welcomeOrbitAssets: [String] {
        [
            "BrandAtlantic",
            "BrandSubstack",
            "BrandX",
            isFileImportEnabled ? "BrandPDF" : "BrandEconomist",
            "BrandYouTube",
            "BrandNYT",
            "BrandPodcasts",
            "BrandWordPress"
        ]
    }

    private func queueAnyFormatHero(scale: CGFloat) -> some View {
        let scaledDiameter = 340 * scale
        return EnrichmentOrbitHeroView(
            centerAsset: "BrandAppIcon",
            orbitAssets: welcomeOrbitAssets,
            reduceMotion: reduceMotion
        )
        .scaleEffect(scale)
        .frame(width: scaledDiameter, height: scaledDiameter)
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
                    .scaleEffect(1.08)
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
                        .scaleEffect(1.08)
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
}

// MARK: - Friendly Error Mapping (P0-9 — Zero Raw Technical Strings)

enum OnboardingErrorMapper {
    static func friendlyAuthMessage(
        for error: Error,
        provider: String
    ) -> (title: String, message: String, isExpiredCode: Bool) {
        if let accountError = error as? LiveServicesManager.AccountActionError {
            switch accountError {
            case .notConfigured:
                return (
                    "Sign-In Unavailable",
                    "Sign-in isn’t configured in this build yet. Please try again later.",
                    false
                )
            case .notSignedIn:
                return (
                    "Sign In Required",
                    "Please sign in to continue.",
                    false
                )
            }
        }
        if let authError = error as? LiveServicesManager.AccountAuthError {
            return (
                "Sign-In Incomplete",
                authError.errorDescription ?? "Sign-in wasn’t completed. Please try again.",
                false
            )
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return ("No Internet Connection", "Check your internet connection and try again.", false)
            case .timedOut:
                return ("Request Timed Out", "The connection timed out. Please try again.", false)
            default:
                return ("Connection Problem", "We couldn’t reach ReaderPod right now. Check your connection and try again.", false)
            }
        }
        let combined = "\(String(describing: error)) \(error.localizedDescription)".lowercased()
        if combined.contains("expired") || combined.contains("code_expired") || combined.contains("verification_expired") {
            return (
                "Code Expired",
                "Your verification code has expired. Request a new 6-digit code to continue.",
                true
            )
        }
        if combined.contains("incorrect") || combined.contains("form_code_incorrect") || combined.contains("invalid_code") || combined.contains("verification failed") {
            return (
                "Incorrect Code",
                "That 6-digit code didn’t match. Double-check your email or request a new code.",
                false
            )
        }
        if combined.contains("too_many") || combined.contains("rate_limit") || combined.contains("too many") {
            return (
                "Too Many Attempts",
                "Please wait a moment before trying again.",
                false
            )
        }
        if combined.contains("invalid_email") || combined.contains("form_param_format_invalid") || combined.contains("email address") && combined.contains("invalid") {
            return (
                "Invalid Email",
                "Enter a valid email address and try again.",
                false
            )
        }
        if combined.contains("offline") || combined.contains("network") || combined.contains("timed out") || combined.contains("cannot connect") {
            return (
                "No Internet Connection",
                "Check your internet connection and try again.",
                false
            )
        }
        return (
            "\(provider) Sign In Failed",
            "We couldn’t complete \(provider) sign-in right now. Please try again.",
            false
        )
    }

    static func friendlyImportMessage(for error: Error) -> String {
        if let importError = error as? FileImportError, let description = importError.errorDescription {
            return description
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileReadNoPermissionError:
                return "ReaderPod doesn’t have permission to open this file. Move it to iCloud Drive or On My iPhone and try again."
            case NSFileReadNoSuchFileError:
                return "The selected file couldn’t be found. Make sure it’s downloaded to this device and try again."
            case NSFileReadCorruptFileError:
                return "This file appears damaged or unreadable. Try exporting a fresh copy and importing again."
            default:
                break
            }
        }
        return "ReaderPod couldn’t read this file. Choose a supported export format and try again."
    }
}

// MARK: - Direct 3-Button Liquid Glass Auth Stack (Apple, Google, Email + HIG Native Alert)

struct OnboardingDirectAuthButtons: View {
    private enum OAuthProvider {
        case apple
        case google

        var displayName: String {
            switch self {
            case .apple: return "Apple"
            case .google: return "Google"
            }
        }
    }

    let onSuccessOAuth: () -> Void
    let onSelectEmail: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var loadingProvider: OAuthProvider? = nil
    @State private var failedProvider: OAuthProvider? = nil
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var isShowingAlert: Bool = false

    private var isLoading: Bool {
        loadingProvider != nil
    }

    // Apple HIG Sign in with Apple contrast:
    // Dark Mode -> crisp white fill with black Apple logo & text;
    // Light Mode -> crisp black fill with white Apple logo & text.
    private var appleButtonFill: Color {
        colorScheme == .dark ? .white : .black
    }

    private var appleButtonForeground: Color {
        colorScheme == .dark ? .black : .white
    }

    private var secondaryButtonForeground: Color {
        colorScheme == .dark ? .white : .black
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
            if let retryProvider = failedProvider {
                Button("Try Again") {
                    failedProvider = nil
                    startOAuth(retryProvider)
                }
                Button("Cancel", role: .cancel) { failedProvider = nil }
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage)
        }
    }

    private func startOAuth(_ provider: OAuthProvider) {
        guard !isLoading else { return }
        Task {
            loadingProvider = provider
            defer { loadingProvider = nil }
            do {
                let signedIn: Bool
                switch provider {
                case .apple: signedIn = try await LiveServicesManager.signInWithApple()
                case .google: signedIn = try await LiveServicesManager.signInWithGoogle()
                }
                if signedIn {
                    onSuccessOAuth()
                }
            } catch {
                guard !LiveServicesManager.isUserCancelledAuthError(error) else { return }
                let mapped = OnboardingErrorMapper.friendlyAuthMessage(for: error, provider: provider.displayName)
                failedProvider = provider
                alertTitle = mapped.title
                alertMessage = mapped.message
                isShowingAlert = true
            }
        }
    }

    private var buttonStack: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            // 1. Continue with Apple (Apple HIG Dark/Light Mode high-contrast fill)
            Button {
                startOAuth(.apple)
            } label: {
                HStack(spacing: 10) {
                    if loadingProvider == .apple {
                        ProgressView()
                            .tint(appleButtonForeground)
                    } else {
                        Image(systemName: "apple.logo")
                            .font(.body.weight(.semibold))
                        Text("Continue with Apple")
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(appleButtonForeground)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(appleButtonFill, in: Capsule())
                .overlay {
                    if colorSchemeContrast == .increased {
                        Capsule()
                            .strokeBorder(
                                appleButtonForeground.opacity(0.35),
                                lineWidth: DesignTokens.Border.highContrast
                            )
                    }
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading && loadingProvider != .apple ? 0.5 : 1.0)
            .accessibilityIdentifier("onboarding.auth.apple")

            // 2. Continue with Google (real 4-color Google G icon + Liquid Glass)
            Button {
                startOAuth(.google)
            } label: {
                HStack(spacing: 10) {
                    if loadingProvider == .google {
                        ProgressView()
                            .tint(secondaryButtonForeground)
                    } else {
                        Image("BrandGoogle")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                        Text("Continue with Google")
                            .font(.callout.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(secondaryButtonForeground)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 52)
                .readerPodGlassCapsule()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading && loadingProvider != .google ? 0.5 : 1.0)
            .accessibilityIdentifier("onboarding.auth.google")

            // 3. Continue with Email (Apple SF Symbol envelope.fill + Liquid Glass)
            Button {
                onSelectEmail()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "envelope.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("Continue with Email")
                        .font(.callout.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(secondaryButtonForeground)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 52)
                .readerPodGlassCapsule()
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading ? 0.5 : 1.0)
            .accessibilityIdentifier("onboarding.auth.email")
        }
    }
}

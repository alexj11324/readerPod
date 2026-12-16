import AuthenticationServices
import ReaderPodShaders
import SwiftUI

/// Single-screen dark editorial onboarding with native `NavigationStack` transitions:
/// - Full-screen native Metal Paper Shaders Dithering (`simplex`, exact Default `#000000` + `#00b2ff`, 4x4 Bayer)
/// - Enrichment Orbit hero (circular ReaderPod App Icon + eight neutral reading and listening symbols)
/// - Direct 3 iOS 26+ Liquid Glass sign-in buttons (Apple, Google, Email) with native HIG `.alert` error handling
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let onContinue: () -> Void
    public let onExplorePro: () -> Void
    public let onImportEntries: (@MainActor ([ImportedLibraryEntry]) -> FileImportSummary?)?
    public let onDismiss: (() -> Void)?
    public let onContinueLocally: (() -> Void)?

    @State private var authMode: OnboardingAuthMode = .getStarted
    @State private var navPath: [OnboardingFlowStep] = []

    public init(
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void,
        onImportEntries: (@MainActor ([ImportedLibraryEntry]) -> FileImportSummary?)? = nil,
        onDismiss: (() -> Void)? = nil,
        onContinueLocally: (() -> Void)? = nil
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
        self.onImportEntries = onImportEntries
        self.onDismiss = onDismiss
        self.onContinueLocally = onContinueLocally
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
                        onImportEntries: onImportEntries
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
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        readingHero
                            .frame(width: 340, height: 340)
                            .scaleEffect(min(1, max(0.45, proxy.size.height / 1_040)))
                            .frame(height: min(340, max(154, proxy.size.height * 0.33)))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        VStack(spacing: 0) {
                            Text("Read on your own time")
                                .font(.title.bold())
                                .accessibilityAddTraits(.isHeader)
                                .padding(.horizontal, 20)
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .padding(.top, 10)

                            Text("Save links for later. Articles saved in full are available offline. Sign in to sync new saves.")
                                .font(.subheadline)
                                .foregroundStyle(Color.white.opacity(0.82))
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
                                },
                                onContinueLocally: onContinueLocally
                            )
                            .padding(.horizontal, 20)
                            .padding(.top, 20)
                            .frame(maxWidth: 460)
                            WelcomeResources()
                                .padding(.horizontal, 20)
                                .padding(.bottom, 12)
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

    // MARK: - ReaderPod Enrichment Orbit (Native SwiftUI Port of affectUI EnrichmentOrbit)

    private var readingHero: some View {
        EnrichmentOrbitHeroView(
            centerAsset: "BrandAppIcon",
            orbitAssets: [
                "book.closed", "doc.text", "headphones", "bookmark",
                "highlighter", "text.quote", "waveform", "newspaper"
            ],
            reduceMotion: reduceMotion
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }
}

// MARK: - Native SwiftUI Port of affectUI Enrichment Orbit

private struct WelcomeResources: View {
    @ViewBuilder private func resource(
        _ title: LocalizedStringKey, path: String, label: LocalizedStringKey
    ) -> some View {
        if let destination = URL(string: "https://getreaderpod.app/" + path) {
            Link(destination: destination) {
                Text(title)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(Text(label))
            .accessibilityIdentifier("welcome." + path)
        }
    }

    @ViewBuilder private var links: some View {
        resource("Privacy", path: "privacy", label: "Privacy Policy")
        resource("Terms", path: "terms", label: "Terms of Use")
        resource("Help", path: "support", label: "Help and Support")
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) { links }
            VStack(spacing: 8) { links }
        }
        .font(.footnote.weight(.medium))
        .foregroundStyle(.white.opacity(0.9))
        .tint(.white)
    }
}

/// Keep the platform's label, artwork and contrast, while the existing Clerk
/// session remains the sole authorization client. No second auth request.
private struct WelcomeAppleButton: UIViewRepresentable {
    var action: () -> Void

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let button = ASAuthorizationAppleIDButton(type: .continue, style: .white)
        button.cornerRadius = 26
        button.addTarget(context.coordinator, action: #selector(Coordinator.activate), for: .touchUpInside)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return button
    }

    func updateUIView(_ button: ASAuthorizationAppleIDButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = context.environment.isEnabled
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize, uiView: ASAuthorizationAppleIDButton, context: Context
    ) -> CGSize? {
        let intrinsic = uiView.intrinsicContentSize
        let proposed = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? intrinsic.width
        return CGSize(width: max(140, proposed), height: max(52, intrinsic.height))
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    @MainActor final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func activate() { action() }
    }
}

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

                    Image(systemName: assetName)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(Color(red: 0.09, green: 0.17, blue: 0.26))
                        .frame(width: 56, height: 56)
                        .background(.white.opacity(0.95))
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
            case .googleSignInIncomplete:
                return (
                    "Google Sign-In Incomplete",
                    "Google sign-in didn’t finish. Please try again.",
                    false
                )
            }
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
    var onContinueLocally: (() -> Void)? = nil

    @State private var loadingProvider: OAuthProvider? = nil
    @State private var failedProvider: OAuthProvider? = nil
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
                let mapped = OnboardingErrorMapper.friendlyAuthMessage(for: error, provider: provider.displayName)
                failedProvider = provider
                alertTitle = mapped.title
                alertMessage = mapped.message
                isShowingAlert = true
            }
            loadingProvider = nil
        }
    }

    private var buttonStack: some View {
        VStack(spacing: 12) {
            WelcomeAppleButton { startOAuth(.apple) }
                .frame(maxWidth: .infinity, minHeight: 52, maxHeight: 52)
                .disabled(isLoading)
                .opacity(isLoading ? 0.5 : 1)
                .overlay(alignment: .trailing) {
                    if loadingProvider == .apple {
                        ProgressView().tint(.black).padding(.trailing, 16).allowsHitTesting(false)
                    }
                }

            // 2. Continue with Google (real 4-color Google G icon + Liquid Glass)
            Button {
                startOAuth(.google)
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
                            .font(.body.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 52)
                .readerPodGlassCapsule()
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading && loadingProvider != .google ? 0.5 : 1.0)

            // 3. Continue with Email (Apple SF Symbol envelope.fill + Liquid Glass)
            Button {
                onSelectEmail()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "envelope.fill")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Continue with Email")
                        .font(.body.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 52)
                .readerPodGlassCapsule()
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading ? 0.5 : 1.0)

            if let onContinueLocally {
                Button("Continue without an account", action: onContinueLocally)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(minHeight: 44)
                    .accessibilityHint("New saves stay only on this device.")
                    .accessibilityIdentifier("welcome.local")
                    .disabled(isLoading)
            }
        }
    }
}

extension ReaderPodAppStore {
    /// The optional result distinguishes an invalidated picker from a
    /// successful no-op. The same store reports durable outcomes in Queue.
    var onboardingImporter: @MainActor ([ImportedLibraryEntry]) -> FileImportSummary? {
        let scope = LocalImportScope(self)
        return { [weak self] entries in
            guard let self, scope?.current(self) == true else { return nil }
            return self.importParsedEntries(entries)
        }
    }
}

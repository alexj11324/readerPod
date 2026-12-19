import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Pure Apple HIG minimalist onboarding flow (`01 · Welcome` -> `02 · Sign In` ->
/// `03/04 · Email OTP` branch -> `05 · Choose Your Interests` -> `06 · Save from Any App` ->
/// `07 · Stay Up to Date`).
///
/// Follows Apple first-party iOS 26 conventions:
/// - Pure `#FFFFFF` Light Mode and pure `#000000` Dark Mode (`Color(uiColor: .systemBackground)`)
/// - Real `BrandAppIcon` + real 4-color `BrandGoogle` + 100% native Apple SF Symbols
/// - Dynamic Type typography (`SF Pro`) and full-pill monochrome `52pt` Capsule CTAs
/// - Zero forced dark mode, zero shader/orbit bloat, zero surveys, zero premature paywall gate
public struct OnboardingView: View {
    public let onContinue: () -> Void
    public let onExplorePro: () -> Void
    public let onImportFile: ((URL) async throws -> FileImportSummary)?
    public let onDismiss: (() -> Void)?

    private let initialStepOverride: OnboardingFlowStep?
    private let resolveAccountAfterSignIn: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.openURL) private var openURL
    @State private var navPath: [OnboardingFlowStep] = []
    @State private var didApplyInitialStep: Bool = false

    public init(
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void,
        onImportFile: ((URL) async throws -> FileImportSummary)? = nil,
        onDismiss: (() -> Void)? = nil,
        resolveAccountAfterSignIn: Bool = false
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
        self.onImportFile = onImportFile
        self.onDismiss = onDismiss
        self.initialStepOverride = nil
        self.resolveAccountAfterSignIn = resolveAccountAfterSignIn
    }

    init(
        initialStep: OnboardingFlowStep?,
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void,
        onImportFile: ((URL) async throws -> FileImportSummary)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
        self.onImportFile = onImportFile
        self.onDismiss = onDismiss
        self.initialStepOverride = initialStep
        self.resolveAccountAfterSignIn = false
    }

    private struct WelcomePillar: Identifiable {
        let id: String
        let icon: String
        let title: LocalizedStringKey
        let subtitle: LocalizedStringKey
    }

    private let welcomePillars: [WelcomePillar] = [
        WelcomePillar(
            id: "discover",
            icon: "safari",
            title: "Discover Great Reads",
            subtitle: "Explore curated essays and long-form picks tailored to what you read."
        ),
        WelcomePillar(
            id: "feeds",
            icon: "dot.radiowaves.up.forward",
            title: "Follow RSS & Writers",
            subtitle: "Subscribe to RSS feeds, newsletters, and authors together in Feeds."
        ),
        WelcomePillar(
            id: "library",
            icon: "books.vertical",
            title: "Your Reading Library",
            subtitle: "Save articles, PDFs, posts, and podcasts from any app to read offline, translate, or listen."
        )
    ]

    public var body: some View {
        NavigationStack(path: $navPath) {
            welcomeScreen
                .toolbar(.hidden, for: .navigationBar)
                .navigationDestination(for: OnboardingFlowStep.self) { initialStep in
                    OnboardingPostCarouselFlow(
                        mode: resolveAccountAfterSignIn ? .logIn : .getStarted,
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
        .onAppear {
            guard !didApplyInitialStep, let initialStepOverride else { return }
            didApplyInitialStep = true
            navPath = [initialStepOverride]
        }
    }

    // MARK: - 01 · Welcome (Apple First-Party 3-Row Feature List)

    private var welcomeScreen: some View {
        ZStack {
            DesignTokens.Colors.systemBackground
                .ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if let onDismiss {
                        HStack {
                            Spacer()
                            Button(action: onDismiss) {
                                Image(systemName: "xmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 44, height: 44)
                                    .background(onboardingSecondarySurface, in: Circle())
                                    .overlay(
                                        Circle()
                                            .strokeBorder(
                                                DesignTokens.Colors.hairlineBorder(
                                                    for: colorScheme,
                                                    contrast: colorSchemeContrast
                                                ),
                                                lineWidth: DesignTokens.Border.hairline
                                            )
                                    )
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss onboarding")
                            .accessibilityIdentifier("onboarding.dismiss")
                        }
                        .padding(.top, DesignTokens.Spacing.sm)
                        .padding(.trailing, -DesignTokens.Spacing.md)
                    }

                    OnboardingAppIconBadge(size: 54, cornerRadius: 13)
                        .padding(.top, onDismiss == nil ? 44 : DesignTokens.Spacing.md)
                        .accessibilityHidden(true)

                    Text("Welcome to ReaderPod")
                        .font(DesignTokens.Typography.screenTitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.lg)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("onboarding.welcome.title")

                    VStack(alignment: .leading, spacing: 28) {
                        ForEach(welcomePillars) { pillar in
                            HStack(alignment: .top, spacing: DesignTokens.Spacing.lg) {
                                Image(systemName: pillar.icon)
                                    .font(.title2.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 36, height: 36, alignment: .center)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                                    Text(pillar.title)
                                        .font(DesignTokens.Typography.cardTitle)
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)

                                    Text(pillar.subtitle)
                                        .font(DesignTokens.Typography.subheadline)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.top, DesignTokens.Spacing.xxxl)
                    .padding(.bottom, DesignTokens.Spacing.xxl)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxxl)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    Image(systemName: "lock.shield.fill")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    HStack(spacing: 0) {
                        Text("Your reading library and highlights stay private to your account. ")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    Button {
                        if let url = URL(string: "https://getreaderpod.app/privacy") {
                            openURL(url)
                        }
                    } label: {
                        Text("See how your data is managed…")
                            .font(DesignTokens.Typography.caption)
                            .underline()
                            .foregroundStyle(.primary)
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, -10)
                    .accessibilityIdentifier("onboarding.welcome.privacyLink")
                }
                .padding(.horizontal, DesignTokens.Spacing.sm)

                OnboardingPrimaryCapsuleButton(title: "Continue") {
                    navPath = [.signIn]
                }
                .accessibilityIdentifier("onboarding.welcome.continue")
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.md)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private var onboardingSecondarySurface: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #else
        DesignTokens.Colors.groupedSurface
        #endif
    }
}

// MARK: - Shared Apple HIG Onboarding Primitives

struct OnboardingAppIconBadge: View {
    let size: CGFloat
    let cornerRadius: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Image("BrandAppIcon")
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay {
                if colorScheme == .dark || colorSchemeContrast == .increased {
                    shape.strokeBorder(
                        DesignTokens.Colors.hairlineBorder(
                            for: colorScheme,
                            contrast: colorSchemeContrast
                        ),
                        lineWidth: DesignTokens.Border.hairline
                    )
                }
            }
    }
}

struct OnboardingPrimaryCapsuleButton: View {
    let title: LocalizedStringKey
    var systemImage: String? = nil
    var isLoading: Bool = false
    var isDisabled: Bool = false
    let action: () -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                if isLoading {
                    ProgressView()
                        .tint(DesignTokens.Colors.systemBackground)
                } else {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .font(.body.weight(.semibold))
                    }
                    Text(title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(DesignTokens.Colors.systemBackground)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Color.primary, in: Capsule())
            .overlay {
                if colorSchemeContrast == .increased {
                    Capsule()
                        .strokeBorder(
                            DesignTokens.Colors.systemBackground.opacity(0.35),
                            lineWidth: DesignTokens.Border.highContrast
                        )
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled || isLoading)
        .opacity(isDisabled ? 0.38 : 1.0)
    }
}

// MARK: - Supporting Models

enum OnboardingAuthMode: Equatable, Sendable {
    case getStarted
    case logIn
}

enum OnboardingFlowStep: Hashable, Equatable, Sendable {
    case signIn
    case email
    case otp
    case verifying
    case pickTopics
    case saveFromAnyApp
    case notifications
}

struct OnboardingTopicOption: Identifiable, Hashable, Sendable {
    let slug: String
    let title: String
    let systemImage: String
    let defaultSelected: Bool

    var id: String { slug }

    /// Canonical topics aligned with `backend/apps/discovery/supply.py` taxonomies.
    static var allTopics: [OnboardingTopicOption] {
        [
            OnboardingTopicOption(slug: "ai", title: String(localized: "AI"), systemImage: "brain", defaultSelected: true),
            OnboardingTopicOption(slug: "tech", title: String(localized: "Technology"), systemImage: "cpu", defaultSelected: true),
            OnboardingTopicOption(slug: "design", title: String(localized: "Design"), systemImage: "paintbrush.pointed", defaultSelected: false),
            OnboardingTopicOption(slug: "science", title: String(localized: "Science"), systemImage: "atom", defaultSelected: true),
            OnboardingTopicOption(slug: "business", title: String(localized: "Business"), systemImage: "chart.line.uptrend.xyaxis", defaultSelected: false),
            OnboardingTopicOption(slug: "classic-longform", title: String(localized: "Essays"), systemImage: "text.quote", defaultSelected: false),
            OnboardingTopicOption(slug: "software-engineering", title: String(localized: "Engineering"), systemImage: "chevron.left.forwardslash.chevron.right", defaultSelected: false),
            OnboardingTopicOption(slug: "history", title: String(localized: "History"), systemImage: "building.columns", defaultSelected: false),
            OnboardingTopicOption(slug: "philosophy", title: String(localized: "Philosophy"), systemImage: "lightbulb", defaultSelected: false),
            OnboardingTopicOption(slug: "culture", title: String(localized: "Culture"), systemImage: "globe", defaultSelected: false),
            OnboardingTopicOption(slug: "finance", title: String(localized: "Finance"), systemImage: "banknote", defaultSelected: false),
            OnboardingTopicOption(slug: "health", title: String(localized: "Health"), systemImage: "heart", defaultSelected: false)
        ]
    }

    static let defaultSelectedSlugs: Set<String> = ["ai", "tech", "science"]
}

// MARK: - Friendly Error Mapping (P0-9 — Zero Raw Technical Strings)

enum OnboardingErrorMapper {
    static func friendlyAuthMessage(
        for error: Error,
        provider: String
    ) -> (title: String, message: String, isExpiredCode: Bool, isFallback: Bool) {
        if let accountError = error as? LiveServicesManager.AccountActionError {
            switch accountError {
            case .notConfigured:
                return (
                    String(localized: "Sign-In Unavailable"),
                    String(localized: "Sign-in isn’t configured in this build yet. Please try again later."),
                    false,
                    false
                )
            case .notSignedIn:
                return (
                    String(localized: "Sign In Required"),
                    String(localized: "Please sign in to continue."),
                    false,
                    false
                )
            }
        }
        if let authError = error as? LiveServicesManager.AccountAuthError {
            return (
                String(localized: "Sign-In Incomplete"),
                authError.errorDescription ?? String(localized: "Sign-in wasn’t completed. Please try again."),
                false,
                false
            )
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return (String(localized: "No Internet Connection"), String(localized: "Check your internet connection and try again."), false, false)
            case .timedOut:
                return (String(localized: "Request Timed Out"), String(localized: "The connection timed out. Please try again."), false, false)
            default:
                return (String(localized: "Connection Problem"), String(localized: "We couldn’t reach ReaderPod right now. Check your connection and try again."), false, false)
            }
        }
        let combined = "\(String(describing: error)) \(error.localizedDescription)".lowercased()
        if combined.contains("expired") || combined.contains("code_expired") || combined.contains("verification_expired") {
            return (
                String(localized: "Code Expired"),
                String(localized: "Your verification code has expired. Request a new 6-digit code to continue."),
                true,
                false
            )
        }
        if combined.contains("incorrect") || combined.contains("form_code_incorrect") || combined.contains("invalid_code") || combined.contains("verification failed") {
            return (
                String(localized: "Incorrect Code"),
                String(localized: "That 6-digit code didn’t match. Double-check your email or request a new code."),
                false,
                false
            )
        }
        if combined.contains("too_many") || combined.contains("rate_limit") || combined.contains("too many") {
            return (
                String(localized: "Too Many Attempts"),
                String(localized: "Please wait a moment before trying again."),
                false,
                false
            )
        }
        if combined.contains("invalid_email") || combined.contains("form_param_format_invalid") || combined.contains("email address") && combined.contains("invalid") {
            return (
                String(localized: "Invalid Email"),
                String(localized: "Enter a valid email address and try again."),
                false,
                false
            )
        }
        if combined.contains("offline") || combined.contains("network") || combined.contains("timed out") || combined.contains("cannot connect") {
            return (
                String(localized: "No Internet Connection"),
                String(localized: "Check your internet connection and try again."),
                false,
                false
            )
        }
        return (
            String(localized: "\(provider) Sign In Failed"),
            String(localized: "We couldn’t complete \(provider) sign-in right now. Please try again."),
            false,
            true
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
                return String(localized: "ReaderPod doesn’t have permission to open this file. Move it to iCloud Drive or On My iPhone and try again.")
            case NSFileReadNoSuchFileError:
                return String(localized: "The selected file couldn’t be found. Make sure it’s downloaded to this device and try again.")
            case NSFileReadCorruptFileError:
                return String(localized: "This file appears damaged or unreadable. Try exporting a fresh copy and importing again.")
            default:
                break
            }
        }
        return String(localized: "ReaderPod couldn’t read this file. Choose a supported export format and try again.")
    }
}

// MARK: - Apple HIG Monochrome 3-Button Auth Stack (Apple, Google, Email + Native HIG Alert)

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

    private var secondarySurface: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #else
        DesignTokens.Colors.groupedSurface
        #endif
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.md) {
            // 1. Continue with Apple (Primary high-contrast monochrome capsule)
            Button {
                startOAuth(.apple)
            } label: {
                HStack(spacing: 10) {
                    if loadingProvider == .apple {
                        ProgressView()
                            .tint(DesignTokens.Colors.systemBackground)
                    } else {
                        Image(systemName: "apple.logo")
                            .font(.body.weight(.semibold))
                        Text("Continue with Apple")
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(DesignTokens.Colors.systemBackground)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(Color.primary, in: Capsule())
                .overlay {
                    if colorSchemeContrast == .increased {
                        Capsule()
                            .strokeBorder(
                                DesignTokens.Colors.systemBackground.opacity(0.35),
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

            // 2. Continue with Google (Official 4-color BrandGoogle + secondarySystemBackground capsule)
            Button {
                startOAuth(.google)
            } label: {
                HStack(spacing: 10) {
                    if loadingProvider == .google {
                        ProgressView()
                            .tint(.primary)
                    } else {
                        Image("BrandGoogle")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                        Text("Continue with Google")
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(secondarySurface, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            DesignTokens.Colors.hairlineBorder(
                                for: colorScheme,
                                contrast: colorSchemeContrast
                            ),
                            lineWidth: DesignTokens.Border.hairline
                        )
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading && loadingProvider != .google ? 0.5 : 1.0)
            .accessibilityIdentifier("onboarding.auth.google")

            // 3. Continue with Email (Apple SF Symbol envelope.fill + secondarySystemBackground capsule)
            Button {
                onSelectEmail()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "envelope.fill")
                        .font(.subheadline.weight(.semibold))
                    Text("Continue with Email")
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(secondarySurface, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            DesignTokens.Colors.hairlineBorder(
                                for: colorScheme,
                                contrast: colorSchemeContrast
                            ),
                            lineWidth: DesignTokens.Border.hairline
                        )
                )
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
            .opacity(isLoading ? 0.5 : 1.0)
            .accessibilityIdentifier("onboarding.auth.email")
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
}

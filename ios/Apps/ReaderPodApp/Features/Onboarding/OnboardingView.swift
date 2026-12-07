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
            VStack(spacing: 0) {
                Color(red: 0.086, green: 0.086, blue: 0.090)
                Color(red: 0.055, green: 0.055, blue: 0.059)
                    .frame(height: 330)
            }
            .ignoresSafeArea()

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

    // MARK: - Queue Any Format 8-Icon Ring (Real Brand Icons)

    private var queueAnyFormatHero: some View {
        let iconAssets: [String] = [
            "BrandMedium",
            "BrandSubstack",
            "BrandX",
            "BrandPDF",
            "BrandYouTube",
            "BrandNYT",
            "BrandPodcasts",
            "BrandWikipedia"
        ]

        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.06), lineWidth: 1)
                .frame(width: 224, height: 224)

            ForEach(Array(iconAssets.enumerated()), id: \.offset) { index, assetName in
                let angle = (Double(index) / Double(iconAssets.count)) * 2.0 * .pi - .pi / 2.0
                let radius: CGFloat = 112
                let x = cos(angle) * radius
                let y = sin(angle) * radius

                Image(assetName)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 56, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.35), radius: 8, x: 0, y: 4)
                    .offset(x: x, y: y)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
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
                            .frame(width: 18, height: 18)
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

import SwiftUI

/// Dark charcoal editorial onboarding experience aligned 1:1 with Figma 01A, 01B & 01C:
/// Flat #141414 canvas, 5-slide carousel (3 stacked serif testimonial cards on Slide 1,
/// circular 8-icon ring "Queue any format" on Slide 2), 5 pagination dots, side-by-side
/// [Get Started] + [Log In] pills, compact 3-pill bottom Auth overlay, full-screen Email &
/// 4-box OTP flow with live Clerk auth + countdown timer, and post-auth onboarding funnel.
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL

    public let onContinue: () -> Void
    public let onExplorePro: () -> Void
    public let onDismiss: (() -> Void)?

    @State private var currentSlide: Int = 0
    @State private var isShowingAuthOverlay: Bool = false
    @State private var authMode: OnboardingAuthMode = .getStarted
    @State private var activeFlowStep: OnboardingFlowStep? = nil

    private let slides: [OnboardingSlide] = [
        OnboardingSlide(
            title: "Loved by readers",
            subtitle: "Join 100,000+ serious readers\nwho choose ReaderPod"
        ),
        OnboardingSlide(
            title: "Queue any format",
            subtitle: "Save articles, PDFs, X Posts, and more\nfor offline readability"
        ),
        OnboardingSlide(
            title: "Listen to anything",
            subtitle: "Natural narration that follows along\nword by word as you read"
        ),
        OnboardingSlide(
            title: "Read across languages",
            subtitle: "Seamless bilingual reading for\nglobal essays and newsletters"
        ),
        OnboardingSlide(
            title: "Highlight & remember",
            subtitle: "Capture key passages and revisit\nyour best ideas anytime"
        )
    ]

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
                carouselScreen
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

    // MARK: - Carousel Welcome Screen (Figma 29:454 & 29:499)

    private var carouselScreen: some View {
        ZStack(alignment: .bottom) {
            // Flat dark charcoal canvas (#141414 top, #0D0D0D bottom) — no purple glow
            VStack(spacing: 0) {
                Color(red: 0.086, green: 0.086, blue: 0.090)
                Color(red: 0.055, green: 0.055, blue: 0.059)
                    .frame(height: 295)
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                // Hero Carousel (5 slides)
                TabView(selection: $currentSlide) {
                    testimonialsHeroSlide
                        .tag(0)
                    queueAnyFormatHeroSlide
                        .tag(1)
                    featureHeroSlide(
                        symbol: "headphones",
                        tint: Color(red: 0.56, green: 0.48, blue: 0.96),
                        chips: ["1.0x", "1.5x", "Natural Voice", "Offline"]
                    )
                    .tag(2)
                    featureHeroSlide(
                        symbol: "character.book.closed",
                        tint: Color(red: 0.25, green: 0.72, blue: 0.56),
                        chips: ["English", "简体中文", "Side-by-Side"]
                    )
                    .tag(3)
                    featureHeroSlide(
                        symbol: "highlighter",
                        tint: Color(red: 0.94, green: 0.74, blue: 0.28),
                        chips: ["Highlights", "Notes", "Notebook"]
                    )
                    .tag(4)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Headline, Subtitle, 5 Pagination Dots & Side-by-Side CTAs
                VStack(spacing: 0) {
                    Text(slides[currentSlide].title)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.top, 24)

                    Text(slides[currentSlide].subtitle)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.55))
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.top, 10)
                        .padding(.horizontal, 32)
                        .fixedSize(horizontal: false, vertical: true)

                    // 5 pagination dots matching Figma 29:454
                    HStack(spacing: 8) {
                        ForEach(0..<slides.count, id: \.self) { index in
                            if index == currentSlide {
                                Capsule()
                                    .fill(Color.white.opacity(0.28))
                                    .frame(width: 28, height: 6)
                                    .overlay(alignment: .leading) {
                                        Capsule()
                                            .fill(Color.white)
                                            .frame(width: 14, height: 6)
                                    }
                            } else {
                                Circle()
                                    .fill(Color.white.opacity(0.28))
                                    .frame(width: 6, height: 6)
                            }
                        }
                    }
                    .padding(.top, 22)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: currentSlide)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Slide \(currentSlide + 1) of \(slides.count)")

                    // Side-by-side [Get Started] + [Log In] pills
                    HStack(spacing: 12) {
                        Button {
                            authMode = .getStarted
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88)) {
                                isShowingAuthOverlay = true
                            }
                        } label: {
                            Text("Get Started")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                                .frame(maxWidth: .infinity)
                                .frame(height: 54)
                                .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            authMode = .logIn
                            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.88)) {
                                isShowingAuthOverlay = true
                            }
                        } label: {
                            Text("Log In")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 112)
                                .frame(height: 54)
                                .background(Color.white.opacity(0.08), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 26)
                    .padding(.bottom, 22)
                    .frame(maxWidth: 460)
                }
            }

            // Compact 3-pill Auth Method Overlay (Figma 29:556 / 30:3369)
            if isShowingAuthOverlay {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                            isShowingAuthOverlay = false
                        }
                    }

                OnboardingAuthMethodCard(
                    mode: authMode,
                    onSuccessOAuth: {
                        isShowingAuthOverlay = false
                        if authMode == .logIn {
                            onContinue()
                        } else {
                            activeFlowStep = .survey
                        }
                    },
                    onSelectEmail: {
                        isShowingAuthOverlay = false
                        activeFlowStep = .email
                    }
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: - Slide 1: 3 Stacked Serif Testimonial Cards (Figma 29:454)

    private var testimonialsHeroSlide: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 16)

            stackedTestimonialCard(
                quote: "Highly recommend ReaderPod.",
                author: "Patrick Collison, Stripe CEO",
                monogram: "PC",
                monogramBg: Color(red: 0.42, green: 0.34, blue: 0.29),
                monogramFg: .white
            )

            stackedTestimonialCard(
                quote: "Vastly improves over read-later apps like Pocket and Instapaper.",
                author: "The Wall Street Journal",
                monogram: "WSJ",
                monogramBg: Color(red: 0.93, green: 0.93, blue: 0.94),
                monogramFg: Color(red: 0.10, green: 0.10, blue: 0.11),
                isSerifMonogram: true
            )

            stackedTestimonialCard(
                quote: "Best looking reading app on the planet.",
                author: "David Pierce, The Verge",
                monogram: "DP",
                monogramBg: Color(red: 0.50, green: 0.47, blue: 0.85),
                monogramFg: .white
            )

            Spacer(minLength: 12)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 460)
    }

    private func stackedTestimonialCard(
        quote: String,
        author: String,
        monogram: String,
        monogramBg: Color,
        monogramFg: Color,
        isSerifMonogram: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(quote)
                .font(.system(size: 19, weight: .regular, design: .serif))
                .foregroundStyle(.white.opacity(0.95))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(monogramBg)
                        .frame(width: 24, height: 24)
                    Text(monogram)
                        .font(.system(size: monogram.count > 2 ? 8 : 9, weight: .bold, design: isSerifMonogram ? .serif : .default))
                        .foregroundStyle(monogramFg)
                }

                Text(author)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.48))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.085), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Slide 2: Queue Any Format 8-Icon Ring (Figma 29:499)

    private var queueAnyFormatHeroSlide: some View {
        let badges: [(label: String?, symbol: String?, bg: Color, fg: Color)] = [
            (nil, "safari.fill", Color.white, Color(red: 0.14, green: 0.54, blue: 0.96)),
            (nil, "bookmark.fill", Color(red: 1.0, green: 0.36, blue: 0.05), .white),
            ("𝕏", nil, Color(red: 0.08, green: 0.08, blue: 0.09), .white),
            ("PDF", nil, Color(red: 0.65, green: 0.11, blue: 0.12), .white),
            (nil, "play.rectangle.fill", Color.white, Color(red: 0.88, green: 0.14, blue: 0.25)),
            ("T", nil, Color.white, Color(red: 0.08, green: 0.08, blue: 0.09)),
            (nil, "antenna.radiowaves.left.and.right", Color(red: 0.56, green: 0.24, blue: 0.78), .white),
            ("W", nil, Color(red: 0.82, green: 0.90, blue: 0.97), Color(red: 0.14, green: 0.45, blue: 0.62))
        ]

        return ZStack {
            Circle()
                .stroke(Color.white.opacity(0.06), lineWidth: 1)
                .frame(width: 224, height: 224)

            ForEach(Array(badges.enumerated()), id: \.offset) { index, badge in
                let angle = (Double(index) / Double(badges.count)) * 2.0 * .pi - .pi / 2.0
                let radius: CGFloat = 112
                let x = cos(angle) * radius
                let y = sin(angle) * radius

                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(badge.bg)
                        .frame(width: 56, height: 56)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                        )

                    if let symbol = badge.symbol {
                        Image(systemName: symbol)
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(badge.fg)
                    } else if let label = badge.label {
                        Text(label)
                            .font(.system(size: label.count > 1 ? 15 : 24, weight: .bold, design: label == "T" ? .serif : .default))
                            .foregroundStyle(badge.fg)
                    }
                }
                .offset(x: x, y: y)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    private func featureHeroSlide(symbol: String, tint: Color, chips: [String]) -> some View {
        VStack(spacing: 22) {
            ZStack {
                Circle()
                    .fill(tint.opacity(0.16))
                    .frame(width: 112, height: 112)
                Image(systemName: symbol)
                    .font(.system(size: 42, weight: .medium))
                    .foregroundStyle(tint)
            }

            HStack(spacing: 8) {
                ForEach(chips, id: \.self) { chip in
                    Text(chip)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.08), in: Capsule())
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Supporting Models

struct OnboardingSlide: Sendable {
    let title: String
    let subtitle: String
}

enum OnboardingAuthMode: Equatable, Sendable {
    case getStarted
    case logIn

    var appleLabel: String {
        self == .logIn ? "Sign in with Apple" : "Continue with Apple"
    }

    var googleLabel: String {
        self == .logIn ? "Sign in with Google" : "Continue with Google"
    }

    var emailLabel: String {
        self == .logIn ? "Sign in with Email" : "Continue with Email"
    }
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

// MARK: - Compact 3-Pill Auth Method Card (Figma 29:556 & 30:3369)

struct OnboardingAuthMethodCard: View {
    private enum OAuthProvider {
        case apple
        case google
    }

    let mode: OnboardingAuthMode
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
                HStack(spacing: 8) {
                    if loadingProvider == .apple {
                        ProgressView()
                            .tint(Color(red: 0.08, green: 0.08, blue: 0.09))
                    } else {
                        Image(systemName: "apple.logo")
                            .font(.system(size: 16, weight: .semibold))
                        Text(mode.appleLabel)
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
                HStack(spacing: 8) {
                    if loadingProvider == .google {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Text(mode.googleLabel)
                            .font(.system(size: 16, weight: .medium))
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading)

            Button {
                onSelectEmail()
            } label: {
                ZStack {
                    Text(mode.emailLabel)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.white)

                    if mode == .logIn {
                        HStack {
                            Spacer()
                            Text("Last used")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color(red: 0.16, green: 0.48, blue: 0.96), in: Capsule())
                                .padding(.trailing, 14)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Color.white.opacity(0.14), in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(isLoading)
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(Color(red: 0.12, green: 0.12, blue: 0.13))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
        )
        .frame(maxWidth: 460)
    }
}


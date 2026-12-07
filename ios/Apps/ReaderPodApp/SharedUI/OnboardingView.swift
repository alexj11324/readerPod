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

private struct OnboardingSlide: Sendable {
    let title: String
    let subtitle: String
}

private enum OnboardingAuthMode: Equatable, Sendable {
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

private enum OnboardingFlowStep: Equatable, Sendable {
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

private struct OnboardingAuthMethodCard: View {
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

// MARK: - Full-Screen Auth & Post-Auth Onboarding Funnel (Figma 29:611–31:1821)

private struct OnboardingPostCarouselFlow: View {
    let mode: OnboardingAuthMode
    @Binding var step: OnboardingFlowStep
    let onDismissToCarousel: () -> Void
    let onComplete: () -> Void
    let onExplorePro: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var email: String = ""
    @State private var otpCode: String = ""
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil
    @State private var emailFlow: ClerkEmailFlow? = nil
    @State private var resendSeconds: Int = 60
    @State private var resendTrigger: Int = 0
    @State private var selectedUseCases: Set<String> = []
    @State private var hasSentImportInstructions: Bool = false
    @FocusState private var isEmailFocused: Bool
    @FocusState private var isOTPFocused: Bool

    private let useCaseOptions: [(id: String, title: String, subtitle: String)] = [
        ("read_later", "Read later", "Save articles from the web"),
        ("newsletters", "Newsletters", "Sync your newsletters"),
        ("rss", "RSS", "Follow feeds"),
        ("discovery", "Discovery", "Discover new things to read")
    ]

    private var cleanEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isEmailValid: Bool {
        cleanEmail.contains("@") && cleanEmail.contains(".")
    }

    private var sanitizedOTP: String {
        String(otpCode.filter(\.isNumber).prefix(6))
    }

    private let otpBoxCount: Int = 6

    var body: some View {
        ZStack {
            Color(red: 0.08, green: 0.08, blue: 0.085)
                .ignoresSafeArea()

            switch step {
            case .email:
                emailEntryScreen
            case .otp:
                otpScreen
            case .verifying:
                verifyingScreen
            case .survey:
                useCaseSurveyScreen
            case .importLibrary:
                importLibraryScreen
            case .linkSaving:
                linkSavingScreen
            case .syncNewsletters:
                syncNewslettersScreen
            case .proIntro:
                proIntroScreen
            case .proReminder:
                proReminderScreen
            case .proWelcomeGift:
                proWelcomeGiftScreen
            }
        }
        .task(id: resendTrigger) {
            guard resendTrigger > 0 else { return }
            resendSeconds = 60
            while resendSeconds > 0 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if resendSeconds > 0 {
                    resendSeconds -= 1
                }
            }
        }
    }

    // MARK: 05/06 · Email Entry (Figma 29:611 & 29:634)

    private var emailEntryScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            circularBackButton {
                onDismissToCarousel()
            }

            Text("What's your email?")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white)
                .padding(.top, 24)

            TextField("Your email", text: $email)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isEmailFocused)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 52)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            isEmailFocused || !email.isEmpty ? Color.white.opacity(0.85) : Color.white.opacity(0.14),
                            lineWidth: isEmailFocused || !email.isEmpty ? 1.5 : 1
                        )
                )
                .padding(.top, 18)

            Text("We'll send you a confirmation email.")
                .font(.system(size: 13))
                .foregroundStyle(Color.white.opacity(0.45))
                .padding(.top, 12)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.top, 10)
            }

            Spacer()

            Button {
                submitEmail()
            } label: {
                Group {
                    if isLoading {
                        ProgressView()
                            .tint(.black)
                    } else {
                        Text("Continue")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isEmailValid ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.white.opacity(0.35))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(
                    isEmailValid ? Color(red: 0.95, green: 0.95, blue: 0.96) : Color.white.opacity(0.12),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(isLoading || !isEmailValid)
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 20)
        .onAppear {
            isEmailFocused = true
        }
    }

    // MARK: 07/08 · Check Your Email OTP (Figma 29:728 & 29:791)

    private var otpScreen: some View {
        VStack(alignment: .leading, spacing: 0) {
            circularBackButton {
                step = .email
            }

            Text("Check your email")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white)
                .padding(.top, 24)

            Text("We just sent an email to \(cleanEmail.isEmpty ? "your email" : cleanEmail). Enter the code below or click the link inside. Make sure to check your spam folder.")
                .font(.system(size: 14))
                .foregroundStyle(Color.white.opacity(0.55))
                .lineSpacing(3)
                .padding(.top, 10)

            Button {
                if resendSeconds == 0 {
                    submitEmail()
                }
            } label: {
                Text("Didn't receive the email?")
                    .font(.system(size: 13))
                    .underline()
                    .foregroundStyle(Color.white.opacity(0.65))
            }
            .buttonStyle(.plain)
            .padding(.top, 10)

            // 6-box OTP visual field matching Clerk's 6-digit codes
            ZStack {
                TextField("", text: $otpCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused($isOTPFocused)
                    .opacity(0.01)
                    .frame(height: 60)
                    .onChange(of: otpCode) { _, newValue in
                        let filtered = String(newValue.filter(\.isNumber).prefix(6))
                        if filtered != newValue {
                            otpCode = filtered
                        }
                        if filtered.count == 6 {
                            verifyOTP(code: filtered)
                        }
                    }

                HStack(spacing: 10) {
                    let digits = Array(sanitizedOTP)
                    ForEach(0..<otpBoxCount, id: \.self) { index in
                        let char = index < digits.count ? String(digits[index]) : ""
                        let isActive = index == digits.count
                        ZStack {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(0.05))
                                .frame(height: 62)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(
                                            isActive ? Color.white.opacity(0.85) : Color.white.opacity(0.14),
                                            lineWidth: isActive ? 1.5 : 1
                                        )
                                )

                            if char.isEmpty {
                                Circle()
                                    .fill(Color.white.opacity(0.18))
                                    .frame(width: 6, height: 6)
                            } else {
                                Text(char)
                                    .font(.system(size: 22, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    isOTPFocused = true
                }
            }
            .padding(.top, 24)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.top, 10)
            }

            VStack(spacing: 12) {
                Button {
                    if sanitizedOTP.count == 6 {
                        verifyOTP(code: sanitizedOTP)
                    } else if let mailURL = URL(string: "message://") {
                        openURL(mailURL)
                    }
                } label: {
                    Text(sanitizedOTP.count == 6 ? "Continue" : "Open email app")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color(red: 0.95, green: 0.95, blue: 0.96), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    guard resendSeconds == 0 else { return }
                    submitEmail()
                } label: {
                    Text(resendSeconds > 0 ? "Resend email (\(resendSeconds)s)" : "Resend email")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(resendSeconds > 0 ? Color.white.opacity(0.38) : .white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(resendSeconds > 0)
            }
            .padding(.top, 24)

            Spacer()
        }
        .padding(.horizontal, 20)
        .onAppear {
            isOTPFocused = true
        }
    }

    // MARK: 09 · Verifying Account (Figma 29:855)

    private var verifyingScreen: some View {
        VStack {
            Spacer()
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: 10/11 · Use Case Survey (Figma 29:872 & 31:1474)

    private var useCaseSurveyScreen: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 48)

            Text("What will you use\nReaderPod for?")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)

            Text("Select all that apply. This doesn't\nlimit your options in the app.")
                .font(.system(size: 14))
                .foregroundStyle(Color.white.opacity(0.50))
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .padding(.top, 10)

            VStack(spacing: 12) {
                ForEach(useCaseOptions, id: \.id) { option in
                    let isSelected = selectedUseCases.contains(option.id)
                    Button {
                        if isSelected {
                            selectedUseCases.remove(option.id)
                        } else {
                            selectedUseCases.insert(option.id)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(option.title)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                Text(option.subtitle)
                                    .font(.system(size: 13))
                                    .foregroundStyle(Color.white.opacity(0.50))
                            }
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                .font(.system(size: 20))
                                .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.35))
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 16)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.white.opacity(isSelected ? 0.10 : 0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.white.opacity(0.85) : Color.white.opacity(0.10),
                                    lineWidth: isSelected ? 1.5 : 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 28)

            Spacer()

            Button {
                step = .importLibrary
            } label: {
                Text("Continue")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                    .frame(maxWidth: .infinity)
                    .frame(height: 54)
                    .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 22)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 460)
    }

    // MARK: 12/13 · Import a Library (Figma 31:1504 & 31:1564)

    private var importLibraryScreen: some View {
        VStack(spacing: 0) {
            // Tilted article preview hero
            VStack(alignment: .leading, spacing: 12) {
                ForEach([
                    ("PG", Color.orange, "How to Do Great Work", "Paul Graham · 2023"),
                    ("PG", Color.orange, "The Need to Read", "Paul Graham · 2022"),
                    ("SW", Color.blue, "Things we learned about LLMs", "Simon Willison · 2024"),
                    ("OB", Color.gray, "Treat your to-read pile like a river", "Oliver Burkeman · 2021")
                ], id: \.2) { badge, color, title, meta in
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(color.opacity(0.85))
                            .frame(width: 34, height: 34)
                            .overlay(
                                Text(badge)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(meta)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.45))
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .padding(20)
            .rotationEffect(.degrees(-5))
            .padding(.top, 20)

            Spacer()

            Text("Import a library?")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)

            Text("Import from Pocket, Instapaper,\nReadwise, or another service")
                .font(.system(size: 14))
                .foregroundStyle(Color.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.top, 10)

            HStack(spacing: 12) {
                Button {
                    hasSentImportInstructions = true
                } label: {
                    Text(hasSentImportInstructions ? "✓ Sent!" : "Email Instructions")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    step = .linkSaving
                } label: {
                    Text(hasSentImportInstructions ? "Next" : "Skip")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 96)
                        .frame(height: 54)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 26)
            .padding(.bottom, 22)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 460)
    }

    // MARK: 14 · Set Up Link Saving (Figma 31:1626)

    private var linkSavingScreen: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)

            // Share Sheet illustration card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Apps")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.black.opacity(0.7))
                    Spacer()
                    Text("Edit")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                }
                ForEach(["AirDrop", "Messages", "ReaderPod"], id: \.self) { app in
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(app == "ReaderPod" ? Color.black : Color.blue.opacity(0.18))
                            .frame(width: 24, height: 24)
                            .overlay(
                                Image(systemName: app == "ReaderPod" ? "square.3.layers.3d.top.filled" : "app.fill")
                                    .font(.caption2)
                                    .foregroundStyle(app == "ReaderPod" ? .white : .blue)
                            )
                        Text(app)
                            .font(.subheadline.weight(app == "ReaderPod" ? .semibold : .regular))
                            .foregroundStyle(.black)
                        Spacer()
                        if app == "ReaderPod" {
                            Image(systemName: "plus.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
            }
            .padding(18)
            .frame(width: 220)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 20, y: 8)

            Spacer()

            Text("Set up link saving")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)

            VStack(alignment: .leading, spacing: 12) {
                numberedStep(1, "Open the share menu")
                numberedStep(2, "Scroll to the right and tap \"More\"")
                numberedStep(3, "Tap edit, find \"ReaderPod\", tap the + icon")
            }
            .padding(.top, 18)

            HStack(spacing: 12) {
                ShareLink(item: URL(string: "https://paulgraham.com/read.html")!) {
                    Label("Open Share Menu", systemImage: "square.and.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                }

                Button {
                    step = .syncNewsletters
                } label: {
                    Text("Skip")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 96)
                        .frame(height: 54)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 26)
            .padding(.bottom, 22)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 460)
    }

    // MARK: 15 · Sync Your Newsletters (Figma 31:1707)

    private var syncNewslettersScreen: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 12) {
                HStack(spacing: 12) {
                    newsletterBadge("WSJ", bg: .white, fg: .black)
                    newsletterBadge("S", bg: Color(red: 0.96, green: 0.24, blue: 0.30), fg: .white)
                }
                HStack(spacing: 12) {
                    newsletterBadge("✉", bg: Color(red: 0.16, green: 0.48, blue: 0.96), fg: .white)
                    newsletterBadge("M", bg: .white, fg: Color(red: 0.85, green: 0.22, blue: 0.18), size: 74)
                    newsletterBadge("✎", bg: Color(red: 0.95, green: 0.62, blue: 0.14), fg: .white)
                }
                HStack(spacing: 12) {
                    newsletterBadge("G", bg: Color(red: 0.96, green: 0.72, blue: 0.16), fg: .black)
                    newsletterBadge("▤", bg: Color(red: 1.0, green: 0.36, blue: 0.05), fg: .white)
                    newsletterBadge("D", bg: .white, fg: Color(red: 0.12, green: 0.45, blue: 0.34))
                }
            }

            Spacer()

            Text("Sync your newsletters")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(.white)

            Text("Import your newsletters with our\nsecure Gmail connection")
                .font(.system(size: 14))
                .foregroundStyle(Color.white.opacity(0.55))
                .multilineTextAlignment(.center)
                .padding(.top, 10)

            HStack(spacing: 12) {
                Button {
                    step = .proIntro
                } label: {
                    Text("Connect Gmail")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    step = .proIntro
                } label: {
                    Text("Skip")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 96)
                        .frame(height: 54)
                        .background(Color.white.opacity(0.09), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 26)
            .padding(.bottom, 22)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 460)
    }

    // MARK: 16 · Pro Intro (Figma 31:1744)

    private var proIntroScreen: some View {
        ZStack(alignment: .top) {
            proTopGlow

            VStack(spacing: 16) {
                Spacer()

                Text("PRO")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text("Basic ReaderPod is free to use")
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.65))

                Text("But we'd love for you to\ntry ReaderPod Pro too")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Spacer()

                VStack(spacing: 12) {
                    Button {
                        step = .proReminder
                    } label: {
                        Text("Get 7 Days Free")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        onComplete()
                    } label: {
                        Text("Continue Free")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, 16)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 460)
        }
    }

    // MARK: 17 · Pro Trial Reminder (Figma 31:1756)

    private var proReminderScreen: some View {
        ZStack(alignment: .top) {
            proTopGlow

            VStack(spacing: 16) {
                Spacer()

                Image(systemName: "bell.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.white)

                Text("Free to cancel anytime")
                    .font(.subheadline)
                    .foregroundStyle(Color.white.opacity(0.65))

                Text("We'll remind you 2\ndays before your trial\nends")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Spacer()

                VStack(spacing: 12) {
                    Button {
                        step = .proWelcomeGift
                    } label: {
                        Text("Get 7 Days Free")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button("See Pro Annual Plans") {
                        onExplorePro()
                    }
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.white.opacity(0.60))
                    .frame(minHeight: 36)

                    Button {
                        onComplete()
                    } label: {
                        Text("Continue Free")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, 16)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 460)
        }
    }

    // MARK: 19 · Pro Welcome Gift (Figma 31:1821)

    private var proWelcomeGiftScreen: some View {
        ZStack(alignment: .top) {
            proTopGlow

            VStack(spacing: 16) {
                Spacer()

                Image(systemName: "gift.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(red: 0.98, green: 0.36, blue: 0.32), Color(red: 0.98, green: 0.78, blue: 0.28)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )

                HStack(spacing: 8) {
                    Text("Here's a week of")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                    Text("PRO")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }

                Text("Our welcome gift to you.")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)

                Text("Experience Pro with no credit card down.\nAfter 7 days, you can subscribe or\ncontinue with the Basic plan.")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.white.opacity(0.58))
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)

                Spacer()

                Button {
                    onComplete()
                } label: {
                    Text("Let's go!")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(Color(red: 0.93, green: 0.93, blue: 0.94), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 22)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 460)
        }
    }

    // MARK: - Helpers

    private var proTopGlow: some View {
        LinearGradient(
            colors: [
                Color(red: 0.29, green: 0.24, blue: 0.72).opacity(0.75),
                Color(red: 0.56, green: 0.20, blue: 0.54).opacity(0.45),
                Color.clear
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: 360)
        .ignoresSafeArea()
    }

    private func circularBackButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Color.white.opacity(0.10), in: Circle())
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .accessibilityLabel("Back")
    }

    private func numberedStep(_ number: Int, _ text: String) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 24, height: 24)
                .background(Color.white.opacity(0.12), in: Circle())
            Text(text)
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.82))
        }
    }

    private func newsletterBadge(_ text: String, bg: Color, fg: Color, size: CGFloat = 56) -> some View {
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(bg)
            .frame(width: size, height: size)
            .overlay(
                Text(text)
                    .font(.system(size: size > 60 ? 28 : 20, weight: .bold, design: .serif))
                    .foregroundStyle(fg)
            )
    }

    private func submitEmail() {
        let targetEmail = cleanEmail
        Task {
            isLoading = true
            errorMessage = nil
            do {
                emailFlow = try await LiveServicesManager.sendEmailCode(to: targetEmail)
                otpCode = ""
                resendTrigger += 1
                step = .otp
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        }
    }

    private func verifyOTP(code: String) {
        guard let flow = emailFlow else {
            errorMessage = "Verification session expired. Please request a new code."
            return
        }
        Task {
            isLoading = true
            errorMessage = nil
            step = .verifying
            do {
                try await LiveServicesManager.verifyEmailCode(code, flow: flow)
                if mode == .logIn {
                    onComplete()
                } else {
                    step = .survey
                }
            } catch {
                errorMessage = error.localizedDescription
                step = .otp
            }
            isLoading = false
        }
    }
}

#Preview {
    OnboardingView(onContinue: {}, onExplorePro: {})
}

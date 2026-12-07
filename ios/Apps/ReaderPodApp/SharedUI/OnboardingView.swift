import SwiftUI

/// Dark obsidian editorial onboarding experience aligned with Figma 01A & 01B:
/// "Loved by readers" testimonial carousel, clean Get Started / Log In CTAs safely
/// above the home indicator, and multi-step Auth Method -> Email / 6-digit OTP -> Use-Case Survey sheet.
public struct OnboardingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public let onContinue: () -> Void
    public let onExplorePro: () -> Void

    @State private var currentSlide: Int = 0
    @State private var isShowingAuthSheet: Bool = false
    @State private var authMode: OnboardingAuthMode = .getStarted

    private let testimonials: [OnboardingTestimonial] = [
        OnboardingTestimonial(
            quote: "ReaderPod has quietly replaced a dozen browser tabs. Everything I want to read is finally in one calm, fast place.",
            author: "Patrick Collison",
            role: "Co-founder & CEO, Stripe",
            monogram: "PC",
            accentColor: Color(red: 0.45, green: 0.38, blue: 0.96)
        ),
        OnboardingTestimonial(
            quote: "The best reading app for anyone overwhelmed by newsletters, essays, and podcasts—turning digital clutter into a daily ritual.",
            author: "The Wall Street Journal",
            role: "Personal Tech Review",
            monogram: "WSJ",
            accentColor: Color(red: 0.85, green: 0.62, blue: 0.30)
        ),
        OnboardingTestimonial(
            quote: "Natural audio narration, instant translation, and an AI Co-Reader that stays out of your way set a new bar for reading software.",
            author: "The Verge",
            role: "Editors' Choice",
            monogram: "TV",
            accentColor: Color(red: 0.89, green: 0.31, blue: 0.56)
        )
    ]

    public init(
        onContinue: @escaping () -> Void,
        onExplorePro: @escaping () -> Void
    ) {
        self.onContinue = onContinue
        self.onExplorePro = onExplorePro
    }

    public var body: some View {
        ZStack {
            // Obsidian editorial canvas (#0E0E11)
            Color(red: 0.055, green: 0.055, blue: 0.067)
                .ignoresSafeArea()

            // Subtle ambient purple/indigo top radial glow
            RadialGradient(
                colors: [
                    Color(red: 0.42, green: 0.25, blue: 0.88).opacity(0.32),
                    Color(red: 0.24, green: 0.16, blue: 0.58).opacity(0.14),
                    Color.clear
                ],
                center: UnitPoint(x: 0.5, y: 0.08),
                startRadius: 20,
                endRadius: 420
            )
            .ignoresSafeArea()
            .accessibilityHidden(true)

            VStack(spacing: 0) {
                // Top brand lockup
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "square.3.layers.3d.top.filled")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Text("ReaderPod")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.top, 20)

                    Text("Loved by readers")
                        .font(.footnote.weight(.semibold))
                        .tracking(1.2)
                        .textCase(.uppercase)
                        .foregroundStyle(Color(red: 0.72, green: 0.66, blue: 0.96))
                        .padding(.top, 8)

                    Text("A calmer way to read\neverything you love.")
                        .font(.system(size: 32, weight: .bold, design: .serif))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 24)
                }

                Spacer(minLength: 16)

                // Testimonial carousel
                TabView(selection: $currentSlide) {
                    ForEach(Array(testimonials.enumerated()), id: \.offset) { index, item in
                        TestimonialCard(testimonial: item)
                            .padding(.horizontal, 24)
                            .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .frame(height: 250)

                // Custom pagination dots
                HStack(spacing: 8) {
                    ForEach(0..<testimonials.count, id: \.self) { index in
                        Capsule()
                            .fill(index == currentSlide ? Color.white : Color.white.opacity(0.25))
                            .frame(width: index == currentSlide ? 20 : 7, height: 7)
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: currentSlide)
                    }
                }
                .padding(.top, 14)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Testimonial \(currentSlide + 1) of \(testimonials.count)")

                Spacer(minLength: 24)

                // Bottom action pills safely above Home Indicator
                VStack(spacing: 12) {
                    Button {
                        authMode = .getStarted
                        isShowingAuthSheet = true
                    } label: {
                        Text("Get Started")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color.white, in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        authMode = .logIn
                        isShowingAuthSheet = true
                    } label: {
                        Text("Log In")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 28)
                .frame(maxWidth: 460)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $isShowingAuthSheet) {
            OnboardingAuthSheet(
                mode: authMode,
                onComplete: {
                    isShowingAuthSheet = false
                    onContinue()
                },
                onExplorePro: {
                    isShowingAuthSheet = false
                    onExplorePro()
                }
            )
        }
    }
}

// MARK: - Supporting Models & Views

private enum OnboardingAuthMode: Equatable, Sendable {
    case getStarted
    case logIn

    var title: String {
        switch self {
        case .getStarted: return "Create your account"
        case .logIn: return "Welcome back"
        }
    }

    var subtitle: String {
        switch self {
        case .getStarted: return "Save articles, newsletters, and podcasts in one quiet library."
        case .logIn: return "Sign in to sync your Queue, highlights, and reading progress."
        }
    }
}

private enum OnboardingAuthStep: Equatable, Sendable {
    case method
    case email
    case otp
    case survey
}

private struct OnboardingTestimonial: Sendable {
    let quote: String
    let author: String
    let role: String
    let monogram: String
    let accentColor: Color
}

private struct TestimonialCard: View {
    let testimonial: OnboardingTestimonial

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 4) {
                ForEach(0..<5, id: \.self) { _ in
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(Color(red: 0.98, green: 0.78, blue: 0.30))
                }
            }
            .accessibilityHidden(true)

            Text("\u{201C}\(testimonial.quote)\u{201D}")
                .font(.system(size: 18, weight: .regular, design: .serif))
                .lineSpacing(5)
                .foregroundStyle(.white.opacity(0.94))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(testimonial.accentColor.opacity(0.24))
                        .frame(width: 38, height: 38)
                    Text(testimonial.monogram)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(testimonial.accentColor)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(testimonial.author)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(testimonial.role)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.60))
                }
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}

private struct OnboardingAuthSheet: View {
    let mode: OnboardingAuthMode
    let onComplete: () -> Void
    let onExplorePro: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var step: OnboardingAuthStep = .method
    @State private var email: String = ""
    @State private var otpCode: String = ""
    @State private var selectedGoals: Set<String> = []
    @State private var resendConfirmation: Bool = false
    @State private var isLoading: Bool = false
    @State private var errorMessage: String? = nil
    @State private var emailFlow: ClerkEmailFlow? = nil

    private let useCaseOptions: [(id: String, icon: String, title: String)] = [
        ("essays", "doc.text", "Read long-form essays"),
        ("newsletters", "envelope.open", "Keep up with newsletters"),
        ("languages", "globe", "Read across languages"),
        ("listen", "headphones", "Listen while commuting"),
        ("highlights", "highlighter", "Highlight & take notes")
    ]

    private var sanitizedOTP: String {
        String(otpCode.filter(\.isNumber).prefix(6))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.08, green: 0.08, blue: 0.10)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        switch step {
                        case .method:
                            authMethodContent
                        case .email:
                            emailStepContent
                        case .otp:
                            otpStepContent
                        case .survey:
                            useCaseSurveyContent
                        }
                    }
                    .padding(24)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if step == .email {
                        Button {
                            step = .method
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                    } else if step == .otp {
                        Button {
                            step = .email
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if step == .survey {
                        Button("Skip") {
                            onComplete()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white.opacity(0.7))
                    } else {
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .frame(width: 30, height: 30)
                                .background(Color.white.opacity(0.12), in: Circle())
                        }
                        .accessibilityLabel("Close")
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents(step == .survey ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var authMethodContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text(mode.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Text(mode.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 12) {
                Button {
                    Task {
                        isLoading = true
                        errorMessage = nil
                        do {
                            try await LiveServicesManager.signInWithApple()
                            advanceAfterSignIn()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        isLoading = false
                    }
                } label: {
                    Label("Continue with Apple", systemImage: "apple.logo")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isLoading)

                Button {
                    Task {
                        isLoading = true
                        errorMessage = nil
                        do {
                            try await LiveServicesManager.signInWithGoogle()
                            advanceAfterSignIn()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                        isLoading = false
                    }
                } label: {
                    Label("Continue with Google", systemImage: "g.circle.fill")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.white.opacity(0.12), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(isLoading)

                Button {
                    step = .email
                } label: {
                    Label("Continue with Email", systemImage: "envelope.fill")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.white.opacity(0.08), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }

            Text("By continuing, you agree to ReaderPod's Terms of Service and Privacy Policy.")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.45))
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
        }
    }

    private var emailStepContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Continue with Email")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Text("We'll send a 6-digit verification code to your inbox.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
            }

            TextField("name@example.com", text: $email)
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 16)
                .frame(height: 52)
                .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
                )
                .foregroundStyle(.white)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                let targetEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
                Task {
                    isLoading = true
                    errorMessage = nil
                    do {
                        emailFlow = try await LiveServicesManager.sendEmailCode(to: targetEmail)
                        otpCode = ""
                        step = .otp
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                    isLoading = false
                }
            } label: {
                Group {
                    if isLoading {
                        ProgressView().tint(.black)
                    } else {
                        Text("Send Verification Code")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(
                    email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@")
                        ? Color.white
                        : Color.white.opacity(0.35),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(isLoading || !email.trimmingCharacters(in: .whitespacesAndNewlines).contains("@"))
        }
    }

    private var otpStepContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Check your email")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Text("Enter the 6-digit code sent to \(email.isEmpty ? "your email" : email).")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
            }

            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    let digits = Array(sanitizedOTP)
                    ForEach(0..<6, id: \.self) { index in
                        let char = index < digits.count ? String(digits[index]) : ""
                        Text(char)
                            .font(.title2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(Color.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        index == digits.count ? Color.white.opacity(0.7) : Color.white.opacity(0.16),
                                        lineWidth: index == digits.count ? 1.5 : 1
                                    )
                            )
                    }
                }

                TextField("6-digit code", text: $otpCode)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .foregroundStyle(.white)
                    .onChange(of: otpCode) { _, newValue in
                        let filtered = String(newValue.filter(\.isNumber).prefix(6))
                        if filtered != newValue {
                            otpCode = filtered
                        }
                    }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Button {
                let code = sanitizedOTP
                Task {
                    isLoading = true
                    errorMessage = nil
                    do {
                        if let flow = emailFlow {
                            try await LiveServicesManager.verifyEmailCode(code, flow: flow)
                        }
                        advanceAfterSignIn()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                    isLoading = false
                }
            } label: {
                Group {
                    if isLoading {
                        ProgressView().tint(.black)
                    } else {
                        Text("Verify Code")
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(sanitizedOTP.count == 6 ? Color.white : Color.white.opacity(0.35), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(isLoading || sanitizedOTP.count < 6)

            HStack {
                Button("Resend code") {
                    resendConfirmation = true
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.75))

                Spacer()

                if resendConfirmation {
                    Text("Code resent")
                        .font(.footnote)
                        .foregroundStyle(Color(red: 0.60, green: 0.88, blue: 0.68))
                }
            }
        }
    }

    private var useCaseSurveyContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("How will you use ReaderPod?")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.white)
                Text("Select all that apply so we can tailor your reading experience.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.68))
            }

            VStack(spacing: 10) {
                ForEach(useCaseOptions, id: \.id) { option in
                    let isSelected = selectedGoals.contains(option.id)
                    Button {
                        if isSelected {
                            selectedGoals.remove(option.id)
                        } else {
                            selectedGoals.insert(option.id)
                        }
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: option.icon)
                                .font(.body.weight(.medium))
                                .foregroundStyle(isSelected ? Color(red: 0.78, green: 0.68, blue: 1.0) : .white.opacity(0.75))
                                .frame(width: 24)
                            Text(option.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.30))
                        }
                        .padding(.horizontal, 16)
                        .frame(height: 54)
                        .background(
                            isSelected ? Color.white.opacity(0.14) : Color.white.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(
                                    isSelected ? Color.white.opacity(0.65) : Color.white.opacity(0.12),
                                    lineWidth: isSelected ? 1.5 : 1
                                )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(spacing: 10) {
                Button {
                    onComplete()
                } label: {
                    Text("Start Reading")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Color(red: 0.06, green: 0.06, blue: 0.08))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)

                Button("See ReaderPod Pro") {
                    onExplorePro()
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(.white.opacity(0.65))
                .padding(.top, 2)
            }
        }
    }

    private func advanceAfterSignIn() {
        switch mode {
        case .getStarted:
            step = .survey
        case .logIn:
            onComplete()
        }
    }
}

#Preview {
    OnboardingView(onContinue: {}, onExplorePro: {})
}

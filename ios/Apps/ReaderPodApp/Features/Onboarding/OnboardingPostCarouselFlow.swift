import ClerkKit
import ReaderPodCore
import ReaderPodShaders
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Full-Screen Auth & Post-Auth Onboarding Funnel (Figma 29:611–31:1821)

struct OnboardingPostCarouselFlow: View {
    let mode: OnboardingAuthMode
    @State private var step: OnboardingFlowStep
    let onDismissToCarousel: () -> Void
    let onComplete: () -> Void
    let onExplorePro: () -> Void

    @Environment(\.openURL) private var openURL
    @State private var email: String = ""
    @State private var otpCode: String = ""
    @State private var isLoading: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var isShowingAlert: Bool = false
    @State private var emailFlow: ClerkEmailFlow? = nil
    @State private var resendSeconds: Int = 60
    @State private var resendTrigger: Int = 0
    @State private var selectedUseCases: Set<String> = []
    @State private var hasSentImportInstructions: Bool = false
    @FocusState private var isEmailFocused: Bool
    @FocusState private var isOTPFocused: Bool

    init(
        mode: OnboardingAuthMode,
        initialStep: OnboardingFlowStep,
        onDismissToCarousel: @escaping () -> Void,
        onComplete: @escaping () -> Void,
        onExplorePro: @escaping () -> Void
    ) {
        self.mode = mode
        _step = State(initialValue: initialStep)
        self.onDismissToCarousel = onDismissToCarousel
        self.onComplete = onComplete
        self.onExplorePro = onExplorePro
    }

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
            Color.black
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
        .alert(alertTitle, isPresented: $isShowingAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage)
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

            TextField(
                "",
                text: $email,
                prompt: Text("Your email").foregroundStyle(Color.white.opacity(0.55))
            )
                .textContentType(.emailAddress)
                .keyboardType(.emailAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isEmailFocused)
                .foregroundStyle(.white)
                .tint(.white)
                .padding(.horizontal, 16)
                .frame(height: 52)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(
                            isEmailFocused || !email.isEmpty ? Color.white.opacity(0.90) : Color.white.opacity(0.22),
                            lineWidth: isEmailFocused || !email.isEmpty ? 1.5 : 1
                        )
                )
                .padding(.top, 18)

            Text("We'll send you a confirmation email.")
                .font(.system(size: 13))
                .foregroundStyle(Color.white.opacity(0.58))
                .padding(.top, 12)

            Spacer()

            Button {
                submitEmail()
            } label: {
                Group {
                    if isLoading {
                        ProgressView()
                            .tint(isEmailValid ? Color(red: 0.08, green: 0.08, blue: 0.09) : .white)
                    } else {
                        Text("Continue")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isEmailValid ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.white.opacity(0.65))
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .readerPodGlassCapsule(prominent: isEmailValid)
            }
            .buttonStyle(.plain)
            .disabled(isLoading || !isEmailValid)
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 20)
        .task {
            // Let NavigationStack push finish smoothly before raising keyboard (Emil motion discipline)
            try? await Task.sleep(for: .milliseconds(350))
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
                        .readerPodGlassCapsule(prominent: true)
                }
                .buttonStyle(.plain)

                Button {
                    guard resendSeconds == 0 else { return }
                    submitEmail()
                } label: {
                    Text(resendSeconds > 0 ? "Resend email (\(resendSeconds)s)" : "Resend email")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(resendSeconds > 0 ? Color.white.opacity(0.55) : .white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .readerPodGlassCapsule()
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
        ZStack {
            Color.black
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
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func circularBackButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "chevron.left")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .readerPodGlassCircle()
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
            do {
                emailFlow = try await LiveServicesManager.sendEmailCode(to: targetEmail)
                otpCode = ""
                resendTrigger += 1
                step = .otp
            } catch {
                alertTitle = "Unable to Send Code"
                alertMessage = error.localizedDescription
                isShowingAlert = true
            }
            isLoading = false
        }
    }

    private func verifyOTP(code: String) {
        guard let flow = emailFlow else {
            alertTitle = "Session Expired"
            alertMessage = "Verification session expired. Please request a new code."
            isShowingAlert = true
            return
        }
        Task {
            isLoading = true
            step = .verifying
            do {
                try await LiveServicesManager.verifyEmailCode(code, flow: flow)
                if mode == .logIn {
                    onComplete()
                } else {
                    step = .survey
                }
            } catch {
                alertTitle = "Verification Failed"
                alertMessage = error.localizedDescription
                isShowingAlert = true
                step = .otp
            }
            isLoading = false
        }
    }
}

#Preview {
    OnboardingView(onContinue: {}, onExplorePro: {})
}

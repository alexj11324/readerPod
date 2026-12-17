import ClerkKit
import ReaderPodCore
import ReaderPodShaders
import SwiftUI
import UniformTypeIdentifiers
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
    let onImportFile: ((URL) async throws -> FileImportSummary)?

    private enum OnboardingAlertAction {
        case none
        case retrySendEmail
        case sendNewCode
        case retryOTPOrResend
        case retryImport
    }

    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var email: String = ""
    @State private var otpCode: String = ""
    @State private var isLoading: Bool = false
    @State private var alertAction: OnboardingAlertAction = .none
    @State private var alertTitle: String = ""
    @State private var alertMessage: String = ""
    @State private var isShowingAlert: Bool = false
    @State private var emailFlow: ClerkEmailFlow? = nil
    @State private var resendSeconds: Int = 60
    @State private var resendTrigger: Int = 0
    @State private var selectedUseCases: Set<String> = []
    @State private var isPresentingImportPicker: Bool = false
    @State private var importedFileCount: Int = 0
    @State private var activeImportTask: Task<Void, Never>?
    @State private var hasOpenedShareMenu: Bool = false
    @State private var copiedForwardingAddress: Bool = false
    @FocusState private var isEmailFocused: Bool
    @FocusState private var isOTPFocused: Bool

    init(
        mode: OnboardingAuthMode,
        initialStep: OnboardingFlowStep,
        onDismissToCarousel: @escaping () -> Void,
        onComplete: @escaping () -> Void,
        onExplorePro: @escaping () -> Void,
        onImportFile: ((URL) async throws -> FileImportSummary)? = nil
    ) {
        self.mode = mode
        _step = State(initialValue: initialStep)
        self.onDismissToCarousel = onDismissToCarousel
        self.onComplete = onComplete
        self.onExplorePro = onExplorePro
        self.onImportFile = onImportFile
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
        isValidEmailAddress(cleanEmail)
    }

    private var isExternalAppImportEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.externalAppImportEnabled)
    }

    private var onboardingForwardingAddress: String {
        ReaderPodAppStore.current?.newsletterForwardingAddress
            ?? ReaderPodAppStore.loadOrCreateForwardingAddress()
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
            }
        }
        .task(id: resendTrigger) {
            guard resendTrigger > 0 else { return }
            resendSeconds = 60
            while resendSeconds > 0 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                if resendSeconds > 0 {
                    resendSeconds -= 1
                }
            }
        }
        .alert(alertTitle, isPresented: $isShowingAlert) {
            switch alertAction {
            case .retrySendEmail:
                Button("Try Again") {
                    alertAction = .none
                    submitEmail()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .sendNewCode:
                Button("Send New Code") {
                    alertAction = .none
                    submitEmail()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .retryOTPOrResend:
                Button("Try Again") {
                    alertAction = .none
                    isOTPFocused = true
                }
                Button("Send New Code") {
                    alertAction = .none
                    submitEmail()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .retryImport:
                Button("Try Again") {
                    alertAction = .none
                    isPresentingImportPicker = true
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage)
        }
        .fileImporter(
            isPresented: $isPresentingImportPicker,
            allowedContentTypes: FileImportService.supportedContentTypes
        ) { result in
            handleOnboardingFileImport(result)
        }
        .onDisappear {
            activeImportTask?.cancel()
            activeImportTask = nil
        }
    }

    // MARK: 05/06 · Email Entry (Figma 29:611 & 29:634)

    private var emailEntryScreen: some View {
        onboardingScrollContainer {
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
                    prompt: Text("Your email").foregroundStyle(Color.white.opacity(0.68))
                )
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .onSubmit {
                        if isEmailValid && !isLoading {
                            submitEmail()
                        }
                    }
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
                    .foregroundStyle(Color.white.opacity(0.70))
                    .padding(.top, 12)

                Spacer(minLength: 24)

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
        }
        .task {
            // Let NavigationStack push finish smoothly before raising keyboard (Emil motion discipline)
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            isEmailFocused = true
        }
    }

    // MARK: 07/08 · Check Your Email OTP (Figma 29:728 & 29:791)

    private var otpScreen: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                circularBackButton {
                    step = .email
                }

                Text("Check your email")
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.top, 24)

                Text("We just sent an email to \(cleanEmail.isEmpty ? "your email" : cleanEmail). Enter the 6-digit code below. Make sure to check your spam folder.")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.white.opacity(0.70))
                    .lineSpacing(3)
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
                            let isActive = isOTPFocused && index == digits.count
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
                            openURL(mailURL) { accepted in
                                if !accepted {
                                    alertTitle = "Mail App Unavailable"
                                    alertMessage = "Couldn't open the Mail app. Please open your email client manually to find your verification code."
                                    isShowingAlert = true
                                }
                            }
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
                    .disabled(isLoading)

                    Button {
                        guard resendSeconds == 0 else { return }
                        submitEmail()
                    } label: {
                        Group {
                            if isLoading {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Text(resendSeconds > 0 ? "Resend email (\(resendSeconds)s)" : "Resend email")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(resendSeconds > 0 ? Color.white.opacity(0.68) : .white)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .readerPodGlassCapsule()
                    }
                    .buttonStyle(.plain)
                    .disabled(resendSeconds > 0 || isLoading)
                }
                .padding(.top, 24)
                .padding(.bottom, 24)
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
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
        onboardingScrollContainer {
            VStack(spacing: 0) {
                HStack {
                    circularBackButton {
                        if emailFlow != nil {
                            step = .email
                        } else {
                            onDismissToCarousel()
                        }
                    }
                    Spacer()
                }

                Spacer(minLength: 20)

                Text("What will you use\nReaderPod for?")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)

                Text("Select all that apply. This doesn't\nlimit your options in the app.")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.white.opacity(0.70))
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
                                        .foregroundStyle(Color.white.opacity(0.70))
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

                Spacer(minLength: 24)

                Button {
                    UserDefaults.standard.set(Array(selectedUseCases), forKey: "readerpod.onboarding.useCases")
                    step = isExternalAppImportEnabled ? .importLibrary : .linkSaving
                } label: {
                    Text("Continue")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .readerPodGlassCapsule(prominent: true)
                }
                .buttonStyle(.plain)
                .padding(.bottom, 22)
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: 12/13 · Import a Library (Figma 31:1504 & 31:1564)

    private var importLibraryScreen: some View {
        onboardingScrollContainer {
            VStack(spacing: 0) {
                HStack {
                    circularBackButton {
                        step = .survey
                    }
                    Spacer()
                }

                // Tilted article preview hero with real bundled publication icons
                VStack(alignment: .leading, spacing: 10) {
                    ForEach([
                        ("BrandAtlantic", "The Age of AI Reading", "The Atlantic · 14 min"),
                        ("BrandNewYorker", "How We Read Now", "The New Yorker · 18 min"),
                        ("BrandNYT", "The Future of Digital Essays", "The New York Times · 9 min"),
                        ("BrandSubstack", "Notes on Building a Reading Habit", "Substack · 7 min")
                    ], id: \.1) { assetName, title, meta in
                        HStack(spacing: 12) {
                            Image(assetName)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 36, height: 36)
                                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                                )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(meta)
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.70))
                                    .lineLimit(1)
                            }
                            Spacer()
                        }
                        .padding(12)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                        )
                    }
                }
                .padding(20)
                .rotationEffect(.degrees(-5))
                .clipped()
                .padding(.top, 20)

                Spacer(minLength: 20)

                Text("Import a library?")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)

                Text("Import from Pocket, Instapaper,\nReadwise, or another service")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.white.opacity(0.70))
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)

                glassButtonRow {
                    Button {
                        if importedFileCount > 0 {
                            step = .linkSaving
                        } else {
                            isPresentingImportPicker = true
                        }
                    } label: {
                        Group {
                            if importedFileCount > 0 {
                                Label("Continue (\(importedFileCount) Ready)", systemImage: "checkmark")
                            } else {
                                Text("Import File")
                            }
                        }
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .padding(.horizontal, 14)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .readerPodGlassCapsule(prominent: true)
                    }
                    .buttonStyle(.plain)

                    Button {
                        step = .linkSaving
                    } label: {
                        Text(importedFileCount > 0 ? "Next" : "Skip")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 96)
                            .frame(height: 52)
                            .readerPodGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 26)
                .padding(.bottom, 22)
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: 14 · Set Up Link Saving (Figma 31:1626)

    private var linkSavingScreen: some View {
        onboardingScrollContainer {
            VStack(spacing: 0) {
                HStack {
                    circularBackButton {
                        step = isExternalAppImportEnabled ? .importLibrary : .survey
                    }
                    Spacer()
                }

                Spacer(minLength: 16)

                // Clean iOS-styled grouped Share Sheet illustration card
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("Apps")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.black.opacity(0.60))
                        Spacer()
                        Text("Edit")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(red: 0.0, green: 0.478, blue: 1.0))
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .padding(.bottom, 10)

                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(height: 0.5)

                    // AirDrop
                    HStack(spacing: 12) {
                        Circle()
                            .fill(Color(red: 0.0, green: 0.478, blue: 1.0))
                            .frame(width: 28, height: 28)
                            .overlay(
                                Image(systemName: "dot.radiowaves.left.and.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.white)
                            )
                        Text("AirDrop")
                            .font(.subheadline)
                            .foregroundStyle(.black)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(height: 0.5)
                        .padding(.leading, 56)

                    // Messages
                    HStack(spacing: 12) {
                        Image("BrandMessages")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Text("Messages")
                            .font(.subheadline)
                            .foregroundStyle(.black)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)

                    Rectangle()
                        .fill(Color.black.opacity(0.08))
                        .frame(height: 0.5)
                        .padding(.leading, 56)

                    // ReaderPod
                    HStack(spacing: 12) {
                        Image("BrandAppIcon")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 28, height: 28)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        Text("ReaderPod")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.black)
                        Spacer()
                        Image(systemName: "plus.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(Color(red: 0.20, green: 0.78, blue: 0.35))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .padding(.bottom, 4)
                }
                .frame(width: 248)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.35), radius: 20, y: 8)

                Spacer(minLength: 20)

                Text("Set up link saving")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)

                VStack(alignment: .leading, spacing: 12) {
                    numberedStep(1, "Open the share menu")
                    numberedStep(2, "Scroll to the right and tap \"More\"")
                    numberedStep(3, "Tap edit, find \"ReaderPod\", tap the + icon")
                }
                .padding(.top, 18)

                glassButtonRow {
                    if let sampleShareURL = URL(string: "https://paulgraham.com/read.html") {
                        ShareLink(item: sampleShareURL) {
                            Label("Open Share Menu", systemImage: "square.and.arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                                .padding(.horizontal, 14)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                                .frame(height: 52)
                                .readerPodGlassCapsule(prominent: true)
                        }
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                hasOpenedShareMenu = true
                            }
                        )
                    }

                    Button {
                        step = .syncNewsletters
                    } label: {
                        Text(hasOpenedShareMenu ? "Continue" : "Skip")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 96)
                            .frame(height: 52)
                            .readerPodGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 26)
                .padding(.bottom, 22)
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: 15 · Sync Your Newsletters (Figma 31:1707)

    private var syncNewslettersScreen: some View {
        onboardingScrollContainer {
            VStack(spacing: 0) {
                HStack {
                    circularBackButton {
                        step = .linkSaving
                    }
                    Spacer()
                }

                Spacer(minLength: 20)

                VStack(spacing: 14) {
                    HStack(spacing: 14) {
                        brandNewsletterIcon("BrandWSJ")
                        brandNewsletterIcon("BrandSubstack")
                    }
                    HStack(spacing: 14) {
                        brandNewsletterIcon("BrandNYT")
                        brandNewsletterIcon("BrandGmail", size: 72, cornerRadius: 18)
                        brandNewsletterIcon("BrandAtlantic")
                    }
                    HStack(spacing: 14) {
                        brandNewsletterIcon("BrandEconomist")
                        brandNewsletterIcon("BrandNewYorker")
                        brandNewsletterIcon("BrandBloomberg")
                    }
                }

                Spacer(minLength: 20)

                Text("Sync your newsletters")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)

                Text("Forward newsletters to your ReaderPod\naddress to read them in your Inbox")
                    .font(.system(size: 14))
                    .foregroundStyle(Color.white.opacity(0.70))
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)

                Text(onboardingForwardingAddress)
                    .font(DesignTokens.Typography.footnote.monospaced())
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .padding(.top, 14)

                glassButtonRow {
                    Button {
                        if copiedForwardingAddress {
                            step = .proIntro
                        } else {
                            #if canImport(UIKit)
                            UIPasteboard.general.string = onboardingForwardingAddress
                            ClipboardLinkPromptModifier.markInternalCopyHandled()
                            #endif
                            copiedForwardingAddress = true
                        }
                    } label: {
                        Group {
                            if copiedForwardingAddress {
                                Label("Copied · Continue", systemImage: "checkmark")
                            } else {
                                Label("Copy Forwarding Address", systemImage: "doc.on.doc")
                            }
                        }
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                        .padding(.horizontal, 14)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .readerPodGlassCapsule(prominent: true)
                    }
                    .buttonStyle(.plain)

                    Button {
                        step = .proIntro
                    } label: {
                        Text(copiedForwardingAddress ? "Next" : "Skip")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 96)
                            .frame(height: 52)
                            .readerPodGlassCapsule()
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 26)
                .padding(.bottom, 22)
            }
            .padding(.horizontal, 20)
        }
    }

    // MARK: 16 · Pro Intro (Figma 31:1744)

    private var proIntroScreen: some View {
        let isAutoTrialEnabled = LiveServicesManager.isFeatureEnabled(.autoFreeTrialEnabled)
        let trialDays = LiveServicesManager.reverseTrialRemoteConfig().trialDays
        return ZStack(alignment: .top) {
            proTopGlow

            onboardingScrollContainer {
                VStack(spacing: 16) {
                    HStack {
                        circularBackButton {
                            step = .syncNewsletters
                        }
                        Spacer()
                    }

                    Spacer(minLength: 20)

                    Text(isAutoTrialEnabled ? "PRO · \(trialDays)-DAY TRIAL" : "PRO")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                    Text(isAutoTrialEnabled ? "Your \(trialDays)-day Pro trial is active" : "Basic ReaderPod is free to use")
                        .font(.subheadline)
                        .foregroundStyle(Color.white.opacity(0.75))

                    Text(
                        isAutoTrialEnabled
                            ? "All Pro features are unlocked —\nno card required"
                            : "But we'd love for you to\ntry ReaderPod Pro too"
                    )
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)

                    Spacer(minLength: 20)

                    VStack(spacing: 12) {
                        Button {
                            if isAutoTrialEnabled {
                                onComplete()
                            } else {
                                onExplorePro()
                            }
                        } label: {
                            Text(isAutoTrialEnabled ? "Start Reading" : "Explore ReaderPod Pro")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color(red: 0.08, green: 0.08, blue: 0.09))
                                .frame(maxWidth: .infinity)
                                .frame(height: 52)
                                .readerPodGlassCapsule(prominent: true)
                        }
                        .buttonStyle(.plain)

                        Button {
                            if isAutoTrialEnabled {
                                onExplorePro()
                            } else {
                                onComplete()
                            }
                        } label: {
                            Text(isAutoTrialEnabled ? "View Pro Plans" : "Continue Free")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.bottom, 16)
                }
                .padding(.horizontal, 20)
            }
        }
    }

    // MARK: - Helpers

    private func onboardingScrollContainer<Content: View>(
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        GeometryReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                content()
                    .frame(maxWidth: 460)
                    .frame(minHeight: proxy.size.height)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
    }

    @ViewBuilder
    private func glassButtonRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: 12) {
                HStack(spacing: 12) {
                    content()
                }
            }
        } else {
            HStack(spacing: 12) {
                content()
            }
        }
    }

    private func brandNewsletterIcon(_ assetName: String, size: CGFloat = 56, cornerRadius: CGFloat = 14) -> some View {
        Image(assetName)
            .resizable()
            .scaledToFill()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(0.45), radius: 10, x: 0, y: 4)
    }

    private var proTopGlow: some View {
        ZStack {
            Color.black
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

            // Dark readability scrim so foreground copy & badges maintain >= 4.5:1 contrast
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.40), location: 0.0),
                    .init(color: Color.black.opacity(0.68), location: 0.38),
                    .init(color: Color.black.opacity(0.84), location: 0.72),
                    .init(color: Color.black.opacity(0.94), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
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

    private func submitEmail() {
        guard !isLoading else { return }
        let targetEmail = cleanEmail
        Task {
            isLoading = true
            do {
                emailFlow = try await LiveServicesManager.sendEmailCode(to: targetEmail)
                otpCode = ""
                resendTrigger += 1
                step = .otp
            } catch {
                let mapped = OnboardingErrorMapper.friendlyAuthMessage(for: error, provider: "Email")
                alertAction = .retrySendEmail
                alertTitle = mapped.title == "Email Sign In Failed" ? "Unable to Send Code" : mapped.title
                alertMessage = mapped.title == "Email Sign In Failed"
                    ? "We couldn’t send a verification code right now. Check your email address and connection, then try again."
                    : mapped.message
                isShowingAlert = true
            }
            isLoading = false
        }
    }

    private func verifyOTP(code: String) {
        guard !isLoading else { return }
        guard let flow = emailFlow else {
            alertAction = .sendNewCode
            alertTitle = "Code Expired"
            alertMessage = "Your verification session expired. Request a new 6-digit code to continue."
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
                otpCode = ""
                let mapped = OnboardingErrorMapper.friendlyAuthMessage(for: error, provider: "Email")
                alertAction = mapped.isExpiredCode ? .sendNewCode : .retryOTPOrResend
                alertTitle = mapped.title == "Email Sign In Failed" ? "Verification Failed" : mapped.title
                alertMessage = mapped.title == "Email Sign In Failed"
                    ? "We couldn’t verify that code. Check your email and try again, or send a new code."
                    : mapped.message
                isShowingAlert = true
                step = .otp
            }
            isLoading = false
        }
    }

    private func handleOnboardingFileImport(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            activeImportTask?.cancel()
            activeImportTask = Task {
                defer {
                    if !Task.isCancelled {
                        activeImportTask = nil
                    }
                }
                do {
                    guard let onImportFile else { throw URLError(.userAuthenticationRequired) }
                    let summary = try await onImportFile(url)
                    guard !Task.isCancelled else { return }
                    if summary.totalAdded == 0 {
                        alertAction = .retryImport
                        alertTitle = "Nothing Imported"
                        alertMessage = "No importable articles or highlights were found in \(url.lastPathComponent)."
                    } else {
                        importedFileCount += summary.itemsAdded
                        alertAction = .none
                        alertTitle = "Import Complete"
                        alertMessage = "Imported \(summary.totalAdded) \(summary.totalAdded == 1 ? "item" : "items") from \(url.lastPathComponent) into your Queue. Tap Continue to finish setup."
                    }
                    isShowingAlert = true
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    alertAction = .retryImport
                    alertTitle = "Couldn’t Import File"
                    alertMessage = OnboardingErrorMapper.friendlyImportMessage(for: error)
                    isShowingAlert = true
                }
            }
        case .failure(let error):
            alertAction = .retryImport
            alertTitle = "Couldn’t Import File"
            alertMessage = OnboardingErrorMapper.friendlyImportMessage(for: error)
            isShowingAlert = true
        }
    }
}

#Preview {
    OnboardingView(onContinue: {}, onExplorePro: {})
}

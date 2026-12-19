import ClerkKit
import ReaderPodCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Apple HIG Onboarding Funnel (`02 · Sign In` -> `03/04 · Email OTP` -> `05 · Pick Topics` -> `06 · Save from Any App` -> `07 · Notifications`)

struct OnboardingPostCarouselFlow: View {
    let mode: OnboardingAuthMode
    @State private var step: OnboardingFlowStep
    let onDismissToCarousel: (() -> Void)?
    let onComplete: () -> Void
    let onExplorePro: () -> Void
    let onImportFile: ((URL) async throws -> FileImportSummary)?

    private enum OnboardingAlertAction {
        case none
        case retrySendEmail
        case sendNewCode
        case retryOTPOrResend
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.openURL) private var openURL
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
    @State private var selectedTopicSlugs: Set<String> = OnboardingTopicOption.defaultSelectedSlugs
    @State private var topicHapticTrigger: Int = 0
    @State private var hasOpenedShareMenu: Bool = false
    @State private var isRequestingNotifications: Bool = false
    @FocusState private var isEmailFocused: Bool
    @FocusState private var isOTPFocused: Bool

    init(
        mode: OnboardingAuthMode,
        initialStep: OnboardingFlowStep,
        onDismissToCarousel: (() -> Void)?,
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

    private var cleanEmail: String {
        email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isEmailValid: Bool {
        isValidEmailAddress(cleanEmail)
    }

    private var sanitizedOTP: String {
        String(otpCode.filter(\.isNumber).prefix(otpBoxCount))
    }

    private let otpBoxCount: Int = 6

    private var secondarySurface: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemBackground)
        #else
        DesignTokens.Colors.groupedSurface
        #endif
    }

    private var elevatedCardSurface: Color {
        #if canImport(UIKit)
        Color(uiColor: .tertiarySystemBackground)
        #else
        DesignTokens.Colors.elevatedSurface
        #endif
    }

    private var neutralSkeletonFill: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGray5)
        #else
        Color.primary.opacity(0.12)
        #endif
    }

    var body: some View {
        ZStack {
            DesignTokens.Colors.systemBackground
                .ignoresSafeArea()

            switch step {
            case .signIn:
                signInScreen
            case .email:
                emailEntryScreen
            case .otp:
                otpScreen
            case .verifying:
                verifyingScreen
            case .pickTopics:
                pickTopicsScreen
            case .saveFromAnyApp:
                saveFromAnyAppScreen
            case .notifications:
                notificationsScreen
            }
        }
        .animation(.smooth(duration: 0.25), value: step)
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
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage)
        }
    }

    // MARK: - 02 · Sign In

    private var signInScreen: some View {
        VStack(spacing: 0) {
            topNavigationBar(onBack: onDismissToCarousel)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: dynamicTypeSize.isAccessibilitySize ? DesignTokens.Spacing.sm : 48)

                    OnboardingAppIconBadge(size: 64, cornerRadius: 15)
                        .accessibilityHidden(true)

                    Text("Sign in to ReaderPod")
                        .font(DesignTokens.Typography.screenTitle)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.xl)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("onboarding.signin.title")

                    Text("Sync your saved reads, highlights, and listening progress across your devices.")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.sm)
                        .padding(.horizontal, DesignTokens.Spacing.md)

                    Spacer(minLength: DesignTokens.Spacing.xxl)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)

                if dynamicTypeSize.isAccessibilitySize { signInActions }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !dynamicTypeSize.isAccessibilitySize { signInActions }
        }
    }

    private var signInActions: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            OnboardingDirectAuthButtons(
                onSuccessOAuth: authenticationSucceeded,
                onSelectEmail: {
                    step = .email
                }
            )

            Text("By continuing, you agree to the [Terms](https://getreaderpod.app/terms) and [Privacy Policy](https://getreaderpod.app/privacy).")
                .font(DesignTokens.Typography.footnote)
                .tint(DesignTokens.Colors.readableLink(for: colorScheme))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, DesignTokens.Spacing.xxl)
        .padding(.top, DesignTokens.Spacing.md)
        .padding(.bottom, DesignTokens.Spacing.md)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
        .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
    }

    // MARK: - 03 · Enter Your Email (Branch)

    private var emailEntryScreen: some View {
        VStack(spacing: 0) {
            topNavigationBar {
                step = .signIn
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Enter your email")
                        .font(DesignTokens.Typography.screenTitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.md)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("onboarding.email.title")

                    Text("We’ll send a 6-digit verification code to sign you in.")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.sm)

                    HStack(spacing: DesignTokens.Spacing.md) {
                        Image(systemName: "envelope")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)

                        TextField(
                            "",
                            text: $email,
                            prompt: Text("name@example.com").foregroundStyle(.secondary)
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
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.primary)
                        .tint(.primary)
                        .accessibilityIdentifier("onboarding.email.field")

                        if !email.isEmpty {
                            Button {
                                email = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.body)
                                    .foregroundStyle(.tertiary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, -DesignTokens.Spacing.md)
                            .accessibilityLabel("Clear email")
                        }
                    }
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .frame(minHeight: 52)
                    .background(
                        secondarySurface,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                isEmailFocused
                                    ? Color.primary
                                    : DesignTokens.Colors.hairlineBorder(
                                        for: colorScheme,
                                        contrast: colorSchemeContrast
                                    ),
                                lineWidth: isEmailFocused ? 1.5 : DesignTokens.Border.hairline
                            )
                    )
                    .padding(.top, DesignTokens.Spacing.xxl)

                    Text("No password required.")
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, DesignTokens.Spacing.sm)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            OnboardingPrimaryCapsuleButton(
                title: "Continue",
                isLoading: isLoading,
                isDisabled: !isEmailValid
            ) {
                submitEmail()
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.md)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
            .accessibilityIdentifier("onboarding.email.continue")
        }
        .onAppear {
            isEmailFocused = true
        }
    }

    // MARK: - 04 · Check Your Email (6-Digit OTP Branch)

    private var otpScreen: some View {
        VStack(spacing: 0) {
            topNavigationBar {
                step = .email
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Check your email")
                        .font(DesignTokens.Typography.screenTitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.md)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("onboarding.otp.title")

                    Group {
                        if cleanEmail.isEmpty {
                            Text("Enter the 6-digit code sent to your email.")
                        } else {
                            Text("Enter the 6-digit code sent to \(cleanEmail).")
                        }
                    }
                    .font(DesignTokens.Typography.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, DesignTokens.Spacing.sm)

                    // 6 crisp native OTP boxes with hidden AutoFill TextField
                    ZStack {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            ForEach(0..<otpBoxCount, id: \.self) { idx in
                                let chars = Array(sanitizedOTP)
                                let digit = idx < chars.count ? String(chars[idx]) : ""
                                let isActive = isOTPFocused && idx == min(chars.count, otpBoxCount - 1)

                                Text(verbatim: digit)
                                    .font(.title2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 56)
                                    .background(
                                        secondarySurface,
                                        in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                            .strokeBorder(
                                                isActive
                                                    ? Color.primary
                                                    : DesignTokens.Colors.hairlineBorder(
                                                        for: colorScheme,
                                                        contrast: colorSchemeContrast
                                                    ),
                                                lineWidth: isActive ? 1.5 : DesignTokens.Border.hairline
                                            )
                                    )
                            }
                        }

                        TextField("", text: $otpCode)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .focused($isOTPFocused)
                            .opacity(0.01)
                            .frame(maxWidth: .infinity, minHeight: 56)
                            .accessibilityLabel("6-digit verification code")
                            .accessibilityIdentifier("onboarding.otp.field")
                            .onChange(of: otpCode) { _, newValue in
                                let filtered = String(newValue.filter(\.isNumber).prefix(otpBoxCount))
                                if filtered != newValue {
                                    otpCode = filtered
                                }
                                if filtered.count == otpBoxCount && !isLoading {
                                    verifyOTP(code: filtered)
                                }
                            }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        isOTPFocused = true
                    }
                    .padding(.top, DesignTokens.Spacing.xxl)

                    HStack(spacing: DesignTokens.Spacing.xs) {
                        Text("Didn’t get a code?")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(.secondary)

                        if resendSeconds > 0 {
                            Text("Resend in \(resendSeconds)s")
                                .font(DesignTokens.Typography.footnote.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            Button {
                                submitEmail()
                            } label: {
                                Text("Resend")
                                    .font(DesignTokens.Typography.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("onboarding.otp.resend")
                        }
                    }
                    .padding(.top, DesignTokens.Spacing.lg)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: DesignTokens.Spacing.xs) {
                OnboardingPrimaryCapsuleButton(
                    title: "Verify",
                    isLoading: isLoading,
                    isDisabled: sanitizedOTP.count < otpBoxCount
                ) {
                    verifyOTP(code: sanitizedOTP)
                }
                .accessibilityIdentifier("onboarding.otp.verify")

                Button {
                    if let mailURL = URL(string: "message://") {
                        openURL(mailURL)
                    }
                } label: {
                    Text("Open Mail")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding.otp.openMail")
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.sm)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
        }
        .onAppear {
            isOTPFocused = true
        }
    }

    // MARK: - Verifying Progress

    private var verifyingScreen: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            ProgressView()
                .controlSize(.large)
                .tint(.primary)

            Text("Verifying your code…")
                .font(DesignTokens.Typography.cardTitle)
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 05 · Choose Your Interests (Feeds Discover Cold-Start)

    private var pickTopicsScreen: some View {
        VStack(spacing: 0) {
            topNavigationBar(
                onBack: onDismissToCarousel == nil ? nil : { step = .signIn },
                trailingTitle: "Skip",
                trailingIdentifier: "onboarding.topics.skip",
                onTrailing: { completeTopicsSelection(skipped: true) }
            )

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Choose Your Interests")
                        .font(DesignTokens.Typography.screenTitle)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.md)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("onboarding.topics.title")

                    Text("Pick a few topics to personalize Discover. You can change them anytime.")
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, DesignTokens.Spacing.sm)

                    OnboardingTopicFlowLayout(horizontalSpacing: 10, verticalSpacing: 12) {
                        ForEach(OnboardingTopicOption.allTopics) { topic in
                            let isSelected = selectedTopicSlugs.contains(topic.slug)
                            Button {
                                withAnimation(.snappy(duration: 0.24)) {
                                    if isSelected {
                                        selectedTopicSlugs.remove(topic.slug)
                                    } else {
                                        selectedTopicSlugs.insert(topic.slug)
                                    }
                                }
                                topicHapticTrigger += 1
                            } label: {
                                HStack(spacing: DesignTokens.Spacing.sm) {
                                    Image(systemName: topic.systemImage)
                                        .font(.subheadline.weight(.medium))
                                        .accessibilityHidden(true)
                                    Text(topic.title)
                                        .font(isSelected ? DesignTokens.Typography.subheadlineSemibold : DesignTokens.Typography.subheadlineMedium)
                                        .lineLimit(1)
                                }
                                .foregroundStyle(isSelected ? DesignTokens.Colors.systemBackground : .primary)
                                .padding(.leading, 14)
                                .padding(.trailing, 16)
                                .frame(minHeight: 44)
                                .background(
                                    isSelected ? Color.primary : secondarySurface,
                                    in: Capsule()
                                )
                                .overlay {
                                    if !isSelected {
                                        Capsule()
                                            .strokeBorder(
                                                DesignTokens.Colors.hairlineBorder(
                                                    for: colorScheme,
                                                    contrast: colorSchemeContrast
                                                ),
                                                lineWidth: DesignTokens.Border.hairline
                                            )
                                    }
                                }
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                            .accessibilityIdentifier("onboarding.topics.chip.\(topic.slug)")
                        }
                    }
                    .padding(.top, DesignTokens.Spacing.xxl)
                    .padding(.bottom, DesignTokens.Spacing.xxl)
                    .sensoryFeedback(.selection, trigger: topicHapticTrigger)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .frame(maxWidth: 520, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: DesignTokens.Spacing.md) {
                Text(topicsSelectionCaption)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.2), value: selectedTopicSlugs.count)

                OnboardingPrimaryCapsuleButton(title: "Continue") {
                    completeTopicsSelection(skipped: false)
                }
                .accessibilityIdentifier("onboarding.topics.continue")
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.md)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private var topicsSelectionCaption: String {
        let count = selectedTopicSlugs.count
        if count == 0 {
            return String(localized: "Choose topics above, or tap Skip")
        }
        return String(localized: "\(count) topics selected")
    }

    // MARK: - 06 · Save from Any App (iOS Share Sheet Setup)

    private var saveFromAnyAppScreen: some View {
        VStack(spacing: 0) {
            topNavigationBar {
                step = .pickTopics
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    // The mock sheet is decorative; at large type the full-size instructions
                    // are more useful than a miniature whose labels no longer fit.
                    if !dynamicTypeSize.isAccessibilitySize {
                        shareSheetPreviewStage
                            .padding(.top, DesignTokens.Spacing.md)
                            .accessibilityHidden(true)
                    }

                    VStack(spacing: DesignTokens.Spacing.sm) {
                        Text("Save from Any App")
                            .font(DesignTokens.Typography.screenTitle)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("onboarding.share.title")

                        Text("Pin ReaderPod to your iOS Share Sheet to save articles, PDFs, and posts in one tap.")
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, DesignTokens.Spacing.xxl)
                    .padding(.horizontal, DesignTokens.Spacing.sm)

                    VStack(alignment: .leading, spacing: 14) {
                        numberedStepRow(1, "Tap Open Share Sheet below")
                        numberedStepRow(2, "Scroll the app row and tap More")
                        numberedStepRow(3, "Tap Edit, then tap + next to ReaderPod")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, DesignTokens.Spacing.xxl)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .padding(.bottom, DesignTokens.Spacing.xxl)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: DesignTokens.Spacing.xs) {
                if let sampleShareURL = URL(string: "https://getreaderpod.app") {
                    ShareLink(item: sampleShareURL) {
                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.body.weight(.semibold))
                            Text("Open Share Sheet")
                                .font(.headline)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(DesignTokens.Colors.systemBackground)
                        .padding(.horizontal, DesignTokens.Spacing.lg)
                        .padding(.vertical, DesignTokens.Spacing.sm)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            hasOpenedShareMenu = true
                        }
                    )
                    .accessibilityIdentifier("onboarding.share.openMenu")
                }

                Button {
                    step = .notifications
                } label: {
                    Text(hasOpenedShareMenu ? String(localized: "Continue") : String(localized: "Not Now"))
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding.share.notNow")
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.sm)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private var shareSheetPreviewStage: some View {
        VStack(spacing: 14) {
            Capsule()
                .fill(neutralSkeletonFill)
                .frame(width: 36, height: 4)
                .padding(.top, 10)

            // Shared article URL strip
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                    .fill(secondarySurface)
                    .frame(width: 28, height: 28)
                    .overlay {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                VStack(alignment: .leading, spacing: 5) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.28))
                        .frame(width: 138, height: 8)
                    Capsule()
                        .fill(Color.secondary.opacity(0.17))
                        .frame(width: 84, height: 6)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .frame(height: 48)
            .background(
                elevatedCardSurface,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )

            // Share Sheet app row (2 calm silhouettes + real ReaderPod icon + More)
            HStack(alignment: .top, spacing: DesignTokens.Spacing.lg) {
                placeholderShareTile
                placeholderShareTile

                VStack(spacing: 5) {
                    OnboardingAppIconBadge(size: 48, cornerRadius: 12)
                    Text(verbatim: "ReaderPod")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(elevatedCardSurface)
                        .frame(width: 48, height: 48)
                        .overlay {
                            Image(systemName: "ellipsis")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(
                                    DesignTokens.Colors.hairlineBorder(
                                        for: colorScheme,
                                        contrast: colorSchemeContrast
                                    ),
                                    lineWidth: DesignTokens.Border.hairline
                                )
                        )
                    Text("More")
                        .font(DesignTokens.Typography.captionSemibold)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Pin to Favorites row
            HStack(spacing: 10) {
                OnboardingAppIconBadge(size: 26, cornerRadius: 6)
                Text(verbatim: "ReaderPod")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "plus.circle.fill")
                    .font(.title3)
                    .foregroundStyle(DesignTokens.Colors.success)
            }
            .padding(.horizontal, 14)
            .frame(height: 46)
            .background(
                elevatedCardSurface,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .padding(.bottom, DesignTokens.Spacing.lg)
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .frame(maxWidth: 310)
        .background(
            secondarySurface,
            in: RoundedRectangle(cornerRadius: 24, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(
                    DesignTokens.Colors.hairlineBorder(
                        for: colorScheme,
                        contrast: colorSchemeContrast
                    ),
                    lineWidth: DesignTokens.Border.hairline
                )
        )
    }

    private var placeholderShareTile: some View {
        VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(neutralSkeletonFill)
                .frame(width: 48, height: 48)
            Capsule()
                .fill(neutralSkeletonFill.opacity(0.75))
                .frame(width: 34, height: 6)
        }
    }

    private func numberedStepRow(_ number: Int, _ text: LocalizedStringKey) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Text(number, format: .number)
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(width: 24, height: 24)
                .background(secondarySurface, in: Circle())
            Text(text)
                .font(DesignTokens.Typography.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 07 · Stay Up to Date (Apple Books / Music Notification Primer)

    private var notificationsScreen: some View {
        VStack(spacing: 0) {
            topNavigationBar {
                step = .saveFromAnyApp
            }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    lockScreenPreviewStage
                        .padding(.top, DesignTokens.Spacing.lg)
                        .accessibilityHidden(true)

                    VStack(spacing: DesignTokens.Spacing.sm) {
                        Text("Stay Up to Date")
                            .font(DesignTokens.Typography.screenTitle)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("onboarding.notifications.title")

                        Text("Get notified when your daily reading digest is ready or new essays arrive from authors you follow.")
                            .font(DesignTokens.Typography.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 36)
                    .padding(.horizontal, DesignTokens.Spacing.md)
                    .padding(.bottom, DesignTokens.Spacing.xxl)
                }
                .padding(.horizontal, DesignTokens.Spacing.xxl)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: DesignTokens.Spacing.xs) {
                OnboardingPrimaryCapsuleButton(
                    title: "Continue",
                    isLoading: isRequestingNotifications
                ) {
                    requestNotificationsAndComplete()
                }
                .accessibilityIdentifier("onboarding.notifications.continue")

                Button {
                    onComplete()
                } label: {
                    Text("Not Now")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRequestingNotifications)
                .accessibilityIdentifier("onboarding.notifications.notNow")
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
            .padding(.top, DesignTokens.Spacing.md)
            .padding(.bottom, DesignTokens.Spacing.sm)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
            .background(DesignTokens.Colors.systemBackground.ignoresSafeArea(edges: .bottom))
        }
    }

    private var lockScreenPreviewStage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 48)

            // Floating Notification Banner Pill
            HStack(spacing: DesignTokens.Spacing.md) {
                OnboardingAppIconBadge(size: 36, cornerRadius: 9)

                VStack(alignment: .leading, spacing: 6) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.32))
                        .frame(width: 78, height: 7)
                    Capsule()
                        .fill(Color.secondary.opacity(0.22))
                        .frame(width: 148, height: 6)
                    Capsule()
                        .fill(Color.secondary.opacity(0.16))
                        .frame(width: 118, height: 6)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, DesignTokens.Spacing.md)
            .background(
                elevatedCardSurface,
                in: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(
                        DesignTokens.Colors.hairlineBorder(
                            for: colorScheme,
                            contrast: colorSchemeContrast
                        ),
                        lineWidth: DesignTokens.Border.hairline
                    )
            )
            .padding(.horizontal, 18)

            Spacer(minLength: 36)

            HStack {
                lockScreenUtilityCircle("flashlight.off.fill")
                Spacer()
                lockScreenUtilityCircle("camera.fill")
            }
            .padding(.horizontal, 36)

            Capsule()
                .fill(Color.secondary.opacity(0.28))
                .frame(width: 86, height: 3.5)
                .padding(.top, 14)
                .padding(.bottom, 14)
        }
        .frame(width: 260, height: 258)
        .background(
            LinearGradient(
                colors: [
                    DesignTokens.Colors.systemBackground,
                    secondarySurface
                ],
                startPoint: .top,
                endPoint: .bottom
            ),
            in: RoundedRectangle(cornerRadius: 34, style: .continuous)
        )
    }

    private func lockScreenUtilityCircle(_ symbol: String) -> some View {
        Circle()
            .fill(Color.secondary.opacity(0.18))
            .frame(width: 34, height: 34)
            .overlay {
                Image(systemName: symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
    }

    // MARK: - Top Navigation Bar

    private func topNavigationBar(
        onBack: (() -> Void)?,
        trailingTitle: LocalizedStringKey? = nil,
        trailingIdentifier: String? = nil,
        onTrailing: (() -> Void)? = nil
    ) -> some View {
        HStack {
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(secondarySurface, in: Circle())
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
                .accessibilityLabel("Back")
                .accessibilityIdentifier("onboarding.nav.back")

            }
            Spacer()

            if let trailingTitle, let onTrailing {
                Button(action: onTrailing) {
                    Text(trailingTitle)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, DesignTokens.Spacing.sm)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(trailingIdentifier ?? "onboarding.nav.trailing")
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.sm)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions (Real Clerk Auth, Real Discover Topic Sync, Real UNUserNotificationCenter)

    private func authenticationSucceeded() {
        if mode == .logIn { onComplete() } else { step = .pickTopics }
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
                let mapped = OnboardingErrorMapper.friendlyAuthMessage(for: error, provider: String(localized: "Email"))
                alertAction = .retrySendEmail
                alertTitle = mapped.isFallback ? String(localized: "Unable to Send Code") : mapped.title
                alertMessage = mapped.isFallback
                    ? String(localized: "We couldn’t send a verification code right now. Check your email address and connection, then try again.")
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
            alertTitle = String(localized: "Code Expired")
            alertMessage = String(localized: "Your verification session expired. Request a new 6-digit code to continue.")
            isShowingAlert = true
            return
        }
        Task {
            isLoading = true
            step = .verifying
            do {
                try await LiveServicesManager.verifyEmailCode(code, flow: flow)
                authenticationSucceeded()
            } catch {
                otpCode = ""
                let mapped = OnboardingErrorMapper.friendlyAuthMessage(for: error, provider: String(localized: "Email"))
                alertAction = mapped.isExpiredCode ? .sendNewCode : .retryOTPOrResend
                alertTitle = mapped.isFallback ? String(localized: "Verification Failed") : mapped.title
                alertMessage = mapped.isFallback
                    ? String(localized: "We couldn’t verify that code. Check your email and try again, or send a new code.")
                    : mapped.message
                isShowingAlert = true
                step = .otp
            }
            isLoading = false
        }
    }

    private func completeTopicsSelection(skipped: Bool) {
        let allowedSlugs = Set(OnboardingTopicOption.allTopics.map(\.slug))
        let chosen = skipped ? [] : selectedTopicSlugs.intersection(allowedSlugs).sorted()
        UserDefaults.standard.set(chosen, forKey: "readerpod.discover.preferredTopics")
        LiveServicesManager.track(
            "onboarding_topics_selected",
            properties: [
                "count": chosen.count,
                "skipped": skipped,
                "topics": chosen.joined(separator: ",")
            ]
        )
        if !chosen.isEmpty {
            Task {
                let updated = await LiveDiscoverService.shared.updatePreferredTopics(chosen)
                if updated {
                    await ReaderPodAppStore.current?.fetchDiscoverFromCloud(forceRefresh: true)
                }
            }
        }
        step = .saveFromAnyApp
    }

    private func requestNotificationsAndComplete() {
        guard !isRequestingNotifications else { return }
        Task {
            isRequestingNotifications = true
            defer { isRequestingNotifications = false }
            let center = UNUserNotificationCenter.current()
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .badge, .sound])
                UserDefaults.standard.set(granted, forKey: "readerpod.customize.pushEnabled")
            } catch {
                UserDefaults.standard.set(false, forKey: "readerpod.customize.pushEnabled")
            }
            onComplete()
        }
    }
}

// MARK: - Responsive Wrapping Flow Layout for Topic Chips

private struct OnboardingTopicFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 10
    var verticalSpacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? 354
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentX = 0
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, currentX + size.width)
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }

        return CGSize(width: min(maxWidth, usedWidth), height: currentY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var currentX = bounds.minX
        var currentY = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > bounds.minX && currentX + size.width > bounds.maxX {
                currentX = bounds.minX
                currentY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: currentX, y: currentY),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            currentX += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

#Preview("Light") {
    OnboardingView(onContinue: {}, onExplorePro: {})
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    OnboardingView(onContinue: {}, onExplorePro: {})
        .preferredColorScheme(.dark)
}

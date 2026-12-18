import ReaderPodCore
import SwiftUI

/// Root iPhone navigation shell using 100% native iOS 26+ Liquid Glass `TabView`
/// with per-tab `NavigationStack`s and native `tabViewBottomAccessory` mini-player.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var inboxAudioJumpItem: LibraryItemViewModel? = nil
    @State private var discoverAudioJumpItem: LibraryItemViewModel? = nil
    @State private var searchAudioJumpItem: LibraryItemViewModel? = nil

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        nativeTabContainer
            .safeAreaInset(edge: .top, spacing: 0) {
                if store.isOfflineMode {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi.slash")
                            .font(.caption.weight(.semibold))
                        Text("Offline — Reading cached library")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    )
                    .padding(.top, 4)
                    .padding(.bottom, 2)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityElement(children: .combine)
                }
            }
            .animation(.smooth(duration: 0.25), value: store.isOfflineMode)
            .sheet(isPresented: $store.isPresentingRootAudioSheet) {
                FullAudioPlayerSheet(
                    controller: store.audioPlayer,
                    onSelectLocator: { locatorID in
                        store.isPresentingRootAudioSheet = false
                        store.pendingJumpLocatorID = locatorID
                        guard store.activeReaderDepth == 0,
                              let activeItem = store.audioPlayer.activeItem else {
                            return
                        }
                        let resolved = store.item(for: activeItem.id) ?? activeItem
                        if resolved.state == .inbox {
                            store.selectedPrimaryTab = .inbox
                            inboxAudioJumpItem = resolved
                        } else if store.selectedPrimaryTab == .discover && store.item(for: resolved.id) == nil {
                            discoverAudioJumpItem = resolved
                        } else if store.selectedPrimaryTab == .search {
                            searchAudioJumpItem = resolved
                        } else {
                            store.selectedPrimaryTab = .queue
                            store.selectedArticleID = resolved.id
                        }
                    }
                )
            }
    }

    @ViewBuilder
    private var nativeTabContainer: some View {
        if #available(iOS 26.1, *) {
            tabViewContent
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory(isEnabled: store.audioPlayer.hasActiveSession && store.activeReaderDepth == 0) {
                    AudioMiniPlayerView(controller: store.audioPlayer, usesNativeAccessoryChrome: true) {
                        store.isPresentingRootAudioSheet = true
                    }
                }
        } else if #available(iOS 26.0, *) {
            tabViewContent
                .tabBarMinimizeBehavior(.onScrollDown)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if store.audioPlayer.hasActiveSession && store.activeReaderDepth == 0 {
                        AudioMiniPlayerView(controller: store.audioPlayer) {
                            store.isPresentingRootAudioSheet = true
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        } else {
            tabViewContent
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if store.audioPlayer.hasActiveSession && store.activeReaderDepth == 0 {
                        AudioMiniPlayerView(controller: store.audioPlayer) {
                            store.isPresentingRootAudioSheet = true
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        }
    }

    private var tabViewContent: some View {
        TabView(selection: $store.selectedPrimaryTab) {
            Tab(PrimaryDestination.discover.title, systemImage: PrimaryDestination.discover.systemImage, value: PrimaryDestination.discover) {
                NavigationStack {
                    DiscoverView(store: store)
                        .navigationDestination(item: $discoverAudioJumpItem) { item in
                            audioJumpReaderView(for: item)
                        }
                }
            }

            Tab(PrimaryDestination.inbox.title, systemImage: PrimaryDestination.inbox.systemImage, value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                        .navigationDestination(item: $inboxAudioJumpItem) { item in
                            audioJumpReaderView(for: item)
                        }
                }
            }

            Tab(PrimaryDestination.queue.title, systemImage: PrimaryDestination.queue.systemImage, value: PrimaryDestination.queue) {
                NavigationStack {
                    QueueListView(store: store)
                        .navigationDestination(item: $store.selectedArticleID) { articleID in
                            if let item = store.item(for: articleID) {
                                if item.isTranscriptItem {
                                    TranscriptReaderView(item: item, store: store)
                                        .id(articleID)
                                        .toolbarVisibility(.hidden, for: .tabBar)
                                } else {
                                    ArticleReaderView(item: item, store: store)
                                        .id(articleID)
                                        .toolbarVisibility(.hidden, for: .tabBar)
                                }
                            } else {
                                ContentUnavailableView {
                                    Label("Article Unavailable", systemImage: "doc.questionmark")
                                } description: {
                                    Text("This article may have been removed or merged.")
                                } actions: {
                                    Button {
                                        store.selectedArticleID = nil
                                    } label: {
                                        Text("Back to Queue")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color(uiColor: .systemBackground))
                                            .padding(.horizontal, 20)
                                            .frame(minHeight: 44)
                                            .background(Color.primary, in: Capsule())
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                }
            }

            Tab(PrimaryDestination.search.title, systemImage: PrimaryDestination.search.systemImage, value: PrimaryDestination.search, role: .search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                        .navigationDestination(item: $searchAudioJumpItem) { item in
                            audioJumpReaderView(for: item)
                        }
                }
            }
        }
        .tint(.primary)
    }

    @ViewBuilder
    private func audioJumpReaderView(for item: LibraryItemViewModel) -> some View {
        if item.isTranscriptItem {
            TranscriptReaderView(item: item, store: store)
                .id(item.id)
                .toolbarVisibility(.hidden, for: .tabBar)
        } else {
            ArticleReaderView(item: item, store: store)
                .id(item.id)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
    }
}

// MARK: - Compact Auth-Only Sign-In Sheet (No Onboarding Carousel)

struct SignInSheet: View {
    private enum AuthAction { case apple, google, sendCode, verifyCode }
    private enum FocusField: Hashable { case email, otp }
    private enum AuthButtonStyle {
        case applePrimary
        case primaryAction(isReady: Bool)
        case secondary
        case secondaryDeferred
    }

    private struct AuthButtonBorder {
        let color: Color
        let width: CGFloat
    }

    private struct AuthButtonAppearance {
        let foreground: Color
        let background: Color
        let border: AuthButtonBorder?
    }

    private static let defaultCompactSheetHeight: CGFloat = 560
    private static let maximumCompactSheetHeight: CGFloat = 720
    private static let sheetChromeAndSafeAreaAllowance: CGFloat = 108

    @Bindable var store: ReaderPodAppStore
    var reauthenticate: Bool = false
    var isRoot: Bool = false
    var onCancel: (() -> Void)?
    var onLocalReset: (() -> Void)?
    var onSignedIn: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @FocusState private var focusedField: FocusField?
    @State private var emailInput: String = ""
    @State private var otpCode: String = ""
    @State private var emailFlow: ClerkEmailFlow? = nil
    @State private var activeAction: AuthAction? = nil
    @State private var lastFailedAction: AuthAction? = nil
    @State private var alertPresentation: AccountErrorPresentation? = nil
    @State private var confirmsLocalReset = false
    @State private var measuredContentHeight: CGFloat = 0
    @State private var selectedDetent: PresentationDetent = .height(SignInSheet.defaultCompactSheetHeight)

    private var isBusy: Bool { activeAction != nil }
    private var trimmedEmail: String { emailInput.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedOTP: String { otpCode.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var compactDetent: PresentationDetent {
        .height(Self.resolvedCompactHeight(for: measuredContentHeight))
    }

    private var hairlineBorderWidth: CGFloat {
        colorSchemeContrast == .increased ? DesignTokens.Border.highContrast : DesignTokens.Border.hairline
    }

    private static func resolvedCompactHeight(for contentHeight: CGFloat) -> CGFloat {
        guard contentHeight > 0 else { return defaultCompactSheetHeight }
        let fitted = ceil(contentHeight + sheetChromeAndSafeAreaAllowance)
        return min(max(fitted, defaultCompactSheetHeight), maximumCompactSheetHeight)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    VStack(spacing: DesignTokens.Spacing.xs) {
                        Image("BrandAppIcon")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous))
                            .accessibilityHidden(true)
                        Text(reauthenticate ? "Verify Your Identity" : "Sign in to ReaderPod")
                            .font(DesignTokens.Typography.sectionHeader)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(
                            reauthenticate
                                ? "Sign in again to confirm this account change."
                                : "Sync your library, highlights, and reading progress across devices."
                        )
                        .font(DesignTokens.Typography.footnote)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, DesignTokens.Spacing.xs)

                    if isRoot, let conflict = store.localAccountConflict {
                        Text(conflict == .differentAccount
                             ? "This device’s saved library belongs to a different account. Sign in with that account to keep using it."
                             : "ReaderPod can’t verify which account owns the saved data on this device.")
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                        Button("Clear Local Copy to Switch Accounts") { confirmsLocalReset = true }
                            .disabled(isBusy)
                    }

                    if emailFlow == nil {
                        VStack(spacing: DesignTokens.Spacing.sm) {
                            authProviderButton(
                                action: .apple,
                                title: "Continue with Apple",
                                style: .applePrimary
                            ) {
                                Image(systemName: "apple.logo").font(.body.weight(.semibold))
                            }
                            .accessibilityIdentifier("signin.apple")

                            authProviderButton(
                                action: .google,
                                title: "Continue with Google",
                                style: .secondary
                            ) {
                                Image("BrandGoogle").resizable().scaledToFit().frame(width: 18, height: 18)
                            }
                            .accessibilityIdentifier("signin.google")
                        }

                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.25))
                                .frame(height: 0.5)
                                .accessibilityHidden(true)
                            Text("or")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                            Rectangle()
                                .fill(Color.secondary.opacity(0.25))
                                .frame(height: 0.5)
                                .accessibilityHidden(true)
                        }

                        VStack(spacing: DesignTokens.Spacing.sm) {
                            TextField("Email address", text: $emailInput)
                                .textContentType(.emailAddress)
                                .keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.continue)
                                .focused($focusedField, equals: .email)
                                .onSubmit { run(.sendCode) }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 48)
                                .background(
                                    Color(uiColor: .tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                        .strokeBorder(
                                            focusedField == .email
                                                ? DesignTokens.Colors.textPrimary.opacity(0.45)
                                                : DesignTokens.Colors.hairlineBorder(
                                                    for: colorScheme,
                                                    contrast: colorSchemeContrast
                                                ),
                                            lineWidth: focusedField == .email ? 1.25 : hairlineBorderWidth
                                        )
                                )
                                .accessibilityIdentifier("signin.emailField")

                            authProviderButton(
                                action: .sendCode,
                                title: "Continue with Email",
                                style: trimmedEmail.isEmpty ? .secondaryDeferred : .secondary,
                                onTapOverride: trimmedEmail.isEmpty ? { focusedField = .email } : nil
                            ) {
                                Image(systemName: "envelope.fill").font(.subheadline.weight(.semibold))
                            }
                            .accessibilityIdentifier("signin.emailSubmit")
                            .accessibilityHint(
                                trimmedEmail.isEmpty
                                    ? "Focuses the email address field"
                                    : "Sends a 6-digit verification code to your email"
                            )
                            .animation(.smooth(duration: 0.18), value: trimmedEmail.isEmpty)
                        }
                    } else {
                        VStack(spacing: DesignTokens.Spacing.md) {
                            Text("Enter the 6-digit code sent to \(trimmedEmail)")
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                            TextField("6-digit code", text: $otpCode)
                                .keyboardType(.numberPad)
                                .textContentType(.oneTimeCode)
                                .submitLabel(.done)
                                .focused($focusedField, equals: .otp)
                                .onSubmit {
                                    if !trimmedOTP.isEmpty {
                                        run(.verifyCode)
                                    }
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 48)
                                .background(
                                    Color(uiColor: .tertiarySystemFill),
                                    in: RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                                        .strokeBorder(
                                            focusedField == .otp
                                                ? DesignTokens.Colors.textPrimary.opacity(0.45)
                                                : DesignTokens.Colors.hairlineBorder(
                                                    for: colorScheme,
                                                    contrast: colorSchemeContrast
                                                ),
                                            lineWidth: focusedField == .otp ? 1.25 : hairlineBorderWidth
                                        )
                                )
                                .accessibilityIdentifier("signin.otpField")

                            authProviderButton(
                                action: .verifyCode,
                                title: "Verify & Sign In",
                                style: .primaryAction(isReady: !trimmedOTP.isEmpty),
                                onTapOverride: trimmedOTP.isEmpty ? { focusedField = .otp } : nil
                            ) {
                                Image(systemName: "checkmark.shield").font(.subheadline.weight(.semibold))
                            }
                            .accessibilityIdentifier("signin.otpVerify")
                            .animation(.smooth(duration: 0.18), value: trimmedOTP.isEmpty)

                            Button {
                                emailFlow = nil
                                otpCode = ""
                                focusedField = .email
                            } label: {
                                Text("Use a Different Email")
                                    .font(DesignTokens.Typography.subheadline)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isBusy)
                        }
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.top, DesignTokens.Spacing.md)
                .padding(.bottom, DesignTokens.Spacing.xxl)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    guard newHeight > 0, abs(newHeight - measuredContentHeight) > 4 else { return }
                    let wasCompact = selectedDetent != .large
                    measuredContentHeight = newHeight
                    if wasCompact {
                        selectedDetent = .height(Self.resolvedCompactHeight(for: newHeight))
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(reauthenticate ? "Verify Account" : "Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !isRoot || onCancel != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            if let onCancel { onCancel() } else { dismiss() }
                        }
                        .disabled(isBusy)
                    }
                }
            }
        }
        .presentationDetents([compactDetent, .large], selection: $selectedDetent)
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isBusy)
        .onChange(of: focusedField) { _, newFocus in
            if newFocus != nil {
                withAnimation(.smooth(duration: 0.25)) {
                    selectedDetent = .large
                }
            }
        }
        .confirmationDialog("Clear the local ReaderPod copy?", isPresented: $confirmsLocalReset, titleVisibility: .visible) {
            Button("Clear Local Copy and Sign Out", role: .destructive) {
                Task { @MainActor in
                    await store.signOut()
                    emailFlow = nil
                    emailInput = ""
                    otpCode = ""
                    onLocalReset?()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This does not delete your online account or synced library. This device’s unsynced data will be lost.")
        }
        .alert(
            alertPresentation?.title ?? "Sign In Failed",
            isPresented: Binding(get: { alertPresentation != nil }, set: { if !$0 { alertPresentation = nil } }),
            presenting: alertPresentation
        ) { presentation in
            if presentation.recovery == .resendCode {
                Button("Send New Code") { run(.sendCode) }
            } else if let failed = lastFailedAction, presentation.recovery != .editEmail {
                Button("Try Again") { run(failed) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text($0.message) }
    }

    private func authProviderButton<Icon: View>(
        action: AuthAction,
        title: String,
        style: AuthButtonStyle,
        onTapOverride: (() -> Void)? = nil,
        @ViewBuilder icon: () -> Icon
    ) -> some View {
        let appearance = buttonAppearance(for: style)
        return Button {
            if let onTapOverride {
                onTapOverride()
            } else {
                run(action)
            }
        } label: {
            HStack(spacing: 10) {
                if activeAction == action {
                    ProgressView().tint(appearance.foreground)
                } else {
                    icon()
                    Text(title)
                        .font(DesignTokens.Typography.subheadlineSemibold)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(appearance.foreground)
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(appearance.background, in: Capsule())
            .overlay {
                if let border = appearance.border {
                    Capsule()
                        .strokeBorder(border.color, lineWidth: border.width)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .opacity(isBusy && activeAction != action ? 0.5 : 1.0)
    }

    private func buttonAppearance(for style: AuthButtonStyle) -> AuthButtonAppearance {
        // Apple HIG Sign in with Apple contrast:
        // Dark Mode -> crisp white fill with black Apple logo & label;
        // Light Mode -> crisp black fill with white Apple logo & label.
        let highContrastFill: Color = colorScheme == .dark ? .white : .black
        let highContrastInk: Color = colorScheme == .dark ? .black : .white
        let standardBorder = AuthButtonBorder(
            color: DesignTokens.Colors.hairlineBorder(for: colorScheme, contrast: colorSchemeContrast),
            width: hairlineBorderWidth
        )

        switch style {
        case .applePrimary, .primaryAction(isReady: true):
            let border = colorSchemeContrast == .increased
                ? AuthButtonBorder(color: highContrastInk.opacity(0.35), width: DesignTokens.Border.highContrast)
                : nil
            return AuthButtonAppearance(foreground: highContrastInk, background: highContrastFill, border: border)
        case .secondary:
            return AuthButtonAppearance(
                foreground: DesignTokens.Colors.textPrimary,
                background: Color(uiColor: .secondarySystemFill),
                border: standardBorder
            )
        case .secondaryDeferred, .primaryAction(isReady: false):
            return AuthButtonAppearance(
                foreground: DesignTokens.Colors.textPrimary.opacity(colorScheme == .dark ? 0.78 : 0.72),
                background: Color(uiColor: .tertiarySystemFill),
                border: standardBorder
            )
        }
    }

    private func run(_ action: AuthAction) {
        guard !isBusy else { return }
        if action == .apple || action == .google {
            focusedField = nil
        }
        if action == .sendCode, !isValidEmailAddress(trimmedEmail) {
            lastFailedAction = nil
            alertPresentation = AccountErrorPresentation(
                title: "Invalid Email Address", message: "Please enter a valid email address.", recovery: .editEmail
            )
            return
        }
        activeAction = action
        lastFailedAction = action
        let needsNewSession = reauthenticate || store.localAccountConflict != nil
        Task { @MainActor in
            defer { activeAction = nil }
            do {
                switch action {
                case .apple:
                    if try await LiveServicesManager.signInWithApple(reauthenticate: needsNewSession) { finishSignIn() }
                case .google:
                    if try await LiveServicesManager.signInWithGoogle(reauthenticate: needsNewSession) { finishSignIn() }
                case .sendCode:
                    emailFlow = try await LiveServicesManager.sendEmailCode(to: trimmedEmail, reauthenticate: needsNewSession)
                    otpCode = ""
                    focusedField = .otp
                case .verifyCode:
                    guard let flow = emailFlow else { return }
                    let cleanCode = otpCode.trimmingCharacters(in: .whitespacesAndNewlines)
                    try await LiveServicesManager.verifyEmailCode(cleanCode, flow: flow)
                    finishSignIn()
                }
            } catch {
                guard !LiveServicesManager.isUserCancelledAuthError(error) else { return }
                alertPresentation = LiveServicesManager.classifyAccountMutationError(error, defaultTitle: "Sign In Failed")
            }
        }
    }

    private func finishSignIn() {
        store.completeSignIn()
        guard store.isAuthenticated else {
            emailFlow = nil
            otpCode = ""
            return
        }
        onSignedIn()
        if !isRoot { dismiss() }
    }
}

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
    @Bindable var store: ReaderPodAppStore
    var reauthenticate: Bool = false
    var onSignedIn: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var emailInput: String = ""
    @State private var otpCode: String = ""
    @State private var emailFlow: ClerkEmailFlow? = nil
    @State private var activeAction: AuthAction? = nil
    @State private var lastFailedAction: AuthAction? = nil
    @State private var alertPresentation: AccountErrorPresentation? = nil

    private var isBusy: Bool { activeAction != nil }
    private var trimmedEmail: String { emailInput.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    VStack(spacing: DesignTokens.Spacing.xs) {
                        Image("BrandAppIcon")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        Text(reauthenticate ? "Verify Your Identity" : "Sign in to ReaderPod")
                            .font(DesignTokens.Typography.sectionHeader)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                        Text(
                            reauthenticate
                                ? "Sign in again to confirm this account change."
                                : "Sync your library, highlights, and reading progress across devices."
                        )
                            .font(DesignTokens.Typography.footnote)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, DesignTokens.Spacing.sm)

                    if emailFlow == nil {
                        VStack(spacing: DesignTokens.Spacing.sm) {
                            authProviderButton(action: .apple, title: "Continue with Apple", isPrimary: true) {
                                Image(systemName: "apple.logo").font(.body.weight(.semibold))
                            }
                            authProviderButton(action: .google, title: "Continue with Google", isPrimary: false) {
                                Image("BrandGoogle").resizable().scaledToFit().frame(width: 18, height: 18)
                            }
                        }

                        HStack(spacing: DesignTokens.Spacing.sm) {
                            Rectangle().fill(Color.secondary.opacity(0.25)).frame(height: 0.5)
                            Text("or").font(DesignTokens.Typography.caption).foregroundStyle(DesignTokens.Colors.textSecondary)
                            Rectangle().fill(Color.secondary.opacity(0.25)).frame(height: 0.5)
                        }

                        VStack(spacing: DesignTokens.Spacing.sm) {
                            TextField("Email address", text: $emailInput)
                                .textContentType(.emailAddress).keyboardType(.emailAddress)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .submitLabel(.continue).onSubmit { run(.sendCode) }
                                .padding(.horizontal, 14).frame(minHeight: 46)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            authProviderButton(action: .sendCode, title: "Continue with Email", isPrimary: false) {
                                Image(systemName: "envelope.fill").font(.subheadline.weight(.semibold))
                            }
                            .disabled(trimmedEmail.isEmpty || isBusy)
                        }
                    } else {
                        VStack(spacing: DesignTokens.Spacing.md) {
                            Text("Enter the 6-digit code sent to \(trimmedEmail)")
                                .font(DesignTokens.Typography.subheadline)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .multilineTextAlignment(.center)
                            TextField("6-digit code", text: $otpCode)
                                .keyboardType(.numberPad).textContentType(.oneTimeCode)
                                .padding(.horizontal, 14).frame(minHeight: 46)
                                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            authProviderButton(action: .verifyCode, title: "Verify & Sign In", isPrimary: true) {
                                Image(systemName: "checkmark.shield").font(.subheadline.weight(.semibold))
                            }
                            .disabled(otpCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isBusy)
                            Button("Use a Different Email") {
                                emailFlow = nil
                                otpCode = ""
                            }
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .frame(minHeight: 44)
                        }
                    }
                    if !reauthenticate {
                        DisclosureGroup("Manage Sign in with Apple") {
                            Text("To disconnect ReaderPod after deleting an account, open Settings → your Apple Account → Sign in with Apple → ReaderPod, then stop using Sign in with Apple. This does not delete a ReaderPod account.")
                                .font(DesignTokens.Typography.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(minHeight: 44)
                    }
                }
                .padding(.horizontal, DesignTokens.Spacing.xl)
                .padding(.vertical, DesignTokens.Spacing.md)
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(reauthenticate ? "Verify Account" : "Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isBusy)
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
        action: AuthAction, title: String, isPrimary: Bool, @ViewBuilder icon: () -> Icon
    ) -> some View {
        Button { run(action) } label: {
            HStack(spacing: 10) {
                if activeAction == action {
                    ProgressView().tint(isPrimary ? Color(uiColor: .systemBackground) : .primary)
                } else {
                    icon()
                    Text(title).font(DesignTokens.Typography.subheadlineSemibold)
                }
            }
            .foregroundStyle(isPrimary ? Color(uiColor: .systemBackground) : DesignTokens.Colors.textPrimary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(isPrimary ? Color.primary : Color(.tertiarySystemFill), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    private func run(_ action: AuthAction) {
        guard !isBusy else { return }
        if action == .sendCode, !isValidEmailAddress(trimmedEmail) {
            lastFailedAction = nil
            alertPresentation = AccountErrorPresentation(
                title: "Invalid Email Address", message: "Please enter a valid email address.", recovery: .editEmail
            )
            return
        }
        activeAction = action
        lastFailedAction = action
        Task { @MainActor in
            defer { activeAction = nil }
            do {
                switch action {
                case .apple:
                    if try await LiveServicesManager.signInWithApple(reauthenticate: reauthenticate) { finishSignIn() }
                case .google:
                    if try await LiveServicesManager.signInWithGoogle(reauthenticate: reauthenticate) { finishSignIn() }
                case .sendCode:
                    emailFlow = try await LiveServicesManager.sendEmailCode(to: trimmedEmail, reauthenticate: reauthenticate)
                    otpCode = ""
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
        onSignedIn()
        dismiss()
    }
}

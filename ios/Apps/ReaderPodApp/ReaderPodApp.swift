import Network
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if !DEBUG
@main
#endif
struct ReaderPodApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: ReaderPodAppStore
    @AppStorage private var appThemeMode: String
    @AppStorage private var keepScreenAwake: Bool
    @State private var shouldPresentProPaywallAfterOnboardingDismiss: Bool = false
    @State private var activeSheet: RootSheet? = nil
    @State private var lastPresentedSheet: RootSheet? = nil
    @State private var pendingSheetAfterDismiss: RootSheet? = nil
    @State private var activeFullScreenCover: RootFullScreenCover? = nil
    @State private var lastPresentedCover: RootFullScreenCover? = nil
    @State private var pendingCoverAfterDismiss: RootFullScreenCover? = nil
    @State private var pendingSheetAfterCoverDismiss: RootSheet? = nil
    @State private var pendingCoverAfterSheetDismiss: RootFullScreenCover? = nil
    @State private var isSheetContentMounted: Bool = false
    @State private var sheetWatchdogTask: Task<Void, Never>?
    @State private var signInPresentationTask: Task<Void, Never>?
    @State private var isSceneActive: Bool = true

    private enum RootSheet: Identifiable, Equatable {
        case saveLink
        case paywallNotice(LibraryItemViewModel)
        case paywallSafari(URL)
        case proPaywall
        case subscriptions
        case addSources(SourceAddRoute)
        case signIn(reauthenticate: Bool)

        var id: String {
            switch self {
            case .saveLink: return "save-link"
            case .paywallNotice(let item):
                return "paywallNotice-\(item.id)"
            case .paywallSafari(let url):
                return "paywallSafari-\(url.absoluteString)"
            case .proPaywall:
                return "proPaywall"
            case .subscriptions:
                return "subscriptions"
            case .addSources(let route):
                return "addSources-\(route.id)"
            case .signIn(let reauthenticate):
                return reauthenticate ? "signIn-reauth" : "signIn"
            }
        }
    }

    private enum RootFullScreenCover: String, Identifiable, Equatable {
        case profile
        case onboardingReplay

        var id: String { rawValue }
    }

    init() {
        #if DEBUG
        let isolatedStore = ReaderPodIsolatedAcceptance.store
        let defaults = isolatedStore?.preferenceDefaults ?? .standard
        #else
        let defaults = UserDefaults.standard
        #endif
        _appThemeMode = AppStorage(wrappedValue: "system", "readerpod.appearance.appTheme", store: defaults)
        _keepScreenAwake = AppStorage(wrappedValue: false, "readerpod.customize.keepScreenAwake", store: defaults)
        #if DEBUG
        if let isolatedStore {
            _store = State(initialValue: isolatedStore)
            return
        }
        if ReaderPodIsolatedAcceptance.copyAndScrollRequested {
            preconditionFailure("Copy/Scroll QA requires the isolated in-memory store and preferences")
        }
        #endif
        LiveServicesManager.configureIfNeeded()
        let initialStore = ReaderPodAppStore(apiBaseURL: LiveServicesManager.apiBaseURL, authTokenProvider: ClerkAuthTokenProvider())
        #if DEBUG
        let launchArguments = ProcessInfo.processInfo.arguments
        if launchArguments.contains("reader_bilingual") {
            initialStore.languagePreferences.preferredReadLanguage = .zhHans
        }
        if let screenIdx = launchArguments.firstIndex(of: "--acceptance-screen"),
           screenIdx + 1 < launchArguments.count {
            let screen = launchArguments[screenIdx + 1]
            if screen == "queue" {
                initialStore.ensureDeterministicAcceptanceQueueItemIfNeeded()
            } else if (screen == "subscriptions" || screen == "discover_writers"),
                      initialStore.subscriptions.isEmpty {
                initialStore.subscriptions = ReaderPodAppStore.sampleSubscriptions
            }
        }
        #endif
        _store = State(initialValue: initialStore)
    }

    private var preferredAppColorScheme: ColorScheme? {
        switch appThemeMode {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }

    private var canUseProduct: Bool {
        if store.hasCurrentProductAccount {
            return store.canUseCurrentProductAccount
        }
        #if DEBUG
        // Only the existing unconfigured, in-memory component harness can
        // render test routes without an account. Never a production mode.
        return ReaderPodIsolatedAcceptance.store === store && store.apiClient == nil
        #else
        return false
        #endif
    }

    @ViewBuilder
    private var rootContent: some View {
        if canUseProduct {
            AdaptiveRootView(store: store)
                .id(store.productAccount)
        } else if store.hasCurrentProductAccount {
            VStack(alignment: .leading, spacing: 14) {
                if store.isOfflineMode {
                    Text("Connect to the internet to finish account setup.")
                        .font(.title2.weight(.semibold))
                        .accessibilityIdentifier("account.setup.offline")
                } else if store.accountSetupState == .needsRetry {
                    Text("Couldn’t finish account setup.").font(.title2.weight(.semibold))
                    Button("Try Again") {
                        Task {
                            _ = await store.startProductAccount(retrying: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("account.setup.retry")
                } else {
                    ProgressView("Finishing account setup")
                        .accessibilityIdentifier("account.setup.inProgress")
                }
                Button("Sign Out") { Task { await store.signOut() } }
                Link("Support", destination: URL(string: "https://getreaderpod.app/support")!)
                Link("Privacy Policy", destination: URL(string: "https://getreaderpod.app/privacy")!)
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(24)
        } else {
            ReaderPodAccountGate(reauthenticate: LiveServicesManager.needsProductReauthentication) {
                scheduleSignInPresentation(reauthenticate: LiveServicesManager.needsProductReauthentication)
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            rootContent
                .defaultAppStorage(store.preferenceDefaults)
                .preferredColorScheme(preferredAppColorScheme)
                .onAppear {
                    updateIdleTimer()
                    isSceneActive = (scenePhase == .active)
                    #if DEBUG
                    if ReaderPodIsolatedAcceptance.requested {
                        syncModalsFromStore()
                        return
                    }
                    #endif
                    store.reconcileAuthenticationState()
                    guard canUseProduct else { return }
                    store.ingestSharedPendingImports()
                    syncModalsFromStore()
                }
                .onChange(of: keepScreenAwake) { _, _ in
                    updateIdleTimer()
                }
                .onChange(of: store.activeReaderDepth) { _, _ in
                    updateIdleTimer()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    isSceneActive = (newPhase == .active)
                    #if DEBUG
                    if ReaderPodIsolatedAcceptance.requested { return }
                    #endif
                    if newPhase == .active {
                        updateIdleTimer()
                        store.reconcileAuthenticationState()
                        guard canUseProduct else { return }
                        store.ingestSharedPendingImports()
                        Task {
                            _ = await store.flushPendingImports()
                            await store.healIncompleteQueueItems()
                        }
                    } else if newPhase == .background && canUseProduct {
                        Task { @MainActor in
                            await ReaderPodDailyReminderScheduler.rescheduleIfEnabled(store: store)
                            _ = await store.flushSpotlightIndexing()
                        }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: LiveServicesManager.productAuthorizationRejected)) { _ in
                    store.reconcileAuthenticationState()
                }
                .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.presentSignIn"))) { note in
                    guard activeFullScreenCover != .profile else { return }
                    let reauth = (note.userInfo?["reauthenticate"] as? Bool) ?? false
                    scheduleSignInPresentation(reauthenticate: reauth)
                }
                .onChange(of: store.productAccount) { old, new in
                    if old != nil && old != new { dismissTransientOverlaysForNavigation() }
                }
                .task {
                    #if DEBUG
                    if ReaderPodIsolatedAcceptance.requested { return }
                    #endif
                    await LiveServicesManager.observeProductAccountChanges {
                        store.reconcileAuthenticationState()
                    }
                }
                .task(id: store.productAccount) {
                    guard let observed = store.productAccount else { return }
                    while !Task.isCancelled, observed == store.productAccount,
                          let expiry = LiveServicesManager.accountSessionExpires, expiry != .distantFuture {
                        let delay = expiry.timeIntervalSinceNow
                        if delay <= 0 { store.reconcileAuthenticationState(); return }
                        do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                        if LiveServicesManager.productAccount != observed {
                            store.reconcileAuthenticationState()
                            return
                        }
                    }
                }
                .task(id: store.isOfflineMode ? nil : store.productAccount) {
                    #if DEBUG
                    if ReaderPodIsolatedAcceptance.requested { return }
                    #endif
                    guard store.hasCurrentProductAccount, !store.isOfflineMode,
                          await store.startProductAccount(), !Task.isCancelled else { return }
                    MetricKitDiagnosticsMonitor.shared.start()
                    EditorialBrandMetadataCache.preloadFromDiskAsync()
                    guard !Task.isCancelled, store.hasCurrentProductAccount else { return }
                    // Self-heal any legacy placeholder or numeric-ID (e.g. Id1674008350) items automatically
                    await store.healIncompleteQueueItems()
                    // Reinstall RevenueCat repair: if StoreKit 2 holds an active entitlement but RevenueCat
                    // created a fresh anonymous ID on reinstall, silently syncPurchases() without showing a login prompt.
                    let activePro = await LiveServicesManager.refreshProEntitlementWithReinstallRepair()
                    if activePro, !Task.isCancelled, store.hasCurrentProductAccount {
                        store.isProEntitled = true
                    }
                    await LiveServicesManager.observeProEntitlementUpdates { isPro in
                        guard !Task.isCancelled, store.hasCurrentProductAccount else { return }
                        store.isProEntitled = isPro
                    }
                }
                .task {
                    #if DEBUG
                    if ReaderPodIsolatedAcceptance.requested { return }
                    #endif
                    var wasOffline: Bool?
                    var reconnectFlushTask: Task<Void, Never>?
                    defer { reconnectFlushTask?.cancel() }
                    for await isOffline in Self.networkOfflineStream() {
                        let transitionedToOnline = (wasOffline == true && !isOffline)
                        wasOffline = isOffline
                        store.isOfflineMode = isOffline
                        if transitionedToOnline && isSceneActive && store.hasCurrentProductAccount {
                            reconnectFlushTask?.cancel()
                            reconnectFlushTask = Task { @MainActor in
                                _ = await store.flushPendingImports()
                            }
                        }
                    }
                }
                .onOpenURL { url in
                    guard url.scheme?.lowercased() == "readerpod" else { return }
                    let host = url.host?.lowercased()
                    if host == "debug" || host == "screen" {
                        return
                    }
                    // This app-defined OAuth route is a signed Gmail
                    // integration callback, not the Clerk sign-in callback.
                    // A signed-out share/deep link is not queued or replayed.
                    guard canUseProduct else { return }
                    if host == "oauth" {
                        if IntegrationsService.gmailProductAvailable { handleOAuthCallbackURL(url) }
                        return
                    }
                    if host == "article" {
                        handleSpotlightDeepLinkURL(url)
                        return
                    }
                    guard host == "save", let action = ShareHandoff(url: url) else {
                        store.bannerMessage = "Unsupported ReaderPod link."
                        return
                    }
                    switch action {
                    case .addLink:
                        dismissTransientOverlaysForNavigation()
                        store.isPresentingSaveLinkSheet = true
                    case .read(let key):
                        dismissTransientOverlaysForNavigation()
                        store.selectedPrimaryTab = .queue
                        store.selectedSidebarDestination = .primary(.queue)
                        store.ingestSharedPendingImports(read: key)
                    }
                }
                .onContinueUserActivity(SpotlightActivityRouter.searchableItemActivityType) { userActivity in
                    guard canUseProduct else { return }
                    handleSpotlightUserActivity(userActivity)
                }
                .onChange(of: store.isPresentingSaveLinkSheet) { _, isPresented in
                    if isPresented {
                        presentSheet(.saveLink)
                    } else {
                        if pendingSheetAfterDismiss == .saveLink { pendingSheetAfterDismiss = nil }
                        if pendingSheetAfterCoverDismiss == .saveLink { pendingSheetAfterCoverDismiss = nil }
                        if activeSheet == .saveLink { activeSheet = nil }
                    }
                }
                .onChange(of: store.pendingPaywallNoticeItem) { _, newItem in
                    if let newItem {
                        presentSheet(.paywallNotice(newItem))
                    } else {
                        if case .paywallNotice = pendingSheetAfterDismiss {
                            pendingSheetAfterDismiss = nil
                        }
                        if case .paywallNotice = pendingSheetAfterCoverDismiss {
                            pendingSheetAfterCoverDismiss = nil
                        }
                        if case .paywallNotice = activeSheet {
                            activeSheet = nil
                        }
                    }
                }
                .onChange(of: store.isPresentingProPaywall) { _, isPresenting in
                    if isPresenting {
                        presentSheet(.proPaywall)
                    } else {
                        if pendingSheetAfterDismiss == .proPaywall {
                            pendingSheetAfterDismiss = nil
                        }
                        if pendingSheetAfterCoverDismiss == .proPaywall {
                            pendingSheetAfterCoverDismiss = nil
                        }
                        if activeSheet == .proPaywall {
                            activeSheet = nil
                        }
                    }
                }
                .onChange(of: store.isPresentingSubscriptions) { _, isPresenting in
                    if isPresenting {
                        presentSheet(.subscriptions)
                    } else {
                        if pendingSheetAfterDismiss == .subscriptions {
                            pendingSheetAfterDismiss = nil
                        }
                        if pendingSheetAfterCoverDismiss == .subscriptions {
                            pendingSheetAfterCoverDismiss = nil
                        }
                        if activeSheet == .subscriptions {
                            activeSheet = nil
                        }
                    }
                }
                .onChange(of: store.sourceAddCoordinator.activeRoute) { _, route in
                    if let route {
                        presentSheet(.addSources(route))
                    } else {
                        if case .addSources = pendingSheetAfterDismiss {
                            pendingSheetAfterDismiss = nil
                        }
                        if case .addSources = pendingSheetAfterCoverDismiss {
                            pendingSheetAfterCoverDismiss = nil
                        }
                        if case .addSources = activeSheet {
                            activeSheet = nil
                        }
                    }
                }
                .onChange(of: store.isPresentingProfileSheet) { _, isPresenting in
                    if isPresenting {
                        presentCover(.profile)
                    } else {
                        if pendingCoverAfterDismiss == .profile {
                            pendingCoverAfterDismiss = nil
                        }
                        if pendingCoverAfterSheetDismiss == .profile {
                            pendingCoverAfterSheetDismiss = nil
                        }
                        if activeFullScreenCover == .profile {
                            activeFullScreenCover = nil
                        }
                    }
                }
                .onChange(of: store.isPresentingOnboardingReplay) { _, isPresenting in
                    if isPresenting {
                        presentCover(.onboardingReplay)
                    } else {
                        if pendingCoverAfterDismiss == .onboardingReplay {
                            pendingCoverAfterDismiss = nil
                        }
                        if pendingCoverAfterSheetDismiss == .onboardingReplay {
                            pendingCoverAfterSheetDismiss = nil
                        }
                        if activeFullScreenCover == .onboardingReplay {
                            activeFullScreenCover = nil
                        }
                    }
                }
                .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
                    Group {
                        switch sheet {
                        case .saveLink:
                            QueueLinkEditor(store: store)
                        case .paywallNotice(let paywallItem):
                            PaywallSavedNoticeSheet(
                                item: paywallItem,
                                onOpenInSafari: {
                                    let targetURL = URL(string: paywallItem.canonicalURL)
                                    store.pendingPaywallNoticeItem = nil
                                    if let targetURL {
                                        pendingSheetAfterDismiss = .paywallSafari(targetURL)
                                    }
                                    activeSheet = nil
                                },
                                onKeepInQueue: {
                                    store.pendingPaywallNoticeItem = nil
                                    activeSheet = nil
                                },
                                onOpenInAppleNews: { appleNewsURL in
                                    store.pendingPaywallNoticeItem = nil
                                    activeSheet = nil
                                    #if canImport(UIKit)
                                    UIApplication.shared.open(appleNewsURL)
                                    #endif
                                }
                            )
                        case .paywallSafari(let url):
                            SafariFallbackView(url: url)
                                .ignoresSafeArea()
                        case .proPaywall:
                            ProPaywallView(
                                isProEntitled: store.isProEntitled,
                                onActivatePro: {
                                    store.isProEntitled = true
                                    store.isPresentingProPaywall = false
                                    activeSheet = nil
                                    if !store.hasCompletedOnboarding {
                                        store.completeOnboarding()
                                    }
                                },
                                onDismiss: {
                                    store.isPresentingProPaywall = false
                                    activeSheet = nil
                                }
                            )
                        case .subscriptions:
                            NavigationStack {
                                SubscriptionsView(store: store)
                                    .toolbar {
                                        ToolbarItem(placement: .cancellationAction) {
                                            Button("Done") {
                                                store.isPresentingSubscriptions = false
                                                activeSheet = nil
                                            }
                                        }
                                    }
                            }
                        case .addSources(let route):
                            AddSourcesView(store: store, initialRoute: route)
                        case .signIn(let reauthenticate):
                            SignInSheet(store: store, reauthenticate: reauthenticate) {
                                activeSheet = nil
                            }
                        }
                    }
                    .onAppear {
                        isSheetContentMounted = true
                        sheetWatchdogTask?.cancel()
                    }
                }
                .fullScreenCover(item: $activeFullScreenCover, onDismiss: handleCoverDismiss) { cover in
                    switch cover {
                    case .profile:
                        ProfileSheetView(store: store)
                    case .onboardingReplay:
                        OnboardingView(
                            onContinue: {
                                store.completeOnboarding()
                                activeFullScreenCover = nil
                            },
                            onExplorePro: {
                                shouldPresentProPaywallAfterOnboardingDismiss = true
                                store.isPresentingOnboardingReplay = false
                                activeFullScreenCover = nil
                            },
                            onImportEntries: store.onboardingImporter,
                            onDismiss: {
                                store.isPresentingOnboardingReplay = false
                                activeFullScreenCover = nil
                            }
                        )
                    }
                }
                .modifier(AppleSessionGate(store: store))
        }
        .commands {
            ReaderPodCommands(store: store)
        }
    }

    private func syncModalsFromStore() {
        if store.isPresentingOnboardingReplay {
            presentCover(.onboardingReplay)
        } else if store.isPresentingProfileSheet {
            presentCover(.profile)
        } else if store.isPresentingSaveLinkSheet {
            presentSheet(.saveLink)
        } else if let paywallItem = store.pendingPaywallNoticeItem {
            presentSheet(.paywallNotice(paywallItem))
        } else if store.isPresentingProPaywall {
            presentSheet(.proPaywall)
        } else if let route = store.sourceAddCoordinator.activeRoute {
            presentSheet(.addSources(route))
        } else if store.isPresentingSubscriptions {
            presentSheet(.subscriptions)
        }
    }

    private func scheduleSignInPresentation(reauthenticate: Bool) {
        signInPresentationTask?.cancel()
        signInPresentationTask = Task { @MainActor in
            if store.isPresentingRootAudioSheet {
                store.isPresentingRootAudioSheet = false
                try? await Task.sleep(for: .milliseconds(380))
            }
            await waitForUIKitModalSettleIfNeeded()
            guard !Task.isCancelled, activeFullScreenCover != .profile else { return }
            presentSheet(.signIn(reauthenticate: reauthenticate))
        }
    }

    @MainActor
    private func waitForUIKitModalSettleIfNeeded() async {
        #if canImport(UIKit)
        for _ in 0..<12 {
            let presented = activeKeyWindowRootViewController()?.presentedViewController
            if let presented, presented.isBeingDismissed || presented is UIAlertController {
                try? await Task.sleep(for: .milliseconds(50))
            } else {
                break
            }
        }
        #endif
    }

    #if canImport(UIKit)
    private func activeKeyWindowRootViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
            ?? scenes.flatMap(\.windows).first?.rootViewController
    }
    #endif

    private func presentSheet(_ sheet: RootSheet, allowRetryOnDrop: Bool = true) {
        if case .signIn = sheet {} else if !canUseProduct { return }
        if activeFullScreenCover != nil || lastPresentedCover != nil {
            pendingSheetAfterCoverDismiss = sheet
            activeFullScreenCover = nil
            return
        }
        if activeSheet?.id == sheet.id {
            return
        }
        if activeSheet != nil || lastPresentedSheet != nil {
            pendingSheetAfterDismiss = sheet
            activeSheet = nil
            armDismissFallbackWatchdog()
            return
        }
        isSheetContentMounted = false
        lastPresentedSheet = sheet
        activeSheet = sheet
        armPresentationWatchdog(for: sheet, allowRetryOnDrop: allowRetryOnDrop)
    }

    private func armPresentationWatchdog(for sheet: RootSheet, allowRetryOnDrop: Bool) {
        sheetWatchdogTask?.cancel()
        sheetWatchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            guard activeSheet?.id == sheet.id, !isSheetContentMounted else { return }
            // UIKit dropped the presentation (e.g., concurrent child alert/sheet dismissal).
            // Reset stale state so `lastPresentedSheet` never wedges future modals.
            activeSheet = nil
            lastPresentedSheet = nil
            if allowRetryOnDrop {
                await waitForUIKitModalSettleIfNeeded()
                try? await Task.sleep(for: .milliseconds(180))
                guard !Task.isCancelled, activeSheet == nil, lastPresentedSheet == nil else { return }
                presentSheet(sheet, allowRetryOnDrop: false)
            } else {
                syncModalsFromStore()
            }
        }
    }

    private func armDismissFallbackWatchdog() {
        sheetWatchdogTask?.cancel()
        sheetWatchdogTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled else { return }
            if activeSheet == nil && lastPresentedSheet != nil {
                handleSheetDismiss()
            }
        }
    }

    private func presentCover(_ cover: RootFullScreenCover) {
        guard canUseProduct else { return }
        if activeFullScreenCover == cover {
            return
        }
        if activeSheet != nil || lastPresentedSheet != nil {
            pendingCoverAfterSheetDismiss = cover
            activeSheet = nil
            armDismissFallbackWatchdog()
            return
        }
        if activeFullScreenCover != nil || lastPresentedCover != nil {
            pendingCoverAfterDismiss = cover
            activeFullScreenCover = nil
            return
        }
        lastPresentedCover = cover
        activeFullScreenCover = cover
    }

    private func handleSheetDismiss() {
        sheetWatchdogTask?.cancel()
        isSheetContentMounted = false
        let dismissedSheet = lastPresentedSheet
        lastPresentedSheet = nil

        switch dismissedSheet {
        case .saveLink:
            if pendingSheetAfterDismiss != .saveLink { store.isPresentingSaveLinkSheet = false }
        case .paywallNotice(let item):
            if store.pendingPaywallNoticeItem?.id == item.id {
                store.pendingPaywallNoticeItem = nil
            }
        case .paywallSafari:
            break
        case .proPaywall:
            if pendingSheetAfterDismiss != .proPaywall {
                store.isPresentingProPaywall = false
            }
        case .subscriptions:
            if pendingSheetAfterDismiss != .subscriptions {
                store.isPresentingSubscriptions = false
            }
        case .addSources:
            if case .addSources = pendingSheetAfterDismiss {
                break
            }
            store.sourceAddCoordinator.dismiss()
        case .signIn, nil:
            break
        }

        if let nextSheet = pendingSheetAfterDismiss {
            pendingSheetAfterDismiss = nil
            presentSheet(nextSheet)
            return
        }

        if let nextCover = pendingCoverAfterSheetDismiss {
            pendingCoverAfterSheetDismiss = nil
            presentCover(nextCover)
            return
        }

        syncModalsFromStore()
    }

    private func handleCoverDismiss() {
        let dismissedCover = lastPresentedCover
        lastPresentedCover = nil

        switch dismissedCover {
        case .profile:
            if pendingCoverAfterDismiss != .profile {
                store.isPresentingProfileSheet = false
            }
        case .onboardingReplay:
            if pendingCoverAfterDismiss != .onboardingReplay {
                store.isPresentingOnboardingReplay = false
            }
        case nil:
            break
        }

        if dismissedCover == .onboardingReplay, shouldPresentProPaywallAfterOnboardingDismiss {
            shouldPresentProPaywallAfterOnboardingDismiss = false
            store.isPresentingProPaywall = true
            presentSheet(.proPaywall)
            return
        }

        if let nextCover = pendingCoverAfterDismiss {
            pendingCoverAfterDismiss = nil
            presentCover(nextCover)
            return
        }

        if let nextSheet = pendingSheetAfterCoverDismiss {
            pendingSheetAfterCoverDismiss = nil
            presentSheet(nextSheet)
            return
        }

        syncModalsFromStore()
    }

    private func handleOAuthCallbackURL(_ url: URL) {
        guard let (attempt, receipt) = GmailSignInAttempt.receiveBrowser(url, store: store) else { return }
        switch receipt {
        case .connected(let payload):
            IntegrationsService.storeGmailTokens(payload)
            NotificationCenter.default.post(
                name: Notification.Name("app.readerpod.gmailAuthDidChange"),
                object: nil
            )
            if let email = payload.accountEmail, !email.isEmpty {
                store.bannerMessage = "Connected Gmail (\(email))."
            } else {
                store.bannerMessage = "Gmail connected."
                Task { @MainActor in
                    guard attempt.current(store),
                          let email = await IntegrationsService.shared.fetchGmailAccountEmail(accessToken: payload.accessToken),
                          attempt.current(store),
                          IntegrationCredentialStore.load(.gmailAccessToken) == payload.accessToken else { return }
                    IntegrationCredentialStore.save(email, for: .gmailAccountEmail)
                    NotificationCenter.default.post(
                        name: Notification.Name("app.readerpod.gmailAuthDidChange"),
                        object: nil
                    )
                }
            }
        case .denied:
            store.bannerMessage = "Gmail sign-in didn’t complete. Please try again."
        }
    }

    private func dismissTransientOverlaysForNavigation() {
        signInPresentationTask?.cancel()
        sheetWatchdogTask?.cancel()
        pendingSheetAfterDismiss = nil
        pendingCoverAfterDismiss = nil
        pendingSheetAfterCoverDismiss = nil
        pendingCoverAfterSheetDismiss = nil
        shouldPresentProPaywallAfterOnboardingDismiss = false
        store.pendingPaywallNoticeItem = nil
        store.isPresentingProfileSheet = false
        store.isPresentingProPaywall = false
        store.isPresentingSubscriptions = false
        store.sourceAddCoordinator.dismiss()
        store.isPresentingSaveLinkSheet = false
        store.isPresentingOnboardingReplay = false
        store.isPresentingRootAudioSheet = false
        if activeSheet == nil { lastPresentedSheet = nil }
        if activeFullScreenCover == nil { lastPresentedCover = nil }
        activeSheet = nil
        activeFullScreenCover = nil
    }

    private func handleSpotlightUserActivity(_ userActivity: NSUserActivity) {
        // Extract Sendable identifier synchronously before entering async Task (Swift 6 strict concurrency).
        guard let identifier = SpotlightActivityRouter.extractSpotlightIdentifier(from: userActivity) else {
            store.bannerMessage = "Unsupported ReaderPod link."
            return
        }
        store.reconcileAuthenticationState()
        Task { @MainActor in
            let resolution = await store.handleSpotlightIdentifier(identifier)
            if case .openArticle = resolution {
                dismissTransientOverlaysForNavigation()
            }
        }
    }

    private func handleSpotlightDeepLinkURL(_ url: URL) {
        store.reconcileAuthenticationState()
        Task { @MainActor in
            let resolution = await store.handleSpotlightDeepLinkURL(url)
            if case .openArticle = resolution {
                dismissTransientOverlaysForNavigation()
            }
        }
    }

    private func updateIdleTimer() {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake && store.activeReaderDepth > 0
        #endif
    }

    private static func networkOfflineStream() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "app.readerpod.network.monitor", qos: .utility)
            monitor.pathUpdateHandler = { path in
                continuation.yield(path.status != .satisfied)
            }
            continuation.onTermination = { _ in
                monitor.cancel()
            }
            monitor.start(queue: queue)
        }
    }
}

private struct ReaderPodAccountGate: View {
    var reauthenticate: Bool
    var onSignIn: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                Image("BrandAppIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 60, height: 60)
                    .clipShape(.rect(cornerRadius: 14))
                    .accessibilityHidden(true)
                Text("Sign in to ReaderPod")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Sign in to discover, save, read, and listen in ReaderPod.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                Button(reauthenticate ? "Sign In Again" : "Sign In", action: onSignIn)
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("account.gate.signIn")
                if let url = URL(string: "https://getreaderpod.app/support") {
                    Link("Help & Support", destination: url)
                }
                if let url = URL(string: "https://getreaderpod.app/privacy") {
                    Link("Privacy Policy", destination: url)
                }
            }
            .frame(maxWidth: 500, alignment: .leading)
            .padding(DesignTokens.Spacing.xl)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("account.gate")
    }
}

private struct AdaptiveRootView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme

    #if DEBUG
    @State private var debugRoute: String? = {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--acceptance-screen"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }()
    @State private var debugEmail: String = "e2e+clerk_test@example.com"
    #endif

    var body: some View {
        Group {
            #if DEBUG
            if let screen = debugRoute {
                debugAcceptanceView(for: screen)
                    .id(screen)
            } else {
                standardRootView
            }
            #else
            standardRootView
            #endif
        }
        .overlay(alignment: .bottom) {
            if let banner = store.bannerMessage,
               store.undoSnapshot == nil,
               !store.isAddingArticleToastVisible {
                Button {
                    withAnimation(.easeOut(duration: 0.2)) {
                        store.bannerMessage = nil
                    }
                } label: {
                    Text(banner)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(DesignTokens.Colors.toastSurface(for: colorScheme), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
                        )
                        .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
                .padding(
                    .bottom,
                    store.hasCompletedOnboarding && store.activeReaderDepth == 0 ? 78 : 28
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityLabel("Dismiss notification: \(banner)")
            }
        }
        .animation(.smooth(duration: 0.22), value: store.bannerMessage)
        .onChange(of: colorScheme) { _, newScheme in
            store.syncThemeForSystemColorScheme(newScheme)
        }
        .task(id: store.bannerMessage) {
            guard let message = store.bannerMessage else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            if store.bannerMessage == message {
                withAnimation(.easeOut(duration: 0.2)) {
                    store.bannerMessage = nil
                }
            }
        }
        #if DEBUG
        .onAppear {
            DebugNavigationBridge.shared.onRouteChange = { target in
                if target != "reader_audio" { store.audioPlayer.stop() }
                applyDebugRoute(target)
            }
            DebugNavigationBridge.shared.startListeningIfNeeded()
        }
        .onOpenURL { url in
            guard url.scheme?.lowercased() == "readerpod" else { return }
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            if url.host?.lowercased() == "debug", pathComponents.count >= 2, pathComponents[0] == "screen" {
                applyDebugRoute(pathComponents[1])
            } else if url.host?.lowercased() == "screen", let target = pathComponents.first {
                applyDebugRoute(target)
            }
        }
        #endif
    }

    @ViewBuilder
    private var standardRootView: some View {
        if !store.hasCompletedOnboarding {
            OnboardingView(
                onContinue: {
                    store.completeOnboarding()
                },
                onExplorePro: {
                    store.isPresentingProPaywall = true
                },
                onImportEntries: store.onboardingImporter,
                onContinueLocally: nil
            )
        } else {
            Group {
                if horizontalSizeClass == .regular {
                    iPadRootSplitView(store: store)
                } else {
                    MainTabView(store: store)
                }
            }
            .clipboardLinkPrompt(store: store)
        }
    }

    #if DEBUG
    private func applyDebugRoute(_ target: String) {
        store.pendingPaywallNoticeItem = nil
        store.isPresentingProfileSheet = false
        store.isPresentingProPaywall = false
        store.isPresentingSubscriptions = false
        store.sourceAddCoordinator.dismiss()
        store.isPresentingSaveLinkSheet = false
        store.isPresentingOnboardingReplay = false
        debugRoute = (target == "live" || target == "reset") ? nil : target
    }

    private func applyDebugTabScreen(_ screen: String) {
        store.hasCompletedOnboarding = true
        store.selectedArticleID = nil
        store.activeReaderDepth = 0
        store.isPresentingProfileSheet = false
        switch screen {
        case "discover":
            store.selectedPrimaryTab = .discover
            store.selectedSidebarDestination = .primary(.discover)
        case "inbox":
            store.selectedPrimaryTab = .inbox
            store.selectedSidebarDestination = .primary(.inbox)
        case "search":
            store.selectedPrimaryTab = .search
            store.selectedSidebarDestination = .primary(.search)
        case "profile":
            store.selectedPrimaryTab = .queue
            store.selectedSidebarDestination = .primary(.queue)
            store.isPresentingProfileSheet = true
        default:
            store.selectedPrimaryTab = .queue
            store.selectedSidebarDestination = .primary(.queue)
            if screen == "queue", !ReaderPodIsolatedAcceptance.requested {
                store.ensureDeterministicAcceptanceQueueItemIfNeeded()
            }
        }
    }

    @ViewBuilder
    private func debugAcceptanceView(for screen: String) -> some View {
        let firstItem = store.items.first(where: { $0.state == .queue && !$0.isTranscriptItem }) ?? store.items.first ?? ReaderPodAppStore.sampleItems.first
        switch screen {
        case "privacy_prompt" where ReaderPodIsolatedAcceptance.requested:
            ReaderPodPromptAcceptance()
        case "onboarding":
            OnboardingView(
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportEntries: store.onboardingImporter
            )
        case "queue", "discover", "inbox", "search", "profile":
            Group {
                if horizontalSizeClass == .regular {
                    iPadRootSplitView(store: store)
                } else {
                    MainTabView(store: store)
                }
            }
            .onAppear {
                applyDebugTabScreen(screen)
            }
            .onChange(of: screen) { _, newScreen in
                applyDebugTabScreen(newScreen)
            }
        case "reader", "reader_original":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original)
                }
                .id(screen)
            }
        case "reader_bilingual":
            let bilingualItem = store.items.first(where: { $0.id == "item-queue-4" })
                ?? ReaderPodAppStore.sampleItems.first(where: { $0.id == "item-queue-4" })
                ?? firstItem
            if let bilingualItem {
                NavigationStack {
                    ArticleReaderView(item: bilingualItem, store: store, initialLanguageMode: .bilingual)
                }
                .id(screen)
            }
        case "reader_native_highlights":
            let nativeSeedItem = store.items.first(where: { $0.id == ReaderNativeAcceptanceSeed.itemID })
                ?? ReaderNativeAcceptanceSeed.makeSeedItem()
            NavigationStack {
                ArticleReaderView(item: nativeSeedItem, store: store, initialLanguageMode: .original)
                    .onAppear {
                        ReaderNativeAcceptanceSeed.prepareItem(in: store)
                    }
            }
            .id(screen)
        case "reader_audio":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original)
                        .onAppear {
                            store.audioPlayer.startListening(
                                item: firstItem,
                                mode: .original,
                                targetLanguage: .zhHans
                            )
                        }
                }
                .id(screen)
            }
        case "reader_appearance":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original, initialShowAppearance: true)
                }
                .id(screen)
            }
        case "reader_folio":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original, initialShowFolio: true)
                }
                .id(screen)
            }
        case "reader_paywall_wsj_preview",
             "reader_paywall_wsj_preview_light",
             "reader_paywall_wsj_cta_dark",
             "reader_paywall_wsj_cta_light",
             "reader_paywall_wsj_cta_safari",
             "reader_paywall_wsj_safari",
             "reader_paywall_wsj_no_preview",
             "queue_paywall",
             "paywall_saved_sheet":
            debugPaywallVerificationView(for: screen)
                .id(screen)
        case "notebook":
            NavigationStack {
                NotebookView(store: store)
            }
        case "account":
            NavigationStack {
                AccountSettingsView(store: store, userEmail: $debugEmail, onAccountClosed: {})
            }
        case "connections":
            NavigationStack {
                ConnectionsSettingsView(store: store)
            }
        case "gmail_connect":
            NavigationStack {
                GmailConnectionDetailView(
                    store: store,
                    forwardingAddress: store.newsletterForwardingAddress,
                    previewConnectedOverride: false
                )
            }
        case "gmail_manage":
            NavigationStack {
                GmailConnectionDetailView(
                    store: store,
                    forwardingAddress: store.newsletterForwardingAddress,
                    previewConnectedOverride: true
                )
            }
        case "api_cli":
            NavigationStack {
                APIAndCLISettingsView()
            }
        case "language_audio":
            NavigationStack {
                LanguageAudioSettingsView(store: store)
            }
        case "app_appearance":
            NavigationStack {
                AppAppearanceSettingsView(store: store)
            }
        case "font_picker", "font_picker_zh":
            NavigationStack {
                FontPickerListView(settings: $store.appearance, showChineseScript: true, initialShowChineseTab: screen == "font_picker_zh")
            }
            .id(screen)
        case "customize":
            NavigationStack {
                CustomizeSettingsView(store: store)
            }
        case "paywall":
            ProPaywallView(
                isProEntitled: store.isProEntitled,
                onActivatePro: { store.isProEntitled = true },
                onDismiss: {}
            )
        case "subscriptions":
            NavigationStack {
                SubscriptionsView(store: store)
            }
        case "discover_writers":
            NavigationStack {
                DiscoverWritersView(store: store, onToast: { _ in })
            }
        case "add_sources":
            AddSourcesView(
                store: store,
                initialRoute: .hub(initialTab: .feedsAndWriters)
            )
        case "save_link":
            NavigationStack {
                QueueListView(store: store)
            }
            .onAppear {
                store.isPresentingSaveLinkSheet = true
            }
        case "transcript":
            if let transcriptItem = store.items.first(where: { $0.isTranscriptItem }) ?? firstItem {
                NavigationStack {
                    TranscriptReaderView(item: transcriptItem, store: store)
                }
            }
        case "video_player":
            if let embedURL = URL(string: "https://player.vimeo.com/video/1012826397"),
               let canonicalURL = URL(string: "https://aeon.co/videos/dexterity-yields-beauty-in-the-ancient-indigenous-art-of-grass-weaving") {
                EmbeddedVideoPlayerSheet(
                    embedURL: embedURL,
                    canonicalURL: canonicalURL,
                    title: "Dexterity yields beauty in the ancient Indigenous art of grass weaving"
                )
            }
        case "image_viewer":
            if let imageURL = URL(string: "https://upload.wikimedia.org/wikipedia/commons/thumb/e/e3/Paul_Graham_2014.jpg/640px-Paul_Graham_2014.jpg") {
                FullScreenImageViewer(url: imageURL)
            }
        case "subscription_status":
            NavigationStack {
                SubscriptionStatusView(store: store, onRequestProPaywall: {
                    store.isPresentingProPaywall = true
                })
            }
        case "notifications":
            NavigationStack {
                NotificationsOverviewView(store: store)
            }
        default:
            standardRootView
        }
    }

    @ViewBuilder
    private func debugPaywallVerificationView(for screen: String) -> some View {
        let heroURLString = Self.seedDebugEditorialHeroIfNeeded(
            urlString: "https://images.example.com/editorial-ai-models-hero.jpg"
        )
        let isAppleNewsScenario = screen == "reader_paywall_wsj_preview"
            || screen == "reader_paywall_wsj_preview_light"
            || screen == "reader_paywall_wsj_cta_dark"
            || screen == "reader_paywall_wsj_cta_light"
            || screen == "queue_paywall"
        let isLightScenario = screen == "reader_paywall_wsj_preview_light"
            || screen == "reader_paywall_wsj_cta_light"
        let isNoPreviewScenario = screen == "reader_paywall_wsj_no_preview"
        let shouldScrollToCTA = screen == "reader_paywall_wsj_cta_dark"
            || screen == "reader_paywall_wsj_cta_light"
            || screen == "reader_paywall_wsj_cta_safari"
        let scenarioSlug: String = switch screen {
        case "reader_paywall_wsj_preview_light": "openai-anthropic-china-ai-model-competition-light"
        case "reader_paywall_wsj_cta_dark": "openai-anthropic-china-ai-model-competition-cta-dark"
        case "reader_paywall_wsj_cta_light": "openai-anthropic-china-ai-model-competition-cta-light"
        case "reader_paywall_wsj_cta_safari": "openai-anthropic-china-ai-model-competition-cta-safari"
        case "reader_paywall_wsj_safari": "openai-anthropic-china-ai-model-competition-safari"
        case "reader_paywall_wsj_no_preview": "openai-anthropic-china-ai-model-competition-direct"
        case "queue_paywall": "openai-anthropic-china-ai-model-competition-queue"
        case "paywall_saved_sheet": "openai-anthropic-china-ai-model-competition-sheet"
        default: "openai-anthropic-china-ai-model-competition-preview"
        }
        let previewBlocks: [ContentBlock] = isNoPreviewScenario ? [
            ContentBlock(
                locatorID: "blk_paywall_cover",
                position: 0,
                blockType: "cover",
                plainText: "Illustration: Server racks inside a frontier AI compute cluster.",
                mediaRef: heroURLString
            )
        ] : [
            ContentBlock(
                locatorID: "blk_paywall_cover",
                position: 0,
                blockType: "cover",
                plainText: "Illustration: Server racks inside a frontier AI compute cluster.",
                mediaRef: heroURLString
            ),
            ContentBlock(
                locatorID: "blk_paywall_preview_0",
                position: 1,
                blockType: "paragraph",
                plainText: "American frontier labs face mounting margin pressure as open-weight Chinese models close the capability gap at a fraction of inference costs."
            ),
            ContentBlock(
                locatorID: "blk_paywall_preview_1",
                position: 2,
                blockType: "paragraph",
                plainText: "Enterprise buyers who once paid premium per-token rates are increasingly routing production workloads to low-cost alternatives."
            )
        ]
        let wsjPaywallItem = LibraryItemViewModel(
            id: "debug-paywall-\(screen)",
            articleID: "article-debug-paywall-\(screen)",
            sourceType: .web,
            canonicalURL: "https://www.wsj.com/tech/ai/\(scenarioSlug)",
            sourceDomain: isAppleNewsScenario ? "apple.news" : "wsj.com",
            title: "Analysis | OpenAI and Anthropic Are Threatened by a Mass Shift to Cheap Chinese Models",
            authors: ["The Wall Street Journal"],
            summary: isNoPreviewScenario
                ? ""
                : "American frontier labs face mounting margin pressure as open-weight Chinese models close the capability gap at a fraction of inference costs.",
            state: .queue,
            queueOrder: 1.0,
            isPinned: false,
            isFavorite: false,
            tags: ["ai", "tech"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_allowlist_handoff",
            importStatus: "ready",
            estimatedMinutes: 3,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: previewBlocks,
            transcriptMetadata: nil,
            transcriptSegments: [],
            originalURL: isAppleNewsScenario ? "https://apple.news/A_wsj_ai_models_story" : nil
        )
        let wsjNoHeroItem = LibraryItemViewModel(
            id: "debug-paywall-wsj-no-hero",
            articleID: "article-debug-paywall-wsj-no-hero",
            sourceType: .web,
            canonicalURL: "https://www.wsj.com/tech/ai/why-enterprise-ai-budgets-are-shifting",
            sourceDomain: "wsj.com",
            title: "Why Enterprise AI Budgets Are Shifting Toward Open-Weight Models",
            authors: ["The Wall Street Journal"],
            summary: "",
            state: .queue,
            queueOrder: 2.0,
            isPinned: false,
            isFavorite: false,
            tags: ["ai", "tech"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_allowlist_handoff",
            importStatus: "ready",
            estimatedMinutes: 1,
            publishedAt: Date(timeIntervalSince1970: 1_796_800_000),
            savedAt: Date(timeIntervalSince1970: 1_796_800_000),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: nil,
            transcriptSegments: [],
            authorAvatarURL: "https://s.wsj.net/media/wsj_square_logo.png"
        )

        switch screen {
        case "reader_paywall_wsj_preview_light",
             "reader_paywall_wsj_preview",
             "reader_paywall_wsj_cta_dark",
             "reader_paywall_wsj_cta_light",
             "reader_paywall_wsj_cta_safari",
             "reader_paywall_wsj_safari",
             "reader_paywall_wsj_no_preview":
            NavigationStack {
                ArticleReaderView(item: wsjPaywallItem, store: store, initialLanguageMode: .original)
                    .onAppear {
                        store.appearance.theme = isLightScenario ? .light : .dark
                        if shouldScrollToCTA {
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(250))
                                store.pendingJumpLocatorID = "paywall_handoff_cta"
                            }
                        }
                    }
            }
            .preferredColorScheme(isLightScenario ? .light : .dark)
        case "queue_paywall":
            NavigationStack {
                QueueListView(store: store, usesSplitDetailSelection: false)
                    .onAppear {
                        store.appearance.theme = .dark
                        store.items.removeAll { $0.id.hasPrefix("debug-paywall-") }
                        store.items.insert(wsjNoHeroItem, at: 0)
                        store.items.insert(wsjPaywallItem, at: 0)
                    }
            }
            .preferredColorScheme(.dark)
        case "paywall_saved_sheet":
            NavigationStack {
                QueueListView(store: store, usesSplitDetailSelection: false)
                    .onAppear {
                        store.appearance.theme = .dark
                        store.items.removeAll { $0.id.hasPrefix("debug-paywall-") }
                        store.items.insert(wsjNoHeroItem, at: 0)
                        store.items.insert(wsjPaywallItem, at: 0)
                    }
                    .sheet(isPresented: .constant(true)) {
                        PaywallSavedNoticeSheet(
                            item: wsjPaywallItem,
                            onOpenInSafari: {},
                            onKeepInQueue: {}
                        )
                    }
            }
            .preferredColorScheme(.dark)
        default:
            standardRootView
        }
    }

    private static func seedDebugEditorialHeroIfNeeded(urlString: String) -> String {
        #if canImport(UIKit)
        guard let url = URL(string: urlString),
              RemoteImageCache.shared.memoryImage(for: url) == nil else {
            return urlString
        }
        let size = CGSize(width: 900, height: 600)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let colors = [
                UIColor(red: 0.09, green: 0.14, blue: 0.24, alpha: 1).cgColor,
                UIColor(red: 0.18, green: 0.27, blue: 0.42, alpha: 1).cgColor,
                UIColor(red: 0.78, green: 0.46, blue: 0.25, alpha: 1).cgColor
            ] as CFArray
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors,
                locations: [0.0, 0.58, 1.0]
            ) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            UIColor(white: 1.0, alpha: 0.12).setFill()
            cg.fill(CGRect(x: 64, y: 360, width: 772, height: 180))
            UIColor(red: 0.96, green: 0.84, blue: 0.56, alpha: 0.92).setFill()
            cg.fillEllipse(in: CGRect(x: 610, y: 110, width: 150, height: 150))
        }
        RemoteImageCache.shared.seedMemoryCache(image, for: url)
        #endif
        return urlString
    }
    #endif
}

#if DEBUG
@MainActor
final class DebugNavigationBridge {
    static let shared = DebugNavigationBridge()
    var onRouteChange: ((String) -> Void)?
    private var isListening = false

    func startListeningIfNeeded() {
        guard !isListening else { return }
        isListening = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let name = CFNotificationName("app.readerpod.debug.navigate" as CFString)
        CFNotificationCenterAddObserver(
            center,
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let bridge = Unmanaged<DebugNavigationBridge>.fromOpaque(observer).takeUnretainedValue()
                Task { @MainActor in
                    bridge.consumeRouteFile()
                }
            },
            name.rawValue,
            nil,
            .deliverImmediately
        )
    }

    private func consumeRouteFile() {
        let routeURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("debug_route.txt")
        guard let raw = try? String(contentsOf: routeURL, encoding: .utf8) else { return }
        let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return }
        onRouteChange?(target)
    }
}
#endif

private struct ReaderPodCommands: Commands {
    @Bindable var store: ReaderPodAppStore

    private var commandsDisabled: Bool {
        !store.hasCompletedOnboarding || !store.hasCurrentProductAccount
    }

    private func dismissModals() {
        store.isPresentingProfileSheet = false
        store.isPresentingProPaywall = false
        store.isPresentingSubscriptions = false
        store.sourceAddCoordinator.dismiss()
        store.isPresentingSaveLinkSheet = false
        store.isPresentingOnboardingReplay = false
        store.isPresentingRootAudioSheet = false
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Save Link to Queue") {
                store.isPresentingSaveLinkSheet = true
            }
            .keyboardShortcut("n", modifiers: .command)
            .disabled(commandsDisabled)
        }

        CommandMenu("Navigate") {
            Button("Discover") {
                dismissModals()
                store.selectedPrimaryTab = .discover
                store.selectedSidebarDestination = .primary(.discover)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(commandsDisabled)

            Button("Inbox") {
                dismissModals()
                store.selectedPrimaryTab = .inbox
                store.selectedSidebarDestination = .primary(.inbox)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(commandsDisabled)

            Button("Queue") {
                dismissModals()
                store.selectedPrimaryTab = .queue
                store.selectedSidebarDestination = .primary(.queue)
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(commandsDisabled)

            Button("Search") {
                dismissModals()
                store.selectedPrimaryTab = .search
                store.selectedSidebarDestination = .primary(.search)
            }
            .keyboardShortcut("4", modifiers: .command)
            .disabled(commandsDisabled)

            Divider()

            if store.activeReaderDepth > 0 {
                Button("Find in Article") {
                    NotificationCenter.default.post(name: .readerPodPresentNativeFind, object: nil)
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(commandsDisabled)
            } else {
                Button("Find in Library") {
                    dismissModals()
                    store.selectedPrimaryTab = .search
                    store.selectedSidebarDestination = .primary(.search)
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(commandsDisabled)
            }
        }
    }
}

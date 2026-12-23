import Network
import os
import ReaderPodCore
import StoreKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@main
struct ReaderPodApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: ReaderPodAppStore
    @AppStorage("readerpod.appearance.appTheme") private var appThemeMode: String = "system"
    @AppStorage("readerpod.customize.keepScreenAwake") private var keepScreenAwake: Bool = false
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
        case paywallNotice(LibraryItemViewModel)
        case paywallSafari(URL)
        case proPaywall
        case promoOffer(ResolvedStoreKitPromoOffer)
        case subscriptions
        case saveLink
        case addSources(SourceAddRoute)
        case signIn(reauthenticate: Bool)

        var id: String {
            switch self {
            case .paywallNotice(let item):
                return "paywallNotice-\(item.id)"
            case .paywallSafari(let url):
                return "paywallSafari-\(url.absoluteString)"
            case .proPaywall:
                return "proPaywall"
            case .promoOffer(let offer):
                return "promoOffer-\(offer.id)"
            case .saveLink:
                return "saveLink"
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

    #if DEBUG
    private static func localAcceptanceStore() -> ReaderPodAppStore {
        // Passing nil to ReaderPodAppStore would open the on-disk library.
        let database = try? ReaderPodDatabase.inMemory()
        assert(database != nil, "UI tests need a fresh in-memory library")
        return ReaderPodAppStore(database: database, apiBaseURL: nil, overrideOnboardingCompleted: true)
    }

    static func bilingualAcceptanceArticle() -> LibraryItemViewModel? {
        // Keep the web article's source. A file import would require a private document
        // in the signed-in account before the reader could open.
        guard var article = ReaderPodAppStore.sampleItems.first(where: { $0.id == "item-queue-4" }) else { return nil }
        article.bodyCompleteness = .full
        return article
    }
    #endif
    init() {
        LiveServicesManager.configureIfNeeded()
        MetricKitDiagnosticsMonitor.shared.start()
        EditorialBrandMetadataCache.preloadFromDiskAsync()
        #if DEBUG
        let launchArguments = ProcessInfo.processInfo.arguments
        let acceptanceScreen = launchArguments.firstIndex(of: "--acceptance-screen")
            .flatMap { launchArguments.dropFirst($0 + 1).first }
        let initialStore: ReaderPodAppStore
        if acceptanceScreen == "queue_share_setup" {
            if let enabled = ProcessInfo.processInfo.environment["READERPOD_UI_QUEUE_IMPORT"].flatMap(Bool.init) {
                LiveServicesManager.setFeatureFlagOverride(.externalAppImportEnabled, value: enabled)
                initialStore = Self.localAcceptanceStore()
            } else {
                initialStore = ReaderPodAppStore.previewStore()
            }
        } else if acceptanceScreen == "reader", launchArguments.contains("--local-translation-article") {
            initialStore = Self.localAcceptanceStore()
            let seedState: LibraryState = launchArguments.contains("--unsaved-article") ? .inbox : .queue
            ReaderContinuityAcceptanceSeed.prepareFreshLaunch(in: initialStore, state: seedState)
        } else if acceptanceScreen == "reader_toolbar_translate" {
            initialStore = Self.localAcceptanceStore()
        } else if acceptanceScreen == "reader_bilingual", launchArguments.contains("--local-bilingual-article") {
            initialStore = Self.localAcceptanceStore()
            if LiveServicesManager.productReadLease == nil, let article = Self.bilingualAcceptanceArticle() {
                initialStore.items = [article]
                // A paused session lets the test read the transcript before requesting narration.
                initialStore.audioPlayer.activeItem = article
                initialStore.audioPlayer.audioMode = .original
            }
        } else if acceptanceScreen == "inbox", launchArguments.contains("--empty-inbox") {
            initialStore = Self.localAcceptanceStore()
        } else if acceptanceScreen == "discover",
                  let feed = ProcessInfo.processInfo.environment["READERPOD_UI_DISCOVER_FEED"] {
            initialStore = DiscoverAcceptanceTransport(feed: Data(feed.utf8)).makeIsolatedDiscoverStore()
        } else {
            initialStore = ReaderPodAppStore(apiBaseURL: LiveServicesManager.apiBaseURL, authTokenProvider: ClerkAuthTokenProvider())
        }
        if launchArguments.contains("--marketing-mode") {
            initialStore.isDebugProOverrideEnabled = true
            initialStore.markOnboardedForPreview()
            initialStore.isGetStartedDismissed = true
            initialStore.applyPaidSubscriptionTier(.pro)
            initialStore.items = ReaderPodAppStore.sampleItems
            initialStore.subscriptions = ReaderPodAppStore.sampleSubscriptions
            initialStore.languagePreferences.preferredReadLanguage = .en
            initialStore.languagePreferences.preferredAudioLanguage = .en
            initialStore.languagePreferences.ttsFollowsReadingLanguage = false
            if let first = ReaderPodAppStore.sampleItems.first {
                initialStore.audioPlayer.activeItem = first
                initialStore.audioPlayer.audioMode = .original
                initialStore.audioPlayer.targetLanguage = .en
                initialStore.audioPlayer.selectedVoiceName = TTSVoiceCatalog.defaultVoice(forLanguageCode: "en").displayName
                let b2 = first.blocks.count > 3 ? first.blocks[3] : first.blocks.last
                let b4 = first.blocks.count > 5 ? first.blocks[5] : first.blocks.last
                initialStore.folioThreads[first.id] = [
                    FolioMessage(
                        isUser: true,
                        text: "What's the core reason we forget most non-fiction books?"
                    ),
                    FolioMessage(
                        isUser: false,
                        text: "Matuschak argues the bottleneck isn't reader discipline — it's the **passive transmission medium** itself.\n\n- Books deliver dense ideas like a long linear lecture, creating an *illusion of fluency* that fades within days.\n- Lasting comprehension requires active retrieval, testing edge cases, and revisiting concepts on an expanding schedule.",
                        evidenceKind: .inArticle,
                        citations: [
                            b2.map { FolioCitation(index: 1, locatorID: $0.locatorID, quotedSnippet: "passive exposure creates an illusion of fluency—everything makes sense as you read it", verified: true) },
                            b4.map { FolioCitation(index: 2, locatorID: $0.locatorID, quotedSnippet: "When learners are asked to reconstruct an argument from memory, retention jumps dramatically.", verified: true) }
                        ].compactMap { $0 },
                        suggestedFollowUps: [
                            "How would an active reading medium work?",
                            "What role does spaced repetition play?"
                        ]
                    )
                ]
            }
            Task {
                await initialStore.fetchDiscoverFromCloud(forceRefresh: false)
            }
        }
        if launchArguments.contains("reader_bilingual") {
            initialStore.languagePreferences.preferredReadLanguage = .zhHans
        }
        if let screen = acceptanceScreen {
            if screen == "queue" || (screen == "queue_share_setup" && !launchArguments.contains("--empty-queue")) {
                initialStore.ensureDeterministicAcceptanceQueueItemIfNeeded()
            } else if screen == "inbox" || screen == "discover" {
                initialStore.isDebugProOverrideEnabled = true
                initialStore.applyPaidSubscriptionTier(.pro)
            } else if (screen == "subscriptions" || screen == "discover_writers"),
                      initialStore.subscriptions.isEmpty {
                initialStore.subscriptions = ReaderPodAppStore.sampleSubscriptions
            }
        }
        #else
        let initialStore = ReaderPodAppStore(apiBaseURL: LiveServicesManager.apiBaseURL, authTokenProvider: ClerkAuthTokenProvider())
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

    var body: some Scene {
        WindowGroup {
            rootModalHostView
        }
        .commands {
            ReaderPodCommands(store: store)
        }
    }

    @ViewBuilder
    private var rootLifecycleView: some View {
        AdaptiveRootView(store: store)
            .preferredColorScheme(preferredAppColorScheme)
            .onAppear {
                #if DEBUG && targetEnvironment(simulator)
                AddSourcesSnapshotWitness.startRootHeartbeat()
                #endif
                updateIdleTimer()
                isSceneActive = (scenePhase == .active)
                store.reconcileAuthenticationState()
                store.ingestSharedPendingImports()
                syncModalsFromStore()
            }
            .onChange(of: keepScreenAwake) { _, _ in
                updateIdleTimer()
            }
            .onChange(of: store.activeReaderDepth) { oldDepth, newDepth in
                updateIdleTimer()
                if oldDepth > 0 && newDepth == 0 {
                    scheduleCalmGrowthEvaluation(delayMilliseconds: 900)
                } else if newDepth > 0 {
                    store.growthCoordinator.cancelScheduledEvaluation()
                }
            }
            .onChange(of: scenePhase) { _, newPhase in
                isSceneActive = (newPhase == .active)
                if newPhase == .active {
                    updateIdleTimer()
                    store.reconcileAuthenticationState()
                    store.ingestSharedPendingImports()
                    LiveServicesManager.reloadFeatureFlags {
                        scheduleCalmGrowthEvaluation(delayMilliseconds: 1_500)
                    }
                    Task {
                        _ = await store.flushPendingImports()
                        await store.healIncompleteQueueItems()
                        if store.subscriptionVerification != nil || store.isSubscriptionStatusUnavailable {
                            await store.refreshSubscriptionStatus()
                        }
                    }
                } else if newPhase == .background {
                    store.growthCoordinator.cancelScheduledEvaluation()
                    Task { @MainActor in
                        await ReaderPodDailyReminderScheduler.rescheduleIfEnabled(store: store)
                        _ = await store.flushSpotlightIndexing()
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.presentSignIn"))) { note in
                guard activeFullScreenCover != .profile else { return }
                let reauth = (note.userInfo?["reauthenticate"] as? Bool) ?? false
                scheduleSignInPresentation(reauthenticate: reauth)
            }
            .task {
                store.growthCoordinator.recordAppLaunch()
                await LiveServicesManager.syncAuthenticatedIdentity()
                store.reconcileAuthenticationState()
                // Self-heal any legacy placeholder or numeric-ID (e.g. Id1674008350) items automatically
                await store.healIncompleteQueueItems()
                Task {
                    await store.backfillMissingAutoTagsIfNeeded()
                }
                LiveServicesManager.reloadFeatureFlags {
                    scheduleCalmGrowthEvaluation(delayMilliseconds: 1_800)
                }
            }
            .task(id: store.onboardingOwner) {
                await store.resolveOnboarding(for: store.onboardingOwner)
            }
            .task(id: store.subscriptionAccount) {
                guard let account = store.subscriptionAccount else { return }
                await store.refreshSubscriptionStatus()
                await LiveServicesManager.observeSubscriptionTierUpdates(
                    for: account,
                    onPaid: { store.applySubscriptionCheck(.verified($0), for: account) },
                    onPaidEntitlementDisappeared: { await store.refreshSubscriptionStatus(for: account) }
                )
            }
            .task {
                var wasOffline: Bool?
                var reconnectFlushTask: Task<Void, Never>?
                defer { reconnectFlushTask?.cancel() }
                for await isOffline in Self.networkOfflineStream() {
                    let transitionedToOnline = (wasOffline == true && !isOffline)
                    wasOffline = isOffline
                    store.isOfflineMode = isOffline
                    if transitionedToOnline && isSceneActive {
                        reconnectFlushTask?.cancel()
                        reconnectFlushTask = Task { @MainActor in
                            if store.onboardingRoute == .cachedCompleted || store.onboardingRoute == .lookupUnavailable {
                                await store.resolveOnboarding(for: store.onboardingOwner)
                            }
                            _ = await store.flushPendingImports()
                        }
                    }
                }
            }
            .onOpenURL { url in
                handleIncomingURL(url)
            }
            .onContinueUserActivity(SpotlightActivityRouter.searchableItemActivityType) { userActivity in
                handleSpotlightUserActivity(userActivity)
            }
    }

    @ViewBuilder
    private var rootModalHostView: some View {
        rootLifecycleView
            .onChange(of: store.isPresentingSaveLinkSheet) { _, isPresented in
                    if isPresented {
                        presentSheet(.saveLink)
                    } else if activeSheet == .saveLink {
                        activeSheet = nil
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
                .onChange(of: store.growthCoordinator.pendingPromoOffer) { _, newOffer in
                    if let newOffer {
                        presentSheet(.promoOffer(newOffer))
                    } else {
                        if case .promoOffer = pendingSheetAfterDismiss {
                            pendingSheetAfterDismiss = nil
                        }
                        if case .promoOffer = pendingSheetAfterCoverDismiss {
                            pendingSheetAfterCoverDismiss = nil
                        }
                        if case .promoOffer = activeSheet {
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
                            QueueSaveLinkForm(onSave: attemptSaveLink)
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
                                currentPaidTier: store.paidSubscriptionTier,
                                initialTier: store.paywallPreferredTier == .plus ? .plus : .pro,
                                onActivateTier: { tier in
                                    store.applyPaidSubscriptionTier(tier)
                                    store.isPresentingProPaywall = false
                                    activeSheet = nil
                                    store.bannerMessage = String(localized: "ReaderPod \(tier.displayName) is now active.")
                                },
                                onDismiss: {
                                    store.isPresentingProPaywall = false
                                    activeSheet = nil
                                }
                            )
                        case .promoOffer(let promoOffer):
                            PromotionalOfferPopupView(
                                offer: promoOffer,
                                isProEntitled: store.paidSubscriptionTier == .pro,
                                onActivateTier: { tier in
                                    store.applyPaidSubscriptionTier(tier)
                                    store.bannerMessage = String(localized: "ReaderPod \(tier.displayName) is now active.")
                                    store.growthCoordinator.handlePromoPurchased(offer: promoOffer)
                                    activeSheet = nil
                                },
                                onDismiss: {
                                    store.growthCoordinator.handlePromoDismissed(offer: promoOffer)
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
                            onImportFile: { url in try await store.importSelectedFile(at: url) },
                            onDismiss: {
                                store.isPresentingOnboardingReplay = false
                                activeFullScreenCover = nil
                            }
                        )
                    }
                }
    }

    private func handleIncomingURL(_ url: URL) {
        guard let scheme = Bundle.main.object(forInfoDictionaryKey: "READERPOD_APP_SCHEME") as? String,
              url.scheme?.lowercased() == scheme else { return }
        let host = url.host?.lowercased()
        if host == "debug" || host == "screen" {
            return
        }
        if host == "oauth" {
            handleOAuthCallbackURL(url)
            return
        }
        if host == "article" {
            // The internal Spotlight parser uses the canonical article reference scheme.
            guard var articleURL = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
            articleURL.scheme = CoreSpotlightIndexingPolicy.deepLinkScheme
            if let normalizedURL = articleURL.url { handleSpotlightDeepLinkURL(normalizedURL) }
            return
        }
        guard host == "save",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let targetURL = components.queryItems?.first(where: { $0.name == "url" })?.value,
              !targetURL.isEmpty else {
            store.bannerMessage = String(localized: "Unsupported ReaderPod link.")
            return
        }
        let tagsRaw = components.queryItems?.first(where: { $0.name == "tags" })?.value ?? ""
        let tags = tagsRaw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let note = components.queryItems?.first(where: { $0.name == "note" })?.value ?? ""
        let isFavorite = components.queryItems?.first(where: { $0.name == "favorite" })?.value == "1"
        let isArchived = components.queryItems?.first(where: { $0.name == "archive" })?.value == "1"
        let idempotencyKey = components.queryItems?.first(where: { $0.name == "idempotencyKey" })?.value

        dismissTransientOverlaysForNavigation()
        store.selectedPrimaryTab = .queue
        store.selectedSidebarDestination = .primary(.queue)
        if let (saved, _) = store.saveURL(
            targetURL,
            tags: tags,
            note: note,
            savedVia: .shareExtension,
            silentDuplicateBanner: true
        ) {
            if let idempotencyKey,
               !idempotencyKey.isEmpty,
               let sharedDB = try? ReaderPodDatabase.appGroup(identifier: ReaderPodAppStore.appGroupIdentifier) {
                try? sharedDB.deletePendingImport(idempotencyKey: idempotencyKey)
            }
            if isFavorite && !saved.isFavorite {
                store.toggleFavorite(saved.id)
            }
            if isArchived {
                store.bulkArchive([saved.id])
            }
            if store.hasCompletedOnboarding {
                store.selectedArticleID = saved.id
            } else {
                store.bannerMessage = String(localized: "Saved to your Queue — finish signing in to read.")
            }
        }
    }

    private func syncModalsFromStore() {
        if store.isPresentingOnboardingReplay {
            presentCover(.onboardingReplay)
        } else if store.isPresentingProfileSheet {
            presentCover(.profile)
        } else if let paywallItem = store.pendingPaywallNoticeItem {
            presentSheet(.paywallNotice(paywallItem))
        } else if store.isPresentingProPaywall {
            presentSheet(.proPaywall)
        } else if let promoOffer = store.growthCoordinator.pendingPromoOffer {
            presentSheet(.promoOffer(promoOffer))
        } else if let route = store.sourceAddCoordinator.activeRoute {
            presentSheet(.addSources(route))
        } else if store.isPresentingSubscriptions {
            presentSheet(.subscriptions)
        } else if store.isPresentingSaveLinkSheet {
            presentSheet(.saveLink)
        }
    }

    private var isCalmGrowthSurface: Bool {
        isSceneActive
            && store.hasCompletedOnboarding
            && store.activeReaderDepth == 0
            && activeSheet == nil
            && lastPresentedSheet == nil
            && activeFullScreenCover == nil
            && lastPresentedCover == nil
            && !store.isPresentingSaveLinkSheet
            && !store.isPresentingProfileSheet
            && !store.isPresentingProPaywall
            && !store.isPresentingSubscriptions
            && !store.isPresentingOnboardingReplay
            && !store.isPresentingRootAudioSheet
            && store.pendingPaywallNoticeItem == nil
    }

    private func scheduleCalmGrowthEvaluation(delayMilliseconds: Int) {
        store.growthCoordinator.scheduleCalmSurfaceEvaluation(
            hasCompletedOnboarding: { store.hasCompletedOnboarding },
            isProEntitled: { store.hasProAccess },
            isCalmSurface: { isCalmGrowthSurface },
            delayMilliseconds: delayMilliseconds
        )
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
                // Retry already failed (e.g., a child modal stayed presented); clear the corresponding
                // store flag instead of calling syncModalsFromStore() which would re-arm an infinite loop.
                clearStoreFlagForDroppedSheet(sheet)
            }
        }
    }

    private func clearStoreFlagForDroppedSheet(_ sheet: RootSheet) {
        switch sheet {
        case .paywallNotice(let item):
            if store.pendingPaywallNoticeItem?.id == item.id {
                store.pendingPaywallNoticeItem = nil
            }
        case .paywallSafari:
            break
        case .proPaywall:
            store.isPresentingProPaywall = false
        case .promoOffer(let offer):
            if store.growthCoordinator.pendingPromoOffer?.id == offer.id {
                store.growthCoordinator.pendingPromoOffer = nil
            }
        case .subscriptions:
            store.isPresentingSubscriptions = false
        case .saveLink:
            store.isPresentingSaveLinkSheet = false
        case .addSources:
            store.sourceAddCoordinator.dismiss()
        case .signIn:
            break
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
            if pendingSheetAfterDismiss != .saveLink {
                store.isPresentingSaveLinkSheet = false
            }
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
        case .promoOffer(let dismissedOffer):
            if store.growthCoordinator.pendingPromoOffer?.id == dismissedOffer.id {
                store.growthCoordinator.handlePromoDismissed(offer: dismissedOffer)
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
        let pathComponents = url.pathComponents
            .filter { $0 != "/" }
            .map { $0.lowercased() }
        guard pathComponents.isEmpty || pathComponents.first == "gmail" else {
            store.bannerMessage = String(localized: "Unsupported ReaderPod link.")
            return
        }

        switch GmailOAuthCallbackParser.parse(url) {
        case .token(let token):
            let payload = GmailOAuthCallbackParser.parseTokenPayload(url)
            if let payload {
                IntegrationsService.storeGmailTokens(payload)
            } else {
                IntegrationCredentialStore.save(token, for: .gmailAccessToken)
            }
            NotificationCenter.default.post(
                name: Notification.Name("app.readerpod.gmailAuthDidChange"),
                object: nil
            )
            if let email = payload?.accountEmail, !email.isEmpty {
                store.bannerMessage = String(localized: "Connected Gmail (\(email)).")
            } else {
                store.bannerMessage = String(localized: "Gmail connected.")
                let accessToken = payload?.accessToken ?? token
                Task { @MainActor in
                    if let fetchedEmail = await IntegrationsService.shared.fetchGmailAccountEmail(accessToken: accessToken) {
                        IntegrationCredentialStore.save(fetchedEmail, for: .gmailAccountEmail)
                        NotificationCenter.default.post(
                            name: Notification.Name("app.readerpod.gmailAuthDidChange"),
                            object: nil
                        )
                    }
                }
            }
        case .error(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            store.bannerMessage = trimmed.isEmpty
                ? String(localized: "Gmail sign-in didn’t complete. Please try again.")
                : String(localized: "Gmail sign-in failed: \(trimmed)")
        case .missingToken:
            store.bannerMessage = String(localized: "Gmail sign-in didn’t complete. Please try again.")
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
        store.growthCoordinator.cancelScheduledEvaluation()
        store.growthCoordinator.pendingPromoOffer = nil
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
            store.bannerMessage = String(localized: "Unsupported ReaderPod link.")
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

    private func attemptSaveLink(_ raw: String) -> Bool {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty else { return false }
        if !candidate.contains("://") { candidate = "https://\(candidate)" }
        guard store.saveURL(candidate, tags: [], note: "", xSaveMode: nil) != nil else {
            store.bannerMessage = nil
            return false
        }
        return true
    }

    private static func networkOfflineStream() -> AsyncStream<Bool> {
        AsyncStream { continuation in
            let monitor = NWPathMonitor()
            let queue = DispatchQueue(label: "app.readerpod.network.monitor", qos: .utility)
            struct DebounceState {
                var generation: UInt64 = 0
                var pendingOfflineTask: Task<Void, Never>?
                var lastEmittedOffline: Bool?
                var isTerminated: Bool = false
            }
            let state = OSAllocatedUnfairLock<DebounceState>(initialState: DebounceState())

            monitor.pathUpdateHandler = { path in
                // Only `.unsatisfied` indicates true offline state; `.satisfied` and `.requiresConnection`
                // (on-demand VPN / cellular handoff) must NOT trigger false offline banners.
                let isUnsatisfied = (path.status == .unsatisfied)
                if !isUnsatisfied {
                    let (taskToCancel, shouldEmit) = state.withLock { current -> (Task<Void, Never>?, Bool) in
                        guard !current.isTerminated else { return (nil, false) }
                        current.generation &+= 1
                        let task = current.pendingOfflineTask
                        current.pendingOfflineTask = nil
                        let emit = current.lastEmittedOffline != false
                        current.lastEmittedOffline = false
                        return (task, emit)
                    }
                    taskToCancel?.cancel()
                    if shouldEmit {
                        continuation.yield(false)
                    }
                } else {
                    let scheduledGen: UInt64? = state.withLock { current in
                        guard !current.isTerminated,
                              current.lastEmittedOffline != true,
                              current.pendingOfflineTask == nil else {
                            return nil
                        }
                        current.generation &+= 1
                        return current.generation
                    }
                    guard let myGen = scheduledGen else { return }
                    let task = Task {
                        try? await Task.sleep(for: .milliseconds(1500))
                        guard !Task.isCancelled else { return }
                        let shouldEmit = state.withLock { current -> Bool in
                            guard !current.isTerminated, current.generation == myGen else { return false }
                            current.pendingOfflineTask = nil
                            guard current.lastEmittedOffline != true else { return false }
                            current.lastEmittedOffline = true
                            return true
                        }
                        if shouldEmit {
                            continuation.yield(true)
                        }
                    }
                    let cancelImmediately = state.withLock { current -> Bool in
                        guard !current.isTerminated, current.generation == myGen else { return true }
                        current.pendingOfflineTask = task
                        return false
                    }
                    if cancelImmediately {
                        task.cancel()
                    }
                }
            }
            continuation.onTermination = { _ in
                let taskToCancel = state.withLock { current -> Task<Void, Never>? in
                    current.isTerminated = true
                    current.generation &+= 1
                    let task = current.pendingOfflineTask
                    current.pendingOfflineTask = nil
                    return task
                }
                taskToCancel?.cancel()
                monitor.cancel()
            }
            monitor.start(queue: queue)
        }
    }
}

private struct AdaptiveRootView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.requestReview) private var requestReview
    @State private var isDraggingBannerMessage: Bool = false
    @State private var lastBannerDragEndedAt: ContinuousClock.Instant? = nil

    private struct BannerAutoDismissKey: Equatable {
        let message: String?
        let isDragging: Bool
    }

    #if DEBUG
    @State private var debugRoute: String? = {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--acceptance-screen"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }()
    @State private var debugShowsLoadingReader = true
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
                    guard !isDraggingBannerMessage,
                          lastBannerDragEndedAt.map({ ContinuousClock.now - $0 > .milliseconds(250) }) ?? true else {
                        return
                    }
                    if store.bannerMessage == banner {
                        withAnimation(.easeOut(duration: 0.2)) {
                            store.bannerMessage = nil
                        }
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
                .toastSwipeToDismiss(
                    resetID: AnyHashable(banner),
                    onDragChanged: { dragging in
                        isDraggingBannerMessage = dragging
                        if !dragging {
                            lastBannerDragEndedAt = ContinuousClock.now
                        }
                    },
                    onDismiss: {
                        if store.bannerMessage == banner {
                            withAnimation(.easeOut(duration: 0.2)) {
                                store.bannerMessage = nil
                            }
                        }
                    }
                )
                .id(banner)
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
        .onChange(of: store.growthCoordinator.reviewRequestNonce) { oldValue, newValue in
            guard newValue > oldValue else { return }
            requestReview()
        }
        .task(id: BannerAutoDismissKey(message: store.bannerMessage, isDragging: isDraggingBannerMessage)) {
            guard let message = store.bannerMessage, !isDraggingBannerMessage else { return }
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, !isDraggingBannerMessage else { return }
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
            guard let scheme = Bundle.main.object(forInfoDictionaryKey: "READERPOD_APP_SCHEME") as? String,
                  url.scheme?.lowercased() == scheme else { return }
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
        switch store.onboardingRoute {
        case .signedOut:
            OnboardingView(
                onContinue: store.completeSignIn, onExplorePro: {}, resolveAccountAfterSignIn: true
            )
        case .required:
            let owner = store.onboardingOwner
            NavigationStack {
                OnboardingPostCarouselFlow(mode: .getStarted, initialStep: .pickTopics,
                    onDismissToCarousel: nil, onComplete: { store.finishAccountOnboarding(for: owner) }, onExplorePro: {},
                    onImportFile: { url in try await store.importSelectedFile(at: url) })
            }
            .id(owner?.session)
        case .checking, .saving:
            ProgressView("Syncing your account…")
        case .lookupUnavailable, .saveUnavailable:
            let owner = store.onboardingOwner
            ContentUnavailableView {
                Label("Couldn’t sync your account", systemImage: "wifi.exclamationmark")
            } actions: {
                Button("Try Again") {
                    let completing = store.onboardingRoute == .saveUnavailable
                    Task { await store.resolveOnboarding(for: owner, completing: completing) }
                }
                Button("Sign Out") { Task { await store.signOut() } }
            }
        case .completed, .cachedCompleted:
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
        store.growthCoordinator.cancelScheduledEvaluation()
        store.growthCoordinator.pendingPromoOffer = nil
        store.isPresentingSubscriptions = false
        store.sourceAddCoordinator.dismiss()
        store.isPresentingSaveLinkSheet = false
        store.isPresentingOnboardingReplay = false
        debugRoute = (target == "live" || target == "reset") ? nil : target
    }

    private func applyDebugTabScreen(_ screen: String) {
        store.markOnboardedForPreview()
        store.activeReaderDepth = 0
        store.isPresentingProfileSheet = false
        let isMarketingRegular = store.isDebugProOverrideEnabled && horizontalSizeClass == .regular
        switch screen {
        case "discover":
            store.selectedPrimaryTab = .discover
            store.selectedSidebarDestination = .primary(.discover)
            store.selectedArticleID = isMarketingRegular ? "item-queue-3" : nil
        case "inbox", "feeds":
            store.selectedPrimaryTab = .inbox
            store.selectedSidebarDestination = .primary(.inbox)
            store.selectedArticleID = isMarketingRegular ? "item-inbox-1" : nil
        case "search":
            store.selectedPrimaryTab = .search
            store.selectedSidebarDestination = .primary(.search)
            store.selectedArticleID = nil
        case "profile":
            store.selectedPrimaryTab = .queue
            store.selectedSidebarDestination = .primary(.queue)
            store.selectedArticleID = nil
            store.isPresentingProfileSheet = true
        default:
            store.selectedPrimaryTab = .queue
            store.selectedSidebarDestination = .primary(.queue)
            store.selectedArticleID = isMarketingRegular ? "item-queue-1" : nil
            if screen == "queue" {
                store.ensureDeterministicAcceptanceQueueItemIfNeeded()
            }
        }
    }

    @ViewBuilder
    private func debugAcceptanceView(for screen: String) -> some View {
        let firstItem = store.items.first(where: {
            $0.id != ReaderNativeAcceptanceSeed.itemID
                && $0.state == .queue
                && !$0.isTranscriptItem
                && $0.importStatus == "ready"
                && LibraryItemViewModel.hasReadableWebBody($0.blocks)
        }) ?? ReaderPodAppStore.sampleItems.first
            ?? store.items.first(where: { $0.state == .queue && !$0.isTranscriptItem })
            ?? store.items.first
        switch screen {
        case "onboarding":
            OnboardingView(
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "onboarding_signin":
            OnboardingView(
                initialStep: .signIn,
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "onboarding_email":
            OnboardingView(
                initialStep: .email,
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "onboarding_otp":
            OnboardingView(
                initialStep: .otp,
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "onboarding_topics":
            OnboardingView(
                initialStep: .pickTopics,
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "onboarding_share":
            OnboardingView(
                initialStep: .saveFromAnyApp,
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "onboarding_notifications":
            OnboardingView(
                initialStep: .notifications,
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportFile: { url in try await store.importSelectedFile(at: url) }
            )
            .id(screen)
        case "marketing_pro":
            Color.clear
                .onAppear {
                    store.isDebugProOverrideEnabled = true
                    store.markOnboardedForPreview()
                    store.isGetStartedDismissed = true
                    store.applyPaidSubscriptionTier(.pro)
                    if store.items.count < 4 {
                        let existingIDs = Set(store.items.map(\.id))
                        for sample in ReaderPodAppStore.sampleItems where !existingIDs.contains(sample.id) {
                            store.items.append(sample)
                        }
                    }
                    if store.subscriptions.isEmpty {
                        store.subscriptions = ReaderPodAppStore.sampleSubscriptions
                    }
                    Task { await store.fetchDiscoverFromCloud(forceRefresh: true) }
                }
        case "voices":
            VoicePickerSheet(controller: store.audioPlayer)
                .onAppear {
                    store.audioPlayer.audioMode = .original
                    store.audioPlayer.targetLanguage = .en
                    store.audioPlayer.activeItem = firstItem
                    store.languagePreferences.preferredReadLanguage = .en
                    store.languagePreferences.preferredAudioLanguage = .en
                    store.languagePreferences.ttsFollowsReadingLanguage = false
                    store.audioPlayer.selectedVoiceName = TTSVoiceCatalog.defaultVoice(forLanguageCode: "en").displayName
                }
        case "discover_full":
            NavigationStack {
                DiscoverView(store: store)
            }
        case "queue", "queue_share_setup", "discover", "inbox", "feeds", "search", "profile":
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
        case "reader_loading":
            let fixture = ReaderPodAppStore.sampleItems.first.map { sample in
                var pendingItem = sample
                pendingItem.title = "1234567890123456789"
                pendingItem.sourceType = .xArticle
                pendingItem.canonicalURL = ""
                pendingItem.accessState = .publicFull
                pendingItem.importStatus = "queued"
                pendingItem.bodyCompleteness = .unknown
                pendingItem.blocks = []
                pendingItem.transcriptSegments = []
                return pendingItem
            }
            if let fixture {
                NavigationStack {
                    Color.clear
                        .navigationTitle("Library")
                        .navigationDestination(isPresented: $debugShowsLoadingReader) {
                            ArticleReaderView(item: fixture, store: store)
                        }
                }
                .id(screen)
            }
        case "reader", "reader_original":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original)
                }
                .id(screen)
            }
        case "reader_fetch_failed":
            if let sample = ReaderPodAppStore.sampleItems.first {
                let failedFixture = LibraryItemViewModel(
                    id: "item-debug-fetch-failed",
                    articleID: "art-debug-fetch-failed",
                    sourceType: sample.sourceType,
                    canonicalURL: sample.canonicalURL,
                    sourceDomain: sample.sourceDomain,
                    title: sample.title,
                    authors: sample.authors,
                    summary: ExtractionError.signInRequired.localizedDescription,
                    state: .queue,
                    queueOrder: sample.queueOrder,
                    isPinned: false,
                    isFavorite: false,
                    tags: sample.tags,
                    note: "",
                    accessState: .fetchFailed,
                    fallbackReason: ExtractionError.signInRequired.localizedDescription,
                    importStatus: "failed",
                    estimatedMinutes: 0,
                    publishedAt: sample.publishedAt,
                    savedAt: sample.savedAt,
                    progressLocatorID: nil,
                    progressRatio: 0,
                    blocks: [],
                    transcriptMetadata: nil,
                    transcriptSegments: [],
                    bodyCompleteness: .empty
                )
                NavigationStack {
                    ArticleReaderView(item: failedFixture, store: store, initialLanguageMode: .original)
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
                .onAppear {
                    store.languagePreferences.preferredReadLanguage = .zhHans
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
        case "reader_continuity_reopen":
            ReaderContinuityAcceptanceHostView(store: store)
                .id(screen)
        case "reader_toolbar_translate":
            let mode = ProcessInfo.processInfo.arguments
                .firstIndex(of: "--toolbar-mode")
                .flatMap { ProcessInfo.processInfo.arguments.dropFirst($0 + 1).first } ?? "unsaved_pushed"
            ReaderToolbarTranslateAcceptanceHostView(store: store, mode: mode)
                .id("\(screen)-\(mode)")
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
        case "kindle_sync":
            NavigationStack {
                SendToKindleDetailView(store: store)
            }
        case "notion_sync":
            NavigationStack {
                HighlightSyncProviderView(
                    store: store,
                    providerName: "Notion",
                    brandAsset: "BrandNotion",
                    kind: .notion
                )
            }
        case "mcp_agents":
            NavigationStack {
                MCPAgentSettingsView(
                    debugFallbackEndpointURL: URL(string: "https://preview.readerpod.example/mcp")
                )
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
                currentPaidTier: store.paidSubscriptionTier,
                initialTier: .pro,
                onActivateTier: { store.applyPaidSubscriptionTier($0) },
                onDismiss: { applyDebugRoute("live") }
            )
        case "paywall_plus":
            ProPaywallView(
                currentPaidTier: store.paidSubscriptionTier,
                initialTier: .plus,
                onActivateTier: { store.applyPaidSubscriptionTier($0) },
                onDismiss: { applyDebugRoute("live") }
            )
        case "paywall_compare":
            ProPaywallView(
                currentPaidTier: store.paidSubscriptionTier,
                initialTier: .pro,
                initialShowComparison: true,
                onActivateTier: { store.applyPaidSubscriptionTier($0) },
                onDismiss: { applyDebugRoute("live") }
            )
        case "promo_popup":
            PromotionalOfferPopupView(
                offer: ResolvedStoreKitPromoOffer.debugPreviewFixture(),
                isProEntitled: store.paidSubscriptionTier == .pro,
                onActivateTier: { store.applyPaidSubscriptionTier($0) },
                onDismiss: { applyDebugRoute("live") }
            )
        case "inbox_locked":
            NavigationStack {
                InboxListView(store: store, forceProGatePreview: true)
            }
        case "feeds_empty":
            NavigationStack {
                InboxListView(store: store)
            }
            .onAppear {
                store.isDebugProOverrideEnabled = true
                store.applyPaidSubscriptionTier(.pro)
                store.subscriptions = []
                store.items.removeAll { $0.state == .inbox }
            }
        case "discover_locked":
            NavigationStack {
                DiscoverView(store: store, forceProGatePreview: true)
            }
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
/// Only the Discover UI test supplies a feed. Keep its card and feedback off the live service
/// and out of the library and feed cache used by other launches.
private struct DiscoverAcceptanceTransport: HTTPTransport {
    let feed: Data

    @MainActor
    func makeIsolatedDiscoverStore() -> ReaderPodAppStore {
        guard let database = try? ReaderPodDatabase.inMemory(),
              let baseURL = URL(string: "https://discover.invalid/v1") else {
            // Never attach the test feed to a persistent library. The required card will be absent.
            return ReaderPodAppStore.previewStore()
        }
        let service = LiveDiscoverService(
            httpClient: ResilientHTTPClient(transport: self),
            cacheFileURL: nil,
            apiBaseURLProvider: { baseURL },
            userIDProvider: { nil },
            authTokenProvider: { nil }
        )
        return ReaderPodAppStore(
            database: database, apiBaseURL: nil, overrideOnboardingCompleted: true, discoverService: service
        )
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let body: Data
        switch (request.httpMethod, url.path) {
        case ("GET", "/v1/discover/feed"): body = feed
        case ("POST", "/v1/discover/signals"): body = Data(#"{"accepted":true}"#.utf8)
        default: throw URLError(.unsupportedURL)
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            throw URLError(.badServerResponse)
        }
        return (body, response)
    }
}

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
        !store.hasCompletedOnboarding
    }

    private func dismissModals() {
        store.isPresentingProfileSheet = false
        store.isPresentingProPaywall = false
        store.growthCoordinator.cancelScheduledEvaluation()
        store.growthCoordinator.pendingPromoOffer = nil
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

            Button("Feeds") {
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

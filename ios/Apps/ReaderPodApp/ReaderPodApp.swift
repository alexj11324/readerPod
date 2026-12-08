import ReaderPodCore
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

    init() {
        LiveServicesManager.configureIfNeeded()
        _store = State(
            initialValue: ReaderPodAppStore(
                apiBaseURL: LiveServicesManager.apiBaseURL,
                authTokenProvider: ClerkAuthTokenProvider()
            )
        )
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
            AdaptiveRootView(store: store)
                .preferredColorScheme(preferredAppColorScheme)
                .onAppear {
                    #if canImport(UIKit)
                    UIApplication.shared.isIdleTimerDisabled = keepScreenAwake
                    #endif
                    store.ingestSharedPendingImports()
                }
                .onChange(of: keepScreenAwake) { _, newValue in
                    #if canImport(UIKit)
                    UIApplication.shared.isIdleTimerDisabled = newValue
                    #endif
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        store.ingestSharedPendingImports()
                        Task {
                            _ = await store.flushPendingImports()
                            await store.healIncompleteQueueItems()
                        }
                    }
                }
                .task {
                    // Self-heal any legacy placeholder or numeric-ID (e.g. Id1674008350) items automatically
                    await store.healIncompleteQueueItems()
                    // Reinstall RevenueCat repair: if StoreKit 2 holds an active entitlement but RevenueCat
                    // created a fresh anonymous ID on reinstall, silently syncPurchases() without showing a login prompt.
                    let activePro = await LiveServicesManager.refreshProEntitlementWithReinstallRepair()
                    if activePro {
                        store.isProEntitled = true
                    }
                    await LiveServicesManager.observeProEntitlementUpdates { isPro in
                        store.isProEntitled = isPro
                    }
                }
                .onOpenURL { url in
                    guard url.scheme == "readerpod", url.host == "save",
                          let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                          let targetURL = components.queryItems?.first(where: { $0.name == "url" })?.value,
                          !targetURL.isEmpty else {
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

                    if let idempotencyKey = components.queryItems?.first(where: { $0.name == "idempotencyKey" })?.value,
                       !idempotencyKey.isEmpty,
                       let sharedDB = try? ReaderPodDatabase.appGroup(identifier: ReaderPodAppStore.appGroupIdentifier) {
                        try? sharedDB.deletePendingImport(idempotencyKey: idempotencyKey)
                    }

                    store.isPresentingProfileSheet = false
                    store.isPresentingProPaywall = false
                    store.isPresentingSubscriptions = false
                    store.isPresentingSaveLinkSheet = false
                    store.selectedPrimaryTab = .queue
                    store.selectedSidebarDestination = .primary(.queue)
                    if let (saved, _) = store.saveURL(
                        targetURL,
                        tags: tags,
                        note: note,
                        savedVia: .shareExtension,
                        silentDuplicateBanner: true
                    ) {
                        if isFavorite && !saved.isFavorite {
                            store.toggleFavorite(saved.id)
                        }
                        if isArchived {
                            store.bulkArchive([saved.id])
                        }
                        if store.hasCompletedOnboarding && store.isAuthenticated {
                            store.selectedArticleID = saved.id
                        } else {
                            store.bannerMessage = "Saved to your Queue — finish signing in to read."
                        }
                    }
                }
                .sheet(isPresented: $store.isPresentingSaveLinkSheet) {
                    SaveLinkSheet(store: store)
                }
                .sheet(isPresented: $store.isPresentingProPaywall) {
                    ProPaywallView(
                        isProEntitled: store.isProEntitled,
                        onActivatePro: {
                            store.isProEntitled = true
                            store.isPresentingProPaywall = false
                        },
                        onDismiss: {
                            store.isPresentingProPaywall = false
                        }
                    )
                }
                .sheet(isPresented: $store.isPresentingSubscriptions) {
                    NavigationStack {
                        SubscriptionsView(store: store)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Done") {
                                        store.isPresentingSubscriptions = false
                                    }
                                }
                            }
                    }
                }
                .sheet(isPresented: $store.isPresentingProfileSheet) {
                    ProfileSheetView(store: store)
                }
                .fullScreenCover(
                    isPresented: $store.isPresentingOnboardingReplay,
                    onDismiss: {
                        if shouldPresentProPaywallAfterOnboardingDismiss {
                            shouldPresentProPaywallAfterOnboardingDismiss = false
                            store.isPresentingProPaywall = true
                        }
                    }
                ) {
                    OnboardingView(
                        onContinue: {
                            store.completeOnboarding()
                        },
                        onExplorePro: {
                            shouldPresentProPaywallAfterOnboardingDismiss = true
                            store.isPresentingOnboardingReplay = false
                        },
                        onImportEntries: { entries in
                            _ = store.importParsedEntries(entries)
                        },
                        onDismiss: {
                            store.isPresentingOnboardingReplay = false
                        }
                    )
                }
        }
        .commands {
            ReaderPodCommands(store: store)
        }
    }
}

private struct AdaptiveRootView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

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
        #if DEBUG
        .onAppear {
            DebugNavigationBridge.shared.onRouteChange = { target in
                if target != "reader_audio" {
                    store.audioPlayer.stop()
                }
                store.isPresentingProfileSheet = false
                store.isPresentingProPaywall = false
                store.isPresentingSubscriptions = false
                store.isPresentingSaveLinkSheet = false
                debugRoute = (target == "live" || target == "reset") ? nil : target
            }
            DebugNavigationBridge.shared.startListeningIfNeeded()
        }
        .onOpenURL { url in
            guard url.scheme == "readerpod" else { return }
            let pathComponents = url.pathComponents.filter { $0 != "/" }
            // Supports readerpod://debug/screen/<name> or readerpod://screen/<name>
            if url.host == "debug", pathComponents.count >= 2, pathComponents[0] == "screen" {
                let target = pathComponents[1]
                store.isPresentingProfileSheet = false
                store.isPresentingProPaywall = false
                store.isPresentingSubscriptions = false
                store.isPresentingSaveLinkSheet = false
                debugRoute = (target == "live" || target == "reset") ? nil : target
            } else if url.host == "screen", let target = pathComponents.first {
                store.isPresentingProfileSheet = false
                store.isPresentingProPaywall = false
                store.isPresentingSubscriptions = false
                store.isPresentingSaveLinkSheet = false
                debugRoute = (target == "live" || target == "reset") ? nil : target
            }
        }
        #endif
    }

    @ViewBuilder
    private var standardRootView: some View {
        if !store.hasCompletedOnboarding || !store.isAuthenticated {
            OnboardingView(
                onContinue: {
                    store.completeOnboarding()
                },
                onExplorePro: {
                    store.isPresentingProPaywall = true
                },
                onImportEntries: { entries in
                    _ = store.importParsedEntries(entries)
                }
            )
        } else if horizontalSizeClass == .regular {
            iPadRootSplitView(store: store)
        } else {
            MainTabView(store: store)
        }
    }

    #if DEBUG
    @ViewBuilder
    private func debugAcceptanceView(for screen: String) -> some View {
        let firstItem = store.items.first(where: { $0.state == .queue && !$0.isTranscriptItem }) ?? store.items.first
        switch screen {
        case "onboarding":
            OnboardingView(
                onContinue: { store.completeOnboarding() },
                onExplorePro: { store.isPresentingProPaywall = true },
                onImportEntries: { entries in _ = store.importParsedEntries(entries) }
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
                store.hasCompletedOnboarding = true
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
                    if let firstItem {
                        store.selectedArticleID = firstItem.id
                    }
                }
            }
        case "reader_original":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original)
                }
            }
        case "reader_bilingual":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .bilingual)
                }
            }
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
            }
        case "reader_appearance":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original, initialShowAppearance: true)
                }
            }
        case "reader_coreader":
            if let firstItem {
                NavigationStack {
                    ArticleReaderView(item: firstItem, store: store, initialLanguageMode: .original, initialShowCoReader: true)
                }
            }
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
        case "language_audio":
            NavigationStack {
                LanguageAudioSettingsView(store: store)
            }
        case "app_appearance":
            NavigationStack {
                AppAppearanceSettingsView(store: store)
            }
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
        case "save_link":
            SaveLinkSheet(store: store)
        case "transcript":
            if let transcriptItem = store.items.first(where: { $0.isTranscriptItem }) ?? firstItem {
                NavigationStack {
                    TranscriptReaderView(item: transcriptItem, store: store)
                }
            }
        default:
            standardRootView
        }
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
        !store.hasCompletedOnboarding || !store.isAuthenticated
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
                store.selectedPrimaryTab = .discover
                store.selectedSidebarDestination = .primary(.discover)
            }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(commandsDisabled)

            Button("Inbox") {
                store.selectedPrimaryTab = .inbox
                store.selectedSidebarDestination = .primary(.inbox)
            }
            .keyboardShortcut("2", modifiers: .command)
            .disabled(commandsDisabled)

            Button("Queue") {
                store.selectedPrimaryTab = .queue
                store.selectedSidebarDestination = .primary(.queue)
            }
            .keyboardShortcut("3", modifiers: .command)
            .disabled(commandsDisabled)

            Button("Search") {
                store.selectedPrimaryTab = .search
                store.selectedSidebarDestination = .primary(.search)
            }
            .keyboardShortcut("4", modifiers: .command)
            .disabled(commandsDisabled)

            Divider()

            Button("Find in Library") {
                store.selectedPrimaryTab = .search
                store.selectedSidebarDestination = .primary(.search)
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(commandsDisabled)
        }
    }
}

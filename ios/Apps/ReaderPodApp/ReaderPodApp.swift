import ReaderPodCore
import SwiftUI

@main
struct ReaderPodApp: App {
    @State private var store: ReaderPodAppStore

    init() {
        LiveServicesManager.configureIfNeeded()
        _store = State(
            initialValue: ReaderPodAppStore(
                apiBaseURL: LiveServicesManager.apiBaseURL,
                authTokenProvider: ClerkAuthTokenProvider()
            )
        )
    }

    var body: some Scene {
        WindowGroup {
            AdaptiveRootView(store: store)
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
                .fullScreenCover(isPresented: $store.isPresentingOnboardingReplay) {
                    OnboardingView(
                        onContinue: {
                            store.completeOnboarding()
                        },
                        onExplorePro: {
                            store.isPresentingOnboardingReplay = false
                            store.isPresentingProPaywall = true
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
    private var acceptanceScreen: String? {
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--acceptance-screen"), idx + 1 < args.count {
            return args[idx + 1]
        }
        return nil
    }
    #endif

    var body: some View {
        Group {
            #if DEBUG
            if let screen = acceptanceScreen {
                debugAcceptanceView(for: screen)
            } else {
                standardRootView
            }
            #else
            standardRootView
            #endif
        }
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
            OnboardingView(onContinue: { store.completeOnboarding() }, onExplorePro: { store.isPresentingProPaywall = true })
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
        default:
            standardRootView
        }
    }
    #endif
}

private struct ReaderPodCommands: Commands {
    @Bindable var store: ReaderPodAppStore

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Save Link to Queue") {
                store.isPresentingSaveLinkSheet = true
            }
            .keyboardShortcut("n", modifiers: .command)
        }

        CommandMenu("Navigate") {
            Button("Discover") {
                store.selectedPrimaryTab = .discover
                store.selectedSidebarDestination = .primary(.discover)
            }
            .keyboardShortcut("1", modifiers: .command)

            Button("Inbox") {
                store.selectedPrimaryTab = .inbox
                store.selectedSidebarDestination = .primary(.inbox)
            }
            .keyboardShortcut("2", modifiers: .command)

            Button("Queue") {
                store.selectedPrimaryTab = .queue
                store.selectedSidebarDestination = .primary(.queue)
            }
            .keyboardShortcut("3", modifiers: .command)

            Button("Search") {
                store.selectedPrimaryTab = .search
                store.selectedSidebarDestination = .primary(.search)
            }
            .keyboardShortcut("4", modifiers: .command)

            Divider()

            Button("Find in Library") {
                store.selectedPrimaryTab = .search
                store.selectedSidebarDestination = .primary(.search)
            }
            .keyboardShortcut("f", modifiers: .command)
        }
    }
}

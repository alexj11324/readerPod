import ReaderPodCore
import SwiftUI

@main
struct ReaderPodApp: App {
    @State private var store = ReaderPodAppStore()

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

    var body: some View {
        Group {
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
    }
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

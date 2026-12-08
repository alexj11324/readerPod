import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Root iPhone navigation shell decoupling state (`TabView` + per-tab `NavigationStack`)
/// from the visual presentation layer (`BorderlessTabBar` anchored via `safeAreaInset`).
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var isPresentingRootAudioSheet: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
        #if canImport(UIKit)
        // Completely remove the native UITabBar shell so iOS 27's floating Liquid Glass rim never peeks out.
        UITabBar.appearance().isHidden = true
        #endif
    }

    public var body: some View {
        tabViewContent
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if store.activeReaderDepth == 0 {
                    VStack(spacing: 8) {
                        if store.audioPlayer.hasActiveSession {
                            AudioMiniPlayerView(controller: store.audioPlayer) {
                                isPresentingRootAudioSheet = true
                            }
                            .padding(.horizontal, 14)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        BorderlessTabBar(selection: $store.selectedPrimaryTab)
                    }
                    .background(
                        ReaderPodPalette.surfaceBackground(for: colorScheme)
                            .ignoresSafeArea(edges: .bottom)
                    )
                    .overlay(alignment: .top) {
                        let bg = ReaderPodPalette.surfaceBackground(for: colorScheme)
                        LinearGradient(
                            stops: [
                                .init(color: bg.opacity(0), location: 0.0),
                                .init(color: bg.opacity(0.55), location: 0.55),
                                .init(color: bg, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 28)
                        .offset(y: -28)
                        .allowsHitTesting(false)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.25), value: store.activeReaderDepth == 0)
            .sheet(isPresented: $isPresentingRootAudioSheet) {
                FullAudioPlayerSheet(
                    controller: store.audioPlayer,
                    onSelectLocator: { locatorID in
                        isPresentingRootAudioSheet = false
                        store.pendingJumpLocatorID = locatorID
                        if let activeID = store.audioPlayer.activeItem?.id {
                            store.selectedPrimaryTab = .queue
                            store.selectedArticleID = activeID
                        }
                    }
                )
            }
    }

    private var tabViewContent: some View {
        TabView(selection: $store.selectedPrimaryTab) {
            Tab(PrimaryDestination.discover.title, systemImage: "safari", value: PrimaryDestination.discover) {
                NavigationStack {
                    DiscoverView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }

            Tab(PrimaryDestination.inbox.title, systemImage: "tray", value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }

            Tab(PrimaryDestination.queue.title, systemImage: "list.bullet", value: PrimaryDestination.queue) {
                NavigationStack {
                    QueueListView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                        .navigationDestination(item: $store.selectedArticleID) { articleID in
                            if let item = store.item(for: articleID) {
                                ArticleReaderView(item: item, store: store)
                            }
                        }
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }

            Tab(PrimaryDestination.search.title, systemImage: "magnifyingglass", value: PrimaryDestination.search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        .tint(.primary)
    }
}

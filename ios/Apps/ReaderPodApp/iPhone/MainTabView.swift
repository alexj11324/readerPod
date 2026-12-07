import ReaderPodCore
import SwiftUI

/// Strict 4-entrypoint native iPhone navigation using Apple's native Liquid Glass TabView:
/// 3 primary tabs (Discover, Inbox, Queue) + detached circular Search tab via `role: .search`.
/// Automatically hides on pushed detail views (such as ArticleReaderView) via `.toolbar(.hidden, for: .tabBar)`.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var isPresentingRootAudioSheet: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        Group {
            if #available(iOS 26.0, *) {
                if store.audioPlayer.hasActiveSession {
                    tabViewContent
                        .tabBarMinimizeBehavior(.onScrollDown)
                        .tabViewBottomAccessory {
                            AudioMiniPlayerView(controller: store.audioPlayer) {
                                isPresentingRootAudioSheet = true
                            }
                        }
                } else {
                    tabViewContent
                        .tabBarMinimizeBehavior(.onScrollDown)
                }
            } else {
                ZStack(alignment: .bottom) {
                    tabViewContent

                    if store.audioPlayer.hasActiveSession {
                        AudioMiniPlayerView(controller: store.audioPlayer) {
                            isPresentingRootAudioSheet = true
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 58)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            }
        }
        .sheet(isPresented: $isPresentingRootAudioSheet) {
            FullAudioPlayerSheet(
                controller: store.audioPlayer,
                onSelectLocator: { locatorID in
                    isPresentingRootAudioSheet = false
                    store.pendingJumpLocatorID = locatorID
                    if let activeID = store.audioPlayer.activeItem?.id {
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
                }
            }

            Tab(PrimaryDestination.inbox.title, systemImage: "tray", value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                }
            }

            Tab(PrimaryDestination.queue.title, systemImage: "square.3.layers.3d.top.filled", value: PrimaryDestination.queue) {
                NavigationStack {
                    QueueListView(store: store)
                }
            }

            Tab(PrimaryDestination.search.title, systemImage: "magnifyingglass", value: PrimaryDestination.search, role: .search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                }
            }
        }
        .tint(.primary)
    }
}

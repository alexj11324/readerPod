import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// 100% Native iOS 26/27 `TabView` with authentic Liquid Glass optical refraction lens & native scrubbing:
/// - Uses Apple's real native `TabView` / `UITabBar` (never a custom SwiftUI bar or fake DragGesture).
/// - Icon-only tabs (`safari`, `tray`, `list.bullet`, `magnifyingglass`) with empty visible titles and full VoiceOver accessibility labels.
/// - Transparent `UITabBarAppearance` so the outer bar background stays clean and minimal while preserving native Liquid Glass lens interaction.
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
            Tab(value: PrimaryDestination.discover) {
                NavigationStack {
                    DiscoverView(store: store)
                }
            } label: {
                Image(systemName: "safari")
                    .accessibilityLabel(PrimaryDestination.discover.title)
            }

            Tab(value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                }
            } label: {
                Image(systemName: "tray")
                    .accessibilityLabel(PrimaryDestination.inbox.title)
            }

            Tab(value: PrimaryDestination.queue) {
                NavigationStack {
                    QueueListView(store: store)
                }
            } label: {
                Image(systemName: "list.bullet")
                    .accessibilityLabel(PrimaryDestination.queue.title)
            }

            Tab(value: PrimaryDestination.search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .accessibilityLabel(PrimaryDestination.search.title)
            }
        }
        .tint(.primary)
    }
}

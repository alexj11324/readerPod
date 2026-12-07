import ReaderPodCore
import SwiftUI

/// Strict 4-entrypoint native iPhone navigation: Discover, Inbox, Queue, and native iOS 26 standalone Search.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        TabView(selection: $store.selectedPrimaryTab) {
            Tab(
                PrimaryDestination.discover.title,
                systemImage: PrimaryDestination.discover.systemImage,
                value: PrimaryDestination.discover
            ) {
                NavigationStack {
                    DiscoverView(store: store)
                }
            }

            Tab(
                PrimaryDestination.inbox.title,
                systemImage: PrimaryDestination.inbox.systemImage,
                value: PrimaryDestination.inbox
            ) {
                NavigationStack {
                    InboxListView(store: store)
                }
            }

            Tab(
                PrimaryDestination.queue.title,
                systemImage: "square.3.layers.3d.top.filled",
                value: PrimaryDestination.queue
            ) {
                NavigationStack {
                    QueueListView(store: store)
                }
            }

            Tab(value: PrimaryDestination.search, role: .search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                }
            }
        }
        .tint(.primary)
    }
}

#Preview {
    MainTabView(store: ReaderPodAppStore.previewStore())
}

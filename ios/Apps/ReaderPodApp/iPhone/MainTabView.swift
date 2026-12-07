import ReaderPodCore
import SwiftUI

/// Strict 4-entrypoint native iPhone navigation: Discover, Inbox, Queue, Search.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        TabView(selection: $store.selectedPrimaryTab) {
            NavigationStack {
                DiscoverPlaceholderView(store: store)
            }
            .tabItem {
                Label(PrimaryDestination.discover.title, systemImage: PrimaryDestination.discover.systemImage)
            }
            .tag(PrimaryDestination.discover)

            NavigationStack {
                InboxListView(store: store)
            }
            .tabItem {
                Label(PrimaryDestination.inbox.title, systemImage: PrimaryDestination.inbox.systemImage)
            }
            .tag(PrimaryDestination.inbox)

            NavigationStack {
                QueueListView(store: store)
            }
            .tabItem {
                Label(PrimaryDestination.queue.title, systemImage: PrimaryDestination.queue.systemImage)
            }
            .tag(PrimaryDestination.queue)

            NavigationStack {
                LibrarySearchView(store: store)
            }
            .tabItem {
                Label(PrimaryDestination.search.title, systemImage: PrimaryDestination.search.systemImage)
            }
            .tag(PrimaryDestination.search)
        }
    }
}

#Preview {
    MainTabView(store: ReaderPodAppStore())
}

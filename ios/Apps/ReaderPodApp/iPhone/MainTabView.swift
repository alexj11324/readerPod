import ReaderPodCore
import SwiftUI

/// Ultra-clean ChatGPT-style borderless icon-only iPhone tab bar:
/// - No outer frosted capsule shell; no text labels underneath.
/// - Compact 19pt icons (`safari`, `tray`, `list.bullet`, `magnifyingglass`) with >=44x44pt hit targets.
/// - Only the active tab carries a subtle Liquid Glass pill that morphs smoothly via `matchedGeometryEffect`.
/// - Automatically hides whenever `ArticleReaderView` is pushed (`store.activeReaderDepth > 0`).
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var isPresentingRootAudioSheet: Bool = false
    @Namespace private var activeTabPillNamespace
    @Environment(\.colorScheme) private var colorScheme

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private struct TabItemSpec: Identifiable {
        let destination: PrimaryDestination
        let icon: String
        let selectedIcon: String
        var id: PrimaryDestination { destination }
    }

    private static let tabs: [TabItemSpec] = [
        TabItemSpec(destination: .discover, icon: "safari", selectedIcon: "safari.fill"),
        TabItemSpec(destination: .inbox, icon: "tray", selectedIcon: "tray.fill"),
        TabItemSpec(destination: .queue, icon: "list.bullet", selectedIcon: "list.bullet"),
        TabItemSpec(destination: .search, icon: "magnifyingglass", selectedIcon: "magnifyingglass")
    ]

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

                        minimalIconTabBar
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.30, dampingFraction: 0.82), value: store.activeReaderDepth == 0)
            .sensoryFeedback(.selection, trigger: store.selectedPrimaryTab)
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
                        .toolbar(.hidden, for: .tabBar)
                }
            }

            Tab(PrimaryDestination.inbox.title, systemImage: "tray", value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                        .toolbar(.hidden, for: .tabBar)
                }
            }

            Tab(PrimaryDestination.queue.title, systemImage: "list.bullet", value: PrimaryDestination.queue) {
                NavigationStack {
                    QueueListView(store: store)
                        .toolbar(.hidden, for: .tabBar)
                }
            }

            Tab(PrimaryDestination.search.title, systemImage: "magnifyingglass", value: PrimaryDestination.search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                        .toolbar(.hidden, for: .tabBar)
                }
            }
        }
        .tint(.primary)
    }

    private var minimalIconTabBar: some View {
        HStack(spacing: 0) {
            ForEach(Self.tabs) { tab in
                let isSelected = store.selectedPrimaryTab == tab.destination
                Button {
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                        store.selectedPrimaryTab = tab.destination
                    }
                } label: {
                    ZStack {
                        if isSelected {
                            Capsule()
                                .fill(
                                    colorScheme == .dark
                                        ? Color.white.opacity(0.14)
                                        : Color.black.opacity(0.08)
                                )
                                .frame(width: 58, height: 36)
                                .readerPodGlassCapsule(prominent: false)
                                .matchedGeometryEffect(id: "activeTabPill", in: activeTabPillNamespace)
                        }

                        Image(systemName: isSelected ? tab.selectedIcon : tab.icon)
                            .font(.system(size: 19, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .symbolRenderingMode(.monochrome)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minWidth: 44, minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.destination.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 4)
        .background(
            LinearGradient(
                colors: [
                    Color(uiColor: .systemBackground).opacity(0),
                    Color(uiColor: .systemBackground).opacity(0.88),
                    Color(uiColor: .systemBackground).opacity(0.98)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea(edges: .bottom)
        )
    }
}

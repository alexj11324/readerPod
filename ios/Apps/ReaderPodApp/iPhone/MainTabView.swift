import ReaderPodCore
import SwiftUI

/// Ultra-clean ChatGPT-style borderless icon-only iPhone tab bar with interactive Liquid Glass drag-scrubbing:
/// - No outer frosted capsule shell; no text labels underneath.
/// - Compact 19pt icons (`safari`, `tray`, `list.bullet`, `magnifyingglass`) with >=44x44pt hit targets.
/// - Supports BOTH instant tap AND smooth left-right finger dragging (scrubbing) across tabs with live glass lens tracking + haptics.
/// - Automatically hides whenever `ArticleReaderView` is pushed (`store.activeReaderDepth > 0`).
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var isPresentingRootAudioSheet: Bool = false
    @State private var tabBarWidth: CGFloat = 0
    @State private var isScrubbing: Bool = false
    @State private var scrubX: CGFloat? = nil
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

    private var selectedIndex: Int {
        Self.tabs.firstIndex(where: { $0.destination == store.selectedPrimaryTab }) ?? 2
    }

    private func pillCenterX(totalWidth: CGFloat) -> CGFloat {
        let count = CGFloat(Self.tabs.count)
        guard totalWidth > 0, count > 0 else { return 0 }
        let slotWidth = totalWidth / count
        if let scrubX {
            let minX = slotWidth * 0.5
            let maxX = totalWidth - slotWidth * 0.5
            return min(max(scrubX, minX), maxX)
        }
        return slotWidth * (CGFloat(selectedIndex) + 0.5)
    }

    private func tabIndex(for x: CGFloat, totalWidth: CGFloat) -> Int {
        guard totalWidth > 0 else { return selectedIndex }
        let slotWidth = totalWidth / CGFloat(Self.tabs.count)
        let raw = Int(floor(x / slotWidth))
        return min(max(raw, 0), Self.tabs.count - 1)
    }

    private var minimalIconTabBar: some View {
        ZStack(alignment: .leading) {
            // Interactive Liquid Glass active pill that glides continuously under your finger
            if tabBarWidth > 0 {
                Capsule()
                    .fill(
                        colorScheme == .dark
                            ? Color.white.opacity(isScrubbing ? 0.20 : 0.14)
                            : Color.black.opacity(isScrubbing ? 0.12 : 0.08)
                    )
                    .frame(width: isScrubbing ? 64 : 58, height: isScrubbing ? 40 : 36)
                    .readerPodGlassCapsule(prominent: false)
                    .offset(x: pillCenterX(totalWidth: tabBarWidth) - (isScrubbing ? 32 : 29))
                    .allowsHitTesting(false)
            }

            HStack(spacing: 0) {
                ForEach(Self.tabs) { tab in
                    let isSelected = store.selectedPrimaryTab == tab.destination
                    Image(systemName: isSelected ? tab.selectedIcon : tab.icon)
                        .font(.system(size: 19, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .symbolRenderingMode(.monochrome)
                        .scaleEffect(isSelected && isScrubbing ? 1.08 : 1.0)
                        .frame(maxWidth: .infinity)
                        .frame(minWidth: 44, minHeight: 46)
                        .contentShape(Rectangle())
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(tab.destination.title)
                        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
                }
            }
        }
        .frame(height: 46)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            tabBarWidth = newWidth
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard tabBarWidth > 0 else { return }
                    let distance = abs(value.translation.width)
                    let idx = tabIndex(for: value.location.x, totalWidth: tabBarWidth)
                    let targetTab = Self.tabs[idx].destination

                    if distance > 4 {
                        withAnimation(.interactiveSpring(response: 0.18, dampingFraction: 0.82)) {
                            isScrubbing = true
                            scrubX = value.location.x
                        }
                    }
                    if store.selectedPrimaryTab != targetTab {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.80)) {
                            store.selectedPrimaryTab = targetTab
                        }
                    }
                }
                .onEnded { value in
                    guard tabBarWidth > 0 else { return }
                    let idx = tabIndex(for: value.location.x, totalWidth: tabBarWidth)
                    let targetTab = Self.tabs[idx].destination
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                        store.selectedPrimaryTab = targetTab
                        isScrubbing = false
                        scrubX = nil
                    }
                }
        )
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

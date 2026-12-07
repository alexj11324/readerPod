import ReaderPodCore
import SwiftUI

/// Strict 4-entrypoint native iPhone navigation matching Figma 00 · Overview & 02A:
/// 3-tab floating glass pill (Discover, Inbox, Queue) on the left + detached circular Search glass button on the right.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.colorScheme) private var colorScheme

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            NavigationStack {
                DiscoverView(store: store)
            }
            .opacity(store.selectedPrimaryTab == .discover ? 1 : 0)
            .allowsHitTesting(store.selectedPrimaryTab == .discover)
            .accessibilityHidden(store.selectedPrimaryTab != .discover)

            NavigationStack {
                InboxListView(store: store)
            }
            .opacity(store.selectedPrimaryTab == .inbox ? 1 : 0)
            .allowsHitTesting(store.selectedPrimaryTab == .inbox)
            .accessibilityHidden(store.selectedPrimaryTab != .inbox)

            NavigationStack {
                QueueListView(store: store)
            }
            .opacity(store.selectedPrimaryTab == .queue ? 1 : 0)
            .allowsHitTesting(store.selectedPrimaryTab == .queue)
            .accessibilityHidden(store.selectedPrimaryTab != .queue)

            NavigationStack {
                LibrarySearchView(store: store)
            }
            .opacity(store.selectedPrimaryTab == .search ? 1 : 0)
            .allowsHitTesting(store.selectedPrimaryTab == .search)
            .accessibilityHidden(store.selectedPrimaryTab != .search)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if store.selectedPrimaryTab != .search {
                floatingTabBar
                    .padding(.horizontal, 18)
                    .padding(.top, 8)
                    .padding(.bottom, 6)
            }
        }
        .tint(.primary)
    }

    private var floatingTabBar: some View {
        HStack(spacing: 12) {
            // 3-tab glass capsule: Discover, Inbox, Queue
            HStack(spacing: 4) {
                tabPillButton(
                    destination: .discover,
                    title: PrimaryDestination.discover.title,
                    systemImage: store.selectedPrimaryTab == .discover ? "safari.fill" : "safari"
                )

                tabPillButton(
                    destination: .inbox,
                    title: PrimaryDestination.inbox.title,
                    systemImage: store.selectedPrimaryTab == .inbox ? "tray.fill" : "tray"
                )

                tabPillButton(
                    destination: .queue,
                    title: PrimaryDestination.queue.title,
                    systemImage: "square.3.layers.3d.top.filled"
                )
            }
            .padding(5)
            .frame(height: 62)
            .frame(maxWidth: .infinity)
            .background(glassFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(glassBorder, lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.09), radius: 14, y: 5)

            // Detached circular Search glass button
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    store.selectedPrimaryTab = .search
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 20, weight: store.selectedPrimaryTab == .search ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .frame(width: 62, height: 62)
                    .background(
                        Circle()
                            .fill(store.selectedPrimaryTab == .search ? activeSegmentFill : Color.clear)
                    )
                    .background(glassFill, in: Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(glassBorder, lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.09), radius: 14, y: 5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
            .accessibilityAddTraits(store.selectedPrimaryTab == .search ? [.isSelected] : [])
        }
    }

    private func tabPillButton(
        destination: PrimaryDestination,
        title: String,
        systemImage: String
    ) -> some View {
        let isSelected = store.selectedPrimaryTab == destination
        return Button {
            withAnimation(.snappy(duration: 0.2)) {
                store.selectedPrimaryTab = destination
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: isSelected ? .semibold : .medium))
                Text(title)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
            }
            .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.65))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                Capsule()
                    .fill(isSelected ? activeSegmentFill : Color.clear)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var glassFill: AnyShapeStyle {
        colorScheme == .dark
            ? AnyShapeStyle(Color(red: 0.14, green: 0.14, blue: 0.16).opacity(0.92))
            : AnyShapeStyle(Color.white.opacity(0.94))
    }

    private var activeSegmentFill: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.14)
            : Color(red: 0.90, green: 0.91, blue: 0.94)
    }

    private var glassBorder: Color {
        colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.06)
    }
}

#Preview {
    MainTabView(store: ReaderPodAppStore.previewStore())
}

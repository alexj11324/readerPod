import ReaderPodCore
import SwiftUI

/// ReaderPod Design System — Borderless Tab Bar with Pill Selection Indicator.
/// Decouples navigation state (managed by SwiftUI `TabView` + per-tab `NavigationStack`)
/// from the visual presentation layer:
/// - Transparent outer container: no background box, no border, no shadow, no outer Liquid Glass.
/// - Only the active tab renders a `64×40pt` capsule pill (`#1C1C1C` in dark mode) animated via `matchedGeometryEffect`.
/// - Equal-width slots (`>= 44×44pt`, `52pt` height) with `21pt` icons (`#F8F8F8` active, `#838383` inactive) and Reduce Motion support.
public struct BorderlessTabBar: View {
    @Binding var selection: PrimaryDestination
    @Namespace private var indicator
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct TabSpec: Identifiable {
        let destination: PrimaryDestination
        let icon: String
        let selectedIcon: String
        var id: PrimaryDestination { destination }
    }

    private static let tabs: [TabSpec] = [
        TabSpec(destination: .discover, icon: "safari", selectedIcon: "safari.fill"),
        TabSpec(destination: .inbox, icon: "tray", selectedIcon: "tray.fill"),
        TabSpec(destination: .queue, icon: "list.bullet", selectedIcon: "list.bullet"),
        TabSpec(destination: .search, icon: "magnifyingglass", selectedIcon: "magnifyingglass")
    ]

    public init(selection: Binding<PrimaryDestination>) {
        self._selection = selection
    }

    private var selectedPillFill: Color {
        colorScheme == .dark
            ? Color(red: 28.0 / 255.0, green: 28.0 / 255.0, blue: 28.0 / 255.0)
            : Color.black.opacity(0.08)
    }

    private var selectedIconColor: Color {
        colorScheme == .dark
            ? Color(red: 248.0 / 255.0, green: 248.0 / 255.0, blue: 248.0 / 255.0)
            : Color.primary
    }

    private var unselectedIconColor: Color {
        colorScheme == .dark
            ? Color(red: 131.0 / 255.0, green: 131.0 / 255.0, blue: 131.0 / 255.0)
            : Color.secondary
    }

    public var body: some View {
        HStack(spacing: 0) {
            ForEach(Self.tabs) { tab in
                tabButton(for: tab)
            }
        }
        .frame(maxWidth: 344)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .sensoryFeedback(.selection, trigger: selection)
    }

    @ViewBuilder
    private func tabButton(for tab: TabSpec) -> some View {
        let isSelected = selection == tab.destination
        Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                selection = tab.destination
            }
        } label: {
            tabIcon(for: tab, isSelected: isSelected)
                .frame(maxWidth: .infinity)
                .frame(minWidth: 44, minHeight: 44)
                .frame(height: 52)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.destination.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    @ViewBuilder
    private func tabIcon(for tab: TabSpec, isSelected: Bool) -> some View {
        ZStack {
            if isSelected {
                Capsule()
                    .fill(selectedPillFill)
                    .frame(width: 64, height: 40)
                    .matchedGeometryEffect(id: "selection", in: indicator)
            }

            Image(systemName: isSelected ? tab.selectedIcon : tab.icon)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(isSelected ? selectedIconColor : unselectedIconColor)
                .symbolRenderingMode(.monochrome)
        }
    }
}

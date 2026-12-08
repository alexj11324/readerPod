import ReaderPodCore
import SwiftUI

/// ReaderPod Design System — Borderless Interactive Liquid Glass Tab Bar.
/// Decouples navigation state (managed by SwiftUI `TabView` + per-tab `NavigationStack`)
/// from the visual presentation layer:
/// - Transparent outer container: no background box, no border, no shadow, no outer Liquid Glass track.
/// - Floating interactive Liquid Glass selection pill (`64×40pt` at rest, expanding to a `78×48pt`
///   refractive `.clear.interactive()` Liquid Glass lens while dragging).
/// - Continuous horizontal drag-to-scrub gesture + instant tap switching + haptic selection feedback.
public struct BorderlessTabBar: View {
    @Binding var selection: PrimaryDestination
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var barWidth: CGFloat = 344
    @State private var dragCenterX: CGFloat?
    @State private var isDragging: Bool = false
    @State private var isTapGliding: Bool = false
    @State private var tapGlideTask: Task<Void, Never>?

    private var isGlassLensActive: Bool {
        isDragging || isTapGliding
    }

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

    private var selectedIndex: Int {
        Self.tabs.firstIndex(where: { $0.destination == selection }) ?? 0
    }

    private var slotWidth: CGFloat {
        max(barWidth / CGFloat(Self.tabs.count), 44)
    }

    private var restingCenterX: CGFloat {
        slotWidth * (CGFloat(selectedIndex) + 0.5)
    }

    private var currentPillCenterX: CGFloat {
        dragCenterX ?? restingCenterX
    }

    private var restingPillTint: Color {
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
        ZStack(alignment: .leading) {
            // Resting flat matte pill behind the active icon
            if !isGlassLensActive {
                Color.clear
                    .frame(width: 64, height: 40)
                    .readerPodTabPillGlass(isDragging: false, restingTint: restingPillTint)
                    .offset(x: restingCenterX - 32)
                    .zIndex(0)
                    .allowsHitTesting(false)
            }

            HStack(spacing: 0) {
                ForEach(Array(Self.tabs.enumerated()), id: \.element.id) { index, tab in
                    tabSlot(for: tab, index: index)
                }
            }
            .zIndex(1)

            // Active moving refractive Liquid Glass lens above icons (fires on BOTH drag AND tap-to-switch glide!)
            if isGlassLensActive {
                Color.clear
                    .frame(width: 78, height: 48)
                    .readerPodTabPillGlass(isDragging: true, restingTint: .clear)
                    .offset(x: currentPillCenterX - 39)
                    .zIndex(2)
                    .allowsHitTesting(false)
                    .animation(reduceMotion || isDragging ? nil : .spring(response: 0.34, dampingFraction: 0.78), value: selectedIndex)
            }
        }
        .frame(maxWidth: 344)
        .frame(height: 52)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if newWidth > 0 {
                barWidth = newWidth
            }
        }
        .gesture(scrubGesture)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                let distance = hypot(value.translation.width, value.translation.height)
                if distance > 6 && !isDragging {
                    isDragging = true
                }
                if isDragging {
                    dragCenterX = rubberBandedCenterX(for: value.location.x)
                    let target = targetDestination(for: value.location.x)
                    if selection != target {
                        selection = target
                    }
                }
            }
            .onEnded { value in
                let target = targetDestination(for: value.location.x)
                let wasDragging = isDragging
                let didChangeTab = (selection != target)
                if wasDragging {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.80)) {
                        selection = target
                        isDragging = false
                        dragCenterX = nil
                    }
                } else if didChangeTab && !reduceMotion {
                    // Tap-to-switch: morph into refractive Liquid Glass lens while gliding to target tab,
                    // then settle cleanly back to flat matte pill on arrival.
                    tapGlideTask?.cancel()
                    isTapGliding = true
                    withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                        selection = target
                    }
                    tapGlideTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(360))
                        guard !Task.isCancelled else { return }
                        isTapGliding = false
                    }
                } else {
                    selection = target
                }
            }
    }

    private func rubberBandedCenterX(for rawX: CGFloat) -> CGFloat {
        let minCenter = slotWidth * 0.5
        let maxCenter = barWidth - slotWidth * 0.5
        if rawX < minCenter {
            return minCenter - (minCenter - rawX) * 0.22
        } else if rawX > maxCenter {
            return maxCenter + (rawX - maxCenter) * 0.22
        }
        return rawX
    }

    private func targetDestination(for x: CGFloat) -> PrimaryDestination {
        let clampedIndex = min(max(Int(floor(x / slotWidth)), 0), Self.tabs.count - 1)
        return Self.tabs[clampedIndex].destination
    }

    @ViewBuilder
    private func tabSlot(for tab: TabSpec, index: Int) -> some View {
        let isSelected = selection == tab.destination
        Image(systemName: isSelected ? tab.selectedIcon : tab.icon)
            .font(.system(size: 21, weight: .medium))
            .foregroundStyle(isSelected ? selectedIconColor : unselectedIconColor)
            .symbolRenderingMode(.monochrome)
            .scaleEffect(isDragging && isSelected ? 1.08 : 1.0)
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: isSelected)
            .frame(maxWidth: .infinity)
            .frame(minWidth: 44, minHeight: 44)
            .frame(height: 52)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(tab.destination.title)
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            .accessibilityAction {
                withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.80)) {
                    selection = tab.destination
                }
            }
    }
}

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
    @State private var pillCenterX: CGFloat = 0
    @State private var hasInitializedPosition: Bool = false
    @State private var hoveredDestination: PrimaryDestination? = nil
    @State private var isDragging: Bool = false
    @State private var isTapGliding: Bool = false
    @State private var tapGlideTask: Task<Void, Never>?

    private var isGlassLensActive: Bool {
        isDragging || isTapGliding
    }

    private var activeVisualDestination: PrimaryDestination {
        hoveredDestination ?? selection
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

    private func centerX(for destination: PrimaryDestination) -> CGFloat {
        let idx = Self.tabs.firstIndex(where: { $0.destination == destination }) ?? 0
        return slotWidth * (CGFloat(idx) + 0.5)
    }

    private var resolvedPillCenterX: CGFloat {
        hasInitializedPosition ? pillCenterX : centerX(for: selection)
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
            // Persistent flat matte pill behind the active icon (fades out cleanly while lens glides)
            Color.clear
                .frame(width: 64, height: 40)
                .readerPodTabPillGlass(isDragging: false, restingTint: restingPillTint)
                .offset(x: resolvedPillCenterX - 32)
                .opacity(isGlassLensActive ? 0 : 1)
                .zIndex(0)
                .allowsHitTesting(false)

            // Inactive icons live BELOW the moving glass lens (zIndex 1) so the lens
            // refracts adjacent icons horizontally as it sweeps over them.
            HStack(spacing: 0) {
                ForEach(Array(Self.tabs.enumerated()), id: \.element.id) { index, tab in
                    tabSlot(for: tab, index: index)
                        .opacity(activeVisualDestination == tab.destination ? 0 : 1)
                }
            }
            .zIndex(1)

            // Persistent clear refractive Liquid Glass lens (zIndex 2) with subtle prismatic rim.
            Color.clear
                .frame(width: 82, height: 50)
                .readerPodTabPillGlass(isDragging: true, restingTint: .clear)
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color(red: 0.45, green: 0.78, blue: 1.0).opacity(0.32),
                                    Color.white.opacity(0.22),
                                    Color(red: 1.0, green: 0.80, blue: 0.45).opacity(0.30)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            ),
                            lineWidth: 0.8
                        )
                )
                .scaleEffect(isGlassLensActive ? 1.0 : 0.82)
                .offset(x: resolvedPillCenterX - 41)
                .opacity(isGlassLensActive ? 1 : 0)
                .zIndex(2)
                .allowsHitTesting(false)

            // Active icon lives ABOVE the glass lens (zIndex 3) so the centered icon stays
            // 100% razor-sharp with ZERO top/bottom bevel distortion!
            HStack(spacing: 0) {
                ForEach(Array(Self.tabs.enumerated()), id: \.element.id) { index, tab in
                    tabSlot(for: tab, index: index)
                        .opacity(activeVisualDestination == tab.destination ? 1 : 0)
                }
            }
            .zIndex(3)
            .allowsHitTesting(false)
        }
        .frame(maxWidth: 344)
        .frame(height: 52)
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            guard newWidth > 0 else { return }
            barWidth = newWidth
            if !isDragging && !isTapGliding {
                pillCenterX = centerX(for: selection)
                hasInitializedPosition = true
            }
        }
        .onChange(of: selection) { _, newSelection in
            if !isDragging && !isTapGliding {
                withAnimation(reduceMotion ? nil : .spring(duration: 0.44, bounce: 0.14)) {
                    pillCenterX = centerX(for: newSelection)
                    hasInitializedPosition = true
                }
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
                    tapGlideTask?.cancel()
                    isTapGliding = false
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                        isDragging = true
                    }
                }
                if isDragging {
                    // Track finger at 120fps without triggering heavy TabView page swaps mid-drag
                    pillCenterX = rubberBandedCenterX(for: value.location.x)
                    hasInitializedPosition = true
                    hoveredDestination = targetDestination(for: value.location.x)
                }
            }
            .onEnded { value in
                let target = targetDestination(for: value.location.x)
                let targetX = centerX(for: target)
                let wasDragging = isDragging
                let didChangeTab = (selection != target)

                if wasDragging {
                    // Commit TabView page switch once on release (zero mid-drag jank)
                    hoveredDestination = nil
                    selection = target
                    withAnimation(reduceMotion ? nil : .spring(duration: 0.38, bounce: 0.14)) {
                        pillCenterX = targetX
                        isDragging = false
                    }
                } else if didChangeTab && !reduceMotion {
                    // Tap-to-switch: smoothly glide persistent Liquid Glass lens from current tab -> target tab,
                    // then settle cleanly back to flat matte pill on arrival.
                    tapGlideTask?.cancel()
                    if !hasInitializedPosition {
                        pillCenterX = centerX(for: selection)
                        hasInitializedPosition = true
                    }
                    withAnimation(.easeOut(duration: 0.10)) {
                        isTapGliding = true
                    }
                    selection = target
                    withAnimation(.spring(duration: 0.46, bounce: 0.15)) {
                        pillCenterX = targetX
                    }
                    tapGlideTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(420))
                        guard !Task.isCancelled else { return }
                        withAnimation(.easeOut(duration: 0.18)) {
                            isTapGliding = false
                        }
                    }
                } else {
                    selection = target
                    pillCenterX = targetX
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
        let isSelected = activeVisualDestination == tab.destination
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

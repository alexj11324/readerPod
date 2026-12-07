import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Native iOS 26/27 borderless Liquid Glass icon-only tab bar (ChatGPT-style):
/// - Uses a real native `UISegmentedControl` with transparent outer background (`setBackgroundImage(UIImage(), ...)`)
///   so there is ZERO outer capsule frame while keeping 100% native Apple Liquid Glass optical lens refraction & thumb scrubbing.
/// - Preserves each tab's `NavigationStack` state inside a hidden-bar `TabView` and hides automatically inside `ArticleReaderView`.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var isPresentingRootAudioSheet: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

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

                        #if canImport(UIKit)
                        NativeBorderlessGlassTabControl(selection: $store.selectedPrimaryTab)
                            .padding(.horizontal, 16)
                            .padding(.top, 4)
                            .padding(.bottom, 4)
                        #endif
                    }
                    .background(
                        LinearGradient(
                            colors: [
                                Color(uiColor: .systemBackground).opacity(0),
                                Color(uiColor: .systemBackground).opacity(0.86),
                                Color(uiColor: .systemBackground).opacity(0.98)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .ignoresSafeArea(edges: .bottom)
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.30, dampingFraction: 0.82), value: store.activeReaderDepth == 0)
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
}

#if canImport(UIKit)
private struct NativeBorderlessGlassTabControl: UIViewRepresentable {
    @Binding var selection: PrimaryDestination

    private static let destinations: [(destination: PrimaryDestination, symbol: String)] = [
        (.discover, "safari"),
        (.inbox, "tray"),
        (.queue, "list.bullet"),
        (.search, "magnifyingglass")
    ]

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    func makeUIView(context: Context) -> UISegmentedControl {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
        let images: [Any] = Self.destinations.map { item in
            let img = UIImage(systemName: item.symbol, withConfiguration: symbolConfig) ?? UIImage()
            img.accessibilityLabel = item.destination.title
            return img
        }
        let control = BorderlessGlassSegmentedControl(items: images)
        control.selectedSegmentIndex = index(for: selection)

        // Keep 100% native iOS 26/27 Liquid Glass selected thumb refraction while hiding only the outer track
        control.backgroundColor = .clear
        control.selectedSegmentTintColor = UIColor.label.withAlphaComponent(0.18)
        control.tintColor = .label

        control.addTarget(context.coordinator, action: #selector(Coordinator.valueChanged(_:)), for: .valueChanged)
        return control
    }

    func updateUIView(_ uiView: UISegmentedControl, context: Context) {
        let targetIndex = index(for: selection)
        if uiView.selectedSegmentIndex != targetIndex {
            uiView.selectedSegmentIndex = targetIndex
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 360, height: 46)
    }

    private func index(for destination: PrimaryDestination) -> Int {
        Self.destinations.firstIndex(where: { $0.destination == destination }) ?? 2
    }

    final class Coordinator: NSObject {
        @Binding var selection: PrimaryDestination

        init(selection: Binding<PrimaryDestination>) {
            _selection = selection
        }

        @objc func valueChanged(_ sender: UISegmentedControl) {
            let idx = sender.selectedSegmentIndex
            guard idx >= 0, idx < NativeBorderlessGlassTabControl.destinations.count else { return }
            let next = NativeBorderlessGlassTabControl.destinations[idx].destination
            if selection != next {
                selection = next
            }
        }
    }
}

private final class BorderlessGlassSegmentedControl: UISegmentedControl {
    override func layoutSubviews() {
        super.layoutSubviews()
        backgroundColor = .clear
        layer.backgroundColor = UIColor.clear.cgColor
        clearOuterTrack(in: self)
    }

    private func clearOuterTrack(in view: UIView) {
        for subview in view.subviews {
            let isFullWidth = abs(subview.frame.width - bounds.width) < 6 && abs(subview.frame.height - bounds.height) < 6
            if isFullWidth {
                if subview is UIVisualEffectView || subview is UIImageView {
                    subview.alpha = 0
                } else {
                    subview.backgroundColor = .clear
                    subview.layer.backgroundColor = UIColor.clear.cgColor
                    clearOuterTrack(in: subview)
                }
            }
        }
    }
}
#endif

import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Root iPhone navigation shell hosting 4 persistent per-tab `NavigationStack`s in a `ZStack`
/// (completely bypassing `UITabBar` / `_UITabBarPlatterView` so no native glass shell can ever appear)
/// with a ChatGPT-style progressive vertical blur/fade scrim under `BorderlessTabBar`.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.colorScheme) private var colorScheme

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        tabViewContent
            .safeAreaInset(edge: .top, spacing: 0) {
                if store.isOfflineMode {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi.slash")
                            .font(.caption.weight(.semibold))
                        Text("Offline — Reading cached library")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                    )
                    .padding(.top, 4)
                    .padding(.bottom, 2)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityElement(children: .combine)
                }
            }
            .animation(.smooth(duration: 0.25), value: store.isOfflineMode)
            .safeAreaPadding(
                .bottom,
                store.activeReaderDepth == 0
                    ? (store.audioPlayer.hasActiveSession ? 114 : 50)
                    : 0
            )
            .overlay(alignment: .bottom) {
                if store.activeReaderDepth == 0 {
                    ZStack(alignment: .bottom) {
                        bottomProgressiveFadeScrim
                            .allowsHitTesting(false)

                        VStack(spacing: 6) {
                            if store.audioPlayer.hasActiveSession {
                                AudioMiniPlayerView(controller: store.audioPlayer) {
                                    store.isPresentingRootAudioSheet = true
                                }
                                .padding(.horizontal, 14)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                            }

                            BorderlessTabBar(selection: $store.selectedPrimaryTab)
                        }
                        .padding(.bottom, -6)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.25), value: store.activeReaderDepth == 0)
            .sheet(isPresented: $store.isPresentingRootAudioSheet) {
                FullAudioPlayerSheet(
                    controller: store.audioPlayer,
                    onSelectLocator: { locatorID in
                        store.isPresentingRootAudioSheet = false
                        store.pendingJumpLocatorID = locatorID
                        if let activeID = store.audioPlayer.activeItem?.id {
                            store.selectedPrimaryTab = .queue
                            store.selectedArticleID = activeID
                        }
                    }
                )
            }
    }

    private var bottomProgressiveFadeScrim: some View {
        let surface = ReaderPodPalette.surfaceBackground(for: colorScheme)
        let scrimHeight: CGFloat = store.audioPlayer.hasActiveSession ? 168 : 112
        return ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black.opacity(0.28), location: 0.38),
                            .init(color: .black.opacity(0.85), location: 0.72),
                            .init(color: .black, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            LinearGradient(
                stops: [
                    .init(color: surface.opacity(0.0), location: 0.0),
                    .init(color: surface.opacity(0.24), location: 0.28),
                    .init(color: surface.opacity(0.72), location: 0.56),
                    .init(color: surface.opacity(0.95), location: 0.78),
                    .init(color: surface, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(height: scrimHeight)
        .frame(maxWidth: .infinity)
        .ignoresSafeArea(edges: .bottom)
    }

    private var tabViewContent: some View {
        ZStack {
            tabLayer(for: .discover) {
                NavigationStack {
                    DiscoverView(store: store)
                }
            }

            tabLayer(for: .inbox) {
                NavigationStack {
                    InboxListView(store: store)
                }
            }

            tabLayer(for: .queue) {
                NavigationStack {
                    QueueListView(store: store)
                        .navigationDestination(item: $store.selectedArticleID) { articleID in
                            if let item = store.item(for: articleID) {
                                if item.isTranscriptItem {
                                    TranscriptReaderView(item: item, store: store)
                                } else {
                                    ArticleReaderView(item: item, store: store)
                                }
                            } else {
                                ContentUnavailableView {
                                    Label("Article Unavailable", systemImage: "doc.questionmark")
                                } description: {
                                    Text("This article may have been removed or merged.")
                                } actions: {
                                    Button {
                                        store.selectedArticleID = nil
                                    } label: {
                                        Text("Back to Queue")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Color(uiColor: .systemBackground))
                                            .padding(.horizontal, 20)
                                            .frame(minHeight: 44)
                                            .background(Color.primary, in: Capsule())
                                            .contentShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                }
            }

            tabLayer(for: .search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                }
            }
        }
        .tint(.primary)
    }

    @ViewBuilder
    private func tabLayer<Content: View>(
        for destination: PrimaryDestination,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let isSelected = store.selectedPrimaryTab == destination
        content()
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .accessibilityHidden(!isSelected)
            .zIndex(isSelected ? 1 : 0)
    }
}

import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Root iPhone navigation shell decoupling state (`TabView` + per-tab `NavigationStack`)
/// from the visual presentation layer (`BorderlessTabBar` anchored via `safeAreaInset`).
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.colorScheme) private var colorScheme

    public init(store: ReaderPodAppStore) {
        self.store = store
        #if canImport(UIKit)
        // Completely remove the native UITabBar shell so iOS 27's floating Liquid Glass rim never peeks out.
        UITabBar.appearance().isHidden = true
        #endif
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if store.activeReaderDepth == 0 {
                    VStack(spacing: 8) {
                        if store.audioPlayer.hasActiveSession {
                            AudioMiniPlayerView(controller: store.audioPlayer) {
                                store.isPresentingRootAudioSheet = true
                            }
                            .padding(.horizontal, 14)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        }

                        BorderlessTabBar(selection: $store.selectedPrimaryTab)
                    }
                    .background(
                        ReaderPodPalette.surfaceBackground(for: colorScheme)
                            .ignoresSafeArea(edges: .bottom)
                    )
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

    private var tabViewContent: some View {
        TabView(selection: $store.selectedPrimaryTab) {
            Tab(PrimaryDestination.discover.title, systemImage: "safari", value: PrimaryDestination.discover) {
                NavigationStack {
                    DiscoverView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }

            Tab(PrimaryDestination.inbox.title, systemImage: "tray", value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }

            Tab(PrimaryDestination.queue.title, systemImage: "list.bullet", value: PrimaryDestination.queue) {
                NavigationStack {
                    QueueListView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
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
                .toolbarVisibility(.hidden, for: .tabBar)
            }

            Tab(PrimaryDestination.search.title, systemImage: "magnifyingglass", value: PrimaryDestination.search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                        .toolbarVisibility(.hidden, for: .tabBar)
                }
                .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        .tint(.primary)
    }
}

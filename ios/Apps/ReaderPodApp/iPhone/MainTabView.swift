import ReaderPodCore
import SwiftUI

/// Root iPhone navigation shell using 100% native iOS 26+ Liquid Glass `TabView`
/// with per-tab `NavigationStack`s and native `tabViewBottomAccessory` mini-player.
public struct MainTabView: View {
    @Bindable var store: ReaderPodAppStore

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        nativeTabContainer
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

    @ViewBuilder
    private var nativeTabContainer: some View {
        if #available(iOS 26.1, *) {
            tabViewContent
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory(isEnabled: store.activeReaderDepth == 0 && store.audioPlayer.hasActiveSession) {
                    AudioMiniPlayerView(controller: store.audioPlayer, usesNativeAccessoryChrome: true) {
                        store.isPresentingRootAudioSheet = true
                    }
                }
        } else if #available(iOS 26.0, *) {
            tabViewContent
                .tabBarMinimizeBehavior(.onScrollDown)
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if store.activeReaderDepth == 0 && store.audioPlayer.hasActiveSession {
                        AudioMiniPlayerView(controller: store.audioPlayer) {
                            store.isPresentingRootAudioSheet = true
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        } else {
            tabViewContent
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if store.activeReaderDepth == 0 && store.audioPlayer.hasActiveSession {
                        AudioMiniPlayerView(controller: store.audioPlayer) {
                            store.isPresentingRootAudioSheet = true
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 6)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        }
    }

    private var tabViewContent: some View {
        TabView(selection: $store.selectedPrimaryTab) {
            Tab(PrimaryDestination.discover.title, systemImage: "safari", value: PrimaryDestination.discover) {
                NavigationStack {
                    DiscoverView(store: store)
                }
            }

            Tab(PrimaryDestination.inbox.title, systemImage: "tray", value: PrimaryDestination.inbox) {
                NavigationStack {
                    InboxListView(store: store)
                }
            }

            Tab(PrimaryDestination.queue.title, systemImage: "list.bullet", value: PrimaryDestination.queue) {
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

            Tab(PrimaryDestination.search.title, systemImage: "magnifyingglass", value: PrimaryDestination.search, role: .search) {
                NavigationStack {
                    LibrarySearchView(store: store)
                }
            }
        }
        .tint(.primary)
    }
}

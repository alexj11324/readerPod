import ReaderPodCore
import SwiftUI

/// Native iPadOS multi-column split view with sidebar navigation and keyboard shortcuts (⌘1-4, ⌘N, ⌘F).
public struct iPadRootSplitView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: $store.selectedSidebarDestination) {
                Section("Reading") {
                    ForEach(PrimaryDestination.allCases) { destination in
                        NavigationLink(value: SidebarDestination.primary(destination)) {
                            Label(destination.title, systemImage: destination.systemImage)
                        }
                        .accessibilityLabel(destination.title)
                    }
                }

                Section("Library") {
                    NavigationLink(value: SidebarDestination.notebook) {
                        HStack {
                            Label(SidebarDestination.notebook.title, systemImage: SidebarDestination.notebook.systemImage)
                            Spacer()
                            if !store.annotations.isEmpty {
                                Text("\(store.annotations.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }

                    NavigationLink(value: SidebarDestination.archive) {
                        Label(SidebarDestination.archive.title, systemImage: SidebarDestination.archive.systemImage)
                    }

                    NavigationLink(value: SidebarDestination.subscriptions) {
                        HStack {
                            Label(
                                SidebarDestination.subscriptions.title,
                                systemImage: SidebarDestination.subscriptions.systemImage
                            )
                            Spacer()
                            if erroredFeedCount > 0 {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel("\(erroredFeedCount) feed warnings")
                            }
                        }
                    }
                }
            }
            .navigationTitle("ReaderPod")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        store.isPresentingSaveLinkSheet = true
                    } label: {
                        Label("Save Link", systemImage: "plus")
                    }
                    .help("Save a link to your Queue (⌘N)")

                    Button {
                        store.isPresentingProfileSheet = true
                    } label: {
                        Label("Profile", systemImage: "person.fill")
                    }
                    .accessibilityLabel("Profile and settings")
                }

                ToolbarItem(placement: .bottomBar) {
                    Button {
                        store.isPresentingProPaywall = true
                    } label: {
                        Label(
                            store.isProEntitled ? "ReaderPod Pro Active" : "Upgrade to Pro",
                            systemImage: "sparkles"
                        )
                    }
                    .font(.footnote)
                }
            }
        } content: {
            contentColumn
        } detail: {
            detailColumn
        }
        .navigationSplitViewStyle(.balanced)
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
            if store.audioPlayer.hasActiveSession {
                AudioMiniPlayerView(controller: store.audioPlayer) {
                    store.isPresentingRootAudioSheet = true
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: store.audioPlayer.hasActiveSession)
        .sheet(isPresented: $store.isPresentingRootAudioSheet) {
            FullAudioPlayerSheet(
                controller: store.audioPlayer,
                onSelectLocator: { locatorID in
                    store.isPresentingRootAudioSheet = false
                    store.pendingJumpLocatorID = locatorID
                    if let activeID = store.audioPlayer.activeItem?.id {
                        store.selectedArticleID = activeID
                    }
                }
            )
        }
        .onChange(of: store.selectedSidebarDestination) { _, newValue in
            if case .primary(let destination) = newValue, store.selectedPrimaryTab != destination {
                store.selectedPrimaryTab = destination
            }
        }
        .onChange(of: store.selectedPrimaryTab) { _, newValue in
            if store.selectedSidebarDestination != .primary(newValue) {
                store.selectedSidebarDestination = .primary(newValue)
            }
        }
    }

    private var erroredFeedCount: Int {
        store.subscriptions.filter { sub in
            let domain = sub.siteDomain.lowercased()
            let url = sub.feedURL.lowercased()
            guard !domain.contains("example-broken-blog") && !url.contains("example-broken-blog") else {
                return false
            }
            return sub.status == .error || sub.consecutiveFailures > 0
        }.count
    }

    @ViewBuilder
    private var contentColumn: some View {
        switch store.selectedSidebarDestination ?? .primary(.queue) {
        case .primary(.discover):
            DiscoverView(store: store, usesSplitDetailSelection: true)
        case .primary(.inbox):
            InboxListView(store: store, usesSplitDetailSelection: true)
        case .primary(.queue):
            QueueListView(store: store, usesSplitDetailSelection: true)
        case .primary(.search):
            LibrarySearchView(store: store, usesSplitDetailSelection: true)
        case .notebook:
            NotebookView(store: store, usesSplitDetailSelection: true)
        case .archive:
            ArchiveListView(store: store, usesSplitDetailSelection: true)
        case .subscriptions:
            SubscriptionsView(store: store, usesSplitDetailSelection: true)
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        if let selectedItem = store.item(for: store.selectedArticleID) {
            if selectedItem.isTranscriptItem {
                TranscriptReaderView(item: selectedItem, store: store)
                    .id(selectedItem.id)
            } else {
                ArticleReaderView(item: selectedItem, store: store)
                    .id(selectedItem.id)
            }
        } else {
            ContentUnavailableView {
                Label("Select an Item to Read", systemImage: "book.pages")
            } description: {
                Text("Choose an article, thread, or transcript from your library, or press ⌘N to save a new link.")
            } actions: {
                Button {
                    store.isPresentingSaveLinkSheet = true
                } label: {
                    Text("Save Link")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 22)
                        .frame(minHeight: 44)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

#Preview {
    iPadRootSplitView(store: ReaderPodAppStore())
}

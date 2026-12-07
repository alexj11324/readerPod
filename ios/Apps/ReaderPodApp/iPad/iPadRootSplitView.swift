import ReaderPodCore
import SwiftUI

/// Native iPadOS multi-column split view with sidebar navigation and keyboard shortcuts (⌘1-4, ⌘N, ⌘F).
public struct iPadRootSplitView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var isPresentingRootAudioSheet: Bool = false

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
        .overlay(alignment: .bottom) {
            if store.audioPlayer.hasActiveSession {
                AudioMiniPlayerView(controller: store.audioPlayer) {
                    isPresentingRootAudioSheet = true
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, 20)
                .padding(.bottom, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: store.audioPlayer.hasActiveSession)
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
        store.subscriptions.filter { $0.status == .error }.count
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
            SubscriptionsView(store: store)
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
            ContentUnavailableView(
                "Select an Item to Read",
                systemImage: "book.pages",
                description: Text("Choose an article, thread, or transcript from your library, or press ⌘N to save a new link.")
            )
        }
    }
}

#Preview {
    iPadRootSplitView(store: ReaderPodAppStore())
}

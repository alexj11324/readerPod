import ReaderPodCore
import SwiftUI

/// Native iPadOS multi-column split view with sidebar navigation and keyboard shortcuts (⌘1-4, ⌘N, ⌘F).
public struct iPadRootSplitView: View {
    @Bindable var store: ReaderPodAppStore
    @State private var playingArticlePreview: LibraryItemViewModel?
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var isPresentingSubscriptionStatus: Bool = false
    @State private var shouldPresentProPaywallAfterSubscriptionDismiss: Bool = false

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var subscriptionButtonTitle: String {
        if store.paidSubscriptionTier == .pro { return String(localized: "ReaderPod Pro Active") }
        if !store.canCheckOutSubscription { return String(localized: "View Plans") }
        if store.paidSubscriptionTier == .plus { return String(localized: "Plus · Upgrade to Pro") }
        if store.isReverseTrialActive { return String(localized: "Trial · \(store.trialDaysRemaining)d left") }
        return String(localized: "Upgrade to Plus or Pro")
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
                        Label(SidebarDestination.notebook.title, systemImage: SidebarDestination.notebook.systemImage)
                    }
                    .badge(notebookEntryCount)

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
            .navigationTitle(Text(verbatim: "ReaderPod"))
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
                        Label("Profile", systemImage: "person")
                    }
                    .accessibilityLabel("Profile and settings")
                }

                ToolbarItem(placement: .bottomBar) {
                    Button {
                        if store.paidSubscriptionTier == .pro {
                            isPresentingSubscriptionStatus = true
                        } else {
                            store.openSubscriptionPaywall(preferredTier: .pro)
                        }
                    } label: {
                        Label(subscriptionButtonTitle, systemImage: "creditcard")
                        .labelStyle(.titleAndIcon)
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
            iPadOfflineStatusPillInset(store: store)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            iPadRootMiniPlayerInset(store: store)
        }
        .sheet(isPresented: $store.isPresentingRootAudioSheet) {
            FullAudioPlayerSheet(
                controller: store.audioPlayer,
                onSelectLocator: { locatorID in
                    guard let item = store.audioPlayer.activeItem else { return }
                    openPlayingArticle(item, locatorID: locatorID)
                },
                onOpenArticle: { openPlayingArticle($0) }
            )
        }
        .sheet(isPresented: $isPresentingSubscriptionStatus, onDismiss: {
            if shouldPresentProPaywallAfterSubscriptionDismiss {
                shouldPresentProPaywallAfterSubscriptionDismiss = false
                store.isPresentingProPaywall = true
            }
        }) {
            NavigationStack {
                SubscriptionStatusView(store: store) {
                    shouldPresentProPaywallAfterSubscriptionDismiss = true
                    isPresentingSubscriptionStatus = false
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            isPresentingSubscriptionStatus = false
                        }
                    }
                }
            }
        }
        .onChange(of: store.selectedArticleID) { _, id in
            if let preview = playingArticlePreview, !store.isSameReconciledItem(preview.id, id) {
                playingArticlePreview = nil
            }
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

    private var notebookEntryCount: Int {
        let noteOnlyArticles = store.items.filter { item in
            !item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && store.annotations(for: item.id).isEmpty
        }.count
        return store.annotations.count + noteOnlyArticles
    }

    private var erroredFeedCount: Int {
        store.subscriptions.filter { sub in
            let domain = sub.siteDomain.lowercased()
            let url = sub.feedURL.lowercased()
            guard !domain.contains("example-broken-blog") && !url.contains("example-broken-blog") else {
                return false
            }
            return sub.hasVisibleRefreshIssue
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

    private func openPlayingArticle(_ item: LibraryItemViewModel, locatorID: String? = nil) {
        store.isPresentingRootAudioSheet = false
        store.pendingJumpLocatorID = locatorID
        playingArticlePreview = store.resolvedLibraryItem(for: item)
        store.selectedArticleID = playingArticlePreview?.id
    }

    @ViewBuilder
    private var detailColumn: some View {
        let selectedPlaybackItem = playingArticlePreview.flatMap {
            store.isSameReconciledItem($0.id, store.selectedArticleID) ? $0 : nil
        }
        if let selectedItem = store.item(for: store.selectedArticleID) ?? selectedPlaybackItem {
            let readerIdentity = store.selectedReaderSession.map { AnyHashable($0.id) } ?? AnyHashable(selectedItem.id)
            if selectedItem.isTranscriptItem {
                TranscriptReaderView(item: selectedItem, store: store)
                    .id(readerIdentity)
            } else {
                ArticleReaderView(item: selectedItem, store: store)
                    .id(readerIdentity)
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

private struct iPadOfflineStatusPillInset: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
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
                .background {
                    if reduceTransparency {
                        Capsule()
                            .fill(DesignTokens.Colors.elevatedSurface)
                    } else {
                        Capsule()
                            .fill(.ultraThinMaterial)
                    }
                }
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
    }
}

private struct iPadRootMiniPlayerInset: View {
    @Bindable var store: ReaderPodAppStore

    private var showsMiniPlayer: Bool {
        store.audioPlayer.hasActiveSession && store.selectedArticleID == nil
    }

    var body: some View {
        ZStack {
            if showsMiniPlayer {
                AudioMiniPlayerView(controller: store.audioPlayer) {
                    store.isPresentingRootAudioSheet = true
                }
                .frame(maxWidth: 460)
                .padding(.horizontal, 20)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: showsMiniPlayer)
    }
}

#Preview {
    iPadRootSplitView(store: ReaderPodAppStore())
}

import OSLog
import ReaderPodCore
import SwiftUI
import UIKit

/// Feeds lists new articles from subscriptions, newsletters, and followed writers.
/// Matches Figma 04A (`28:306`): bold 20pt section headers (`Today`, `Yesterday`, `This week`, `Earlier`),
/// relative age metadata (`18h ago`, `3d ago`), dismissible Gmail sync complete banner,
/// `+` popover (`Add Newsletters > Connect Gmail / Via Forwarding`, `Add Feeds`),
/// dark `Sync your newsletters` mosaic screen, `Manage Gmail Sync` progress/connected/disconnect sheet,
/// `Forward newsletters to your ReaderPod email` sheet, and minimal empty state.
public struct InboxListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    public let forceProGatePreview: Bool

    @Environment(\.colorScheme) private var colorScheme

    @State private var editMode: EditMode = .inactive
    @State private var selectedIDs: Set<String> = []

    private enum InboxActiveSheet: String, Identifiable {
        case filterPopover

        var id: String { rawValue }
    }

    private var isBulkSelecting: Bool { editMode.isEditing }
    @State private var activeSheet: InboxActiveSheet? = nil
    @State private var isPushingFollowing: Bool = false
    @State private var pushedPopularDirectoryItem: FeedDirectoryItemDTO? = nil
    @State private var popularFollowAlertMessage: String? = nil
    @State private var languagePreferences = LanguagePreferences.shared
    @State private var feedDirectory = FeedDirectoryService.shared
    @State private var gmailHealth: GmailConnectionHealth = IntegrationsService.gmailConnectionHealth
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""
    @State private var isConfirmingBulkDelete: Bool = false
    @State private var isConfirmingMarkAllRead: Bool = false
    @State private var isRefreshingInbox: Bool = false
    @State private var keepStarterDiscoveryVisible: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil
    @State private var imagePrefetchCoordinator = ImagePrefetchCoordinator()

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "InboxListView")

    @State private var statusToastMessage: String?
    @State private var statusToastActionTitle: String?
    @State private var statusToastAction: (() -> Void)?

    private var hasBottomInsetContent: Bool {
        statusToastMessage != nil || store.undoSnapshot != nil || isBulkSelecting
    }

    private var isInboxLocked: Bool {
        forceProGatePreview || !store.hasProAccess
    }

    public init(
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        forceProGatePreview: Bool = false
    ) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.forceProGatePreview = forceProGatePreview
    }

    private struct DateBucket: Identifiable {
        let id: String
        let title: String
        let items: [LibraryItemViewModel]
    }

    private var visibleItems: [LibraryItemViewModel] {
        store.filteredItems(for: .inbox, filter: store.inboxFilter, sort: .publishDate)
    }

    private var unreadInboxItems: [LibraryItemViewModel] {
        visibleItems.filter { $0.progressRatio < 0.95 }
    }

    private var groupedBuckets: [DateBucket] {
        let calendar = Calendar.current
        let now = Date()
        let startOfToday = calendar.startOfDay(for: now)

        var today: [LibraryItemViewModel] = []
        var yesterday: [LibraryItemViewModel] = []
        var thisWeek: [LibraryItemViewModel] = []
        var earlier: [LibraryItemViewModel] = []

        for item in visibleItems {
            let referenceDate = item.publishedAt ?? item.savedAt
            let startOfRef = calendar.startOfDay(for: referenceDate)
            let calendarDays = calendar.dateComponents([.day], from: startOfRef, to: startOfToday).day ?? 0
            if calendar.isDateInToday(referenceDate) {
                today.append(item)
            } else if calendar.isDateInYesterday(referenceDate) {
                yesterday.append(item)
            } else if calendarDays >= 2 && calendarDays <= 6 {
                thisWeek.append(item)
            } else {
                earlier.append(item)
            }
        }

        var buckets: [DateBucket] = []
        if !today.isEmpty {
            buckets.append(DateBucket(id: "today", title: String(localized: "Today"), items: today))
        }
        if !yesterday.isEmpty {
            buckets.append(DateBucket(id: "yesterday", title: String(localized: "Yesterday"), items: yesterday))
        }
        if !thisWeek.isEmpty {
            buckets.append(DateBucket(id: "this-week", title: String(localized: "This week"), items: thisWeek))
        }
        if !earlier.isEmpty {
            buckets.append(DateBucket(id: "earlier", title: String(localized: "Earlier"), items: earlier))
        }
        return buckets
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var primarySectionColor: Color {
        colorScheme == .dark ? .white : .black
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            Group {
                if visibleItems.isEmpty && !store.inboxFilter.isActive {
                    ScrollView(.vertical) {
                        if store.isLoadingEmptyLibrary || isRefreshingInbox || store.isRefreshingFeeds {
                            LibraryLoadingRows(label: "Loading Feeds") {
                                InboxArticleRowView(item: $0, previewStyle: store.previewStyle)
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                        } else {
                            VStack(spacing: 0) {
                                if gmailHealth == .sessionExpired {
                                    gmailSessionExpiredBanner
                                        .padding(.horizontal, 16)
                                        .padding(.top, 8)
                                }
                                if !isInboxLocked && (store.subscriptions.isEmpty || keepStarterDiscoveryVisible) {
                                    FeedsZeroSubscriptionsEmptyView(
                                        store: store,
                                        preferences: languagePreferences,
                                        directory: feedDirectory,
                                        gmailHealth: gmailHealth,
                                        onSelectFeed: { pushedPopularDirectoryItem = $0 },
                                        onFollowError: { popularFollowAlertMessage = $0 },
                                        onFollowSuccess: { showStatusToast($0) }
                                    )
                                } else {
                                    minimalEmptyState
                                        .containerRelativeFrame(.vertical)
                                }
                            }
                        }
                    }
                    .refreshable {
                        await handlePullToRefresh()
                    }
                } else {
                    List(selection: $selectedIDs) {
                        if gmailHealth == .sessionExpired && !isBulkSelecting {
                            Section {
                                gmailSessionExpiredBanner
                                    .listRowBackground(surfaceBackground)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                                    .selectionDisabled(true)
                            }
                            .listSectionSeparator(.hidden)
                        }

                        if store.inboxFilter.isActive && !isBulkSelecting {
                            Section {
                                activeFilterChipsRow
                                    .listRowBackground(surfaceBackground)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                                    .selectionDisabled(true)
                            }
                            .listSectionSeparator(.hidden)
                        }

                        if visibleItems.isEmpty {
                            Section {
                                minimalEmptyState
                                    .frame(maxWidth: .infinity, minHeight: 320)
                                    .listRowBackground(surfaceBackground)
                                    .listRowSeparator(.hidden)
                                    .selectionDisabled(true)
                            }
                            .listSectionSeparator(.hidden)
                        } else {
                            ForEach(groupedBuckets) { bucket in
                                Section {
                                    sectionHeader(for: bucket)
                                        .listRowBackground(surfaceBackground)
                                        .listRowSeparator(.hidden)
                                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 4, trailing: 16))
                                        .selectionDisabled(true)

                                    ForEach(bucket.items) { item in
                                        let isRead = item.progressRatio >= 0.95
                                        rowContainer(for: item)
                                            .onAppear {
                                                imagePrefetchCoordinator.scheduleLibraryLookahead(items: visibleItems, currentItemID: item.id)
                                            }
                                            .listRowBackground(surfaceBackground)
                                            .listRowSeparator(.hidden)
                                            .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                                            .contextMenu {
                                                Button {
                                                    store.moveItem(item.id, to: .queue)
                                                } label: {
                                                    Label("Move to Queue", systemImage: "bookmark")
                                                }
                                                Button {
                                                    store.setReadStatus(itemID: item.id, isRead: !isRead)
                                                } label: {
                                                    Label(
                                                        isRead ? "Mark as Unread" : "Mark as Read",
                                                        systemImage: isRead ? "circle.inset.filled" : "checkmark.circle"
                                                    )
                                                }
                                                Button {
                                                    store.moveItem(item.id, to: .archive)
                                                } label: {
                                                    Label("Archive", systemImage: "archivebox")
                                                }
                                                Divider()
                                                Button(role: .destructive) {
                                                    store.deleteItem(item.id)
                                                } label: {
                                                    Label("Delete", systemImage: "trash")
                                                }
                                                .tint(DesignTokens.Colors.destructive)
                                            }
                                            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                                Button {
                                                    store.moveItem(item.id, to: .queue)
                                                } label: {
                                                    Label("Queue", systemImage: "bookmark")
                                                }
                                                .tint(.blue)
                                            }
                                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                                Button {
                                                    store.moveItem(item.id, to: .archive)
                                                } label: {
                                                    Label("Archive", systemImage: "archivebox")
                                                }
                                                .tint(.indigo)

                                                Button(role: .destructive) {
                                                    store.deleteItem(item.id)
                                                } label: {
                                                    Label("Delete", systemImage: "trash")
                                                }
                                                .tint(DesignTokens.Colors.destructive)
                                            }
                                    }
                                }
                                .listSectionSeparator(.hidden)
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(surfaceBackground)
                    .readerPodSoftScrollEdges()
                    .refreshable {
                        await handlePullToRefresh()
                    }
                    .onAppear { imagePrefetchCoordinator.scheduleLibraryLookahead(items: visibleItems, lookaheadCount: 12) }
                    .onDisappear { imagePrefetchCoordinator.reset() }
                    .environment(\.editMode, $editMode)
                }
            }
        }
        .proFeatureGate(
            isLocked: isInboxLocked,
            title: String(localized: "Feeds requires Plus or Pro"),
            subtitle: String(localized: "New posts from the newsletters,\nwriters and feeds you follow."),
            onUpgrade: { store.isPresentingProPaywall = true },
            onGoToQueue: {
                store.selectedPrimaryTab = .queue
                store.selectedSidebarDestination = .primary(.queue)
            }
        )
        .navigationDestination(item: $activeReaderItem) { item in
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            } else {
                ArticleReaderView(item: item, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        .navigationDestination(isPresented: $isPushingFollowing) {
            SubscriptionsView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
        .navigationDestination(item: $pushedPopularDirectoryItem) { item in
            FeedDetailView(
                store: store,
                directoryItem: item,
                rsshubEnabled: feedDirectory.rsshubEnabled,
                usesSplitDetailSelection: usesSplitDetailSelection,
                onToast: { showStatusToast($0) }
            )
            .toolbarVisibility(.hidden, for: .tabBar)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if hasBottomInsetContent {
                VStack(spacing: 8) {
                    if let undo = store.undoSnapshot {
                        UndoToastBar(
                            message: undo.actionLabel,
                            onUndo: { store.performUndo() },
                            onDismiss: { store.dismissUndo() }
                        )
                    } else if let statusToastMessage {
                        if let actionTitle = statusToastActionTitle, let action = statusToastAction {
                            DiscoverDarkToastBar(
                                systemImage: "exclamationmark.triangle.fill",
                                message: statusToastMessage,
                                undoTitle: actionTitle,
                                onUndo: {
                                    self.statusToastMessage = nil
                                    self.statusToastActionTitle = nil
                                    self.statusToastAction = nil
                                    action()
                                }
                            )
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                        } else {
                            DarkStatusToast(message: statusToastMessage)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }

                    if isBulkSelecting {
                        BulkActionToolbar(
                            selectedCount: selectedIDs.count,
                            showMoveToQueue: true,
                            onMoveToQueue: {
                                store.bulkMoveToQueue(selectedIDs)
                                exitBulkSelect()
                            },
                            onTag: { isShowingBulkTagPrompt = true },
                            onArchive: {
                                store.bulkArchive(selectedIDs)
                                exitBulkSelect()
                            },
                            onDelete: {
                                isConfirmingBulkDelete = true
                            },
                            onDone: exitBulkSelect
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle(inboxHeaderTitle)
        .toolbarTitleDisplayMode(isBulkSelecting ? .inline : .inlineLarge)
        .toolbarVisibility(isBulkSelecting ? .hidden : .automatic, for: .tabBar)
        .toolbar {
            if isBulkSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    let allSelected = !visibleItems.isEmpty && selectedIDs.count == visibleItems.count
                    Button {
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(visibleItems.map(\.id))
                        }
                    } label: {
                        Text(allSelected ? "Deselect All" : "Select All")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(visibleItems.isEmpty)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        exitBulkSelect()
                    }
                }
            } else {
                if !isInboxLocked {
                    let isEmptyOnboardingState = store.subscriptions.isEmpty && visibleItems.isEmpty && !store.inboxFilter.isActive
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if !isEmptyOnboardingState {
                            Button {
                                if usesSplitDetailSelection {
                                    store.selectedSidebarDestination = .subscriptions
                                } else {
                                    isPushingFollowing = true
                                }
                            } label: {
                                Label("Following", systemImage: "person.2")
                            }
                            .accessibilityLabel("Following")
                            .accessibilityIdentifier("inbox.toolbar.followingButton")
                        }

                        Button {
                            store.sourceAddCoordinator.presentAddSources(
                                tab: .feedsAndWriters,
                                from: .inboxToolbar
                            )
                        } label: {
                            Label("Add Sources", systemImage: "plus")
                        }
                        .accessibilityLabel("Add Sources")
                        .accessibilityIdentifier("inbox.toolbar.addSourcesButton")

                        if !isEmptyOnboardingState {
                            Menu {
                                Button {
                                    activeSheet = .filterPopover
                                } label: {
                                    Label("Filter Feeds", systemImage: "line.3.horizontal.decrease")
                                }

                                if store.inboxFilter.isActive {
                                    Button {
                                        store.inboxFilter.reset()
                                    } label: {
                                        Label("Clear Filters", systemImage: "xmark.circle")
                                    }
                                }

                                Button {
                                    editMode = .active
                                } label: {
                                    Label("Select Items", systemImage: "checkmark.circle")
                                }
                                .disabled(visibleItems.isEmpty)

                                Button {
                                    isConfirmingMarkAllRead = true
                                } label: {
                                    Label("Mark All as Read", systemImage: "checklist.checked")
                                }
                                .disabled(unreadInboxItems.isEmpty)
                            } label: {
                                Label("More", systemImage: "ellipsis")
                            }
                            .accessibilityLabel("Feeds filter and selection options")
                            .accessibilityIdentifier("inbox.toolbar.moreButton")
                        }
                    }

                    if #available(iOS 26.0, *) {
                        ToolbarSpacer(.fixed, placement: .topBarTrailing)
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.isPresentingProfileSheet = true
                    } label: {
                        Label("Profile", systemImage: "person")
                    }
                    .accessibilityLabel("Profile and settings")
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .filterPopover:
                LibraryFilterPopover(
                    sort: .constant(.publishDate),
                    previewStyle: $store.previewStyle,
                    filter: $store.inboxFilter,
                    availableTags: store.allTags,
                    showSortOptions: false
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
        }
        .onAppear {
            gmailHealth = IntegrationsService.gmailConnectionHealth
            if store.subscriptions.isEmpty && visibleItems.isEmpty {
                keepStarterDiscoveryVisible = true
            }
        }
        .onChange(of: visibleItems.isEmpty) { _, isEmpty in
            if !isEmpty {
                keepStarterDiscoveryVisible = false
            } else if store.subscriptions.isEmpty {
                keepStarterDiscoveryVisible = true
            }
        }
        .onChange(of: store.subscriptions.isEmpty) { _, isSubsEmpty in
            if isSubsEmpty && visibleItems.isEmpty {
                keepStarterDiscoveryVisible = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            gmailHealth = IntegrationsService.gmailConnectionHealth
        }
        .alert("Add Tag to Selected", isPresented: $isShowingBulkTagPrompt) {
            TextField("Tag name", text: $bulkTagInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Apply") {
                let trimmed = bulkTagInput.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                store.bulkAddTag(trimmed, to: selectedIDs)
                bulkTagInput = ""
                exitBulkSelect()
            }
            .disabled(bulkTagInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {
                bulkTagInput = ""
            }
        }
        .confirmationDialog(
            "Delete \(selectedIDs.count) items?",
            isPresented: $isConfirmingBulkDelete,
            titleVisibility: .visible
        ) {
            Button("Delete \(selectedIDs.count) Items", role: .destructive) {
                store.bulkDelete(selectedIDs)
                exitBulkSelect()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Selected items will be removed from your library. You can still undo immediately afterward.")
        }
        .alert("Mark All as Read?", isPresented: $isConfirmingMarkAllRead) {
            Button("Mark All as Read") {
                markAllVisibleUnreadAsRead(archiveAfter: false)
            }
            Button("Mark Read & Archive") {
                markAllVisibleUnreadAsRead(archiveAfter: true)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let count = unreadInboxItems.count
            Text("Mark \(count) unread items in your Feeds as read?")
        }
        .alert(
            "Couldn't Follow Feed",
            isPresented: Binding(get: { popularFollowAlertMessage != nil }, set: { if !$0 { popularFollowAlertMessage = nil } })
        ) {
            Button("OK", role: .cancel) { popularFollowAlertMessage = nil }
        } message: {
            Text(popularFollowAlertMessage ?? "")
        }
    }

    // MARK: - Active Filter Chips

    private var activeFilterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if store.inboxFilter.readStatus != .all {
                    removableFilterChip(store.inboxFilter.readStatus == .read ? String(localized: "Read") : store.inboxFilter.readStatus.label) {
                        store.inboxFilter.readStatus = .all
                    }
                }
                if let maxMin = store.inboxFilter.maxMinutes {
                    removableFilterChip(maxMin <= 5 ? String(localized: "Quick read") : String(localized: "Under \(maxMin) min")) {
                        store.inboxFilter.maxMinutes = nil
                    }
                }
                if store.inboxFilter.oldieOnly {
                    removableFilterChip(String(localized: "Older")) {
                        store.inboxFilter.oldieOnly = false
                    }
                }
                if store.inboxFilter.noTagsOnly {
                    removableFilterChip(String(localized: "No tags")) {
                        store.inboxFilter.noTagsOnly = false
                    }
                }
                if let tag = store.inboxFilter.tag {
                    removableFilterChip(tag) {
                        store.inboxFilter.tag = nil
                    }
                }
                if let category = store.inboxFilter.contentCategory {
                    removableFilterChip(category.label) {
                        store.inboxFilter.contentCategory = nil
                    }
                }
                if store.inboxFilter.favoritesOnly {
                    removableFilterChip(String(localized: "Favorites")) {
                        store.inboxFilter.favoritesOnly = false
                    }
                }
            }
        }
    }

    private func removableFilterChip(_ title: String, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(title) filter")
    }

    // MARK: - Minimal Empty State (Figma 32:4120)

    private var minimalEmptyStateCopy: (title: String, subtitle: String) {
        if store.inboxFilter.isActive { return (String(localized: "No Matching Items"), "") }
        if !store.subscriptions.isEmpty {
            let isFetching = isRefreshingInbox || store.isRefreshingFeeds || store.sourceAddCoordinator.lastAddedBanner != nil
            return isFetching
                ? (String(localized: "Fetching your followed feeds…"), String(localized: "New posts from your followed sources will appear here shortly."))
                : (String(localized: "All Caught Up"), String(localized: "New posts from your followed feeds, writers, and newsletters will appear here."))
        }
        return (String(localized: "No Feed Updates"), String(localized: "Follow writers, newsletters, or RSS feeds to receive new issues here."))
    }

    private var minimalEmptyState: some View {
        let copy = minimalEmptyStateCopy
        return VStack(spacing: DesignTokens.Spacing.lg) {
            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(copy.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)

                if !store.inboxFilter.isActive {
                    Text(copy.subtitle)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textPrimary.opacity(0.74))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, DesignTokens.Spacing.xxl)
                }
            }

            if store.inboxFilter.isActive {
                Button {
                    store.inboxFilter.reset()
                } label: {
                    Text("Clear Filters")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 20)
                        .frame(height: 44)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                VStack(spacing: DesignTokens.Spacing.sm) {
                    Button {
                        store.sourceAddCoordinator.presentAddSources(
                            tab: .feedsAndWriters,
                            from: .inboxEmptyState
                        )
                    } label: {
                        Text("Add Feeds")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .padding(.horizontal, 20)
                            .frame(minWidth: 210, minHeight: 44)
                            .background(Color.primary, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inbox.emptyState.addFeedsButton")

                    Button {
                        if gmailHealth == .sessionExpired {
                            store.sourceAddCoordinator.presentGmailConnectionManagement(from: .inboxEmptyState)
                        } else {
                            store.sourceAddCoordinator.presentAddSources(
                                tab: .newsletters,
                                from: .inboxEmptyState
                            )
                        }
                    } label: {
                        Text(gmailHealth == .sessionExpired ? "Reconnect Gmail" : "Connect Newsletters")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 20)
                            .frame(minWidth: 210, minHeight: 44)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("inbox.emptyState.connectNewslettersButton")
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 48)
    }

    // MARK: - Section Header (Figma 32:4166 / 32:4221 — bold black 20pt)

    private func sectionHeader(for bucket: DateBucket) -> some View {
        HStack {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(bucket.title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(primarySectionColor)
                    .textCase(nil)

                Text(verbatim: "\(bucket.items.count)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .textCase(nil)
            }

            Spacer()

            if !isBulkSelecting {
                Menu {
                    Button {
                        let ids = Set(bucket.items.map(\.id))
                        store.bulkMoveToQueue(ids)
                    } label: {
                        Label("Move All to Queue", systemImage: "bookmark")
                    }

                    Button {
                        let ids = Set(bucket.items.map(\.id))
                        store.bulkArchive(ids)
                    } label: {
                        Label("Archive All", systemImage: "archivebox")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(bucket.title) options")
            }
        }
        .frame(minHeight: 44)
        .background(surfaceBackground)
    }

    // MARK: - Inbox Row with Relative Age (Figma 32:4166 / 32:4221)

    @ViewBuilder
    private func rowContainer(for item: LibraryItemViewModel) -> some View {
        if usesSplitDetailSelection {
            if isBulkSelecting {
                InboxArticleRowView(item: item, previewStyle: store.previewStyle)
            } else {
                Button {
                    store.selectedArticleID = item.id
                } label: {
                    InboxArticleRowView(item: item, previewStyle: store.previewStyle)
                }
                .buttonStyle(.plain)
            }
        } else {
            if isBulkSelecting {
                InboxArticleRowView(item: item, previewStyle: store.previewStyle)
            } else {
                Button {
                    activeReaderItem = item
                } label: {
                    InboxArticleRowView(item: item, previewStyle: store.previewStyle)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var gmailSessionExpiredBanner: some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(DesignTokens.Typography.subheadlineSemibold)
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Gmail Session Expired")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                Text("Reconnect Gmail to keep syncing your newsletters.")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }

            Spacer(minLength: DesignTokens.Spacing.xs)

            Button {
                store.sourceAddCoordinator.presentGmailConnectionManagement(from: .inboxExpiredBanner)
            } label: {
                Text("Reconnect")
                    .font(DesignTokens.Typography.captionSemibold)
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .padding(.horizontal, 12)
                    .frame(minHeight: 32)
                    .background(Color.primary, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var inboxHeaderTitle: String {
        if isBulkSelecting {
            return selectedIDs.isEmpty
                ? String(localized: "Select items")
                : String(localized: "\(selectedIDs.count) selected")
        }
        return String(localized: "Feeds")
    }

    private func markAllVisibleUnreadAsRead(archiveAfter: Bool) {
        let unread = unreadInboxItems
        guard !unread.isEmpty else { return }
        let count = unread.count
        let ids = Set(unread.map(\.id))

        if archiveAfter {
            // Record bulk undo snapshot BEFORE mutating read progress so Undo restores unread items to Inbox.
            store.bulkArchive(ids)
            for item in unread {
                store.updateReadingProgress(
                    itemID: item.id,
                    locatorID: item.blocks.last?.locatorID ?? "",
                    ratio: 1.0
                )
            }
        } else {
            for item in unread {
                store.updateReadingProgress(
                    itemID: item.id,
                    locatorID: item.blocks.last?.locatorID ?? "",
                    ratio: 1.0
                )
            }
            showStatusToast(String(localized: "Marked \(count) items as read"))
        }
    }

    @MainActor
    private func handlePullToRefresh() async {
        guard !isRefreshingInbox && !store.isRefreshingFeeds else { return }
        isRefreshingInbox = true
        defer { isRefreshingInbox = false }

        let activeSubs = store.subscriptions.filter { $0.status != .paused }
        let hasRSS = !activeSubs.isEmpty
        let hasGmail = IntegrationsService.hasGmailCredentials()
        let followedSenders = hasGmail ? Array(GmailFollowedSendersStore.loadCurrent()) : []
        let forwardingAddress = store.newsletterForwardingAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasForwarding = !forwardingAddress.isEmpty

        guard hasRSS || hasGmail || hasForwarding else {
            showStatusToast(String(localized: "Add a feed or connect newsletters to receive articles"))
            return
        }

        let priorFailures = Dictionary(uniqueKeysWithValues: store.subscriptions.map { ($0.id, $0.consecutiveFailures) })
        let gmailAccessToken = hasGmail ? (IntegrationCredentialStore.load(.gmailAccessToken) ?? "") : ""
        let gmailRefreshToken = hasGmail ? IntegrationCredentialStore.load(.gmailRefreshToken) : nil

        async let gmailResult: Result<[GmailNewsletterDTO], Error>? = {
            guard hasGmail, !followedSenders.isEmpty else { return nil }
            do {
                let synced = try await IntegrationsService.shared.syncGmailNewsletters(
                    accessToken: gmailAccessToken,
                    refreshToken: gmailRefreshToken,
                    followedSenders: followedSenders,
                    maxResults: 25
                )
                return .success(synced)
            } catch {
                return .failure(error)
            }
        }()

        async let forwardingResult: Result<[GmailNewsletterDTO], Error>? = {
            guard hasForwarding else { return nil }
            do {
                let forwarded = try await IntegrationsService.shared.fetchForwardedNewsletters(
                    forwardingAddress: forwardingAddress
                )
                return .success(forwarded)
            } catch {
                return .failure(error)
            }
        }()

        let rssAdded = hasRSS ? await store.refreshAllRSSFeeds() : 0
        let newlyFailedRSS = store.subscriptions.filter { sub in
            sub.consecutiveFailures > (priorFailures[sub.id] ?? 0)
        }

        var gmailAdded = 0
        var gmailFailed = false
        var gmailSessionExpired = false
        if let outcome = await gmailResult {
            switch outcome {
            case .success(let newsletters):
                gmailAdded = store.ingestGmailNewsletters(newsletters)
            case .failure(let error):
                if case IntegrationsError.serverError(let statusCode, _) = error, statusCode == 401 {
                    IntegrationsService.setGmailSessionExpired(true)
                    gmailSessionExpired = true
                } else if IntegrationsService.gmailConnectionHealth == .sessionExpired {
                    gmailSessionExpired = true
                } else {
                    gmailFailed = true
                }
                Self.logger.error("Inbox Gmail pull-to-refresh failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        gmailHealth = IntegrationsService.gmailConnectionHealth
        if gmailHealth == .sessionExpired {
            gmailSessionExpired = true
        }

        var forwardingAdded = 0
        var forwardingFailed = false
        if let outcome = await forwardingResult {
            switch outcome {
            case .success(let forwarded):
                forwardingAdded = store.ingestGmailNewsletters(forwarded)
            case .failure(let error):
                forwardingFailed = true
                Self.logger.error("Inbox forwarding pull-to-refresh failed: \(error.localizedDescription, privacy: .public)")
            }
        }

        let totalAdded = rssAdded + gmailAdded + forwardingAdded
        var failureNotes: [String] = []
        if !newlyFailedRSS.isEmpty {
            if newlyFailedRSS.count == 1, let firstFailed = newlyFailedRSS.first {
                failureNotes.append(String(localized: "couldn't refresh \(firstFailed.title)"))
            } else {
                failureNotes.append(String(localized: "\(newlyFailedRSS.count) feeds failed"))
            }
        }
        if gmailFailed {
            failureNotes.append(String(localized: "Gmail sync failed"))
        }
        if forwardingFailed && !hasRSS && (!hasGmail || followedSenders.isEmpty) {
            failureNotes.append(String(localized: "couldn't check forwarded newsletters"))
        }

        if gmailSessionExpired {
            showStatusToast(
                totalAdded > 0
                    ? String(localized: "\(totalAdded) new added · Gmail session expired")
                    : String(localized: "Gmail session expired"),
                actionTitle: String(localized: "Reconnect"),
                action: {
                    store.sourceAddCoordinator.presentGmailConnectionManagement(from: .inboxExpiredBanner)
                }
            )
        } else if totalAdded > 0 && !failureNotes.isEmpty {
            let failureSummary = failureNotes.formatted(.list(type: .and))
            showStatusToast(String(localized: "\(totalAdded) new articles added · \(failureSummary)"))
        } else if totalAdded > 0 {
            showStatusToast(String(localized: "\(totalAdded) new articles added"))
        } else if !failureNotes.isEmpty {
            let summary = failureNotes.joined(separator: " · ")
            showStatusToast(summary.prefix(1).uppercased() + summary.dropFirst())
        } else if hasGmail && followedSenders.isEmpty && !hasRSS {
            showStatusToast(String(localized: "Up to date · Follow senders in Gmail Sync"))
        } else {
            showStatusToast(String(localized: "Up to date"))
        }
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        editMode = .inactive
    }

    private func showStatusToast(
        _ message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        withAnimation(.easeInOut(duration: 0.2)) {
            statusToastMessage = message
            statusToastActionTitle = actionTitle
            statusToastAction = action
        }
        let duration: Duration = actionTitle != nil ? .seconds(4.5) : .seconds(2.4)
        Task { @MainActor in
            try? await Task.sleep(for: duration)
            withAnimation(.easeInOut(duration: 0.2)) {
                if statusToastMessage == message {
                    statusToastMessage = nil
                    statusToastActionTitle = nil
                    statusToastAction = nil
                }
            }
        }
    }
}

// MARK: - Inbox Row View (with relative age e.g. "18h ago", "3d ago")

private struct InboxArticleRowView: View {
    let item: LibraryItemViewModel
    let previewStyle: ListPreviewStyle

    private var isInProgress: Bool {
        item.progressRatio > 0.05 && item.progressRatio < 0.95
    }

    private var publisherDisplay: String {
        item.effectiveBylineDisplay
    }

    private var readingTimeLabel: String {
        let minutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(minutes) * (1.0 - item.progressRatio))))
            return String(localized: "\(remaining) min left")
        }
        return String(localized: "\(minutes) min")
    }

    var body: some View {
        let imageDescriptor = ArticleEditorialMetadata.rowImageDescriptor(for: item)
        let excerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: imageDescriptor,
                artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                size: 40,
                cornerRadius: 8
            )
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.title)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    if item.accessState == .paywallPreview {
                        Spacer(minLength: 4)
                        Image(systemName: "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Subscription article")
                    }
                }

                if previewStyle == .summary && !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 5) {
                    if item.progressRatio >= 0.95 {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Read")
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    } else if isInProgress {
                        ZStack {
                            Circle()
                                .stroke(Color.secondary.opacity(0.28), lineWidth: 1.75)
                            Circle()
                                .trim(from: 0, to: item.progressRatio)
                                .stroke(Color.primary, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 12, height: 12)
                        .accessibilityLabel("\(Int(item.progressRatio * 100))% read")
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }

                    if item.sourceType == .youtube {
                        Image("BrandYouTube")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 16, height: 16)
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }

                    if !publisherDisplay.isEmpty {
                        Text(publisherDisplay)
                            .lineLimit(1)
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.inboxBucketLabel(for: item.publishedAt ?? item.savedAt))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()
                    if item.shouldDisplayReadingTime {
                        Text(verbatim: "·")
                            .accessibilityHidden(true)
                        Text(readingTimeLabel)
                            .lineLimit(1)
                            .layoutPriority(1)
                            .fixedSize()
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 1)

                if !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
                        }

                        if item.tags.count > 3 {
                            TagOverflowBadge(count: item.tags.count - 3)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Tag Overflow Badge

struct TagOverflowBadge: View {
    let count: Int

    var body: some View {
        Text(verbatim: "+\(count)")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityLabel("\(count) more tags")
    }
}


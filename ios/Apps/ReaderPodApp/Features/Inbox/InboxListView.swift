import OSLog
import ReaderPodCore
import SwiftUI
import UIKit

/// Calm, Matter-style vertical Inbox for newly fetched subscriptions, newsletters, and followed writers.
/// Matches Figma 04A (`28:306`): bold 20pt section headers (`Today`, `Yesterday`, `This week`, `Earlier`),
/// relative age metadata (`18h ago`, `3d ago`), dismissible Gmail sync complete banner,
/// `+` popover (`Add Newsletters > Connect Gmail / Via Forwarding`, `Add Feeds`),
/// dark `Sync your newsletters` mosaic screen, `Manage Gmail Sync` progress/connected/disconnect sheet,
/// `Forward newsletters to your ReaderPod email` sheet, and minimal empty state.
public struct InboxListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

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
    @State private var gmailHealth: GmailConnectionHealth = IntegrationsService.gmailConnectionHealth
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""
    @State private var isConfirmingBulkDelete: Bool = false
    @State private var isConfirmingMarkAllRead: Bool = false
    @State private var pendingInboxRead: ReaderPodAppStore.InboxReadSelection?
    @State private var readSelectionChanged = false
    @State private var isRefreshingInbox: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "InboxListView")

    @State private var statusToastMessage: String?
    @State private var statusToastActionTitle: String?
    @State private var statusToastAction: (() -> Void)?

    private var hasBottomInsetContent: Bool {
        statusToastMessage != nil || store.undoSnapshot != nil || isBulkSelecting
    }

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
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
        visibleItems.filter { !$0.isCompleted }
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
            buckets.append(DateBucket(id: "today", title: "Today", items: today))
        }
        if !yesterday.isEmpty {
            buckets.append(DateBucket(id: "yesterday", title: "Yesterday", items: yesterday))
        }
        if !thisWeek.isEmpty {
            buckets.append(DateBucket(id: "this-week", title: "This week", items: thisWeek))
        }
        if !earlier.isEmpty {
            buckets.append(DateBucket(id: "earlier", title: "Earlier", items: earlier))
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
                        VStack(spacing: 0) {
                            if gmailHealth == .sessionExpired {
                                gmailSessionExpiredBanner
                                    .padding(.horizontal, 16)
                                    .padding(.top, 8)
                            }
                            minimalEmptyState
                                .containerRelativeFrame(.vertical)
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
                                        let isRead = item.isCompleted
                                        let readSelection = store.readSelection(item)
                                        rowContainer(for: item)
                                            .listRowBackground(surfaceBackground)
                                            .listRowSeparator(.hidden)
                                            .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                                            .contextMenu {
                                                Button {
                                                    store.moveItem(item.id, to: .queue)
                                                } label: {
                                                    Label("Move to Queue", systemImage: "square.3.layers.3d.top.filled")
                                                }
                                                Button {
                                                    if !store.toggleReadStatus(readSelection) { readSelectionChanged = true }
                                                } label: {
                                                    Label(
                                                        isRead ? "Mark as Unread" : "Mark as Read",
                                                        systemImage: isRead ? "envelope.badge" : "checkmark.circle"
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
                                                    Label("Queue", systemImage: "square.3.layers.3d.top.filled")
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
                    .environment(\.editMode, $editMode)
                }
            }
        }
        .navigationDestination(item: $activeReaderItem) { item in
            ReaderContentDestination(item: item, store: store)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
        .navigationDestination(isPresented: $isPushingFollowing) {
            SubscriptionsView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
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
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        if usesSplitDetailSelection {
                            store.selectedSidebarDestination = .subscriptions
                        } else {
                            isPushingFollowing = true
                        }
                    } label: {
                        Label("Following", systemImage: "dot.radiowaves.up.forward")
                    }
                    .accessibilityLabel("Following")
                    .accessibilityIdentifier("inbox.toolbar.followingButton")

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

                    Menu {
                        Button {
                            activeSheet = .filterPopover
                        } label: {
                            Label("Filter Inbox", systemImage: "line.3.horizontal.decrease")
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
                            guard let selection = store.inboxReadSelection(unreadInboxItems) else {
                                readSelectionChanged = true
                                return
                            }
                            pendingInboxRead = selection
                            isConfirmingMarkAllRead = true
                        } label: {
                            Label("Mark All as Read", systemImage: "envelope.open")
                        }
                        .disabled(unreadInboxItems.isEmpty)
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .accessibilityLabel("Inbox filter and selection options")
                    .accessibilityIdentifier("inbox.toolbar.moreButton")
                }

                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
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
            "Delete \(selectedIDs.count) \(selectedIDs.count == 1 ? "item" : "items")?",
            isPresented: $isConfirmingBulkDelete,
            titleVisibility: .visible
        ) {
            Button("Delete \(selectedIDs.count) \(selectedIDs.count == 1 ? "Item" : "Items")", role: .destructive) {
                store.bulkDelete(selectedIDs)
                exitBulkSelect()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Selected items will be removed from your library. You can still undo immediately afterward.")
        }
        .onChange(of: store.relatedSession?.epoch) { _, _ in
            isConfirmingMarkAllRead = false
            pendingInboxRead = nil
            readSelectionChanged = false
            isConfirmingBulkDelete = false
            activeReaderItem = nil
            if isBulkSelecting { exitBulkSelect() }
        }
        .alert("Mark All as Read?", isPresented: $isConfirmingMarkAllRead, presenting: pendingInboxRead) { choice in
            Button("Mark All as Read") {
                markAllVisibleUnreadAsRead(choice, archiveAfter: false)
            }
            Button("Mark Read & Archive") {
                markAllVisibleUnreadAsRead(choice, archiveAfter: true)
            }
            Button("Cancel", role: .cancel) { pendingInboxRead = nil }
        } message: { choice in
            let count = choice.count
            Text("Mark \(count) unread \(count == 1 ? "item" : "items") in the current Inbox view as read?")
        }
        .alert("Read Status Not Updated", isPresented: $readSelectionChanged) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Refresh the Inbox and review the current items before trying again.")
        }
    }

    // MARK: - Active Filter Chips

    private var activeFilterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if store.inboxFilter.readStatus != .all {
                    removableFilterChip(store.inboxFilter.readStatus == .read ? "Read" : store.inboxFilter.readStatus.label) {
                        store.inboxFilter.readStatus = .all
                    }
                }
                if let maxMin = store.inboxFilter.maxMinutes {
                    removableFilterChip(maxMin <= 5 ? "Quick read" : "Under \(maxMin) min") {
                        store.inboxFilter.maxMinutes = nil
                    }
                }
                if store.inboxFilter.oldieOnly {
                    removableFilterChip("Older") {
                        store.inboxFilter.oldieOnly = false
                    }
                }
                if store.inboxFilter.noTagsOnly {
                    removableFilterChip("No tags") {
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
                    removableFilterChip("Favorites") {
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

    private var minimalEmptyState: some View {
        VStack(spacing: DesignTokens.Spacing.lg) {
            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(store.inboxFilter.isActive ? "No Matching Items" : "Inbox is Empty")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)

                if !store.inboxFilter.isActive {
                    Text("Follow writers, newsletters, or RSS feeds to receive new issues here.")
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
                        Text("Add Feeds & Writers")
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

                Text("\(bucket.items.count)")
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
                        Label("Move All to Queue", systemImage: "square.3.layers.3d.top.filled")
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
                InboxArticleRowView(player: store.audioPlayer, item: item, previewStyle: store.previewStyle, confirmedLink: store.isConfirmedLibraryLink(item))
            } else {
                Button {
                    store.selectedArticleID = item.id
                } label: {
                    InboxArticleRowView(player: store.audioPlayer, item: item, previewStyle: store.previewStyle, confirmedLink: store.isConfirmedLibraryLink(item))
                }
                .buttonStyle(.plain)
            }
        } else {
            if isBulkSelecting {
                InboxArticleRowView(player: store.audioPlayer, item: item, previewStyle: store.previewStyle, confirmedLink: store.isConfirmedLibraryLink(item))
            } else {
                Button {
                    activeReaderItem = item
                } label: {
                    InboxArticleRowView(player: store.audioPlayer, item: item, previewStyle: store.previewStyle, confirmedLink: store.isConfirmedLibraryLink(item))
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
            return selectedIDs.isEmpty ? "Select items" : "\(selectedIDs.count) selected"
        }
        return "Inbox"
    }

    private func sourceTypeChipLabel(for sourceType: SourceType) -> String {
        switch sourceType {
        case .web: return "Web Articles"
        case .xPost: return "X Posts"
        case .xArticle: return "X Articles"
        case .wechat: return "WeChat"
        case .newsletter: return "Newsletter"
        case .pdf: return "PDF"
        case .epub: return "EPUB"
        case .youtube: return "YouTube"
        case .podcast: return "Podcasts"
        }
    }

    private func markAllVisibleUnreadAsRead(
        _ approved: ReaderPodAppStore.InboxReadSelection, archiveAfter: Bool
    ) {
        pendingInboxRead = nil
        guard store.confirmInboxRead(approved, visibleUnread: unreadInboxItems, archiveAfter: archiveAfter) else {
            readSelectionChanged = true
            return
        }
        if store.isAuthenticated {
            showStatusToast("Syncing read status…")
        } else if !archiveAfter {
            let count = approved.count
            showStatusToast("Marked \(count) \(count == 1 ? "item" : "items") as read")
        }
    }

    @MainActor
    private func handlePullToRefresh() async {
        guard !isRefreshingInbox && !store.isRefreshingFeeds else { return }
        isRefreshingInbox = true
        defer { isRefreshingInbox = false }

        let restoredLibrary = await store.refreshLibrary(forceInventory: true)
        let activeSubs = store.subscriptions.filter { $0.status != .paused }
        let hasRSS = !activeSubs.isEmpty
        let hasGmail = IntegrationsService.hasGmailCredentials()
        let followedSenders = hasGmail ? Array(GmailFollowedSendersStore.loadCurrent()) : []
        let forwardingAddress = store.newsletterForwardingAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasForwarding = !forwardingAddress.isEmpty

        guard hasRSS || hasGmail || hasForwarding else {
            if restoredLibrary { return }
            showStatusToast("Add a feed or connect newsletters to receive articles")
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
                Self.logger.error("Inbox Gmail pull-to-refresh failed: \(error.localizedDescription, privacy: .private)")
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
                Self.logger.error("Inbox forwarding pull-to-refresh failed: \(error.localizedDescription, privacy: .private)")
            }
        }

        let totalAdded = rssAdded + gmailAdded + forwardingAdded
        var failureNotes: [String] = []
        if !newlyFailedRSS.isEmpty {
            if newlyFailedRSS.count == 1, let firstFailed = newlyFailedRSS.first {
                failureNotes.append("couldn't refresh \(firstFailed.title)")
            } else {
                failureNotes.append("\(newlyFailedRSS.count) feeds failed")
            }
        }
        if gmailFailed {
            failureNotes.append("Gmail sync failed")
        }
        if forwardingFailed && !hasRSS && (!hasGmail || followedSenders.isEmpty) {
            failureNotes.append("couldn't check forwarded newsletters")
        }

        if gmailSessionExpired {
            showStatusToast(
                totalAdded > 0 ? "\(totalAdded) new added · Gmail session expired" : "Gmail session expired",
                actionTitle: "Reconnect",
                action: {
                    store.sourceAddCoordinator.presentGmailConnectionManagement(from: .inboxExpiredBanner)
                }
            )
        } else if totalAdded > 0 && !failureNotes.isEmpty {
            showStatusToast("\(totalAdded) new \(totalAdded == 1 ? "article" : "articles") added · \(failureNotes.joined(separator: ", "))")
        } else if totalAdded > 0 {
            showStatusToast("\(totalAdded) new \(totalAdded == 1 ? "article" : "articles") added")
        } else if !failureNotes.isEmpty {
            let summary = failureNotes.joined(separator: " · ")
            showStatusToast(summary.prefix(1).uppercased() + summary.dropFirst())
        } else if hasGmail && followedSenders.isEmpty && !hasRSS {
            showStatusToast("Up to date · Follow senders in Gmail Sync")
        } else {
            showStatusToast("Up to date")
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
    let player: AudioPlayerController
    let item: LibraryItemViewModel
    let previewStyle: ListPreviewStyle
    let confirmedLink: Bool

    private var isInProgress: Bool {
        item.readingStatus == .inProgress
    }

    private var publisherDisplay: String {
        item.effectiveBylineDisplay
    }

    private var readingTimeLabel: String {
        let minutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(minutes) * (1.0 - item.visibleReadingRatio))))
            return "\(remaining) min left"
        }
        return "\(minutes) min"
    }

    var body: some View {
        let imageDescriptor = ArticleEditorialMetadata.rowImageDescriptor(for: item)
        let excerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: imageDescriptor,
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
                    if item.isCompleted {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Read")
                        Text("·")
                            .accessibilityHidden(true)
                    } else if isInProgress {
                        ZStack {
                            Circle()
                                .stroke(Color.secondary.opacity(0.28), lineWidth: 1.75)
                            Circle()
                                .trim(from: 0, to: item.visibleReadingRatio)
                                .stroke(Color.primary, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                        }
                        .frame(width: 12, height: 12)
                        .accessibilityLabel("\(Int(item.visibleReadingRatio * 100))% read")
                        Text("·")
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
                        Text("·")
                            .accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.inboxBucketLabel(for: item.publishedAt ?? item.savedAt))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()
                    if let media = item.mediaStateLabel(player, confirmedLink: confirmedLink) {
                        Text(media).fixedSize(horizontal: false, vertical: true)
                    }
                    if item.shouldDisplayReadingTime {
                        Text("·")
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
        Text("+\(count)")
            .font(.caption2.weight(.semibold).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .accessibilityLabel("\(count) more tags")
    }
}

// MARK: - Gmail Sync Complete Banner (Figma 32:4221)

struct GmailSyncCompleteBanner: View {
    let newsletterCount: Int
    let onManage: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text("Newsletters synced")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Spacer()

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Gmail sync banner")
            }

            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(red: 0.87, green: 0.27, blue: 0.34))
                        .frame(width: 40, height: 40)

                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                }

                Text("\(newsletterCount) \(newsletterCount == 1 ? "newsletter" : "newsletters")")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer()

                Button(action: onManage) {
                    Text("Manage")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 16)
                        .frame(height: 36)
                        .background(Color.primary, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(
            colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.1 : 0.05), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 10, y: 3)
    }
}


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

    private var isBulkSelecting: Bool { editMode.isEditing }
    @State private var isShowingFilterPopover: Bool = false
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""
    @State private var isConfirmingBulkDelete: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    @State private var isShowingGmailComingSoonAlert: Bool = false
    @State private var isShowingForwardNewsletters: Bool = false
    @State private var statusToastMessage: String?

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
                        minimalEmptyState
                            .containerRelativeFrame(.vertical)
                    }
                    .refreshable {
                        await handlePullToRefresh()
                    }
                } else {
                    List(selection: $selectedIDs) {
                        if store.inboxFilter.isActive && !isBulkSelecting {
                            Section {
                                activeFilterChipsRow
                                    .listRowBackground(surfaceBackground)
                                    .listRowSeparator(.hidden)
                                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                            }
                            .listSectionSeparator(.hidden)
                        }

                        if visibleItems.isEmpty {
                            Section {
                                minimalEmptyState
                                    .frame(maxWidth: .infinity, minHeight: 320)
                                    .listRowBackground(surfaceBackground)
                                    .listRowSeparator(.hidden)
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
                                                    store.setReadStatus(itemID: item.id, isRead: !isRead)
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
                                                Button(role: .destructive) {
                                                    store.deleteItem(item.id)
                                                } label: {
                                                    Label("Delete", systemImage: "trash")
                                                }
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
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store)
            } else {
                ArticleReaderView(item: item, store: store)
            }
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
                        HStack(spacing: 8) {
                            Text(statusToastMessage)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .readerPodGlassCapsule(prominent: false, interactive: false)
                        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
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
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    Text(inboxHeaderTitle)
                        .font(.system(size: isBulkSelecting ? 24 : 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Text(inboxHeaderTitle)
                        .font(.system(size: isBulkSelecting ? 24 : 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
            }
            if isBulkSelecting {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    let allSelected = !visibleItems.isEmpty && selectedIDs.count == visibleItems.count
                    Button {
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(visibleItems.map(\.id))
                        }
                    } label: {
                        Text(allSelected ? "Deselect" : "All")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(visibleItems.isEmpty)

                    Button("Done") {
                        exitBulkSelect()
                    }
                    .fontWeight(.semibold)
                }
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Menu {
                            Button {
                                isShowingGmailComingSoonAlert = true
                            } label: {
                                Label {
                                    Text("Connect Gmail")
                                } icon: {
                                    Image("BrandGmail")
                                }
                            }

                            Button {
                                isShowingForwardNewsletters = true
                            } label: {
                                Label("Via Forwarding", systemImage: "arrowshape.turn.up.right")
                            }
                        } label: {
                            Label("Add Newsletters", systemImage: "list.bullet.rectangle")
                        }

                        Button {
                            store.isPresentingSubscriptions = true
                        } label: {
                            Label("Add Feeds", systemImage: "dot.radiowaves.up.forward")
                        }
                    } label: {
                        Label("Add Sources", systemImage: "plus")
                    }
                    .accessibilityLabel("Add newsletters or feeds")
                }

                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.isPresentingSubscriptions = true
                    } label: {
                        Label("Following", systemImage: "square.grid.2x2")
                    }
                    .accessibilityLabel("Following and feeds")
                }

                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            isShowingFilterPopover = true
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
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                    .accessibilityLabel("Inbox filter and selection options")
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
        .sheet(isPresented: $isShowingFilterPopover) {
            LibraryFilterPopover(
                sort: .constant(.publishDate),
                previewStyle: $store.previewStyle,
                filter: $store.inboxFilter,
                availableTags: store.allTags,
                showSortOptions: false
            )
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $isShowingForwardNewsletters) {
            ForwardNewslettersView(forwardingAddress: store.newsletterForwardingAddress)
        }
        .alert("Gmail Sync Coming Soon", isPresented: $isShowingGmailComingSoonAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Direct Gmail OAuth newsletter sync is rolling out soon. In the meantime, you can subscribe to newsletters via RSS/Feed URL or email forwarding today.")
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
                    removableFilterChip("Oldie") {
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
        VStack(spacing: 16) {
            Text(store.inboxFilter.isActive ? "No matching items" : "Your inbox is empty")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.secondary)

            if store.inboxFilter.isActive {
                Button {
                    store.inboxFilter.reset()
                } label: {
                    Text("Clear filters")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 20)
                        .frame(height: 44)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    store.isPresentingSubscriptions = true
                } label: {
                    Text("Add sources")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 20)
                        .frame(height: 44)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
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

                    Divider()

                    Button {
                        isShowingFilterPopover = true
                    } label: {
                        Label("Filter Inbox", systemImage: "line.3.horizontal.decrease")
                    }

                    Button {
                        editMode = .active
                    } label: {
                        Label("Select Items", systemImage: "checkmark.circle")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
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
        case .youtube: return "YouTube"
        case .podcast: return "Podcasts"
        }
    }

    @MainActor
    private func handlePullToRefresh() async {
        let activeSubs = store.subscriptions.filter { $0.status != .paused }
        guard !activeSubs.isEmpty else {
            showStatusToast("Add a feed to receive articles")
            return
        }
        let priorFailures = Dictionary(uniqueKeysWithValues: store.subscriptions.map { ($0.id, $0.consecutiveFailures) })
        let added = await store.refreshAllRSSFeeds()
        let newlyFailed = store.subscriptions.filter { sub in
            sub.consecutiveFailures > (priorFailures[sub.id] ?? 0)
        }
        if added > 0 && !newlyFailed.isEmpty {
            showStatusToast("Fetched \(added) new · \(newlyFailed.count) \(newlyFailed.count == 1 ? "feed" : "feeds") failed")
        } else if added > 0 {
            showStatusToast("Fetched \(added) new \(added == 1 ? "article" : "articles")")
        } else if let firstFailed = newlyFailed.first {
            if newlyFailed.count == 1 {
                showStatusToast("Couldn't refresh \(firstFailed.title)")
            } else {
                showStatusToast("Couldn't refresh \(newlyFailed.count) feeds")
            }
        } else {
            showStatusToast("Inbox is up to date")
        }
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        editMode = .inactive
    }

    private func showStatusToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            statusToastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation(.easeInOut(duration: 0.2)) {
                if statusToastMessage == message {
                    statusToastMessage = nil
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
        let trimmedAuthors = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAuthors.isEmpty {
            return trimmedAuthors
        }
        return item.sourceDomain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "www.", with: "")
    }

    private var readingTimeLabel: String {
        let minutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(minutes) * (1.0 - item.progressRatio))))
            return "\(remaining) min left"
        }
        return "\(minutes) min"
    }

    var body: some View {
        let artwork = ArticleEditorialMetadata.rowArtwork(for: item)
        let excerpt = ArticleEditorialMetadata.displayExcerpt(for: item)
        HStack(alignment: .top, spacing: 12) {
            SourceFaviconView(
                domain: item.sourceDomain,
                fallbackTitle: item.authorsDisplay.isEmpty ? item.title : item.authorsDisplay,
                artworkURL: artwork.url,
                size: 40,
                cornerRadius: 8,
                isCircular: false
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
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Preview only")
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
                        Text("·")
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
                    Text("·")
                        .accessibilityHidden(true)
                    Text(readingTimeLabel)
                        .lineLimit(1)
                        .layoutPriority(1)
                        .fixedSize()
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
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

                Text("Gmail sync complete")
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
                        .contentShape(Capsule())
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


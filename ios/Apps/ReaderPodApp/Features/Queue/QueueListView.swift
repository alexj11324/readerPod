import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Calm, Matter-style vertical reading queue aligned 1:1 with Figma 02A, 02B, and 02C:
/// Get Started checklist card, removable active sort/filter/tag chips, single-line rows with
/// publish date / read checkmark / tag pills / star & highlight badges, native Save Link alert,
/// Tags half-sheet, Import a library sheet, Desktop/Phone save modals,
/// and bulk selection for library actions.
public struct QueueListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    private enum QueueSegment: String, CaseIterable, Identifiable {
        case unread = "Unread"
        case read = "Read"

        var id: String { rawValue }
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedSegment: QueueSegment = .unread
    @State private var isShowingArchive: Bool = false
    @State private var editMode: EditMode = .inactive
    @State private var selectedIDs: Set<String> = []

    private enum QueueActiveSheet: Identifiable {
        case tags
        case editTags(LibraryItemViewModel)
        case importLibrary
        case phoneSetup
        case desktopSetup

        var id: String {
            switch self {
            case .tags:
                return "tags"
            case .editTags(let item):
                return "editTags-\(item.id)"
            case .importLibrary:
                return "importLibrary"
            case .phoneSetup:
                return "phoneSetup"
            case .desktopSetup:
                return "desktopSetup"
            }
        }
    }

    private var isBulkSelecting: Bool { editMode.isEditing }
    @State private var activeSheet: QueueActiveSheet? = nil
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""
    @State private var isConfirmingBulkDelete: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var visibleItems: [LibraryItemViewModel] {
        let base = store.filteredItems(for: .queue, filter: store.queueFilter, sort: store.queueSort)
        switch selectedSegment {
        case .unread:
            return base.filter { !$0.isCompleted }
        case .read:
            return base.filter { $0.isCompleted }
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var hasActiveChips: Bool {
        store.queueSort != .manual || store.queueFilter.isActive
    }

    private func highlightCount(for item: LibraryItemViewModel) -> Int {
        store.annotationCount(for: item.id)
    }

    public var body: some View {
        let items = visibleItems
        ZStack {
            surfaceBackground.ignoresSafeArea()

            queueListContent(items: items)
        }
        .navigationDestination(item: $activeReaderItem) { item in
            ReaderContentDestination(item: item, store: store)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
        .navigationDestination(isPresented: $isShowingArchive) {
            ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let undo = store.undoSnapshot {
                    UndoToastBar(
                        message: undo.actionLabel,
                        onUndo: { store.performUndo() },
                        onDismiss: { store.dismissUndo() }
                    )
                } else if store.isAddingArticleToastVisible {
                    DarkStatusToast(message: "Saving to Queue…")
                }

                if isBulkSelecting {
                    BulkActionToolbar(
                        selectedCount: selectedIDs.count,
                        showMoveToQueue: false,
                        onMoveToQueue: {},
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
                } else if !store.isProEntitled && store.trialDaysRemaining > 0 {
                    proTrialPill
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .navigationTitle(isBulkSelecting ? headerTitle : "Queue")
        .navigationBarTitleDisplayMode(isBulkSelecting ? .inline : .large)
        .toolbarVisibility(isBulkSelecting ? .hidden : .automatic, for: .tabBar)
        .toolbar {
            if isBulkSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    let allSelected = !items.isEmpty && selectedIDs.count == items.count
                    Button {
                        if allSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(items.map(\.id))
                        }
                    } label: {
                        Text(allSelected ? "Deselect All" : "Select All")
                            .font(.subheadline.weight(.semibold))
                    }
                    .disabled(items.isEmpty)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        exitBulkSelect()
                    }
                }
            } else {
                if !usesSplitDetailSelection {
                    // The split view already exposes its own Save Link toolbar item.
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            store.isPresentingSaveLinkSheet = true
                        } label: {
                            Label("Save Link", systemImage: "plus")
                        }
                        .accessibilityIdentifier("queue.saveLink")
                        .accessibilityHint("Enter a link to add it to your Queue.")
                    }
                }

                ToolbarItem(placement: .principal) {
                    Picker("Queue View", selection: $selectedSegment) {
                        ForEach(QueueSegment.allCases) { segment in
                            Text(segment.rawValue).tag(segment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 176)
                    .accessibilityIdentifier("queue.segment.picker")
                    .accessibilityLabel("Switch between Unread and Read")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    MatterOverflowMenu(
                        store: store,
                        filter: $store.queueFilter,
                        sort: $store.queueSort,
                        showSortOptions: true,
                        showReadStatusFilters: false,
                        canSelectItems: !items.isEmpty,
                        onOpenFromPhone: { activeSheet = .phoneSetup },
                        onOpenFromComputer: { activeSheet = .desktopSetup },
                        onOpenTags: { activeSheet = .tags },
                        onOpenImport: { activeSheet = .importLibrary },
                        onOpenArchive: { isShowingArchive = true },
                        onStartSelect: { editMode = .active }
                    )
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
        .onChange(of: store.relatedSession?.epoch) { _, _ in
            activeSheet = nil
            activeReaderItem = nil
            exitBulkSelect()
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .tags:
                QueueTagsSheet(
                    availableTags: store.allTags,
                    selectedTag: $store.queueFilter.tag,
                    noTagsOnly: $store.queueFilter.noTagsOnly
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .editTags(let item):
                AddTagsSheetView(
                    itemTitle: item.title,
                    existingTags: item.tags,
                    suggestedTags: store.allTags,
                    onSave: { updatedTags in
                        store.setTags(updatedTags, for: item.id)
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .importLibrary:
                ImportLibrarySheet(store: store)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            case .phoneSetup:
                SetUpLinkSavingSheet(
                    onCompleted: {
                        store.hasEnabledSaveFromPhone = true
                        activeSheet = nil
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            case .desktopSetup:
                SaveFromDesktopSheet(
                    onCompleted: {
                        activeSheet = nil
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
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
            Text("Selected items and any notes or highlights attached to them will be removed from your library. If Undo appears, use it right away.")
        }
    }

    private var headerTitle: String {
        if isBulkSelecting {
            return selectedIDs.isEmpty ? "Select items" : "\(selectedIDs.count) selected"
        }
        return selectedSegment.rawValue
    }

    private var emptyStateTitle: String {
        if store.queueFilter.isActive {
            return "No items match your filters"
        }
        switch selectedSegment {
        case .unread: return "You're all caught up"
        case .read: return "No items marked as read"
        }
    }

    // MARK: - Queue List Content

    @ViewBuilder
    private func discoverLinkAction(
        _ choice: DiscoverLinkChoice, item: LibraryItemViewModel, epoch: UUID
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title).font(.headline)
            Text(choice.isRetry
                 ? "The link save hasn’t been confirmed. Retry checks the same request."
                 : "Only the publisher link can sync. No article copy will be saved.")
                .font(.subheadline).foregroundStyle(.secondary)
            Button(choice.isRetry ? "Retry Link Save" : "Save Link Only") {
                Task { await store.confirmDiscoverLink(choice, epoch: epoch) }
            }
            .buttonStyle(.bordered)
            .accessibilityHint(Text("Saves a link to \(item.title), not the article."))
            .accessibilityIdentifier("queue.discoverLinkOnly")
            .disabled(store.discoverSaveSyncBusy || store.isOfflineMode)
        }
        .listRowBackground(surfaceBackground)
        .selectionDisabled(true)
    }

    @ViewBuilder
    private func queueListContent(items: [LibraryItemViewModel]) -> some View {
        let epoch = store.relatedSession?.epoch
        List(selection: $selectedIDs) {
            if store.hasUnverifiedDeviceSaves, !isBulkSelecting {
                Label {
                    Text("Some older saves have no verified owner and remain hidden. Save the original link or file again on this device.")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "lock")
                }
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("queue.unverifiedSaves")
                .listRowSeparator(.hidden)
                .selectionDisabled(true)
            }

            if !isBulkSelecting, let epoch = store.readingEpoch {
                ForEach(store.discoverLinkChoices) { choice in
                    if let item = items.first(where: { $0.id == choice.id }),
                       choice.belongs(to: store.signedReadingOwner), store.isVisibleLibraryItem(item) {
                        discoverLinkAction(choice, item: item, epoch: epoch)
                    }
                }
            }

            if let notice = store.discoverSaveNotice, !isBulkSelecting {
                VStack(alignment: .leading, spacing: 8) {
                    Text(notice).font(.subheadline).foregroundStyle(.secondary)
                    if store.discoverSaveCanRetry {
                        Button("Retry Discover saves") {
                            Task { await store.refreshLibrary(forceInventory: true, retryDiscoverSaves: true) }
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.discoverSaveSyncBusy || store.isOfflineMode)
                    }
                }
                .listRowBackground(surfaceBackground)
                .selectionDisabled(true)
            }
            if hasActiveChips && !isBulkSelecting {
                activeFilterChipsRow
                    .listRowBackground(surfaceBackground)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                    .selectionDisabled(true)
            }

            if !store.isGetStartedDismissed && !isBulkSelecting && !hasActiveChips && selectedSegment == .unread {
                GetStartedChecklistCard(
                    phoneCompleted: store.hasEnabledSaveFromPhone,
                    onEnablePhone: { activeSheet = .phoneSetup },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            store.isGetStartedDismissed = true
                        }
                    }
                )
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
                .selectionDisabled(true)
            }

            if items.isEmpty {
                VStack(spacing: 12) {
                    Text(emptyStateTitle)
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    if store.queueFilter.isActive {
                        Button("Clear Filters") {
                            store.queueFilter.reset()
                        }
                        .buttonStyle(.bordered)
                    } else if selectedSegment == .unread {
                        Button {
                            store.isPresentingSaveLinkSheet = true
                        } label: {
                            Text("Save a Link")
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
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .selectionDisabled(true)
            } else {
                ForEach(items) { item in
                    let selection = ReaderPodAppStore.QueueSelection(item, epoch: epoch)
                    rowContainer(for: item, selection: selection)
                        .tag(item.id)
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            let isRead = item.isCompleted
                            let snapshot = selection?.identity.epoch == store.relatedSession?.epoch ? store.readSelection(item) : nil
                            Button {
                                store.toggleReadStatus(snapshot)
                            } label: {
                                Label(
                                    isRead ? "Unread" : "Read",
                                    systemImage: isRead ? "envelope.badge" : "checkmark.circle"
                                )
                            }
                            .disabled(snapshot == nil)
                            .tint(.blue)

                            Button {
                                store.performQueueCommand(.pin, on: selection)
                            } label: {
                                Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
                            }
                            .tint(.orange)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button {
                                store.performQueueCommand(.archive, on: selection)
                            } label: {
                                Label("Archive", systemImage: "archivebox")
                            }
                            .tint(.indigo)

                            Button(role: .destructive) {
                                store.performQueueCommand(.delete, on: selection)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(DesignTokens.Colors.destructive)
                        }
                }
                .onMove(perform: (items.count > 1 && store.queueSort == .manual && !isBulkSelecting) ? { handleMove(from: $0, to: $1) } : nil)
            }
        }
        // Let List arbitrate activation, multi-selection, drag and long press.
        // A Button competing with the cell's context interaction could push a
        // reader beneath its menu when the finger was released.
        .contextMenu(forSelectionType: String.self) { ids in
            if !isBulkSelecting, ids.count == 1, let id = ids.first,
               let item = items.first(where: { $0.id == id }) {
                rowActions(item, selection: .init(item, epoch: epoch))
            }
        } primaryAction: { ids in
            guard ids.count == 1, let id = ids.first,
                  let item = items.first(where: { $0.id == id }) else { return }
            openQueueItem(.init(item, epoch: epoch))
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(surfaceBackground)
        .refreshable {
            await store.refreshFromCloud(retryDiscoverSaves: store.discoverSaveCanRetry)
        }
        .readerPodSoftScrollEdges()
        .environment(\.editMode, $editMode)
    }

    // MARK: - Active Filter / Sort / Tag Chips (Figma 30:997, 30:1331, 30:1595)

    private var activeFilterChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if let sortLabel = store.queueSort.activeChipLabel {
                    removableChip(sortLabel) {
                        store.queueSort = .manual
                    }
                }
                if store.queueFilter.readStatus != .all {
                    removableChip(store.queueFilter.readStatus == .read ? "Read" : store.queueFilter.readStatus.label) {
                        store.queueFilter.readStatus = .all
                    }
                }
                if let maxMin = store.queueFilter.maxMinutes {
                    removableChip(maxMin <= 5 ? "Under 5 Min" : "Under \(maxMin) Min") {
                        store.queueFilter.maxMinutes = nil
                    }
                }
                if store.queueFilter.oldieOnly {
                    removableChip("Older Saves") {
                        store.queueFilter.oldieOnly = false
                    }
                }
                if store.queueFilter.noTagsOnly {
                    removableChip("Untagged") {
                        store.queueFilter.noTagsOnly = false
                    }
                }
                if let tag = store.queueFilter.tag {
                    removableChip(tag) {
                        store.queueFilter.tag = nil
                    }
                }
                if let category = store.queueFilter.contentCategory {
                    removableChip(category.label) {
                        store.queueFilter.contentCategory = nil
                    }
                }
                if store.queueFilter.favoritesOnly {
                    removableChip("Favorites") {
                        store.queueFilter.favoritesOnly = false
                    }
                }
            }
        }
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

    private func removableChip(_ title: String, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.footnote.weight(.medium))
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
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

    private var proTrialPill: some View {
        Button {
            store.isPresentingProPaywall = true
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(Color(red: 0.62, green: 0.36, blue: 0.94))
                    .frame(width: 7, height: 7)
                Text(
                    store.trialDaysRemaining == 1
                        ? "1 day left in Pro trial"
                        : "\(store.trialDaysRemaining) days left in Pro trial"
                )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .readerPodGlassCapsule(prominent: false)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openQueueItem(_ selection: ReaderPodAppStore.QueueSelection?) {
        guard !isBulkSelecting, let item = store.currentQueueItem(selection) else { return }
        if usesSplitDetailSelection { store.selectedArticleID = item.id }
        else { activeReaderItem = item }
    }

    @ViewBuilder
    private func rowActions(
        _ item: LibraryItemViewModel, selection: ReaderPodAppStore.QueueSelection?
    ) -> some View {
        let isRead = item.isCompleted
        let snapshot = selection?.identity.epoch == store.relatedSession?.epoch ? store.readSelection(item) : nil
        Button {
            store.toggleReadStatus(snapshot)
        } label: {
            Label(
                isRead ? "Mark as Unread" : "Mark as Read",
                systemImage: isRead ? "envelope.badge" : "checkmark.circle"
            )
        }
        .disabled(snapshot == nil)
        Button {
            store.performQueueCommand(.pin, on: selection)
        } label: {
            Label(item.isPinned ? "Unpin" : "Pin to Top", systemImage: item.isPinned ? "pin.slash" : "pin")
        }
        Button {
            store.performQueueCommand(.favorite, on: selection)
        } label: {
            Label(item.isFavorite ? "Unfavorite" : "Favorite", systemImage: item.isFavorite ? "star.slash" : "star")
        }
        Button {
            if let current = store.currentQueueItem(selection) { activeSheet = .editTags(current) }
        } label: {
            Label("Edit Tags", systemImage: "tag")
        }
        Button {
            store.performQueueCommand(.archive, on: selection)
        } label: {
            Label("Archive", systemImage: "archivebox")
        }
        Divider()
        Button(role: .destructive) {
            store.performQueueCommand(.delete, on: selection)
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ViewBuilder
    private func rowContainer(
        for item: LibraryItemViewModel, selection: ReaderPodAppStore.QueueSelection?
    ) -> some View {
        let row = LibraryRowView(
            player: store.audioPlayer, item: item, previewStyle: store.previewStyle,
            highlightCount: highlightCount(for: item),
            confirmedLink: store.isConfirmedLibraryLink(item)
        )
        .id("\(item.id)-\(store.artworkRevision)")
        if isBulkSelecting {
            row
        } else {
            HStack(alignment: .top, spacing: 2) {
                row.frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("queue.article.row")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction(.default) { openQueueItem(selection) }

                Menu { rowActions(item, selection: selection) } label: {
                    Image(systemName: "ellipsis")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("queue.article.actions")
                .accessibilityLabel("Actions for \(item.title)")
            }
        }
    }

    private func handleMove(from source: IndexSet, to destination: Int) {
        let ids = visibleItems.map(\.id)
        store.reorderQueueItems(visibleIDs: ids, from: source, to: destination)
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        editMode = .inactive
    }
}

// MARK: - Get Started Checklist Card (Figma 30:1661, 30:1733, 30:435)

struct GetStartedChecklistCard: View {
    let phoneCompleted: Bool
    let onEnablePhone: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Get Started")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Get Started card")
            }

            checklistRow(
                icon: "iphone",
                iconBackground: Color(red: 0.24, green: 0.72, blue: 0.36),
                title: "Save from your phone",
                isCompleted: phoneCompleted,
                action: onEnablePhone
            )
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(colorScheme == .dark ? Color(red: 0.14, green: 0.14, blue: 0.16) : Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.04), radius: 8, y: 2)
    }

    private func checklistRow(
        icon: String,
        iconBackground: Color,
        title: String,
        isCompleted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(iconBackground)
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }

            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)

            Spacer()

            if isCompleted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.primary)
            } else {
                Button("Set Up", action: action)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .tint(.blue)
                    .frame(minHeight: 44)
            }
        }
    }
}

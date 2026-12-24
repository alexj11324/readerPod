import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// The Share menu's app row uses the containing app name (including a side-by-side Dev build).
private let queueShareDestinationName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
    ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)
    ?? "ReaderPod"

/// A reading list with native URL import. Incoming Share Extension saves originate in the source app.
public struct QueueListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    private enum QueueSegment: String, CaseIterable, Identifiable {
        case unread = "Unread"
        case read = "Read"

        var id: String { rawValue }

        var localizedLabel: String {
            switch self {
            case .unread: return String(localized: "Unread")
            case .read: return String(localized: "Read")
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedSegment: QueueSegment = .unread
    @State private var isShowingArchive: Bool = false
    @State private var isShowingSaveGuide: Bool = false
    @State private var editMode: EditMode = .inactive
    @State private var selectedIDs: Set<String> = []

    private enum QueueActiveSheet: Identifiable {
        case tags
        case editTags(LibraryItemViewModel)
        case importLibrary

        var id: String {
            switch self {
            case .tags:
                return "tags"
            case .editTags(let item):
                return "editTags-\(item.id)"
            case .importLibrary:
                return "importLibrary"
            }
        }
    }

    private var isBulkSelecting: Bool { editMode.isEditing }
    @State private var activeSheet: QueueActiveSheet? = nil
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""
    @State private var isConfirmingBulkDelete: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil
    @State private var openedQueueSession: QueueOpenedArticleSession? = nil
    @State private var movedToReadToastID: UUID? = nil
    @State private var movedToReadDismissTask: Task<Void, Never>? = nil
    @State private var imagePrefetchCoordinator = ImagePrefetchCoordinator()

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var visibleItems: [LibraryItemViewModel] {
        let base = store.filteredItems(for: .queue, filter: store.queueFilter, sort: store.queueSort)
        switch selectedSegment {
        case .unread:
            return base.filter { $0.progressRatio < 0.95 }
        case .read:
            return base.filter { $0.progressRatio >= 0.95 }
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var hasActiveChips: Bool {
        store.queueSort != .manual || store.queueFilter.isActive
    }

    private var trackedSessionItem: LibraryItemViewModel? {
        guard let session = openedQueueSession else { return nil }
        return store.item(for: session.itemID)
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
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            } else {
                ArticleReaderView(item: item, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        .navigationDestination(isPresented: $isShowingArchive) {
            ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
        }
        .sheet(isPresented: $isShowingSaveGuide) {
            QueueShareGuideSheet(destinationName: queueShareDestinationName)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let undo = store.undoSnapshot {
                    UndoToastBar(
                        message: undo.actionLabel,
                        onUndo: { store.performUndo() },
                        onDismiss: {
                            if store.undoSnapshot?.id == undo.id {
                                store.dismissUndo()
                            }
                        }
                    )
                    .id(undo.id)
                } else if store.isAddingArticleToastVisible {
                    DarkStatusToast(message: String(localized: "Saving to Queue…"))
                } else if let toastID = movedToReadToastID {
                    DiscoverDarkToastBar(
                        systemImage: "checkmark.circle.fill",
                        message: String(localized: "Moved to Read"),
                        undoTitle: String(localized: "View"),
                        onUndo: {
                            dismissMovedToReadToast(matching: toastID)
                            withAnimation(.snappy(duration: 0.25)) {
                                selectedSegment = .read
                            }
                        },
                        onDismiss: {
                            dismissMovedToReadToast(matching: toastID)
                        },
                        onDragChanged: { isDragging in
                            handleMovedToReadToastDragChanged(isDragging)
                        }
                    )
                    .id(toastID)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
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
            .animation(.snappy, value: movedToReadToastID)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 12)
        }
        .navigationTitle(isBulkSelecting ? headerTitle : String(localized: "Queue"))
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
                ToolbarItem(placement: .principal) {
                    Picker("Queue View", selection: $selectedSegment) {
                        ForEach(QueueSegment.allCases) { segment in
                            Text(segment.localizedLabel).tag(segment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 176)
                    .accessibilityIdentifier("queue.segment.picker")
                    .accessibilityLabel("Switch between Unread and Read")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    QueueOverflowMenu(
                        store: store,
                        filter: $store.queueFilter,
                        sort: $store.queueSort,
                        showSortOptions: true,
                        showReadStatusFilters: false,
                        canSelectItems: !items.isEmpty,
                        onOpenTags: { activeSheet = .tags },
                        onOpenImport: { activeSheet = .importLibrary },
                        onOpenArchive: { isShowingArchive = true },
                        onOpenSaveGuide: { isShowingSaveGuide = true },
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
        .background(
            Color.clear.alert(
                "Delete \(selectedIDs.count) items?",
                isPresented: $isConfirmingBulkDelete
            ) {
                Button("Delete \(selectedIDs.count) Items", role: .destructive) {
                    store.bulkDelete(selectedIDs)
                    exitBulkSelect()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Selected items will be removed from your library. You can still undo immediately afterward.")
            }
        )
        .onChange(of: activeReaderItem) { oldValue, newValue in
            guard !usesSplitDetailSelection, oldValue != nil, newValue == nil else { return }
            evaluateOpenedQueueSessionIfNeeded()
        }
        .onChange(of: store.selectedArticleID) { oldID, newID in
            guard usesSplitDetailSelection,
                  let session = openedQueueSession,
                  !store.isSameReconciledItem(oldID, newID),
                  store.isSameReconciledItem(oldID, session.itemID),
                  !store.isSameReconciledItem(newID, session.itemID) else { return }
            evaluateOpenedQueueSessionIfNeeded()
        }
        .onChange(of: trackedSessionItem?.progressRatio) { _, newRatio in
            guard usesSplitDetailSelection,
                  openedQueueSession != nil,
                  let newRatio,
                  newRatio >= QueueMovedToReadDetector.readProgressThreshold else { return }
            evaluateOpenedQueueSessionIfNeeded()
        }
        .onChange(of: selectedSegment) { _, newSegment in
            if newSegment == .read {
                dismissMovedToReadToast()
            }
            if newSegment != .unread {
                openedQueueSession = nil
            }
        }
        .onChange(of: store.undoSnapshot != nil) { _, hasUndo in
            if hasUndo {
                dismissMovedToReadToast()
            }
        }
        .task {
            imagePrefetchCoordinator.scheduleLibraryLookahead(items: items, lookaheadCount: 12)
            await store.backfillMissingAutoTagsIfNeeded()
        }
        .onDisappear {
            imagePrefetchCoordinator.reset()
            movedToReadDismissTask?.cancel()
            movedToReadDismissTask = nil
            movedToReadToastID = nil
        }
    }

    private var headerTitle: String {
        if isBulkSelecting {
            return selectedIDs.isEmpty
                ? String(localized: "Select items")
                : String(localized: "\(selectedIDs.count) selected")
        }
        return selectedSegment.localizedLabel
    }

    private var canShowIncomingSaveTip: Bool {
        !isBulkSelecting && selectedSegment == .unread && !hasActiveChips
            && !store.isLoadingEmptyLibrary
            && !store.isGetStartedDismissed && !store.hasEnabledSaveFromPhone
            && !store.items.contains { $0.savedVia == .shareExtension }
    }

    private var emptyStateTitle: String {
        if store.queueFilter.isActive {
            return String(localized: "No items match your filters")
        }
        switch selectedSegment {
        case .unread:
            return store.items.contains { $0.state == .queue }
                ? String(localized: "You’re all caught up")
                : String(localized: "No saved articles yet")
        case .read: return String(localized: "No read articles yet")
        }
    }

    // MARK: - Queue List Content

    @ViewBuilder
    private func queueListContent(items: [LibraryItemViewModel]) -> some View {
        List(selection: $selectedIDs) {
            if hasActiveChips && !isBulkSelecting {
                activeFilterChipsRow
                    .listRowBackground(surfaceBackground)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                    .selectionDisabled(true)
            }

            if !items.isEmpty && canShowIncomingSaveTip {
                QueueIncomingSaveTip(onShowGuide: { isShowingSaveGuide = true }) {
                    withAnimation {
                        store.isGetStartedDismissed = true
                    }
                }
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                .selectionDisabled(true)
            }

            if store.isLoadingEmptyLibrary {
                LibraryLoadingRows(label: "Loading Queue") {
                    LibraryRowView(item: $0, previewStyle: store.previewStyle)
                }
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                .selectionDisabled(true)
            } else if items.isEmpty {
                VStack(spacing: 12) {
                    Text(emptyStateTitle)
                        .font(.headline)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                    if canShowIncomingSaveTip {
                        QueueIncomingSaveInstruction()
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, DesignTokens.Spacing.md)
                    }
                    if store.queueFilter.isActive {
                        Button("Clear Filters") {
                            store.queueFilter.reset()
                        }
                        .buttonStyle(.bordered)
                    } else if selectedSegment == .unread {
                        Button {
                            store.isPresentingSaveLinkSheet = true
                        } label: {
                            Text("Enter or paste a link")
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .padding(.horizontal, 22)
                                .frame(minHeight: 44)
                                .background(Color.primary, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        if canShowIncomingSaveTip {
                            QueueSaveGuideLink { isShowingSaveGuide = true }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .selectionDisabled(true)
            } else {
                ForEach(items) { item in
                    rowContainer(for: item)
                        .onAppear {
                            imagePrefetchCoordinator.scheduleLibraryLookahead(items: items, currentItemID: item.id)
                        }
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            let isRead = item.progressRatio >= 0.95
                            Button {
                                store.setReadStatus(itemID: item.id, isRead: !isRead)
                            } label: {
                                Label(
                                    isRead ? "Unread" : "Read",
                                    systemImage: isRead ? "circle.inset.filled" : "checkmark.circle"
                                )
                            }
                            .tint(.blue)

                            Button {
                                store.togglePin(item.id)
                            } label: {
                                Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
                            }
                            .tint(.orange)
                        }
                        .contextMenu {
                            let isRead = item.progressRatio >= 0.95
                            Button {
                                store.setReadStatus(itemID: item.id, isRead: !isRead)
                            } label: {
                                Label(
                                    isRead ? "Mark as Unread" : "Mark as Read",
                                    systemImage: isRead ? "circle.inset.filled" : "checkmark.circle"
                                )
                            }
                            Button {
                                store.togglePin(item.id)
                            } label: {
                                Label(item.isPinned ? "Unpin" : "Pin to Top", systemImage: item.isPinned ? "pin.slash" : "pin")
                            }
                            Button {
                                store.toggleFavorite(item.id)
                            } label: {
                                Label(item.isFavorite ? "Unfavorite" : "Favorite", systemImage: item.isFavorite ? "star.slash" : "star")
                            }
                            Button {
                                activeSheet = .editTags(item)
                            } label: {
                                Label("Edit Tags", systemImage: "tag")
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
                .onMove(perform: (store.queueSort == .manual && !isBulkSelecting) ? { handleMove(from: $0, to: $1) } : nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(surfaceBackground)
        .refreshable {
            await store.refreshFromCloud()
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
                    removableChip(store.queueFilter.readStatus == .read ? String(localized: "Read") : store.queueFilter.readStatus.label) {
                        store.queueFilter.readStatus = .all
                    }
                }
                if let maxMin = store.queueFilter.maxMinutes {
                    removableChip(maxMin <= 5 ? String(localized: "Under 5 Min") : String(localized: "Under \(maxMin) Min")) {
                        store.queueFilter.maxMinutes = nil
                    }
                }
                if store.queueFilter.oldieOnly {
                    removableChip(String(localized: "Older Saves")) {
                        store.queueFilter.oldieOnly = false
                    }
                }
                if store.queueFilter.noTagsOnly {
                    removableChip(String(localized: "Untagged")) {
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
                    removableChip(String(localized: "Favorites")) {
                        store.queueFilter.favoritesOnly = false
                    }
                }
            }
        }
    }

    private func sourceTypeChipLabel(for sourceType: SourceType) -> String {
        switch sourceType {
        case .web: return String(localized: "Web Articles")
        case .xPost: return String(localized: "X Posts")
        case .xArticle: return String(localized: "X Articles")
        case .wechat: return String(localized: "WeChat")
        case .youtube: return String(localized: "YouTube")
        case .podcast: return String(localized: "Podcasts")
        case .pdf: return String(localized: "PDFs")
        case .epub: return String(localized: "EPUBs")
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
                Text("\(store.trialDaysRemaining) days left in Pro trial")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.85))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .readerPodGlassCapsule(prominent: false, interactive: false)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("queue.pro_trial_pill")
    }

    @ViewBuilder
    private func rowContainer(for item: LibraryItemViewModel) -> some View {
        let count = highlightCount(for: item)
        let artworkRev = store.artworkRevision
        if usesSplitDetailSelection {
            if isBulkSelecting {
                LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: count)
                    .id("\(item.id)-\(artworkRev)")
            } else {
                Button {
                    openedQueueSession = QueueMovedToReadDetector.beginSession(
                        itemID: item.id,
                        openedFromUnreadSegment: selectedSegment == .unread,
                        initialProgressRatio: item.progressRatio
                    )
                    store.selectedArticleID = item.id
                } label: {
                    LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: count)
                        .id("\(item.id)-\(artworkRev)")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queue.article.row")
            }
        } else {
            if isBulkSelecting {
                LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: count)
                    .id("\(item.id)-\(artworkRev)")
            } else {
                Button {
                    openedQueueSession = QueueMovedToReadDetector.beginSession(
                        itemID: item.id,
                        openedFromUnreadSegment: selectedSegment == .unread,
                        initialProgressRatio: item.progressRatio
                    )
                    activeReaderItem = item
                } label: {
                    LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: count)
                        .id("\(item.id)-\(artworkRev)")
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("queue.article.row")
            }
        }
    }

    private func evaluateOpenedQueueSessionIfNeeded() {
        guard let session = openedQueueSession else { return }
        openedQueueSession = nil
        let latestItem = store.item(for: session.itemID)
        guard QueueMovedToReadDetector.shouldShowMovedToReadToast(
            session: session,
            currentSegmentIsUnread: selectedSegment == .unread,
            latestState: latestItem?.state,
            latestProgressRatio: latestItem?.progressRatio
        ) else { return }
        guard store.undoSnapshot == nil else { return }
        presentMovedToReadToast()
    }

    private func presentMovedToReadToast() {
        movedToReadDismissTask?.cancel()
        let token = UUID()
        withAnimation(.snappy) {
            movedToReadToastID = token
        }
        scheduleMovedToReadAutoDismiss(token: token, delay: .seconds(4.5))
    }

    private func dismissMovedToReadToast(matching token: UUID? = nil) {
        if let token, movedToReadToastID != token { return }
        movedToReadDismissTask?.cancel()
        movedToReadDismissTask = nil
        guard movedToReadToastID != nil else { return }
        withAnimation(.snappy) {
            movedToReadToastID = nil
        }
    }

    private func scheduleMovedToReadAutoDismiss(token: UUID, delay: Duration) {
        movedToReadDismissTask?.cancel()
        movedToReadDismissTask = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, movedToReadToastID == token else { return }
            withAnimation(.snappy) {
                movedToReadToastID = nil
            }
            movedToReadDismissTask = nil
        }
    }

    private func handleMovedToReadToastDragChanged(_ isDragging: Bool) {
        if isDragging {
            movedToReadDismissTask?.cancel()
            movedToReadDismissTask = nil
        } else if let token = movedToReadToastID {
            scheduleMovedToReadAutoDismiss(token: token, delay: .seconds(4.5))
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

// MARK: - Incoming saves

private struct QueueIncomingSaveInstruction: View {
    var body: some View {
        Text("In Safari, tap \(Image(systemName: "square.and.arrow.up")) Share, then choose \(queueShareDestinationName).")
            .accessibilityLabel("In Safari, tap Share, then choose \(queueShareDestinationName).")
            .font(.subheadline)
            .foregroundStyle(.primary)
    }
}

private struct QueueIncomingSaveTip: View {
    let onShowGuide: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Save from other apps")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    QueueIncomingSaveInstruction()
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("queue.incomingSave.hint")
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss save tip")
                .accessibilityIdentifier("queue.incomingSave.dismiss")
            }
            QueueSaveGuideLink(action: onShowGuide)
            Divider()
        }
    }
}

private struct QueueSaveGuideLink: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text("See how")
                .font(.subheadline.weight(.semibold))
                .underline()
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("See how to save from Safari")
        .accessibilityIdentifier("queue.saveGuide.open")
    }
}

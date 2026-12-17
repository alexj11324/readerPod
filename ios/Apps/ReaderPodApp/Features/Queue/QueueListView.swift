import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Calm, Matter-style vertical reading queue aligned 1:1 with Figma 02A, 02B, and 02C:
/// Get Started checklist card, removable active sort/filter/tag chips, single-line rows with
/// publish date / read checkmark / tag pills / star & highlight badges, native Save Link alert,
/// Tags half-sheet, Import a library sheet, Desktop/Phone save modals,
/// and Bulk Select mode with Send to Kindle setup.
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
        case kindleSetup
        case kindleExport(KindleExportPayload)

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
            case .kindleSetup:
                return "kindleSetup"
            case .kindleExport(let payload):
                return "kindleExport-\(payload.id.uuidString)"
            }
        }
    }

    private var isBulkSelecting: Bool { editMode.isEditing }
    @State private var activeSheet: QueueActiveSheet? = nil
    @State private var shouldExitBulkSelectOnSheetDismiss: Bool = false
    @State private var shouldSendSelectedToKindleAfterSetup: Bool = false
    @State private var isSendingBulkKindle: Bool = false
    @State private var kindleExportErrorMessage: String? = nil
    @State private var statusToastMessage: String? = nil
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

    private var approvedKindleSender: String {
        let configured = store.kindleDeliveryEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        if configured.isEmpty || configured.lowercased().hasPrefix("kindle_delivery_") {
            return "kindle@getreaderpod.app"
        }
        return configured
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
                } else if let statusToastMessage {
                    DarkStatusToast(message: statusToastMessage)
                }

                if isBulkSelecting {
                    BulkActionToolbar(
                        selectedCount: selectedIDs.count,
                        showMoveToQueue: false,
                        onMoveToQueue: {},
                        onTag: { isShowingBulkTagPrompt = true },
                        onKindle: { handleBulkSendToKindle() },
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
        .sheet(item: $activeSheet, onDismiss: {
            shouldSendSelectedToKindleAfterSetup = false
            if shouldExitBulkSelectOnSheetDismiss {
                shouldExitBulkSelectOnSheetDismiss = false
                exitBulkSelect()
            }
        }) { sheet in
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
            case .kindleSetup:
                KindleSetupSheet(
                    approvedSender: approvedKindleSender,
                    kindleEmail: $store.userKindleEmail,
                    onSaved: {
                        let shouldAutoSend = shouldSendSelectedToKindleAfterSetup && isBulkSelecting && !selectedIDs.isEmpty
                        shouldSendSelectedToKindleAfterSetup = false
                        activeSheet = nil
                        if shouldAutoSend {
                            handleBulkSendToKindle()
                        } else {
                            showTemporaryToast("Kindle email saved")
                        }
                    }
                )
                .presentationDetents([.large])
            case .kindleExport(let payload):
                KindleExportShareSheet(payload: payload)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
        .background(
            Color.clear
                .alert(
                    "Kindle Export Failed",
                    isPresented: Binding(
                        get: { kindleExportErrorMessage != nil },
                        set: { if !$0 { kindleExportErrorMessage = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) {
                        kindleExportErrorMessage = nil
                    }
                } message: {
                    Text(kindleExportErrorMessage ?? "Could not prepare the selected articles for Kindle.")
                }
        )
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
        .task {
            await store.backfillMissingAutoTagsIfNeeded()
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
        case .read: return "No read articles yet"
        }
    }

    // MARK: - Queue List Content

    @ViewBuilder
    private func queueListContent(items: [LibraryItemViewModel]) -> some View {
        let pending = selectedSegment == .unread && !hasActiveChips && !isBulkSelecting
            ? store.ordinaryPendingImports : []
        List(selection: $selectedIDs) {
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

            ForEach(pending) { record in
                VStack(alignment: .leading, spacing: 4) {
                    Text(LiveWebArticleExtractor.cleanFallbackTitle(for: URL(string: record.submittedURL) ?? URL(fileURLWithPath: "/")))
                        .font(.headline)
                    Text(record.lastError == nil ? "Waiting to sync" : "Couldn’t sync")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .listRowBackground(surfaceBackground)
                .selectionDisabled(true)
            }

            if items.isEmpty && pending.isEmpty {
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
                    rowContainer(for: item)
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
                                    systemImage: isRead ? "envelope.badge" : "checkmark.circle"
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
                                    systemImage: isRead ? "envelope.badge" : "checkmark.circle"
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
        case .youtube: return "YouTube"
        case .podcast: return "Podcasts"
        case .pdf: return "PDFs"
        case .epub: return "EPUBs"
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

    private func handleMove(from source: IndexSet, to destination: Int) {
        let ids = visibleItems.map(\.id)
        store.reorderQueueItems(visibleIDs: ids, from: source, to: destination)
    }

    private func handleBulkSendToKindle() {
        guard !isSendingBulkKindle else { return }
        let kindleEmail = store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard KindleEmailValidator.isValidKindleEmail(kindleEmail) else {
            shouldSendSelectedToKindleAfterSetup = true
            activeSheet = .kindleSetup
            return
        }
        let selectedItems = visibleItems.filter { selectedIDs.contains($0.id) }
        guard !selectedItems.isEmpty else { return }

        isSendingBulkKindle = true
        statusToastMessage = selectedItems.count == 1
            ? "Sending to Kindle…"
            : "Sending 1 of \(selectedItems.count) to Kindle…"

        Task { @MainActor in
            defer { isSendingBulkKindle = false }
            var sentCount = 0
            var failedItems: [LibraryItemViewModel] = []
            var lastErrorMessage: String?

            for (index, item) in selectedItems.enumerated() {
                if selectedItems.count > 1 {
                    statusToastMessage = "Sending \(index + 1) of \(selectedItems.count) to Kindle…"
                }
                let paragraphs = item.blocks.map(\.plainText).filter { !$0.isEmpty }
                let effectiveParagraphs = paragraphs.isEmpty
                    ? [item.summary].filter { !$0.isEmpty }
                    : paragraphs
                let html = KindleHTMLFormatter.buildHTML(
                    title: item.title,
                    author: item.authors.joined(separator: ", "),
                    url: item.canonicalURL,
                    paragraphs: effectiveParagraphs
                )
                do {
                    _ = try await IntegrationsService.shared.sendToKindle(
                        email: kindleEmail,
                        title: item.title,
                        author: item.authors.joined(separator: ", "),
                        url: item.canonicalURL,
                        htmlContent: html
                    )
                    sentCount += 1
                } catch {
                    failedItems.append(item)
                    lastErrorMessage = error.localizedDescription
                }
            }

            if failedItems.isEmpty {
                exitBulkSelect()
                let confirmation = sentCount == 1
                    ? "Sent to \(kindleEmail)"
                    : "Sent \(sentCount) articles to \(kindleEmail)"
                showTemporaryToast(confirmation)
            } else if sentCount > 0 {
                exitBulkSelect()
                showTemporaryToast("Sent \(sentCount) of \(selectedItems.count) to \(kindleEmail)")
                let noun = failedItems.count == 1 ? "article" : "articles"
                kindleExportErrorMessage = "Sent \(sentCount) of \(selectedItems.count) articles to \(kindleEmail). \(failedItems.count) \(noun) couldn’t be delivered right now."
            } else {
                statusToastMessage = nil
                do {
                    let fileURL = try Self.exportKindleHTML(items: selectedItems, kindleEmail: kindleEmail)
                    shouldExitBulkSelectOnSheetDismiss = true
                    activeSheet = .kindleExport(
                        KindleExportPayload(
                            fileURL: fileURL,
                            kindleEmail: kindleEmail,
                            itemCount: selectedItems.count,
                            fallbackReason: lastErrorMessage
                        )
                    )
                } catch {
                    kindleExportErrorMessage = lastErrorMessage ?? error.localizedDescription
                }
            }
        }
    }

    private static func exportKindleHTML(items: [LibraryItemViewModel], kindleEmail: String) throws -> URL {
        func escapeHTML(_ raw: String) -> String {
            raw
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }

        let sections = items.map { item -> String in
            let bodyParagraphs: [String]
            if !item.blocks.isEmpty {
                bodyParagraphs = item.blocks.map { "<p>\(escapeHTML($0.plainText))</p>" }
            } else if !item.summary.isEmpty {
                bodyParagraphs = ["<p>\(escapeHTML(item.summary))</p>"]
            } else {
                bodyParagraphs = []
            }
            return """
            <article>
              <h1>\(escapeHTML(item.title))</h1>
              <p><em>\(escapeHTML(item.authorsDisplay))</em> — <a href="\(escapeHTML(item.canonicalURL))">\(escapeHTML(item.canonicalURL))</a></p>
              \(bodyParagraphs.joined(separator: "\n  "))
            </article>
            """
        }.joined(separator: "\n<hr/>\n")

        let title = items.count == 1 ? items[0].title : "ReaderPod Digest (\(items.count) articles)"
        let html = """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <title>\(escapeHTML(title))</title>
        </head>
        <body>
          <p><small>Prepared for Kindle (\(escapeHTML(kindleEmail)))</small></p>
          \(sections)
        </body>
        </html>
        """

        let filename = "ReaderPod-Kindle-\(Int(Date().timeIntervalSince1970)).html"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try html.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    private func showTemporaryToast(_ message: String) {
        statusToastMessage = message
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            if statusToastMessage == message {
                statusToastMessage = nil
            }
        }
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        editMode = .inactive
    }
}

private struct KindleExportPayload: Identifiable {
    let id = UUID()
    let fileURL: URL
    let kindleEmail: String
    let itemCount: Int
    let fallbackReason: String?
}

private struct KindleExportShareSheet: View {
    let payload: KindleExportPayload
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Text(
                        payload.fallbackReason != nil
                            ? "Cloud delivery to \(payload.kindleEmail) isn’t available right now. Share this formatted file directly to the Kindle app instead."
                            : (payload.itemCount == 1
                                ? "Ready to share this article with \(payload.kindleEmail)."
                                : "Ready to share your digest with \(payload.kindleEmail).")
                    )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    ShareLink(
                        item: payload.fileURL,
                        subject: Text("Send to Kindle (\(payload.kindleEmail))")
                    ) {
                        Label("Share to Kindle", systemImage: "square.and.arrow.up")
                            .font(.headline)
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 50)
                            .background(Color.primary, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
            }
            .navigationTitle("Send to Kindle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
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


import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Calm, Matter-style vertical reading queue aligned 1:1 with Figma 02A, 02B, and 02C:
/// Get Started checklist card, removable active sort/filter/tag chips, single-line rows with
/// publish date / read checkmark / tag pills / star & highlight badges, compact centered
/// Save Link modal, Tags half-sheet, Import a library sheet, Desktop/Phone save modals,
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

    private var isBulkSelecting: Bool { editMode.isEditing }
    @State private var isShowingTagsSheet: Bool = false
    @State private var isShowingImportSheet: Bool = false
    @State private var isShowingPhoneSetupSheet: Bool = false
    @State private var isShowingDesktopSetupSheet: Bool = false
    @State private var isShowingKindleSetupSheet: Bool = false
    @State private var kindleExportPayload: KindleExportPayload? = nil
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

    private func highlightCount(for item: LibraryItemViewModel) -> Int {
        store.annotations.filter { $0.itemID == item.id || $0.articleID == item.articleID }.count
    }

    private var hasBottomInsetContent: Bool {
        store.isAddingArticleToastVisible
            || statusToastMessage != nil
            || store.bannerMessage != nil
            || store.undoSnapshot != nil
            || isBulkSelecting
            || (!store.isProEntitled && store.trialDaysRemaining > 0)
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            queueListContent
        }
        .navigationDestination(item: $activeReaderItem) { item in
            ArticleReaderView(item: item, store: store)
        }
        .navigationDestination(isPresented: $isShowingArchive) {
            ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !isBulkSelecting {
                ClipboardLinkPromptBanner(store: store)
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
                    } else if store.isAddingArticleToastVisible {
                        DarkStatusToast(message: "Adding article to your queue...")
                    } else if let statusToastMessage {
                        DarkStatusToast(message: statusToastMessage)
                    } else if let bannerMessage = store.bannerMessage {
                        DarkStatusToast(message: bannerMessage)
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
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isBulkSelecting {
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarLeading) {
                        Text(headerTitle)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarLeading) {
                        Text(headerTitle)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.primary)
                            .fixedSize()
                    }
                }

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

                    Button {
                        exitBulkSelect()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.subheadline.weight(.semibold))
                    }
                    .accessibilityLabel("Done selecting")
                }
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        store.isPresentingProfileSheet = true
                    } label: {
                        Label("Profile", systemImage: "person.fill")
                    }
                    .accessibilityLabel("Profile and settings")
                }

                ToolbarItem(placement: .principal) {
                    Picker("Queue View", selection: $selectedSegment) {
                        ForEach(QueueSegment.allCases) { segment in
                            Text(segment.rawValue).tag(segment)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 176)
                    .accessibilityLabel("Switch between Unread and Read")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    MatterOverflowMenu(
                        store: store,
                        filter: $store.queueFilter,
                        sort: $store.queueSort,
                        showSortOptions: true,
                        showReadStatusFilters: false,
                        canSelectItems: !visibleItems.isEmpty,
                        onOpenFromPhone: { isShowingPhoneSetupSheet = true },
                        onOpenFromComputer: { isShowingDesktopSetupSheet = true },
                        onOpenTags: { isShowingTagsSheet = true },
                        onOpenImport: { isShowingImportSheet = true },
                        onOpenArchive: { isShowingArchive = true },
                        onStartSelect: { editMode = .active }
                    )
                }
            }
        }
        .sheet(isPresented: $isShowingTagsSheet) {
            QueueTagsSheet(
                availableTags: store.allTags,
                selectedTag: $store.queueFilter.tag,
                noTagsOnly: $store.queueFilter.noTagsOnly
            )
            .presentationDetents([.fraction(0.35), .medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isShowingImportSheet) {
            ImportLibrarySheet(store: store)
                .presentationDetents([.height(345)])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $isShowingPhoneSetupSheet) {
            SetUpLinkSavingSheet(
                onCompleted: {
                    store.hasEnabledSaveFromPhone = true
                    isShowingPhoneSetupSheet = false
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isShowingDesktopSetupSheet) {
            SaveFromDesktopSheet(
                onCompleted: {
                    isShowingDesktopSetupSheet = false
                }
            )
            .presentationDetents([.large])
        }
        .sheet(isPresented: $isShowingKindleSetupSheet) {
            KindleSetupSheet(
                approvedSender: store.kindleDeliveryEmail,
                kindleEmail: $store.userKindleEmail,
                onSaved: {
                    isShowingKindleSetupSheet = false
                    showTemporaryToast("Kindle email saved")
                }
            )
            .presentationDetents([.large])
        }
        .sheet(item: $kindleExportPayload, onDismiss: {
            exitBulkSelect()
        }) { payload in
            KindleExportShareSheet(payload: payload)
                .presentationDetents([.height(260)])
                .presentationDragIndicator(.visible)
        }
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
        .onChange(of: store.bannerMessage) { _, newValue in
            guard let message = newValue else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3.0))
                if store.bannerMessage == message {
                    store.bannerMessage = nil
                }
            }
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
        case .read: return "No finished items yet"
        }
    }

    // MARK: - Queue List Content

    @ViewBuilder
    private var queueListContent: some View {
        List(selection: $selectedIDs) {
            if hasActiveChips && !isBulkSelecting {
                activeFilterChipsRow
                    .listRowBackground(surfaceBackground)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
            }

            if !store.isGetStartedDismissed && !isBulkSelecting && !hasActiveChips && selectedSegment == .unread {
                GetStartedChecklistCard(
                    phoneCompleted: store.hasEnabledSaveFromPhone,
                    onEnablePhone: { isShowingPhoneSetupSheet = true },
                    onDismiss: {
                        withAnimation(.easeOut(duration: 0.2)) {
                            store.isGetStartedDismissed = true
                        }
                    }
                )
                .listRowBackground(surfaceBackground)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 10, trailing: 16))
            }

            if visibleItems.isEmpty {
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
                            Text("Save a link to your Queue")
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
            } else {
                ForEach(visibleItems) { item in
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
                .onMove(perform: store.queueSort == .manual ? { handleMove(from: $0, to: $1) } : nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(surfaceBackground)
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
                    removableChip(maxMin <= 5 ? "Quick read" : "Under \(maxMin) min") {
                        store.queueFilter.maxMinutes = nil
                    }
                }
                if store.queueFilter.oldieOnly {
                    removableChip("Oldie") {
                        store.queueFilter.oldieOnly = false
                    }
                }
                if store.queueFilter.noTagsOnly {
                    removableChip("No tags") {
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
        }
    }

    private func removableChip(_ title: String, onRemove: @escaping () -> Void) -> some View {
        Button(action: onRemove) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .readerPodGlassCapsule(prominent: false)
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
                Text("\(store.trialDaysRemaining) days left of Pro")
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
            }
        }
    }

    private func handleMove(from source: IndexSet, to destination: Int) {
        let ids = visibleItems.map(\.id)
        store.reorderQueueItems(visibleIDs: ids, from: source, to: destination)
    }

    private func handleBulkSendToKindle() {
        let kindleEmail = store.userKindleEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !kindleEmail.isEmpty else {
            isShowingKindleSetupSheet = true
            return
        }
        let selectedItems = visibleItems.filter { selectedIDs.contains($0.id) }
        guard !selectedItems.isEmpty else { return }

        do {
            let fileURL = try Self.exportKindleHTML(items: selectedItems, kindleEmail: kindleEmail)
            kindleExportPayload = KindleExportPayload(fileURL: fileURL, kindleEmail: kindleEmail)
        } catch {
            kindleExportErrorMessage = error.localizedDescription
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
}

private struct KindleExportShareSheet: View {
    let payload: KindleExportPayload
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Send to Kindle")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.primary)

                Text("Ready to share your digest with \(payload.kindleEmail).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            ShareLink(
                item: payload.fileURL,
                subject: Text("Send to Kindle (\(payload.kindleEmail))")
            ) {
                Label("Share to Kindle", systemImage: "square.and.arrow.up")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .readerPodGlassCapsule(prominent: true)
            }
            .buttonStyle(.plain)

            Button("Done") {
                dismiss()
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 20)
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
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -14)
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
                    .font(.system(size: 20))
                    .foregroundStyle(.primary)
            } else {
                Button(action: action) {
                    Text("Enable")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(
                            colorScheme == .dark
                                ? Color(red: 0.42, green: 0.70, blue: 1.0)
                                : Color(red: 0.10, green: 0.40, blue: 0.85)
                        )
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .readerPodGlassCapsule(prominent: false)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}


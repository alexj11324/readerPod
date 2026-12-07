import ReaderPodCore
import SwiftUI

/// Calm, Matter-style vertical reading queue.
/// Strictly vertical 2-line rows (never horizontal carousels), with compact vs. summary preview,
/// drag-to-reorder, pin, sort/filter popover, bulk select bar with undo, swipe actions,
/// and "Save a link to your Queue" URL paste dialog.
public struct QueueListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @State private var isBulkSelecting: Bool = false
    @State private var selectedIDs: Set<String> = []
    @State private var isShowingFilterPopover: Bool = false
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var visibleItems: [LibraryItemViewModel] {
        store.filteredItems(for: .queue, filter: store.queueFilter, sort: store.queueSort)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if visibleItems.isEmpty {
                    ContentUnavailableView {
                        Label("Your Queue is Clear", systemImage: "books.vertical")
                    } description: {
                        Text(store.queueFilter.isActive
                             ? "No items match your active filters."
                             : "Save an article, X thread, WeChat essay, YouTube lecture, or podcast link to start reading.")
                    } actions: {
                        if store.queueFilter.isActive {
                            Button("Clear Filters") {
                                store.queueFilter.reset()
                            }
                            .buttonStyle(.bordered)
                        } else {
                            Button("Save a link to your Queue") {
                                store.isPresentingSaveLinkSheet = true
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    List(selection: isBulkSelecting ? $selectedIDs : nil) {
                        ForEach(visibleItems) { item in
                            rowContainer(for: item)
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        store.togglePin(item.id)
                                    } label: {
                                        Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
                                    }
                                    .tint(.orange)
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
                        .onMove(perform: store.queueSort == .manual ? handleMove : nil)
                    }
                    .listStyle(.plain)
                    .environment(\.editMode, .constant(isBulkSelecting ? .active : .inactive))
                }
            }

            VStack(spacing: 8) {
                if let undo = store.undoSnapshot {
                    UndoToastBar(
                        message: undo.actionLabel,
                        onUndo: { store.performUndo() },
                        onDismiss: { store.dismissUndo() }
                    )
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
                            store.bulkDelete(selectedIDs)
                            exitBulkSelect()
                        },
                        onDone: exitBulkSelect
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
        .navigationTitle("Queue")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    store.isPresentingSaveLinkSheet = true
                } label: {
                    Label("Save Link", systemImage: "plus")
                }
                .accessibilityLabel("Save a link to your Queue")

                Button {
                    isShowingFilterPopover = true
                } label: {
                    Label("Sort & Filter", systemImage: store.queueFilter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }
                .popover(isPresented: $isShowingFilterPopover) {
                    LibraryFilterPopover(
                        sort: $store.queueSort,
                        previewStyle: $store.previewStyle,
                        filter: $store.queueFilter,
                        availableTags: store.allTags,
                        showSortOptions: true
                    )
                }

                Button(isBulkSelecting ? "Done" : "Select") {
                    if isBulkSelecting {
                        exitBulkSelect()
                    } else {
                        isBulkSelecting = true
                    }
                }
            }
        }
        .alert("Add Tag to Selected", isPresented: $isShowingBulkTagPrompt) {
            TextField("Tag name", text: $bulkTagInput)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Apply") {
                store.bulkAddTag(bulkTagInput, to: selectedIDs)
                bulkTagInput = ""
                exitBulkSelect()
            }
            Button("Cancel", role: .cancel) {
                bulkTagInput = ""
            }
        }
    }

    @ViewBuilder
    private func rowContainer(for item: LibraryItemViewModel) -> some View {
        if usesSplitDetailSelection {
            Button {
                store.selectedArticleID = item.id
            } label: {
                LibraryRowView(item: item, previewStyle: store.previewStyle)
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink {
                if item.isTranscriptItem {
                    TranscriptReaderView(item: item, store: store)
                } else {
                    ArticleReaderView(item: item, store: store)
                }
            } label: {
                LibraryRowView(item: item, previewStyle: store.previewStyle)
            }
        }
    }

    private func handleMove(from source: IndexSet, to destination: Int) {
        let ids = visibleItems.map(\.id)
        store.reorderQueueItems(visibleIDs: ids, from: source, to: destination)
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        isBulkSelecting = false
    }
}

// MARK: - Canonical Matter-Style 2-Line Row

public struct LibraryRowView: View {
    public let item: LibraryItemViewModel
    public let previewStyle: ListPreviewStyle

    public init(item: LibraryItemViewModel, previewStyle: ListPreviewStyle) {
        self.item = item
        self.previewStyle = previewStyle
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if item.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Pinned")
                }

                Text(item.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                Spacer(minLength: 4)

                if item.accessState != .publicFull && item.accessState != .authorizedFull {
                    Image(systemName: item.accessState == .paywallPreview ? "lock.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(item.accessState == .paywallPreview ? .secondary : .orange)
                        .accessibilityLabel(accessStateAccessibilityLabel)
                }
            }

            HStack(spacing: 6) {
                sourceIcon
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text(item.authorsDisplay)
                    .lineLimit(1)

                Text("·")
                    .accessibilityHidden(true)

                Text("\(item.estimatedMinutes) min")

                if item.progressRatio > 0.05 && item.progressRatio < 0.95 {
                    Text("·")
                        .accessibilityHidden(true)
                    Text("\(Int(item.progressRatio * 100))%")
                }

                if item.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .accessibilityLabel("Favorite")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            if previewStyle == .summary && !item.summary.isEmpty {
                Text(item.summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(rowAccessibilityLabel)
    }

    private var sourceIcon: Image {
        switch item.sourceType {
        case .web: return Image(systemName: "doc.text")
        case .xPost, .xArticle: return Image(systemName: "bubble.left.and.text.bubble.right")
        case .wechat: return Image(systemName: "text.book.closed")
        case .youtube: return Image(systemName: "play.rectangle")
        case .podcast: return Image(systemName: "headphones")
        }
    }

    private var accessStateAccessibilityLabel: String {
        switch item.accessState {
        case .paywallPreview: return "Paywall preview only"
        case .partialExtraction: return "Partial extraction"
        case .fetchFailed: return "Extraction failed"
        case .unsupportedFormat: return "Unsupported format"
        case .publicFull, .authorizedFull: return "Full text available"
        }
    }

    private var rowAccessibilityLabel: String {
        var parts = [item.title, item.authorsDisplay, "\(item.estimatedMinutes) minutes"]
        if item.isPinned { parts.insert("Pinned", at: 0) }
        if item.accessState != .publicFull && item.accessState != .authorizedFull {
            parts.append(accessStateAccessibilityLabel)
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Save a Link to Your Queue Sheet (URL Paste + Optional Tags/Note + X Outbound Choice)

public struct SaveLinkSheet: View {
    @Bindable var store: ReaderPodAppStore
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput: String = ""
    @State private var tagsInput: String = ""
    @State private var noteInput: String = ""
    @State private var xSaveMode: XSaveMode = .post
    @State private var validationError: String?

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    private var isXURL: Bool {
        let lower = urlInput.lowercased()
        return lower.contains("x.com/") || lower.contains("twitter.com/")
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Save a link to your Queue") {
                    TextField("https://example.com/article", text: $urlInput)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Article or media URL")

                    if let validationError {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                if isXURL {
                    Section("X Post / Thread Save Mode") {
                        Picker("Import Target", selection: $xSaveMode) {
                            ForEach(XSaveMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.inline)
                    }
                }

                Section("Optional Organization") {
                    TextField("Tags (comma separated, e.g. essays, ai)", text: $tagsInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    TextField("Quick note", text: $noteInput, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .navigationTitle("Save Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let parsedTags = tagsInput
                            .split(separator: ",")
                            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        if store.saveURL(
                            urlInput,
                            tags: parsedTags,
                            note: noteInput,
                            xSaveMode: isXURL ? xSaveMode : nil
                        ) != nil {
                            dismiss()
                        } else {
                            validationError = "Please enter a valid http:// or https:// URL."
                        }
                    }
                    .disabled(urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Sort & Filter Popover

public struct LibraryFilterPopover: View {
    @Binding var sort: LibrarySortOption
    @Binding var previewStyle: ListPreviewStyle
    @Binding var filter: LibraryFilterCriteria
    public let availableTags: [String]
    public let showSortOptions: Bool

    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    Picker("Preview Style", selection: $previewStyle) {
                        ForEach(ListPreviewStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)

                    if showSortOptions {
                        Picker("Sort By", selection: $sort) {
                            ForEach(LibrarySortOption.allCases) { option in
                                Text(option.label).tag(option)
                            }
                        }
                    }
                }

                Section("Filter") {
                    Picker("Reading Progress", selection: $filter.readStatus) {
                        ForEach(ReadStatusFilter.allCases) { status in
                            Text(status.label).tag(status)
                        }
                    }

                    Picker("Source", selection: $filter.sourceType) {
                        Text("All Sources").tag(SourceType?.none)
                        Text("Web Articles").tag(SourceType?.some(.web))
                        Text("X Posts").tag(SourceType?.some(.xPost))
                        Text("X Articles").tag(SourceType?.some(.xArticle))
                        Text("WeChat").tag(SourceType?.some(.wechat))
                        Text("YouTube").tag(SourceType?.some(.youtube))
                        Text("Podcasts").tag(SourceType?.some(.podcast))
                    }

                    Picker("Max Length", selection: $filter.maxMinutes) {
                        Text("Any Length").tag(Int?.none)
                        Text("Under 5 min").tag(Int?.some(5))
                        Text("Under 15 min").tag(Int?.some(15))
                        Text("Under 30 min").tag(Int?.some(30))
                    }

                    Toggle("Favorites Only", isOn: $filter.favoritesOnly)

                    if !availableTags.isEmpty {
                        Picker("Tag", selection: $filter.tag) {
                            Text("All Tags").tag(String?.none)
                            ForEach(availableTags, id: \.self) { tag in
                                Text("#\(tag)").tag(String?.some(tag))
                            }
                        }
                    }
                }

                if filter.isActive {
                    Section {
                        Button("Reset Filters", role: .destructive) {
                            filter.reset()
                        }
                    }
                }
            }
            .navigationTitle("View Options")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 300, minHeight: 420)
    }
}

// MARK: - Bulk Action Toolbar & Undo Bar

public struct BulkActionToolbar: View {
    public let selectedCount: Int
    public let showMoveToQueue: Bool
    public let onMoveToQueue: () -> Void
    public let onTag: () -> Void
    public let onArchive: () -> Void
    public let onDelete: () -> Void
    public let onDone: () -> Void

    public var body: some View {
        HStack(spacing: 14) {
            Text("\(selectedCount) selected")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)

            Spacer()

            if showMoveToQueue {
                Button("Queue", systemImage: "books.vertical", action: onMoveToQueue)
                    .disabled(selectedCount == 0)
            }

            Button("Tag", systemImage: "tag", action: onTag)
                .disabled(selectedCount == 0)

            Button("Archive", systemImage: "archivebox", action: onArchive)
                .disabled(selectedCount == 0)

            Button("Delete", systemImage: "trash", role: .destructive, action: onDelete)
                .disabled(selectedCount == 0)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.08), radius: 8, y: 4)
        .accessibilityElement(children: .contain)
    }
}

public struct UndoToastBar: View {
    public let message: String
    public let onUndo: () -> Void
    public let onDismiss: () -> Void

    public var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer()

            Button("Undo", action: onUndo)
                .font(.footnote.weight(.bold))

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Dismiss undo banner")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 3)
    }
}

// MARK: - Archive List View (Used in iPad Sidebar & Library)

public struct ArchiveListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var archivedItems: [LibraryItemViewModel] {
        store.filteredItems(for: .archive, filter: LibraryFilterCriteria(), sort: .dateAdded)
    }

    public var body: some View {
        Group {
            if archivedItems.isEmpty {
                ContentUnavailableView(
                    "Archive is Empty",
                    systemImage: "archivebox",
                    description: Text("Finished or dismissed items from Inbox and Queue appear here.")
                )
            } else {
                List {
                    ForEach(archivedItems) { item in
                        Group {
                            if usesSplitDetailSelection {
                                Button {
                                    store.selectedArticleID = item.id
                                } label: {
                                    LibraryRowView(item: item, previewStyle: store.previewStyle)
                                }
                                .buttonStyle(.plain)
                            } else {
                                NavigationLink {
                                    if item.isTranscriptItem {
                                        TranscriptReaderView(item: item, store: store)
                                    } else {
                                        ArticleReaderView(item: item, store: store)
                                    }
                                } label: {
                                    LibraryRowView(item: item, previewStyle: store.previewStyle)
                                }
                            }
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                store.moveItem(item.id, to: .queue)
                            } label: {
                                Label("Move to Queue", systemImage: "books.vertical")
                            }
                            .tint(.blue)
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Archive")
    }
}

#Preview {
    NavigationStack {
        QueueListView(store: ReaderPodAppStore())
    }
}

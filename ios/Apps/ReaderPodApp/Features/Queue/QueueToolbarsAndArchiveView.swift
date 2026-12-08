import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Sort & Filter Popover (Preserved for InboxListView compatibility)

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

                    Picker("Content Type", selection: $filter.contentCategory) {
                        Text("All").tag(ContentCategoryFilter?.none)
                        ForEach(ContentCategoryFilter.allCases) { category in
                            Text(category.label).tag(ContentCategoryFilter?.some(category))
                        }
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

// MARK: - Bulk Action Toolbar & Undo Bar (Figma 29:1350)

public struct BulkActionToolbar: View {
    public let selectedCount: Int
    public let showMoveToQueue: Bool
    public let onMoveToQueue: () -> Void
    public let onTag: () -> Void
    public let onKindle: (() -> Void)?
    public let onArchive: () -> Void
    public let onDelete: () -> Void
    public let onDone: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(
        selectedCount: Int,
        showMoveToQueue: Bool,
        onMoveToQueue: @escaping () -> Void,
        onTag: @escaping () -> Void,
        onKindle: (() -> Void)? = nil,
        onArchive: @escaping () -> Void,
        onDelete: @escaping () -> Void,
        onDone: @escaping () -> Void
    ) {
        self.selectedCount = selectedCount
        self.showMoveToQueue = showMoveToQueue
        self.onMoveToQueue = onMoveToQueue
        self.onTag = onTag
        self.onKindle = onKindle
        self.onArchive = onArchive
        self.onDelete = onDelete
        self.onDone = onDone
    }

    public var body: some View {
        toolbarContainer
            .padding(.vertical, 6)
            .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var toolbarContainer: some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 18) {
                toolbarButtonsRow
            }
        } else {
            toolbarButtonsRow
        }
    }

    private var toolbarButtonsRow: some View {
        HStack(spacing: 18) {
            if showMoveToQueue {
                circularActionButton(
                    systemImage: "square.3.layers.3d.top.filled",
                    label: "Move to Queue",
                    tint: .primary,
                    action: onMoveToQueue
                )
            }

            circularActionButton(
                systemImage: "tag",
                label: "Tag",
                tint: .primary,
                action: onTag
            )

            if let onKindle {
                circularActionButton(
                    systemImage: "book.closed",
                    label: "Send to Kindle",
                    tint: .primary,
                    action: onKindle
                )
            }

            circularActionButton(
                systemImage: "archivebox",
                label: "Archive",
                tint: .primary,
                action: onArchive
            )

            circularActionButton(
                systemImage: "trash",
                label: "Delete",
                tint: .red,
                action: onDelete
            )
        }
    }

    private func circularActionButton(
        systemImage: String,
        label: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(selectedCount == 0 ? tint.opacity(0.35) : tint)
                .frame(width: 48, height: 48)
                .readerPodGlassCircle()
        }
        .buttonStyle(.plain)
        .disabled(selectedCount == 0)
        .accessibilityLabel(label)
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

            Button(action: onUndo) {
                Text("Undo")
                    .font(.footnote.weight(.bold))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .padding(.vertical, -10)

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44, alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -10)
            .accessibilityLabel("Dismiss undo banner")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .readerPodGlassRoundedRect(cornerRadius: 14, interactive: true)
    }
}

// MARK: - Archive List View (Used in iPad Sidebar & Library)

public struct ArchiveListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var archivedItems: [LibraryItemViewModel] {
        store.filteredItems(for: .archive, filter: LibraryFilterCriteria(), sort: .dateAdded)
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if archivedItems.isEmpty {
                ContentUnavailableView(
                    "Archive is Empty",
                    systemImage: "archivebox",
                    description: Text("Finished or dismissed items from Inbox and Queue appear here.")
                )
            } else {
                List {
                    ForEach(archivedItems) { item in
                        let highlightCount = store.annotations.filter {
                            $0.itemID == item.id || $0.articleID == item.articleID
                        }.count
                        let isRead = item.progressRatio >= 0.95
                        let artworkRev = store.artworkRevision
                        Group {
                            if usesSplitDetailSelection {
                                Button {
                                    store.selectedArticleID = item.id
                                } label: {
                                    LibraryRowView(
                                        item: item,
                                        previewStyle: store.previewStyle,
                                        highlightCount: highlightCount
                                    )
                                    .id("\(item.id)-\(artworkRev)")
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    activeReaderItem = item
                                } label: {
                                    LibraryRowView(
                                        item: item,
                                        previewStyle: store.previewStyle,
                                        highlightCount: highlightCount
                                    )
                                    .id("\(item.id)-\(artworkRev)")
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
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
                                Label("Move to Queue", systemImage: "square.3.layers.3d.top.filled")
                            }
                            .tint(.blue)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                store.deleteItem(item.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(surfaceBackground)
                .readerPodSoftScrollEdges()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let undo = store.undoSnapshot {
                UndoToastBar(
                    message: undo.actionLabel,
                    onUndo: { store.performUndo() },
                    onDismiss: { store.dismissUndo() }
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle("Archive")
        .navigationDestination(item: $activeReaderItem) { item in
            ArticleReaderView(item: item, store: store)
        }
    }
}

#Preview {
    NavigationStack {
        QueueListView(store: ReaderPodAppStore.previewStore())
    }
}

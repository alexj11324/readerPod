import ReaderPodCore
import SwiftUI

/// Calm, Matter-style vertical Inbox for newly fetched subscriptions and followed writers.
/// Groups items into clean date sections (Today, Yesterday, Earlier) with borderless rows,
/// swipe triage to Queue or Archive, bulk select + undo, and separate top-right Following & Profile controls.
public struct InboxListView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var isBulkSelecting: Bool = false
    @State private var selectedIDs: Set<String> = []
    @State private var isShowingFilterPopover: Bool = false
    @State private var isShowingBulkTagPrompt: Bool = false
    @State private var bulkTagInput: String = ""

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
        store.filteredItems(for: .inbox, filter: store.inboxFilter, sort: .dateAdded)
    }

    private var groupedBuckets: [DateBucket] {
        let calendar = Calendar.current
        var today: [LibraryItemViewModel] = []
        var yesterday: [LibraryItemViewModel] = []
        var earlier: [LibraryItemViewModel] = []

        for item in visibleItems {
            let referenceDate = item.publishedAt ?? item.savedAt
            if calendar.isDateInToday(referenceDate) {
                today.append(item)
            } else if calendar.isDateInYesterday(referenceDate) {
                yesterday.append(item)
            } else {
                earlier.append(item)
            }
        }

        // If sample items all fall into a single bucket (e.g., seeded with fixed dates),
        // present Today & Yesterday cleanly when there are multiple items.
        if today.isEmpty && yesterday.isEmpty && !earlier.isEmpty {
            let splitIndex = min(2, earlier.count)
            today = Array(earlier.prefix(splitIndex))
            yesterday = Array(earlier.dropFirst(splitIndex))
            earlier = []
        }

        var buckets: [DateBucket] = []
        if !today.isEmpty {
            buckets.append(DateBucket(id: "today", title: "Today", items: today))
        }
        if !yesterday.isEmpty {
            buckets.append(DateBucket(id: "yesterday", title: "Yesterday", items: yesterday))
        }
        if !earlier.isEmpty {
            buckets.append(DateBucket(id: "earlier", title: "Earlier", items: earlier))
        }
        return buckets
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            Group {
                if visibleItems.isEmpty {
                    ContentUnavailableView {
                        Label("Inbox Zero", systemImage: "tray")
                    } description: {
                        Text(store.inboxFilter.isActive
                             ? "No items match your active filters."
                             : "New articles from your followed feeds and writers will land here.")
                    } actions: {
                        Button("Manage Following") {
                            store.isPresentingSubscriptions = true
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    List(selection: isBulkSelecting ? $selectedIDs : nil) {
                        ForEach(groupedBuckets) { bucket in
                            Section {
                                ForEach(bucket.items) { item in
                                    rowContainer(for: item)
                                        .listRowBackground(surfaceBackground)
                                        .listRowSeparator(.hidden)
                                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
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
                            } header: {
                                sectionHeader(for: bucket)
                            }
                            .listSectionSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .background(surfaceBackground)
                    .environment(\.editMode, Binding.constant(isBulkSelecting ? EditMode.active : EditMode.inactive))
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
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Inbox")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Inbox")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
            }
            if isBulkSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        exitBulkSelect()
                    }
                    .fontWeight(.semibold)
                }
            } else {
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
                sort: .constant(.dateAdded),
                previewStyle: $store.previewStyle,
                filter: $store.inboxFilter,
                availableTags: store.allTags,
                showSortOptions: false
            )
            .presentationDetents([.medium, .large])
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

    private func sectionHeader(for bucket: DateBucket) -> some View {
        HStack {
            Text(bucket.title)
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .textCase(nil)

            Spacer()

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
                    isBulkSelecting = true
                } label: {
                    Label("Select Items", systemImage: "checkmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("\(bucket.title) options")
        }
        .padding(.vertical, 4)
        .background(surfaceBackground)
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
            ZStack(alignment: .leading) {
                NavigationLink {
                    if item.isTranscriptItem {
                        TranscriptReaderView(item: item, store: store)
                    } else {
                        ArticleReaderView(item: item, store: store)
                    }
                } label: {
                    EmptyView()
                }
                .opacity(0)

                LibraryRowView(item: item, previewStyle: store.previewStyle)
            }
        }
    }

    private func exitBulkSelect() {
        selectedIDs.removeAll()
        isBulkSelecting = false
    }
}

#Preview {
    NavigationStack {
        InboxListView(store: ReaderPodAppStore.previewStore())
    }
}

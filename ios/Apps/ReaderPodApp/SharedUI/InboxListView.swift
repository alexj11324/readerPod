import ReaderPodCore
import SwiftUI

/// Calm, Matter-style vertical Inbox for newly fetched RSS/author subscription items.
/// Distinct from Discover; supports swipe triage to Queue or Archive, bulk select + undo,
/// and Matter Liquid Glass `•••` + Profile header controls.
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

    private var visibleItems: [LibraryItemViewModel] {
        store.filteredItems(for: .inbox, filter: store.inboxFilter, sort: .dateAdded)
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
                             ? "No subscription items match your active filters."
                             : "New articles from your subscribed RSS feeds and followed authors will land here for triage.")
                    } actions: {
                        Button("Manage Subscriptions") {
                            store.isPresentingSubscriptions = true
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    List(selection: isBulkSelecting ? $selectedIDs : nil) {
                        ForEach(visibleItems) { item in
                            rowContainer(for: item)
                                .listRowBackground(surfaceBackground)
                                .listRowSeparatorTint(Color.primary.opacity(0.08))
                                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                                    Button {
                                        store.moveItem(item.id, to: .queue)
                                    } label: {
                                        Label("Queue", systemImage: "books.vertical")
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
        .navigationTitle("Inbox")
        .toolbar {
            if isBulkSelecting {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        exitBulkSelect()
                    }
                    .fontWeight(.semibold)
                }
            } else {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    MatterOverflowMenu(
                        store: store,
                        filter: $store.inboxFilter,
                        sort: .constant(.dateAdded),
                        showSortOptions: false,
                        onOpenMoreFilters: { isShowingFilterPopover = true },
                        onStartSelect: { isBulkSelecting = true }
                    )

                    Button {
                        store.isPresentingProfileSheet = true
                    } label: {
                        Label("Profile", systemImage: "person")
                    }
                    .accessibilityLabel("Profile, subscriptions, and settings")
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

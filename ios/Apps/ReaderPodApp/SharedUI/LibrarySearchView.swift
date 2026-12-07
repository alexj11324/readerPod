import ReaderPodCore
import SwiftUI

/// Offline-capable FTS5 full-text search across title, author, tags, notes, and cached blocks/transcripts.
public struct LibrarySearchView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    @Environment(\.colorScheme) private var colorScheme

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private var results: [LibraryItemViewModel] {
        store.searchResults(for: store.searchQuery)
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "Search Your Library",
                    systemImage: "magnifyingglass",
                    description: Text("Search titles, authors, tags, notes, and offline cached text across Inbox, Queue, and Archive.")
                )
            } else if results.isEmpty {
                ContentUnavailableView.search(text: store.searchQuery)
            } else {
                List {
                    ForEach(results) { item in
                        VStack(alignment: .leading, spacing: 4) {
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

                            Text(item.state.rawValue.capitalized)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 60)
                        }
                        .listRowBackground(surfaceBackground)
                        .listRowSeparatorTint(Color.primary.opacity(0.08))
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(surfaceBackground)
            }
        }
        .navigationTitle("Search")
        .searchable(text: $store.searchQuery, prompt: "Titles, authors, tags, or text")
    }
}

/// Discover entrypoint shell for the 4-entrypoint IA (full Discover cold-start lands in feature 002).
public struct DiscoverPlaceholderView: View {
    @Bindable var store: ReaderPodAppStore

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        List {
            Section("Quick Actions") {
                Button {
                    store.isPresentingSaveLinkSheet = true
                } label: {
                    Label("Save a link to your Queue", systemImage: "plus.circle.fill")
                }

                Button {
                    store.isPresentingSubscriptions = true
                } label: {
                    Label("Manage RSS Subscriptions", systemImage: "dot.radiowaves.up.forward")
                }

                Button {
                    store.isPresentingProPaywall = true
                } label: {
                    Label(
                        store.isProEntitled ? "ReaderPod Pro Active" : "Explore ReaderPod Pro",
                        systemImage: "sparkles"
                    )
                }
            }

            Section("Discover") {
                Text("Curated global essays, research blogs, and podcasts will stream here in feature 002 while keeping your Inbox and Queue strictly separate.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Discover")
    }
}

#Preview {
    NavigationStack {
        LibrarySearchView(store: ReaderPodAppStore.previewStore())
    }
}

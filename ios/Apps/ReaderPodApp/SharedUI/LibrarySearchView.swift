import ReaderPodCore
import SwiftUI

/// Matter-style Search Home (2x2 quick collections, Content Types, sortable Tags)
/// plus live full-text search across titles, authors, tags, notes, and offline text.
public struct LibrarySearchView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool
    @Environment(\.colorScheme) private var colorScheme
    @State private var tagSortOrder: TagSortOrder = .alphabetical

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private enum TagSortOrder: String, CaseIterable, Identifiable {
        case alphabetical
        case mostUsed

        var id: String { rawValue }

        var label: String {
            switch self {
            case .alphabetical: return "A–Z"
            case .mostUsed: return "Most Used"
            }
        }
    }

    private enum ContentTypeBucket: String, CaseIterable, Identifiable {
        case pdfs
        case newsletters
        case youtube
        case podcasts

        var id: String { rawValue }

        var title: String {
            switch self {
            case .pdfs: return "PDFs"
            case .newsletters: return "Newsletters"
            case .youtube: return "YouTube"
            case .podcasts: return "Podcasts"
            }
        }

        var systemImage: String {
            switch self {
            case .pdfs: return "doc.text.fill"
            case .newsletters: return "envelope.fill"
            case .youtube: return "play.rectangle.fill"
            case .podcasts: return "waveform"
            }
        }

        var tint: Color {
            switch self {
            case .pdfs: return .red
            case .newsletters: return .blue
            case .youtube: return Color(red: 0.88, green: 0.16, blue: 0.16)
            case .podcasts: return .purple
            }
        }

        func matches(_ item: LibraryItemViewModel) -> Bool {
            switch self {
            case .pdfs:
                return item.canonicalURL.lowercased().hasSuffix(".pdf")
                    || item.tags.contains { $0.lowercased() == "pdf" }
            case .newsletters:
                return item.state == .inbox
                    || item.sourceDomain.lowercased().contains("substack")
                    || item.tags.contains { $0.lowercased().contains("newsletter") }
            case .youtube:
                return item.sourceType == .youtube
            case .podcasts:
                return item.sourceType == .podcast
            }
        }
    }

    private struct TagCountItem: Identifiable {
        let tag: String
        let count: Int
        var id: String { tag }
    }

    private var results: [LibraryItemViewModel] {
        store.searchResults(for: store.searchQuery)
    }

    private var recentItems: [LibraryItemViewModel] {
        store.items.sorted { $0.savedAt > $1.savedAt }
    }

    private var favoriteItems: [LibraryItemViewModel] {
        store.items.filter(\.isFavorite).sorted { $0.savedAt > $1.savedAt }
    }

    private var archivedItems: [LibraryItemViewModel] {
        store.items.filter { $0.state == .archive }.sorted { $0.savedAt > $1.savedAt }
    }

    private var sortedTagCounts: [TagCountItem] {
        var counts: [String: Int] = [:]
        for item in store.items {
            for tag in item.tags {
                let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                counts[trimmed, default: 0] += 1
            }
        }
        let mapped = counts.map { TagCountItem(tag: $0.key, count: $0.value) }
        switch tagSortOrder {
        case .alphabetical:
            return mapped.sorted { $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending }
        case .mostUsed:
            return mapped.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending
            }
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var cardBackground: Color {
        Color(.secondarySystemGroupedBackground)
    }

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchHomeContent
            } else if results.isEmpty {
                ContentUnavailableView.search(text: store.searchQuery)
            } else {
                searchResultsList
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if #available(iOS 26.0, *) {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Search")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .topBarLeading) {
                    Text("Search")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
            }
        }
        .searchable(text: $store.searchQuery, prompt: "Titles, authors, tags, or text")
    }

    // MARK: - Matter Search Home

    private var searchHomeContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                quickCollectionsGrid
                contentTypesSection
                tagsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, store.audioPlayer.hasActiveSession ? 104 : 32)
        }
    }

    private var quickCollectionsGrid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 12),
            GridItem(.flexible(), spacing: 12)
        ]

        return LazyVGrid(columns: columns, spacing: 12) {
            NavigationLink {
                SearchCollectionListView(
                    title: "Recents",
                    emptyMessage: "Articles you recently saved or opened will appear here.",
                    items: recentItems,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Recents",
                    count: recentItems.count,
                    systemImage: "clock.fill",
                    iconColor: .purple
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SearchCollectionListView(
                    title: "Favorites",
                    emptyMessage: "Star articles you love to revisit them anytime.",
                    items: favoriteItems,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Favorites",
                    count: favoriteItems.count,
                    systemImage: "star.fill",
                    iconColor: .yellow
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                NotebookView(
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Highlights",
                    count: store.annotations.count,
                    systemImage: "quote.opening",
                    iconColor: .orange
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                ArchiveListView(
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Archive",
                    count: archivedItems.count,
                    systemImage: "archivebox.fill",
                    iconColor: .gray
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func quickCollectionCard(
        title: String,
        count: Int,
        systemImage: String,
        iconColor: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(iconColor, in: Circle())

                Spacer()

                Text("\(count)")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .monospacedDigit()
            }

            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title), \(count) items")
    }

    private var contentTypesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Content Types")
                .font(.headline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(ContentTypeBucket.allCases.enumerated()), id: \.element.id) { index, bucket in
                    let matchingItems = store.items
                        .filter { bucket.matches($0) }
                        .sorted { $0.savedAt > $1.savedAt }

                    NavigationLink {
                        SearchCollectionListView(
                            title: bucket.title,
                            emptyMessage: "No \(bucket.title.lowercased()) saved in your library yet.",
                            items: matchingItems,
                            store: store,
                            usesSplitDetailSelection: usesSplitDetailSelection
                        )
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: bucket.systemImage)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(bucket.tint)
                                .frame(width: 24)

                            Text(bucket.title)
                                .font(.body)
                                .foregroundStyle(.primary)

                            Spacer()

                            Text("\(matchingItems.count)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < ContentTypeBucket.allCases.count - 1 {
                        Divider()
                            .padding(.leading, 50)
                    }
                }
            }
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tags")
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)

                Spacer()

                Menu {
                    Picker("Sort Tags", selection: $tagSortOrder) {
                        ForEach(TagSortOrder.allCases) { order in
                            Text(order.label).tag(order)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.caption.weight(.semibold))
                        Text(tagSortOrder.label)
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Sort tags")
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                if sortedTagCounts.isEmpty {
                    Text("Tags you add to saved items will appear here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    ForEach(Array(sortedTagCounts.enumerated()), id: \.element.id) { index, entry in
                        let matchingItems = store.items
                            .filter { $0.tags.contains { $0.caseInsensitiveCompare(entry.tag) == .orderedSame } }
                            .sorted { $0.savedAt > $1.savedAt }

                        NavigationLink {
                            SearchCollectionListView(
                                title: "#\(entry.tag)",
                                emptyMessage: "No items tagged #\(entry.tag).",
                                items: matchingItems,
                                store: store,
                                usesSplitDetailSelection: usesSplitDetailSelection
                            )
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "number")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24)

                                Text(entry.tag)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                Spacer()

                                Text("\(entry.count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()

                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < sortedTagCounts.count - 1 {
                            Divider()
                                .padding(.leading, 50)
                        }
                    }
                }
            }
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    // MARK: - Live Search Results

    private var searchResultsList: some View {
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
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(surfaceBackground)
    }
}

// MARK: - Filtered Collection Drill-Down

private struct SearchCollectionListView: View {
    let title: String
    let emptyMessage: String
    let items: [LibraryItemViewModel]
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if items.isEmpty {
                ContentUnavailableView(
                    "Nothing Here Yet",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text(emptyMessage)
                )
            } else {
                List {
                    ForEach(items) { item in
                        Group {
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
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(surfaceBackground)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Discover entrypoint fallback shell kept for compatibility.
public struct DiscoverPlaceholderView: View {
    @Bindable var store: ReaderPodAppStore

    public init(store: ReaderPodAppStore) {
        self.store = store
    }

    public var body: some View {
        DiscoverView(store: store)
    }
}

#Preview {
    NavigationStack {
        LibrarySearchView(store: ReaderPodAppStore.previewStore())
    }
}

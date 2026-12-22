import ReaderPodCore
import SwiftUI
import UIKit

/// Browse the saved library or search its text in place.
public struct LibrarySearchView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var tagSortOrder: TagSortOrder = .mostRecent
    @State private var searchScope: SearchScope = .fullLibrary
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private enum SearchScope: String, CaseIterable, Identifiable {
        case queueOnly = "Queue"
        case fullLibrary = "All Library"

        var id: String { rawValue }
        var localizedLabel: String { self == .queueOnly ? String(localized: "Queue") : String(localized: "All Library") }
    }

    private enum TagSortOrder: String, CaseIterable, Identifiable {
        case mostRecent
        case mostArticles
        case aToZ

        var id: String { rawValue }

        var label: String {
            switch self {
            case .mostRecent: return String(localized: "Recently Used")
            case .mostArticles: return String(localized: "Most Saved")
            case .aToZ: return String(localized: "A–Z")
            }
        }
    }

    fileprivate enum ContentTypeBucket: String, CaseIterable, Identifiable, Hashable {
        case articles
        case newsletters
        case pdfs
        case youtube
        case podcasts

        var id: String { rawValue }

        var title: String {
            switch self {
            case .articles: return String(localized: "Articles")
            case .pdfs: return String(localized: "PDFs")
            case .newsletters: return String(localized: "Newsletters")
            case .youtube: return String(localized: "YouTube")
            case .podcasts: return String(localized: "Podcasts")
            }
        }

        /// System format icons used in the library directory.
        var systemImage: String {
            switch self {
            case .articles: return "doc.plaintext"
            case .pdfs: return "doc.text"
            case .newsletters: return "envelope"
            case .youtube: return "play.rectangle"
            case .podcasts: return "antenna.radiowaves.left.and.right"
            }
        }

        func matches(_ item: LibraryItemViewModel) -> Bool {
            switch self {
            case .articles: return ContentCategoryFilter.articles.matches(item)
            case .pdfs: return ContentCategoryFilter.pdfs.matches(item)
            case .newsletters: return ContentCategoryFilter.newsletters.matches(item)
            case .youtube: return ContentCategoryFilter.youtube.matches(item)
            case .podcasts: return ContentCategoryFilter.podcasts.matches(item)
            }
        }
    }

    private struct TagEntry: Identifiable {
        let tag: String
        let count: Int
        let latestSavedAt: Date
        var id: String { tag }
    }

    private var trimmedQuery: String {
        store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var scopedResults: [LibraryItemViewModel] {
        let base = store.searchResults(for: store.searchQuery)
        switch searchScope {
        case .queueOnly:
            return base.filter { $0.state == .queue }
        case .fullLibrary:
            return base
        }
    }

    private var sortedTags: [TagEntry] {
        var counts: [String: Int] = [:]
        var displayNames: [String: String] = [:]
        var latestDates: [String: Date] = [:]

        for item in store.items {
            var seenInItem: Set<String> = []
            for rawTag in item.tags {
                let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let canonicalKey = trimmed.lowercased()
                guard seenInItem.insert(canonicalKey).inserted else { continue }
                if displayNames[canonicalKey] == nil {
                    displayNames[canonicalKey] = trimmed
                }
                counts[canonicalKey, default: 0] += 1
                if let existing = latestDates[canonicalKey] {
                    if item.savedAt > existing { latestDates[canonicalKey] = item.savedAt }
                } else {
                    latestDates[canonicalKey] = item.savedAt
                }
            }
        }

        let mapped = counts.map { key, count in
            TagEntry(tag: displayNames[key] ?? key, count: count, latestSavedAt: latestDates[key] ?? .distantPast)
        }

        switch tagSortOrder {
        case .mostRecent:
            return mapped.sorted {
                if $0.latestSavedAt != $1.latestSavedAt { return $0.latestSavedAt > $1.latestSavedAt }
                return $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending
            }
        case .mostArticles:
            return mapped.sorted {
                if $0.count != $1.count { return $0.count > $1.count }
                return $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending
            }
        case .aToZ:
            return mapped.sorted { $0.tag.localizedCaseInsensitiveCompare($1.tag) == .orderedAscending }
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var cardBackground: Color {
        colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground)
    }

    private var cardShadowColor: Color {
        Color.black.opacity(colorScheme == .dark ? 0.25 : 0.05)
    }

    @ScaledMetric(relativeTo: .body) private var iconSize: CGFloat = 26
    @State private var showsSources = true
    @State private var showsFormats = true
    @State private var showsTags = true
    @State private var showAllSources = false
    private let recentSourcesLimit = 4

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if trimmedQuery.isEmpty {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    iPadSearchHome
                } else {
                    searchHomeContent
                }
            } else {
                searchResultsContent
            }
        }
        .searchable(text: $store.searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search your library")
        .searchScopes($searchScope) {
            ForEach(SearchScope.allCases) { scope in
                Text(scope.localizedLabel).tag(scope)
            }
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
        .safeAreaInset(edge: .bottom, spacing: 0) {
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
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle("Search")
        .toolbarTitleDisplayMode(usesSplitDetailSelection ? .inline : .inlineLarge)
        .toolbar {
            if !usesSplitDetailSelection {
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
    }

    // MARK: - Library directory

    private var searchHomeContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                collections
                sourcesSection
                directorySection("Formats", id: "search.formats", expanded: $showsFormats) {
                    ForEach(ContentTypeBucket.allCases) { bucket in
                        collectionLink(bucket.title, kind: .contentType(bucket)) {
                            Image(systemName: bucket.systemImage)
                        }
                        .accessibilityIdentifier("search.format.\(bucket.rawValue)")
                    }
                }
                tagsSection
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.md)
        }
        .scrollDismissesKeyboard(.interactively)
        .readerPodSoftScrollEdges()
    }

    private var collections: some View {
        directoryGroup {
            collectionLink(String(localized: "All Library"), kind: .recents) {
                Image(systemName: "books.vertical.fill")
            }
            collectionLink(String(localized: "Favorites"), kind: .favorites) {
                Image(systemName: "star.fill")
            }
            NavigationLink {
                NotebookView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                directoryRow(String(localized: "Highlights")) { Image(systemName: "highlighter") }
            }
            NavigationLink {
                ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                directoryRow(String(localized: "Archive")) { Image(systemName: "archivebox.fill") }
            }
        }
    }

    private var sourcesSection: some View {
        let sources = LibrarySource.directory(for: store.items)
        return directorySection("Sources", id: "search.sources", expanded: $showsSources) {
            if sources.isEmpty {
                emptyDirectory("Sources will appear here when you save articles.")
            } else {
                ForEach(sources.prefix(showAllSources ? sources.count : recentSourcesLimit), id: \.source) { entry in
                    collectionLink(entry.title, kind: .source(entry.source)) {
                        LibrarySourceIcon(source: entry.source, size: iconSize)
                    }
                    .accessibilityLabel("Saved items from \(entry.title)")
                    .accessibilityIdentifier("search.source.\(entry.source.domain)")
                }
                if sources.count > recentSourcesLimit {
                    Button {
                        showAllSources.toggle()
                    } label: {
                        directoryRow(showAllSources ? String(localized: "Show Less") : String(localized: "Show All Sources")) {
                            Image(systemName: showAllSources ? "chevron.up" : "ellipsis")
                        }
                    }
                }
            }
        }
    }

    private var tagsSection: some View {
        directorySection("Tags", id: "search.tags", expanded: $showsTags, hasSort: true) {
            let tags = sortedTags
            if tags.isEmpty {
                emptyDirectory("Tags you add to saved items will appear here.")
            } else {
                ForEach(tags) { entry in
                    collectionLink(entry.tag, kind: .tag(entry.tag), count: entry.count) {
                        Image(systemName: "tag")
                    }
                }
            }
        }
    }

    private func emptyDirectory(_ message: LocalizedStringKey) -> some View {
        Text(message)
            .font(DesignTokens.Typography.subheadline)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(DesignTokens.Spacing.lg)
    }

    private func directorySection<Rows: View>(
        _ title: LocalizedStringKey, id: String, expanded: Binding<Bool>, hasSort: Bool = false,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if hasSort && expanded.wrappedValue {
                    Menu {
                        Picker("Sort Tags", selection: $tagSortOrder) {
                            ForEach(TagSortOrder.allCases) { order in
                                Text(order.label).tag(order)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.up.arrow.down")
                            .frame(width: 44, height: 44)
                    }
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Sort tags")
                }
                Button {
                    expanded.wrappedValue.toggle()
                } label: {
                    HStack {
                        Text(title).foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.forward")
                            .font(.subheadline.weight(.bold))
                            .accessibilityHidden(true)
                    }
                    .font(.body.weight(.medium))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(id)
                .accessibilityValue(expanded.wrappedValue ? Text("Expanded") : Text("Collapsed"))
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            if expanded.wrappedValue { directoryGroup(rows) }
        }
    }

    private func directoryGroup<Rows: View>(@ViewBuilder _ rows: () -> Rows) -> some View {
        LazyVStack(spacing: 0, content: rows)
            .buttonStyle(.plain)
            .background(DesignTokens.Colors.groupedSurface)
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous))
    }

    private func collectionLink<Icon: View>(
        _ title: String, kind: SearchCollectionKind, count: Int? = nil, @ViewBuilder icon: () -> Icon
    ) -> some View {
        NavigationLink {
            SearchCollectionListView(
                title: title, kind: kind, store: store, usesSplitDetailSelection: usesSplitDetailSelection
            )
        } label: {
            directoryRow(title, count: count, icon: icon)
        }
    }

    private func directoryRow<Icon: View>(
        _ title: String, count: Int? = nil, @ViewBuilder icon: () -> Icon
    ) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            icon()
                .font(.title3)
                .frame(width: iconSize)
                .accessibilityHidden(true)
            HStack {
                Text(title)
                    .font(DesignTokens.Typography.body)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if let count {
                    Text(count, format: .number).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, DesignTokens.Spacing.md)
            .frame(minHeight: 49)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color(uiColor: .separator))
                    .frame(height: DesignTokens.Border.hairline)
                    .offset(y: DesignTokens.Border.hairline)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .contentShape(Rectangle())
    }

    // Preserve the iPad sidebar presentation; phones never enter this layout.
    private var iPadSearchHome: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                iPadCollectionsGrid
                contentTypesSection
                iPadTagsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .readerPodSoftScrollEdges()
    }

    private var iPadCollectionsGrid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)

        return LazyVGrid(columns: columns, spacing: 12) {
            NavigationLink {
                SearchCollectionListView(title: String(localized: "All Library"), kind: .recents, store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                PadSearchShortcutCard(
                    title: "All Library", systemImage: "clock.fill", iconColor: Color(red: 0.42, green: 0.42, blue: 0.85), count: store.items.count,
                    cardBackground: cardBackground,
                    cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SearchCollectionListView(title: String(localized: "Favorites"), kind: .favorites, store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                PadSearchShortcutCard(
                    title: "Favorites", systemImage: "star.fill", iconColor: Color(red: 0.78, green: 0.56, blue: 0.04), count: store.items.filter(\.isFavorite).count,
                    cardBackground: cardBackground,
                    cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                NotebookView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                let noteOnlyCount = store.items.filter { item in
                    !item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !store.hasAnnotations(for: item.id)
                }.count
                PadSearchShortcutCard(
                    title: "Highlights", systemImage: "highlighter", iconColor: Color(red: 0.91, green: 0.56, blue: 0.22), count: store.annotations.count + noteOnlyCount,
                    cardBackground: cardBackground,
                    cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                PadSearchShortcutCard(
                    title: "Archive", systemImage: "archivebox.fill", iconColor: Color(.systemGray), count: store.items.filter { $0.state == .archive }.count,
                    cardBackground: cardBackground,
                    cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var contentTypesSection: some View {
        let buckets: [ContentTypeBucket] = [.articles, .pdfs, .newsletters, .youtube, .podcasts]
        return VStack(alignment: .leading, spacing: 10) {
            Text("Formats")
                .font(.headline)
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 8)

            VStack(spacing: 0) {
                ForEach(Array(buckets.enumerated()), id: \.element.id) { index, bucket in
                    NavigationLink {
                        SearchCollectionListView(
                            title: bucket.title,
                            kind: .contentType(bucket),
                            store: store,
                            usesSplitDetailSelection: usesSplitDetailSelection
                        )
                    } label: {
                        let count = store.items.filter { bucket.matches($0) }.count
                        HStack(spacing: 14) {
                            Image(systemName: bucket.systemImage)
                                .font(.system(size: 16))
                                .foregroundStyle(.primary)
                                .frame(width: 22)

                            Text(bucket.title)
                                .font(.callout)
                                .foregroundStyle(.primary)

                            Spacer()

                            Text(verbatim: "\(count)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                        .accessibilityLabel(bucket.title)
                        .accessibilityValue(Text(verbatim: "\(count)"))
                    }
                    .buttonStyle(.plain)

                    if index < buckets.count - 1 {
                        Divider()
                            .padding(.leading, 54)
                            .padding(.trailing, 0)
                    }
                }
            }
            .modifier(PadSearchPanel(background: cardBackground, shadow: cardShadowColor))
        }
    }

    private var iPadTagsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tags")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)

                Spacer()

                Menu {
                    Picker("Sort Tags", selection: $tagSortOrder) {
                        ForEach(TagSortOrder.allCases) { order in
                            Text(order.label).tag(order)
                        }
                    }
                } label: {
                    Group {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Sort tags")
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                if sortedTags.isEmpty {
                    Text("Tags you add to saved items will appear here.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                } else {
                    ForEach(Array(sortedTags.enumerated()), id: \.element.id) { index, entry in
                        NavigationLink {
                            SearchCollectionListView(
                                title: entry.tag,
                                kind: .tag(entry.tag),
                                store: store,
                                usesSplitDetailSelection: usesSplitDetailSelection
                            )
                        } label: {
                            HStack {
                                Text(entry.tag)
                                    .font(.callout)
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Text(verbatim: "\(entry.count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                            .accessibilityLabel(entry.tag)
                            .accessibilityValue(Text(verbatim: "\(entry.count)"))
                        }
                        .buttonStyle(.plain)

                        if index < sortedTags.count - 1 {
                            Divider()
                                .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .modifier(PadSearchPanel(background: cardBackground, shadow: cardShadowColor))
        }
    }

    // MARK: - Scoped Live Search Results (Figma 33:2929)

    private var searchResultsContent: some View {
        VStack(spacing: 0) {
            if scopedResults.isEmpty && store.isLoadingEmptyLibrary {
                LibrarySearchLoadingResults { SearchResultRowView(item: $0, query: "") }
            } else if scopedResults.isEmpty {
                ContentUnavailableView {
                    Label("No Results", systemImage: "magnifyingglass")
                } description: {
                    Text(
                        searchScope == .queueOnly
                            ? "No Queue articles matched \"\(trimmedQuery)\"."
                            : "No articles matched \"\(trimmedQuery)\"."
                    )
                } actions: {
                    Button {
                        if searchScope == .queueOnly {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                searchScope = .fullLibrary
                            }
                        } else {
                            store.searchQuery = ""
                        }
                    } label: {
                        Text(searchScope == .queueOnly ? "Search All Saved" : "Clear Search")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .padding(.horizontal, 20)
                            .frame(minHeight: 44)
                            .readerPodGlassCapsule(prominent: true)
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(scopedResults) { item in
                        searchResultRowContainer(for: item)
                            .listRowBackground(surfaceBackground)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                            .modifier(LibraryItemActionsModifier(item: item, store: store))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .background(surfaceBackground)
                .readerPodSoftScrollEdges()
            }
        }
    }

    @ViewBuilder
    private func searchResultRowContainer(for item: LibraryItemViewModel) -> some View {
        Button {
            if usesSplitDetailSelection {
                store.selectedArticleID = item.id
            } else {
                activeReaderItem = item
            }
        } label: {
            SearchResultRowView(item: item, query: trimmedQuery)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LibraryItemActionsModifier: ViewModifier {
    let item: LibraryItemViewModel
    let store: ReaderPodAppStore

    func body(content: Content) -> some View {
        let isRead = item.progressRatio >= 0.95
        content
            .contextMenu {
                if item.state != .queue {
                    Button { store.moveItem(item.id, to: .queue) } label: {
                        Label("Move to Queue", systemImage: "bookmark")
                    }
                }
                if item.state != .archive {
                    Button { store.moveItem(item.id, to: .archive) } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                }
                Button { store.setReadStatus(itemID: item.id, isRead: !isRead) } label: {
                    Label(isRead ? "Mark as Unread" : "Mark as Read", systemImage: isRead ? "circle.inset.filled" : "checkmark.circle")
                }
                Button { store.toggleFavorite(item.id) } label: {
                    Label(item.isFavorite ? "Unfavorite" : "Favorite", systemImage: item.isFavorite ? "star.slash" : "star")
                }
                Button(role: .destructive) { store.deleteItem(item.id) } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(DesignTokens.Colors.destructive)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if item.state != .queue {
                    Button { store.moveItem(item.id, to: .queue) } label: {
                        Label("Queue", systemImage: "bookmark")
                    }
                    .tint(.blue)
                } else {
                    Button { store.setReadStatus(itemID: item.id, isRead: !isRead) } label: {
                        Label(isRead ? "Unread" : "Read", systemImage: isRead ? "circle.inset.filled" : "checkmark.circle")
                    }
                    .tint(.blue)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if item.state != .archive {
                    Button { store.moveItem(item.id, to: .archive) } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                    .tint(.indigo)
                }
                Button(role: .destructive) { store.deleteItem(item.id) } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(DesignTokens.Colors.destructive)
            }
    }
}

// MARK: - Filtered Collection Drill-Down (Figma 33:3051 & 33:3074)

private enum SearchCollectionKind: Equatable {
    case recents
    case favorites
    case contentType(LibrarySearchView.ContentTypeBucket)
    case source(LibrarySource)
    case tag(String)
}

private struct SearchCollectionListView: View {
    let title: String
    let kind: SearchCollectionKind
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var sortMode: CollectionSortMode = .mostRecent
    @State private var favoritesOnly: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    private enum CollectionSortMode: String, CaseIterable, Identifiable {
        case mostRecent = "Newest", titleAZ = "Title (A–Z)", readingTime = "Shortest"

        var id: String { rawValue }
        var localizedLabel: String {
            switch self {
            case .mostRecent: String(localized: "Newest")
            case .titleAZ: String(localized: "Title (A–Z)")
            case .readingTime: String(localized: "Shortest")
            }
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var liveItems: [LibraryItemViewModel] {
        switch kind {
        case .recents:
            return store.items
        case .favorites:
            return store.items.filter(\.isFavorite)
        case .contentType(let bucket):
            return store.items.filter { bucket.matches($0) }
        case .source(let source):
            return store.items.filter { $0.librarySource == source }
        case .tag(let tag):
            let cleanTarget = tag.trimmingCharacters(in: .whitespacesAndNewlines)
            return store.items.filter { item in
                item.tags.contains {
                    $0.trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(cleanTarget) == .orderedSame
                }
            }
        }
    }

    private var displayedItems: [LibraryItemViewModel] {
        let filtered = favoritesOnly ? liveItems.filter(\.isFavorite) : liveItems
        switch sortMode {
        case .mostRecent:
            if kind == .recents {
                return filtered.sorted { $0.savedAt > $1.savedAt }
            }
            return filtered.sorted { ($0.publishedAt ?? $0.savedAt) > ($1.publishedAt ?? $1.savedAt) }
        case .titleAZ:
            return filtered.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .readingTime:
            return filtered.sorted { $0.readingLengthSortKey < $1.readingLengthSortKey }
        }
    }

    private var emptyStateTitle: String {
        switch kind {
        case .recents: return String(localized: "Nothing Saved Yet")
        case .favorites: return String(localized: "No Favorites Yet")
        case .source: return String(localized: "No Saved Items")
        case .contentType: return String(localized: "No \(title) Yet")
        case .tag(let tag): return String(localized: "No Items Tagged \"\(tag)\"")
        }
    }

    private var emptyStateSymbol: String {
        switch kind {
        case .favorites: return "star"
        case .recents: return "tray"
        case .contentType(let bucket): return bucket.systemImage
        case .source: return "globe"
        case .tag: return "tag"
        }
    }

    private var emptyStateDescription: String {
        switch kind {
        case .favorites: return String(localized: "Star articles while reading to find them here.")
        case .recents: return String(localized: "Articles you save will appear here.")
        case .source: return String(localized: "Items you save from \(title) will appear here.")
        case .contentType: return String(localized: "Saved items in \(title) will appear here.")
        case .tag(let tag): return String(localized: "Articles tagged \(tag) will appear here.")
        }
    }

    var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if displayedItems.isEmpty {
                if favoritesOnly {
                    ContentUnavailableView {
                        Label("No Favorites in \(title)", systemImage: "star")
                    } description: {
                        Text("Star articles in \(title) to see them here.")
                    } actions: {
                        Button {
                            favoritesOnly = false
                        } label: {
                            Text("Show All")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .padding(.horizontal, 20)
                                .frame(minHeight: 44)
                                .readerPodGlassCapsule(prominent: true)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    ContentUnavailableView(
                        emptyStateTitle,
                        systemImage: emptyStateSymbol,
                        description: Text(emptyStateDescription)
                    )
                }
            } else {
                List {
                    if favoritesOnly {
                        HStack {
                            Button {
                                favoritesOnly = false
                            } label: {
                                HStack(spacing: 6) {
                                    Text("Favorites")
                                        .font(.system(size: 13, weight: .medium))
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                }
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 14)
                                .frame(height: 36)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove Favorites filter")

                            Spacer()
                        }
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 4, trailing: 16))
                    }

                    ForEach(displayedItems) { item in
                        let highlightCount = store.annotationCount(for: item.id)
                        Button {
                            if usesSplitDetailSelection {
                                store.selectedArticleID = item.id
                            } else {
                                activeReaderItem = item
                            }
                        } label: {
                            CollectionArticleRowView(
                                item: item,
                                highlightCount: highlightCount,
                                previewStyle: store.previewStyle
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .modifier(LibraryItemActionsModifier(item: item, store: store))
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .background(surfaceBackground)
                .readerPodSoftScrollEdges()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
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
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $activeReaderItem) { item in
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            } else {
                ArticleReaderView(item: item, store: store)
                    .toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        .toolbar {
            if !displayedItems.isEmpty || favoritesOnly {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $sortMode) {
                            ForEach(CollectionSortMode.allCases) { mode in
                                Text(mode.localizedLabel).tag(mode)
                            }
                        }

                        if kind != .favorites {
                            Divider()

                            Toggle("Favorites Only", isOn: $favoritesOnly)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                    }
                    .accessibilityLabel("\(title) options")
                }
            }
        }
    }
}

private struct CollectionArticleRowView: View {
    let item: LibraryItemViewModel
    let highlightCount: Int
    let previewStyle: ListPreviewStyle

    @Environment(\.colorScheme) private var colorScheme

    private var isCompleted: Bool { item.progressRatio >= 0.95 }
    private var isInProgress: Bool { item.progressRatio > 0.05 && item.progressRatio < 0.95 }

    private var formattedReadingTime: String {
        let safeMinutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(safeMinutes) * (1.0 - item.progressRatio))))
            return String(localized: "\(remaining) min left")
        }
        if safeMinutes >= 60 {
            let hours = safeMinutes / 60
            let remainder = safeMinutes % 60
            return remainder == 0 ? String(localized: "\(hours)h") : String(localized: "\(hours)h \(remainder)m")
        }
        return String(localized: "\(safeMinutes) min")
    }

    var body: some View {
        let imageDescriptor = ArticleEditorialMetadata.rowImageDescriptor(for: item)
        let sourceLabel = item.effectiveBylineDisplay
        let excerpt = previewStyle == .summary ? ArticleEditorialMetadata.displayExcerpt(for: item) : ""

        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: imageDescriptor,
                artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL),
                size: 40,
                cornerRadius: 10
            )

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 5) {
                    if isCompleted {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                        Text(verbatim: "·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.progressRatio)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(sourceLabel).lineLimit(1)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize()
                        .layoutPriority(1)
                    if item.shouldDisplayReadingTime {
                        Text(verbatim: "·").accessibilityHidden(true)
                        Text(formattedReadingTime)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

                if !excerpt.isEmpty {
                    Text(excerpt)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                if item.isFavorite || highlightCount > 0 || !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(red: 0.78, green: 0.56, blue: 0.04))
                                .accessibilityLabel("Favorited")
                        }

                        if highlightCount > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "doc.text")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(verbatim: "\(highlightCount)")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            }
                            .foregroundStyle(
                                colorScheme == .dark
                                    ? Color(red: 0.98, green: 0.86, blue: 0.45)
                                    : Color(red: 0.35, green: 0.28, blue: 0.14)
                            )
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                colorScheme == .dark
                                    ? Color(red: 0.98, green: 0.86, blue: 0.45).opacity(0.22)
                                    : Color(red: 0.94, green: 0.89, blue: 0.74),
                                in: Capsule()
                            )
                        }

                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
                        }
                        if item.tags.count > 3 {
                            TagOverflowBadge(count: item.tags.count - 3)
                                .lineLimit(1)
                        }
                    }
                    .padding(.top, 3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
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

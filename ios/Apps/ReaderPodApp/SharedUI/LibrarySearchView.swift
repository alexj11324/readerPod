import ReaderPodCore
import SwiftUI

/// Matter-style Search Home (Figma 05 · `28:308`):
/// Bottom floating `Search` pill with detached leading/trailing circular controls,
/// 2x2 shortcut cards with bare colored glyphs and no numeric counts,
/// Content Types with monochrome outline icons (no counts/chevrons),
/// plain-text Tags with 3-option sort menu (`Most recent`, `Most articles`, `A to Z`),
/// `Queue Only | Full Library` scoped Search Results with yellow-highlighted serif excerpts and colored tag pills,
/// and Recents/collection drill-down with `...` toolbar menu and row favorite/highlight/tag badges.
public struct LibrarySearchView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isSearchFieldFocused: Bool
    @State private var tagSortOrder: TagSortOrder = .mostRecent
    @State private var searchScope: SearchScope = .queueOnly

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private enum SearchScope: String, CaseIterable, Identifiable {
        case queueOnly = "Queue Only"
        case fullLibrary = "Full Library"

        var id: String { rawValue }
    }

    private enum TagSortOrder: String, CaseIterable, Identifiable {
        case mostRecent
        case mostArticles
        case aToZ

        var id: String { rawValue }

        var label: String {
            switch self {
            case .mostRecent: return "Most recent"
            case .mostArticles: return "Most articles"
            case .aToZ: return "A to Z"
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

        /// Monochrome outline SF symbols matching Figma 33:2854
        var systemImage: String {
            switch self {
            case .pdfs: return "doc.text"
            case .newsletters: return "envelope"
            case .youtube: return "play.rectangle"
            case .podcasts: return "antenna.radiowaves.left.and.right"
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

    private var recentItems: [LibraryItemViewModel] {
        store.items.sorted { $0.savedAt > $1.savedAt }
    }

    private var favoriteItems: [LibraryItemViewModel] {
        store.items.filter(\.isFavorite).sorted { $0.savedAt > $1.savedAt }
    }

    private var sortedTags: [TagEntry] {
        var counts: [String: Int] = [:]
        var latestDates: [String: Date] = [:]

        for item in store.items {
            for rawTag in item.tags {
                let trimmed = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                counts[trimmed, default: 0] += 1
                if let existing = latestDates[trimmed] {
                    if item.savedAt > existing { latestDates[trimmed] = item.savedAt }
                } else {
                    latestDates[trimmed] = item.savedAt
                }
            }
        }

        let mapped = counts.map { key, count in
            TagEntry(tag: key, count: count, latestSavedAt: latestDates[key] ?? .distantPast)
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

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if trimmedQuery.isEmpty {
                searchHomeContent
            } else {
                searchResultsContent
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomFloatingSearchBar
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
    }

    // MARK: - Bottom Floating Search Pill (Figma 33:2854 / 33:2929)

    private var bottomFloatingSearchBar: some View {
        HStack(spacing: 10) {
            Button {
                store.searchQuery = ""
                isSearchFieldFocused = false
            } label: {
                Image(systemName: "square.3.layers.3d.top.filled")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .background(cardBackground, in: Circle())
                    .shadow(color: cardShadowColor, radius: 8, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Return to library")

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)

                TextField("Search", text: $store.searchQuery)
                    .font(.body)
                    .focused($isSearchFieldFocused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                if !store.searchQuery.isEmpty {
                    Button {
                        store.searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search text")
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(cardBackground, in: Capsule())
            .shadow(color: cardShadowColor, radius: 8, y: 2)

            if !trimmedQuery.isEmpty || isSearchFieldFocused {
                Button {
                    store.searchQuery = ""
                    isSearchFieldFocused = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .background(cardBackground, in: Circle())
                        .shadow(color: cardShadowColor, radius: 8, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss search")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, store.audioPlayer.hasActiveSession ? 68 : 12)
    }

    // MARK: - Matter Search Home (Figma 33:2854)

    private var searchHomeContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 24) {
                quickCollectionsGrid
                contentTypesSection
                tagsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 24)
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
                    items: recentItems,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Recents",
                    systemImage: "clock.fill",
                    iconColor: Color(red: 0.42, green: 0.42, blue: 0.85)
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SearchCollectionListView(
                    title: "Favorites",
                    items: favoriteItems,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Favorites",
                    systemImage: "star.fill",
                    iconColor: Color(red: 0.90, green: 0.72, blue: 0.14)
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
                    systemImage: "quote.opening",
                    iconColor: Color(red: 0.91, green: 0.56, blue: 0.22)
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
                    systemImage: "archivebox.fill",
                    iconColor: Color(.systemGray)
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// 2x2 shortcut card: bare colored glyph + title, NO numeric count, crisp white card + subtle shadow.
    private func quickCollectionCard(
        title: String,
        systemImage: String,
        iconColor: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(iconColor)

            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: cardShadowColor, radius: 8, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }

    private var contentTypesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Content Types")
                .font(.system(size: 16, weight: .semibold))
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
                            items: matchingItems,
                            store: store,
                            usesSplitDetailSelection: usesSplitDetailSelection
                        )
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: bucket.systemImage)
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(.primary)
                                .frame(width: 22)

                            Text(bucket.title)
                                .font(.body)
                                .foregroundStyle(.primary)

                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < ContentTypeBucket.allCases.count - 1 {
                        Divider()
                            .padding(.leading, 52)
                    }
                }
            }
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: cardShadowColor, radius: 8, y: 2)
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tags")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                Menu {
                    Picker("Sort Tags", selection: $tagSortOrder) {
                        ForEach(TagSortOrder.allCases) { order in
                            Text(order.label).tag(order)
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 28)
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
                        let matchingItems = store.items
                            .filter { $0.tags.contains { $0.caseInsensitiveCompare(entry.tag) == .orderedSame } }
                            .sorted { $0.savedAt > $1.savedAt }

                        NavigationLink {
                            SearchCollectionListView(
                                title: entry.tag,
                                items: matchingItems,
                                store: store,
                                usesSplitDetailSelection: usesSplitDetailSelection
                            )
                        } label: {
                            HStack {
                                Text(entry.tag)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < sortedTags.count - 1 {
                            Divider()
                                .padding(.horizontal, 16)
                        }
                    }
                }
            }
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: cardShadowColor, radius: 8, y: 2)
        }
    }

    // MARK: - Scoped Live Search Results (Figma 33:2929)

    private var searchResultsContent: some View {
        VStack(spacing: 0) {
            // Queue Only | Full Library segmented pill control
            HStack(spacing: 0) {
                ForEach(SearchScope.allCases) { scope in
                    let isSelected = searchScope == scope
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            searchScope = scope
                        }
                    } label: {
                        Text(scope.rawValue)
                            .font(.subheadline.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(
                                isSelected ? Color(.tertiarySystemFill) : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(cardBackground, in: Capsule())
            .shadow(color: cardShadowColor, radius: 6, y: 2)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

            if scopedResults.isEmpty {
                VStack(spacing: 12) {
                    Text("No results for \"\(trimmedQuery)\".")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)

                    if searchScope == .queueOnly {
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                searchScope = .fullLibrary
                            }
                        } label: {
                            Text("Search Full Library")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.blue)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 9)
                                .background(Color.blue.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(scopedResults) { item in
                            searchResultRowContainer(for: item)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 24)
                }
            }
        }
    }

    @ViewBuilder
    private func searchResultRowContainer(for item: LibraryItemViewModel) -> some View {
        if usesSplitDetailSelection {
            Button {
                store.selectedArticleID = item.id
            } label: {
                SearchResultRowView(item: item, query: trimmedQuery)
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
                SearchResultRowView(item: item, query: trimmedQuery)
            }
            .buttonStyle(.plain)
        }
    }
}

// MARK: - Search Result Row with Yellow-Highlighted Serif Excerpt (Figma 33:2929)

private struct SearchResultRowView: View {
    let item: LibraryItemViewModel
    let query: String

    private var excerptSource: String {
        let needle = query.lowercased()
        if let block = item.blocks.first(where: { $0.plainText.lowercased().contains(needle) }) {
            return snippetAroundMatch(in: block.plainText, needle: needle)
        }
        if let segment = item.transcriptSegments.first(where: { $0.text.lowercased().contains(needle) }) {
            return snippetAroundMatch(in: segment.text, needle: needle)
        }
        if !item.summary.isEmpty {
            return item.summary
        }
        return item.blocks.first(where: { !$0.plainText.isEmpty })?.plainText ?? ""
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PublicationMonogramView(item: item)

            VStack(alignment: .leading, spacing: 5) {
                Text(highlightedText(item.title, matching: query))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !excerptSource.isEmpty {
                    Text(highlightedText(excerptSource, matching: query))
                        .font(.system(size: 14, design: .serif))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(highlightedText(item.authorsDisplay, matching: query))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }

    private func snippetAroundMatch(in text: String, needle: String) -> String {
        let lower = text.lowercased()
        guard let range = lower.range(of: needle) else { return text }
        let matchIndex = lower.distance(from: lower.startIndex, to: range.lowerBound)
        let startOffset = max(0, matchIndex - 56)
        let startIdx = text.index(text.startIndex, offsetBy: startOffset)
        let endOffset = min(text.count, matchIndex + needle.count + 110)
        let endIdx = text.index(text.startIndex, offsetBy: endOffset)
        let prefix = startOffset > 0 ? "…" : ""
        let suffix = endOffset < text.count ? "…" : ""
        return "\(prefix)\(text[startIdx..<endIdx])\(suffix)"
    }

    private func highlightedText(_ source: String, matching query: String) -> AttributedString {
        var attributed = AttributedString(source)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return attributed }

        var searchStart = attributed.startIndex
        while searchStart < attributed.endIndex,
              let range = attributed[searchStart..<attributed.endIndex].range(of: trimmed, options: .caseInsensitive) {
            attributed[range].backgroundColor = Color.yellow.opacity(0.45)
            searchStart = range.upperBound
        }
        return attributed
    }
}

// MARK: - Colored Tag Pill (Figma 33:2929 / 33:3074)

private struct ColoredTagPill: View {
    let tag: String

    private static let tagPalette: [Color] = [
        Color(red: 0.72, green: 0.45, blue: 0.45), // muted rose ("design")
        Color(red: 0.49, green: 0.69, blue: 0.56), // sage green ("mental")
        Color(red: 0.45, green: 0.57, blue: 0.75), // slate blue
        Color(red: 0.76, green: 0.58, blue: 0.36), // warm ochre
        Color(red: 0.58, green: 0.49, blue: 0.72)  // muted violet
    ]

    private var pillColor: Color {
        let lower = tag.lowercased()
        if lower == "design" { return Self.tagPalette[0] }
        if lower == "mental" { return Self.tagPalette[1] }
        let seed = lower.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Self.tagPalette[abs(seed) % Self.tagPalette.count]
    }

    var body: some View {
        Text(tag)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(pillColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

// MARK: - Filtered Collection Drill-Down (Figma 33:3051 & 33:3074)

private struct SearchCollectionListView: View {
    let title: String
    let items: [LibraryItemViewModel]
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var sortMode: CollectionSortMode = .mostRecent
    @State private var favoritesOnly: Bool = false

    private enum CollectionSortMode: String, CaseIterable, Identifiable {
        case mostRecent = "Most recent"
        case titleAZ = "Title (A to Z)"
        case readingTime = "Shortest first"

        var id: String { rawValue }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var displayedItems: [LibraryItemViewModel] {
        let filtered = favoritesOnly ? items.filter(\.isFavorite) : items
        switch sortMode {
        case .mostRecent:
            return filtered.sorted { $0.savedAt > $1.savedAt }
        case .titleAZ:
            return filtered.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        case .readingTime:
            return filtered.sorted { $0.estimatedMinutes < $1.estimatedMinutes }
        }
    }

    var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if displayedItems.isEmpty {
                // Minimal empty state matching Figma 33:3051
                Text("Nothing here yet.")
                    .font(.system(size: 17))
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(displayedItems) { item in
                        let highlightCount = store.annotations(for: item.id).count
                        Group {
                            if usesSplitDetailSelection {
                                Button {
                                    store.selectedArticleID = item.id
                                } label: {
                                    CollectionArticleRowView(item: item, highlightCount: highlightCount)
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

                                    CollectionArticleRowView(item: item, highlightCount: highlightCount)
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
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort", selection: $sortMode) {
                        ForEach(CollectionSortMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    Divider()

                    Toggle("Favorites Only", isOn: $favoritesOnly)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("\(title) options")
            }
        }
    }
}

private struct CollectionArticleRowView: View {
    let item: LibraryItemViewModel
    let highlightCount: Int

    private var dateLabel: String {
        let reference = item.publishedAt ?? item.savedAt
        let seconds = max(0, Date().timeIntervalSince(reference))
        if seconds < 86_400 {
            return "\(max(1, Int(seconds / 3600)))h ago"
        } else if seconds < 7 * 86_400 {
            return "\(Int(seconds / 86_400))d ago"
        } else {
            let year = Calendar.current.component(.year, from: reference)
            return "\(year)"
        }
    }

    private var isCompleted: Bool {
        item.state == .archive || item.progressRatio >= 0.92
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            PublicationMonogramView(item: item)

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
                        Text("·")
                            .accessibilityHidden(true)
                    }

                    Text(item.authorsDisplay)
                        .lineLimit(1)
                    Text("·")
                        .accessibilityHidden(true)
                    Text(dateLabel)
                        .fixedSize()
                    Text("·")
                        .accessibilityHidden(true)
                    Text("\(item.estimatedMinutes) min")
                        .fixedSize()
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

                if item.isFavorite || highlightCount > 0 || !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Color(red: 0.90, green: 0.72, blue: 0.14), in: Circle())
                        }

                        if highlightCount > 0 {
                            HStack(spacing: 3) {
                                Image(systemName: "doc.text")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("\(highlightCount)")
                                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            }
                            .foregroundStyle(Color(red: 0.35, green: 0.28, blue: 0.14))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color(red: 0.94, green: 0.89, blue: 0.74), in: Capsule())
                        }

                        ForEach(item.tags.prefix(3), id: \.self) { tag in
                            ColoredTagPill(tag: tag)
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

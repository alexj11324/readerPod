import ReaderPodCore
import SwiftUI

/// Matter-style Search Home (Figma 05 · `28:308`):
/// 2x2 shortcut cards with counts, Content Types & Tags with counts/chevrons,
/// `Queue Only | Full Library` scoped Search Results, and Recents/collection drill-down.
public struct LibrarySearchView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var searchScopeNamespace
    @State private var tagSortOrder: TagSortOrder = .mostRecent
    @State private var searchScope: SearchScope = .fullLibrary
    @State private var activeReaderItem: LibraryItemViewModel? = nil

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

    fileprivate enum ContentTypeBucket: String, CaseIterable, Identifiable, Hashable {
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
                return item.sourceDomain.lowercased().contains("substack")
                    || item.sourceDomain.lowercased().contains("beehiiv")
                    || item.sourceDomain.lowercased().contains("buttondown")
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

    public var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if trimmedQuery.isEmpty {
                searchHomeContent
            } else {
                searchResultsContent
            }
        }
        .searchable(text: $store.searchQuery, placement: .automatic, prompt: "Search")
        .navigationDestination(item: $activeReaderItem) { item in
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store)
            } else {
                ArticleReaderView(item: item, store: store)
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
        .readerPodSoftScrollEdges()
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
                    kind: .recents,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Recents",
                    systemImage: "clock.fill",
                    iconColor: Color(red: 0.42, green: 0.42, blue: 0.85),
                    count: store.items.count
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SearchCollectionListView(
                    title: "Favorites",
                    kind: .favorites,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection
                )
            } label: {
                quickCollectionCard(
                    title: "Favorites",
                    systemImage: "star.fill",
                    iconColor: Color(red: 0.78, green: 0.56, blue: 0.04),
                    count: store.items.filter(\.isFavorite).count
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
                    iconColor: Color(red: 0.91, green: 0.56, blue: 0.22),
                    count: store.annotations.count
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
                    iconColor: Color(.systemGray),
                    count: store.items.filter { $0.state == .archive }.count
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func quickCollectionCard(
        title: String,
        systemImage: String,
        iconColor: Color,
        count: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Image(systemName: systemImage)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(iconColor)

                Spacer(minLength: 4)

                Text("\(count)")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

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
        .accessibilityLabel("\(title), \(count)")
    }

    private var contentTypesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Content Types")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(ContentTypeBucket.allCases.enumerated()), id: \.element.id) { index, bucket in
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
                                .font(.system(size: 16, weight: .regular))
                                .foregroundStyle(.primary)
                                .frame(width: 22)

                            Text(bucket.title)
                                .font(.body)
                                .foregroundStyle(.primary)

                            Spacer()

                            Text("\(count)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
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
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                                    .foregroundStyle(.secondary)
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
            .background(cardBackground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: cardShadowColor, radius: 8, y: 2)
        }
    }

    // MARK: - Scoped Live Search Results (Figma 33:2929)

    private var searchResultsContent: some View {
        VStack(spacing: 0) {
            // Queue Only | Full Library segmented Liquid Glass pill control
            HStack(spacing: 4) {
                ForEach(SearchScope.allCases) { scope in
                    let isSelected = searchScope == scope
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            searchScope = scope
                        }
                    } label: {
                        Text(scope.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 44)
                            .background {
                                if isSelected {
                                    Capsule()
                                        .fill(Color.primary)
                                        .matchedGeometryEffect(id: "searchScopePill", in: searchScopeNamespace)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .readerPodGlassCapsule(prominent: false, interactive: false)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

            if scopedResults.isEmpty {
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
                        Text(searchScope == .queueOnly ? "Search Full Library" : "Clear Search")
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
                .background(surfaceBackground)
                .readerPodSoftScrollEdges()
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
            Button {
                activeReaderItem = item
            } label: {
                SearchResultRowView(item: item, query: trimmedQuery)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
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
                        Label("Move to Queue", systemImage: "square.3.layers.3d.top.filled")
                    }
                }
                if item.state != .archive {
                    Button { store.moveItem(item.id, to: .archive) } label: {
                        Label("Archive", systemImage: "archivebox")
                    }
                }
                Button { store.setReadStatus(itemID: item.id, isRead: !isRead) } label: {
                    Label(isRead ? "Mark as Unread" : "Mark as Read", systemImage: isRead ? "envelope.badge" : "checkmark.circle")
                }
                Button { store.toggleFavorite(item.id) } label: {
                    Label(item.isFavorite ? "Unfavorite" : "Favorite", systemImage: item.isFavorite ? "star.slash" : "star")
                }
                Button(role: .destructive) { store.deleteItem(item.id) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                if item.state != .queue {
                    Button { store.moveItem(item.id, to: .queue) } label: {
                        Label("Queue", systemImage: "square.3.layers.3d.top.filled")
                    }
                    .tint(.blue)
                } else {
                    Button { store.setReadStatus(itemID: item.id, isRead: !isRead) } label: {
                        Label(isRead ? "Unread" : "Read", systemImage: isRead ? "envelope.badge" : "checkmark.circle")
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
            }
    }
}

// MARK: - Search Result Row with Yellow-Highlighted Serif Excerpt (Figma 33:2929)

private struct SearchResultRowView: View {
    let item: LibraryItemViewModel
    let query: String

    @Environment(\.colorScheme) private var colorScheme

    private var queryTokens: [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
    }

    private var excerptSource: String {
        if let block = item.blocks.first(where: { $0.plainText.range(of: query, options: .caseInsensitive) != nil }) {
            return snippetAroundMatch(in: block.plainText, query: query)
        }
        if let segment = item.transcriptSegments.first(where: { $0.text.range(of: query, options: .caseInsensitive) != nil }) {
            return snippetAroundMatch(in: segment.text, query: query)
        }
        for token in queryTokens {
            if let block = item.blocks.first(where: { $0.plainText.range(of: token, options: .caseInsensitive) != nil }) {
                return snippetAroundMatch(in: block.plainText, query: token)
            }
            if let segment = item.transcriptSegments.first(where: { $0.text.range(of: token, options: .caseInsensitive) != nil }) {
                return snippetAroundMatch(in: segment.text, query: token)
            }
        }
        if !item.summary.isEmpty { return item.summary }
        return item.blocks.first(where: { !$0.plainText.isEmpty })?.plainText ?? ""
    }

    var body: some View {
        let artwork = ArticleEditorialMetadata.rowArtwork(for: item)
        let trimmedAuthors = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceLabel = trimmedAuthors.isEmpty
            ? item.sourceDomain.replacingOccurrences(of: "www.", with: "")
            : trimmedAuthors
        let safeMinutes = max(1, item.estimatedMinutes)
        let isCompleted = item.progressRatio >= 0.95
        let isInProgress = item.progressRatio > 0.05 && item.progressRatio < 0.95
        let readingTimeLabel = isInProgress
            ? "\(max(1, Int(ceil(Double(safeMinutes) * (1.0 - item.progressRatio))))) min left"
            : "\(safeMinutes) min"

        HStack(alignment: .top, spacing: 12) {
            SourceFaviconView(
                domain: item.sourceDomain,
                fallbackTitle: trimmedAuthors.isEmpty ? item.title : trimmedAuthors,
                artworkURL: artwork.url,
                size: 40,
                cornerRadius: 10,
                isCircular: artwork.isCircular
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(highlightedText(item.title, matching: query))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                if !excerptSource.isEmpty {
                    Text(highlightedText(excerptSource, matching: query))
                        .font(.system(size: 14, design: .serif))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 5) {
                    if isCompleted {
                        Image(systemName: "checkmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.green)
                            .accessibilityLabel("Read")
                        Text("·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.progressRatio)
                        Text("·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(highlightedText(sourceLabel, matching: query))
                            .lineLimit(1)
                        Text("·").accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize()
                        .layoutPriority(1)
                    Text("·").accessibilityHidden(true)
                    Text(readingTimeLabel)
                        .fixedSize()
                        .layoutPriority(1)
                    Text("·").accessibilityHidden(true)
                    Text(locationLabel(for: item.state))
                        .lineLimit(1)
                        .layoutPriority(1)
                }
                .font(.system(size: 13))
                .foregroundStyle(.secondary)

                if item.isFavorite || !item.tags.isEmpty {
                    HStack(spacing: 6) {
                        if item.isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(red: 0.78, green: 0.56, blue: 0.04))
                                .accessibilityLabel("Favorited")
                        }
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

    private func snippetAroundMatch(in text: String, query: String) -> String {
        guard let range = text.range(of: query, options: .caseInsensitive) else { return text }
        let startIdx = text.index(range.lowerBound, offsetBy: -56, limitedBy: text.startIndex) ?? text.startIndex
        let endIdx = text.index(range.upperBound, offsetBy: 110, limitedBy: text.endIndex) ?? text.endIndex
        let prefix = startIdx > text.startIndex ? "…" : ""
        let suffix = endIdx < text.endIndex ? "…" : ""
        return "\(prefix)\(text[startIdx..<endIdx])\(suffix)"
    }

    private func highlightedText(_ source: String, matching query: String) -> AttributedString {
        var attributed = AttributedString(source)
        let tokens = query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return attributed }

        let highlightBackground: Color = colorScheme == .dark
            ? Color(red: 0.96, green: 0.82, blue: 0.30).opacity(0.32)
            : Color(red: 242.0 / 255.0, green: 230.0 / 255.0, blue: 158.0 / 255.0)
        let highlightForeground: Color = colorScheme == .dark ? .white : .black

        for token in tokens {
            var searchStart = attributed.startIndex
            while searchStart < attributed.endIndex,
                  let range = attributed[searchStart..<attributed.endIndex].range(of: token, options: .caseInsensitive) {
                attributed[range].backgroundColor = highlightBackground
                attributed[range].foregroundColor = highlightForeground
                searchStart = range.upperBound
            }
        }
        return attributed
    }

    private func locationLabel(for state: LibraryState) -> String {
        switch state {
        case .queue: return "Queue"
        case .inbox: return "Inbox"
        case .archive: return "Archive"
        }
    }
}

// MARK: - Colored Tag Pill (Figma 33:2929 / 33:3074)

private struct ColoredTagPill: View {
    let tag: String

    private static let tagPalette: [Color] = [
        Color(red: 0.62, green: 0.22, blue: 0.25), // muted rose ("design")
        Color(red: 0.16, green: 0.44, blue: 0.26), // forest sage ("mental")
        Color(red: 0.20, green: 0.35, blue: 0.60), // slate blue
        Color(red: 0.56, green: 0.34, blue: 0.10), // warm ochre
        Color(red: 0.38, green: 0.26, blue: 0.58)  // muted violet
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

private enum SearchCollectionKind: Equatable {
    case recents
    case favorites
    case contentType(LibrarySearchView.ContentTypeBucket)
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
        case mostRecent = "Most recent"
        case titleAZ = "Title (A to Z)"
        case readingTime = "Shortest first"

        var id: String { rawValue }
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
        case .tag(let tag):
            return store.items.filter { item in
                item.tags.contains { $0.caseInsensitiveCompare(tag) == .orderedSame }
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
            return filtered.sorted { $0.estimatedMinutes < $1.estimatedMinutes }
        }
    }

    var body: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()

            if displayedItems.isEmpty {
                if favoritesOnly {
                    VStack(spacing: 14) {
                        Text("No favorite items in \(title).")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)

                        Button {
                            favoritesOnly = false
                        } label: {
                            Text("Show All")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .padding(.horizontal, 20)
                                .frame(height: 44)
                                .readerPodGlassCapsule(prominent: true)
                        }
                        .buttonStyle(.plain)
                    }
                } else {
                    // Minimal empty state matching Figma 33:3051
                    Text("Nothing here yet.")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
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
                                .readerPodGlassCapsule(prominent: false)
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
                        let highlightCount = store.annotations(for: item.id).count
                        Group {
                            if usesSplitDetailSelection {
                                Button {
                                    store.selectedArticleID = item.id
                                } label: {
                                    CollectionArticleRowView(
                                        item: item,
                                        highlightCount: highlightCount,
                                        previewStyle: store.previewStyle
                                    )
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    activeReaderItem = item
                                } label: {
                                    CollectionArticleRowView(
                                        item: item,
                                        highlightCount: highlightCount,
                                        previewStyle: store.previewStyle
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .listRowBackground(surfaceBackground)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .modifier(LibraryItemActionsModifier(item: item, store: store))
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
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $activeReaderItem) { item in
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store)
            } else {
                ArticleReaderView(item: item, store: store)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort", selection: $sortMode) {
                        ForEach(CollectionSortMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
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

private struct CompactReadingProgressRing: View {
    let progress: Double

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.25), lineWidth: 1.8)
            Circle()
                .trim(from: 0, to: min(max(progress, 0.02), 1.0))
                .stroke(Color.blue, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 12, height: 12)
        .accessibilityLabel("\(Int(progress * 100))% read")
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
            return "\(remaining) min left"
        }
        if safeMinutes >= 60 {
            let hours = safeMinutes / 60
            let remainder = safeMinutes % 60
            return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m"
        }
        return "\(safeMinutes) min"
    }

    var body: some View {
        let artwork = ArticleEditorialMetadata.rowArtwork(for: item)
        let trimmedAuthors = item.authorsDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
        let sourceLabel = trimmedAuthors.isEmpty
            ? item.sourceDomain.replacingOccurrences(of: "www.", with: "")
            : trimmedAuthors
        let excerpt = previewStyle == .summary ? ArticleEditorialMetadata.displayExcerpt(for: item) : ""

        HStack(alignment: .top, spacing: 12) {
            SourceFaviconView(
                domain: item.sourceDomain,
                fallbackTitle: trimmedAuthors.isEmpty ? item.title : trimmedAuthors,
                artworkURL: artwork.url,
                size: 40,
                cornerRadius: 10,
                isCircular: artwork.isCircular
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
                        Text("·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.progressRatio)
                        Text("·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(sourceLabel).lineLimit(1)
                        Text("·").accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize()
                        .layoutPriority(1)
                    Text("·").accessibilityHidden(true)
                    Text(formattedReadingTime)
                        .fixedSize()
                        .layoutPriority(1)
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
                                Text("\(highlightCount)")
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

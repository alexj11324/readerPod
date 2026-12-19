import ReaderPodCore
import SwiftUI
import UIKit

/// Compact collections and bottom search on iPhone; iPad keeps native split-view search.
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
        case pdfs
        case newsletters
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

        /// Monochrome outline SF symbols matching Figma 33:2854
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

    private var usesPhoneSearchHome: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !usesSplitDetailSelection
    }

    private var surfaceBackground: Color {
        if usesPhoneSearchHome, colorScheme == .light {
            return Color(red: 237 / 255, green: 237 / 255, blue: 236 / 255)
        }
        return ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var cardBackground: Color {
        if colorScheme == .dark { return Color(.secondarySystemGroupedBackground) }
        if usesPhoneSearchHome { return Color(red: 245 / 255, green: 245 / 255, blue: 244 / 255) }
        return Color(.systemBackground)
    }

    private var cardShadowColor: Color {
        Color.black.opacity(colorScheme == .dark ? 0.25 : 0.05)
    }

    private var cardOutline: Color {
        colorScheme == .dark ? Color.white.opacity(0.09) : Color.white.opacity(0.7)
    }

    private var searchSurface: some View {
        ZStack {
            surfaceBackground.ignoresSafeArea()
            if trimmedQuery.isEmpty {
                searchHomeContent
            } else {
                searchResultsContent
            }
        }
    }

    @ViewBuilder
    private var searchPresentation: some View {
        if usesPhoneSearchHome {
            searchSurface
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    LibrarySearchDock(
                        store: store,
                        surfaceBackground: surfaceBackground,
                        cardBackground: cardBackground,
                        cardOutline: cardOutline,
                        cardShadowColor: cardShadowColor
                    )
                }
                .toolbarVisibility(.hidden, for: .navigationBar, .tabBar)
        } else {
            searchSurface
                .searchable(text: $store.searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search your library")
        }
    }

    public var body: some View {
        searchPresentation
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
                    onDismiss: { store.dismissUndo() }
                )
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
        }
        .navigationTitle("Search")
        .toolbarTitleDisplayMode(usesSplitDetailSelection ? .inline : .inlineLarge)
        .toolbar {
            if !usesSplitDetailSelection && !usesPhoneSearchHome {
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

    private var searchHomeContent: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: usesPhoneSearchHome ? 22 : 24) {
                if usesPhoneSearchHome {
                    LibrarySearchTitle()
                        .padding(.horizontal, 2)
                }
                quickCollectionsGrid
                contentTypesSection
                tagsSection
            }
            .padding(.horizontal, 16)
            .padding(.top, usesPhoneSearchHome ? 0 : 10)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .readerPodSoftScrollEdges()
    }

    private var quickCollectionsGrid: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)
        let recentsTitle = usesPhoneSearchHome ? String(localized: "Recents") : String(localized: "All Library")

        return LazyVGrid(columns: columns, spacing: 12) {
            NavigationLink {
                SearchCollectionListView(title: recentsTitle, kind: .recents, store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                SearchHomeShortcutCard(
                    title: usesPhoneSearchHome ? "Recents" : "All Library", asset: "recents", systemImage: "clock.fill", iconColor: Color(red: 0.42, green: 0.42, blue: 0.85), count: store.items.count,
                    usesPhoneSearchHome: usesPhoneSearchHome, cardBackground: cardBackground,
                    cardOutline: cardOutline, cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                SearchCollectionListView(title: String(localized: "Favorites"), kind: .favorites, store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                SearchHomeShortcutCard(
                    title: "Favorites", asset: "favorites", systemImage: "star.fill", iconColor: Color(red: 0.78, green: 0.56, blue: 0.04), count: store.items.filter(\.isFavorite).count,
                    usesPhoneSearchHome: usesPhoneSearchHome, cardBackground: cardBackground,
                    cardOutline: cardOutline, cardShadowColor: cardShadowColor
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
                SearchHomeShortcutCard(
                    title: "Highlights", asset: "highlights", systemImage: "highlighter", iconColor: Color(red: 0.91, green: 0.56, blue: 0.22), count: store.annotations.count + noteOnlyCount,
                    usesPhoneSearchHome: usesPhoneSearchHome, cardBackground: cardBackground,
                    cardOutline: cardOutline, cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)

            NavigationLink {
                ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                SearchHomeShortcutCard(
                    title: "Archive", asset: "archive", systemImage: "archivebox.fill", iconColor: Color(.systemGray), count: store.items.filter { $0.state == .archive }.count,
                    usesPhoneSearchHome: usesPhoneSearchHome, cardBackground: cardBackground,
                    cardOutline: cardOutline, cardShadowColor: cardShadowColor
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var contentTypesSection: some View {
        let buckets = usesPhoneSearchHome ? ContentTypeBucket.allCases.filter { $0 != .articles } : ContentTypeBucket.allCases
        return VStack(alignment: .leading, spacing: 10) {
            Text(usesPhoneSearchHome ? "Content Types" : "Formats")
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
                            if usesPhoneSearchHome {
                                Image("SearchHome-\(bucket.rawValue)")
                                    .foregroundStyle(.primary)
                                    .accessibilityHidden(true)
                            } else {
                                Image(systemName: bucket.systemImage)
                                    .font(.system(size: 16))
                                    .foregroundStyle(.primary)
                                    .frame(width: 22)
                            }

                            Text(bucket.title)
                                .font(.callout)
                                .foregroundStyle(.primary)

                            Spacer()

                            if !usesPhoneSearchHome {
                                Text(verbatim: "\(count)")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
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
                            .padding(.trailing, usesPhoneSearchHome ? 16 : 0)
                    }
                }
            }
            .modifier(SearchHomePanel(background: cardBackground, outline: cardOutline, shadow: cardShadowColor, showsOutline: usesPhoneSearchHome))
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tags")
                    .font(.headline)
                    .foregroundStyle(usesPhoneSearchHome ? .secondary : .primary)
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
                        if usesPhoneSearchHome {
                            Image("SearchHome-sort")
                        } else {
                            Image(systemName: "arrow.up.arrow.down")
                                .font(.subheadline.weight(.medium))
                        }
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
                                if !usesPhoneSearchHome {
                                    Text(verbatim: "\(entry.count)")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .monospacedDigit()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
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
            .modifier(SearchHomePanel(background: cardBackground, outline: cardOutline, shadow: cardShadowColor, showsOutline: usesPhoneSearchHome))
        }
    }

    // MARK: - Scoped Live Search Results (Figma 33:2929)

    private var searchResultsContent: some View {
        VStack(spacing: 0) {
            if usesPhoneSearchHome {
                LibrarySearchTitle()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 18)
            }
            Picker("Search Scope", selection: $searchScope) {
                ForEach(SearchScope.allCases) { scope in
                    Text(usesPhoneSearchHome ? (scope == .queueOnly ? String(localized: "Queue Only") : String(localized: "Full Library")) : scope.localizedLabel).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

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

// MARK: - Search Result Row with Yellow-Highlighted Serif Excerpt (Figma 33:2929)

private struct SearchResultRowView: View {
    let item: LibraryItemViewModel
    let query: String

    @Environment(\.colorScheme) private var colorScheme

    private var queryTokens: [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init).filter { !$0.isEmpty }
    }

    private var excerptSource: String {
        let nonBoilerplateBlocks = item.blocks.filter {
            !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }
        if let block = nonBoilerplateBlocks.first(where: { $0.plainText.range(of: query, options: .caseInsensitive) != nil }) {
            return snippetAroundMatch(in: block.plainText, query: query)
        }
        if let segment = item.transcriptSegments.first(where: { $0.text.range(of: query, options: .caseInsensitive) != nil }) {
            return snippetAroundMatch(in: segment.text, query: query)
        }
        for token in queryTokens {
            if let block = nonBoilerplateBlocks.first(where: { $0.plainText.range(of: token, options: .caseInsensitive) != nil }) {
                return snippetAroundMatch(in: block.plainText, query: token)
            }
            if let segment = item.transcriptSegments.first(where: { $0.text.range(of: token, options: .caseInsensitive) != nil }) {
                return snippetAroundMatch(in: segment.text, query: token)
            }
        }
        return ArticleEditorialMetadata.displayExcerpt(for: item)
    }

    var body: some View {
        let sourceLabel = item.effectiveBylineDisplay
        let safeMinutes = max(1, item.estimatedMinutes)
        let isCompleted = item.progressRatio >= 0.95
        let isInProgress = item.progressRatio > 0.05 && item.progressRatio < 0.95
        let readingTimeLabel = isInProgress
            ? String(localized: "\(max(1, Int(ceil(Double(safeMinutes) * (1.0 - item.progressRatio))))) min left")
            : String(localized: "\(safeMinutes) min")

        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(descriptor: ArticleEditorialMetadata.rowImageDescriptor(for: item), artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL), size: 40, cornerRadius: 10)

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
                        Text(verbatim: "·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.progressRatio)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(highlightedText(sourceLabel, matching: query))
                            .lineLimit(1)
                        Text(verbatim: "·").accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize()
                        .layoutPriority(1)
                    if item.shouldDisplayReadingTime {
                        Text(verbatim: "·").accessibilityHidden(true)
                        Text(readingTimeLabel)
                            .fixedSize()
                            .layoutPriority(1)
                    }
                    Text(verbatim: "·").accessibilityHidden(true)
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
                        if item.tags.count > 3 {
                            TagOverflowBadge(count: item.tags.count - 3)
                                .lineLimit(1)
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
        case .queue: return String(localized: "Queue")
        case .inbox: return String(localized: "Feeds")
        case .archive: return String(localized: "Archive")
        }
    }
}

// MARK: - Colored Tag Pill (Figma 33:2929 / 33:3074)

struct ColoredTagPill: View {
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
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(pillColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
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
        case .contentType: return String(localized: "No \(title) Yet")
        case .tag(let tag): return String(localized: "No Items Tagged \"\(tag)\"")
        }
    }

    private var emptyStateSymbol: String {
        switch kind {
        case .favorites: return "star"
        case .recents: return "tray"
        case .contentType(let bucket): return bucket.systemImage
        case .tag: return "tag"
        }
    }

    private var emptyStateDescription: String {
        switch kind {
        case .favorites: return String(localized: "Star articles while reading to find them here.")
        case .recents: return String(localized: "Articles you save will appear here.")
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
            EntityLeadingArtworkView(descriptor: imageDescriptor, artworkRefererURL: ImageRefererPolicy.originReferer(forArticleURLString: item.canonicalURL), size: 40, cornerRadius: 10)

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

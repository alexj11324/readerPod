import ReaderPodCore
import SwiftUI

/// Saved collections are available before entering a search query.
/// 2x2 shortcut cards with counts, Formats & Tags with counts/chevrons,
/// `Queue | All Saved` scoped Search Results, and collection drill-down.
public struct LibrarySearchView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tagSortOrder: TagSortOrder = .mostRecent
    @State private var searchScope: SearchScope = .fullLibrary
    @State private var window: SearchWindow?
    @State private var pendingSearch: SearchRequest?
    @State private var searchID = UUID()
    @State private var activeReaderItem: LibraryItemViewModel? = nil

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private enum SearchScope: String, CaseIterable, Identifiable {
        case queueOnly = "Queue"
        case fullLibrary = "All Saved"

        var id: String { rawValue }
    }

    private enum TagSortOrder: String, CaseIterable, Identifiable {
        case mostRecent
        case mostArticles
        case aToZ

        var id: String { rawValue }

        var label: String {
            switch self {
            case .mostRecent: return "Recently Used"
            case .mostArticles: return "Most Saved"
            case .aToZ: return "A–Z"
            }
        }
    }

    fileprivate typealias ContentTypeBucket = ContentCategoryFilter

    private struct TagEntry: Identifiable {
        let tag: String
        let count: Int
        let latestSavedAt: Date
        var id: String { tag }
    }

    private var trimmedQuery: String {
        store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct SearchRequest: Hashable {
        let query: String
        let queue: Bool
        let owner: String?
        let epoch: UUID?
        let offline: Bool
    }

    private struct SearchWindow {
        let request: SearchRequest
        let presentationID = UUID()
        var hits = [LibrarySearchHit]()
        var next: LibrarySearchContinuation?
        var restarted = false
        var incomplete = false
    }

    private var request: SearchRequest {
        SearchRequest(query: trimmedQuery.precomposedStringWithCanonicalMapping, queue: searchScope == .queueOnly,
                      owner: store.signedReadingOwner, epoch: store.readingEpoch,
                      offline: store.isOfflineMode || store.apiClient == nil)
    }

    private var activeWindow: SearchWindow? { window?.request == request ? window : nil }

    private func matchingHit(_ item: LibraryItemViewModel) -> LibrarySearchHit? {
        guard let activeWindow, let owner = activeWindow.request.owner, item.readOwnerKey == owner,
              item.accessState == .publicFull || item.accessState == .authorizedFull else { return nil }
        return activeWindow.hits.first { $0.library_item_id == item.id && $0.article_id == item.articleID }
    }

    private var scopedResults: [LibraryItemViewModel] {
        let search = request
        let base = store.searchResults(for: search.query)
        let local = search.queue ? base.filter { $0.state == .queue } : base
        guard let activeWindow, let owner = search.owner else { return local }
        let membership = Dictionary(store.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var ordered: [LibraryItemViewModel] = []
        for hit in activeWindow.hits {
            guard let item = membership[hit.library_item_id], item.readOwnerKey == owner,
                  item.articleID == hit.article_id, !search.queue || item.state == .queue,
                  seen.insert(item.id).inserted else { continue }
            ordered.append(item)
        }
        return ordered + local.filter { seen.insert($0.id).inserted }
    }

    @MainActor
    private func performSearch(_ query: SearchRequest, continuePage: Bool = false) async {
        guard query == request else { return }
        if !continuePage { window = nil }
        guard !query.query.isEmpty, let owner = query.owner, let epoch = query.epoch,
              !query.offline, let api = store.apiClient else { return }
        var output = SearchWindow(request: query)
        if continuePage {
            guard pendingSearch != query, let activeWindow, activeWindow.next != nil else { return }
            output = activeWindow
            output.restarted = false
        }
        let id = UUID()
        searchID = id
        pendingSearch = query
        defer { if searchID == id { pendingSearch = nil } }
        func current() -> Bool { !Task.isCancelled && request == query && searchID == id }
        do {
            if !continuePage { try await Task.sleep(for: .milliseconds(260)) }
            guard current() else { return }
            let client = try await api.authorizedSnapshot()
            guard current() else { return }
            let slice: LibrarySearchSlice
            do {
                slice = try await client.searchLibraryWindow(
                    query: query.query, state: query.queue ? .queue : nil,
                    owner: owner, epoch: epoch, after: output.next
                )
            } catch is LibrarySearchChanged {
                // Only a proven stale cursor may restart, once, on this same
                // session. A result that is no longer present cannot stay open.
                guard current(), continuePage else { return }
                window = nil
                output = SearchWindow(request: query)
                output.restarted = true
                // A stale page may have contained an item moved or removed
                // on a peer. Refresh membership before merging local results.
                let updated = await store.refreshLibrary(forceInventory: true)
                guard current() else { return }
                guard updated else {
                    window = SearchWindow(request: query, incomplete: true)
                    return
                }
                slice = try await client.searchLibraryWindow(
                    query: query.query, state: query.queue ? .queue : nil, owner: owner, epoch: epoch
                )
            }
            guard current() else { return }
            let page = slice.page
            let local = Dictionary(store.items.filter { $0.readOwnerKey == owner }.map { ($0.id, $0.articleID) },
                                   uniquingKeysWith: { first, _ in first })
            if page.hits.contains(where: { local[$0.library_item_id] != $0.article_id }) {
                // A peer may have saved an item after our last pull. A search
                // hit alone is not authority to open a newly discovered body.
                let refreshed = await store.refreshLibrary(forceInventory: true)
                guard current() else { return }
                if !refreshed { output.incomplete = true }
            }
            output.next = slice.next
            output.hits.append(contentsOf: page.hits)
            window = output
        } catch {
            guard current() else { return }
            // No server snippets or locator jumps survive an unverified
            // response. Current on-device matches remain independently usable.
            window = SearchWindow(request: query, incomplete: true)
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
        .searchable(text: $store.searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search saved items")
        .task(id: request) { await performSearch(request) }
        .navigationDestination(item: $activeReaderItem) { item in
            ReaderContentDestination(item: item, store: store)
                .toolbarVisibility(.hidden, for: .tabBar)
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
        .navigationTitle("Library")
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
        .scrollDismissesKeyboard(.interactively)
        .readerPodSoftScrollEdges()
    }

    private var quickCollectionsGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

        return LazyVGrid(columns: columns, spacing: 12) {
            NavigationLink {
                SearchCollectionListView(title: "All Saved", kind: .recents, store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                quickCollectionCard(title: "All Saved", systemImage: "clock.fill", iconColor: Color(red: 0.42, green: 0.42, blue: 0.85), count: store.items.count)
            }
            .buttonStyle(.plain)

            NavigationLink {
                SearchCollectionListView(title: "Favorites", kind: .favorites, store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                quickCollectionCard(title: "Favorites", systemImage: "star.fill", iconColor: Color(red: 0.78, green: 0.56, blue: 0.04), count: store.items.filter(\.isFavorite).count)
            }
            .buttonStyle(.plain)

            NavigationLink {
                NotebookView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                let noteOnlyCount = store.items.filter { item in
                    !item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !store.hasAnnotations(for: item.id)
                }.count
                quickCollectionCard(title: "Highlights", systemImage: "quote.opening", iconColor: Color(red: 0.91, green: 0.56, blue: 0.22), count: store.annotations.count + noteOnlyCount)
            }
            .buttonStyle(.plain)

            NavigationLink {
                ArchiveListView(store: store, usesSplitDetailSelection: usesSplitDetailSelection)
            } label: {
                quickCollectionCard(title: "Archive", systemImage: "archivebox.fill", iconColor: Color(.systemGray), count: store.items.filter { $0.state == .archive }.count)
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
            Text("Formats")
                .font(.headline)
                .foregroundStyle(.primary)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(ContentTypeBucket.allCases.enumerated()), id: \.element.id) { index, bucket in
                    NavigationLink {
                        SearchCollectionListView(
                            title: bucket.label,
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

                            Text(bucket.label)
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
                    .font(.headline)
                    .foregroundStyle(.primary)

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
            Picker("Search Scope", selection: $searchScope) {
                ForEach(SearchScope.allCases) { scope in
                    Text(scope.rawValue).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 12)

            let results = scopedResults
            if pendingSearch == request {
                ProgressView("Searching your library").controlSize(.small).padding(.bottom, 8)
            } else if activeWindow?.incomplete == true || request.offline {
                Label("Showing available matches on this device", systemImage: "icloud.slash")
                    .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
                if !request.offline {
                    Button("Retry Search") {
                        let query = request
                        Task { await performSearch(query) }
                    }
                }
            } else if activeWindow?.restarted == true {
                Text("Your library changed. Showing updated results from the beginning.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
            }

            if results.isEmpty && pendingSearch == request {
                Spacer()
            } else if results.isEmpty {
                ContentUnavailableView {
                    Label(request.offline || activeWindow?.incomplete == true
                          ? "No Results on This Device" : "No Results", systemImage: "magnifyingglass")
                } description: {
                    Text(
                        searchScope == .queueOnly
                            ? "No items in Queue matched \"\(trimmedQuery)\"."
                            : "No saved items matched \"\(trimmedQuery)\"."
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
                    ForEach(results) { item in
                        searchResultRowContainer(for: item)
                            .listRowBackground(surfaceBackground)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 9, leading: 16, bottom: 9, trailing: 16))
                            .modifier(LibraryItemActionsModifier(item: item, store: store))
                    }
                    if activeWindow?.next != nil {
                        Button("Load more matches") {
                            let query = request
                            Task { await performSearch(query, continuePage: true) }
                        }
                        .disabled(pendingSearch == request)
                    }
                }
                .id(activeWindow?.presentationID)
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
        let hit = matchingHit(item)
        let local = store.annotations(for: item.id).first {
            $0.itemID == item.id && $0.articleID == item.articleID &&
            ($0.quotedText.localizedCaseInsensitiveContains(trimmedQuery)
                || $0.noteBody.localizedCaseInsensitiveContains(trimmedQuery))
        }
        let excerpt = local.map { $0.noteBody.localizedCaseInsensitiveContains(trimmedQuery) ? $0.noteBody : $0.quotedText }
        Button {
            let target = hit?.locator_id ?? local?.locatorID
            store.pendingJumpLocatorID = target?.isEmpty == false ? target : nil
            if usesSplitDetailSelection {
                store.selectedArticleID = item.id
            } else {
                activeReaderItem = item
            }
        } label: {
            SearchResultRowView(
                player: store.audioPlayer, item: item, query: trimmedQuery,
                verifiedSnippet: hit?.snippet ?? excerpt, confirmedLink: store.isConfirmedLibraryLink(item)
            )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LibraryItemActionsModifier: ViewModifier {
    let item: LibraryItemViewModel
    let store: ReaderPodAppStore

    func body(content: Content) -> some View {
        let isRead = item.isCompleted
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
                .tint(DesignTokens.Colors.destructive)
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
                .tint(DesignTokens.Colors.destructive)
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
        case mostRecent = "Newest"
        case titleAZ = "Title (A–Z)"
        case readingTime = "Shortest"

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
            return filtered.sorted { $0.estimatedMinutes < $1.estimatedMinutes }
        }
    }

    private var emptyStateTitle: String {
        switch kind {
        case .recents: return "Nothing Saved Yet"
        case .favorites: return "No Favorites Yet"
        case .contentType: return "No \(title) Yet"
        case .tag(let tag): return "No Items Tagged \"\(tag)\""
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
        case .favorites: return "Star a saved item to find it here."
        case .recents: return "Articles you save will appear here."
        case .contentType: return "Saved items in \(title) will appear here."
        case .tag(let tag): return "Articles tagged \(tag) will appear here."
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
                        Text("Star items in \(title) to see them here.")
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
                                player: store.audioPlayer,
                                item: item,
                                highlightCount: highlightCount,
                                previewStyle: store.previewStyle,
                                confirmedLink: store.isConfirmedLibraryLink(item)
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
            ReaderContentDestination(item: item, store: store)
                .toolbarVisibility(.hidden, for: .tabBar)
        }
        .toolbar {
            if !displayedItems.isEmpty || favoritesOnly {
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
}

struct CompactReadingProgressRing: View {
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
    let player: AudioPlayerController
    let item: LibraryItemViewModel
    let highlightCount: Int
    let previewStyle: ListPreviewStyle
    let confirmedLink: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var isCompleted: Bool { item.isCompleted }
    private var isInProgress: Bool { item.readingStatus == .inProgress }

    private var formattedReadingTime: String {
        let safeMinutes = max(1, item.estimatedMinutes)
        if isInProgress {
            let remaining = max(1, Int(ceil(Double(safeMinutes) * (1.0 - item.visibleReadingRatio))))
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
        let imageDescriptor = ArticleEditorialMetadata.rowImageDescriptor(for: item)
        let sourceLabel = item.effectiveBylineDisplay
        let excerpt = previewStyle == .summary ? ArticleEditorialMetadata.displayExcerpt(for: item) : ""

        HStack(alignment: .top, spacing: 12) {
            EntityLeadingArtworkView(
                descriptor: imageDescriptor,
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
                        Text("·").accessibilityHidden(true)
                    } else if isInProgress {
                        CompactReadingProgressRing(progress: item.visibleReadingRatio)
                        Text("·").accessibilityHidden(true)
                    }
                    if !sourceLabel.isEmpty {
                        Text(sourceLabel).lineLimit(1)
                        Text("·").accessibilityHidden(true)
                    }
                    Text(EditorialDateFormatter.calendarDateLabel(for: item.savedAt))
                        .fixedSize()
                        .layoutPriority(1)
                    if let media = item.mediaStateLabel(player, confirmedLink: confirmedLink) {
                        Text(media).fixedSize(horizontal: false, vertical: true)
                    }
                    if item.shouldDisplayReadingTime {
                        Text("·").accessibilityHidden(true)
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

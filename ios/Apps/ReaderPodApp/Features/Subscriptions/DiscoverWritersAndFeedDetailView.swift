import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Discover Writers Screen (Figma 32:1454, 32:1617, 32:2077)

struct DiscoverWritersView: View {
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText: String = ""
    @State private var feedErrorAlertMessage: String?
    @State private var localToastMessage: String?
    @State private var localToastUndoAction: (() -> Void)?
    @State private var localToastDismissTask: Task<Void, Never>?
    @State private var resolvingCustomURL: String?
    @State private var discoveredFeedURLByInput: [String: String] = [:]

    init(
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resolvedURLCandidate: (domain: String, feedURL: String)? {
        guard !trimmedQuery.isEmpty,
              FeedURLValidator.looksLikeFeedOrSiteInput(trimmedQuery),
              let normalized = FeedURLValidator.normalizedFeedURL(trimmedQuery, allowBareDomain: true) else {
            return nil
        }
        let domain = FeedURLValidator.siteDomain(forFeedURL: normalized) ?? normalized
        return (domain: domain, feedURL: normalized)
    }

    private var matchingWriters: [SuggestedWriter] {
        guard !trimmedQuery.isEmpty else { return [] }
        let needle = trimmedQuery.lowercased()
        return DiscoverWritersCatalog.all.filter {
            $0.name.lowercased().contains(needle) || $0.domain.lowercased().contains(needle)
        }
    }

    var body: some View {
        let followedFeedURLs = Set(store.subscriptions.map { FeedURLMatcher.normalize($0.feedURL) })
        let followedAuthorIDs = Set(store.subscriptions.compactMap { $0.authorID?.lowercased() })
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 22) {
                    if let candidate = resolvedURLCandidate {
                        urlResultRow(domain: candidate.domain, feedURL: candidate.feedURL)
                            .padding(.horizontal, 16)
                    }

                    if !trimmedQuery.isEmpty {
                        if !matchingWriters.isEmpty {
                            LazyVStack(spacing: 14) {
                                ForEach(matchingWriters) { writer in
                                    writerListRow(
                                        writer,
                                        isFollowed: isFollowed(
                                            writer,
                                            followedFeedURLs: followedFeedURLs,
                                            followedAuthorIDs: followedAuthorIDs
                                        )
                                    )
                                }
                            }
                            .padding(.horizontal, 16)
                        } else if resolvedURLCandidate == nil {
                            Text("No matching writers. Paste a website or RSS feed URL to follow directly.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                        }
                    } else {
                        ForEach(WriterCategory.allCases) { category in
                            categoryCarousel(
                                for: category,
                                followedFeedURLs: followedFeedURLs,
                                followedAuthorIDs: followedAuthorIDs
                            )
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 72)
            }
            .accessibilityIdentifier("discover.writers.scrollView")
            .readerPodSoftScrollEdges()
            .scrollDismissesKeyboard(.interactively)
            .background(surfaceBackground.ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(
                    message: localToastMessage,
                    undoTitle: localToastUndoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: localToastUndoAction.map { undo in
                        {
                            self.localToastDismissTask?.cancel()
                            undo()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.localToastMessage = nil
                                self.localToastUndoAction = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Discover Writers")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search or add feed URL"
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbarVisibility(.hidden, for: .tabBar)
        .task(id: trimmedQuery.isEmpty ? "catalog" : "search:\(trimmedQuery.lowercased())") {
            if !trimmedQuery.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            let candidates = (trimmedQuery.isEmpty ? DiscoverWritersCatalog.all : matchingWriters).prefix(25).map(\.batchLookupItem)
            guard !candidates.isEmpty else { return }
            _ = await AuthorDirectory.hydrateWritersBatch(Array(candidates))
        }
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(get: { feedErrorAlertMessage != nil }, set: { if !$0 { feedErrorAlertMessage = nil } })
        ) {
            Button("OK", role: .cancel) { feedErrorAlertMessage = nil }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    private func categoryCarousel(
        for category: WriterCategory,
        followedFeedURLs: Set<String>,
        followedAuthorIDs: Set<String>
    ) -> some View {
        let writers = DiscoverWritersCatalog.writers(in: category)
        return VStack(alignment: .leading, spacing: 12) {
            NavigationLink {
                WriterCategoryListView(
                    category: category,
                    writers: writers,
                    store: store,
                    usesSplitDetailSelection: usesSplitDetailSelection,
                    onToast: onToast
                )
            } label: {
                HStack(spacing: 4) {
                    Text(category.title)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(writers, id: \.id) { writer in
                        let followed = isFollowed(
                            writer,
                            followedFeedURLs: followedFeedURLs,
                            followedAuthorIDs: followedAuthorIDs
                        )
                        VStack(spacing: 8) {
                            NavigationLink {
                                AuthorDetailView(authorName: writer.name, sourceDomain: writer.domain, authorID: writer.canonicalAuthorID, feedURLHint: writer.feedURL, store: store)
                            } label: {
                                VStack(spacing: 6) {
                                    AuthorPortraitAvatarView(authorName: writer.name, domain: writer.domain, authorID: writer.canonicalAuthorID, size: 96, cornerRadius: 48, isCircular: true)

                                    VStack(spacing: 2) {
                                        Text(writer.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary).lineLimit(1).multilineTextAlignment(.center)
                                        Text(cleanedDomainSubtitle(for: writer)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                    }
                                    .frame(width: 96, height: 34, alignment: .top)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                toggleFollow(writer)
                            } label: {
                                Text(followed ? "Following" : "Follow")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(followed ? Color.primary : Color(uiColor: .systemBackground))
                                    .frame(width: 96, height: 34)
                                    .background(followed ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .accessibilityIdentifier("discover.writers.carousel.\(category.rawValue)")
            .readerPodSoftScrollEdges()
        }
    }

    private func urlResultRow(domain: String, feedURL: String) -> some View {
        let effectiveFeedURL = discoveredFeedURLByInput[feedURL] ?? feedURL
        let normalizedFeed = FeedURLMatcher.normalize(effectiveFeedURL)
        let normalizedInput = FeedURLMatcher.normalize(feedURL)
        let cleanDomain = FeedURLMatcher.normalizeDomain(domain)
        let isMultiAuthorCandidate = FeedURLMatcher.isMultiAuthorSource(domain: domain, feedURL: effectiveFeedURL)
        let existing = store.subscriptions.first {
            let subNorm = FeedURLMatcher.normalize($0.feedURL)
            return subNorm == normalizedFeed || subNorm == normalizedInput
        } ?? (isMultiAuthorCandidate || cleanDomain.isEmpty ? nil : store.subscriptions.first {
            !FeedURLMatcher.isMultiAuthorSource(domain: $0.siteDomain, feedURL: $0.feedURL)
                && FeedURLMatcher.normalizeDomain($0.siteDomain) == cleanDomain
        })
        let isResolving = resolvingCustomURL == feedURL
        return HStack(spacing: 12) {
            NavigationLink {
                FeedDetailView(store: store, target: .customURL(domain: domain, feedURL: effectiveFeedURL), usesSplitDetailSelection: usesSplitDetailSelection, onToast: onToast)
            } label: {
                HStack(spacing: 12) {
                    SourceFaviconView(domain: domain, fallbackTitle: domain, size: 44, cornerRadius: 10, preferSiteIconOnly: true)
                    Text(domain).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Button {
                if let existing {
                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                    showLocalToast(String(localized: "Unfollowed \(domain)")) { store.restoreSubscription(existing) }
                } else {
                    Task { @MainActor in await followCustomURL(domain: domain, inputURL: feedURL) }
                }
            } label: {
                SoftBlueFollowPill(isFollowing: existing != nil, isLoading: isResolving)
            }
            .buttonStyle(.plain)
            .disabled(isResolving)
        }
    }

    @MainActor
    private func followCustomURL(domain: String, inputURL: String) async {
        guard resolvingCustomURL == nil else { return }
        resolvingCustomURL = inputURL
        defer { resolvingCustomURL = nil }

        let candidateURL = discoveredFeedURLByInput[inputURL] ?? inputURL
        switch await store.validateAndSubscribeFeed(urlString: candidateURL, title: domain) {
        case .success(let subscription):
            discoveredFeedURLByInput[inputURL] = subscription.feedURL
            showLocalToast(String(localized: "Following \(subscription.title)"))
        case .failure(let error):
            feedErrorAlertMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
        }
    }

    private func writerListRow(_ writer: SuggestedWriter, isFollowed followed: Bool) -> some View {
        HStack(spacing: 12) {
            NavigationLink {
                AuthorDetailView(authorName: writer.name, sourceDomain: writer.domain, authorID: writer.canonicalAuthorID, feedURLHint: writer.feedURL, store: store)
            } label: {
                HStack(spacing: 12) {
                    AuthorPortraitAvatarView(authorName: writer.name, domain: writer.domain, authorID: writer.canonicalAuthorID, size: 44, cornerRadius: 22, isCircular: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(writer.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                        Text(writer.domain).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Button { toggleFollow(writer) } label: { SoftBlueFollowPill(isFollowing: followed) }
                .buttonStyle(.plain)
        }
    }

    private func cleanedDomainSubtitle(for writer: SuggestedWriter) -> String {
        let domain = writer.domain.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "www.", with: "")
        if !domain.isEmpty { return domain }
        return (URL(string: writer.feedURL)?.host ?? "").replacingOccurrences(of: "www.", with: "")
    }

    private func matchingSubscription(for writer: SuggestedWriter) -> FeedSubscriptionItem? {
        let targetID = writer.canonicalAuthorID.lowercased()
        let normalizedFeed = FeedURLMatcher.normalize(writer.feedURL)
        return store.subscriptions.first { sub in
            sub.authorID?.lowercased() == targetID || FeedURLMatcher.normalize(sub.feedURL) == normalizedFeed
        }
    }

    private func isFollowed(_ writer: SuggestedWriter, followedFeedURLs: Set<String>, followedAuthorIDs: Set<String>) -> Bool {
        followedAuthorIDs.contains(writer.canonicalAuthorID.lowercased()) || followedFeedURLs.contains(FeedURLMatcher.normalize(writer.feedURL))
    }

    private func toggleFollow(_ writer: SuggestedWriter) {
        if let existing = matchingSubscription(for: writer) {
            store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            showLocalToast(String(localized: "Unfollowed \(writer.name)")) { store.restoreSubscription(existing) }
        } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name, sourceKind: .writer, authorID: writer.canonicalAuthorID, authorAvatarURL: AuthorAvatarCache.url(authorID: writer.canonicalAuthorID, authorName: writer.name, domain: writer.domain)?.absoluteString) {
            showLocalToast(String(localized: "Following \(writer.name)"))
        } else {
            feedErrorAlertMessage = String(localized: "Couldn't subscribe to \"\(writer.name)\". Please verify the feed URL and try again.")
        }
    }

    private func showLocalToast(_ message: String, undoAction: (() -> Void)? = nil) {
        localToastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
            localToastUndoAction = undoAction
        }
        let duration: Duration = undoAction != nil ? .seconds(3.5) : .seconds(2.4)
        localToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                localToastMessage = nil
                localToastUndoAction = nil
            }
        }
    }
}

// MARK: - Popular on ReaderPod / Category List (Figma 32:1785)

struct WriterCategoryListView: View {
    let category: WriterCategory
    let writers: [SuggestedWriter]
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?
    @State private var localToastMessage: String?
    @State private var localToastUndoAction: (() -> Void)?
    @State private var localToastDismissTask: Task<Void, Never>?

    init(category: WriterCategory, writers: [SuggestedWriter], store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false, onToast: @escaping (String) -> Void) {
        self.category = category
        self.writers = writers
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 16) {
                    ForEach(writers) { writer in
                        let targetID = writer.canonicalAuthorID.lowercased()
                        let normalizedFeed = FeedURLMatcher.normalize(writer.feedURL)
                        let existing = store.subscriptions.first {
                            $0.authorID?.lowercased() == targetID || FeedURLMatcher.normalize($0.feedURL) == normalizedFeed
                        }

                        HStack(spacing: 12) {
                            NavigationLink {
                                AuthorDetailView(authorName: writer.name, sourceDomain: writer.domain, authorID: writer.canonicalAuthorID, feedURLHint: writer.feedURL, store: store)
                            } label: {
                                HStack(spacing: 12) {
                                    AuthorPortraitAvatarView(authorName: writer.name, domain: writer.domain, authorID: writer.canonicalAuthorID, size: 44, cornerRadius: 22, isCircular: true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(writer.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                                        Text(writer.domain).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer(minLength: 8)

                            Button {
                                if let existing {
                                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                                    showLocalToast(String(localized: "Unfollowed \(writer.name)")) { store.restoreSubscription(existing) }
                                } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name, sourceKind: .writer, authorID: writer.canonicalAuthorID, authorAvatarURL: AuthorAvatarCache.url(authorID: writer.canonicalAuthorID, authorName: writer.name, domain: writer.domain)?.absoluteString) {
                                    showLocalToast(String(localized: "Following \(writer.name)"))
                                } else {
                                    feedErrorAlertMessage = String(localized: "Couldn't subscribe to \"\(writer.name)\". Please verify the feed URL and try again.")
                                }
                            } label: {
                                SoftBlueFollowPill(isFollowing: existing != nil)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 72)
            }
            .readerPodSoftScrollEdges()
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(
                    message: localToastMessage,
                    undoTitle: localToastUndoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: localToastUndoAction.map { undo in
                        {
                            self.localToastDismissTask?.cancel()
                            undo()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.localToastMessage = nil
                                self.localToastUndoAction = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .task(id: category.id) {
            _ = await AuthorDirectory.hydrateWritersBatch(writers.prefix(25).map(\.batchLookupItem))
        }
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(get: { feedErrorAlertMessage != nil }, set: { if !$0 { feedErrorAlertMessage = nil } })
        ) {
            Button("OK", role: .cancel) { feedErrorAlertMessage = nil }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    private func showLocalToast(_ message: String, undoAction: (() -> Void)? = nil) {
        localToastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
            localToastUndoAction = undoAction
        }
        let duration: Duration = undoAction != nil ? .seconds(3.5) : .seconds(2.4)
        localToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                localToastMessage = nil
                localToastUndoAction = nil
            }
        }
    }
}

// MARK: - Pushed Feed Detail View (Figma 32:2140 / 32:2164)

struct FeedDetailView: View {
    @Bindable var store: ReaderPodAppStore
    let target: FeedDetailTarget
    let directoryItem: FeedDirectoryItemDTO?
    let usesSplitDetailSelection: Bool
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?
    @State private var localToastMessage: String?
    @State private var localToastUndoAction: (() -> Void)?
    @State private var localToastDismissTask: Task<Void, Never>?
    @State private var feedState = FeedStaleWhileRevalidateState<RSSFeedEntry>()
    @State private var isRetryingFeed: Bool = false
    @State private var resolvedFeedURL: String?
    @State private var resolvedFeedTitle: String?
    @State private var isResolvingFollow: Bool = false
    @State private var activeReaderItem: LibraryItemViewModel? = nil
    @State private var derivedSnapshot: DerivedFeedSnapshot? = nil

    private struct PreviewEntryRow: Identifiable, Equatable {
        let id: String
        let index: Int
        let entry: RSSFeedEntry
    }

    private struct DerivedFeedKey: Equatable {
        let feedURL: String
        let itemsDigest: Int
        let previewDigest: Int
    }

    private struct DerivedFeedSnapshot {
        let key: DerivedFeedKey
        let matchingItems: [LibraryItemViewModel]
        let filteredPreviewEntries: [PreviewEntryRow]
    }

    init(
        store: ReaderPodAppStore,
        target: FeedDetailTarget,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
        self.store = store
        self.target = target
        self.directoryItem = nil
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    init(
        store: ReaderPodAppStore,
        directoryItem: FeedDirectoryItemDTO,
        rsshubEnabled: Bool = FeedDirectoryService.shared.rsshubEnabled,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
        self.store = store
        self.directoryItem = directoryItem
        self.target = .customURL(
            domain: directoryItem.siteDomain,
            feedURL: directoryItem.effectiveFeedURL(rsshubEnabled: rsshubEnabled)
        )
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    private var effectiveFeedURL: String { resolvedFeedURL ?? target.feedURL }
    private var effectiveTitle: String {
        if let directoryItem, !directoryItem.title.isEmpty {
            return directoryItem.title
        }
        if case .customURL = target, let resolvedFeedTitle, !resolvedFeedTitle.isEmpty { return resolvedFeedTitle }
        return target.title
    }

    private var effectiveFallbackFeedURL: String? {
        directoryItem?.fallbackFeedURL
    }

    private var activeSubscription: FeedSubscriptionItem? {
        let normalizedEffective = AuthorIdentityMatcher.normalizedFeedURL(effectiveFeedURL)
        let normalizedTargetURL = AuthorIdentityMatcher.normalizedFeedURL(target.feedURL)
        let normalizedPrimaryDirURL = directoryItem.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) }
        let normalizedFallbackDirURL = directoryItem?.fallbackFeedURL.map(AuthorIdentityMatcher.normalizedFeedURL)

        // 1. Always match strictly by normalized feedURL first so multi-author feeds & rsshub:// routes never collide.
        if !normalizedEffective.isEmpty || !normalizedTargetURL.isEmpty,
           let byFeedURL = store.subscriptions.first(where: {
               let subNorm = AuthorIdentityMatcher.normalizedFeedURL($0.feedURL)
               return (!normalizedEffective.isEmpty && subNorm == normalizedEffective)
                   || (!normalizedTargetURL.isEmpty && subNorm == normalizedTargetURL)
                   || (normalizedPrimaryDirURL?.isEmpty == false && subNorm == normalizedPrimaryDirURL)
                   || (normalizedFallbackDirURL?.isEmpty == false && subNorm == normalizedFallbackDirURL)
           }) {
            return byFeedURL
        }

        // 2. Fallback rules scoped by target kind (never colliding across shared multi-author domains).
        if let directoryItem {
            if let authorID = directoryItem.authorID?.lowercased(), !authorID.isEmpty,
               let byAuthor = store.subscriptions.first(where: { $0.authorID?.lowercased() == authorID }) {
                return byAuthor
            }
            return nil
        }

        switch target {
        case .subscription(let sub):
            return store.subscriptions.first { $0.id == sub.id }
        case .suggested(let writer):
            let targetID = writer.canonicalAuthorID.lowercased()
            return store.subscriptions.first { $0.authorID?.lowercased() == targetID }
        case .customURL(let domain, _):
            let cleanDomain = FeedURLMatcher.normalizeDomain(domain)
            guard !cleanDomain.isEmpty, !AuthorIdentityMatcher.isSharedHostingDomain(cleanDomain) else { return nil }
            return store.subscriptions.first {
                !FeedURLMatcher.isMultiAuthorFeedURL($0.feedURL)
                    && FeedURLMatcher.normalizeDomain($0.siteDomain) == cleanDomain
            }
        }
    }

    private var isFollowing: Bool { activeSubscription != nil }
    private var isLoadingPreview: Bool { feedState.phase == .loading }
    private var previewEntries: [RSSFeedEntry] { feedState.entries }

    private var currentDerivedKey: DerivedFeedKey {
        var ih = Hasher()
        ih.combine(store.items.count)
        for item in store.items {
            ih.combine(item.id)
            ih.combine(item.state.rawValue)
            ih.combine(item.progressRatio >= 0.95)
            ih.combine(item.importStatus)
            ih.combine(item.bodyCompleteness.rawValue)
            ih.combine(item.contentVersion)
            ih.combine(item.isFavorite)
            ih.combine(item.publishedAt?.timeIntervalSinceReferenceDate)
        }
        var ph = Hasher()
        ph.combine(previewEntries.count)
        for entry in previewEntries { ph.combine(entry.link); ph.combine(entry.title) }
        return DerivedFeedKey(feedURL: effectiveFeedURL, itemsDigest: ih.finalize(), previewDigest: ph.finalize())
    }

    private var resolvedDerivedSnapshot: DerivedFeedSnapshot {
        let key = currentDerivedKey
        if let cached = derivedSnapshot, cached.key == key {
            return cached
        }
        return computeDerivedSnapshot(for: key)
    }

    private func rebuildDerivedSnapshotIfNeeded() {
        let key = currentDerivedKey
        guard derivedSnapshot?.key != key else { return }
        derivedSnapshot = computeDerivedSnapshot(for: key)
    }

    /// Computes matched library items and deduplicated preview rows in a single pass using canonical author_id / domain isolation (zero slug-substring false positives).
    private func computeDerivedSnapshot(for key: DerivedFeedKey) -> DerivedFeedSnapshot {
        let targetDomain = FeedURLMatcher.normalizeDomain(target.domain)
        let targetTitle = target.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let isMultiAuthor = FeedURLMatcher.isMultiAuthorSource(domain: target.domain, feedURL: target.feedURL, title: targetTitle)
        let targetNames: Set<String> = targetTitle.isEmpty ? [] : [targetTitle]
        let knownDomains: Set<String> = targetDomain.isEmpty ? [] : [targetDomain]
        let targetAuthorID: String? = switch target {
        case .suggested(let writer): writer.canonicalAuthorID
        case .subscription(let sub): sub.authorID
        case .customURL: nil
        }

        let matched = store.items.filter { item in
            AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetNames,
                targetDomain: targetDomain,
                isMultiAuthorHost: isMultiAuthor,
                itemAuthors: item.authors,
                itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain,
                itemCanonicalURL: item.canonicalURL,
                targetAuthorID: targetAuthorID,
                itemAuthorID: item.authorID,
                knownTargetDomains: knownDomains,
                requireDomainScopeWhenIDMissing: !knownDomains.isEmpty
            )
        }
        .sorted { ($0.publishedAt ?? $0.savedAt) > ($1.publishedAt ?? $1.savedAt) }

        let existingURLs = Set(matched.map { FeedURLMatcher.normalize($0.canonicalURL) })
        let existingTitles = Set(matched.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let sortedPreviews = previewEntries.filter { entry in
            let normLink = FeedURLMatcher.normalize(entry.link)
            let normTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normLink.isEmpty && existingURLs.contains(normLink) { return false }
            if !normTitle.isEmpty && existingTitles.contains(normTitle) { return false }
            return true
        }
        .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }

        var seenRowIDs = Set<String>()
        let rows: [PreviewEntryRow] = sortedPreviews.enumerated().map { idx, entry in
            let baseID = entry.link.isEmpty ? "preview-\(target.domain)-\(entry.title)-\(idx)" : entry.link
            let uniqueID = seenRowIDs.insert(baseID).inserted ? baseID : "\(baseID)#\(idx)"
            return PreviewEntryRow(id: uniqueID, index: idx, entry: entry)
        }
        return DerivedFeedSnapshot(key: key, matchingItems: matched, filteredPreviewEntries: rows)
    }

    /// Single source of truth for feed status errors — never contradicts a fresh successful load.
    private var unifiedFeedError: String? {
        if feedState.phase == .fresh || feedState.phase == .empty || feedState.phase == .loading {
            return nil
        }
        if let errMsg = feedState.lastError?.feedUserFacingMessage {
            return feedState.phase == .stale ? String(localized: "Showing cached posts · \(errMsg)") : errMsg
        }
        guard let sub = activeSubscription,
              sub.status == .error || sub.consecutiveFailures > 0,
              let code = sub.lastErrorCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            return nil
        }
        return code
    }

    @ViewBuilder
    private var feedHeaderIcon: some View {
        switch target {
        case .suggested(let writer):
            AuthorPortraitAvatarView(authorName: writer.name, domain: writer.domain, authorID: writer.canonicalAuthorID, size: 88, cornerRadius: 44, isCircular: true)
        case .subscription(let sub) where sub.sourceKind == .writer:
            AuthorPortraitAvatarView(authorName: sub.title, domain: sub.siteDomain, avatarURL: sub.authorAvatarURL.flatMap(URL.init(string:)), authorID: sub.authorID, size: 88, cornerRadius: 44, isCircular: true)
        case .subscription(let sub) where sub.sourceKind == .newsletter:
            NewsletterSenderBadgeView(senderName: sub.title, domain: sub.siteDomain, size: 88, cornerRadius: 22)
        default:
            SourceFaviconView(domain: target.domain, fallbackTitle: target.title, size: 88, cornerRadius: 22, isCircular: false, preferSiteIconOnly: true)
        }
    }

    var body: some View {
        let snapshot = resolvedDerivedSnapshot
        let matchedItems = snapshot.matchingItems
        let visiblePreviews = snapshot.filteredPreviewEntries

        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                VStack(spacing: 18) {
                    feedHeaderIcon
                        .padding(.top, 24)

                    VStack(spacing: 4) {
                        Text(effectiveTitle).font(.system(size: 24, weight: .bold)).foregroundStyle(.primary).multilineTextAlignment(.center)
                        if let subtitle = directoryItem?.subtitle, !subtitle.isEmpty {
                            Text(subtitle)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .padding(.horizontal, DesignTokens.Spacing.xl)
                        }
                        if !target.domain.isEmpty {
                            Text(FeedURLValidator.isRssHubScheme(effectiveFeedURL) ? effectiveFeedURL : target.domain)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Button {
                        if let sub = activeSubscription {
                            store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                            showLocalToast(String(localized: "Unfollowed \(effectiveTitle)")) { store.restoreSubscription(sub) }
                        } else if let directoryItem {
                            if store.subscribeFeed(
                                urlString: effectiveFeedURL,
                                title: directoryItem.title,
                                sourceKind: directoryItem.resolvedFollowedSourceKind,
                                authorID: directoryItem.authorID,
                                siteDomainOverride: directoryItem.siteDomain,
                                fallbackFeedURL: directoryItem.fallbackFeedURL
                            ) {
                                showLocalToast(String(localized: "Following \(directoryItem.title)"))
                            } else {
                                feedErrorAlertMessage = String(localized: "Couldn't subscribe to \"\(directoryItem.title)\". Please verify the feed URL and try again.")
                            }
                        } else if case .customURL = target {
                            Task { @MainActor in await followCustomFeedWithDiscovery() }
                        } else if store.subscribeFeed(urlString: effectiveFeedURL, title: effectiveTitle) {
                            showLocalToast(String(localized: "Following \(effectiveTitle)"))
                        } else {
                            feedErrorAlertMessage = String(localized: "Couldn't subscribe to \"\(effectiveTitle)\". Please verify the feed URL and try again.")
                        }
                    } label: {
                        Group {
                            if isResolvingFollow {
                                ProgressView().controlSize(.small).tint(Color(uiColor: .systemBackground))
                            } else {
                                Text(isFollowing ? "Following" : "Follow").font(.subheadline.weight(.semibold))
                            }
                        }
                        .foregroundStyle(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
                        .padding(.horizontal, 26)
                        .frame(minWidth: 110)
                        .frame(height: 40)
                        .background(isFollowing ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isResolvingFollow)
                    .accessibilityIdentifier("feed.detail.followButton")

                    if let feedError = unifiedFeedError, !isLoadingPreview {
                        let isRetrying = isRetryingFeed || isLoadingPreview
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(feedError).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                Task {
                                    isRetryingFeed = true
                                    defer { isRetryingFeed = false }
                                    await loadLiveFeedPreview(trigger: "manual_retry", isRetry: true)
                                }
                            } label: {
                                Text(isRetrying ? "Retrying…" : "Retry")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 36)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(isRetrying)
                            .opacity(isRetrying ? 0.6 : 1.0)
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.horizontal, 16)
                    }

                    if !matchedItems.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Recent Articles").font(.system(size: 16, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 12)

                            LazyVStack(spacing: 14) {
                                ForEach(matchedItems) { item in
                                    let highlightCount = store.annotationCount(for: item.id)
                                    Button { openLibraryItem(item) } label: {
                                        LibraryRowView(item: item, previewStyle: store.previewStyle, highlightCount: highlightCount)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                    }

                    if isLoadingPreview && visiblePreviews.isEmpty {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading latest feed entries…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 16)
                    } else if !visiblePreviews.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(matchedItems.isEmpty ? "Latest from Feed" : "More from Feed")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 12)

                            LazyVStack(spacing: 14) {
                                ForEach(visiblePreviews) { row in
                                    let entry = row.entry
                                    let isSaved = isPreviewEntrySaved(entry, index: row.index)
                                    HStack(alignment: .top, spacing: 8) {
                                        Button { openPreviewEntry(entry, index: row.index) } label: {
                                            HStack(alignment: .top, spacing: 12) {
                                                SourceFaviconView(domain: target.domain, fallbackTitle: target.title, size: 40, cornerRadius: 10, isCircular: false, preferSiteIconOnly: true)
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(entry.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary).lineLimit(2).multilineTextAlignment(.leading)
                                                    if !entry.summary.isEmpty {
                                                        Text(entry.summary).font(.footnote).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                                                    }
                                                    Text(previewMetadataLine(for: entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .padding(.vertical, 2)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button { quickSavePreviewEntry(entry, index: row.index) } label: {
                                            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(isSaved ? .primary : .secondary)
                                                .frame(minWidth: 44, minHeight: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(isSaved ? "Remove \(entry.title) from Queue" : "Save \(entry.title) to Queue")
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                    } else if matchedItems.isEmpty && unifiedFeedError == nil {
                        VStack(spacing: 12) {
                            Text("No articles from \(target.title) in your library yet.").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            Text("New posts from this feed will appear in your Feeds when they publish.").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                        .padding(.top, 32)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 72)
            }
            .accessibilityIdentifier("feed.detail.scrollView")
            .readerPodSoftScrollEdges()
            .refreshable {
                await loadLiveFeedPreview(trigger: "pull_to_refresh", isRetry: false)
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(
                    message: localToastMessage,
                    undoTitle: localToastUndoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: localToastUndoAction.map { undo in
                        {
                            self.localToastDismissTask?.cancel()
                            undo()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.localToastMessage = nil
                                self.localToastUndoAction = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle(effectiveTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationDestination(item: $activeReaderItem) { item in
            if item.isTranscriptItem {
                TranscriptReaderView(item: item, store: store).toolbarVisibility(.hidden, for: .tabBar)
            } else {
                ArticleReaderView(item: item, store: store).toolbarVisibility(.hidden, for: .tabBar)
            }
        }
        .onAppear { rebuildDerivedSnapshotIfNeeded() }
        .onChange(of: currentDerivedKey) { _, _ in rebuildDerivedSnapshotIfNeeded() }
        .task(id: target.feedURL) { await loadLiveFeedPreview(trigger: "initial_open", isRetry: false) }
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(get: { feedErrorAlertMessage != nil }, set: { if !$0 { feedErrorAlertMessage = nil } })
        ) {
            Button("OK", role: .cancel) { feedErrorAlertMessage = nil }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    @MainActor
    private func followCustomFeedWithDiscovery() async {
        guard !isResolvingFollow else { return }
        isResolvingFollow = true
        defer { isResolvingFollow = false }
        switch await store.validateAndSubscribeFeed(
            urlString: effectiveFeedURL,
            title: effectiveTitle,
            fallbackFeedURL: effectiveFallbackFeedURL
        ) {
        case .success(let subscription):
            resolvedFeedURL = subscription.feedURL
            resolvedFeedTitle = subscription.title
            showLocalToast(String(localized: "Following \(subscription.title)"))
        case .failure(let error):
            feedErrorAlertMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
        }
    }

    @MainActor
    private func loadLiveFeedPreview(trigger: String = "initial_open", isRetry: Bool = false) async {
        let feedURL = effectiveFeedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feedURL.isEmpty, feedState.phase != .loading else { return }
        let timer = ReliabilityOperationTimer()
        feedState.beginRefresh()
        do {
            let result = try await EdgeCanonicalFeedClient.shared.fetchCanonicalFeed(
                from: feedURL,
                maxEntries: 15,
                etag: isRetry ? nil : feedState.etag,
                lastModified: isRetry ? nil : feedState.lastModified,
                discover: true,
                operationID: timer.operationID,
                fallbackFeedURL: effectiveFallbackFeedURL
            )
            guard !Task.isCancelled else {
                feedState.applyFailure(category: .cancelled, requestID: result.requestID)
                return
            }
            resolvedFeedURL = result.resolvedFeedURL.absoluteString
            if let title = result.feed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                resolvedFeedTitle = title
            }
            if result.feed.notModified {
                feedState.applyNotModified(etag: result.feed.etag, lastModified: result.feed.lastModified, requestID: result.requestID)
                if let sub = activeSubscription { store.clearSubscriptionFeedError(id: sub.id) }
            } else {
                feedState.applySuccess(entries: result.feed.entries, etag: result.feed.etag, lastModified: result.feed.lastModified, requestID: result.requestID)
                if let sub = activeSubscription {
                    _ = store.ingestAlreadyParsedFeed(result.feed, subscriptionID: sub.id, resolvedFeedURL: result.resolvedFeedURL.absoluteString)
                }
            }
            rebuildDerivedSnapshotIfNeeded()
            let fullCount = result.feed.entries.filter { $0.bodyCompleteness == .full }.count
            LiveServicesManager.reliabilityTelemetry.recordFeedRefreshCompleted(
                operationID: timer.operationID,
                sourceType: .rss,
                result: .success,
                durationMS: timer.elapsedMilliseconds(),
                feedCount: 1,
                failedCount: 0,
                itemsAdded: result.feed.entries.count,
                cacheHit: result.feed.notModified ? .disk : .network,
                networkState: ReliabilityNetworkState(isOffline: store.isOfflineMode),
                parserPath: result.parserPath,
                trigger: trigger,
                httpStatusBucket: ReliabilityErrorCategory.httpStatusBucket(for: result.upstreamStatus),
                fullEntryCount: fullCount,
                summaryOnlyCount: result.feed.entries.count - fullCount,
                isRetry: isRetry,
                requestID: result.requestID
            )
        } catch {
            guard !Task.isCancelled else {
                feedState.applyFailure(category: .cancelled)
                return
            }
            let detailedCat: FeedRefreshErrorCategory = (error as? RSSFeedFetcherError)?.errorCategory
                ?? FeedRefreshErrorCategory.classify(error, isDeviceOffline: store.isOfflineMode)
            let rssErr = error as? RSSFeedFetcherError
            feedState.applyFailure(category: detailedCat, retryAfterSeconds: rssErr?.retryAfterSeconds, requestID: rssErr?.requestID)
            LiveServicesManager.reliabilityTelemetry.recordFeedRefreshCompleted(
                operationID: timer.operationID,
                sourceType: .rss,
                result: detailedCat == .cancelled ? .cancelled : .failure,
                errorCategory: ReliabilityErrorCategory.fromFeedCategory(detailedCat),
                durationMS: timer.elapsedMilliseconds(),
                feedCount: 1,
                failedCount: detailedCat == .cancelled ? 0 : 1,
                itemsAdded: 0,
                cacheHit: .network,
                networkState: ReliabilityNetworkState(isOffline: store.isOfflineMode),
                parserPath: "edge_canonical",
                trigger: trigger,
                httpStatusBucket: ReliabilityErrorCategory.httpStatusBucket(for: rssErr?.upstreamStatus),
                isRetry: isRetry,
                requestID: rssErr?.requestID
            )
        }
    }

    private func openLibraryItem(_ item: LibraryItemViewModel) {
        if usesSplitDetailSelection, store.item(for: item.id) != nil {
            store.selectedArticleID = item.id
        } else {
            activeReaderItem = item
        }
    }

    private func estimatedPreviewMinutes(for entry: RSSFeedEntry) -> Int {
        guard entry.bodyCompleteness == .full else { return 0 }
        let text = entry.paragraphs.joined(separator: " ")
        let wordCount = text.split(whereSeparator: \.isWhitespace).count
        return max(1, wordCount / 220)
    }

    private func previewMetadataLine(for entry: RSSFeedEntry) -> String {
        var parts: [String] = []
        if let author = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty {
            parts.append(author)
        }
        if let pubDate = entry.publishedAt {
            parts.append(EditorialDateFormatter.shortLabel(for: pubDate))
        }
        let mins = estimatedPreviewMinutes(for: entry)
        if mins > 0 {
            parts.append(String(localized: "\(mins) min"))
        }
        return parts.joined(separator: " · ")
    }

    private func isPreviewEntrySaved(_ entry: RSSFeedEntry, index: Int) -> Bool {
        if !entry.link.isEmpty {
            return store.isCanonicalURLSaved(entry.link)
        }
        return store.isArticleIDSaved("feed-\(target.domain)-\(index)")
    }

    private func makePreviewCard(for entry: RSSFeedEntry, index: Int) -> DiscoverCardItem {
        let blocks = entry.contentBlocks(idPrefix: "feed-\(index)")
        let coverImageURL = entry.coverImageURL ?? entry.blocks.first(where: { $0.blockType == "image" })?.mediaRef
        let author = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthor = (author?.isEmpty == false) ? author! : effectiveTitle
        let stableID = entry.link.isEmpty ? "feed-\(target.domain)-\(index)" : "feed-\(entry.link)"
        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: entry.link,
            sourceName: effectiveTitle,
            sourceDomain: target.domain,
            authors: [resolvedAuthor],
            title: entry.title,
            summary: entry.summary,
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: max(1, min(60, estimatedPreviewMinutes(for: entry))),
            coverImageURL: coverImageURL,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: String(localized: "From \(effectiveTitle)"),
            publishedAt: entry.publishedAt ?? .distantPast,
            blocks: blocks,
            bodyCompleteness: entry.bodyCompleteness,
            contentVersion: entry.contentVersion
        )
    }

    private func quickSavePreviewEntry(_ entry: RSSFeedEntry, index: Int) {
        let card = makePreviewCard(for: entry, index: index)
        let saved = store.toggleDiscoverCardInQueue(card)
        showLocalToast(saved ? String(localized: "Saved to Queue") : String(localized: "Removed from Queue"))
    }

    private func openPreviewEntry(_ entry: RSSFeedEntry, index: Int) {
        let card = makePreviewCard(for: entry, index: index)
        let preview = store.makePreviewItem(from: card)
        openLibraryItem(preview)
    }

    private func showLocalToast(_ message: String, undoAction: (() -> Void)? = nil) {
        localToastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
            localToastUndoAction = undoAction
        }
        let duration: Duration = undoAction != nil ? .seconds(3.5) : .seconds(2.4)
        localToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                localToastMessage = nil
                localToastUndoAction = nil
            }
        }
    }
}

#Preview {
    NavigationStack {
        SubscriptionsView(store: ReaderPodAppStore.previewStore())
    }
}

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
    @FocusState private var isSearchFocused: Bool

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
        guard !trimmedQuery.isEmpty else { return nil }
        let candidateString: String
        if trimmedQuery.lowercased().hasPrefix("http://") || trimmedQuery.lowercased().hasPrefix("https://") {
            candidateString = trimmedQuery
        } else if trimmedQuery.contains(".") && !trimmedQuery.contains(" ") {
            candidateString = "https://\(trimmedQuery)"
        } else {
            return nil
        }
        guard let url = URL(string: candidateString), let host = url.host?.lowercased(), host.contains(".") else {
            return nil
        }
        return (domain: host, feedURL: url.absoluteString)
    }

    private var matchingWriters: [SuggestedWriter] {
        guard !trimmedQuery.isEmpty else { return [] }
        let needle = trimmedQuery.lowercased()
        return DiscoverWritersCatalog.all.filter {
            $0.name.lowercased().contains(needle) || $0.domain.lowercased().contains(needle)
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 22) {
                    // Search or add feed URL bar (Figma 32:1617 / 32:2077)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)

                        TextField("Search or add feed URL", text: $searchText)
                            .font(.subheadline)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .focused($isSearchFocused)
                            .onSubmit {
                                isSearchFocused = false
                            }

                        if !searchText.isEmpty {
                            Button {
                                searchText = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.tertiary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .readerPodGlassCapsule(prominent: false)
                    .padding(.horizontal, 16)

                    if let candidate = resolvedURLCandidate {
                        // Inline URL Feed Search Result (Figma 32:2077)
                        urlResultRow(domain: candidate.domain, feedURL: candidate.feedURL)
                            .padding(.horizontal, 16)
                    }

                    if !trimmedQuery.isEmpty {
                        if !matchingWriters.isEmpty {
                            LazyVStack(spacing: 14) {
                                ForEach(matchingWriters) { writer in
                                    writerListRow(writer)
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
                        // Horizontal category carousels (Figma 32:1454)
                        ForEach(WriterCategory.allCases) { category in
                            categoryCarousel(for: category)
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 72)
            }
            .readerPodSoftScrollEdges()
            .scrollDismissesKeyboard(.interactively)
            .background(surfaceBackground.ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(message: localToastMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Discover Writers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(
                get: { feedErrorAlertMessage != nil },
                set: { if !$0 { feedErrorAlertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                feedErrorAlertMessage = nil
            }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    private func categoryCarousel(for category: WriterCategory) -> some View {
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
                HStack(alignment: .top, spacing: 14) {
                    ForEach(writers, id: \.id) { writer in
                        let followed = isFollowed(writer)
                        VStack(spacing: 8) {
                            NavigationLink {
                                FeedDetailView(
                                    store: store,
                                    target: .suggested(writer),
                                    usesSplitDetailSelection: usesSplitDetailSelection,
                                    onToast: onToast
                                )
                            } label: {
                                VStack(spacing: 6) {
                                    SourceFaviconView(
                                        domain: writer.domain,
                                        fallbackTitle: writer.name,
                                        size: 96,
                                        cornerRadius: 20,
                                        isCircular: true
                                    )

                                    VStack(spacing: 2) {
                                        Text(writer.name)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                            .multilineTextAlignment(.center)

                                        Text(cleanedDomainSubtitle(for: writer))
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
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
                                    .readerPodGlassCapsule(prominent: !followed)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .readerPodSoftScrollEdges()
        }
    }

    private func urlResultRow(domain: String, feedURL: String) -> some View {
        let normalizedFeed = FeedURLMatcher.normalize(feedURL)
        let cleanDomain = FeedURLMatcher.normalizeDomain(domain)
        let isMultiAuthorCandidate = FeedURLMatcher.isMultiAuthorSource(domain: domain, feedURL: feedURL)
        let existing = store.subscriptions.first {
            FeedURLMatcher.normalize($0.feedURL) == normalizedFeed
        } ?? (isMultiAuthorCandidate || cleanDomain.isEmpty ? nil : store.subscriptions.first {
            !FeedURLMatcher.isMultiAuthorSource(domain: $0.siteDomain, feedURL: $0.feedURL)
                && FeedURLMatcher.normalizeDomain($0.siteDomain) == cleanDomain
        })
        return HStack(spacing: 12) {
            NavigationLink {
                FeedDetailView(
                    store: store,
                    target: .customURL(domain: domain, feedURL: feedURL),
                    usesSplitDetailSelection: usesSplitDetailSelection,
                    onToast: onToast
                )
            } label: {
                HStack(spacing: 12) {
                    SourceFaviconView(
                        domain: domain,
                        fallbackTitle: domain,
                        size: 44,
                        cornerRadius: 10
                    )

                    Text(domain)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Button {
                if let existing {
                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                    showLocalToast("Unfollowed \(domain)")
                } else if store.subscribeFeed(urlString: feedURL, title: domain) {
                    showLocalToast("Following \(domain)")
                } else {
                    feedErrorAlertMessage = "Couldn't subscribe to \"\(domain)\". Please verify the feed URL and try again."
                }
            } label: {
                SoftBlueFollowPill(isFollowing: existing != nil)
            }
            .buttonStyle(.plain)
        }
    }

    private func writerListRow(_ writer: SuggestedWriter) -> some View {
        let followed = isFollowed(writer)
        return HStack(spacing: 12) {
            NavigationLink {
                FeedDetailView(
                    store: store,
                    target: .suggested(writer),
                    usesSplitDetailSelection: usesSplitDetailSelection,
                    onToast: onToast
                )
            } label: {
                HStack(spacing: 12) {
                    SourceFaviconView(
                        domain: writer.domain,
                        fallbackTitle: writer.name,
                        size: 44,
                        cornerRadius: 11,
                        isCircular: true
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(writer.name)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(writer.domain)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 8)

            Button {
                toggleFollow(writer)
            } label: {
                SoftBlueFollowPill(isFollowing: followed)
            }
            .buttonStyle(.plain)
        }
    }

    private func cleanedDomainSubtitle(for writer: SuggestedWriter) -> String {
        let domain = writer.domain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "www.", with: "")
        if !domain.isEmpty { return domain }
        return (URL(string: writer.feedURL)?.host ?? "")
            .replacingOccurrences(of: "www.", with: "")
    }

    private func matchingSubscription(for writer: SuggestedWriter) -> FeedSubscriptionItem? {
        let normalizedFeed = FeedURLMatcher.normalize(writer.feedURL)
        if let byFeedURL = store.subscriptions.first(where: { FeedURLMatcher.normalize($0.feedURL) == normalizedFeed }) {
            return byFeedURL
        }
        return store.subscriptions.first {
            $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
        }
    }

    private func isFollowed(_ writer: SuggestedWriter) -> Bool {
        matchingSubscription(for: writer) != nil
    }

    private func toggleFollow(_ writer: SuggestedWriter) {
        if let existing = matchingSubscription(for: writer) {
            store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            showLocalToast("Unfollowed \(writer.name)")
        } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name) {
            showLocalToast("Following \(writer.name)")
        } else {
            feedErrorAlertMessage = "Couldn't subscribe to \"\(writer.name)\". Please verify the feed URL and try again."
        }
    }

    private func showLocalToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation(.easeInOut(duration: 0.2)) {
                if localToastMessage == message {
                    localToastMessage = nil
                }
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

    init(
        category: WriterCategory,
        writers: [SuggestedWriter],
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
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
                        let normalizedFeed = FeedURLMatcher.normalize(writer.feedURL)
                        let existing = store.subscriptions.first {
                            FeedURLMatcher.normalize($0.feedURL) == normalizedFeed
                        } ?? store.subscriptions.first {
                            $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
                        }

                        HStack(spacing: 12) {
                            NavigationLink {
                                FeedDetailView(
                                    store: store,
                                    target: .suggested(writer),
                                    usesSplitDetailSelection: usesSplitDetailSelection,
                                    onToast: onToast
                                )
                            } label: {
                                HStack(spacing: 12) {
                                    SourceFaviconView(
                                        domain: writer.domain,
                                        fallbackTitle: writer.name,
                                        size: 44,
                                        cornerRadius: 11,
                                        isCircular: AuthorDirectory.curatedSeedProfile(forDomain: writer.domain)?.isPersonalSite == true
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(writer.name)
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(writer.domain)
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer(minLength: 8)

                            Button {
                                if let existing {
                                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                                    showLocalToast("Unfollowed \(writer.name)")
                                } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name) {
                                    showLocalToast("Following \(writer.name)")
                                } else {
                                    feedErrorAlertMessage = "Couldn't subscribe to \"\(writer.name)\". Please verify the feed URL and try again."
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
                DiscoverDarkToastBar(message: localToastMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(
                get: { feedErrorAlertMessage != nil },
                set: { if !$0 { feedErrorAlertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                feedErrorAlertMessage = nil
            }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    private func showLocalToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation(.easeInOut(duration: 0.2)) {
                if localToastMessage == message {
                    localToastMessage = nil
                }
            }
        }
    }
}

struct SoftBlueFollowPill: View {
    let isFollowing: Bool

    var body: some View {
        Text(isFollowing ? "Following" : "Follow")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
            .padding(.horizontal, 16)
            .frame(height: 36)
            .readerPodGlassCapsule(prominent: !isFollowing)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

// MARK: - Feed URL Matching Helper

private enum FeedURLMatcher {
    static let multiAuthorDomains: Set<String> = [
        "theatlantic.com",
        "nytimes.com",
        "medium.com",
        "substack.com"
    ]

    static func normalize(_ urlString: String) -> String {
        var normalized = urlString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    static func normalizeDomain(_ domain: String) -> String {
        domain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "www.", with: "")
    }

    static func isMultiAuthorFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.lowercased()
        return lower.contains("/author/") || lower.contains("/column/")
    }

    static func isMultiAuthorSource(domain: String, feedURL: String) -> Bool {
        isMultiAuthorFeedURL(feedURL) || multiAuthorDomains.contains(normalizeDomain(domain))
    }

    static func authorSlug(from feedURL: String) -> String? {
        guard let url = URL(string: feedURL) else { return nil }
        let components = url.pathComponents
            .map { $0.lowercased() }
            .filter { $0 != "/" && !$0.isEmpty }
        if let idx = components.firstIndex(of: "author"), idx + 1 < components.count {
            return components[idx + 1]
        }
        if let idx = components.firstIndex(of: "column"), idx + 1 < components.count {
            return components[idx + 1]
        }
        return nil
    }
}

// MARK: - Pushed Feed Detail View (Figma 32:2140 / 32:2164)

struct FeedDetailView: View {
    @Bindable var store: ReaderPodAppStore
    let target: FeedDetailTarget
    let usesSplitDetailSelection: Bool
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?
    @State private var localToastMessage: String?
    @State private var previewEntries: [RSSFeedEntry] = []
    @State private var isLoadingPreview: Bool = false
    @State private var previewErrorMessage: String?
    @State private var activeReaderItem: LibraryItemViewModel? = nil
    @State private var quickSavedEntryKeys: Set<String> = []

    init(
        store: ReaderPodAppStore,
        target: FeedDetailTarget,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
        self.store = store
        self.target = target
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    private var activeSubscription: FeedSubscriptionItem? {
        let normalizedTargetURL = FeedURLMatcher.normalize(target.feedURL)

        // 1. Always match strictly by normalized feedURL first so multi-author feeds never collide.
        if !normalizedTargetURL.isEmpty,
           let byFeedURL = store.subscriptions.first(where: { FeedURLMatcher.normalize($0.feedURL) == normalizedTargetURL }) {
            return byFeedURL
        }

        // 2. Fallback rules scoped by target kind (never colliding across shared multi-author domains).
        switch target {
        case .subscription(let sub):
            return store.subscriptions.first { $0.id == sub.id }
        case .suggested(let writer):
            return store.subscriptions.first {
                $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
            }
        case .customURL(let domain, _):
            let cleanDomain = FeedURLMatcher.normalizeDomain(domain)
            guard !cleanDomain.isEmpty, !FeedURLMatcher.multiAuthorDomains.contains(cleanDomain) else {
                return nil
            }
            return store.subscriptions.first {
                !FeedURLMatcher.isMultiAuthorFeedURL($0.feedURL)
                    && FeedURLMatcher.normalizeDomain($0.siteDomain) == cleanDomain
            }
        }
    }

    private var isFollowing: Bool {
        activeSubscription != nil
    }

    private var matchingItems: [LibraryItemViewModel] {
        let targetDomain = FeedURLMatcher.normalizeDomain(target.domain)
        let targetTitle = target.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isMultiAuthor = FeedURLMatcher.isMultiAuthorSource(domain: target.domain, feedURL: target.feedURL)
        let slug = FeedURLMatcher.authorSlug(from: target.feedURL)

        return store.items.filter { item in
            let itemDomain = FeedURLMatcher.normalizeDomain(item.sourceDomain)
            let itemCanonical = item.canonicalURL.lowercased()
            let domainMatches = !targetDomain.isEmpty && !itemDomain.isEmpty && (
                itemDomain == targetDomain
                    || itemDomain.hasSuffix(".\(targetDomain)")
                    || targetDomain.hasSuffix(".\(itemDomain)")
            )
            let slugMatches = slug.map { !itemCanonical.isEmpty && itemCanonical.contains($0) } ?? false
            let authorMatches = !targetTitle.isEmpty && item.authorsDisplay.lowercased().contains(targetTitle)

            if isMultiAuthor {
                return slugMatches || authorMatches
            }
            return slugMatches || domainMatches || authorMatches
        }
        .sorted { ($0.publishedAt ?? $0.savedAt) > ($1.publishedAt ?? $1.savedAt) }
    }

    private var filteredPreviewEntries: [RSSFeedEntry] {
        let existingURLs = Set(matchingItems.map { FeedURLMatcher.normalize($0.canonicalURL) })
        let existingTitles = Set(matchingItems.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return previewEntries.filter { entry in
            let normLink = FeedURLMatcher.normalize(entry.link)
            let normTitle = entry.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normLink.isEmpty && existingURLs.contains(normLink) {
                return false
            }
            if !normTitle.isEmpty && existingTitles.contains(normTitle) {
                return false
            }
            return true
        }
        .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
    }

    private var activeSubscriptionError: String? {
        guard let sub = activeSubscription,
              sub.status == .error || sub.consecutiveFailures > 0,
              let code = sub.lastErrorCode?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty else {
            return nil
        }
        return code
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                VStack(spacing: 18) {
                    let isPersonalSite = AuthorDirectory.curatedSeedProfile(forDomain: target.domain)?.isPersonalSite == true
                    SourceFaviconView(
                        domain: target.domain,
                        fallbackTitle: target.title,
                        size: 88,
                        cornerRadius: 22,
                        isCircular: isPersonalSite
                    )
                    .padding(.top, 24)

                    VStack(spacing: 4) {
                        Text(target.title)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.center)

                        if !target.domain.isEmpty {
                            Text(target.domain)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Button {
                        if let sub = activeSubscription {
                            store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                            showLocalToast("Unfollowed \(target.title)")
                        } else if store.subscribeFeed(urlString: target.feedURL, title: target.title) {
                            showLocalToast("Following \(target.title)")
                        } else {
                            feedErrorAlertMessage = "Couldn't subscribe to \"\(target.title)\". Please verify the feed URL and try again."
                        }
                    } label: {
                        Text(isFollowing ? "Following" : "Follow")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
                            .padding(.horizontal, 26)
                            .frame(height: 40)
                            .readerPodGlassCapsule(prominent: !isFollowing)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if let subError = activeSubscriptionError {
                        let isRetrying = store.isRefreshingFeeds || isLoadingPreview
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(
                                    colorScheme == .dark
                                        ? Color(red: 1.0, green: 0.62, blue: 0.36)
                                        : Color(red: 0.72, green: 0.24, blue: 0.04)
                                )
                            Text(subError)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                Task {
                                    _ = await store.refreshAllRSSFeeds()
                                    await loadLiveFeedPreview()
                                }
                            } label: {
                                Text(isRetrying ? "Retrying…" : "Retry")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 36)
                                    .readerPodGlassCapsule(prominent: false)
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

                    if !matchingItems.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text("Recent Articles")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 12)

                            LazyVStack(spacing: 14) {
                                ForEach(matchingItems) { item in
                                    let highlightCount = store.annotations(for: item.id).count
                                    Button {
                                        openLibraryItem(item)
                                    } label: {
                                        LibraryRowView(
                                            item: item,
                                            previewStyle: store.previewStyle,
                                            highlightCount: highlightCount
                                        )
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                    }

                    if isLoadingPreview {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Loading latest feed entries…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 16)
                    } else if let previewErrorMessage {
                        VStack(spacing: 10) {
                            Text(previewErrorMessage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                            Button {
                                Task {
                                    await loadLiveFeedPreview()
                                }
                            } label: {
                                Text("Retry")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color(uiColor: .systemBackground))
                                    .padding(.horizontal, 18)
                                    .frame(height: 44)
                                    .readerPodGlassCapsule(prominent: true)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 16)
                    } else if !filteredPreviewEntries.isEmpty {
                        VStack(alignment: .leading, spacing: 14) {
                            Text(matchingItems.isEmpty ? "Latest from Feed" : "More from Feed")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.top, 12)

                            LazyVStack(spacing: 14) {
                                ForEach(Array(filteredPreviewEntries.enumerated()), id: \.offset) { idx, entry in
                                    let entryKey = previewEntryKey(for: entry, index: idx)
                                    let isSaved = isPreviewEntrySaved(entry, key: entryKey)
                                    HStack(alignment: .top, spacing: 8) {
                                        Button {
                                            openPreviewEntry(entry, index: idx)
                                        } label: {
                                            HStack(alignment: .top, spacing: 12) {
                                                SourceFaviconView(
                                                    domain: target.domain,
                                                    fallbackTitle: target.title,
                                                    size: 40,
                                                    cornerRadius: 10,
                                                    isCircular: isPersonalSite
                                                )
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(entry.title)
                                                        .font(.system(size: 16, weight: .semibold))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)

                                                    if !entry.summary.isEmpty {
                                                        Text(entry.summary)
                                                            .font(.footnote)
                                                            .foregroundStyle(.secondary)
                                                            .lineLimit(2)
                                                            .multilineTextAlignment(.leading)
                                                    }

                                                    Text(previewMetadataLine(for: entry))
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            }
                                            .padding(.vertical, 2)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            quickSavePreviewEntry(entry, index: idx)
                                        } label: {
                                            let savedGreen = colorScheme == .dark
                                                ? Color(red: 0.32, green: 0.82, blue: 0.46)
                                                : Color(red: 0.08, green: 0.48, blue: 0.20)
                                            Image(systemName: isSaved ? "checkmark" : "plus")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(isSaved ? savedGreen : .primary)
                                                .frame(width: 30, height: 30)
                                                .background(
                                                    Color(uiColor: .tertiarySystemFill),
                                                    in: Circle()
                                                )
                                                .frame(minWidth: 44, minHeight: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(isSaved ? "Saved to Queue" : "Save \(entry.title) to Queue")
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                    } else if matchingItems.isEmpty {
                        VStack(spacing: 12) {
                            Text("No articles from \(target.title) in your library yet.")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text("New posts from this feed will appear in your Inbox when they publish.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 36)
                        .padding(.top, 32)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 72)
            }
            .readerPodSoftScrollEdges()
            .refreshable {
                await loadLiveFeedPreview()
            }
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(message: localToastMessage)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(item: $activeReaderItem) { item in
            ArticleReaderView(item: item, store: store)
        }
        .task(id: target.feedURL) {
            await loadLiveFeedPreview()
        }
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(
                get: { feedErrorAlertMessage != nil },
                set: { if !$0 { feedErrorAlertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                feedErrorAlertMessage = nil
            }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    @MainActor
    private func loadLiveFeedPreview() async {
        let feedURL = target.feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !feedURL.isEmpty else { return }
        isLoadingPreview = true
        previewErrorMessage = nil
        defer { isLoadingPreview = false }

        do {
            let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: feedURL, maxEntries: 15)
            previewEntries = parsed.entries
        } catch {
            previewErrorMessage = Self.friendlyPreviewErrorMessage(for: error)
        }
    }

    private static func friendlyPreviewErrorMessage(for error: Error) -> String {
        if let feedError = error as? RSSFeedFetcherError {
            switch feedError {
            case .invalidURL:
                return "This feed address isn't valid. Check the URL and try again."
            case .httpError(let status):
                if status == 404 {
                    return "This feed couldn't be found right now."
                } else if status == 403 || status == 401 {
                    return "This feed requires access permissions and couldn't be loaded."
                } else if (500...599).contains(status) {
                    return "The publisher's server is temporarily unavailable. Try again later."
                }
                return "Couldn't reach this feed right now. Try again later."
            case .parseFailed:
                return "This site didn't return a readable RSS or Atom feed."
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "You're offline. Connect to the internet to load this feed."
            case .timedOut:
                return "The feed took too long to respond. Try again."
            default:
                return "Couldn't load this feed right now. Check your connection and try again."
            }
        }
        return "Couldn't load this feed right now. Try again later."
    }

    private func openLibraryItem(_ item: LibraryItemViewModel) {
        if usesSplitDetailSelection {
            store.selectedArticleID = item.id
        } else {
            activeReaderItem = item
        }
    }

    private func previewEntryKey(for entry: RSSFeedEntry, index: Int) -> String {
        let normLink = FeedURLMatcher.normalize(entry.link)
        return normLink.isEmpty ? "feed-\(target.domain)-\(index)" : normLink
    }

    private func estimatedPreviewMinutes(for entry: RSSFeedEntry) -> Int {
        let text = entry.paragraphs.isEmpty ? entry.summary : entry.paragraphs.joined(separator: " ")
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
        parts.append("\(estimatedPreviewMinutes(for: entry)) min")
        return parts.joined(separator: " · ")
    }

    private func isPreviewEntrySaved(_ entry: RSSFeedEntry, key: String) -> Bool {
        if quickSavedEntryKeys.contains(key) { return true }
        let normLink = FeedURLMatcher.normalize(entry.link)
        if !normLink.isEmpty {
            return store.items.contains { FeedURLMatcher.normalize($0.canonicalURL) == normLink }
        }
        return false
    }

    private func makePreviewCard(for entry: RSSFeedEntry, index: Int) -> DiscoverCardItem {
        let paragraphTexts = entry.paragraphs.isEmpty
            ? (entry.summary.isEmpty ? [] : [entry.summary])
            : entry.paragraphs
        let blocks = paragraphTexts.enumerated().map { offset, text in
            ContentBlock(
                locatorID: "feed-\(index)-p-\(offset)",
                position: offset,
                blockType: "paragraph",
                plainText: text
            )
        }
        let author = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAuthor = (author?.isEmpty == false) ? author! : target.title
        let stableID = entry.link.isEmpty ? "feed-\(target.domain)-\(index)" : "feed-\(entry.link)"
        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: entry.link,
            sourceName: target.title,
            sourceDomain: target.domain,
            authors: [resolvedAuthor],
            title: entry.title,
            summary: entry.summary,
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: max(1, min(60, estimatedPreviewMinutes(for: entry))),
            coverImageURL: nil,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From \(target.title)",
            publishedAt: entry.publishedAt ?? .distantPast,
            blocks: blocks
        )
    }

    private func savePreviewEntry(_ entry: RSSFeedEntry, index: Int) -> LibraryItemViewModel {
        let card = makePreviewCard(for: entry, index: index)
        var saved = store.saveDiscoverCard(card)
        if entry.publishedAt == nil,
           let itemIdx = store.items.firstIndex(where: { $0.id == saved.id }),
           store.items[itemIdx].publishedAt == .distantPast {
            store.items[itemIdx].publishedAt = nil
            saved.publishedAt = nil
        }
        return saved
    }

    private func quickSavePreviewEntry(_ entry: RSSFeedEntry, index: Int) {
        let key = previewEntryKey(for: entry, index: index)
        let card = makePreviewCard(for: entry, index: index)
        let alreadySaved = isPreviewEntrySaved(entry, key: key) || store.isDiscoverCardSaved(card)
        _ = savePreviewEntry(entry, index: index)
        quickSavedEntryKeys.insert(key)
        showLocalToast(alreadySaved ? "Already in Queue" : "Saved to Queue")
    }

    private func openPreviewEntry(_ entry: RSSFeedEntry, index: Int) {
        let saved = savePreviewEntry(entry, index: index)
        openLibraryItem(saved)
    }

    private func showLocalToast(_ message: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.4))
            withAnimation(.easeInOut(duration: 0.2)) {
                if localToastMessage == message {
                    localToastMessage = nil
                }
            }
        }
    }
}

#Preview {
    NavigationStack {
        SubscriptionsView(store: ReaderPodAppStore.previewStore())
    }
}

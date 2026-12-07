import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Discover Writers Screen (Figma 32:1454, 32:1617, 32:2077)

struct DiscoverWritersView: View {
    @Bindable var store: ReaderPodAppStore
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText: String = ""
    @State private var feedErrorAlertMessage: String?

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
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 22) {
                // Search or add feed URL bar (Figma 32:1617 / 32:2077)
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)

                        TextField("Search or add feed URL", text: $searchText)
                            .font(.subheadline)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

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
                    .frame(height: 42)
                    .readerPodGlassCapsule(prominent: false)

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .readerPodGlassCircle()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel search")
                    }
                }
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
            .padding(.bottom, 36)
        }
        .background(surfaceBackground.ignoresSafeArea())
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
                .padding(.horizontal, 16)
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
                                    onToast: onToast
                                )
                            } label: {
                                VStack(spacing: 8) {
                                    SourceFaviconView(
                                        domain: writer.domain,
                                        fallbackTitle: writer.name,
                                        size: 96,
                                        cornerRadius: 20
                                    )

                                    Text(writer.name)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.center)
                                        .frame(width: 96, height: 34, alignment: .top)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                toggleFollow(writer)
                            } label: {
                                Text(followed ? "Following" : "Follow")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(followed ? Color.primary : Color.blue)
                                    .frame(width: 96, height: 34)
                                    .readerPodGlassCapsule(prominent: !followed)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func urlResultRow(domain: String, feedURL: String) -> some View {
        let normalizedFeed = FeedURLMatcher.normalize(feedURL)
        let existing = store.subscriptions.first {
            FeedURLMatcher.normalize($0.feedURL) == normalizedFeed
        } ?? store.subscriptions.first {
            !FeedURLMatcher.isMultiAuthorFeedURL($0.feedURL)
                && $0.siteDomain.caseInsensitiveCompare(domain) == .orderedSame
        }
        return HStack(spacing: 12) {
            NavigationLink {
                FeedDetailView(
                    store: store,
                    target: .customURL(domain: domain, feedURL: feedURL),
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
                    onToast("Unfollowed \(domain)")
                } else if store.subscribeFeed(urlString: feedURL, title: domain) {
                    onToast("Following \(domain)")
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
                FeedDetailView(store: store, target: .suggested(writer), onToast: onToast)
            } label: {
                HStack(spacing: 12) {
                    SourceFaviconView(
                        domain: writer.domain,
                        fallbackTitle: writer.name,
                        size: 44,
                        cornerRadius: 11
                    )
                    Text(writer.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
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
            onToast("Unfollowed \(writer.name)")
        } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name) {
            onToast("Following \(writer.name)")
        } else {
            feedErrorAlertMessage = "Couldn't subscribe to \"\(writer.name)\". Please verify the feed URL and try again."
        }
    }
}

// MARK: - Popular on ReaderPod / Category List (Figma 32:1785)

struct WriterCategoryListView: View {
    let category: WriterCategory
    let writers: [SuggestedWriter]
    @Bindable var store: ReaderPodAppStore
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?

    var body: some View {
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
                                onToast: onToast
                            )
                        } label: {
                            HStack(spacing: 12) {
                                SourceFaviconView(
                                    domain: writer.domain,
                                    fallbackTitle: writer.name,
                                    size: 44,
                                    cornerRadius: 11
                                )
                                Text(writer.name)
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
                                onToast("Unfollowed \(writer.name)")
                            } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name) {
                                onToast("Following \(writer.name)")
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
            .padding(.bottom, 32)
        }
        .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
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
}

struct SoftBlueFollowPill: View {
    let isFollowing: Bool

    var body: some View {
        Text(isFollowing ? "Following" : "Follow")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isFollowing ? Color.primary : Color.blue)
            .padding(.horizontal, 16)
            .frame(height: 36)
            .readerPodGlassCapsule(prominent: !isFollowing)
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
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?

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

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 18) {
                SourceFaviconView(
                    domain: target.domain,
                    fallbackTitle: target.title,
                    size: 88,
                    cornerRadius: 22
                )
                .padding(.top, 24)

                Text(target.title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                Button {
                    if let sub = activeSubscription {
                        store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                        onToast("Unfollowed \(target.title)")
                    } else if store.subscribeFeed(urlString: target.feedURL, title: target.title) {
                        onToast("Following \(target.title)")
                    } else {
                        feedErrorAlertMessage = "Couldn't subscribe to \"\(target.title)\". Please verify the feed URL and try again."
                    }
                } label: {
                    Text(isFollowing ? "Following" : "Follow")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(isFollowing ? Color.primary : Color.blue)
                        .padding(.horizontal, 26)
                        .frame(height: 40)
                        .readerPodGlassCapsule(prominent: !isFollowing)
                }
                .buttonStyle(.plain)

                if matchingItems.isEmpty {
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
                    .padding(.top, 48)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Recent Articles")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 12)

                        LazyVStack(spacing: 14) {
                            ForEach(matchingItems) { item in
                                let highlightCount = store.annotations(for: item.id).count
                                NavigationLink {
                                    if item.isTranscriptItem {
                                        TranscriptReaderView(item: item, store: store)
                                    } else {
                                        ArticleReaderView(item: item, store: store)
                                    }
                                } label: {
                                    LibraryRowView(
                                        item: item,
                                        previewStyle: store.previewStyle,
                                        highlightCount: highlightCount
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.bottom, 48)
        }
        .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())
        .navigationTitle("")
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
}

#Preview {
    NavigationStack {
        SubscriptionsView(store: ReaderPodAppStore.previewStore())
    }
}

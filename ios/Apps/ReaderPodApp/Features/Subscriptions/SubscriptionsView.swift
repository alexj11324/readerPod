import SwiftUI

/// Figma 04B · Following, Feeds & Writers (`28:307`):
/// Flat borderless light-gray canvas, centered inline title `Following`, top inline `Search Following` bar,
/// horizontal filter chips (`Newsletters`, `Writer Feeds`, `RSS Feeds` + active `[×]` state),
/// borderless rows with inline `Following` pills & immediate unfollow dark toast,
/// top-right `+` popover (`Add Newsletters > Connect Gmail / Via Forwarding`, `Add Feeds`),
/// dedicated `Discover Writers` horizontal category carousels + URL feed search + `Popular on ReaderPod` list
/// with soft-blue `Follow` pills, and pushed `FeedDetailView`.
public struct SubscriptionsView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme

    @State private var searchText: String = ""
    @State private var activeFilter: FeedKindFilter? = nil
    @State private var isPushingDiscoverWriters: Bool = false
    @State private var isShowingGmailComingSoonAlert: Bool = false
    @State private var isShowingForwardNewsletters: Bool = false
    @State private var didSanitizeSeededFeeds: Bool = false
    @State private var toastMessage: String?
    @State private var toastUndoAction: (() -> Void)?
    @State private var feedErrorAlertMessage: String?

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private enum FeedKindFilter: String, CaseIterable, Identifiable {
        case newsletters
        case writerFeeds
        case rssFeeds

        var id: String { rawValue }

        var title: String {
            switch self {
            case .newsletters: return "Newsletters"
            case .writerFeeds: return "Writer Feeds"
            case .rssFeeds: return "RSS Feeds"
            }
        }

        var singularSubtitle: String {
            switch self {
            case .newsletters: return "Newsletter"
            case .writerFeeds: return "Writer Feed"
            case .rssFeeds: return "RSS Feed"
            }
        }
    }

    private var surfaceBackground: Color {
        ReaderPodPalette.surfaceBackground(for: colorScheme)
    }

    private var cleanSubscriptions: [FeedSubscriptionItem] {
        store.subscriptions.filter { sub in
            let domain = sub.siteDomain.lowercased()
            let url = sub.feedURL.lowercased()
            return !domain.contains("example-broken-blog") && !url.contains("example-broken-blog")
        }
    }

    private var filteredFollowing: [FeedSubscriptionItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = cleanSubscriptions.filter { sub in
            if let activeFilter, inferKind(for: sub) != activeFilter {
                return false
            }
            guard !query.isEmpty else { return true }
            return sub.title.lowercased().contains(query)
                || sub.siteDomain.lowercased().contains(query)
                || sub.feedURL.lowercased().contains(query)
        }
        return matching.sorted { lhs, rhs in
            let lhsDate = latestItemDate(for: lhs) ?? .distantPast
            let rhsDate = latestItemDate(for: rhs) ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 14) {
                    // Inline top search bar (Figma 32:1080 / 32:1203)
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)

                        TextField("Search Following", text: $searchText)
                            .font(.subheadline)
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
                    .frame(minHeight: 44)
                    .readerPodGlassCapsule(prominent: false)
                    .padding(.horizontal, 16)

                    // Horizontal filter chips (Figma 32:1142 / 32:1203)
                    filterChipsBar

                    if filteredFollowing.isEmpty {
                        VStack(spacing: 12) {
                            Text(searchText.isEmpty ? "No matching feeds." : "No results for \"\(searchText)\".")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)

                            if !searchText.isEmpty && activeFilter != nil {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        searchText = ""
                                        activeFilter = nil
                                    }
                                } label: {
                                    Text("Clear filters")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color(uiColor: .systemBackground))
                                        .padding(.horizontal, 18)
                                        .frame(height: 44)
                                        .readerPodGlassCapsule(prominent: true)
                                }
                                .buttonStyle(.plain)
                            } else if !searchText.isEmpty {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        searchText = ""
                                    }
                                } label: {
                                    Text("Clear search")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color(uiColor: .systemBackground))
                                        .padding(.horizontal, 18)
                                        .frame(height: 44)
                                        .readerPodGlassCapsule(prominent: true)
                                }
                                .buttonStyle(.plain)
                            } else if activeFilter != nil {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        activeFilter = nil
                                    }
                                } label: {
                                    Text("Clear filters")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color(uiColor: .systemBackground))
                                        .padding(.horizontal, 18)
                                        .frame(height: 44)
                                        .readerPodGlassCapsule(prominent: true)
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    isPushingDiscoverWriters = true
                                } label: {
                                    Text("Discover Writers")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color(uiColor: .systemBackground))
                                        .padding(.horizontal, 18)
                                        .frame(height: 44)
                                        .readerPodGlassCapsule(prominent: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 64)
                    } else {
                        LazyVStack(spacing: 16) {
                            ForEach(filteredFollowing) { subscription in
                                HStack(spacing: 12) {
                                    NavigationLink {
                                        FeedDetailView(
                                            store: store,
                                            target: .subscription(subscription),
                                            usesSplitDetailSelection: usesSplitDetailSelection,
                                            onToast: { showToast($0) }
                                        )
                                    } label: {
                                        FollowingFeedLinkContent(
                                            subscription: subscription,
                                            subtitle: rowSubtitle(for: subscription),
                                            unreadCount: unreadCount(for: subscription),
                                            isCircularAvatar: AuthorDirectory.curatedSeedProfile(forDomain: subscription.siteDomain)?.isPersonalSite == true
                                        )
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            store.unsubscribeFeed(subscription.id, clearUnreadInbox: false)
                                        }
                                        showToast("Unfollowed \(subscription.title)") {
                                            withAnimation(.easeInOut(duration: 0.2)) {
                                                let ok = store.subscribeFeed(urlString: subscription.feedURL, title: subscription.title)
                                                if !ok {
                                                    feedErrorAlertMessage = "Unable to re-follow \(subscription.title). Please verify the feed URL and try again."
                                                }
                                            }
                                        }
                                    } label: {
                                        Text("Following")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 16)
                                            .frame(height: 36)
                                            .readerPodGlassCapsule(prominent: false)
                                            .frame(minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Unfollow \(subscription.title)")
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 72)
            }
            .readerPodSoftScrollEdges()
            .refreshable {
                if store.isRefreshingFeeds {
                    showToast("Already refreshing feeds…")
                    return
                }
                let priorFailures = Dictionary(uniqueKeysWithValues: store.subscriptions.map { ($0.id, $0.consecutiveFailures) })
                let added = await store.refreshAllRSSFeeds()
                let newlyFailed = store.subscriptions.filter { sub in
                    sub.consecutiveFailures > (priorFailures[sub.id] ?? 0)
                }
                if added > 0 {
                    showToast("Fetched \(added) new \(added == 1 ? "article" : "articles") to Inbox")
                }
                if let firstFailed = newlyFailed.first {
                    let detail = firstFailed.lastErrorCode ?? "The feed could not be reached."
                    if newlyFailed.count == 1 {
                        feedErrorAlertMessage = "Couldn't refresh \(firstFailed.title): \(detail)"
                    } else {
                        feedErrorAlertMessage = "Couldn't refresh \(newlyFailed.count) feeds. Last error (\(firstFailed.title)): \(detail)"
                    }
                } else if added == 0 {
                    showToast("All feeds are up to date")
                }
            }

            // Full-width glass toast with optional Undo action (Figma 32:1325)
            if let toastMessage {
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.toastMessage = nil
                            self.toastUndoAction = nil
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss message")

                    Text(toastMessage)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if let undoAction = toastUndoAction {
                        Button {
                            undoAction()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.toastMessage = nil
                                self.toastUndoAction = nil
                            }
                        } label: {
                            Text("Undo")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.blue)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .readerPodGlassCapsule(prominent: false, interactive: false)
                .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle("Following")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Menu {
                        Button {
                            isShowingGmailComingSoonAlert = true
                        } label: {
                            Label {
                                Text("Connect Gmail")
                            } icon: {
                                Image("BrandGmail")
                            }
                        }

                        Button {
                            isShowingForwardNewsletters = true
                        } label: {
                            Label("Via Forwarding", systemImage: "arrowshape.turn.up.right")
                        }
                    } label: {
                        Label("Add Newsletters", systemImage: "list.bullet.rectangle")
                    }

                    Button {
                        isPushingDiscoverWriters = true
                    } label: {
                        Label("Add Feeds", systemImage: "dot.radiowaves.up.forward")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("Add newsletters or feeds")
            }
        }
        .navigationDestination(isPresented: $isPushingDiscoverWriters) {
            DiscoverWritersView(
                store: store,
                usesSplitDetailSelection: usesSplitDetailSelection,
                onToast: { showToast($0) }
            )
        }
        .sheet(isPresented: $isShowingForwardNewsletters) {
            ForwardNewslettersView(forwardingAddress: store.newsletterForwardingAddress)
        }
        .alert("Gmail Sync Coming Soon", isPresented: $isShowingGmailComingSoonAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Direct Gmail OAuth newsletter sync is rolling out soon. In the meantime, you can subscribe to newsletters via RSS/Feed URL or email forwarding today.")
        }
        .alert(
            "Feed Error",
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
        .onAppear {
            sanitizeSeededFeedsIfNeeded()
        }
    }

    // MARK: - Filter Chips Bar (Figma 32:1142 / 32:1203)

    private var filterChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                if let selected = activeFilter {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activeFilter = nil
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .readerPodGlassCircle()
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear filter")

                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activeFilter = nil
                        }
                    } label: {
                        Text(selected.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .padding(.horizontal, 16)
                            .frame(height: 36)
                            .readerPodGlassCapsule(prominent: true)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(FeedKindFilter.allCases) { kind in
                        Button {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                activeFilter = kind
                            }
                        } label: {
                            Text(kind.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 16)
                                .frame(height: 36)
                                .readerPodGlassCapsule(prominent: false)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .readerPodSoftScrollEdges()
    }

    // MARK: - Helpers

    private func sanitizeSeededFeedsIfNeeded() {
        guard !didSanitizeSeededFeeds else { return }
        didSanitizeSeededFeeds = true

        // Remove any broken placeholder stub from initial seeded state without re-subscribing removed feeds.
        let brokenIDs = store.subscriptions
            .filter { $0.siteDomain.lowercased().contains("example-broken-blog") || $0.feedURL.lowercased().contains("example-broken-blog") }
            .map(\.id)
        for id in brokenIDs {
            store.unsubscribeFeed(id, clearUnreadInbox: false)
        }
    }

    private static let newsletterKeywords: [String] = [
        "substack", "stratechery", "beehiiv", "buttondown", "ghost",
        "convertkit", "lennysnewsletter", "platformer", "pragmaticengineer", "oneusefulthing"
    ]

    private static let personalWriterDomains: [String] = [
        "paulgraham", "simonwillison", "craigmod", "waitbutwhy", "daringfireball",
        "andymatuschak", "overreacted", "danluu", "gwern", "patrickcollison",
        "kalzumeus", "astralcodexten", "marginalrevolution", "collabfund", "avc", "eladgil"
    ]

    private func inferKind(for subscription: FeedSubscriptionItem) -> FeedKindFilter {
        let domain = subscription.siteDomain.lowercased()
        let feedURL = subscription.feedURL.lowercased()
        let title = subscription.title.lowercased()
        if AuthorDirectory.curatedSeedProfile(forDomain: subscription.siteDomain)?.isPersonalSite == true
            || feedURL.contains("/author/")
            || feedURL.contains("/column/")
            || Self.personalWriterDomains.contains(where: { domain.contains($0) }) {
            return .writerFeeds
        }
        if Self.newsletterKeywords.contains(where: { domain.contains($0) || feedURL.contains($0) })
            || title.contains("newsletter") {
            return .newsletters
        }
        return .rssFeeds
    }

    private func rowSubtitle(for subscription: FeedSubscriptionItem) -> String {
        let kindLabel = inferKind(for: subscription).singularSubtitle
        if (subscription.status == .error || subscription.consecutiveFailures > 0),
           let errorCode = subscription.lastErrorCode?.trimmingCharacters(in: .whitespacesAndNewlines),
           !errorCode.isEmpty {
            return "\(kindLabel) · \(errorCode)"
        }
        guard let latestDate = latestItemDate(for: subscription) else {
            return kindLabel
        }
        return "\(kindLabel) · \(EditorialDateFormatter.shortLabel(for: latestDate))"
    }

    private func matchingItems(for subscription: FeedSubscriptionItem) -> [LibraryItemViewModel] {
        let subDomain = subscription.siteDomain
            .lowercased()
            .replacingOccurrences(of: "www.", with: "")
        let subTitle = subscription.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let feedLower = subscription.feedURL.lowercased()
        let isMultiAuthorFeed = feedLower.contains("/author/")
            || feedLower.contains("/column/")
            || subDomain == "theatlantic.com"
            || subDomain == "nytimes.com"
            || subDomain == "medium.com"

        return store.items.filter { item in
            let itemDomain = item.sourceDomain
                .lowercased()
                .replacingOccurrences(of: "www.", with: "")
            let domainMatches = !subDomain.isEmpty && !itemDomain.isEmpty && (
                itemDomain == subDomain
                    || itemDomain.hasSuffix(".\(subDomain)")
                    || subDomain.hasSuffix(".\(itemDomain)")
            )
            let authorMatches = !subTitle.isEmpty && item.authorsDisplay.lowercased().contains(subTitle)

            if isMultiAuthorFeed {
                return authorMatches
            }
            return domainMatches || authorMatches
        }
    }

    private func latestItemDate(for subscription: FeedSubscriptionItem) -> Date? {
        matchingItems(for: subscription)
            .map { $0.publishedAt ?? $0.savedAt }
            .max()
    }

    private func unreadCount(for subscription: FeedSubscriptionItem) -> Int {
        matchingItems(for: subscription)
            .filter { $0.progressRatio < 0.95 && $0.state != .archive }
            .count
    }

    private func showToast(_ message: String, undoAction: (() -> Void)? = nil) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = message
            toastUndoAction = undoAction
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.0))
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastMessage == message {
                    toastMessage = nil
                    toastUndoAction = nil
                }
            }
        }
    }
}

// MARK: - Supporting Models

struct SuggestedWriter: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let domain: String
    let feedURL: String
    let category: WriterCategory
}

enum WriterCategory: String, CaseIterable, Identifiable, Sendable {
    case popular = "Popular on ReaderPod"
    case theAtlantic = "The Atlantic"
    case techCommentators = "Tech Commentators"
    case nytimes = "The New York Times"

    var id: String { rawValue }
    var title: String { rawValue }
}

enum FeedDetailTarget: Hashable, Sendable {
    case subscription(FeedSubscriptionItem)
    case suggested(SuggestedWriter)
    case customURL(domain: String, feedURL: String)

    var title: String {
        switch self {
        case .subscription(let sub): return sub.title
        case .suggested(let writer): return writer.name
        case .customURL(let domain, _): return domain
        }
    }

    var domain: String {
        switch self {
        case .subscription(let sub): return sub.siteDomain
        case .suggested(let writer): return writer.domain
        case .customURL(let domain, _): return domain
        }
    }

    var feedURL: String {
        switch self {
        case .subscription(let sub): return sub.feedURL
        case .suggested(let writer): return writer.feedURL
        case .customURL(_, let url): return url
        }
    }
}

enum DiscoverWritersCatalog {
    static let all: [SuggestedWriter] = [
        // Popular on ReaderPod (Figma 32:1454 & 32:1785)
        SuggestedWriter(id: "pop-1", name: "Tim Urban", domain: "waitbutwhy.com", feedURL: "https://waitbutwhy.com/feed", category: .popular),
        SuggestedWriter(id: "pop-2", name: "Stephen Wolfram", domain: "writings.stephenwolfram.com", feedURL: "https://writings.stephenwolfram.com/feed/", category: .popular),
        SuggestedWriter(id: "pop-3", name: "Morgan Housel", domain: "collabfund.com", feedURL: "https://collabfund.com/blog/rss/", category: .popular),
        SuggestedWriter(id: "pop-4", name: "Agnes Callard", domain: "thepointmag.com", feedURL: "https://thepointmag.com/feed/", category: .popular),
        SuggestedWriter(id: "pop-5", name: "Paul Graham", domain: "paulgraham.com", feedURL: "https://www.aaronsw.com/2002/feeds/pgessays.rss", category: .popular),
        SuggestedWriter(id: "pop-6", name: "Zeynep Tufekci", domain: "insight.substack.com", feedURL: "https://www.theinsight.org/feed", category: .popular),
        SuggestedWriter(id: "pop-7", name: "Tyler Cowen", domain: "marginalrevolution.com", feedURL: "https://marginalrevolution.com/feed", category: .popular),
        SuggestedWriter(id: "pop-8", name: "Scott Alexander", domain: "astralcodexten.com", feedURL: "https://www.astralcodexten.com/feed", category: .popular),
        SuggestedWriter(id: "pop-9", name: "David Perell", domain: "perell.com", feedURL: "https://perell.com/feed/", category: .popular),
        SuggestedWriter(id: "pop-10", name: "Nadia Asparouhova", domain: "nadia.xyz", feedURL: "https://nadia.xyz/rss.xml", category: .popular),
        SuggestedWriter(id: "pop-11", name: "Sam Altman", domain: "blog.samaltman.com", feedURL: "https://blog.samaltman.com/posts.atom", category: .popular),
        SuggestedWriter(id: "pop-12", name: "Simon Sarris", domain: "simonsarris.com", feedURL: "https://simonsarris.substack.com/feed", category: .popular),

        // The Atlantic (Figma 32:1454)
        SuggestedWriter(id: "atl-1", name: "Annie Lowrey", domain: "theatlantic.com", feedURL: "https://www.theatlantic.com/feed/author/annie-lowrey/", category: .theAtlantic),
        SuggestedWriter(id: "atl-2", name: "Derek Thompson", domain: "theatlantic.com", feedURL: "https://www.theatlantic.com/feed/author/derek-thompson/", category: .theAtlantic),
        SuggestedWriter(id: "atl-3", name: "Helen Lewis", domain: "theatlantic.com", feedURL: "https://www.theatlantic.com/feed/author/helen-lewis/", category: .theAtlantic),
        SuggestedWriter(id: "atl-4", name: "David Frum", domain: "theatlantic.com", feedURL: "https://www.theatlantic.com/feed/author/david-frum/", category: .theAtlantic),

        // Tech Commentators (Figma 32:1454)
        SuggestedWriter(id: "tech-1", name: "John Luttig", domain: "luttig.substack.com", feedURL: "https://luttig.substack.com/feed", category: .techCommentators),
        SuggestedWriter(id: "tech-2", name: "Elad Gil", domain: "blog.eladgil.com", feedURL: "https://blog.eladgil.com/feed", category: .techCommentators),
        SuggestedWriter(id: "tech-3", name: "Ben Thompson", domain: "stratechery.com", feedURL: "https://stratechery.com/feed/", category: .techCommentators),
        SuggestedWriter(id: "tech-4", name: "Fred Wilson", domain: "avc.com", feedURL: "https://avc.com/feed/", category: .techCommentators),

        // The New York Times (Figma 32:1454)
        SuggestedWriter(id: "nyt-1", name: "Thomas Friedman", domain: "nytimes.com", feedURL: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/column/thomas-l-friedman/rss.xml", category: .nytimes),
        SuggestedWriter(id: "nyt-2", name: "Nicholas Kristof", domain: "nytimes.com", feedURL: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/column/nicholas-kristof/rss.xml", category: .nytimes),
        SuggestedWriter(id: "nyt-3", name: "Ezra Klein", domain: "nytimes.com", feedURL: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/column/ezra-klein/rss.xml", category: .nytimes),
        SuggestedWriter(id: "nyt-4", name: "David Brooks", domain: "nytimes.com", feedURL: "https://www.nytimes.com/svc/collections/v1/publish/https://www.nytimes.com/column/david-brooks/rss.xml", category: .nytimes)
    ]

    static func writers(in category: WriterCategory) -> [SuggestedWriter] {
        all.filter { $0.category == category }
    }
}

// MARK: - Borderless Following Row Content (Figma 32:1024)

struct FollowingFeedLinkContent: View {
    let subscription: FeedSubscriptionItem
    let subtitle: String
    let unreadCount: Int
    let isCircularAvatar: Bool

    @Environment(\.colorScheme) private var colorScheme

    private var hasFeedError: Bool {
        subscription.status == .error || subscription.consecutiveFailures > 0
    }

    private var errorForeground: Color {
        colorScheme == .dark
            ? Color(red: 1.0, green: 0.62, blue: 0.36)
            : Color(red: 0.72, green: 0.24, blue: 0.04)
    }

    private var errorBackground: Color {
        colorScheme == .dark
            ? Color.orange.opacity(0.20)
            : Color(red: 0.80, green: 0.30, blue: 0.06).opacity(0.14)
    }

    private var unreadForeground: Color {
        colorScheme == .dark
            ? Color(red: 0.45, green: 0.74, blue: 1.0)
            : Color(red: 0.04, green: 0.34, blue: 0.72)
    }

    private var unreadBackground: Color {
        colorScheme == .dark
            ? Color.blue.opacity(0.22)
            : Color(red: 0.04, green: 0.34, blue: 0.72).opacity(0.12)
    }

    var body: some View {
        HStack(spacing: 12) {
            SourceFaviconView(
                domain: subscription.siteDomain,
                fallbackTitle: subscription.title,
                size: 44,
                cornerRadius: 11,
                isCircular: isCircularAvatar
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(subscription.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if hasFeedError {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Error")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(errorForeground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(errorBackground, in: Capsule())
                        .accessibilityLabel("Feed refresh error")
                    } else if unreadCount > 0 {
                        Text("\(unreadCount) unread")
                            .font(.system(size: 11, weight: .semibold).monospacedDigit())
                            .foregroundStyle(unreadForeground)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(unreadBackground, in: Capsule())
                            .fixedSize()
                    }
                }

                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
    }
}


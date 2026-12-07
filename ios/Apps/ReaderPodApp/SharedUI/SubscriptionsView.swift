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

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("readerpod.connections.gmailConnected") private var isGmailConnected: Bool = false
    @AppStorage("readerpod.inbox.gmailBannerDismissed") private var isGmailBannerDismissed: Bool = false

    @State private var searchText: String = ""
    @State private var activeFilter: FeedKindFilter? = nil
    @State private var isPushingDiscoverWriters: Bool = false
    @State private var isShowingSyncNewsletters: Bool = false
    @State private var isShowingManageGmail: Bool = false
    @State private var manageGmailStartsSyncing: Bool = false
    @State private var shouldOpenManageGmailAfterSyncDismiss: Bool = false
    @State private var isShowingForwardNewsletters: Bool = false
    @State private var didSanitizeSeededFeeds: Bool = false
    @State private var toastMessage: String?
    @State private var toastUndoAction: (() -> Void)?

    public init(store: ReaderPodAppStore) {
        self.store = store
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
        return cleanSubscriptions.filter { sub in
            if let activeFilter, inferKind(for: sub) != activeFilter {
                return false
            }
            guard !query.isEmpty else { return true }
            return sub.title.lowercased().contains(query)
                || sub.siteDomain.lowercased().contains(query)
                || sub.feedURL.lowercased().contains(query)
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
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 40)
                    .background(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06), in: Capsule())
                    .padding(.horizontal, 16)

                    // Horizontal filter chips (Figma 32:1142 / 32:1203)
                    filterChipsBar

                    if filteredFollowing.isEmpty {
                        VStack(spacing: 12) {
                            Text(searchText.isEmpty ? "No matching feeds." : "No results for \"\(searchText)\".")
                                .font(.system(size: 16))
                                .foregroundStyle(.secondary)

                            if activeFilter != nil {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        activeFilter = nil
                                    }
                                } label: {
                                    Text("Show all feeds")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.blue)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 9)
                                        .background(Color.blue.opacity(0.14), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            } else {
                                Button {
                                    isPushingDiscoverWriters = true
                                } label: {
                                    Text("Discover Writers")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.blue)
                                        .padding(.horizontal, 18)
                                        .padding(.vertical, 9)
                                        .background(Color.blue.opacity(0.14), in: Capsule())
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
                                            onToast: { showToast($0) }
                                        )
                                    } label: {
                                        FollowingFeedLinkContent(
                                            subscription: subscription,
                                            subtitle: rowSubtitle(for: subscription)
                                        )
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            store.unsubscribeFeed(subscription.id, clearUnreadInbox: false)
                                        }
                                        showToast("Unfollowed \(subscription.title)") {
                                            withAnimation(.easeInOut(duration: 0.2)) {
                                                _ = store.subscribeFeed(urlString: subscription.feedURL, title: subscription.title)
                                            }
                                        }
                                    } label: {
                                        Text("Following")
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .padding(.horizontal, 16)
                                            .frame(height: 34)
                                            .background(
                                                colorScheme == .dark ? Color(.tertiarySystemFill) : Color(.systemBackground),
                                                in: Capsule()
                                            )
                                            .overlay(
                                                Capsule()
                                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
                                            )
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

            // Full-width dark rounded-rect toast with optional Undo action (Figma 32:1325)
            if let toastMessage {
                HStack(spacing: 10) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.85))

                    Text(toastMessage)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if let undoAction = toastUndoAction {
                        Button("Undo") {
                            undoAction()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.toastMessage = nil
                                self.toastUndoAction = nil
                            }
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(red: 0.42, green: 0.72, blue: 1.0))
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
                .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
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
                            if isGmailConnected {
                                manageGmailStartsSyncing = false
                                isShowingManageGmail = true
                            } else {
                                isShowingSyncNewsletters = true
                            }
                        } label: {
                            Label(
                                isGmailConnected ? "Manage Gmail Sync" : "Connect Gmail",
                                systemImage: "envelope"
                            )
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
            DiscoverWritersView(store: store, onToast: { showToast($0) })
        }
        .fullScreenCover(
            isPresented: $isShowingSyncNewsletters,
            onDismiss: {
                if shouldOpenManageGmailAfterSyncDismiss {
                    shouldOpenManageGmailAfterSyncDismiss = false
                    isShowingManageGmail = true
                }
            }
        ) {
            SyncNewslettersView(
                onConnectGmail: {
                    isGmailConnected = true
                    isGmailBannerDismissed = false
                    manageGmailStartsSyncing = true
                    shouldOpenManageGmailAfterSyncDismiss = true
                    isShowingSyncNewsletters = false
                }
            )
        }
        .sheet(isPresented: $isShowingManageGmail) {
            NavigationStack {
                ManageGmailSyncView(
                    store: store,
                    startsSyncing: manageGmailStartsSyncing,
                    onDisconnected: {
                        isGmailConnected = false
                        isGmailBannerDismissed = false
                        showToast("Gmail disconnected")
                    }
                )
            }
        }
        .sheet(isPresented: $isShowingForwardNewsletters) {
            ForwardNewslettersView()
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
                            .frame(width: 34, height: 34)
                            .background(Color(.tertiarySystemFill), in: Circle())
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
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 16)
                            .frame(height: 34)
                            .background(Color(.tertiarySystemFill), in: Capsule())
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
                                .background(
                                    colorScheme == .dark
                                        ? Color(.secondarySystemGroupedBackground)
                                        : Color(.systemBackground),
                                    in: Capsule()
                                )
                                .shadow(color: .black.opacity(colorScheme == .dark ? 0.2 : 0.05), radius: 5, y: 2)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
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

    private func inferKind(for subscription: FeedSubscriptionItem) -> FeedKindFilter {
        let domain = subscription.siteDomain.lowercased()
        let title = subscription.title.lowercased()
        if domain.contains("substack") || domain.contains("stratechery") || title.contains("newsletter") {
            return .newsletters
        }
        if domain.contains("paulgraham") || domain.contains("simonwillison") || domain.contains("craigmod") || domain.contains("waitbutwhy") {
            return .writerFeeds
        }
        return .rssFeeds
    }

    private func rowSubtitle(for subscription: FeedSubscriptionItem) -> String {
        let kindLabel = inferKind(for: subscription).singularSubtitle
        let domain = subscription.siteDomain.lowercased()
        if domain.contains("stratechery") {
            return "\(kindLabel) · 18h ago"
        } else if domain.contains("simonwillison") {
            return "\(kindLabel) · 1d ago"
        } else if domain.contains("paulgraham") {
            return "\(kindLabel) · 3d ago"
        } else if domain.contains("worksinprogress") {
            return "\(kindLabel) · 5d ago"
        }
        return kindLabel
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

private struct SuggestedWriter: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let domain: String
    let feedURL: String
    let category: WriterCategory
}

private enum WriterCategory: String, CaseIterable, Identifiable, Sendable {
    case popular = "Popular on ReaderPod"
    case theAtlantic = "The Atlantic"
    case techCommentators = "Tech Commentators"
    case nytimes = "The New York Times"

    var id: String { rawValue }
    var title: String { rawValue }
}

private enum FeedDetailTarget: Hashable, Sendable {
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

private enum DiscoverWritersCatalog {
    static let all: [SuggestedWriter] = [
        // Popular on ReaderPod (Figma 32:1454 & 32:1785)
        SuggestedWriter(id: "pop-1", name: "Tim Urban", domain: "waitbutwhy.com", feedURL: "https://waitbutwhy.com/feed", category: .popular),
        SuggestedWriter(id: "pop-2", name: "Stephen Wolfram", domain: "writings.stephenwolfram.com", feedURL: "https://writings.stephenwolfram.com/feed/", category: .popular),
        SuggestedWriter(id: "pop-3", name: "Morgan Housel", domain: "collabfund.com", feedURL: "https://collabfund.com/blog/rss/", category: .popular),
        SuggestedWriter(id: "pop-4", name: "Agnes Callard", domain: "thepointmag.com", feedURL: "https://thepointmag.com/feed/", category: .popular),
        SuggestedWriter(id: "pop-5", name: "Paul Graham", domain: "paulgraham.com", feedURL: "https://paulgraham.com/rss.html", category: .popular),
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

// MARK: - Monogram Avatar

private struct WriterMonogramBadge: View {
    let title: String
    let domain: String
    var size: CGFloat = 44
    var cornerRadius: CGFloat = 11

    private static let palette: [Color] = [
        Color(red: 0.85, green: 0.78, blue: 0.34),
        Color(red: 0.72, green: 0.26, blue: 0.24),
        Color(red: 0.22, green: 0.22, blue: 0.24),
        Color(red: 0.50, green: 0.57, blue: 0.68),
        Color(red: 0.84, green: 0.50, blue: 0.22),
        Color(red: 0.44, green: 0.56, blue: 0.42),
        Color(red: 0.36, green: 0.52, blue: 0.50),
        Color(red: 0.68, green: 0.66, blue: 0.64)
    ]

    private var initials: String {
        let cleaned = title.replacingOccurrences(of: "www.", with: "")
        let words = cleaned.split(whereSeparator: { $0.isWhitespace || $0 == "." })
        if words.count >= 2, let first = words[0].first, let second = words[1].first {
            return "\(first)\(second)".uppercased()
        }
        return String(cleaned.prefix(1)).uppercased()
    }

    private var baseColor: Color {
        let seed = (title + domain).unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return Self.palette[abs(seed) % Self.palette.count]
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(baseColor)
                .frame(width: size, height: size)

            Text(initials)
                .font(.system(size: size * 0.36, weight: .bold))
                .foregroundStyle(.white.opacity(0.92))
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Borderless Following Row Content (Figma 32:1024)

private struct FollowingFeedLinkContent: View {
    let subscription: FeedSubscriptionItem
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            WriterMonogramBadge(title: subscription.title, domain: subscription.siteDomain)

            VStack(alignment: .leading, spacing: 2) {
                Text(subscription.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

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

// MARK: - Discover Writers Screen (Figma 32:1454, 32:1617, 32:2077)

private struct DiscoverWritersView: View {
    @Bindable var store: ReaderPodAppStore
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchText: String = ""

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
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 42)
                    .background(
                        colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                        in: Capsule()
                    )
                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.2 : 0.05), radius: 6, y: 2)

                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 42, height: 42)
                                .background(
                                    colorScheme == .dark ? Color(.secondarySystemGroupedBackground) : Color(.systemBackground),
                                    in: Circle()
                                )
                                .shadow(color: .black.opacity(colorScheme == .dark ? 0.2 : 0.05), radius: 6, y: 2)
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
                    ForEach(writers) { writer in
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
                                    WriterMonogramBadge(
                                        title: writer.name,
                                        domain: writer.domain,
                                        size: 96,
                                        cornerRadius: 20
                                    )

                                    Text(writer.name)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .frame(width: 96)
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                toggleFollow(writer)
                            } label: {
                                Text(followed ? "Following" : "Follow")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .frame(width: 96, height: 32)
                                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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
        let existing = store.subscriptions.first {
            $0.siteDomain.caseInsensitiveCompare(domain) == .orderedSame
                || $0.feedURL.caseInsensitiveCompare(feedURL) == .orderedSame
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
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(.systemGray4))
                        .frame(width: 44, height: 44)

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
                    WriterMonogramBadge(title: writer.name, domain: writer.domain)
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

    private func isFollowed(_ writer: SuggestedWriter) -> Bool {
        store.subscriptions.contains {
            $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
                || $0.feedURL.caseInsensitiveCompare(writer.feedURL) == .orderedSame
        }
    }

    private func toggleFollow(_ writer: SuggestedWriter) {
        if let existing = store.subscriptions.first(where: {
            $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
                || $0.feedURL.caseInsensitiveCompare(writer.feedURL) == .orderedSame
        }) {
            store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            onToast("Unfollowed \(writer.name)")
        } else if store.subscribeFeed(urlString: writer.feedURL, title: writer.name) {
            onToast("Following \(writer.name)")
        }
    }
}

// MARK: - Popular on ReaderPod / Category List (Figma 32:1785)

private struct WriterCategoryListView: View {
    let category: WriterCategory
    let writers: [SuggestedWriter]
    @Bindable var store: ReaderPodAppStore
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.vertical) {
            LazyVStack(spacing: 16) {
                ForEach(writers) { writer in
                    let existing = store.subscriptions.first {
                        $0.title.caseInsensitiveCompare(writer.name) == .orderedSame
                            || $0.feedURL.caseInsensitiveCompare(writer.feedURL) == .orderedSame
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
                                WriterMonogramBadge(title: writer.name, domain: writer.domain)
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
    }
}

private struct SoftBlueFollowPill: View {
    let isFollowing: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(isFollowing ? "Following" : "Follow")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(isFollowing ? Color.primary : Color.blue)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(
                isFollowing
                    ? (colorScheme == .dark ? Color(.tertiarySystemFill) : Color(.systemBackground))
                    : Color.blue.opacity(0.14),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isFollowing ? Color.primary.opacity(0.12) : Color.clear,
                        lineWidth: 0.75
                    )
            )
    }
}

// MARK: - Pushed Feed Detail View (Figma 32:2140 / 32:2164)

private struct FeedDetailView: View {
    @Bindable var store: ReaderPodAppStore
    let target: FeedDetailTarget
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var activeSubscription: FeedSubscriptionItem? {
        store.subscriptions.first {
            $0.feedURL.caseInsensitiveCompare(target.feedURL) == .orderedSame
                || $0.title.caseInsensitiveCompare(target.title) == .orderedSame
                || $0.siteDomain.caseInsensitiveCompare(target.domain) == .orderedSame
        }
    }

    private var isFollowing: Bool {
        activeSubscription != nil
    }

    private var matchingItems: [LibraryItemViewModel] {
        let targetDomain = target.domain
            .lowercased()
            .replacingOccurrences(of: "www.", with: "")
        let targetTitle = target.title.lowercased()
        return store.items.filter { item in
            let itemDomain = item.sourceDomain
                .lowercased()
                .replacingOccurrences(of: "www.", with: "")
            if !targetDomain.isEmpty && !itemDomain.isEmpty &&
                (itemDomain == targetDomain || itemDomain.hasSuffix(".\(targetDomain)") || targetDomain.hasSuffix(".\(itemDomain)")) {
                return true
            }
            return item.authorsDisplay.lowercased().contains(targetTitle)
        }
        .sorted { ($0.publishedAt ?? $0.savedAt) > ($1.publishedAt ?? $1.savedAt) }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(spacing: 18) {
                WriterMonogramBadge(
                    title: target.title,
                    domain: target.domain,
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
                    }
                } label: {
                    Text(isFollowing ? "Following" : "Follow")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 26)
                        .frame(height: 40)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
    }
}

#Preview {
    NavigationStack {
        SubscriptionsView(store: ReaderPodAppStore.previewStore())
    }
}

import ReaderPodCore
import SwiftUI

/// Converged Following management view (Issues #12 & #48):
/// - Owns management of followed Writers, Feeds, and Newsletters (filter, search, sync status, unfollow + undo).
/// - Delegates `+` and empty-state add CTAs directly to the single shared `store.sourceAddCoordinator`
///   (zero duplicated Gmail/Forwarding menus or local modal sheets).
/// - Enforces strict 4-Class Image Separation: `.writer` rows render `AuthorPortraitAvatarView` and
///   push `AuthorDetailView` keyed by canonical `author_id`; `.feed` rows render `SourceFaviconView`
///   and push `FeedDetailView`; `.newsletter` rows render `NewsletterSenderBadgeView`.
public struct SubscriptionsView: View {
    @Bindable var store: ReaderPodAppStore
    public let usesSplitDetailSelection: Bool

    @Environment(\.colorScheme) private var colorScheme

    private struct SubscriptionMetrics: Equatable {
        let kind: FollowedSourceKind
        let latestItemDate: Date?
        let unreadCount: Int
        let subtitle: String
    }

    private struct MetricsCacheKey: Equatable {
        let itemsRevision: Int
        let subscriptions: [FeedSubscriptionItem]
    }

    @AppStorage(GmailFollowedSendersStore.storageKey) private var followedGmailSendersJSON: String = "[]"
    @State private var gmailHealth: GmailConnectionHealth = IntegrationsService.gmailConnectionHealth
    @State private var searchText: String = ""
    @State private var activeFilter: FollowedSourceKind? = nil
    @State private var didSanitizeSeededFeeds: Bool = false
    @State private var toastMessage: String?
    @State private var toastUndoAction: (() -> Void)?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var feedErrorAlertTitle: String = String(localized: "Couldn't Refresh Feed")
    @State private var feedErrorAlertMessage: String?
    @State private var canRetryFeedRefresh: Bool = false
    @State private var pendingUnfollowSubscription: FeedSubscriptionItem? = nil
    @State private var cachedMetricsKey: MetricsCacheKey? = nil
    @State private var cachedMetricsByID: [String: SubscriptionMetrics] = [:]

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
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

    private var followedGmailSenders: [String] {
        guard gmailHealth != .disconnected else { return [] }
        return GmailFollowedSendersStore.decode(followedGmailSendersJSON).sorted()
    }

    private var filteredGmailSenders: [String] {
        if let activeFilter, activeFilter != .newsletter {
            return []
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return followedGmailSenders }
        return followedGmailSenders.filter { $0.lowercased().contains(query) }
    }

    private var currentMetricsKey: MetricsCacheKey {
        MetricsCacheKey(itemsRevision: store.itemsRevision, subscriptions: cleanSubscriptions)
    }

    private var writerHydrationTaskID: String {
        cleanSubscriptions
            .filter { $0.sourceKind == .writer }
            .map { $0.authorID ?? "\($0.siteDomain)::\($0.title)" }
            .sorted()
            .joined(separator: "|")
    }

    private func computeMetrics(for subscriptions: [FeedSubscriptionItem]) -> [String: SubscriptionMetrics] {
        var result: [String: SubscriptionMetrics] = [:]
        result.reserveCapacity(subscriptions.count)
        for sub in subscriptions {
            let matches = matchingItems(for: sub)
            let latest = matches.map { $0.publishedAt ?? $0.savedAt }.max()
            let unread = matches.filter { $0.progressRatio < 0.95 && $0.state != .archive }.count
            let kind = sub.sourceKind
            let subtitle: String
            if sub.status == .error || sub.consecutiveFailures > 0 {
                subtitle = String(localized: "\(kind.singularLabel) · Couldn't refresh")
            } else if let latest {
                subtitle = "\(kind.singularLabel) · \(EditorialDateFormatter.shortLabel(for: latest))"
            } else {
                subtitle = "\(kind.singularLabel) · \(sub.siteDomain)"
            }
            result[sub.id] = SubscriptionMetrics(
                kind: kind,
                latestItemDate: latest,
                unreadCount: unread,
                subtitle: subtitle
            )
        }
        return result
    }

    private func resolvedMetricsBySubscriptionID(
        for subscriptions: [FeedSubscriptionItem],
        key: MetricsCacheKey
    ) -> [String: SubscriptionMetrics] {
        if cachedMetricsKey == key {
            return cachedMetricsByID
        }
        return computeMetrics(for: subscriptions)
    }

    private func filteredSubscriptions(
        from subscriptions: [FeedSubscriptionItem],
        metricsByID: [String: SubscriptionMetrics]
    ) -> [FeedSubscriptionItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = subscriptions.filter { sub in
            let kind = metricsByID[sub.id]?.kind ?? sub.sourceKind
            if let activeFilter, kind != activeFilter {
                return false
            }
            guard !query.isEmpty else { return true }
            return sub.title.lowercased().contains(query)
                || sub.siteDomain.lowercased().contains(query)
                || sub.feedURL.lowercased().contains(query)
        }
        return matching.sorted { lhs, rhs in
            let lhsDate = metricsByID[lhs.id]?.latestItemDate ?? .distantPast
            let rhsDate = metricsByID[rhs.id]?.latestItemDate ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
    }

    public var body: some View {
        let subscriptions = cleanSubscriptions
        let metricsKey = currentMetricsKey
        let metricsByID = resolvedMetricsBySubscriptionID(for: subscriptions, key: metricsKey)
        let visibleFollowing = filteredSubscriptions(from: subscriptions, metricsByID: metricsByID)
        let visibleGmailSenders = filteredGmailSenders
        let hasAnyFollowingSources = !subscriptions.isEmpty || !followedGmailSenders.isEmpty

        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                if !hasAnyFollowingSources {
                    ContentUnavailableView {
                        Label("Not Following Anything Yet", systemImage: "dot.radiowaves.up.forward")
                    } description: {
                        Text("Follow writers, newsletters, or RSS feeds to receive new posts in your Feeds.")
                    } actions: {
                        primaryCapsuleButton("Add Sources") {
                            store.sourceAddCoordinator.presentAddSources(
                                tab: .feedsAndWriters,
                                from: .followingEmptyState
                            )
                        }
                        .accessibilityIdentifier("following.emptyState.addSourcesButton")
                    }
                    .padding(.bottom, 48)
                    .containerRelativeFrame(.vertical)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        filterChipsBar

                        if visibleFollowing.isEmpty && visibleGmailSenders.isEmpty {
                            ContentUnavailableView {
                                Label(
                                    searchText.isEmpty ? "No Matching Sources" : "No Results",
                                    systemImage: searchText.isEmpty ? "line.3.horizontal.decrease.circle" : "magnifyingglass"
                                )
                            } description: {
                                Text(searchText.isEmpty ? "No followed sources match the current filter." : "No results for \"\(searchText)\".")
                            } actions: {
                                if !searchText.isEmpty && activeFilter != nil {
                                    primaryCapsuleButton("Clear Filters") {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            searchText = ""
                                            activeFilter = nil
                                        }
                                    }
                                } else if !searchText.isEmpty {
                                    primaryCapsuleButton("Clear Search") {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            searchText = ""
                                        }
                                    }
                                } else if activeFilter != nil {
                                    primaryCapsuleButton("Show All") {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            activeFilter = nil
                                        }
                                    }
                                }
                            }
                            .padding(.top, 48)
                        } else {
                            if !visibleFollowing.isEmpty {
                                LazyVStack(spacing: 16) {
                                    ForEach(visibleFollowing) { subscription in
                                        let metrics = metricsByID[subscription.id]
                                        followingSubscriptionRow(subscription: subscription, metrics: metrics)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.top, 4)
                            }

                            if !visibleGmailSenders.isEmpty {
                                gmailNewslettersSection(
                                    senders: visibleGmailSenders,
                                    hasAboveSubscriptions: !visibleFollowing.isEmpty
                                )
                            }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 72)
                }
            }
            .accessibilityIdentifier("subscriptions.scrollView")
            .readerPodSoftScrollEdges()
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await refreshFollowingFeeds()
            }

            if let toastMessage {
                DiscoverDarkToastBar(
                    message: toastMessage,
                    undoTitle: toastUndoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: toastUndoAction.map { undoAction in
                        {
                            self.toastDismissTask?.cancel()
                            undoAction()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.toastMessage = nil
                                self.toastUndoAction = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .proFeatureGate(
            isLocked: !store.hasProAccess,
            title: String(localized: "Following requires Plus or Pro"),
            subtitle: String(localized: "Follow writers, newsletters, and RSS feeds\nin one place."),
            onUpgrade: { store.isPresentingProPaywall = true },
            onGoToQueue: {
                store.isPresentingSubscriptions = false
                store.selectedPrimaryTab = .queue
                store.selectedSidebarDestination = .primary(.queue)
            }
        )
        .navigationTitle("Following")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ConditionalSearchableModifier(isEnabled: store.hasProAccess && hasAnyFollowingSources, text: $searchText, prompt: "Search Following"))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .confirmationDialog(
            "Unfollow \(pendingUnfollowSubscription?.title ?? String(localized: "Source"))?",
            isPresented: Binding(
                get: { pendingUnfollowSubscription != nil },
                set: { if !$0 { pendingUnfollowSubscription = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Unfollow", role: .destructive) {
                if let sub = pendingUnfollowSubscription {
                    pendingUnfollowSubscription = nil
                    withAnimation(.easeInOut(duration: 0.2)) {
                        store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                    }
                    let unfollowTask = Task {
                        await store.syncUnfollowFeedToCloud(
                            subscriptionID: sub.id,
                            feedURL: sub.feedURL
                        )
                    }
                    showToast(String(localized: "Unfollowed \(sub.title)")) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            store.restoreSubscription(sub)
                        }
                        Task {
                            await unfollowTask.value
                            await store.syncFollowFeedToCloud(feedURL: sub.feedURL)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingUnfollowSubscription = nil
            }
        } message: {
            Text("New issues from this source will stop appearing in your Feeds.")
        }
        .toolbar {
            if store.hasProAccess {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        store.sourceAddCoordinator.presentAddSources(
                            tab: .feedsAndWriters,
                            from: .followingToolbar
                        )
                    } label: {
                        Label("Add Sources", systemImage: "plus")
                    }
                    .accessibilityLabel("Add Sources")
                    .accessibilityIdentifier("following.toolbar.addSourcesButton")
                }
            }
        }
        .alert(
            feedErrorAlertTitle,
            isPresented: Binding(
                get: { feedErrorAlertMessage != nil },
                set: { if !$0 { feedErrorAlertMessage = nil } }
            )
        ) {
            if canRetryFeedRefresh {
                Button("Retry") {
                    feedErrorAlertMessage = nil
                    Task { await refreshFollowingFeeds() }
                }
                Button("Cancel", role: .cancel) {
                    feedErrorAlertMessage = nil
                }
            } else {
                Button("OK", role: .cancel) {
                    feedErrorAlertMessage = nil
                }
            }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
        .onAppear {
            sanitizeSeededFeedsIfNeeded()
            gmailHealth = IntegrationsService.gmailConnectionHealth
            refreshMetricsCacheIfNeeded()
        }
        .onChange(of: currentMetricsKey) { _, _ in
            refreshMetricsCacheIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            gmailHealth = IntegrationsService.gmailConnectionHealth
        }
        .task(id: store.isAuthenticated) {
            if store.isAuthenticated && LiveServicesManager.isSignedIn {
                await store.hydrateCloudFeedSubscriptionsIfNeeded()
            } else {
                store.resetCloudSubscriptionHydrationState()
            }
        }
        .task(id: writerHydrationTaskID) {
            let writerItems = cleanSubscriptions
                .filter { $0.sourceKind == .writer }
                .prefix(25)
                .map { sub in
                    AuthorBatchLookupItem(
                        authorID: sub.authorID ?? AuthorIdentityMatcher.deterministicAuthorID(domain: sub.siteDomain, authorName: sub.title),
                        domain: sub.siteDomain,
                        authorName: sub.title
                    )
                }
            guard !writerItems.isEmpty else { return }
            _ = await AuthorDirectory.hydrateWritersBatch(writerItems)
        }
    }

    // MARK: - Following Row (Strict Writer -> AuthorDetailView, Feed -> FeedDetailView)

    private func followingSubscriptionRow(
        subscription: FeedSubscriptionItem,
        metrics: SubscriptionMetrics?
    ) -> some View {
        let subtitle = metrics?.subtitle ?? "\(subscription.sourceKind.singularLabel) · \(subscription.siteDomain)"
        let unread = metrics?.unreadCount ?? 0
        return HStack(spacing: 12) {
            NavigationLink {
                if subscription.sourceKind == .writer {
                    AuthorDetailView(
                        authorName: subscription.title,
                        sourceDomain: subscription.siteDomain,
                        authorID: subscription.authorID ?? AuthorIdentityMatcher.deterministicAuthorID(
                            domain: subscription.siteDomain,
                            authorName: subscription.title
                        ),
                        authorAvatarURL: subscription.authorAvatarURL,
                        feedURLHint: subscription.feedURL,
                        store: store
                    )
                } else {
                    FeedDetailView(
                        store: store,
                        target: .subscription(subscription),
                        usesSplitDetailSelection: usesSplitDetailSelection,
                        onToast: { showToast($0) }
                    )
                }
            } label: {
                FollowingFeedLinkContent(
                    subscription: subscription,
                    subtitle: subtitle,
                    unreadCount: unread
                )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("subscriptions.row.\(subscription.id)")

            Button {
                pendingUnfollowSubscription = subscription
            } label: {
                Text("Following")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .padding(.horizontal, 16)
                    .frame(height: 36)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Unfollow \(subscription.title)")
        }
    }

    // MARK: - 1-Tap Unified Filter Chips Bar (All / Writers / Feeds / Newsletters)

    private var filterChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChipButton(
                    title: String(localized: "All"),
                    isSelected: activeFilter == nil,
                    identifier: "following.filter.all"
                ) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        activeFilter = nil
                    }
                }

                ForEach(FollowedSourceKind.allCases, id: \.self) { kind in
                    filterChipButton(
                        title: kind.pluralFilterLabel,
                        isSelected: activeFilter == kind,
                        identifier: "following.filter.\(kind.rawValue)"
                    ) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            activeFilter = (activeFilter == kind) ? nil : kind
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .readerPodSoftScrollEdges()
    }

    private func filterChipButton(
        title: String,
        isSelected: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(isSelected ? Color(uiColor: .systemBackground) : .primary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(minHeight: 36)
                .background(
                    isSelected ? Color.primary : Color(.secondarySystemGroupedBackground),
                    in: Capsule()
                )
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(isSelected ? 0 : 0.12), lineWidth: 0.5)
                )
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    // MARK: - Gmail Newsletters Section (Unified Following Visibility)

    private func gmailNewslettersSection(senders: [String], hasAboveSubscriptions: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Gmail Newsletters")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer()
                Button {
                    store.sourceAddCoordinator.presentGmailConnectionManagement(from: .followingToolbar)
                } label: {
                    Text(gmailHealth == .sessionExpired ? "Reconnect" : "Manage")
                        .font(DesignTokens.Typography.footnote.weight(.medium))
                        .foregroundStyle(gmailHealth == .sessionExpired ? .orange : DesignTokens.Colors.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("following.gmail.manageButton")
            }

            LazyVStack(spacing: 14) {
                ForEach(senders, id: \.self) { senderEmail in
                    let domain = senderEmail.split(separator: "@").last.map(String.init) ?? senderEmail
                    let displayName = senderEmail.split(separator: "@").first.map(String.init) ?? senderEmail
                    Button {
                        store.sourceAddCoordinator.presentGmailConnectionManagement(from: .followingToolbar)
                    } label: {
                        HStack(spacing: 12) {
                            NewsletterSenderBadgeView(
                                senderName: displayName,
                                domain: domain,
                                size: 44,
                                cornerRadius: 11
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(senderEmail)
                                    .font(DesignTokens.Typography.body.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                    .lineLimit(1)
                                Text(gmailHealth == .sessionExpired ? "Gmail · Session Expired" : "Gmail Newsletter")
                                    .font(DesignTokens.Typography.footnote)
                                    .foregroundStyle(gmailHealth == .sessionExpired ? .orange : DesignTokens.Colors.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(DesignTokens.Typography.captionSemibold)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, hasAboveSubscriptions ? 12 : 4)
    }

    @MainActor
    private func refreshFollowingFeeds() async {
        if store.isRefreshingFeeds {
            showToast(String(localized: "Already refreshing feeds…"))
            return
        }
        if store.isAuthenticated && LiveServicesManager.isSignedIn {
            await store.hydrateCloudFeedSubscriptions(force: true)
        }
        let priorFailures = Dictionary(uniqueKeysWithValues: store.subscriptions.map { ($0.id, $0.consecutiveFailures) })
        let added = await store.refreshAllRSSFeeds()
        let newlyFailed = store.subscriptions.filter { sub in
            sub.consecutiveFailures > (priorFailures[sub.id] ?? 0)
        }
        if added > 0 {
            showToast(String(localized: "\(added) new articles added"))
        }
        if let firstFailed = newlyFailed.first {
            canRetryFeedRefresh = true
            feedErrorAlertTitle = String(localized: "Couldn't Refresh Feed")
            if newlyFailed.count == 1 {
                feedErrorAlertMessage = String(localized: "We couldn't reach \(firstFailed.title) right now. Check your connection and try again.")
            } else {
                feedErrorAlertMessage = String(localized: "We couldn't reach \(newlyFailed.count) feeds right now. Check your connection and try again.")
            }
        } else if added == 0 {
            showToast(String(localized: "Up to date"))
        }
    }

    // MARK: - Helpers

    private func refreshMetricsCacheIfNeeded() {
        let key = currentMetricsKey
        guard cachedMetricsKey != key else { return }
        cachedMetricsByID = computeMetrics(for: key.subscriptions)
        cachedMetricsKey = key
    }

    private func primaryCapsuleButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(uiColor: .systemBackground))
                .padding(.horizontal, 18)
                .frame(minHeight: 44)
                .background(Color.primary, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func sanitizeSeededFeedsIfNeeded() {
        guard !didSanitizeSeededFeeds else { return }
        didSanitizeSeededFeeds = true

        let brokenIDs = store.subscriptions
            .filter { $0.siteDomain.lowercased().contains("example-broken-blog") || $0.feedURL.lowercased().contains("example-broken-blog") }
            .map(\.id)
        for id in brokenIDs {
            store.unsubscribeFeed(id, clearUnreadInbox: false)
        }
    }

    private func matchingItems(for subscription: FeedSubscriptionItem) -> [LibraryItemViewModel] {
        let subDomain = AuthorIdentityMatcher.normalizedDomain(from: subscription.siteDomain)
        let subTitle = subscription.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let isMultiAuthorFeed = AuthorIdentityMatcher.isAuthorScopedFeedURL(subscription.feedURL)
            || AuthorIdentityMatcher.isSharedHostingDomain(subDomain)
            || (subscription.sourceKind == .writer && !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: subTitle, domain: subDomain))
        let targetNames: Set<String> = subTitle.isEmpty ? [] : [subTitle]
        let knownDomains: Set<String> = subDomain.isEmpty ? [] : [subDomain]

        return store.items.filter { item in
            AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetNames,
                targetDomain: subDomain,
                isMultiAuthorHost: isMultiAuthorFeed,
                itemAuthors: item.authors,
                itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain,
                itemCanonicalURL: item.canonicalURL,
                targetAuthorID: subscription.authorID,
                itemAuthorID: item.authorID,
                knownTargetDomains: knownDomains,
                requireDomainScopeWhenIDMissing: !knownDomains.isEmpty
            )
        }
    }

    private func showToast(_ message: String, undoAction: (() -> Void)? = nil) {
        toastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = message
            toastUndoAction = undoAction
        }
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                toastMessage = nil
                toastUndoAction = nil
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

    /// Canonical deterministic RFC-4122 UUID v5 matching Cloudflare Edge `computeCompositeAuthorId`.
    var canonicalAuthorID: String {
        AuthorIdentityMatcher.deterministicAuthorID(domain: domain, authorName: name)
    }

    var batchLookupItem: AuthorBatchLookupItem {
        AuthorBatchLookupItem(
            authorID: canonicalAuthorID,
            domain: domain,
            authorName: name
        )
    }
}

enum WriterCategory: String, CaseIterable, Identifiable, Sendable {
    case suggested = "Suggested Writers"
    case theAtlantic = "The Atlantic"
    case techCommentators = "Tech Commentators"
    case nytimes = "The New York Times"

    var id: String { rawValue }
    var localizedLabel: String {
        switch self {
        case .suggested: return String(localized: "Suggested Writers")
        case .theAtlantic: return String(localized: "The Atlantic")
        case .techCommentators: return String(localized: "Tech Commentators")
        case .nytimes: return String(localized: "The New York Times")
        }
    }
    var title: String { localizedLabel }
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
        // Suggested Writers (Figma 32:1454 & 32:1785)
        SuggestedWriter(id: "pop-1", name: "Tim Urban", domain: "waitbutwhy.com", feedURL: "https://waitbutwhy.com/feed", category: .suggested),
        SuggestedWriter(id: "pop-2", name: "Stephen Wolfram", domain: "writings.stephenwolfram.com", feedURL: "https://writings.stephenwolfram.com/feed/", category: .suggested),
        SuggestedWriter(id: "pop-3", name: "Morgan Housel", domain: "collabfund.com", feedURL: "https://collabfund.com/blog/rss/", category: .suggested),
        SuggestedWriter(id: "pop-4", name: "Agnes Callard", domain: "thepointmag.com", feedURL: "https://thepointmag.com/feed/", category: .suggested),
        SuggestedWriter(id: "pop-5", name: "Paul Graham", domain: "paulgraham.com", feedURL: "https://www.aaronsw.com/2002/feeds/pgessays.rss", category: .suggested),
        SuggestedWriter(id: "pop-6", name: "Zeynep Tufekci", domain: "insight.substack.com", feedURL: "https://www.theinsight.org/feed", category: .suggested),
        SuggestedWriter(id: "pop-7", name: "Tyler Cowen", domain: "marginalrevolution.com", feedURL: "https://marginalrevolution.com/feed", category: .suggested),
        SuggestedWriter(id: "pop-8", name: "Scott Alexander", domain: "astralcodexten.com", feedURL: "https://www.astralcodexten.com/feed", category: .suggested),
        SuggestedWriter(id: "pop-9", name: "David Perell", domain: "perell.com", feedURL: "https://perell.com/feed/", category: .suggested),
        SuggestedWriter(id: "pop-10", name: "Nadia Asparouhova", domain: "nadia.xyz", feedURL: "https://nadia.xyz/rss.xml", category: .suggested),
        SuggestedWriter(id: "pop-11", name: "Sam Altman", domain: "blog.samaltman.com", feedURL: "https://blog.samaltman.com/posts.atom", category: .suggested),
        SuggestedWriter(id: "pop-12", name: "Simon Sarris", domain: "simonsarris.com", feedURL: "https://simonsarris.substack.com/feed", category: .suggested),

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

// MARK: - Borderless Following Row Content (Strict 4-Class Image Separation)

struct FollowingFeedLinkContent: View {
    let subscription: FeedSubscriptionItem
    let subtitle: String
    let unreadCount: Int

    @Environment(\.colorScheme) private var colorScheme

    private var hasFeedError: Bool {
        subscription.status == .error || subscription.consecutiveFailures > 0
    }

    var body: some View {
        HStack(spacing: 12) {
            leadingIcon

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(subscription.title)
                        .font(DesignTokens.Typography.cardTitle)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .lineLimit(1)

                    if hasFeedError {
                        HStack(spacing: 3) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2.weight(.semibold))
                            Text("Issue")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(DesignTokens.Colors.warning)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(DesignTokens.Colors.warning.opacity(0.14), in: Capsule())
                        .fixedSize()
                        .accessibilityLabel("Couldn't refresh feed")
                    } else if unreadCount > 0 {
                        Text("\(unreadCount) unread")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(DesignTokens.Colors.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
                            .fixedSize()
                    }
                }

                Text(subtitle)
                    .font(DesignTokens.Typography.footnote)
                    .foregroundStyle(hasFeedError ? DesignTokens.Colors.warning : DesignTokens.Colors.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch subscription.sourceKind {
        case .writer:
            AuthorPortraitAvatarView(
                authorName: subscription.title,
                domain: subscription.siteDomain,
                avatarURL: subscription.authorAvatarURL.flatMap(URL.init(string:)),
                authorID: subscription.authorID ?? AuthorIdentityMatcher.deterministicAuthorID(
                    domain: subscription.siteDomain,
                    authorName: subscription.title
                ),
                size: 44,
                cornerRadius: 22,
                isCircular: true
            )
        case .newsletter:
            NewsletterSenderBadgeView(
                senderName: subscription.title,
                domain: subscription.siteDomain,
                size: 44,
                cornerRadius: 11
            )
        case .feed:
            SourceFaviconView(
                domain: subscription.siteDomain,
                fallbackTitle: subscription.title,
                size: 44,
                cornerRadius: 11,
                isCircular: false,
                preferSiteIconOnly: true
            )
        }
    }
}

private struct ConditionalSearchableModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var text: String
    let prompt: LocalizedStringKey

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.searchable(
                text: $text,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: prompt
            )
        } else {
            content
        }
    }
}

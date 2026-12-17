import ReaderPodCore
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

    private enum SubscriptionsActiveSheet: String, Identifiable {
        case forwardNewsletters
        case gmailSync
        case manageGmailSync

        var id: String { rawValue }
    }

    @AppStorage(GmailFollowedSendersStore.storageKey) private var followedGmailSendersJSON: String = "[]"
    @State private var gmailHealth: GmailConnectionHealth = IntegrationsService.gmailConnectionHealth
    @State private var searchText: String = ""
    @State private var activeFilter: FeedKindFilter? = nil
    @State private var isPushingDiscoverWriters: Bool = false
    @State private var activeSheet: SubscriptionsActiveSheet? = nil
    @State private var didSanitizeSeededFeeds: Bool = false
    @State private var toastMessage: String?
    @State private var toastUndoAction: (() -> Void)?
    @State private var toastDismissTask: Task<Void, Never>?
    @State private var feedErrorAlertTitle: String = "Couldn't Refresh Feed"
    @State private var feedErrorAlertMessage: String?
    @State private var canRetryFeedRefresh: Bool = false
    @State private var pendingUnfollowSubscription: FeedSubscriptionItem? = nil
    @State private var cachedRowMetricsKey: SubscriptionMetricsCacheKey? = nil
    @State private var cachedRowMetrics: [String: SubscriptionRowMetrics] = [:]
    @State private var metricsRefreshToken: Int = 0

    public init(store: ReaderPodAppStore, usesSplitDetailSelection: Bool = false) {
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
    }

    private struct SubscriptionRowMetrics: Equatable {
        let latestItemDate: Date?
        let unreadCount: Int
        let kind: FeedKindFilter
        let isCircularAvatar: Bool
        let subtitle: String
    }

    private struct SubscriptionMetricsCacheKey: Equatable {
        let subscriptionSignature: [String]
        let itemsDigest: Int
        let refreshToken: Int
    }

    private static func itemsMutationDigest(for items: [LibraryItemViewModel]) -> Int {
        var hasher = Hasher()
        hasher.combine(items.count)
        for item in items {
            hasher.combine(item.id)
            hasher.combine(item.state.rawValue)
            hasher.combine(item.progressRatio >= 0.95)
            hasher.combine(item.publishedAt?.timeIntervalSinceReferenceDate)
        }
        return hasher.finalize()
    }

    private enum FeedKindFilter: String, CaseIterable, Identifiable {
        case newsletters
        case writerFeeds
        case rssFeeds

        var id: String { rawValue }

        var title: String {
            switch self {
            case .newsletters: return "Newsletters"
            case .writerFeeds: return "Writers"
            case .rssFeeds: return "Feeds"
            }
        }

        var singularSubtitle: String {
            switch self {
            case .newsletters: return "Newsletter"
            case .writerFeeds: return "Writer"
            case .rssFeeds: return "Feed"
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

    private var followedGmailSenders: [String] {
        guard gmailHealth != .disconnected else { return [] }
        return GmailFollowedSendersStore.decode(followedGmailSendersJSON).sorted()
    }

    private var filteredGmailSenders: [String] {
        if let activeFilter, activeFilter != .newsletters {
            return []
        }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return followedGmailSenders }
        return followedGmailSenders.filter { $0.lowercased().contains(query) }
    }

    private var hasAnyFollowingSources: Bool {
        !cleanSubscriptions.isEmpty || !followedGmailSenders.isEmpty
    }

    private var gmailMenuLabel: String {
        switch gmailHealth {
        case .disconnected: return "Connect Gmail"
        case .connected: return "Manage Gmail Sync"
        case .sessionExpired: return "Reconnect Gmail"
        }
    }

    private var gmailMenuSystemImage: String {
        switch gmailHealth {
        case .disconnected: return "envelope.fill"
        case .connected: return "envelope.badge.fill"
        case .sessionExpired: return "exclamationmark.triangle.fill"
        }
    }

    private var currentMetricsCacheKey: SubscriptionMetricsCacheKey {
        SubscriptionMetricsCacheKey(
            subscriptionSignature: cleanSubscriptions.map { "\($0.id)|\($0.status.rawValue)|\($0.consecutiveFailures)" },
            itemsDigest: Self.itemsMutationDigest(for: store.items),
            refreshToken: metricsRefreshToken
        )
    }

    private func resolvedMetricsBySubscriptionID(
        for subscriptions: [FeedSubscriptionItem],
        key: SubscriptionMetricsCacheKey
    ) -> [String: SubscriptionRowMetrics] {
        if cachedRowMetricsKey == key {
            return cachedRowMetrics
        }
        return computeMetricsBySubscriptionID(for: subscriptions)
    }

    private func filteredSubscriptions(
        from subscriptions: [FeedSubscriptionItem],
        metricsByID: [String: SubscriptionRowMetrics]
    ) -> [FeedSubscriptionItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matching = subscriptions.filter { sub in
            let kind = metricsByID[sub.id]?.kind ?? inferKind(for: sub)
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
        let metricsKey = currentMetricsCacheKey
        let metricsByID = resolvedMetricsBySubscriptionID(for: subscriptions, key: metricsKey)
        let visibleFollowing = filteredSubscriptions(from: subscriptions, metricsByID: metricsByID)
        let visibleGmailSenders = filteredGmailSenders

        ZStack(alignment: .bottom) {
            surfaceBackground.ignoresSafeArea()

            ScrollView(.vertical) {
                if subscriptions.isEmpty && followedGmailSenders.isEmpty {
                    ContentUnavailableView {
                        Label("Not Following Anything Yet", systemImage: "dot.radiowaves.up.forward")
                    } description: {
                        Text("Follow writers, newsletters, or RSS feeds to receive new posts in your Inbox.")
                    } actions: {
                        primaryCapsuleButton("Explore Writers & Feeds") {
                            isPushingDiscoverWriters = true
                        }
                    }
                    .padding(.bottom, 48)
                    .containerRelativeFrame(.vertical)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        // Horizontal filter chips
                        filterChipsBar

                        if visibleFollowing.isEmpty && visibleGmailSenders.isEmpty {
                            ContentUnavailableView {
                                Label(
                                    searchText.isEmpty ? "No Matching Feeds" : "No Results",
                                    systemImage: searchText.isEmpty ? "line.3.horizontal.decrease.circle" : "magnifyingglass"
                                )
                            } description: {
                                Text(searchText.isEmpty ? "No feeds match the current filter." : "No results for \"\(searchText)\".")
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
                                    primaryCapsuleButton("Clear Filter") {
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
                                        let rowMetrics = metricsByID[subscription.id]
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
                                                    subtitle: rowMetrics?.subtitle ?? inferKind(for: subscription).singularSubtitle,
                                                    unreadCount: rowMetrics?.unreadCount ?? 0,
                                                    isCircularAvatar: rowMetrics?.isCircularAvatar ?? false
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
                                }
                                .padding(.horizontal, 16)
                                .padding(.top, 4)
                            }

                            if !visibleGmailSenders.isEmpty {
                                gmailNewslettersSection(
                                    senders: visibleGmailSenders,
                                    hasFollowingAbove: !visibleFollowing.isEmpty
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
                    undoTitle: toastUndoAction != nil ? "Undo" : nil,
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
            title: "Following is a Pro feature",
            subtitle: "Follow writers, newsletters, and RSS feeds\nin one place.",
            onUpgrade: { store.isPresentingProPaywall = true },
            onGoToQueue: {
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
            "Unfollow \(pendingUnfollowSubscription?.title ?? "Feed")?",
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
                    showToast("Unfollowed \(sub.title)") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            store.restoreSubscription(sub)
                        }
                    }
                }
            }
            Button("Cancel", role: .cancel) {
                pendingUnfollowSubscription = nil
            }
        } message: {
            Text("New issues from this feed will stop appearing in your Inbox.")
        }
        .toolbar {
            if store.hasProAccess {
                ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Menu {
                        Button {
                            activeSheet = gmailHealth == .disconnected ? .gmailSync : .manageGmailSync
                        } label: {
                            Label(gmailMenuLabel, systemImage: gmailMenuSystemImage)
                        }

                        Button {
                            activeSheet = .forwardNewsletters
                        } label: {
                            Label("Forward via Email", systemImage: "arrowshape.turn.up.right")
                        }
                    } label: {
                        Label("Add Newsletters", systemImage: "envelope.badge.plus")
                    }

                    Button {
                        isPushingDiscoverWriters = true
                    } label: {
                        Label("Add Feeds & Writers", systemImage: "dot.radiowaves.up.forward")
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                }
                .accessibilityLabel("Add newsletters or feeds")
                .accessibilityIdentifier("subscriptions.addButton")
                }
            }
        }
        .navigationDestination(isPresented: $isPushingDiscoverWriters) {
            DiscoverWritersView(
                store: store,
                usesSplitDetailSelection: usesSplitDetailSelection,
                onToast: { showToast($0) }
            )
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .forwardNewsletters:
                ForwardNewslettersView(forwardingAddress: store.newsletterForwardingAddress, store: store)
            case .gmailSync:
                SyncNewslettersView(store: store)
            case .manageGmailSync:
                ManageGmailSyncView(store: store)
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
            metricsRefreshToken &+= 1
            rebuildMetricsCache()
        }
        .onChange(of: currentMetricsCacheKey) { _, _ in
            rebuildMetricsCache()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            gmailHealth = IntegrationsService.gmailConnectionHealth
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
                            .background(Color(.secondarySystemGroupedBackground), in: Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                            )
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
                            .padding(.vertical, 8)
                            .frame(minHeight: 36)
                            .background(Color.primary, in: Capsule())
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
                                .padding(.vertical, 8)
                                .frame(minHeight: 36)
                                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                                )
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

    // MARK: - Gmail Newsletters Section (Unified Following Visibility)

    private func gmailNewslettersSection(senders: [String], hasFollowingAbove: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Gmail Newsletters")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer()
                Button {
                    activeSheet = .manageGmailSync
                } label: {
                    Text(gmailHealth == .sessionExpired ? "Reconnect" : "Manage")
                        .font(DesignTokens.Typography.footnote.weight(.medium))
                        .foregroundStyle(gmailHealth == .sessionExpired ? .orange : DesignTokens.Colors.accent)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            LazyVStack(spacing: 14) {
                ForEach(senders, id: \.self) { senderEmail in
                    let domain = senderEmail.split(separator: "@").last.map(String.init) ?? senderEmail
                    let displayName = senderEmail.split(separator: "@").first.map(String.init) ?? senderEmail
                    Button {
                        activeSheet = .manageGmailSync
                    } label: {
                        HStack(spacing: 12) {
                            SourceFaviconView(
                                domain: domain,
                                fallbackTitle: displayName,
                                size: 44,
                                cornerRadius: 11,
                                isCircular: false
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
        .padding(.top, hasFollowingAbove ? 12 : 4)
    }

    @MainActor
    private func refreshFollowingFeeds() async {
        if store.isRefreshingFeeds {
            showToast("Already refreshing feeds…")
            return
        }
        let timer = ReliabilityOperationTimer()
        let activeFeedCount = store.subscriptions.filter { $0.status != .paused }.count
        let priorFailures = Dictionary(uniqueKeysWithValues: store.subscriptions.map { ($0.id, $0.consecutiveFailures) })
        let added = await store.refreshAllRSSFeeds()
        let newlyFailed = store.subscriptions.filter { sub in
            sub.consecutiveFailures > (priorFailures[sub.id] ?? 0)
        }
        let result: ReliabilityResult = {
            if newlyFailed.isEmpty { return .success }
            return newlyFailed.count < max(1, activeFeedCount) ? .partial : .failure
        }()
        let errorCategory: ReliabilityErrorCategory = newlyFailed.isEmpty
            ? .none
            : (store.isOfflineMode ? .offline : .network)
        LiveServicesManager.reliabilityTelemetry.recordFeedRefreshCompleted(
            operationID: timer.operationID,
            sourceType: .rss,
            result: result,
            errorCategory: errorCategory,
            durationMS: timer.elapsedMilliseconds(),
            feedCount: activeFeedCount,
            failedCount: newlyFailed.count,
            itemsAdded: added,
            cacheHit: .network,
            networkState: ReliabilityNetworkState(isOffline: store.isOfflineMode)
        )
        metricsRefreshToken &+= 1
        rebuildMetricsCache()
        if added > 0 {
            showToast("\(added) new \(added == 1 ? "article" : "articles") added")
        }
        if let firstFailed = newlyFailed.first {
            canRetryFeedRefresh = true
            feedErrorAlertTitle = "Couldn't Refresh Feed"
            if newlyFailed.count == 1 {
                feedErrorAlertMessage = "We couldn't reach \(firstFailed.title) right now. Check your connection and try again."
            } else {
                feedErrorAlertMessage = "We couldn't reach \(newlyFailed.count) feeds right now. Check your connection and try again."
            }
        } else if added == 0 {
            showToast("Up to date")
        }
    }

    // MARK: - Helpers

    private func primaryCapsuleButton(_ title: String, action: @escaping () -> Void) -> some View {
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

    private func rebuildMetricsCache() {
        let key = currentMetricsCacheKey
        cachedRowMetrics = computeMetricsBySubscriptionID(for: cleanSubscriptions)
        cachedRowMetricsKey = key
    }

    /// Precomputes latest item date, unread count, kind, and formatted subtitle for every subscription
    /// once per list/library change so sorting and row rendering perform strictly O(1) dictionary lookups.
    private func computeMetricsBySubscriptionID(
        for subscriptions: [FeedSubscriptionItem]
    ) -> [String: SubscriptionRowMetrics] {
        guard !subscriptions.isEmpty else { return [:] }
        let items = store.items
        var result: [String: SubscriptionRowMetrics] = Dictionary(minimumCapacity: subscriptions.count)

        for subscription in subscriptions {
            let subDomain = AuthorIdentityMatcher.normalizedDomain(from: subscription.siteDomain)
            let subTitle = subscription.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let feedLower = subscription.feedURL.lowercased()
            let isMultiAuthorFeed = feedLower.contains("/author/")
                || feedLower.contains("/authors/")
                || feedLower.contains("/profile/")
                || feedLower.contains("/column/")
                || AuthorIdentityMatcher.isSharedHostingDomain(subDomain)
            let targetNames: Set<String> = subTitle.isEmpty ? [] : [subTitle]

            var latestDate: Date? = nil
            var unread = 0
            for item in items {
                guard AuthorIdentityMatcher.matchesArticle(
                    targetAuthorNames: targetNames,
                    targetDomain: subDomain,
                    isMultiAuthorHost: isMultiAuthorFeed,
                    itemAuthors: item.authors,
                    itemAuthorsDisplay: item.authorsDisplay,
                    itemDomain: item.sourceDomain,
                    itemCanonicalURL: item.canonicalURL
                ) else {
                    continue
                }
                let itemDate = item.publishedAt ?? item.savedAt
                if let existing = latestDate {
                    if itemDate > existing { latestDate = itemDate }
                } else {
                    latestDate = itemDate
                }
                if item.progressRatio < 0.95 && item.state != .archive {
                    unread += 1
                }
            }

            let kind = inferKind(for: subscription)
            let subtitle: String
            if subscription.status == .error || subscription.consecutiveFailures > 0 {
                subtitle = "\(kind.singularSubtitle) · Couldn't refresh"
            } else if let latestDate {
                subtitle = "\(kind.singularSubtitle) · \(EditorialDateFormatter.shortLabel(for: latestDate))"
            } else {
                subtitle = kind.singularSubtitle
            }

            let isCircular = AuthorDirectory.curatedSeedProfile(forDomain: subscription.siteDomain)?.isPersonalSite == true
            result[subscription.id] = SubscriptionRowMetrics(
                latestItemDate: latestDate,
                unreadCount: unread,
                kind: kind,
                isCircularAvatar: isCircular,
                subtitle: subtitle
            )
        }
        return result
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
                            Text("Issue")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(errorForeground)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(errorBackground, in: Capsule())
                        .fixedSize()
                        .accessibilityLabel("Couldn't refresh feed")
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

private struct ConditionalSearchableModifier: ViewModifier {
    let isEnabled: Bool
    @Binding var text: String
    let prompt: String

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


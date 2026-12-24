import AuthenticationServices
import ReaderPodCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Unified Add Sources Sheet (Issues #12 & #48)

/// Single unified Add Sources experience shared by Inbox (`+`), Following (`+`), empty states,
/// and Gmail session-expired banners — hosted ONCE at `ReaderPodApp` root via `SourceAddCoordinator`.
///
/// Architectural guarantees:
/// - Zero duplicated menus, zero duplicated Gmail/Forwarding sheets, zero stacked sheet-on-sheet modals.
/// - Strict 4-Class Image Separation: Writers use `AuthorPortraitAvatarView` (portrait or initials,
///   NEVER publisher logos), Feeds use `SourceFaviconView(preferSiteIconOnly: true)`, Newsletters use
///   `NewsletterSenderBadgeView`.
/// - Selecting a Writer pushes `AuthorDetailView` keyed by canonical `author_id`; selecting a
///   Publisher/RSS URL pushes `FeedDetailView` keyed by canonical `feed_id` / `feedURL`.
public struct AddSourcesView: View {
    @Bindable var store: ReaderPodAppStore
    let initialRoute: SourceAddRoute

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    private enum AddSourcesAlertAction {
        case none
        case retryConnectGmail
        case retryForwardingCheck
    }

    private enum AddSourcesModalSheet: Identifiable {
        case languagePicker
        case routeBuilder(initialBuilderID: String?)

        var id: String {
            switch self {
            case .languagePicker: return "language-picker"
            case .routeBuilder(let id): return "route-builder-\(id ?? "default")"
            }
        }
    }

    @State private var selectedTab: SourceAddTab
    @State private var selectedCategory: FeedDirectoryCategory = .popular
    @State private var searchText: String = ""
    @State private var resolvingFeedKeys: Set<String> = []
    @State private var activeModalSheet: AddSourcesModalSheet? = nil
    @State private var pushedDirectoryItem: FeedDirectoryItemDTO? = nil
    @State private var pushedCustomFeedTarget: FeedDetailTarget? = nil
    @State private var resolvedRemoteResponse: FeedResolveResponseDTO? = nil
    @State private var isResolvingSearch: Bool = false
    @State private var languagePreferences = LanguagePreferences.shared
    @State private var feedDirectory = FeedDirectoryService.shared
    @State private var gmailHealth: GmailConnectionHealth? = nil
    @State private var gmailAccountEmail: String? = nil
    @State private var gmailRefreshID = UUID()
    @State private var isConnectingGmail: Bool = false
    @State private var isPushingGmailManagement: Bool = false
    @State private var oauthCoordinator = GmailOAuthSessionCoordinator()
    @State private var copiedForwardingAddress: Bool = false
    @State private var isInstructionsExpanded: Bool = false
    @State private var isCheckingForwarded: Bool = false
    @State private var fetchedForwardingAddress: String? = nil
    @State private var isForwardingAliasDisabled: Bool = false
    @State private var isLoadingForwardingAddress: Bool = false
    @State private var forwardingAliasStatusMessage: String? = nil
    @State private var forwardingRefreshNonce = UUID()
    @State private var forwardingStatusMessage: String? = nil
    @State private var forwardingStatusIsNeutral: Bool = false
    @State private var alertTitle: String = ""
    @State private var alertMessage: String? = nil
    @State private var alertAction: AddSourcesAlertAction = .none
    @State private var statusBanner: String? = nil
    @State private var statusBannerTask: Task<Void, Never>? = nil

    public init(store: ReaderPodAppStore, initialRoute: SourceAddRoute) {
        self.store = store
        self.initialRoute = initialRoute
        self._selectedTab = State(initialValue: initialRoute.initialTab)
        let gmailEnabled = LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled)
        self._isPushingGmailManagement = State(
            initialValue: store.hasPlusAccess && gmailEnabled && initialRoute.openGmailManagement
        )
    }

    private var isGmailSyncEnabled: Bool {
        LiveServicesManager.isFeatureEnabled(.gmailNewsletterSyncEnabled)
    }

    private var isSignedInForForwarding: Bool {
        store.isAuthenticated && LiveServicesManager.isSignedIn
    }

    /// Returns only a verified backend `rp-*` forwarding address — never a fabricated `reader-*` placeholder.
    private var resolvedForwardingAddress: String? {
        guard store.hasPlusAccess, !isForwardingAliasDisabled else { return nil }
        if let fetched = AddSourcesForwardingAliasValidator.sanitizedAuthoritativeAddress(fetchedForwardingAddress) {
            return fetched
        }
        guard isSignedInForForwarding else { return nil }
        return AddSourcesForwardingAliasValidator.sanitizedAuthoritativeAddress(store.newsletterForwardingAddress)
    }

    private var forwardingRefreshTaskID: String {
        "\(selectedTab == .newsletters)-\(store.hasPlusAccess)-\(isSignedInForForwarding)-\(forwardingRefreshNonce.uuidString)"
    }

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var looksLikeURLInput: Bool {
        FeedURLValidator.looksLikeFeedOrSiteInput(trimmedQuery)
    }

    private var normalizedEnteredFeedURL: String {
        guard looksLikeURLInput else { return "" }
        return FeedURLValidator.normalizedFeedURL(trimmedQuery, allowBareDomain: true) ?? ""
    }

    private var enteredHostDisplay: String {
        FeedURLValidator.siteDomain(forFeedURL: normalizedEnteredFeedURL)
            ?? AuthorIdentityMatcher.normalizedDomain(from: normalizedEnteredFeedURL)
    }

    private var activeLanguageFilter: [String]? {
        languagePreferences.activeFeedDiscoveryFilterCodes
    }

    private var directoryReloadTaskID: String {
        FeedDirectoryService.canonicalLangsKey(for: activeLanguageFilter)
    }

    private var visibleCategories: [FeedDirectoryCategory] {
        feedDirectory.visibleCategories(languages: activeLanguageFilter)
    }

    private var effectiveSelectedCategory: FeedDirectoryCategory? {
        if visibleCategories.contains(selectedCategory) {
            return selectedCategory
        }
        return visibleCategories.first
    }

    private func categoryDirectoryItems(for category: FeedDirectoryCategory) -> [FeedDirectoryItemDTO] {
        if category == .popular {
            return feedDirectory.popularItems(languages: activeLanguageFilter, limit: 200)
        }
        return feedDirectory.filteredItems(
            languages: activeLanguageFilter,
            category: category,
            query: ""
        )
    }

    private var dynamicWriterGroups: [DynamicWriterGroup] {
        feedDirectory.groupedWriters(languages: activeLanguageFilter)
    }

    private var visibleRouteBuilders: [PlatformRouteBuilderDTO] {
        feedDirectory.visibleRouteBuilders(languages: activeLanguageFilter)
    }

    private var matchingDirectoryItems: [FeedDirectoryItemDTO] {
        guard !trimmedQuery.isEmpty else { return [] }
        return feedDirectory.filteredItems(
            languages: nil,
            category: .popular,
            query: trimmedQuery,
            limit: 40
        ).filter { $0.resolvedFollowedSourceKind != .writer }
    }

    private var matchingDirectoryWriters: [FeedDirectoryItemDTO] {
        guard !trimmedQuery.isEmpty else { return [] }
        let feedKeys = Set(matchingDirectoryItems.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
        return feedDirectory.filteredWriters(
            languages: nil,
            query: trimmedQuery,
            limit: 30
        ).filter { writer in
            !feedKeys.contains(AuthorIdentityMatcher.normalizedFeedURL(writer.feedURL))
        }
    }

    private var remoteResolveCandidates: [FeedResolveCandidateDTO] {
        guard let response = resolvedRemoteResponse else { return [] }
        var excludedKeys = Set(matchingDirectoryItems.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
        for writer in matchingDirectoryWriters {
            excludedKeys.insert(AuthorIdentityMatcher.normalizedFeedURL(writer.feedURL))
        }
        if looksLikeURLInput, !normalizedEnteredFeedURL.isEmpty {
            excludedKeys.insert(AuthorIdentityMatcher.normalizedFeedURL(normalizedEnteredFeedURL))
        }
        var seenKeys = Set<String>()
        return response.candidates.filter { candidate in
            if candidate.isRssHub && !feedDirectory.rsshubEnabled && (candidate.fallbackFeedURL?.isEmpty ?? true) {
                return false
            }
            let key = AuthorIdentityMatcher.normalizedFeedURL(candidate.feedURL)
            return !key.isEmpty && !excludedKeys.contains(key) && seenKeys.insert(key).inserted
        }
    }

    private var matchingFollowedSources: [FeedSubscriptionItem] {
        guard !trimmedQuery.isEmpty else { return [] }
        let needle = trimmedQuery.lowercased()
        let matchedWriterFeedKeys = Set(matchingDirectoryWriters.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
        let matchedDirectoryKeys = Set(matchingDirectoryItems.map { AuthorIdentityMatcher.normalizedFeedURL($0.feedURL) })
        return store.subscriptions.filter { sub in
            let subKey = AuthorIdentityMatcher.normalizedFeedURL(sub.feedURL)
            guard !matchedWriterFeedKeys.contains(subKey), !matchedDirectoryKeys.contains(subKey) else {
                return false
            }
            return sub.title.lowercased().contains(needle)
                || sub.siteDomain.lowercased().contains(needle)
                || sub.feedURL.lowercased().contains(needle)
        }
    }

    private var visibleHydrationCandidates: [AuthorBatchLookupItem] {
        if !trimmedQuery.isEmpty {
            var candidates = matchingDirectoryWriters.map(\.writerBatchLookupItem)
            let resolvedWriters = remoteResolveCandidates
                .map { $0.toDirectoryItemDTO() }
                .filter { $0.resolvedFollowedSourceKind == .writer }
                .map(\.writerBatchLookupItem)
            candidates.append(contentsOf: resolvedWriters)
            return Array(candidates.prefix(25))
        }
        guard let activeCategory = effectiveSelectedCategory else { return [] }
        if activeCategory == .writers {
            return feedDirectory.filteredWriters(languages: activeLanguageFilter, limit: 25).map(\.writerBatchLookupItem)
        }
        return categoryDirectoryItems(for: activeCategory)
            .filter { $0.resolvedFollowedSourceKind == .writer }
            .prefix(25)
            .map(\.writerBatchLookupItem)
    }

    private var hydrationBatchTaskID: String {
        guard selectedTab == .feedsAndWriters else { return "newsletters" }
        let writerDigest = visibleHydrationCandidates.prefix(12).compactMap(\.authorID).joined(separator: ",")
        let activeSlug = effectiveSelectedCategory?.rawValue ?? "none"
        return trimmedQuery.isEmpty
            ? "catalog-\(activeSlug)-\(directoryReloadTaskID)-\(writerDigest)"
            : "search:\(trimmedQuery.lowercased())-\(writerDigest)"
    }

    private var resolveSearchTaskID: String {
        guard selectedTab == .feedsAndWriters else { return "" }
        let langKey = activeLanguageFilter?.joined(separator: ",") ?? "all"
        return "\(trimmedQuery.lowercased())|\(langKey)"
    }

    private var podcastsRefreshTaskID: String {
        guard selectedTab == .feedsAndWriters, selectedCategory == .podcasts else { return "" }
        return activeLanguageFilter?.joined(separator: ",") ?? "all"
    }

    private var isShowingAlert: Binding<Bool> {
        Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil; alertAction = .none } }
        )
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Source category", selection: $selectedTab) {
                    ForEach(SourceAddTab.allCases) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .accessibilityIdentifier("addSources.tabPicker")

                Group {
                    if selectedTab == .feedsAndWriters {
                        feedsAndWritersContent
                    } else {
                        newslettersContent
                    }
                }
            }
            .background(DesignTokens.Colors.canvas(for: colorScheme).ignoresSafeArea())
            .navigationTitle("Add Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        store.sourceAddCoordinator.dismiss()
                        dismiss()
                    }
                    .accessibilityIdentifier("addSources.doneButton")
                }

                if selectedTab == .feedsAndWriters {
                    if !visibleRouteBuilders.isEmpty {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                ForEach(visibleRouteBuilders) { builder in
                                    Button {
                                        activeModalSheet = .routeBuilder(initialBuilderID: builder.id)
                                    } label: {
                                        Label(builder.platform, systemImage: builder.icon)
                                    }
                                }
                            } label: {
                                Label("Add Platform Channel", systemImage: "plus.circle")
                            }
                            .id("addSources.routeBuilder.menu")
                            .accessibilityLabel("Add platform channel")
                            .accessibilityIdentifier("addSources.routeBuilder.menu")
                        }
                    }

                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            activeModalSheet = .languagePicker
                        } label: {
                            Label("Feed Languages", systemImage: "globe")
                                .foregroundStyle(
                                    languagePreferences.feedDiscoveryShowAllLanguages
                                        ? DesignTokens.Colors.textPrimary
                                        : DesignTokens.Colors.readableLink(for: colorScheme)
                                )
                        }
                        .id("add_sources.language_picker")
                        .accessibilityLabel("Filter feed languages: \(languagePreferences.feedDiscoveryPillLabel)")
                        .accessibilityIdentifier("add_sources.language_picker")
                    }
                }
            }
            .navigationDestination(isPresented: $isPushingGmailManagement) {
                GmailConnectionDetailView(
                    store: store,
                    forwardingAddress: resolvedForwardingAddress ?? ""
                )
            }
            .navigationDestination(item: $pushedDirectoryItem) { item in
                FeedDetailView(
                    store: store,
                    directoryItem: item,
                    rsshubEnabled: feedDirectory.rsshubEnabled,
                    onToast: { showStatusBanner($0) }
                )
            }
            .navigationDestination(item: $pushedCustomFeedTarget) { target in
                FeedDetailView(
                    store: store,
                    target: target,
                    onToast: { showStatusBanner($0) }
                )
            }
            .sheet(item: $activeModalSheet) { sheet in
                switch sheet {
                case .languagePicker:
                    FeedLanguagesPickerSheet(
                        preferences: languagePreferences,
                        directory: feedDirectory
                    )
                case .routeBuilder(let initialID):
                    RSSHubRouteBuilderSheet(
                        store: store,
                        builders: visibleRouteBuilders,
                        initialBuilderID: initialID,
                        onFollowed: { showStatusBanner($0) }
                    )
                }
            }
            .overlay(alignment: .bottom) {
                statusBannerOverlay
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.gmailAuthDidChange"))) { _ in
            guard isGmailSyncEnabled else { return }
            gmailHealth = nil
            gmailAccountEmail = nil
            gmailRefreshID = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("app.readerpod.authDidChange"))) { _ in
            if !LiveServicesManager.isSignedIn {
                fetchedForwardingAddress = nil
                isForwardingAliasDisabled = false
                forwardingAliasStatusMessage = nil
                forwardingStatusMessage = nil
            }
            forwardingRefreshNonce = UUID()
        }
        .task(id: selectedTab == .newsletters && store.hasPlusAccess && isGmailSyncEnabled ? gmailRefreshID : nil) {
            guard store.hasPlusAccess, selectedTab == .newsletters, isGmailSyncEnabled else { return }
            await refreshGmailConnectionState(for: gmailRefreshID)
        }
        .task(id: forwardingRefreshTaskID) {
            guard store.hasPlusAccess, selectedTab == .newsletters else { return }
            await refreshForwardingAlias()
        }
        .onChange(of: store.hasPlusAccess) { _, hasAccess in
            if !hasAccess {
                isPushingGmailManagement = false
                fetchedForwardingAddress = nil
            }
        }
        .onChange(of: store.sourceAddCoordinator.presentationRevision) { _, _ in
            if let route = store.sourceAddCoordinator.activeRoute {
                selectedTab = route.initialTab
                isPushingGmailManagement = store.hasPlusAccess && isGmailSyncEnabled && route.openGmailManagement
            }
        }
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            AddSourcesSnapshotWitness.signal("surface-appeared")
            #endif
        }
        .onChange(of: visibleCategories) { _, updated in
            if !updated.contains(selectedCategory), let first = updated.first {
                selectedCategory = first
            }
        }
        .task(id: directoryReloadTaskID) {
            await feedDirectory.loadDirectoryIfNeeded(languages: activeLanguageFilter)
        }
        .task(id: podcastsRefreshTaskID) {
            guard !podcastsRefreshTaskID.isEmpty else { return }
            await feedDirectory.loadPodcastsIfNeeded(languages: activeLanguageFilter)
        }
        .task(id: resolveSearchTaskID) {
            let query = trimmedQuery
            guard selectedTab == .feedsAndWriters, query.count >= 2 else {
                resolvedRemoteResponse = nil
                isResolvingSearch = false
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            isResolvingSearch = true
            let response = await feedDirectory.resolveFeeds(input: query, langs: activeLanguageFilter)
            guard !Task.isCancelled else { return }
            resolvedRemoteResponse = response
            isResolvingSearch = false
        }
        .task(id: hydrationBatchTaskID) {
            guard selectedTab == .feedsAndWriters else { return }
            if !trimmedQuery.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            let candidates = visibleHydrationCandidates
            guard !candidates.isEmpty else { return }
            #if DEBUG && targetEnvironment(simulator)
            AddSourcesSnapshotWitness.signal("hydrate-begin")
            defer { AddSourcesSnapshotWitness.signal("hydrate-finished") }
            #endif
            _ = await AuthorDirectory.hydrateWritersBatch(candidates)
        }
        .alert(alertTitle, isPresented: isShowingAlert) {
            switch alertAction {
            case .retryConnectGmail:
                if isGmailSyncEnabled {
                    Button("Try Again") {
                        alertAction = .none
                        connectGmail()
                    }
                    Button("Cancel", role: .cancel) { alertAction = .none }
                } else {
                    Button("OK", role: .cancel) { alertAction = .none }
                }
            case .retryForwardingCheck:
                Button("Try Again") {
                    alertAction = .none
                    checkForwardedIssues()
                }
                Button("Cancel", role: .cancel) { alertAction = .none }
            case .none:
                Button("OK", role: .cancel) {}
            }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    // MARK: - Tab 1: Feeds & Writers (Minimalist Apple HIG Multi-Language Discovery & Unified Search)

    private var feedsAndWritersContent: some View {
        VStack(spacing: 0) {
            if trimmedQuery.isEmpty && !visibleCategories.isEmpty {
                FeedDirectoryCategoryBar(
                    categories: visibleCategories,
                    selectedCategory: $selectedCategory
                )
            }

            ScrollView {
                // Plain VStack here avoids nesting FeedDirectoryListSection's LazyVStack inside another LazyVStack
                // (nested same-axis LazyVStacks break iOS 26 Dynamic Type height recomputation and scroll layout).
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                    if trimmedQuery.isEmpty {
                        if let staleCategory = feedDirectory.staleNoticeCategory,
                           staleCategory.shouldPresentToUser,
                           feedDirectory.hasAnyLoadedContent {
                            FeedDirectoryOfflineCacheNotice(category: staleCategory, accessibilityPrefix: "addSources") {
                                Task {
                                    await feedDirectory.loadDirectoryIfNeeded(
                                        languages: activeLanguageFilter,
                                        forceRefresh: true,
                                        isDeviceOffline: store.isOfflineMode
                                    )
                                }
                            }
                        }

                        if feedDirectory.isColdStartUnavailable,
                           let errorCategory = feedDirectory.lastErrorCategory,
                           errorCategory.shouldPresentToUser {
                            FeedDirectoryColdStartUnavailableView(
                                category: errorCategory,
                                accessibilityPrefix: "addSources"
                            ) {
                                Task {
                                    await feedDirectory.loadDirectoryIfNeeded(
                                        languages: activeLanguageFilter,
                                        forceRefresh: true,
                                        isDeviceOffline: store.isOfflineMode
                                    )
                                }
                            }
                            .padding(.top, DesignTokens.Spacing.xxl)
                        } else if feedDirectory.isLoadingDirectory && visibleCategories.isEmpty {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                ProgressView().controlSize(.small)
                                Text("Loading feeds…")
                                    .font(DesignTokens.Typography.footnote)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                            }
                            .padding(.horizontal, DesignTokens.Spacing.lg)
                            .padding(.vertical, DesignTokens.Spacing.md)
                        } else if let activeCategory = effectiveSelectedCategory {
                            if activeCategory == .writers {
                                ForEach(dynamicWriterGroups) { group in
                                    AddSourcesWriterCarouselSection(
                                        group: group,
                                        rsshubEnabled: feedDirectory.rsshubEnabled,
                                        store: store,
                                        resolvingFeedKeys: resolvingFeedKeys,
                                        matchingSubscription: { matchingSubscription(for: $0) },
                                        onToggleFollow: { toggleFollowDirectoryItem($0, existing: $1) }
                                    )
                                }
                            } else {
                                directorySection(
                                    title: nil,
                                    category: activeCategory,
                                    items: categoryDirectoryItems(for: activeCategory)
                                )
                            }
                        } else {
                            AddSourcesEmptyLanguageActionsView(
                                hasRouteBuilders: !visibleRouteBuilders.isEmpty,
                                isShowingAllLanguages: languagePreferences.feedDiscoveryShowAllLanguages,
                                onOpenRouteBuilder: {
                                    activeModalSheet = .routeBuilder(initialBuilderID: visibleRouteBuilders.first?.id)
                                },
                                onOpenNewsletters: {
                                    selectedTab = .newsletters
                                },
                                onShowAllLanguages: {
                                    languagePreferences.feedDiscoveryShowAllLanguages = true
                                }
                            )
                        }
                    } else {
                        AddSourcesSearchResultsView(
                            store: store,
                            looksLikeURLInput: looksLikeURLInput,
                            normalizedEnteredFeedURL: normalizedEnteredFeedURL,
                            enteredHostDisplay: enteredHostDisplay,
                            isResolvingSearch: isResolvingSearch,
                            rsshubEnabled: feedDirectory.rsshubEnabled,
                            resolvingFeedKeys: resolvingFeedKeys,
                            remoteResolveCandidates: remoteResolveCandidates,
                            matchingDirectoryItems: matchingDirectoryItems,
                            matchingDirectoryWriters: matchingDirectoryWriters,
                            matchingFollowedSources: matchingFollowedSources,
                            matchingDirectorySubscription: { matchingSubscription(for: $0) },
                            onFollowCustomURL: { followCustomFeedURL($0, host: $1) },
                            onToggleDirectoryItem: { toggleFollowDirectoryItem($0, existing: $1) },
                            onOpenDirectoryItem: { pushedDirectoryItem = $0 },
                            onUnfollowSubscription: { sub in
                                withAnimation(.snappy) {
                                    store.unsubscribeFeed(sub.id, clearUnreadInbox: false)
                                }
                                showStatusBanner(String(localized: "Unfollowed \(sub.title)"))
                            },
                            onShowToast: { showStatusBanner($0) }
                        )
                    }
                }
                .padding(.top, DesignTokens.Spacing.xs)
                .padding(.bottom, DesignTokens.Spacing.xxxl)
            }
            .refreshable {
                await feedDirectory.loadDirectoryIfNeeded(
                    languages: activeLanguageFilter,
                    forceRefresh: true,
                    isDeviceOffline: store.isOfflineMode
                )
                guard !Task.isCancelled else { return }
                if selectedCategory == .podcasts {
                    await feedDirectory.loadPodcastsIfNeeded(languages: activeLanguageFilter)
                }
            }
            .background(DesignTokens.Colors.canvas(for: colorScheme))
            .accessibilityIdentifier("addSources.feedsAndWritersContent")
        }
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search feeds or paste URL"
        )
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onSubmit(of: .search) {
            if looksLikeURLInput, !normalizedEnteredFeedURL.isEmpty {
                pushedCustomFeedTarget = .customURL(
                    domain: enteredHostDisplay.isEmpty ? normalizedEnteredFeedURL : enteredHostDisplay,
                    feedURL: normalizedEnteredFeedURL
                )
            } else if let firstMatch = matchingDirectoryItems.first {
                pushedDirectoryItem = firstMatch
            }
        }
    }

    private func directorySection(
        title: LocalizedStringKey?,
        category: FeedDirectoryCategory,
        items: [FeedDirectoryItemDTO]
    ) -> some View {
        FeedDirectoryListSection(
            title: title,
            emptyCategoryTitle: category.title,
            items: items,
            isLoading: feedDirectory.isLoadingDirectory,
            rsshubEnabled: feedDirectory.rsshubEnabled,
            isFollowing: { matchingSubscription(for: $0) != nil },
            isResolving: { item in
                let effectiveURL = item.effectiveFeedURL(rsshubEnabled: feedDirectory.rsshubEnabled)
                return resolvingFeedKeys.contains(AuthorIdentityMatcher.normalizedFeedURL(effectiveURL))
            },
            onToggleFollow: { item in
                toggleFollowDirectoryItem(item, existing: matchingSubscription(for: item))
            },
            onTapRow: { pushedDirectoryItem = $0 },
            onShowAllLanguages: { languagePreferences.feedDiscoveryShowAllLanguages = true }
        )
    }

    // MARK: - Tab 2: Newsletters (Optional Gmail Sync + Forward via Email)

    private var newslettersContent: some View {
        List {
            // Section 1: Account-level Gmail OAuth Connection (gated behind remote feature flag)
            if isGmailSyncEnabled {
                Section {
                    HStack(spacing: DesignTokens.Spacing.md) {
                        GmailBrandIcon(size: 40)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Gmail Sync")
                                .font(DesignTokens.Typography.cardTitle)
                                .foregroundStyle(DesignTokens.Colors.textPrimary)

                            Text(gmailStatusDescription)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(gmailHealth == .sessionExpired ? DesignTokens.Colors.warning : DesignTokens.Colors.textSecondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, DesignTokens.Spacing.xs)

                    switch gmailHealth {
                    case .some(.disconnected):
                        Button {
                            connectGmail()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isConnectingGmail {
                                    ProgressView().tint(DesignTokens.Colors.systemBackground)
                                }
                                Text(isConnectingGmail ? "Connecting Gmail…" : "Connect Gmail")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(DesignTokens.Colors.textPrimary, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isConnectingGmail)
                        .accessibilityIdentifier("addSources.newsletters.connectGmailButton")
                        .listRowInsets(EdgeInsets(top: DesignTokens.Spacing.sm, leading: DesignTokens.Spacing.lg, bottom: DesignTokens.Spacing.sm, trailing: DesignTokens.Spacing.lg))

                    case .some(.connected):
                        Button {
                            isPushingGmailManagement = true
                        } label: {
                            HStack {
                                Label("Choose Newsletters & Manage Connection", systemImage: "envelope.badge")
                                    .font(DesignTokens.Typography.subheadlineMedium)
                                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(DesignTokens.Typography.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("addSources.newsletters.manageGmailButton")

                    case .some(.sessionExpired):
                        Button {
                            connectGmail()
                        } label: {
                            HStack(spacing: DesignTokens.Spacing.sm) {
                                if isConnectingGmail {
                                    ProgressView().tint(DesignTokens.Colors.systemBackground)
                                }
                                Text(isConnectingGmail ? "Reconnecting Gmail…" : "Reconnect Gmail")
                                    .font(DesignTokens.Typography.subheadlineSemibold)
                            }
                            .foregroundStyle(DesignTokens.Colors.systemBackground)
                            .frame(maxWidth: .infinity, minHeight: 46)
                            .background(DesignTokens.Colors.textPrimary, in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isConnectingGmail)
                        .accessibilityIdentifier("addSources.newsletters.reconnectGmailButton")

                        Button {
                            isPushingGmailManagement = true
                        } label: {
                            HStack {
                                Label("Manage Gmail Connection", systemImage: "gearshape")
                                    .font(DesignTokens.Typography.subheadline)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(DesignTokens.Typography.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    case nil:
                        EmptyView()
                    }
                } header: {
                    Text("Gmail Connection")
                } footer: {
                    Text("Connect your Gmail account to discover and choose which newsletter senders arrive in your Feeds. You stay in control of every sender.")
                }
            }

            // Section 2: Dedicated Email Forwarding (Authoritative `rp-*` alias only — zero stacked sheet)
            AddSourcesEmailForwardingSection(
                forwardingAddress: resolvedForwardingAddress,
                isSignedIn: isSignedInForForwarding,
                isLoadingAddress: isLoadingForwardingAddress,
                addressStatusMessage: forwardingAliasStatusMessage,
                copiedForwardingAddress: copiedForwardingAddress,
                isCheckingForwarded: isCheckingForwarded,
                forwardingStatusMessage: forwardingStatusMessage,
                forwardingStatusIsNeutral: forwardingStatusIsNeutral,
                isInstructionsExpanded: $isInstructionsExpanded,
                onCopy: copyForwardingAddress,
                onRetryAddress: { forwardingRefreshNonce = UUID() },
                onCheckForwarded: checkForwardedIssues
            )
        }
        .listStyle(.insetGrouped)
        .accessibilityIdentifier("addSources.newslettersContent")
        .proFeatureGate(
            isLocked: !store.hasPlusAccess,
            title: String(localized: "Newsletters require Plus or Pro"),
            subtitle: String(localized: "Forward email newsletters and connect Gmail\nstraight into your Feeds."),
            onUpgrade: {
                store.paywallPreferredTier = .plus
                store.isPresentingProPaywall = true
            }
        )
    }

    private var gmailStatusDescription: String {
        switch gmailHealth {
        case .some(.connected):
            if let email = gmailAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return String(localized: "Connected as \(email)")
            }
            return String(localized: "Connected")
        case .some(.sessionExpired):
            if let email = gmailAccountEmail?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
                return String(localized: "Session expired for \(email) — reconnect to sync")
            }
            return String(localized: "Session expired — reconnect to resume syncing")
        case .some(.disconnected):
            return String(localized: "Not connected · Sync newsletters straight to Feeds")
        case nil:
            return String(localized: "Checking Gmail connection…")
        }
    }

    // MARK: - Canonical Subscription Matching & Actions

    private func matchingSubscription(for item: FeedDirectoryItemDTO) -> FeedSubscriptionItem? {
        store.matchingSubscription(for: item)
    }

    private func toggleFollowDirectoryItem(_ item: FeedDirectoryItemDTO, existing: FeedSubscriptionItem?) {
        if let existing {
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
            }
            showStatusBanner(String(localized: "Unfollowed \(item.title)"))
            return
        }

        let targetURL = item.effectiveFeedURL(rsshubEnabled: feedDirectory.rsshubEnabled)
        let key = AuthorIdentityMatcher.normalizedFeedURL(targetURL)
        guard !key.isEmpty, !resolvingFeedKeys.contains(key) else { return }
        resolvingFeedKeys.insert(key)

        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        let kind = item.resolvedFollowedSourceKind
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: kind == .newsletter ? .newsletter : .rss,
            networkState: networkState
        )

        let subscribed = store.subscribeFeed(
            urlString: targetURL,
            title: item.title,
            sourceKind: kind,
            authorID: kind == .writer ? item.canonicalAuthorID : item.authorID,
            authorAvatarURL: kind == .writer
                ? (item.resolvedIconURL?.absoluteString ?? AuthorAvatarCache.url(
                    authorID: item.canonicalAuthorID,
                    authorName: item.title,
                    domain: item.siteDomain
                )?.absoluteString)
                : nil,
            siteDomainOverride: item.siteDomain,
            fallbackFeedURL: item.fallbackFeedURL,
            telemetryTimer: timer
        )
        resolvingFeedKeys.remove(key)
        if subscribed {
            store.sourceAddCoordinator.notifySourceAdded(title: item.title, kind: kind)
            showStatusBanner(String(localized: "Following \(item.title)"))
        } else {
            alertTitle = String(localized: "Couldn't Follow \(item.title)")
            alertMessage = String(localized: "We couldn't subscribe to \"\(item.title)\". Please verify the feed route and try again.")
            alertAction = .none
        }
    }

    private func followCustomFeedURL(_ urlString: String, host: String) {
        let key = AuthorIdentityMatcher.normalizedFeedURL(urlString)
        guard !key.isEmpty, !resolvingFeedKeys.contains(key) else { return }
        resolvingFeedKeys.insert(key)
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .rss,
            networkState: networkState
        )

        Task { @MainActor in
            defer { resolvingFeedKeys.remove(key) }
            do {
                let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(
                    from: urlString,
                    maxEntries: 12
                )
                let title = parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedTitle = title.flatMap { $0.isEmpty ? nil : $0 }
                    ?? (host.isEmpty ? resolvedURL.host ?? urlString : host)
                let inferredKind = AuthorIdentityMatcher.inferSourceKind(
                    feedURL: resolvedURL.absoluteString,
                    siteDomain: AuthorIdentityMatcher.normalizedDomain(from: resolvedURL.absoluteString),
                    title: resolvedTitle
                )
                if store.subscribeFeed(
                    urlString: resolvedURL.absoluteString,
                    title: resolvedTitle,
                    sourceKind: inferredKind,
                    siteDomainOverride: FeedURLValidator.siteDomain(forFeedURL: resolvedURL.absoluteString),
                    telemetryTimer: timer
                ) {
                    store.sourceAddCoordinator.notifySourceAdded(title: resolvedTitle, kind: inferredKind)
                    showStatusBanner(String(localized: "Subscribed to \(resolvedTitle)"))
                } else {
                    alertTitle = String(localized: "Couldn't Add Feed")
                    alertMessage = String(localized: "We couldn't subscribe to \"\(resolvedTitle)\". Please check the feed URL and try again.")
                    alertAction = .none
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .rss,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = String(localized: "Couldn't Add Feed")
                alertMessage = ReaderPodAppStore.friendlyFeedErrorMessage(for: error)
                alertAction = .none
            }
        }
    }

    @MainActor
    private func refreshGmailConnectionState(for request: UUID) async {
        guard store.hasPlusAccess, !Task.isCancelled, isGmailSyncEnabled, selectedTab == .newsletters, gmailRefreshID == request else { return }
        gmailHealth = nil
        gmailAccountEmail = nil
        let connection = await IntegrationsService.shared.gmailConnectionSnapshot()
        guard store.hasPlusAccess, !Task.isCancelled, isGmailSyncEnabled, selectedTab == .newsletters, gmailRefreshID == request else { return }
        gmailHealth = connection.health
        gmailAccountEmail = connection.email
    }

    @MainActor
    private func refreshForwardingAlias() async {
        guard store.hasPlusAccess, !Task.isCancelled, selectedTab == .newsletters else { return }
        guard isSignedInForForwarding else {
            fetchedForwardingAddress = nil
            forwardingAliasStatusMessage = nil
            isLoadingForwardingAddress = false
            return
        }
        isLoadingForwardingAddress = true
        forwardingAliasStatusMessage = nil
        defer { isLoadingForwardingAddress = false }

        let result = await AddSourcesForwardingAliasClient.fetchActiveAlias()
        guard !Task.isCancelled, selectedTab == .newsletters else { return }

        switch result {
        case .active(let address):
            isForwardingAliasDisabled = false
            fetchedForwardingAddress = address
            forwardingAliasStatusMessage = nil
            if store.newsletterForwardingAddress != address {
                store.newsletterForwardingAddress = address
            }
        case .disabled:
            isForwardingAliasDisabled = true
            fetchedForwardingAddress = nil
            if !store.newsletterForwardingAddress.isEmpty {
                store.newsletterForwardingAddress = ""
            }
            forwardingAliasStatusMessage = String(localized: "Your forwarding address is currently disabled.")
        case .signedOut:
            isForwardingAliasDisabled = false
            fetchedForwardingAddress = nil
            forwardingAliasStatusMessage = nil
        case .failed(let message):
            guard !message.isEmpty else { return }
            if resolvedForwardingAddress == nil {
                forwardingAliasStatusMessage = message
            }
        }
    }

    private func connectGmail() {
        guard store.hasPlusAccess, isGmailSyncEnabled, !isConnectingGmail else { return }
        isConnectingGmail = true
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .newsletter,
            networkState: networkState
        )
        Task { @MainActor in
            defer { isConnectingGmail = false }
            do {
                guard let connectURL = try await IntegrationsService.shared.fetchGmailConnectURL() else {
                    LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                        operationID: timer.operationID,
                        sourceType: .newsletter,
                        errorCategory: .http5xx,
                        durationMS: timer.elapsedMilliseconds(),
                        networkState: networkState
                    )
                    alertTitle = String(localized: "Gmail Sync Unavailable")
                    alertMessage = String(localized: "Gmail OAuth isn't available right now. Use Email Forwarding below to receive your newsletters in Feeds.")
                    alertAction = .none
                    return
                }
                do {
                    let callbackURL = try await oauthCoordinator.startOAuth(url: connectURL)
                    switch GmailOAuthCallbackParser.parse(callbackURL) {
                    case .token(let token):
                        if let payload = GmailOAuthCallbackParser.parseTokenPayload(callbackURL) {
                            IntegrationsService.storeGmailTokens(payload)
                            gmailAccountEmail = payload.accountEmail
                        } else {
                            IntegrationCredentialStore.save(token, for: .gmailAccessToken)
                            IntegrationsService.setGmailSessionExpired(false)
                        }
                        gmailHealth = .connected
                        LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                            operationID: timer.operationID,
                            sourceType: .newsletter,
                            durationMS: timer.elapsedMilliseconds(),
                            itemsAdded: 1,
                            networkState: networkState
                        )
                        isPushingGmailManagement = true
                    case .error, .missingToken:
                        LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                            operationID: timer.operationID,
                            sourceType: .newsletter,
                            errorCategory: .http4xx,
                            durationMS: timer.elapsedMilliseconds(),
                            networkState: networkState
                        )
                        alertTitle = String(localized: "Couldn't Connect Gmail")
                        alertMessage = String(localized: "Google authorization didn't finish. Please try again.")
                        alertAction = .retryConnectGmail
                    }
                } catch let authError as ASWebAuthenticationSessionError where authError.code == .canceledLogin {
                    LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                        operationID: timer.operationID,
                        sourceType: .newsletter,
                        errorCategory: .cancelled,
                        durationMS: timer.elapsedMilliseconds(),
                        networkState: networkState
                    )
                    return
                } catch {
                    openURL(connectURL)
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .newsletter,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = String(localized: "Couldn't Connect Gmail")
                alertMessage = String(localized: "We couldn't reach Gmail right now. Please check your connection and try again.")
                alertAction = .retryConnectGmail
            }
        }
    }

    private func copyForwardingAddress() {
        guard let address = resolvedForwardingAddress else { return }
        #if canImport(UIKit)
        UIPasteboard.general.string = address
        ClipboardLinkPromptModifier.markInternalCopyHandled()
        #endif
        withAnimation(.easeInOut(duration: 0.18)) {
            copiedForwardingAddress = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            withAnimation(.easeInOut(duration: 0.18)) {
                copiedForwardingAddress = false
            }
        }
    }

    private func checkForwardedIssues() {
        guard store.hasPlusAccess, let address = resolvedForwardingAddress, !isCheckingForwarded else { return }
        isCheckingForwarded = true
        forwardingStatusMessage = nil
        let timer = ReliabilityOperationTimer()
        let networkState = ReliabilityNetworkState(isOffline: store.isOfflineMode)
        LiveServicesManager.reliabilityTelemetry.recordSourceAddStarted(
            operationID: timer.operationID,
            sourceType: .newsletter,
            networkState: networkState
        )
        Task { @MainActor in
            defer { isCheckingForwarded = false }
            do {
                let forwarded = try await IntegrationsService.shared.fetchForwardedNewsletters(
                    forwardingAddress: address
                )
                let added = forwarded.isEmpty ? 0 : store.ingestGmailNewsletters(forwarded)
                LiveServicesManager.reliabilityTelemetry.recordSourceAddCompleted(
                    operationID: timer.operationID,
                    sourceType: .newsletter,
                    durationMS: timer.elapsedMilliseconds(),
                    itemsAdded: added,
                    networkState: networkState
                )
                if forwarded.isEmpty {
                    forwardingStatusIsNeutral = true
                    forwardingStatusMessage = String(localized: "No new forwarded issues yet.")
                } else {
                    forwardingStatusIsNeutral = (added == 0)
                    forwardingStatusMessage = added > 0
                        ? String(localized: "Added \(added) new forwarded issues to Feeds.")
                        : String(localized: "All forwarded issues are already in your Feeds.")
                }
            } catch {
                LiveServicesManager.reliabilityTelemetry.recordSourceAddFailed(
                    operationID: timer.operationID,
                    sourceType: .newsletter,
                    errorCategory: ReliabilityErrorCategory.classify(error),
                    durationMS: timer.elapsedMilliseconds(),
                    networkState: networkState
                )
                alertTitle = String(localized: "Couldn't Check Forwarded Issues")
                alertMessage = String(localized: "We couldn't reach your forwarding inbox right now. Please try again.")
                alertAction = .retryForwardingCheck
            }
        }
    }

    private var statusBannerOverlay: some View {
        ZStack(alignment: .bottom) {
            if let message = statusBanner {
                DiscoverDarkToastBar(
                    systemImage: "checkmark.circle.fill",
                    message: message,
                    onDismiss: dismissStatusBanner
                )
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.bottom, DesignTokens.Spacing.lg)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: statusBanner)
    }

    private func dismissStatusBanner() {
        statusBannerTask?.cancel()
        statusBannerTask = nil
        withAnimation(.snappy) { statusBanner = nil }
    }

    private func showStatusBanner(_ message: String) {
        statusBannerTask?.cancel()
        withAnimation(.snappy) { statusBanner = message }
        statusBannerTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { statusBanner = nil }
        }
    }
}



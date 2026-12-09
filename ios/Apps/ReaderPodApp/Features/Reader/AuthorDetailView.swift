import ReaderPodCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Author Detail View (Figma `03C_author_detail`)

public struct AuthorDetailView: View {
    public let authorName: String
    public let sourceDomainHint: String?
    public let sourceArticleURLHint: String?
    public let authorID: String?
    public let authorAvatarURLHint: String?
    @Bindable var store: ReaderPodAppStore

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var notificationsEnabled: Bool = false
    @State private var toastMessage: String? = nil
    @State private var toastSystemImage: String? = "checkmark.circle.fill"
    @State private var toastUndoAction: (() -> Void)? = nil
    @State private var toastDismissTask: Task<Void, Never>? = nil
    @State private var discoveredFeedURL: String? = nil
    @State private var isResolvingFollow: Bool = false
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var activeAlert: AuthorAlert? = nil
    @State private var liveEssays: [DiscoverCardItem] = []

    private enum AuthorAlert: String, Identifiable {
        case notificationsDisabled = "Notifications Disabled"
        case mailUnavailable = "Mail Unavailable"
        var id: String { rawValue }
    }

    @State private var isLoadingFeed: Bool = false
    @State private var isRefreshingInBackground: Bool = false
    @State private var feedErrorMessage: String? = nil
    @State private var resolvedProfile: AuthorEntityProfile? = nil
    @State private var selectedFilter: AuthorWorkFilter = .all
    @State private var isBioExpanded: Bool = false
    @State private var hasMoreArticles: Bool = false
    @State private var nextArticlesCursor: String? = nil
    @State private var isLoadingMoreArticles: Bool = false
    @State private var paginationErrorMessage: String? = nil
    @State private var knownServerArticleCount: Int = 0
    @State private var filterHasMore: [AuthorWorkFilter: Bool] = [:]
    @State private var filterNextCursor: [AuthorWorkFilter: String?] = [:]
    @State private var paginationTask: Task<Void, Never>? = nil

    public init(
        authorName: String,
        sourceDomain: String? = nil,
        sourceArticleURL: String? = nil,
        authorID: String? = nil,
        authorAvatarURL: String? = nil,
        store: ReaderPodAppStore
    ) {
        self.authorName = authorName
        self.sourceDomainHint = sourceDomain
        self.sourceArticleURLHint = sourceArticleURL
        self.authorID = authorID
        self.authorAvatarURLHint = authorAvatarURL
        self.store = store
    }

    private var compatibleResolvedProfile: AuthorEntityProfile? {
        guard let profile = resolvedProfile,
              AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: profile.displayName) else {
            return nil
        }
        return profile
    }

    private var effectiveAuthorID: String? {
        if let raw = compatibleResolvedProfile?.authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        if let raw = authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            return raw
        }
        return nil
    }

    private var displayAuthorName: String {
        if let name = compatibleResolvedProfile?.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return authorName
    }

    private var targetAuthorNames: Set<String> {
        var names: Set<String> = []
        let trimmedRaw = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRaw.isEmpty { names.insert(trimmedRaw) }
        let trimmedDisplay = displayAuthorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty,
           AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: trimmedDisplay) {
            names.insert(trimmedDisplay)
        }
        return names
    }

    private var targetXHandle: String? {
        AuthorDirectory.resolveTargetXHandle(
            authorName: authorName,
            displayAuthorName: displayAuthorName,
            sourceArticleURLHint: sourceArticleURLHint,
            targetAuthorNames: targetAuthorNames,
            store: store
        )
    }

    private var matchingStaticEssays: [DiscoverCardItem] {
        ArticleEditorialMetadata.authorEssays(for: displayAuthorName).filter { card in
            AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetAuthorNames,
                targetDomain: normalizedDomain,
                targetXHandle: targetXHandle,
                isMultiAuthorHost: isMultiAuthorHost,
                itemAuthors: card.authors,
                itemAuthorsDisplay: card.primaryAuthor,
                itemDomain: card.sourceDomain,
                itemCanonicalURL: card.canonicalURL
            )
        }
    }

    private var localAuthorEssays: [DiscoverCardItem] {
        AuthorDirectory.matchingLocalEssays(
            store: store,
            targetAuthorNames: targetAuthorNames,
            normalizedDomain: normalizedDomain,
            targetXHandle: targetXHandle,
            isMultiAuthorHost: isMultiAuthorHost,
            displayAuthorName: displayAuthorName,
            effectiveAuthorID: effectiveAuthorID,
            resolvedAvatarURL: resolvedAvatarURL
        )
    }

    private var combinedEssays: [DiscoverCardItem] {
        AuthorDirectory.deduplicatedEssays([liveEssays, localAuthorEssays, matchingStaticEssays])
    }

    private var primaryDomain: String {
        AuthorDirectory.resolvePrimaryDomain(
            profile: compatibleResolvedProfile,
            sourceDomainHint: sourceDomainHint,
            authorID: authorID,
            authorName: authorName,
            store: store
        )
    }

    private var normalizedDomain: String {
        AuthorDirectory.normalizedDomain(from: primaryDomain)
    }

    private var resolvedAvatarURL: URL? {
        AuthorDirectory.resolvedAvatarURL(
            profile: compatibleResolvedProfile,
            avatarHint: authorAvatarURLHint,
            authorID: effectiveAuthorID,
            displayAuthorName: displayAuthorName,
            normalizedDomain: normalizedDomain,
            sourceDomainHint: sourceDomainHint
        )
    }

    private var resolvedBio: String? {
        guard let raw = compatibleResolvedProfile?.bio?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }

    private var distinctSourceDomains: [String] {
        AuthorDirectory.distinctSourceDomains(primaryDomain: normalizedDomain, profileDomains: compatibleResolvedProfile?.sourceDomains, essays: combinedEssays)
    }

    private var availableContentKinds: Set<String> {
        AuthorDirectory.availableContentKinds(profileKinds: compatibleResolvedProfile?.contentKinds, essays: combinedEssays)
    }

    private var hasPodcastWorks: Bool { availableContentKinds.contains("podcast") }

    private var hasWrittenWorks: Bool {
        availableContentKinds.contains { $0 != "podcast" && $0 != "video" } || combinedEssays.contains { !$0.isPodcast }
    }

    private var shouldShowContentFilter: Bool { hasPodcastWorks && hasWrittenWorks }

    private var displayedEssays: [DiscoverCardItem] {
        switch selectedFilter {
        case .all: return combinedEssays
        case .article: return combinedEssays.filter { !$0.isPodcast }
        case .podcast: return combinedEssays.filter(\.isPodcast)
        }
    }

    private var displayedArticleCount: Int {
        max(compatibleResolvedProfile?.articleCount ?? 0, knownServerArticleCount, combinedEssays.count)
    }

    private var headerSubtitleText: String {
        AuthorDirectory.headerSubtitle(distinctDomains: distinctSourceDomains, displayedCount: displayedArticleCount, hasMore: hasMoreArticles)
    }

    private var activeHasMore: Bool {
        selectedFilter == .all ? hasMoreArticles : (filterHasMore[selectedFilter] ?? hasMoreArticles)
    }

    private var activeNextCursor: String? {
        if selectedFilter == .all { return nextArticlesCursor }
        return filterNextCursor[selectedFilter] ?? String(displayedEssays.count)
    }

    private var notificationDefaultsKey: String {
        let domainKey = AuthorDirectory.normalizedDomain(from: existingSubscription?.siteDomain ?? primaryDomain)
        let key = domainKey.isEmpty ? displayAuthorName.lowercased().replacingOccurrences(of: " ", with: "-") : domainKey
        return "readerpod.notifications.feed.\(key)"
    }

    private var resolvedFeedURL: String? {
        if let discoveredFeedURL, !discoveredFeedURL.isEmpty { return discoveredFeedURL }
        if let profileFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !profileFeed.isEmpty { return profileFeed }
        return nil
    }

    private var isMultiAuthorHost: Bool {
        AuthorDirectory.isMultiAuthorHost(normalizedDomain: normalizedDomain, displayAuthorName: displayAuthorName, profile: compatibleResolvedProfile)
    }

    private var existingSubscription: FeedSubscriptionItem? {
        AuthorDirectory.findExistingSubscription(
            in: store.subscriptions,
            resolvedFeedURL: resolvedFeedURL,
            isMultiAuthorHost: isMultiAuthorHost,
            normalizedDomain: normalizedDomain,
            displayAuthorName: displayAuthorName,
            authorName: authorName
        )
    }

    private var isFollowing: Bool { existingSubscription != nil }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    authorHeaderView
                        .padding(.top, DesignTokens.Spacing.md)

                    splitFollowPillView
                        .padding(.top, DesignTokens.Spacing.xs)
                        .padding(.bottom, shouldShowContentFilter ? DesignTokens.Spacing.xs : 14)

                    if shouldShowContentFilter {
                        contentKindFilterView
                            .padding(.bottom, DesignTokens.Spacing.sm)
                    }

                    essaysSectionView
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                        .padding(.bottom, 40)
                }
            }
            .readerPodSoftScrollEdges()
            .refreshable {
                await loadAuthorProfileAndFeed(forceRefresh: true)
            }

            let toastBottomClearance: CGFloat = store.audioPlayer.hasActiveSession ? 84 : 16
            if let toastMessage {
                DiscoverDarkToastBar(
                    systemImage: toastSystemImage,
                    message: toastMessage,
                    undoTitle: toastUndoAction != nil ? "Undo" : nil,
                    onUndo: toastUndoAction.map { action in
                        {
                            self.toastDismissTask?.cancel()
                            action()
                            withAnimation(.snappy) {
                                self.toastMessage = nil
                                self.toastUndoAction = nil
                            }
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, toastBottomClearance)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle(displayAuthorName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
        .onAppear {
            notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)
        }
        .onDisappear {
            paginationTask?.cancel()
            paginationTask = nil
        }
        .task(id: "\(authorID ?? "")|\(authorName)|\(sourceDomainHint ?? "")") {
            await loadAuthorProfileAndFeed()
        }
        .alert(
            activeAlert?.rawValue ?? "",
            isPresented: Binding(get: { activeAlert != nil }, set: { if !$0 { activeAlert = nil } }),
            presenting: activeAlert
        ) { alert in
            switch alert {
            case .notificationsDisabled:
                #if canImport(UIKit)
                Button("Open Settings") {
                    if let settingsURL = URL(string: UIApplication.openSettingsURLString) { openURL(settingsURL) }
                }
                #endif
            case .mailUnavailable:
                Button("Copy Email") {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = "support@getreaderpod.app"
                    #endif
                    showToast("Copied support@getreaderpod.app")
                }
            }
            Button("OK", role: .cancel) {}
        } message: { alert in
            Text(
                alert == .notificationsDisabled
                    ? "Enable notifications for ReaderPod in Settings to get alerts when \(displayAuthorName) publishes."
                    : "Please email support@getreaderpod.app to report an issue with \(displayAuthorName)."
            )
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: isFollowing ? .destructive : nil) {
                        toggleFollow()
                    } label: {
                        Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "person.badge.minus" : "person.badge.plus")
                    }
                    Button {
                        toggleNotifications()
                    } label: {
                        Label(notificationsEnabled ? "Turn off Notifications" : "Get Notifications", systemImage: notificationsEnabled ? "bell.slash" : "bell")
                    }
                    Divider()
                    Button {
                        reportAuthorIssue()
                    } label: {
                        Label("Report issue", systemImage: "exclamationmark.bubble")
                    }
                } label: {
                    Label("Author options", systemImage: "ellipsis")
                }
                .accessibilityLabel("Author options")
            }
        }
    }

    // MARK: - Subviews

    private var authorHeaderView: some View {
        VStack(spacing: 10) {
            AuthorPortraitAvatarView(
                authorName: displayAuthorName,
                domain: primaryDomain,
                avatarURL: resolvedAvatarURL,
                isPersonalSite: !isMultiAuthorHost,
                size: 82,
                cornerRadius: DesignTokens.Radius.xl
            )

            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(displayAuthorName)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                if !headerSubtitleText.isEmpty {
                    Text(headerSubtitleText)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .accessibilityIdentifier("author.header.subtitle")
                }

                if let bio = resolvedBio {
                    Button {
                        withAnimation(.snappy) {
                            isBioExpanded.toggle()
                        }
                    } label: {
                        Text(bio)
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(isBioExpanded ? nil : 3)
                            .frame(maxWidth: 340)
                            .padding(.top, DesignTokens.Spacing.xs)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("author.header.bio")
                    .accessibilityHint(isBioExpanded ? "Double tap to collapse bio" : "Double tap to expand bio")
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
        }
    }

    private var contentKindFilterView: some View {
        ViewThatFits(in: .horizontal) {
            contentKindFilterRow
            ScrollView(.horizontal, showsIndicators: false) {
                contentKindFilterRow
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var contentKindFilterRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ForEach(AuthorWorkFilter.allCases) { filter in
                let isSelected = selectedFilter == filter
                let foreground = isSelected ? DesignTokens.Colors.systemBackground : DesignTokens.Colors.textPrimary
                let background = isSelected ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.groupedSurface
                Button {
                    selectWorkFilter(filter)
                } label: {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if let icon = filter.systemImage {
                            Image(systemName: icon)
                                .font(DesignTokens.Typography.captionSemibold)
                        }
                        Text(filter.label)
                            .font(DesignTokens.Typography.subheadlineMedium)
                    }
                    .foregroundStyle(foreground)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .frame(minHeight: 44)
                    .background(background, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            isSelected ? Color.clear : DesignTokens.Colors.hairlineBorder(for: colorScheme),
                            lineWidth: DesignTokens.Border.hairline
                        )
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(filter.accessibilityIdentifier)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.xl)
    }

    @ViewBuilder
    private var splitFollowPillView: some View {
        let foreground = isFollowing ? Color.primary : Color(uiColor: .systemBackground)
        let dividerColor = isFollowing
            ? Color.primary.opacity(0.18)
            : Color(uiColor: .systemBackground).opacity(0.26)

        let pillContent = HStack(spacing: 0) {
            Button {
                toggleFollow()
            } label: {
                Group {
                    if isResolvingFollow {
                        ProgressView().controlSize(.small).tint(foreground)
                    } else {
                        Text(isFollowing ? "Following" : "Follow").font(.subheadline.weight(.semibold))
                    }
                }
                .foregroundStyle(foreground)
                .padding(.leading, 20)
                .padding(.trailing, 14)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isResolvingFollow)

            Rectangle()
                .fill(dividerColor)
                .frame(width: 0.75, height: 18)

            Button {
                toggleNotifications()
            } label: {
                Image(systemName: notificationsEnabled ? "bell.fill" : "bell")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(foreground)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(notificationsEnabled ? "Turn off notifications" : "Get notifications")
        }
        .clipShape(Capsule())
        .contentShape(Capsule())

        pillContent
            .background(isFollowing ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
    }

    @ViewBuilder
    private var essaysSectionView: some View {
        if isLoadingFeed && combinedEssays.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading articles…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else if let feedErrorMessage, combinedEssays.isEmpty {
            ContentUnavailableView {
                Label("Couldn't Load Articles", systemImage: "wifi.exclamationmark")
            } description: {
                Text(feedErrorMessage)
            } actions: {
                Button {
                    Task { await loadAuthorProfileAndFeed(forceRefresh: true) }
                } label: {
                    Text("Try Again")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 20)
                        .frame(minHeight: 44)
                        .background(Color.primary, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.vertical, 16)
        } else if combinedEssays.isEmpty {
            ContentUnavailableView(
                "No Articles Yet",
                systemImage: "doc.text",
                description: Text("No articles found yet for \(displayAuthorName).")
            )
            .padding(.vertical, 16)
        } else {
            LazyVStack(alignment: .leading, spacing: 20) {
                if isLoadingFeed || isRefreshingInBackground {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(isRefreshingInBackground ? "Updating articles…" : "Checking for latest articles…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if let feedErrorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                        Text(feedErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            Task {
                                await loadAuthorProfileAndFeed(forceRefresh: true)
                            }
                        } label: {
                            Text("Retry")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                let visibleEssays = displayedEssays
                if visibleEssays.isEmpty {
                    if isLoadingMoreArticles {
                        paginationLoadingFooterView
                    } else {
                        ContentUnavailableView(
                            selectedFilter == .podcast ? "No Podcasts Yet" : "No Articles Yet",
                            systemImage: selectedFilter == .podcast ? "headphones" : "doc.text",
                            description: Text("No matching \(selectedFilter.label.lowercased()) loaded yet for \(displayAuthorName).")
                        )
                        .padding(.vertical, DesignTokens.Spacing.lg)
                    }
                } else {
                    let triggerThreshold = max(0, visibleEssays.count - 5)
                    let paginationTriggerIDs = Set(visibleEssays.dropFirst(triggerThreshold).map(\.id))

                    ForEach(visibleEssays) { essay in
                        essayRowView(for: essay)
                            .onAppear {
                                if paginationTriggerIDs.contains(essay.id) {
                                    triggerLoadMoreIfNeeded()
                                }
                            }
                    }

                    if isLoadingMoreArticles {
                        paginationLoadingFooterView
                    } else if let paginationErrorMessage {
                        paginationRetryFooterView(message: paginationErrorMessage)
                    } else if activeHasMore, effectiveAuthorID != nil {
                        paginationLoadMoreButtonView
                    }
                }
            }
        }
    }

    private func essayRowView(for essay: DiscoverCardItem) -> some View {
        let isSaved = store.isDiscoverCardSaved(essay)
        let rowDomain = AuthorDirectory.normalizedDomain(
            from: essay.sourceDomain.isEmpty ? essay.canonicalURL : essay.sourceDomain
        )
        let rowSource = AuthorDirectory.rowSourceLabel(
            sourceName: essay.sourceName,
            sourceDomain: rowDomain,
            displayAuthorName: displayAuthorName
        )
        let rowArtworkURL = AuthorDirectory.resolveRowArtworkURL(
            for: essay,
            rowDomain: rowDomain,
            displayAuthorName: displayAuthorName,
            normalizedDomain: normalizedDomain,
            targetAuthorNames: targetAuthorNames,
            targetXHandle: targetXHandle,
            isMultiAuthorHost: isMultiAuthorHost,
            effectiveAuthorID: effectiveAuthorID,
            resolvedAvatarURL: resolvedAvatarURL
        )

        return HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Button {
                pushedArticle = store.makePreviewItem(from: essay)
            } label: {
                HStack(alignment: .top, spacing: 14) {
                    SourceFaviconView(
                        domain: rowDomain,
                        fallbackTitle: rowSource,
                        artworkURL: rowArtworkURL,
                        size: 44,
                        cornerRadius: 10
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        Text(essay.title)
                            .font(.headline.weight(.bold))
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        if !essay.summary.isEmpty {
                            Text(essay.summary)
                                .font(.system(.subheadline, design: .serif))
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }

                        HStack(spacing: DesignTokens.Spacing.xs) {
                            if !rowDomain.isEmpty {
                                SourceFaviconView(
                                    domain: rowDomain,
                                    fallbackTitle: rowSource,
                                    artworkURL: nil,
                                    size: 14,
                                    cornerRadius: 3,
                                    preferSiteIconOnly: true
                                )
                            }

                            if essay.isPodcast {
                                HStack(spacing: 3) {
                                    Image(systemName: "headphones")
                                        .font(.caption2.weight(.semibold))
                                    Text("Podcast")
                                        .font(DesignTokens.Typography.captionSemibold)
                                }
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DesignTokens.Colors.groupedSurface, in: Capsule())
                                .overlay(
                                    Capsule().strokeBorder(
                                        DesignTokens.Colors.hairlineBorder(for: colorScheme),
                                        lineWidth: DesignTokens.Border.hairline
                                    )
                                )
                                .fixedSize()
                            }

                            Text(AuthorDirectory.essayMetadataLine(for: essay, sourceLabel: rowSource))
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .lineLimit(1)
                        }
                        .padding(.top, 2)
                    }

                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                let saved = store.toggleDiscoverCardInQueue(essay, suppressBanner: true)
                showToast(saved ? "Saved to your Queue" : "Removed from Queue")
            } label: {
                Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                    .font(DesignTokens.Typography.subheadlineSemibold)
                    .foregroundStyle(isSaved ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSaved ? "Remove \(essay.title) from Queue" : "Save \(essay.title) to Queue")
        }
        .contextMenu {
            Button {
                let saved = store.toggleDiscoverCardInQueue(essay, suppressBanner: true)
                showToast(saved ? "Saved to your Queue" : "Removed from Queue")
            } label: {
                Label(
                    isSaved ? "Remove from Queue" : "Save to Queue",
                    systemImage: isSaved ? "bookmark.slash" : "bookmark"
                )
            }
        }
    }

    private var paginationLoadingFooterView: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ProgressView()
                .controlSize(.small)
            Text("Loading more works…")
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.md)
        .accessibilityIdentifier("author.pagination.loading")
    }

    private func paginationRetryFooterView(message: String) -> some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Text(message)
                .font(DesignTokens.Typography.footnote)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            paginationLoadMoreButtonView
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    private var paginationLoadMoreButtonView: some View {
        HStack {
            Spacer(minLength: 0)
            Button {
                triggerLoadMoreIfNeeded()
            } label: {
                Text("Load more")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .padding(.horizontal, DesignTokens.Spacing.xl)
                    .frame(minHeight: 44)
                    .background(DesignTokens.Colors.groupedSurface, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            DesignTokens.Colors.hairlineBorder(for: colorScheme),
                            lineWidth: DesignTokens.Border.hairline
                        )
                    )
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("author.pagination.loadMore")
            Spacer(minLength: 0)
        }
        .padding(.top, DesignTokens.Spacing.xs)
    }

    // MARK: - Profile & Live RSS Resolution

    private var remoteAuthorHint: String? {
        let trimmed = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed.contains(".") && !trimmed.contains(" ")) ? nil : trimmed
    }

    @MainActor
    private func loadAuthorProfileAndFeed(forceRefresh: Bool = false) async {
        feedErrorMessage = nil
        paginationErrorMessage = nil
        if forceRefresh {
            paginationTask?.cancel()
            paginationTask = nil
            isLoadingMoreArticles = false
            filterHasMore = [:]
            filterNextCursor = [:]
            knownServerArticleCount = 0
        }
        defer {
            isLoadingFeed = false
            isRefreshingInBackground = false
        }

        let hintDomain = sourceDomainHint.map(AuthorDirectory.normalizedDomain(from:)) ?? ""
        var profile = AuthorDirectory.profile(forAuthorID: authorID, authorName: authorName, domain: hintDomain.isEmpty ? nil : hintDomain)
        if let local = profile, AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: local.displayName) {
            resolvedProfile = local
            applyPaginationMetadata(from: local)
            if !local.articles.isEmpty {
                let cachedDomain = AuthorDirectory.normalizedDomain(from: local.domain.isEmpty ? primaryDomain : local.domain)
                liveEssays = AuthorDirectory.makeDiscoverCards(from: local.articles, fallbackAuthor: local.displayName, fallbackDomain: cachedDomain, authorID: local.authorID ?? authorID, avatarURL: local.avatarURL ?? authorAvatarURLHint)
            }
        } else {
            profile = nil
            resolvedProfile = nil
        }

        let hasVisibleArticles = !combinedEssays.isEmpty
        isLoadingFeed = !hasVisibleArticles

        let initialDomain: String = {
            let candidate = AuthorDirectory.normalizedDomain(from: profile?.domain ?? primaryDomain)
            return candidate.isEmpty ? hintDomain : candidate
        }()
        let needsRemoteResolve = forceRefresh
            || profile == nil
            || profile?.avatarURL == nil
            || (profile?.articles.isEmpty ?? true)
            || profile?.staleWhileRevalidate == true
            || profile?.enrichmentStatus == "pending"
            || profile?.enrichmentStatus == "stale_refreshing"

        if needsRemoteResolve && (effectiveAuthorID != nil || !initialDomain.isEmpty) {
            if hasVisibleArticles { isRefreshingInBackground = true }
            if let remote = await AuthorDirectory.resolveRemote(domain: initialDomain, sampleTitle: remoteAuthorHint, authorID: effectiveAuthorID, xHandle: targetXHandle, articleURL: sourceArticleURLHint, refresh: forceRefresh),
               AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: remote.displayName) {
                profile = remote
                resolvedProfile = remote
                applyPaginationMetadata(from: remote)
            }
        }

        notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)

        let targetAuthor = compatibleResolvedProfile?.displayName ?? authorName
        let fallbackDomain = AuthorDirectory.normalizedDomain(from: compatibleResolvedProfile?.domain ?? primaryDomain)

        if let resolvedArticles = compatibleResolvedProfile?.articles, !resolvedArticles.isEmpty {
            liveEssays = AuthorDirectory.makeDiscoverCards(from: resolvedArticles, fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain, authorID: effectiveAuthorID, avatarURL: resolvedAvatarURL?.absoluteString)
            feedErrorMessage = nil
        }

        let isStaleRefreshing = compatibleResolvedProfile?.staleWhileRevalidate == true
            || compatibleResolvedProfile?.enrichmentStatus == "stale_refreshing"

        if !(compatibleResolvedProfile?.articles.isEmpty ?? true) && !isStaleRefreshing {
            feedErrorMessage = nil
            return
        }

        if isStaleRefreshing && !liveEssays.isEmpty {
            isLoadingFeed = false
            isRefreshingInBackground = true
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            if let refreshed = await AuthorDirectory.resolveRemote(domain: initialDomain, sampleTitle: remoteAuthorHint, authorID: effectiveAuthorID, xHandle: targetXHandle, articleURL: sourceArticleURLHint, refresh: false),
               AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: refreshed.displayName) {
                resolvedProfile = refreshed
                applyPaginationMetadata(from: refreshed)
                if !refreshed.articles.isEmpty {
                    let refreshedDomain = AuthorDirectory.normalizedDomain(from: refreshed.domain.isEmpty ? fallbackDomain : refreshed.domain)
                    liveEssays = AuthorDirectory.makeDiscoverCards(from: refreshed.articles, fallbackAuthor: refreshed.displayName, fallbackDomain: refreshedDomain, authorID: refreshed.authorID ?? effectiveAuthorID, avatarURL: refreshed.avatarURL ?? resolvedAvatarURL?.absoluteString)
                }
            }
            return
        }

        // Cold fallback only when Registry had zero articles
        let candidateFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (liveEssays.isEmpty ? resolvedFeedURL : nil)
        guard let rawFeed = candidateFeed, !rawFeed.isEmpty, let feedURL = URL(string: rawFeed) else {
            feedErrorMessage = nil
            return
        }

        let fallbackResult = await AuthorDirectory.fetchColdFallbackEssays(feedURLs: [feedURL], fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain, authorID: effectiveAuthorID, avatarURL: resolvedAvatarURL?.absoluteString)
        if let resolvedFeed = fallbackResult.discoveredFeedURL { discoveredFeedURL = resolvedFeed }
        if !fallbackResult.cards.isEmpty {
            liveEssays = fallbackResult.cards
            feedErrorMessage = nil
            return
        }

        if liveEssays.isEmpty, let lastError = fallbackResult.lastError {
            let httpStatus: Int? = if let rssErr = lastError as? RSSFeedFetcherError, case .httpError(let code) = rssErr { code } else { nil }
            LiveServicesManager.trackAuthorFeedLoadFailed(domain: fallbackDomain, author: displayAuthorName, reason: lastError.localizedDescription, httpStatus: httpStatus)
            feedErrorMessage = combinedEssays.isEmpty ? "Couldn't load articles for \(displayAuthorName). Pull down or tap Try Again." : nil
        }
    }

    // MARK: - Incremental Pagination Helpers

    private func applyPaginationMetadata(from profile: AuthorEntityProfile) {
        let serverHasMore = profile.hasMore ?? false
        let rawCursor = profile.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCursor = (rawCursor?.isEmpty == false) ? rawCursor : nil
        hasMoreArticles = serverHasMore
        nextArticlesCursor = cleanCursor ?? (serverHasMore ? String(profile.articles.count) : nil)
        filterHasMore[.all] = hasMoreArticles
        filterNextCursor[.all] = nextArticlesCursor
        knownServerArticleCount = max(knownServerArticleCount, profile.resolvedArticleCount)
    }

    private func selectWorkFilter(_ filter: AuthorWorkFilter) {
        guard selectedFilter != filter else { return }
        withAnimation(.snappy) {
            selectedFilter = filter
            paginationErrorMessage = nil
        }
        if filter != .all,
           displayedEssays.isEmpty,
           let resolvedAuthorID = effectiveAuthorID,
           !resolvedAuthorID.isEmpty,
           !isLoadingMoreArticles,
           !isLoadingFeed {
            isLoadingMoreArticles = true
            paginationTask?.cancel()
            paginationTask = Task { @MainActor in
                await loadMoreArticlesIfNeeded(authorID: resolvedAuthorID, cursor: "0", filter: filter)
            }
        }
    }

    private func triggerLoadMoreIfNeeded() {
        guard activeHasMore,
              !isLoadingMoreArticles,
              !isLoadingFeed,
              let resolvedAuthorID = effectiveAuthorID,
              !resolvedAuthorID.isEmpty else {
            return
        }
        let filter = selectedFilter
        let requestCursor = activeNextCursor ?? String(displayedEssays.count)
        isLoadingMoreArticles = true
        paginationErrorMessage = nil
        paginationTask?.cancel()
        paginationTask = Task { @MainActor in
            await loadMoreArticlesIfNeeded(authorID: resolvedAuthorID, cursor: requestCursor, filter: filter)
        }
    }

    @MainActor
    private func loadMoreArticlesIfNeeded(
        authorID resolvedAuthorID: String,
        cursor: String,
        filter: AuthorWorkFilter
    ) async {
        defer { isLoadingMoreArticles = false }

        let targetAuthor = compatibleResolvedProfile?.displayName ?? displayAuthorName
        let fallbackDomain = AuthorDirectory.normalizedDomain(from: compatibleResolvedProfile?.domain ?? primaryDomain)

        guard let page = await AuthorDirectory.fetchArticlesPage(
            authorID: resolvedAuthorID,
            cursor: cursor,
            limit: 20,
            kind: filter.rawValue,
            fallbackDomain: fallbackDomain.isEmpty ? nil : fallbackDomain,
            fallbackAuthorName: targetAuthor
        ) else {
            guard !Task.isCancelled else { return }
            paginationErrorMessage = "Couldn't load more works."
            return
        }
        guard !Task.isCancelled else { return }

        knownServerArticleCount = max(knownServerArticleCount, page.articleCount)

        if let updatedProfile = AuthorDirectory.profile(
            forAuthorID: resolvedAuthorID,
            authorName: targetAuthor,
            domain: fallbackDomain.isEmpty ? nil : fallbackDomain
        ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: updatedProfile.displayName) {
            resolvedProfile = updatedProfile
        }

        let appendedCount = AuthorDirectory.appendUniqueResolvedArticles(
            page.articles,
            into: &liveEssays,
            fallbackAuthor: targetAuthor,
            fallbackDomain: fallbackDomain,
            authorID: resolvedAuthorID,
            avatarURL: resolvedAvatarURL?.absoluteString
        )

        let rawNext = page.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextCursorValue = (rawNext?.isEmpty == false) ? rawNext : nil
        let advancedCursor = (nextCursorValue != nil && nextCursorValue != cursor)
        let effectiveHasMore = page.hasMore && (appendedCount > 0 || advancedCursor)

        if filter == .all {
            hasMoreArticles = effectiveHasMore
            nextArticlesCursor = effectiveHasMore ? nextCursorValue : nil
            filterHasMore[.all] = hasMoreArticles
            filterNextCursor[.all] = nextArticlesCursor
        } else {
            filterHasMore[filter] = effectiveHasMore
            filterNextCursor[filter] = effectiveHasMore ? nextCursorValue : nil
            if !page.hasMore && filter == .article && !hasPodcastWorks {
                hasMoreArticles = false
                nextArticlesCursor = nil
            }
        }
        paginationErrorMessage = nil
    }

    // MARK: - Actions

    private func setNotificationsPreference(_ enabled: Bool) {
        notificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: notificationDefaultsKey)
    }

    private func toggleFollow() {
        if let existing = existingSubscription {
            let priorNotifications = notificationsEnabled
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                setNotificationsPreference(false)
            }
            showToast("Unfollowed \(displayAuthorName)", undoAction: {
                store.restoreSubscription(existing)
                setNotificationsPreference(priorNotifications)
            })
        } else {
            Task { @MainActor in
                if await followAuthorWithDiscovery() {
                    showToast("Following \(displayAuthorName)")
                }
            }
        }
    }

    @MainActor
    private func followAuthorWithDiscovery() async -> Bool {
        guard !isResolvingFollow else { return false }
        guard let candidateURL = resolvedFeedURL else {
            showToast("No feed URL available for \(displayAuthorName)", systemImage: "exclamationmark.triangle.fill")
            return false
        }
        isResolvingFollow = true
        defer { isResolvingFollow = false }
        do {
            let (_, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(from: candidateURL, maxEntries: 12)
            discoveredFeedURL = resolvedURL.absoluteString
            if store.subscribeFeed(urlString: resolvedURL.absoluteString, title: displayAuthorName) {
                return true
            }
            showToast("No feed URL available for \(displayAuthorName)", systemImage: "exclamationmark.triangle.fill")
            return false
        } catch {
            showToast(ReaderPodAppStore.friendlyFeedErrorMessage(for: error), systemImage: "exclamationmark.triangle.fill")
            return false
        }
    }

    private func toggleNotifications() {
        if notificationsEnabled {
            setNotificationsPreference(false)
            showToast("Notifications turned off")
            return
        }
        guard isFollowing || resolvedFeedURL != nil else {
            showToast("No feed URL available for \(displayAuthorName)", systemImage: "exclamationmark.triangle.fill")
            return
        }
        Task { @MainActor in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                guard granted else {
                    setNotificationsPreference(false)
                    activeAlert = .notificationsDisabled
                    return
                }
                let didAutoFollow = isFollowing ? false : await followAuthorWithDiscovery()
                guard isFollowing || didAutoFollow else {
                    setNotificationsPreference(false)
                    return
                }
                setNotificationsPreference(true)
                showToast(didAutoFollow ? "Following & notifications turned on" : "Notifications turned on")
            } catch {
                setNotificationsPreference(false)
                activeAlert = .notificationsDisabled
            }
        }
    }

    private func reportAuthorIssue() {
        guard let mailURL = AuthorDirectory.reportIssueMailURL(authorName: displayAuthorName, domain: normalizedDomain) else {
            activeAlert = .mailUnavailable
            return
        }
        openURL(mailURL) { if !$0 { activeAlert = .mailUnavailable } }
    }

    private func showToast(
        _ message: String,
        systemImage: String? = "checkmark.circle.fill",
        undoAction: (() -> Void)? = nil
    ) {
        toastDismissTask?.cancel()
        withAnimation(.snappy) {
            toastMessage = message
            toastSystemImage = systemImage
            toastUndoAction = undoAction
        }
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(undoAction != nil ? 3500 : 2500))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) {
                toastMessage = nil
                toastUndoAction = nil
            }
        }
    }
}

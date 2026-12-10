import ReaderPodCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Author Detail View (Figma `03C_author_detail`)

public struct AuthorDetailView: View {
    private enum AuthorAlert: String, Identifiable {
        case notificationsDisabled = "Notifications Disabled"
        case mailUnavailable = "Mail Unavailable"
        var id: String { rawValue }
    }

    public let authorName: String
    public let sourceDomainHint: String?
    public let sourceArticleURLHint: String?
    public let authorID: String?
    public let authorAvatarURLHint: String?
    public let feedURLHint: String?
    public let onAvatarResolved: ((URL) -> Void)?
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
    @State private var paginationRetryTask: Task<Void, Never>? = nil
    @State private var paginationRetryAt: Date? = nil

    // Precomputed display state — ZERO heavy scans, lock reads, or date formatting inside `body`/`ForEach`.
    @State private var displayEssays: [AuthorEssayRowModel] = []
    @State private var visibleEssays: [AuthorEssayRowModel] = []
    @State private var paginationTriggerIDs: Set<String> = []
    @State private var cachedPrimaryDomain: String
    @State private var cachedNormalizedDomain: String
    @State private var cachedDistinctSourceDomains: [String]
    @State private var cachedHasPodcastWorks: Bool = false
    @State private var cachedHasWrittenWorks: Bool = false
    @State private var cachedTargetXHandle: String?
    @State private var cachedAvatarURL: URL?
    @State private var cachedBioText: String? = nil
    @State private var cachedIsMultiAuthorHost: Bool
    @State private var savedCanonicalKeys: Set<String> = []
    @State private var savedArticleIDs: Set<String> = []
    @State private var hasPreparedInitialState: Bool = false
    @State private var lastNotifiedAvatarURL: URL? = nil

    public init(
        authorName: String,
        sourceDomain: String? = nil,
        sourceArticleURL: String? = nil,
        authorID: String? = nil,
        authorAvatarURL: String? = nil,
        feedURLHint: String? = nil,
        store: ReaderPodAppStore,
        onAvatarResolved: ((URL) -> Void)? = nil
    ) {
        self.authorName = authorName
        self.sourceDomainHint = sourceDomain
        self.sourceArticleURLHint = sourceArticleURL
        self.authorID = authorID
        self.authorAvatarURLHint = authorAvatarURL
        self.feedURLHint = feedURLHint
        self.store = store
        self.onAvatarResolved = onAvatarResolved

        let initialDomain: String = {
            if let hint = sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hint.isEmpty, !AuthorDirectory.isSharedHostingDomain(hint) { return hint }
            let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
            return (trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ")) ? trimmedAuthor : ""
        }()
        let initialNormDomain = AuthorDirectory.normalizedDomain(from: initialDomain)
        let initialAvatar = authorAvatarURL.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap(AuthorDirectory.validHTTPURL)
        let initialXHandle = sourceArticleURL.flatMap(AuthorIdentityMatcher.extractXHandle(from:))
            ?? AuthorIdentityMatcher.extractInlineXHandle(from: authorName)
        let initialMultiAuthor = AuthorIdentityMatcher.isSharedHostingDomain(initialNormDomain)
            || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: authorName, domain: initialNormDomain)

        self._cachedPrimaryDomain = State(initialValue: initialDomain)
        self._cachedNormalizedDomain = State(initialValue: initialNormDomain)
        self._cachedDistinctSourceDomains = State(initialValue: initialNormDomain.isEmpty ? [] : [initialNormDomain])
        self._cachedAvatarURL = State(initialValue: initialAvatar)
        self._cachedTargetXHandle = State(initialValue: initialXHandle)
        self._cachedIsMultiAuthorHost = State(initialValue: initialMultiAuthor)
    }

    private var compatibleResolvedProfile: AuthorEntityProfile? {
        guard let profile = resolvedProfile,
              AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: profile.displayName) else { return nil }
        return profile
    }

    private var effectiveAuthorID: String? {
        if let raw = compatibleResolvedProfile?.authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty { return raw }
        if let raw = authorID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty { return raw }
        return nil
    }

    private var displayAuthorName: String {
        if let name = compatibleResolvedProfile?.displayName.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        return authorName
    }

    private var shouldShowContentFilter: Bool { cachedHasPodcastWorks && cachedHasWrittenWorks }

    private var displayedArticleCount: Int {
        max(compatibleResolvedProfile?.articleCount ?? 0, knownServerArticleCount, displayEssays.count)
    }

    private var headerSubtitleText: String {
        AuthorDirectory.headerSubtitle(distinctDomains: cachedDistinctSourceDomains, displayedCount: displayedArticleCount, hasMore: hasMoreArticles)
    }

    private var activeHasMore: Bool {
        selectedFilter == .all ? hasMoreArticles : (filterHasMore[selectedFilter] ?? hasMoreArticles)
    }

    private var activeNextCursor: String? {
        selectedFilter == .all ? nextArticlesCursor : (filterNextCursor[selectedFilter] ?? String(visibleEssays.count))
    }

    private var notificationDefaultsKey: String {
        let domainKey = AuthorDirectory.normalizedDomain(from: existingSubscription?.siteDomain ?? cachedPrimaryDomain)
        let key = domainKey.isEmpty ? displayAuthorName.lowercased().replacingOccurrences(of: " ", with: "-") : domainKey
        return "readerpod.notifications.feed.\(key)"
    }

    private var resolvedFeedURL: String? {
        if let discoveredFeedURL, !discoveredFeedURL.isEmpty { return discoveredFeedURL }
        if let profileFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !profileFeed.isEmpty {
            return profileFeed
        }
        if let hintFeed = feedURLHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hintFeed.isEmpty {
            return hintFeed
        }
        // Fail-closed: NEVER fabricate a guessed `https://<domain>/feed` URL on the client.
        return nil
    }

    private var existingSubscription: FeedSubscriptionItem? {
        AuthorDirectory.findExistingSubscription(
            in: store.subscriptions, resolvedFeedURL: resolvedFeedURL, isMultiAuthorHost: cachedIsMultiAuthorHost,
            normalizedDomain: cachedNormalizedDomain, displayAuthorName: displayAuthorName, authorName: authorName,
            authorID: effectiveAuthorID
        )
    }

    private var isFollowing: Bool { existingSubscription != nil }

    private func isEssaySaved(_ row: AuthorEssayRowModel) -> Bool {
        if !row.canonicalURLKey.isEmpty && savedCanonicalKeys.contains(row.canonicalURLKey) { return true }
        return !row.essay.articleID.isEmpty && savedArticleIDs.contains(row.essay.articleID)
    }

    // MARK: - Precomputed Derived State Builder (Off-Body)

    private func computeTargetAuthorNames(displayName: String) -> Set<String> {
        var names: Set<String> = []
        let trimmedRaw = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRaw.isEmpty { names.insert(trimmedRaw) }
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty, AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: trimmedDisplay) {
            names.insert(trimmedDisplay)
        }
        return names
    }

    private static func matchesCard(
        _ card: DiscoverCardItem, authorNames: Set<String>, normDomain: String, xHandle: String?,
        multiAuthor: Bool, targetAuthorID: String?, knownDomains: Set<String>
    ) -> Bool {
        AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: authorNames, targetDomain: normDomain, targetXHandle: xHandle,
            isMultiAuthorHost: multiAuthor, itemAuthors: card.authors, itemAuthorsDisplay: card.primaryAuthor,
            itemDomain: card.sourceDomain, itemCanonicalURL: card.canonicalURL,
            targetAuthorID: targetAuthorID, itemAuthorID: card.primaryAuthorID,
            knownTargetDomains: knownDomains, requireDomainScopeWhenIDMissing: !knownDomains.isEmpty
        )
    }

    private func refreshSavedStates() {
        var canonicalKeys: Set<String> = []
        var articleIDs: Set<String> = []
        for item in store.items where item.state == .queue {
            let key = ReaderPodAppStore.normalizedCanonicalURLKey(item.canonicalURL)
            if !key.isEmpty { canonicalKeys.insert(key) }
            if !item.articleID.isEmpty { articleIDs.insert(item.articleID) }
        }
        if savedCanonicalKeys != canonicalKeys { savedCanonicalKeys = canonicalKeys }
        if savedArticleIDs != articleIDs { savedArticleIDs = articleIDs }
    }

    private func updateVisibleEssays() {
        let filtered: [AuthorEssayRowModel] = switch selectedFilter {
        case .all: displayEssays
        case .article: displayEssays.filter { !$0.essay.isPodcast }
        case .podcast: displayEssays.filter { $0.essay.isPodcast }
        }
        visibleEssays = filtered
        paginationTriggerIDs = Set(filtered.dropFirst(max(0, filtered.count - 5)).map(\.id))
    }

    private func rebuildDerivedState() {
        let profile = compatibleResolvedProfile
        let displayName = displayAuthorName
        let effectiveID = effectiveAuthorID
        let authorNames = computeTargetAuthorNames(displayName: displayName)
        let domain = AuthorDirectory.resolvePrimaryDomain(
            profile: profile, sourceDomainHint: sourceDomainHint, authorID: authorID, authorName: authorName, store: store
        )
        let normDomain = AuthorDirectory.normalizedDomain(from: domain)
        let xHandle = AuthorDirectory.resolveTargetXHandle(
            authorName: authorName, displayAuthorName: displayName, sourceArticleURLHint: sourceArticleURLHint,
            targetAuthorNames: authorNames, store: store
        )
        let multiAuthor = AuthorDirectory.isMultiAuthorHost(normalizedDomain: normDomain, displayAuthorName: displayName, profile: profile)
        let avatarURL = AuthorDirectory.resolvedAvatarURL(
            profile: profile, avatarHint: authorAvatarURLHint, authorID: effectiveID,
            displayAuthorName: displayName, normalizedDomain: normDomain, sourceDomainHint: sourceDomainHint
        )

        let normalizedBio: String? = {
            guard let raw = profile?.bio?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            let collapsed = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            return collapsed.isEmpty ? nil : collapsed
        }()

        let verifiedDomains = Set(AuthorDirectory.distinctSourceDomains(primaryDomain: normDomain, profileDomains: profile?.resolvedSourceDomains, essays: liveEssays))
        let libraryMatches: [DiscoverCardItem] = store.items.compactMap { item in
            let effectiveDomain = item.effectivePublisherDomain
            let byline = item.effectiveBylineDisplay
            guard AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: authorNames, targetDomain: normDomain, targetXHandle: xHandle,
                isMultiAuthorHost: multiAuthor, itemAuthors: item.authors, itemAuthorsDisplay: byline,
                itemDomain: effectiveDomain, itemCanonicalURL: item.canonicalURL,
                targetAuthorID: effectiveID, itemAuthorID: item.authorID,
                knownTargetDomains: verifiedDomains, requireDomainScopeWhenIDMissing: !verifiedDomains.isEmpty
            ) else { return nil }
            let itemContentKind: String = switch item.sourceType {
            case .podcast: "podcast"
            case .xArticle: "x_article"
            case .youtube: "video"
            default: "article"
            }
            return DiscoverCardItem(
                id: "local-\(item.id)", articleID: item.articleID, canonicalURL: item.canonicalURL,
                sourceName: byline.isEmpty ? displayName : byline,
                sourceDomain: effectiveDomain, authors: item.authors.isEmpty ? [displayName] : item.authors,
                primaryAuthorID: item.authorID ?? effectiveID, authorAvatarURL: item.authorAvatarURL ?? avatarURL?.absoluteString,
                title: item.title, summary: item.summary, detectedLanguage: "en",
                translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: max(1, item.estimatedMinutes),
                coverImageURL: ArticleEditorialMetadata.heroImageURL(for: item)?.absoluteString,
                editorialTone: .slate, topics: item.tags, reasonKind: .favoriteAuthor,
                reasonLabel: "From \(displayName)", publishedAt: item.publishedAt ?? item.savedAt, blocks: item.blocks,
                contentKind: itemContentKind, audioURL: item.sourceType == .podcast ? item.canonicalURL : nil
            )
        }

        let discoverPool = store.liveDiscoverSections.flatMap(\.items) + store.discoverCatalog.flatMap(\.items)
        let discoverMatches = discoverPool.filter { Self.matchesCard($0, authorNames: authorNames, normDomain: normDomain, xHandle: xHandle, multiAuthor: multiAuthor, targetAuthorID: effectiveID, knownDomains: verifiedDomains) }
        let staticMatches = ArticleEditorialMetadata.authorEssays(for: displayName).filter { Self.matchesCard($0, authorNames: authorNames, normDomain: normDomain, xHandle: xHandle, multiAuthor: multiAuthor, targetAuthorID: effectiveID, knownDomains: verifiedDomains) }

        var urlToIndex: [String: Int] = [:]
        var titleToIndex: [String: Int] = [:]
        var merged: [DiscoverCardItem] = []

        for essay in liveEssays + libraryMatches + discoverMatches + staticMatches {
            let urlKey = ReaderPodAppStore.normalizedCanonicalURLKey(essay.canonicalURL)
            let titleKey = essay.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let duplicateIndex = (!urlKey.isEmpty ? urlToIndex[urlKey] : nil) ?? (!titleKey.isEmpty ? titleToIndex[titleKey] : nil)

            if let existingIndex = duplicateIndex {
                merged[existingIndex] = Self.mergeDuplicateEssay(existing: merged[existingIndex], incoming: essay)
                if !urlKey.isEmpty && urlToIndex[urlKey] == nil { urlToIndex[urlKey] = existingIndex }
                if !titleKey.isEmpty && titleToIndex[titleKey] == nil { titleToIndex[titleKey] = existingIndex }
                continue
            }

            let newIndex = merged.count
            if !urlKey.isEmpty { urlToIndex[urlKey] = newIndex }
            if !titleKey.isEmpty { titleToIndex[titleKey] = newIndex }
            merged.append(essay)
        }

        let rows: [AuthorEssayRowModel] = merged.map { essay in
            let rowDomain = AuthorDirectory.normalizedDomain(from: essay.sourceDomain.isEmpty ? essay.canonicalURL : essay.sourceDomain)
            let rowSource = AuthorDirectory.rowSourceLabel(sourceName: essay.sourceName, sourceDomain: rowDomain, displayAuthorName: displayName)
            let rowArtworkURL: URL? = {
                if let cover = essay.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let coverURL = AuthorDirectory.validHTTPURL(cover) { return coverURL }
                // For podcasts or multi-author publications without a cover thumbnail, show the publication mark (Figma 03C).
                if essay.isPodcast
                    || multiAuthor
                    || AuthorIdentityMatcher.isSharedHostingDomain(rowDomain)
                    || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayName, domain: rowDomain) { return nil }
                if let cachedRowAvatar = AuthorAvatarCache.url(
                    authorID: essay.primaryAuthorID ?? effectiveID, itemID: essay.articleID,
                    authorName: essay.primaryAuthor, domain: rowDomain
                ) { return cachedRowAvatar }
                return Self.matchesCard(essay, authorNames: authorNames, normDomain: normDomain, xHandle: xHandle, multiAuthor: multiAuthor, targetAuthorID: effectiveID, knownDomains: verifiedDomains) ? avatarURL : nil
            }()

            return AuthorEssayRowModel(
                essay: essay, rowDomain: rowDomain, rowSource: rowSource, artworkURL: rowArtworkURL,
                metadataLine: AuthorDirectory.essayMetadataLine(for: essay, sourceLabel: rowSource),
                canonicalURLKey: ReaderPodAppStore.normalizedCanonicalURLKey(essay.canonicalURL)
            )
        }

        let distinctDomains = AuthorDirectory.distinctSourceDomains(primaryDomain: normDomain, profileDomains: profile?.sourceDomains, essays: merged)
        let contentKinds = AuthorDirectory.availableContentKinds(profileKinds: profile?.contentKinds, essays: merged)

        cachedPrimaryDomain = domain
        cachedNormalizedDomain = normDomain
        cachedDistinctSourceDomains = distinctDomains
        cachedHasPodcastWorks = contentKinds.contains("podcast")
        cachedHasWrittenWorks = contentKinds.contains { $0 != "podcast" && $0 != "video" } || merged.contains { !$0.isPodcast }
        cachedTargetXHandle = xHandle
        cachedIsMultiAuthorHost = multiAuthor
        cachedAvatarURL = avatarURL
        cachedBioText = normalizedBio
        displayEssays = rows
        updateVisibleEssays()
        refreshSavedStates()
        hasPreparedInitialState = true
    }

    private func persistAndNotifyResolvedAvatar(for profile: AuthorEntityProfile) {
        guard let rawAvatar = profile.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let avatarURL = AuthorDirectory.validHTTPURL(rawAvatar) else { return }
        let resolvedID = profile.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? profile.authorID
            : (authorID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? authorID : nil)
        let profileDomain = AuthorDirectory.normalizedDomain(from: profile.domain)
        let hintDomain = sourceDomainHint.map(AuthorDirectory.normalizedDomain(from:)) ?? ""
        let primaryStoreDomain = profileDomain.isEmpty ? (hintDomain.isEmpty ? nil : hintDomain) : profileDomain

        AuthorAvatarCache.store(url: avatarURL, authorID: resolvedID, itemID: "", authorName: profile.displayName, domain: primaryStoreDomain)
        if !hintDomain.isEmpty && (hintDomain != profileDomain || authorName.caseInsensitiveCompare(profile.displayName) != .orderedSame) {
            AuthorAvatarCache.store(url: avatarURL, authorID: resolvedID, itemID: "", authorName: authorName, domain: hintDomain)
        }
        cachedAvatarURL = avatarURL
        if lastNotifiedAvatarURL != avatarURL {
            lastNotifiedAvatarURL = avatarURL
            onAvatarResolved?(avatarURL)
        }
    }

    private static func mergeDuplicateEssay(existing: DiscoverCardItem, incoming: DiscoverCardItem) -> DiscoverCardItem {
        let existingCover = existing.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incomingCover = incoming.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bestCover: String? = AuthorDirectory.validHTTPURL(existingCover) != nil ? existingCover
            : (AuthorDirectory.validHTTPURL(incomingCover) != nil ? incomingCover : (existing.coverImageURL ?? incoming.coverImageURL))
        let bestPublishedAt = existing.publishedAt != .distantPast ? existing.publishedAt : incoming.publishedAt
        let bestSummary = existing.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? incoming.summary : existing.summary
        let bestBlocks = existing.blocks.isEmpty ? incoming.blocks : existing.blocks
        let bestReadingMinutes = (existing.blocks.isEmpty && !incoming.blocks.isEmpty) ? incoming.readingTimeMinutes : existing.readingTimeMinutes
        let bestSourceName = existing.sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? incoming.sourceName : existing.sourceName
        let bestAudioURL = (existing.audioURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? existing.audioURL : incoming.audioURL
        let bestContentKind: String? = (existing.isPodcast || incoming.isPodcast) ? "podcast"
            : ((existing.contentKind?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? existing.contentKind : incoming.contentKind)

        return DiscoverCardItem(
            id: existing.id, articleID: existing.articleID.isEmpty ? incoming.articleID : existing.articleID,
            canonicalURL: existing.canonicalURL.isEmpty ? incoming.canonicalURL : existing.canonicalURL,
            sourceName: bestSourceName, sourceDomain: existing.sourceDomain.isEmpty ? incoming.sourceDomain : existing.sourceDomain,
            authors: existing.authors.isEmpty ? incoming.authors : existing.authors,
            primaryAuthorID: existing.primaryAuthorID ?? incoming.primaryAuthorID, authorAvatarURL: existing.authorAvatarURL ?? incoming.authorAvatarURL,
            title: existing.title.isEmpty ? incoming.title : existing.title, summary: bestSummary, detectedLanguage: existing.detectedLanguage,
            translatedTitle: existing.translatedTitle ?? incoming.translatedTitle, translatedSummary: existing.translatedSummary ?? incoming.translatedSummary,
            readingTimeMinutes: bestReadingMinutes, coverImageURL: bestCover,
            coverImageWidth: existing.coverImageWidth ?? incoming.coverImageWidth,
            coverImageHeight: existing.coverImageHeight ?? incoming.coverImageHeight,
            coverImageAspectRatio: existing.coverImageAspectRatio ?? incoming.coverImageAspectRatio,
            editorialTone: existing.editorialTone, topics: existing.topics.isEmpty ? incoming.topics : existing.topics,
            reasonKind: existing.reasonKind, reasonLabel: existing.reasonLabel, publishedAt: bestPublishedAt, blocks: bestBlocks,
            contentKind: bestContentKind, audioURL: bestAudioURL,
            publisherSiteName: existing.publisherSiteName ?? incoming.publisherSiteName,
            publisherBrandColor: existing.publisherBrandColor ?? incoming.publisherBrandColor,
            publisherLogoURL: existing.publisherLogoURL ?? incoming.publisherLogoURL,
            publisherLogoSVGURL: existing.publisherLogoSVGURL ?? incoming.publisherLogoSVGURL,
            publisherIconURL: existing.publisherIconURL ?? incoming.publisherIconURL
        )
    }

    private func resetPaginationState(resetFilter: Bool = false) {
        paginationTask?.cancel()
        paginationTask = nil
        paginationRetryTask?.cancel()
        paginationRetryTask = nil
        paginationRetryAt = nil
        isLoadingMoreArticles = false
        if resetFilter {
            isBioExpanded = false
            selectedFilter = .all
            hasMoreArticles = false
            nextArticlesCursor = nil
        }
        filterHasMore = [:]
        filterNextCursor = [:]
        knownServerArticleCount = 0
    }

    private func applyResolvedProfile(_ profile: AuthorEntityProfile) {
        resolvedProfile = profile
        applyPaginationMetadata(from: profile)
        persistAndNotifyResolvedAvatar(for: profile)
    }

    private func hairlineCapsuleOverlay(clear: Bool = false) -> some View {
        Capsule().strokeBorder(
            clear ? Color.clear : DesignTokens.Colors.hairlineBorder(for: colorScheme),
            lineWidth: DesignTokens.Border.hairline
        )
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    authorHeaderView.padding(.top, DesignTokens.Spacing.md)
                    splitFollowPillView
                        .padding(.top, DesignTokens.Spacing.xs)
                        .padding(.bottom, shouldShowContentFilter ? DesignTokens.Spacing.xs : 14)
                    if shouldShowContentFilter {
                        contentKindFilterView.padding(.bottom, DesignTokens.Spacing.sm)
                    }
                    essaysSectionView
                        .padding(.horizontal, DesignTokens.Spacing.xl)
                        .padding(.bottom, 40)
                }
            }
            .readerPodSoftScrollEdges()
            .refreshable { await loadAuthorProfileAndFeed(forceRefresh: true) }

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
                            withAnimation(.snappy) { self.toastMessage = nil; self.toastUndoAction = nil }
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
        .navigationDestination(item: $pushedArticle) { ArticleReaderView(item: $0, store: store) }
        .onAppear {
            syncNotificationPreference()
            if hasPreparedInitialState { refreshSavedStates() }
        }
        .onDisappear {
            paginationTask?.cancel()
            paginationTask = nil
            paginationRetryTask?.cancel()
            paginationRetryTask = nil
        }
        .onChange(of: store.items.count) { _, _ in if hasPreparedInitialState { rebuildDerivedState() } }
        .onChange(of: pushedArticle == nil) { _, isDismissed in if isDismissed && hasPreparedInitialState { refreshSavedStates() } }
        .task(id: "\(authorID ?? "")|\(authorName)|\(sourceDomainHint ?? "")") {
            resetPaginationState(resetFilter: true)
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
            Text(alert == .notificationsDisabled
                ? "Enable notifications for ReaderPod in Settings to get alerts when \(displayAuthorName) publishes."
                : "Please email support@getreaderpod.app to report an issue with \(displayAuthorName).")
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: isFollowing ? .destructive : nil) { toggleFollow() } label: {
                        Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "person.badge.minus" : "person.badge.plus")
                    }
                    Button { toggleNotifications() } label: {
                        Label(notificationsEnabled ? "Turn off Notifications" : "Get Notifications",
                              systemImage: notificationsEnabled ? "bell.slash" : "bell")
                    }
                    Divider()
                    Button { reportAuthorIssue() } label: {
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
        let isOrg = compatibleResolvedProfile?.isPersonalSite == false
            && AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: cachedPrimaryDomain)
        return VStack(spacing: DesignTokens.Spacing.md) {
            AuthorPortraitAvatarView(
                authorName: displayAuthorName, domain: cachedPrimaryDomain, avatarURL: cachedAvatarURL,
                authorID: effectiveAuthorID, isPersonalSite: !cachedIsMultiAuthorHost, isOrganization: isOrg,
                size: 82, cornerRadius: DesignTokens.Radius.xl
            )

            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(displayAuthorName)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                if !headerSubtitleText.isEmpty {
                    Text(headerSubtitleText)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textPrimary.opacity(0.74))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .accessibilityLabel(headerSubtitleText.contains(" ") ? headerSubtitleText : "Published on \(headerSubtitleText.replacingOccurrences(of: ".", with: " dot "))")
                        .accessibilityIdentifier("author.header.subtitle")
                }

                if let bio = cachedBioText {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) { isBioExpanded.toggle() }
                    } label: {
                        Text(bio)
                            .font(DesignTokens.Typography.subheadline)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .multilineTextAlignment(.center)
                            .lineSpacing(2)
                            .lineLimit(isBioExpanded ? nil : 3)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 460)
                            .padding(.top, DesignTokens.Spacing.xs)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("author.header.bio")
                    .accessibilityLabel(bio)
                    .accessibilityHint(isBioExpanded ? "Double tap to collapse bio" : "Double tap to expand bio")
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
        }
    }

    private var contentKindFilterView: some View {
        ViewThatFits(in: .horizontal) {
            contentKindFilterRow
            ScrollView(.horizontal, showsIndicators: false) { contentKindFilterRow }
                .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var contentKindFilterRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ForEach(AuthorWorkFilter.allCases) { filter in
                let isSelected = selectedFilter == filter
                let foreground = isSelected ? DesignTokens.Colors.systemBackground : DesignTokens.Colors.textPrimary
                let background = isSelected ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.groupedSurface
                Button { selectWorkFilter(filter) } label: {
                    HStack(spacing: DesignTokens.Spacing.xs) {
                        if let icon = filter.systemImage {
                            Image(systemName: icon).font(DesignTokens.Typography.captionSemibold)
                        }
                        Text(filter.label).font(DesignTokens.Typography.subheadlineMedium)
                    }
                    .foregroundStyle(foreground)
                    .padding(.horizontal, DesignTokens.Spacing.lg)
                    .frame(minHeight: 44)
                    .background(background, in: Capsule())
                    .overlay(hairlineCapsuleOverlay(clear: isSelected))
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
        let dividerColor = isFollowing ? Color.primary.opacity(0.18) : Color(uiColor: .systemBackground).opacity(0.26)

        HStack(spacing: 0) {
            Button { toggleFollow() } label: {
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

            Rectangle().fill(dividerColor).frame(width: 0.75, height: 18)

            Button { toggleNotifications() } label: {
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
        .background(isFollowing ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
    }

    @ViewBuilder
    private var essaysSectionView: some View {
        if (isLoadingFeed || !hasPreparedInitialState) && displayEssays.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading articles…").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else if let feedErrorMessage, displayEssays.isEmpty {
            ContentUnavailableView {
                Label("Couldn't Load Articles", systemImage: "wifi.exclamationmark")
            } description: {
                Text(feedErrorMessage)
            } actions: {
                Button { Task { await loadAuthorProfileAndFeed(forceRefresh: true) } } label: {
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
        } else if displayEssays.isEmpty {
            ContentUnavailableView(
                "No Articles Yet", systemImage: "doc.text",
                description: Text("No articles found yet for \(displayAuthorName).")
            )
            .padding(.vertical, 16)
        } else {
            LazyVStack(alignment: .leading, spacing: 20) {
                if isLoadingFeed || isRefreshingInBackground {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(isRefreshingInBackground ? "Updating articles…" : "Checking for latest articles…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if let feedErrorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
                        Text(feedErrorMessage).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                        Button { Task { await loadAuthorProfileAndFeed(forceRefresh: true) } } label: {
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
                    ForEach(visibleEssays) { row in
                        essayRowView(for: row)
                            .onAppear {
                                if paginationTriggerIDs.contains(row.id) { triggerLoadMoreIfNeeded() }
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

    private func essayRowView(for row: AuthorEssayRowModel) -> some View {
        let essay = row.essay
        let isSaved = isEssaySaved(row)

        return HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
            Button { pushedArticle = store.makePreviewItem(from: essay) } label: {
                HStack(alignment: .top, spacing: 14) {
                    SourceFaviconView(
                        domain: row.rowDomain, fallbackTitle: row.rowSource, artworkURL: row.artworkURL,
                        size: 44, cornerRadius: 10, preferSiteIconOnly: true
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
                            if !row.rowDomain.isEmpty {
                                SourceFaviconView(
                                    domain: row.rowDomain, fallbackTitle: row.rowSource, artworkURL: nil,
                                    size: 14, cornerRadius: 3, preferSiteIconOnly: true
                                )
                            }

                            if essay.isPodcast {
                                HStack(spacing: 3) {
                                    Image(systemName: "headphones").font(.caption2.weight(.semibold))
                                    Text("Podcast").font(DesignTokens.Typography.captionSemibold)
                                }
                                .foregroundStyle(DesignTokens.Colors.textPrimary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(DesignTokens.Colors.groupedSurface, in: Capsule())
                                .overlay(hairlineCapsuleOverlay())
                                .fixedSize()
                            }

                            Text(row.metadataLine)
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

            Button { toggleSaved(essay) } label: {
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
            Button { toggleSaved(essay) } label: {
                Label(isSaved ? "Remove from Queue" : "Save to Queue", systemImage: isSaved ? "bookmark.slash" : "bookmark")
            }
        }
    }

    private var paginationLoadingFooterView: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            ProgressView().controlSize(.small)
            Text("Loading more works…").font(DesignTokens.Typography.footnote).foregroundStyle(DesignTokens.Colors.textSecondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.md)
        .accessibilityIdentifier("author.pagination.loading")
    }

    private func paginationRetryFooterView(message: String) -> some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            Text(message).font(DesignTokens.Typography.footnote).foregroundStyle(DesignTokens.Colors.textSecondary)
            paginationLoadMoreButtonView
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    private var paginationLoadMoreButtonView: some View {
        HStack {
            Spacer(minLength: 0)
            Button { triggerLoadMoreIfNeeded() } label: {
                Text("Load more")
                    .font(DesignTokens.Typography.subheadlineMedium)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .padding(.horizontal, DesignTokens.Spacing.xl)
                    .frame(minHeight: 44)
                    .background(DesignTokens.Colors.groupedSurface, in: Capsule())
                    .overlay(hairlineCapsuleOverlay())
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

    private func isIncompletePartialProfile(_ profile: AuthorEntityProfile?) -> Bool {
        guard let profile, profile.enrichmentStatus == "partial" || profile.enrichmentStatus == "completed", profile.hasMore != true, profile.bibliographyExhausted != true else { return false }
        return profile.writtenWorkCount < 20 || profile.avatarURL == nil
    }

    @MainActor
    private func loadAuthorProfileAndFeed(forceRefresh: Bool = false) async {
        feedErrorMessage = nil
        paginationErrorMessage = nil
        if forceRefresh { resetPaginationState() }
        defer { isLoadingFeed = false; isRefreshingInBackground = false }

        let hintDomain = sourceDomainHint.map(AuthorDirectory.normalizedDomain(from:)) ?? ""
        var profile = AuthorDirectory.profile(forAuthorID: authorID, authorName: authorName, domain: hintDomain.isEmpty ? nil : hintDomain)
        if let local = profile, AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: local.displayName) {
            applyResolvedProfile(local)
            if !local.articles.isEmpty {
                let cachedDomain = AuthorDirectory.normalizedDomain(from: local.domain.isEmpty ? cachedPrimaryDomain : local.domain)
                liveEssays = AuthorDirectory.makeDiscoverCards(from: local.articles, fallbackAuthor: local.displayName, fallbackDomain: cachedDomain, authorID: local.authorID ?? authorID, avatarURL: local.avatarURL ?? authorAvatarURLHint)
            }
        } else {
            profile = nil; resolvedProfile = nil
        }

        rebuildDerivedState()
        let hasVisibleArticles = !displayEssays.isEmpty
        isLoadingFeed = !hasVisibleArticles

        let initialDomain: String = {
            let candidate = AuthorDirectory.normalizedDomain(from: profile?.domain ?? cachedPrimaryDomain)
            return candidate.isEmpty ? hintDomain : candidate
        }()
        let needsRemoteResolve = forceRefresh || profile == nil || profile?.avatarURL == nil
            || (profile?.bio == nil && profile?.enrichmentStatus != "completed")
            || (profile?.articles.isEmpty ?? true) || profile?.staleWhileRevalidate == true
            || profile?.enrichmentStatus == "pending" || profile?.enrichmentStatus == "stale_refreshing"
            || isIncompletePartialProfile(profile)

        let lookupID = effectiveAuthorID
        if needsRemoteResolve && (lookupID != nil || !initialDomain.isEmpty) {
            if hasVisibleArticles { isRefreshingInBackground = true }
            if let remote = await AuthorDirectory.resolveRemote(
                domain: initialDomain, sampleTitle: remoteAuthorHint, authorID: lookupID,
                xHandle: cachedTargetXHandle, articleURL: sourceArticleURLHint, refresh: forceRefresh
            ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: remote.displayName) {
                profile = remote
                applyResolvedProfile(remote)
            }
        }

        syncNotificationPreference()
        let targetAuthor = compatibleResolvedProfile?.displayName ?? authorName
        let fallbackDomain = AuthorDirectory.normalizedDomain(from: compatibleResolvedProfile?.domain ?? cachedPrimaryDomain)

        if let resolvedArticles = compatibleResolvedProfile?.articles, !resolvedArticles.isEmpty {
            liveEssays = AuthorDirectory.makeDiscoverCards(from: resolvedArticles, fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain, authorID: effectiveAuthorID, avatarURL: cachedAvatarURL?.absoluteString)
            feedErrorMessage = nil
        }
        rebuildDerivedState()

        let isStaleRefreshing = compatibleResolvedProfile?.staleWhileRevalidate == true || compatibleResolvedProfile?.enrichmentStatus == "stale_refreshing"
        let isPendingEnrichment = compatibleResolvedProfile?.enrichmentStatus == "pending"
        let isIncompletePartial = isIncompletePartialProfile(compatibleResolvedProfile)

        if !(compatibleResolvedProfile?.articles.isEmpty ?? true) && !isStaleRefreshing && !isPendingEnrichment && !isIncompletePartial {
            feedErrorMessage = nil; return
        }

        if (isStaleRefreshing || isPendingEnrichment || isIncompletePartial) && (!liveEssays.isEmpty || resolvedFeedURL == nil) {
            isLoadingFeed = false; isRefreshingInBackground = true
            let retryDelaysMs = isIncompletePartial && !isStaleRefreshing && !isPendingEnrichment ? [2500, 5000, 10000] : [2500]
            for delayMs in retryDelaysMs {
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled else { return }
                if let refreshed = await AuthorDirectory.resolveRemote(
                    domain: initialDomain, sampleTitle: remoteAuthorHint, authorID: effectiveAuthorID,
                    xHandle: cachedTargetXHandle, articleURL: sourceArticleURLHint, refresh: false
                ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: refreshed.displayName) {
                    applyResolvedProfile(refreshed)
                    if !refreshed.articles.isEmpty {
                        let refreshedDomain = AuthorDirectory.normalizedDomain(from: refreshed.domain.isEmpty ? fallbackDomain : refreshed.domain)
                        liveEssays = AuthorDirectory.makeDiscoverCards(from: refreshed.articles, fallbackAuthor: refreshed.displayName, fallbackDomain: refreshedDomain, authorID: refreshed.authorID ?? effectiveAuthorID, avatarURL: refreshed.avatarURL ?? cachedAvatarURL?.absoluteString)
                    }
                    rebuildDerivedState()
                }
                let stillRevalidating = compatibleResolvedProfile?.staleWhileRevalidate == true || compatibleResolvedProfile?.enrichmentStatus == "stale_refreshing" || compatibleResolvedProfile?.enrichmentStatus == "pending" || isIncompletePartialProfile(compatibleResolvedProfile)
                if !stillRevalidating { break }
            }
            return
        }

        // Cold fallback only when Registry had zero articles
        let candidateFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (liveEssays.isEmpty ? resolvedFeedURL : nil)
        guard let rawFeed = candidateFeed, !rawFeed.isEmpty, let feedURL = URL(string: rawFeed) else {
            feedErrorMessage = nil; return
        }

        let fallbackResult = await AuthorDirectory.fetchColdFallbackEssays(
            feedURLs: [feedURL], fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain,
            authorID: effectiveAuthorID, avatarURL: cachedAvatarURL?.absoluteString
        )
        if let resolvedFeed = fallbackResult.discoveredFeedURL { discoveredFeedURL = resolvedFeed }
        if !fallbackResult.cards.isEmpty {
            liveEssays = fallbackResult.cards; feedErrorMessage = nil; rebuildDerivedState(); return
        }

        if liveEssays.isEmpty, let lastError = fallbackResult.lastError {
            let httpStatus: Int? = if let rssErr = lastError as? RSSFeedFetcherError, case .httpError(let code) = rssErr { code } else { nil }
            LiveServicesManager.trackAuthorFeedLoadFailed(
                domain: fallbackDomain,
                author: displayAuthorName,
                reason: ReliabilityErrorCategory.classify(lastError).rawValue,
                httpStatus: httpStatus
            )
            feedErrorMessage = displayEssays.isEmpty ? "Couldn't load articles for \(displayAuthorName). Pull down or tap Try Again." : nil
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
            updateVisibleEssays()
        }
        if filter != .all, visibleEssays.isEmpty, let resolvedAuthorID = effectiveAuthorID,
           !resolvedAuthorID.isEmpty, !isLoadingMoreArticles, !isLoadingFeed {
            isLoadingMoreArticles = true
            paginationTask?.cancel()
            paginationTask = Task { @MainActor in
                await loadMoreArticlesIfNeeded(authorID: resolvedAuthorID, cursor: "0", filter: filter)
            }
        }
    }

    private func triggerLoadMoreIfNeeded() {
        guard activeHasMore, !isLoadingMoreArticles, !isLoadingFeed,
              let resolvedAuthorID = effectiveAuthorID, !resolvedAuthorID.isEmpty else { return }
        if let paginationRetryAt, paginationRetryAt > Date() {
            schedulePaginationRetry()
            return
        }
        let filter = selectedFilter
        let requestCursor = activeNextCursor ?? String(visibleEssays.count)
        isLoadingMoreArticles = true
        paginationErrorMessage = nil
        paginationTask?.cancel()
        paginationTask = Task { @MainActor in
            await loadMoreArticlesIfNeeded(authorID: resolvedAuthorID, cursor: requestCursor, filter: filter)
        }
    }

    private func schedulePaginationRetry() {
        guard paginationRetryTask == nil, let paginationRetryAt else { return }
        let retryDelay = max(0, paginationRetryAt.timeIntervalSinceNow)
        paginationRetryTask = Task { @MainActor in
            if retryDelay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            self.paginationRetryTask = nil
            self.paginationRetryAt = nil
            triggerLoadMoreIfNeeded()
        }
    }

    @MainActor
    private func loadMoreArticlesIfNeeded(authorID resolvedAuthorID: String, cursor: String, filter: AuthorWorkFilter) async {
        defer { isLoadingMoreArticles = false }

        let targetAuthor = compatibleResolvedProfile?.displayName ?? displayAuthorName
        let fallbackDomain = AuthorDirectory.normalizedDomain(from: compatibleResolvedProfile?.domain ?? cachedPrimaryDomain)

        guard let page = await AuthorDirectory.fetchArticlesPage(
            authorID: resolvedAuthorID, cursor: cursor, limit: 20, kind: filter.rawValue,
            fallbackDomain: fallbackDomain.isEmpty ? nil : fallbackDomain, fallbackAuthorName: targetAuthor
        ) else {
            guard !Task.isCancelled else { return }
            paginationErrorMessage = "Couldn't load more works."
            return
        }
        guard !Task.isCancelled else { return }

        knownServerArticleCount = max(knownServerArticleCount, page.articleCount)

        if let updatedProfile = AuthorDirectory.profile(
            forAuthorID: resolvedAuthorID, authorName: targetAuthor, domain: fallbackDomain.isEmpty ? nil : fallbackDomain
        ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: updatedProfile.displayName) {
            resolvedProfile = updatedProfile
            persistAndNotifyResolvedAvatar(for: updatedProfile)
        }

        let appendedCount = AuthorDirectory.appendUniqueResolvedArticles(
            page.articles, into: &liveEssays, fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain,
            authorID: resolvedAuthorID, avatarURL: cachedAvatarURL?.absoluteString
        )

        rebuildDerivedState()

        let rawNext = page.nextCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextCursorValue = (rawNext?.isEmpty == false) ? rawNext : nil
        let advancedCursor = (nextCursorValue != nil && nextCursorValue != cursor)
        let retryableContinuation = page.continuationIncomplete == true
        let effectiveHasMore = page.hasMore && (appendedCount > 0 || advancedCursor || retryableContinuation)
        if retryableContinuation && appendedCount == 0 && page.articles.isEmpty {
            paginationRetryAt = Date().addingTimeInterval(TimeInterval(max(page.retryAfterSeconds ?? 60, 1)))
            schedulePaginationRetry()
        } else {
            paginationRetryAt = nil
        }

        if filter == .all {
            hasMoreArticles = effectiveHasMore
            nextArticlesCursor = effectiveHasMore ? nextCursorValue : nil
            filterHasMore[.all] = hasMoreArticles
            filterNextCursor[.all] = nextArticlesCursor
        } else {
            filterHasMore[filter] = effectiveHasMore
            filterNextCursor[filter] = effectiveHasMore ? nextCursorValue : nil
            if !page.hasMore && filter == .article && !cachedHasPodcastWorks { hasMoreArticles = false; nextArticlesCursor = nil }
        }
        paginationErrorMessage = nil
    }

    // MARK: - Actions

    private func toggleSaved(_ essay: DiscoverCardItem) {
        let saved = store.toggleDiscoverCardInQueue(essay, suppressBanner: true)
        refreshSavedStates()
        showToast(saved ? "Saved to your Queue" : "Removed from Queue")
    }

    private func syncNotificationPreference() {
        notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)
    }

    private func setNotificationsEnabled(_ enabled: Bool) {
        notificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: notificationDefaultsKey)
    }

    private func toggleFollow() {
        if let existing = existingSubscription {
            let priorNotifications = notificationsEnabled
            withAnimation(.snappy) { store.unsubscribeFeed(existing.id, clearUnreadInbox: false); setNotificationsEnabled(false) }
            showToast("Unfollowed \(displayAuthorName)", undoAction: { store.restoreSubscription(existing); setNotificationsEnabled(priorNotifications) })
        } else {
            Task { @MainActor in if await followAuthorWithDiscovery() { showToast("Following \(displayAuthorName)") } }
        }
    }

    private func showNoFeedToast() {
        showToast("No feed URL available for \(displayAuthorName)", systemImage: "exclamationmark.triangle.fill")
    }

    @MainActor
    private func followAuthorWithDiscovery() async -> Bool {
        guard !isResolvingFollow else { return false }
        guard let candidateURL = resolvedFeedURL else { showNoFeedToast(); return false }
        isResolvingFollow = true
        defer { isResolvingFollow = false }
        do {
            let (_, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(from: candidateURL, maxEntries: 12)
            discoveredFeedURL = resolvedURL.absoluteString
            if store.subscribeFeed(
                urlString: resolvedURL.absoluteString,
                title: displayAuthorName,
                sourceKind: .writer,
                authorID: effectiveAuthorID,
                authorAvatarURL: cachedAvatarURL?.absoluteString
            ) { return true }
            showNoFeedToast()
            return false
        } catch {
            showToast(ReaderPodAppStore.friendlyFeedErrorMessage(for: error), systemImage: "exclamationmark.triangle.fill")
            return false
        }
    }

    private func toggleNotifications() {
        if notificationsEnabled { setNotificationsEnabled(false); showToast("Notifications turned off"); return }
        guard isFollowing || resolvedFeedURL != nil else { showNoFeedToast(); return }
        Task { @MainActor in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                guard granted else { setNotificationsEnabled(false); activeAlert = .notificationsDisabled; return }
                let didAutoFollow = isFollowing ? false : await followAuthorWithDiscovery()
                guard isFollowing || didAutoFollow else { setNotificationsEnabled(false); return }
                setNotificationsEnabled(true)
                showToast(didAutoFollow ? "Following & notifications turned on" : "Notifications turned on")
            } catch {
                setNotificationsEnabled(false)
                activeAlert = .notificationsDisabled
            }
        }
    }

    private func reportAuthorIssue() {
        guard let mailURL = AuthorDirectory.reportIssueMailURL(authorName: displayAuthorName, domain: cachedNormalizedDomain) else {
            activeAlert = .mailUnavailable; return
        }
        openURL(mailURL) { if !$0 { activeAlert = .mailUnavailable } }
    }

    private func showToast(_ message: String, systemImage: String? = "checkmark.circle.fill", undoAction: (() -> Void)? = nil) {
        toastDismissTask?.cancel()
        withAnimation(.snappy) { toastMessage = message; toastSystemImage = systemImage; toastUndoAction = undoAction }
        toastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(undoAction != nil ? 3500 : 2500))
            guard !Task.isCancelled else { return }
            withAnimation(.snappy) { toastMessage = nil; toastUndoAction = nil }
        }
    }
}

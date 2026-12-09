import os
import ReaderPodCore
import SwiftUI
import UserNotifications
#if canImport(UIKit)
import SafariServices
import UIKit
#endif

// MARK: - Author Detail View (Figma `03C_author_detail`)

public struct AuthorDetailView: View {
    private static let logger = Logger(subsystem: "app.readerpod.ios", category: "AuthorDetailView")

    private struct AuthorEssayRowModel: Identifiable, Equatable {
        let essay: DiscoverCardItem
        let artworkURL: URL?
        let metadataLine: String
        let canonicalURLKey: String
        var id: String { essay.id }
    }

    public let authorName: String
    public let sourceDomainHint: String?
    public let sourceArticleURLHint: String?
    public let authorID: String?
    public let authorAvatarURLHint: String?
    public let onAvatarResolved: ((URL) -> Void)?
    @Bindable var store: ReaderPodAppStore

    @Environment(\.dismiss) private var dismiss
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

    // Precomputed display state — ZERO heavy scans, lock reads, or date formatting inside `body`/`ForEach`.
    @State private var displayEssays: [AuthorEssayRowModel] = []
    @State private var cachedPrimaryDomain: String
    @State private var cachedNormalizedDomain: String
    @State private var cachedTargetXHandle: String?
    @State private var cachedAvatarURL: URL?
    @State private var cachedBioText: String? = nil
    @State private var cachedIsMultiAuthorHost: Bool
    @State private var savedCanonicalKeys: Set<String> = []
    @State private var savedArticleIDs: Set<String> = []
    @State private var hasPreparedInitialState: Bool = false
    @State private var isBioExpanded: Bool = false
    @State private var lastNotifiedAvatarURL: URL? = nil

    public init(
        authorName: String,
        sourceDomain: String? = nil,
        sourceArticleURL: String? = nil,
        authorID: String? = nil,
        authorAvatarURL: String? = nil,
        store: ReaderPodAppStore,
        onAvatarResolved: ((URL) -> Void)? = nil
    ) {
        self.authorName = authorName
        self.sourceDomainHint = sourceDomain
        self.sourceArticleURLHint = sourceArticleURL
        self.authorID = authorID
        self.authorAvatarURLHint = authorAvatarURL
        self.store = store
        self.onAvatarResolved = onAvatarResolved

        let initialDomain: String = {
            if let hint = sourceDomain?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hint.isEmpty,
               !AuthorDirectory.isSharedHostingDomain(hint) {
                return hint
            }
            let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ") {
                return trimmedAuthor
            }
            return ""
        }()
        let initialNormDomain = Self.cleanDomain(initialDomain)
        let initialAvatar = authorAvatarURL
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(Self.validHTTPURL)
        let initialXHandle = sourceArticleURL.flatMap(AuthorIdentityMatcher.extractXHandle(from:))
            ?? AuthorIdentityMatcher.extractInlineXHandle(from: authorName)
        let initialMultiAuthor = AuthorIdentityMatcher.isSharedHostingDomain(initialNormDomain)
            || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: authorName, domain: initialNormDomain)

        self._cachedPrimaryDomain = State(initialValue: initialDomain)
        self._cachedNormalizedDomain = State(initialValue: initialNormDomain)
        self._cachedAvatarURL = State(initialValue: initialAvatar)
        self._cachedTargetXHandle = State(initialValue: initialXHandle)
        self._cachedIsMultiAuthorHost = State(initialValue: initialMultiAuthor)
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

    private var displayedArticleCount: Int {
        max(compatibleResolvedProfile?.articleCount ?? 0, displayEssays.count)
    }

    private static func validHTTPURL(_ raw: String) -> URL? {
        guard !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return nil
        }
        return url
    }

    private var notificationDefaultsKey: String {
        let domainKey = AuthorDirectory.normalizedDomain(from: existingSubscription?.siteDomain ?? cachedPrimaryDomain)
        let key = domainKey.isEmpty
            ? displayAuthorName.lowercased().replacingOccurrences(of: " ", with: "-")
            : domainKey
        return "readerpod.notifications.feed.\(key)"
    }

    private static func normalizeFeedURL(_ raw: String) -> String {
        var normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized
    }

    private static func isMultiAuthorFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.lowercased()
        return lower.contains("/author/") || lower.contains("/authors/") || lower.contains("/profile/") || lower.contains("/column/")
    }

    private var resolvedFeedURL: String? {
        if let discoveredFeedURL, !discoveredFeedURL.isEmpty { return discoveredFeedURL }
        if let profileFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !profileFeed.isEmpty {
            return profileFeed
        }
        // Fail-closed: NEVER fabricate a guessed `https://<domain>/feed` URL on the client.
        // Verified personal/author feeds come exclusively from Edge `/v1/authors/resolve` or RSS discovery.
        return nil
    }

    private var existingSubscription: FeedSubscriptionItem? {
        if let feedURL = resolvedFeedURL {
            let normalizedTargetFeed = Self.normalizeFeedURL(feedURL)
            if !normalizedTargetFeed.isEmpty,
               let byFeed = store.subscriptions.first(where: { Self.normalizeFeedURL($0.feedURL) == normalizedTargetFeed }) {
                return byFeed
            }
        }

        return store.subscriptions.first { sub in
            if !cachedIsMultiAuthorHost,
               !cachedNormalizedDomain.isEmpty,
               !Self.isMultiAuthorFeedURL(sub.feedURL),
               Self.cleanDomain(sub.siteDomain) == cachedNormalizedDomain {
                return true
            }
            return sub.title.caseInsensitiveCompare(displayAuthorName) == .orderedSame
                || sub.title.caseInsensitiveCompare(authorName) == .orderedSame
        }
    }

    private var isFollowing: Bool {
        existingSubscription != nil
    }

    private func isEssaySaved(_ row: AuthorEssayRowModel) -> Bool {
        if !row.canonicalURLKey.isEmpty && savedCanonicalKeys.contains(row.canonicalURLKey) {
            return true
        }
        return !row.essay.articleID.isEmpty && savedArticleIDs.contains(row.essay.articleID)
    }

    // MARK: - Precomputed Derived State Builder (Off-Body)

    private func computeTargetAuthorNames(displayName: String) -> Set<String> {
        var names: Set<String> = []
        let trimmedRaw = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRaw.isEmpty { names.insert(trimmedRaw) }
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDisplay.isEmpty,
           AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: trimmedDisplay) {
            names.insert(trimmedDisplay)
        }
        return names
    }

    private func computePrimaryDomain(profile: AuthorEntityProfile?) -> String {
        if let profileDomain = profile?.domain, !profileDomain.isEmpty {
            return profileDomain
        }
        if let hint = sourceDomainHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hint.isEmpty,
           !AuthorDirectory.isSharedHostingDomain(hint) {
            return hint
        }
        if let localProfile = AuthorDirectory.profile(forAuthorID: authorID, authorName: authorName, domain: sourceDomainHint),
           !localProfile.domain.isEmpty {
            return localProfile.domain
        }
        if let libraryDomain = store.items.first(where: {
            $0.authorsDisplay.caseInsensitiveCompare(authorName) == .orderedSame
                || $0.authors.contains(where: { $0.caseInsensitiveCompare(authorName) == .orderedSame })
        })?.sourceDomain, !libraryDomain.isEmpty {
            return libraryDomain
        }
        let curated = ArticleEditorialMetadata.authorEssays(for: authorName)
        if let essayDomain = curated.first(where: { card in
            card.authors.contains(where: { $0.localizedCaseInsensitiveContains(authorName) })
        })?.sourceDomain, !essayDomain.isEmpty {
            return essayDomain
        }
        let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ") {
            return trimmedAuthor
        }
        if let subDomain = store.subscriptions.first(where: {
            $0.title.caseInsensitiveCompare(authorName) == .orderedSame
        })?.siteDomain, !subDomain.isEmpty {
            return subDomain
        }
        return ""
    }

    private func computeTargetXHandle(displayName: String, authorNames: Set<String>) -> String? {
        if let hintURL = sourceArticleURLHint, let handle = AuthorIdentityMatcher.extractXHandle(from: hintURL) { return handle }
        if let inline = AuthorIdentityMatcher.extractInlineXHandle(from: authorName)
            ?? AuthorIdentityMatcher.extractInlineXHandle(from: displayName) { return inline }
        for item in store.items {
            guard AuthorIdentityMatcher.isXHost(item.sourceDomain) || AuthorIdentityMatcher.isXHost(item.canonicalURL),
                  let handle = AuthorIdentityMatcher.extractXHandle(from: item.canonicalURL) else { continue }
            if AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: authorNames, targetDomain: "x.com", targetXHandle: nil, isMultiAuthorHost: true,
                itemAuthors: item.authors, itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain, itemCanonicalURL: item.canonicalURL
            ) { return handle }
        }
        return nil
    }

    private func computeIsMultiAuthorHost(normDomain: String, profile: AuthorEntityProfile?, displayName: String) -> Bool {
        if AuthorIdentityMatcher.isSharedHostingDomain(normDomain) { return true }
        if let profile {
            if !profile.isPersonalSite { return true }
            if let feed = profile.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !feed.isEmpty, Self.isMultiAuthorFeedURL(feed) { return true }
            return false
        }
        return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayName, domain: normDomain)
    }

    private static func matchesCard(
        _ card: DiscoverCardItem, authorNames: Set<String>, normDomain: String, xHandle: String?, multiAuthor: Bool
    ) -> Bool {
        AuthorIdentityMatcher.matchesArticle(
            targetAuthorNames: authorNames, targetDomain: normDomain, targetXHandle: xHandle,
            isMultiAuthorHost: multiAuthor, itemAuthors: card.authors, itemAuthorsDisplay: card.primaryAuthor,
            itemDomain: card.sourceDomain, itemCanonicalURL: card.canonicalURL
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

    private func rebuildDerivedState() {
        let profile = compatibleResolvedProfile
        let displayName = displayAuthorName
        let effectiveID = effectiveAuthorID
        let authorNames = computeTargetAuthorNames(displayName: displayName)
        let domain = computePrimaryDomain(profile: profile)
        let normDomain = Self.cleanDomain(domain)
        let xHandle = computeTargetXHandle(displayName: displayName, authorNames: authorNames)
        let multiAuthor = computeIsMultiAuthorHost(normDomain: normDomain, profile: profile, displayName: displayName)

        let avatarURL: URL? = {
            if let raw = profile?.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines), let url = Self.validHTTPURL(raw) { return url }
            if let hint = authorAvatarURLHint?.trimmingCharacters(in: .whitespacesAndNewlines), let url = Self.validHTTPURL(hint) { return url }
            return AuthorAvatarCache.url(authorID: effectiveID, itemID: "", authorName: displayName, domain: normDomain.isEmpty ? sourceDomainHint : normDomain)
        }()

        let normalizedBio: String? = {
            guard let raw = profile?.bio?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            let collapsed = raw.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            return collapsed.isEmpty ? nil : collapsed
        }()

        let libraryMatches: [DiscoverCardItem] = store.items.compactMap { item in
            guard AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: authorNames, targetDomain: normDomain, targetXHandle: xHandle,
                isMultiAuthorHost: multiAuthor, itemAuthors: item.authors, itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain, itemCanonicalURL: item.canonicalURL
            ) else { return nil }
            return DiscoverCardItem(
                id: "local-\(item.id)", articleID: item.articleID, canonicalURL: item.canonicalURL,
                sourceName: item.authorsDisplay.isEmpty ? displayName : item.authorsDisplay,
                sourceDomain: item.sourceDomain, authors: item.authors.isEmpty ? [displayName] : item.authors,
                primaryAuthorID: item.authorID ?? effectiveID, authorAvatarURL: item.authorAvatarURL ?? avatarURL?.absoluteString,
                title: item.title, summary: item.summary, detectedLanguage: "en",
                translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: max(1, item.estimatedMinutes),
                coverImageURL: ArticleEditorialMetadata.heroImageURL(for: item)?.absoluteString,
                editorialTone: .slate, topics: item.tags, reasonKind: .favoriteAuthor,
                reasonLabel: "From \(displayName)", publishedAt: item.publishedAt ?? item.savedAt, blocks: item.blocks
            )
        }

        let discoverPool = store.liveDiscoverSections.flatMap(\.items) + store.discoverCatalog.flatMap(\.items)
        let discoverMatches = discoverPool.filter { Self.matchesCard($0, authorNames: authorNames, normDomain: normDomain, xHandle: xHandle, multiAuthor: multiAuthor) }
        let staticMatches = ArticleEditorialMetadata.authorEssays(for: displayName).filter { Self.matchesCard($0, authorNames: authorNames, normDomain: normDomain, xHandle: xHandle, multiAuthor: multiAuthor) }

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
            let rowArtworkURL: URL? = {
                if let cover = essay.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                   let coverURL = Self.validHTTPURL(cover) {
                    return coverURL
                }
                // For multi-author publications without a cover thumbnail, show the publication mark (Figma 03C).
                if multiAuthor
                    || AuthorIdentityMatcher.isSharedHostingDomain(essay.sourceDomain)
                    || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayName, domain: essay.sourceDomain) {
                    return nil
                }
                if let cachedRowAvatar = AuthorAvatarCache.url(
                    authorID: essay.primaryAuthorID ?? effectiveID, itemID: essay.articleID,
                    authorName: essay.primaryAuthor, domain: essay.sourceDomain
                ) { return cachedRowAvatar }
                return Self.matchesCard(essay, authorNames: authorNames, normDomain: normDomain, xHandle: xHandle, multiAuthor: multiAuthor) ? avatarURL : nil
            }()

            return AuthorEssayRowModel(
                essay: essay, artworkURL: rowArtworkURL,
                metadataLine: Self.essayMetadataLine(for: essay, normalizedDomain: normDomain),
                canonicalURLKey: ReaderPodAppStore.normalizedCanonicalURLKey(essay.canonicalURL)
            )
        }

        cachedPrimaryDomain = domain
        cachedNormalizedDomain = normDomain
        cachedTargetXHandle = xHandle
        cachedIsMultiAuthorHost = multiAuthor
        cachedAvatarURL = avatarURL
        cachedBioText = normalizedBio
        displayEssays = rows
        refreshSavedStates()
        hasPreparedInitialState = true
    }

    private func persistAndNotifyResolvedAvatar(for profile: AuthorEntityProfile) {
        guard let rawAvatar = profile.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let avatarURL = Self.validHTTPURL(rawAvatar) else { return }
        let resolvedID = profile.authorID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? profile.authorID
            : (authorID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? authorID : nil)
        let profileDomain = Self.cleanDomain(profile.domain)
        let hintDomain = sourceDomainHint.map(Self.cleanDomain) ?? ""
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
        let bestCover: String? = validHTTPURL(existingCover) != nil
            ? existingCover
            : (validHTTPURL(incomingCover) != nil ? incomingCover : (existing.coverImageURL ?? incoming.coverImageURL))
        let bestPublishedAt = existing.publishedAt != .distantPast ? existing.publishedAt : incoming.publishedAt
        let bestSummary = existing.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? incoming.summary : existing.summary
        let bestBlocks = existing.blocks.isEmpty ? incoming.blocks : existing.blocks
        let bestReadingMinutes = (existing.blocks.isEmpty && !incoming.blocks.isEmpty) ? incoming.readingTimeMinutes : existing.readingTimeMinutes
        let bestSourceName = existing.sourceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? incoming.sourceName : existing.sourceName

        return DiscoverCardItem(
            id: existing.id, articleID: existing.articleID.isEmpty ? incoming.articleID : existing.articleID,
            canonicalURL: existing.canonicalURL.isEmpty ? incoming.canonicalURL : existing.canonicalURL,
            sourceName: bestSourceName, sourceDomain: existing.sourceDomain.isEmpty ? incoming.sourceDomain : existing.sourceDomain,
            authors: existing.authors.isEmpty ? incoming.authors : existing.authors,
            primaryAuthorID: existing.primaryAuthorID ?? incoming.primaryAuthorID,
            authorAvatarURL: existing.authorAvatarURL ?? incoming.authorAvatarURL,
            title: existing.title.isEmpty ? incoming.title : existing.title, summary: bestSummary,
            detectedLanguage: existing.detectedLanguage,
            translatedTitle: existing.translatedTitle ?? incoming.translatedTitle,
            translatedSummary: existing.translatedSummary ?? incoming.translatedSummary,
            readingTimeMinutes: bestReadingMinutes, coverImageURL: bestCover,
            coverImageWidth: existing.coverImageWidth ?? incoming.coverImageWidth,
            coverImageHeight: existing.coverImageHeight ?? incoming.coverImageHeight,
            coverImageAspectRatio: existing.coverImageAspectRatio ?? incoming.coverImageAspectRatio,
            editorialTone: existing.editorialTone, topics: existing.topics.isEmpty ? incoming.topics : existing.topics,
            reasonKind: existing.reasonKind, reasonLabel: existing.reasonLabel,
            publishedAt: bestPublishedAt, blocks: bestBlocks
        )
    }

    public var body: some View {
        ZStack(alignment: .bottom) {
            ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea()

            ScrollView {
                VStack(spacing: 14) {
                    authorHeaderView
                        .padding(.top, 12)

                    splitFollowPillView
                        .padding(.top, 4)
                        .padding(.bottom, 14)

                    essaysSectionView
                        .padding(.horizontal, 20)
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
            syncNotificationPreference()
            if hasPreparedInitialState { refreshSavedStates() }
        }
        .onChange(of: store.items.count) { _, _ in if hasPreparedInitialState { rebuildDerivedState() } }
        .onChange(of: pushedArticle == nil) { _, isDismissed in if isDismissed && hasPreparedInitialState { refreshSavedStates() } }
        .task(id: "\(authorID ?? "")|\(authorName)|\(sourceDomainHint ?? "")") {
            isBioExpanded = false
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
        VStack(spacing: DesignTokens.Spacing.md) {
            AuthorPortraitAvatarView(
                authorName: displayAuthorName,
                domain: cachedPrimaryDomain,
                avatarURL: cachedAvatarURL,
                isPersonalSite: !cachedIsMultiAuthorHost,
                size: 82,
                cornerRadius: DesignTokens.Radius.xl
            )

            VStack(spacing: DesignTokens.Spacing.xs) {
                Text(displayAuthorName)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)

                let subtitleText: String = {
                    var parts: [String] = []
                    if !cachedNormalizedDomain.isEmpty { parts.append(cachedNormalizedDomain) }
                    if displayedArticleCount > 0 {
                        parts.append(displayedArticleCount == 1 ? "1 article" : "\(displayedArticleCount) articles")
                    }
                    return parts.joined(separator: " · ")
                }()
                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(DesignTokens.Typography.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .lineLimit(1)
                }

                if let bio = cachedBioText {
                    Button {
                        withAnimation(.snappy(duration: 0.22)) {
                            isBioExpanded.toggle()
                        }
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
                    .accessibilityLabel(bio)
                    .accessibilityHint(isBioExpanded ? "Double tap to collapse bio" : "Double tap to expand bio")
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.xxl)
        }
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
        if (isLoadingFeed || !hasPreparedInitialState) && displayEssays.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("Loading articles…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else if let feedErrorMessage, displayEssays.isEmpty {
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
        } else if displayEssays.isEmpty {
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

                ForEach(displayEssays) { row in
                    let essay = row.essay
                    let isSaved = isEssaySaved(row)
                    HStack(alignment: .top, spacing: 8) {
                        Button {
                            pushedArticle = store.makePreviewItem(from: essay)
                        } label: {
                            HStack(alignment: .top, spacing: 14) {
                                SourceFaviconView(
                                    domain: essay.sourceDomain,
                                    fallbackTitle: essay.sourceName,
                                    artworkURL: row.artworkURL,
                                    size: 44,
                                    cornerRadius: 10,
                                    preferSiteIconOnly: true
                                )

                                VStack(alignment: .leading, spacing: 5) {
                                    Text(essay.title)
                                        .font(.headline.weight(.bold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    if !essay.summary.isEmpty {
                                        Text(essay.summary)
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }

                                    Text(row.metadataLine)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .padding(.top, 2)
                                }

                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            let saved = store.toggleDiscoverCardInQueue(essay, suppressBanner: true)
                            refreshSavedStates()
                            showToast(saved ? "Saved to your Queue" : "Removed from Queue")
                        } label: {
                            Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(isSaved ? .primary : .secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isSaved ? "Remove \(essay.title) from Queue" : "Save \(essay.title) to Queue")
                    }
                    .contextMenu {
                        Button {
                            let saved = store.toggleDiscoverCardInQueue(essay, suppressBanner: true)
                            refreshSavedStates()
                            showToast(saved ? "Saved to your Queue" : "Removed from Queue")
                        } label: {
                            Label(
                                isSaved ? "Remove from Queue" : "Save to Queue",
                                systemImage: isSaved ? "bookmark.slash" : "bookmark"
                            )
                        }
                    }
                }
            }
        }
    }

    // MARK: - Profile & Live RSS Resolution

    private static func makeLiveEssays(
        from articles: [AuthorResolvedArticle],
        author: String,
        domain: String,
        authorID: String?,
        avatarURL: String?
    ) -> [DiscoverCardItem] {
        articles.enumerated().map { idx, article in
            makeDiscoverCard(from: article, index: idx, fallbackAuthor: author, fallbackDomain: domain, authorID: authorID, avatarURL: avatarURL)
        }
    }

    @MainActor
    private func loadAuthorProfileAndFeed(forceRefresh: Bool = false) async {
        feedErrorMessage = nil
        defer {
            isLoadingFeed = false
            isRefreshingInBackground = false
        }

        let hintDomain = sourceDomainHint.map(Self.cleanDomain) ?? ""
        var profile = AuthorDirectory.profile(forAuthorID: authorID, authorName: authorName, domain: hintDomain.isEmpty ? nil : hintDomain)
        if let local = profile,
           AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: local.displayName) {
            resolvedProfile = local
            persistAndNotifyResolvedAvatar(for: local)
            if !local.articles.isEmpty {
                let cachedDomain = Self.cleanDomain(local.domain.isEmpty ? cachedPrimaryDomain : local.domain)
                liveEssays = Self.makeLiveEssays(from: local.articles, author: local.displayName, domain: cachedDomain, authorID: local.authorID ?? authorID, avatarURL: local.avatarURL ?? authorAvatarURLHint)
            }
        } else {
            profile = nil
            resolvedProfile = nil
        }

        rebuildDerivedState()

        let hasVisibleArticles = !displayEssays.isEmpty
        isLoadingFeed = !hasVisibleArticles

        let initialDomain: String = {
            let candidate = Self.cleanDomain(profile?.domain ?? cachedPrimaryDomain)
            return candidate.isEmpty ? hintDomain : candidate
        }()
        let needsRemoteResolve = forceRefresh
            || profile == nil
            || profile?.avatarURL == nil
            || (profile?.bio == nil && profile?.enrichmentStatus != "completed")
            || (profile?.articles.isEmpty ?? true)
            || profile?.staleWhileRevalidate == true
            || profile?.enrichmentStatus == "pending"
            || profile?.enrichmentStatus == "stale_refreshing"

        let lookupID = effectiveAuthorID
        let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
        let authorHint = (trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ")) ? nil : trimmedAuthor
        if needsRemoteResolve && (lookupID != nil || !initialDomain.isEmpty) {
            if hasVisibleArticles { isRefreshingInBackground = true }
            if let remote = await AuthorDirectory.resolveRemote(
                domain: initialDomain, sampleTitle: authorHint, authorID: lookupID,
                xHandle: cachedTargetXHandle, articleURL: sourceArticleURLHint, refresh: forceRefresh
            ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: remote.displayName) {
                profile = remote
                resolvedProfile = remote
                persistAndNotifyResolvedAvatar(for: remote)
            }
        }

        syncNotificationPreference()

        let targetAuthor = compatibleResolvedProfile?.displayName ?? authorName
        let fallbackDomain = Self.cleanDomain(compatibleResolvedProfile?.domain ?? cachedPrimaryDomain)

        if let resolvedArticles = compatibleResolvedProfile?.articles, !resolvedArticles.isEmpty {
            liveEssays = Self.makeLiveEssays(from: resolvedArticles, author: targetAuthor, domain: fallbackDomain, authorID: effectiveAuthorID, avatarURL: cachedAvatarURL?.absoluteString)
            feedErrorMessage = nil
        }

        rebuildDerivedState()

        let isStaleRefreshing = compatibleResolvedProfile?.staleWhileRevalidate == true
            || compatibleResolvedProfile?.enrichmentStatus == "stale_refreshing"
        let isPendingEnrichment = compatibleResolvedProfile?.enrichmentStatus == "pending"

        if !(compatibleResolvedProfile?.articles.isEmpty ?? true) && !isStaleRefreshing && !isPendingEnrichment {
            feedErrorMessage = nil
            return
        }

        if (isStaleRefreshing || isPendingEnrichment) && (!liveEssays.isEmpty || resolvedFeedURL == nil) {
            isLoadingFeed = false
            isRefreshingInBackground = true
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            if let refreshed = await AuthorDirectory.resolveRemote(
                domain: initialDomain, sampleTitle: authorHint, authorID: effectiveAuthorID,
                xHandle: cachedTargetXHandle, articleURL: sourceArticleURLHint, refresh: false
            ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: refreshed.displayName) {
                resolvedProfile = refreshed
                persistAndNotifyResolvedAvatar(for: refreshed)
                if !refreshed.articles.isEmpty {
                    let refreshedDomain = Self.cleanDomain(refreshed.domain.isEmpty ? fallbackDomain : refreshed.domain)
                    liveEssays = Self.makeLiveEssays(from: refreshed.articles, author: refreshed.displayName, domain: refreshedDomain, authorID: refreshed.authorID ?? effectiveAuthorID, avatarURL: refreshed.avatarURL ?? cachedAvatarURL?.absoluteString)
                }
                rebuildDerivedState()
            }
            return
        }

        // Cold fallback only when Registry had zero articles
        var candidateStrings: [String] = []
        if let profileFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !profileFeed.isEmpty {
            candidateStrings.append(profileFeed)
        } else if liveEssays.isEmpty, let fallbackFeed = resolvedFeedURL, !fallbackFeed.isEmpty {
            candidateStrings.append(fallbackFeed)
        }

        let feedURLs = candidateStrings.compactMap(URL.init(string:))
        guard !feedURLs.isEmpty else { feedErrorMessage = nil; return }

        var lastError: Error? = nil
        for feedURL in feedURLs {
            if Task.isCancelled { return }
            if feedURL.pathExtension.lowercased() == "html" {
                do {
                    let htmlCards = try await AuthorDirectory.fetchHTMLEssayIndex(url: feedURL, fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain)
                    if !htmlCards.isEmpty { liveEssays = htmlCards; feedErrorMessage = nil; rebuildDerivedState(); return }
                } catch {
                    lastError = error
                    Self.logger.debug("HTML essay index fetch failed for \(feedURL.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                continue
            }
            do {
                let (parsed, resolvedURL) = try await RSSFeedFetcher.shared.fetchFeedWithDiscovery(from: feedURL.absoluteString, maxEntries: 20)
                discoveredFeedURL = resolvedURL.absoluteString
                if !parsed.entries.isEmpty {
                    liveEssays = parsed.entries.enumerated().map { idx, entry in
                        AuthorDirectory.makeDiscoverCard(from: entry, index: idx, fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain, authorID: effectiveAuthorID, avatarURL: cachedAvatarURL?.absoluteString)
                    }
                    feedErrorMessage = nil
                    rebuildDerivedState()
                    return
                }
            } catch {
                lastError = error
                Self.logger.debug("Live RSS fetch failed for \(feedURL.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if liveEssays.isEmpty && lastError != nil {
            let httpStatus: Int? = (lastError as? RSSFeedFetcherError).flatMap { if case .httpError(let code) = $0 { return code }; return nil }
            LiveServicesManager.trackAuthorFeedLoadFailed(
                domain: fallbackDomain, author: displayAuthorName,
                reason: lastError?.localizedDescription ?? "feed_fetch_failed", httpStatus: httpStatus
            )
            feedErrorMessage = displayEssays.isEmpty ? "Couldn't load articles for \(displayAuthorName). Pull down or tap Try Again." : nil
        }
    }

    private static func makeDiscoverCard(
        from article: AuthorResolvedArticle,
        index: Int,
        fallbackAuthor: String,
        fallbackDomain: String,
        authorID: String? = nil,
        avatarURL: String? = nil
    ) -> DiscoverCardItem {
        let entryDomain: String = {
            if let url = URL(string: article.url), let host = url.host, !host.isEmpty { return cleanDomain(host) }
            return fallbackDomain
        }()
        let entrySource: String = {
            if let raw = article.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty { return raw }
            return fallbackAuthor
        }()
        let parsedDate: Date = {
            guard let raw = article.publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return .distantPast }
            return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
                ?? (try? Date.ISO8601FormatStyle().parse(raw))
                ?? .distantPast
        }()
        let stableID = article.url.isEmpty ? "resolved-\(fallbackDomain)-\(index)" : "resolved-\(article.url)"
        return DiscoverCardItem(
            id: stableID, articleID: stableID, canonicalURL: article.url,
            sourceName: entrySource, sourceDomain: entryDomain, authors: [fallbackAuthor],
            primaryAuthorID: authorID, authorAvatarURL: avatarURL,
            title: article.title, summary: article.summary ?? "", detectedLanguage: "en",
            translatedTitle: nil, translatedSummary: nil, readingTimeMinutes: max(1, article.readingTimeMinutes ?? 8),
            coverImageURL: article.coverImageURL, editorialTone: .slate, topics: [],
            reasonKind: .favoriteAuthor, reasonLabel: "From \(fallbackAuthor)", publishedAt: parsedDate, blocks: []
        )
    }

    private static func essayMetadataLine(for essay: DiscoverCardItem, normalizedDomain: String) -> String {
        let entryDomain = Self.cleanDomain(essay.sourceDomain)
        var parts: [String] = []
        if !entryDomain.isEmpty && entryDomain != normalizedDomain {
            let sourceLabel = essay.sourceName.trimmingCharacters(in: .whitespacesAndNewlines)
            parts.append(sourceLabel.isEmpty ? entryDomain : sourceLabel)
        } else {
            parts.append(essay.primaryAuthor)
        }
        if essay.publishedAt != .distantPast {
            parts.append(essay.publishedAt.formatted(.dateTime.month(.abbreviated).day().year()))
        }
        parts.append("\(essay.readingTimeMinutes) min")
        return parts.joined(separator: " · ")
    }

    private static func cleanDomain(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "" }
        if (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")),
           let host = URL(string: trimmed)?.host?.lowercased() {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return trimmed
            .replacingOccurrences(of: "www.", with: "")
            .components(separatedBy: "/").first ?? trimmed
    }

    // MARK: - Actions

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
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                setNotificationsEnabled(false)
            }
            showToast("Unfollowed \(displayAuthorName)", undoAction: {
                store.restoreSubscription(existing)
                setNotificationsEnabled(priorNotifications)
            })
        } else {
            Task { @MainActor in
                if await followAuthorWithDiscovery() { showToast("Following \(displayAuthorName)") }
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
            if store.subscribeFeed(urlString: resolvedURL.absoluteString, title: displayAuthorName) { return true }
            showToast("No feed URL available for \(displayAuthorName)", systemImage: "exclamationmark.triangle.fill")
            return false
        } catch {
            showToast(ReaderPodAppStore.friendlyFeedErrorMessage(for: error), systemImage: "exclamationmark.triangle.fill")
            return false
        }
    }

    private func toggleNotifications() {
        if notificationsEnabled {
            setNotificationsEnabled(false)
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
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@getreaderpod.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ReaderPod Author Issue: \(displayAuthorName)"),
            URLQueryItem(name: "body", value: "Author: \(displayAuthorName)\nDomain: \(cachedNormalizedDomain)\n\nDescribe the issue:\n")
        ]
        guard let mailURL = components.url else { activeAlert = .mailUnavailable; return }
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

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

    public let authorName: String
    public let sourceDomainHint: String?
    public let sourceArticleURLHint: String?
    public let authorID: String?
    public let authorAvatarURLHint: String?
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
        if let hintURL = sourceArticleURLHint,
           let handle = AuthorIdentityMatcher.extractXHandle(from: hintURL) {
            return handle
        }
        if let inline = AuthorIdentityMatcher.extractInlineXHandle(from: authorName)
            ?? AuthorIdentityMatcher.extractInlineXHandle(from: displayAuthorName) {
            return inline
        }
        for item in store.items {
            guard AuthorIdentityMatcher.isXHost(item.sourceDomain) || AuthorIdentityMatcher.isXHost(item.canonicalURL),
                  let handle = AuthorIdentityMatcher.extractXHandle(from: item.canonicalURL) else {
                continue
            }
            if AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetAuthorNames,
                targetDomain: "x.com",
                targetXHandle: nil,
                isMultiAuthorHost: true,
                itemAuthors: item.authors,
                itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain,
                itemCanonicalURL: item.canonicalURL
            ) {
                return handle
            }
        }
        return nil
    }

    private var matchingStaticEssays: [DiscoverCardItem] {
        let candidates = ArticleEditorialMetadata.authorEssays(for: displayAuthorName)
        return candidates.filter { card in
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
        let libraryMatches: [DiscoverCardItem] = store.items.compactMap { item in
            guard AuthorIdentityMatcher.matchesArticle(
                targetAuthorNames: targetAuthorNames,
                targetDomain: normalizedDomain,
                targetXHandle: targetXHandle,
                isMultiAuthorHost: isMultiAuthorHost,
                itemAuthors: item.authors,
                itemAuthorsDisplay: item.authorsDisplay,
                itemDomain: item.sourceDomain,
                itemCanonicalURL: item.canonicalURL
            ) else {
                return nil
            }

            let rowArtworkURL = ArticleEditorialMetadata.heroImageURL(for: item)?.absoluteString
                ?? item.authorAvatarURL
                ?? AuthorAvatarCache.url(authorID: item.authorID, itemID: item.id, authorName: item.authorsDisplay, domain: item.sourceDomain)?.absoluteString

            return DiscoverCardItem(
                id: "local-\(item.id)",
                articleID: item.articleID,
                canonicalURL: item.canonicalURL,
                sourceName: item.authorsDisplay.isEmpty ? displayAuthorName : item.authorsDisplay,
                sourceDomain: item.sourceDomain,
                authors: item.authors.isEmpty ? [displayAuthorName] : item.authors,
                primaryAuthorID: item.authorID ?? effectiveAuthorID,
                authorAvatarURL: item.authorAvatarURL ?? resolvedAvatarURL?.absoluteString,
                title: item.title,
                summary: item.summary,
                detectedLanguage: "en",
                translatedTitle: nil,
                translatedSummary: nil,
                readingTimeMinutes: max(1, item.estimatedMinutes),
                coverImageURL: rowArtworkURL,
                editorialTone: .slate,
                topics: item.tags,
                reasonKind: .favoriteAuthor,
                reasonLabel: "From \(displayAuthorName)",
                publishedAt: item.publishedAt ?? item.savedAt,
                blocks: item.blocks
            )
        }
        let discoverPool = store.liveDiscoverSections.flatMap(\.items) + store.discoverCatalog.flatMap(\.items)
        let discoverMatches = discoverPool.filter { card in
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
        return libraryMatches + discoverMatches
    }

    private var combinedEssays: [DiscoverCardItem] {
        var seenURLs: Set<String> = []
        var seenTitles: Set<String> = []
        var merged: [DiscoverCardItem] = []

        for essay in liveEssays + localAuthorEssays + matchingStaticEssays {
            let urlKey = ReaderPodAppStore.normalizedCanonicalURLKey(essay.canonicalURL)
            let titleKey = essay.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()

            if !urlKey.isEmpty && seenURLs.contains(urlKey) {
                continue
            }
            if !titleKey.isEmpty && seenTitles.contains(titleKey) {
                continue
            }
            if !urlKey.isEmpty {
                seenURLs.insert(urlKey)
            }
            if !titleKey.isEmpty {
                seenTitles.insert(titleKey)
            }
            merged.append(essay)
        }
        return merged
    }

    private var primaryDomain: String {
        if let profileDomain = compatibleResolvedProfile?.domain, !profileDomain.isEmpty {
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

    private var normalizedDomain: String {
        Self.cleanDomain(primaryDomain)
    }

    private var resolvedAvatarURL: URL? {
        if let raw = compatibleResolvedProfile?.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = Self.validHTTPURL(raw) {
            return url
        }
        if let hint = authorAvatarURLHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = Self.validHTTPURL(hint) {
            return url
        }
        return AuthorAvatarCache.url(
            authorID: effectiveAuthorID,
            itemID: "",
            authorName: displayAuthorName,
            domain: normalizedDomain.isEmpty ? sourceDomainHint : normalizedDomain
        )
    }

    private var displayedArticleCount: Int {
        max(compatibleResolvedProfile?.articleCount ?? 0, combinedEssays.count)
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
        let domainKey = AuthorDirectory.normalizedDomain(from: existingSubscription?.siteDomain ?? primaryDomain)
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

    private var isMultiAuthorHost: Bool {
        if AuthorIdentityMatcher.isSharedHostingDomain(normalizedDomain) {
            return true
        }
        if let profile = compatibleResolvedProfile {
            if !profile.isPersonalSite {
                return true
            }
            if let profileFeed = profile.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !profileFeed.isEmpty,
               Self.isMultiAuthorFeedURL(profileFeed) {
                return true
            }
            return false
        }
        // Fail-closed while profile is unresolved: if the author's name does not match the domain brand,
        // assume the domain may be a multi-author publication until server verification confirms otherwise.
        return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: normalizedDomain)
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
            if !isMultiAuthorHost,
               !normalizedDomain.isEmpty,
               !Self.isMultiAuthorFeedURL(sub.feedURL),
               Self.cleanDomain(sub.siteDomain) == normalizedDomain {
                return true
            }
            return sub.title.caseInsensitiveCompare(displayAuthorName) == .orderedSame
                || sub.title.caseInsensitiveCompare(authorName) == .orderedSame
        }
    }

    private var isFollowing: Bool {
        existingSubscription != nil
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
            notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)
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
                    if isFollowing {
                        Button(role: .destructive) {
                            toggleFollow()
                        } label: {
                            Label("Unfollow", systemImage: "person.badge.minus")
                        }
                    } else {
                        Button {
                            toggleFollow()
                        } label: {
                            Label("Follow", systemImage: "person.badge.plus")
                        }
                    }

                    Button {
                        toggleNotifications()
                    } label: {
                        Label(
                            notificationsEnabled ? "Turn off Notifications" : "Get Notifications",
                            systemImage: notificationsEnabled ? "bell.slash" : "bell"
                        )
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
                cornerRadius: 22
            )

            VStack(spacing: 4) {
                Text(displayAuthorName)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                let subtitleText: String = {
                    var parts: [String] = []
                    if !normalizedDomain.isEmpty { parts.append(normalizedDomain) }
                    if displayedArticleCount > 0 {
                        parts.append(displayedArticleCount == 1 ? "1 article" : "\(displayedArticleCount) articles")
                    }
                    return parts.joined(separator: " · ")
                }()
                if !subtitleText.isEmpty {
                    Text(subtitleText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 24)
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

                ForEach(combinedEssays) { essay in
                    let isSaved = store.isDiscoverCardSaved(essay)
                    let rowArtworkURL: URL? = {
                        if let cover = essay.coverImageURL, let coverURL = URL(string: cover) {
                            return coverURL
                        }
                        // For multi-author publications without a cover thumbnail, show the publication mark (Figma 03C).
                        if isMultiAuthorHost
                            || AuthorIdentityMatcher.isSharedHostingDomain(essay.sourceDomain)
                            || !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: displayAuthorName, domain: essay.sourceDomain) {
                            return nil
                        }
                        if let cachedRowAvatar = AuthorAvatarCache.url(
                            authorID: essay.primaryAuthorID ?? effectiveAuthorID,
                            itemID: essay.articleID,
                            authorName: essay.primaryAuthor,
                            domain: essay.sourceDomain
                        ) {
                            return cachedRowAvatar
                        }
                        let isVerifiedAuthorArticle = AuthorIdentityMatcher.matchesArticle(
                            targetAuthorNames: targetAuthorNames,
                            targetDomain: normalizedDomain,
                            targetXHandle: targetXHandle,
                            isMultiAuthorHost: isMultiAuthorHost,
                            itemAuthors: essay.authors,
                            itemAuthorsDisplay: essay.primaryAuthor,
                            itemDomain: essay.sourceDomain,
                            itemCanonicalURL: essay.canonicalURL
                        )
                        return isVerifiedAuthorArticle ? resolvedAvatarURL : nil
                    }()
                    HStack(alignment: .top, spacing: 8) {
                        Button {
                            pushedArticle = store.makePreviewItem(from: essay)
                        } label: {
                            HStack(alignment: .top, spacing: 14) {
                                SourceFaviconView(
                                    domain: essay.sourceDomain,
                                    fallbackTitle: essay.sourceName,
                                    artworkURL: rowArtworkURL,
                                    size: 44,
                                    cornerRadius: 10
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

                                    Text(essayMetadataLine(for: essay))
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

    @MainActor
    private func loadAuthorProfileAndFeed(forceRefresh: Bool = false) async {
        feedErrorMessage = nil
        defer {
            isLoadingFeed = false
            isRefreshingInBackground = false
        }

        let hintDomain = sourceDomainHint.map(Self.cleanDomain) ?? ""
        var profile = AuthorDirectory.profile(
            forAuthorID: authorID,
            authorName: authorName,
            domain: hintDomain.isEmpty ? nil : hintDomain
        )
        if let local = profile,
           AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: local.displayName) {
            resolvedProfile = local
            if !local.articles.isEmpty {
                let cachedDomain = Self.cleanDomain(local.domain.isEmpty ? primaryDomain : local.domain)
                liveEssays = local.articles.enumerated().map { idx, article in
                    Self.makeDiscoverCard(from: article, index: idx, fallbackAuthor: local.displayName, fallbackDomain: cachedDomain, authorID: local.authorID ?? authorID, avatarURL: local.avatarURL ?? authorAvatarURLHint)
                }
            }
        } else {
            profile = nil
            resolvedProfile = nil
        }

        let hasVisibleArticles = !combinedEssays.isEmpty
        if hasVisibleArticles {
            isLoadingFeed = false
        } else {
            isLoadingFeed = true
        }

        let initialDomain: String = {
            let candidate = Self.cleanDomain(profile?.domain ?? primaryDomain)
            return candidate.isEmpty ? hintDomain : candidate
        }()
        let needsRemoteResolve = forceRefresh
            || profile == nil
            || profile?.avatarURL == nil
            || (profile?.articles.isEmpty ?? true)
            || profile?.staleWhileRevalidate == true
            || profile?.enrichmentStatus == "pending"
            || profile?.enrichmentStatus == "stale_refreshing"

        let lookupID = effectiveAuthorID
        if needsRemoteResolve && (lookupID != nil || !initialDomain.isEmpty) {
            if hasVisibleArticles { isRefreshingInBackground = true }
            let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
            let authorHint = (trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ")) ? nil : trimmedAuthor
            let remote = await AuthorDirectory.resolveRemote(
                domain: initialDomain,
                sampleTitle: authorHint,
                authorID: lookupID,
                xHandle: targetXHandle,
                articleURL: sourceArticleURLHint,
                refresh: forceRefresh
            )
            if let remote,
               AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: remote.displayName) {
                profile = remote
                resolvedProfile = remote
            }
        }

        notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)

        let targetAuthor = compatibleResolvedProfile?.displayName ?? authorName
        let fallbackDomain = Self.cleanDomain(compatibleResolvedProfile?.domain ?? primaryDomain)

        // Immediately hydrate articles resolved by Author Registry V2
        if let resolvedArticles = compatibleResolvedProfile?.articles, !resolvedArticles.isEmpty {
            liveEssays = resolvedArticles.enumerated().map { idx, article in
                Self.makeDiscoverCard(
                    from: article,
                    index: idx,
                    fallbackAuthor: targetAuthor,
                    fallbackDomain: fallbackDomain,
                    authorID: effectiveAuthorID,
                    avatarURL: resolvedAvatarURL?.absoluteString
                )
            }
            feedErrorMessage = nil
        }

        let isStaleRefreshing = compatibleResolvedProfile?.staleWhileRevalidate == true
            || compatibleResolvedProfile?.enrichmentStatus == "stale_refreshing"

        // Fast <100ms Registry Read: skip slow client-side RSS discovery whenever Registry already returned fresh articles.
        if !(compatibleResolvedProfile?.articles.isEmpty ?? true) && !isStaleRefreshing {
            feedErrorMessage = nil
            return
        }

        // Stale-While-Revalidate: cached profile & articles are already visible; perform one gentle non-blocking
        // Registry follow-up read instead of blocking on slow client-side RSS scraping.
        if isStaleRefreshing && !liveEssays.isEmpty {
            isLoadingFeed = false
            isRefreshingInBackground = true
            try? await Task.sleep(for: .milliseconds(2500))
            guard !Task.isCancelled else { return }
            let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
            let authorHint = (trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ")) ? nil : trimmedAuthor
            if let refreshed = await AuthorDirectory.resolveRemote(
                domain: initialDomain,
                sampleTitle: authorHint,
                authorID: effectiveAuthorID,
                xHandle: targetXHandle,
                articleURL: sourceArticleURLHint,
                refresh: false
            ), AuthorRegistryCacheStore.isAuthorNameCompatible(requested: authorName, candidate: refreshed.displayName) {
                resolvedProfile = refreshed
                if !refreshed.articles.isEmpty {
                    let refreshedDomain = Self.cleanDomain(refreshed.domain.isEmpty ? fallbackDomain : refreshed.domain)
                    liveEssays = refreshed.articles.enumerated().map { idx, article in
                        Self.makeDiscoverCard(from: article, index: idx, fallbackAuthor: refreshed.displayName, fallbackDomain: refreshedDomain, authorID: refreshed.authorID ?? effectiveAuthorID, avatarURL: refreshed.avatarURL ?? resolvedAvatarURL?.absoluteString)
                    }
                }
            }
            return
        }

        // Cold fallback only when Registry had zero articles
        var candidateStrings: [String] = []
        if let profileFeed = compatibleResolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !profileFeed.isEmpty {
            candidateStrings.append(profileFeed)
        } else if liveEssays.isEmpty,
                  let fallbackFeed = resolvedFeedURL,
                  !fallbackFeed.isEmpty {
            candidateStrings.append(fallbackFeed)
        }

        let feedURLs = candidateStrings.compactMap(URL.init(string:))
        guard !feedURLs.isEmpty else {
            feedErrorMessage = nil
            return
        }

        var lastError: Error? = nil

        for feedURL in feedURLs {
            if Task.isCancelled { return }
            if feedURL.pathExtension.lowercased() == "html" {
                do {
                    let htmlCards = try await AuthorDirectory.fetchHTMLEssayIndex(
                        url: feedURL,
                        fallbackAuthor: targetAuthor,
                        fallbackDomain: fallbackDomain
                    )
                    if !htmlCards.isEmpty {
                        liveEssays = htmlCards
                        feedErrorMessage = nil
                        return
                    }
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
                        AuthorDirectory.makeDiscoverCard(from: entry, index: idx, fallbackAuthor: targetAuthor, fallbackDomain: fallbackDomain, authorID: effectiveAuthorID, avatarURL: resolvedAvatarURL?.absoluteString)
                    }
                    feedErrorMessage = nil
                    return
                }
            } catch {
                lastError = error
                Self.logger.debug("Live RSS fetch failed for \(feedURL.absoluteString, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }

        if liveEssays.isEmpty && lastError != nil {
            let httpStatus: Int? = {
                if let rssErr = lastError as? RSSFeedFetcherError, case .httpError(let code) = rssErr {
                    return code
                }
                return nil
            }()
            LiveServicesManager.trackAuthorFeedLoadFailed(
                domain: fallbackDomain,
                author: displayAuthorName,
                reason: lastError?.localizedDescription ?? "feed_fetch_failed",
                httpStatus: httpStatus
            )
            // Never get stuck on an error state if the user already has saved articles or curated essays for this author
            if combinedEssays.isEmpty {
                feedErrorMessage = "Couldn't load articles for \(displayAuthorName). Pull down or tap Try Again."
            } else {
                feedErrorMessage = nil
            }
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

    private func essayMetadataLine(for essay: DiscoverCardItem) -> String {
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

    private func toggleFollow() {
        if let existing = existingSubscription {
            let priorNotifications = notificationsEnabled
            withAnimation(.snappy) {
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                notificationsEnabled = false
                UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
            }
            showToast("Unfollowed \(displayAuthorName)", undoAction: {
                store.restoreSubscription(existing)
                notificationsEnabled = priorNotifications
                UserDefaults.standard.set(priorNotifications, forKey: notificationDefaultsKey)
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
            notificationsEnabled = false
            UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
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
                    notificationsEnabled = false
                    UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                    activeAlert = .notificationsDisabled
                    return
                }
                let didAutoFollow = isFollowing ? false : await followAuthorWithDiscovery()
                guard isFollowing || didAutoFollow else {
                    notificationsEnabled = false
                    UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                    return
                }
                notificationsEnabled = true
                UserDefaults.standard.set(true, forKey: notificationDefaultsKey)
                showToast(didAutoFollow ? "Following & notifications turned on" : "Notifications turned on")
            } catch {
                notificationsEnabled = false
                UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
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
            URLQueryItem(name: "body", value: "Author: \(displayAuthorName)\nDomain: \(normalizedDomain)\n\nDescribe the issue:\n")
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

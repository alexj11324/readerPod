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
    @Bindable var store: ReaderPodAppStore

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var notificationsEnabled: Bool = false
    @State private var toastMessage: String? = nil
    @State private var toastSystemImage: String? = "checkmark.circle.fill"
    @State private var toastUndoAction: (() -> Void)? = nil
    @State private var pushedArticle: LibraryItemViewModel? = nil
    @State private var isPresentingNotificationDeniedAlert: Bool = false
    @State private var isPresentingMailFallbackAlert: Bool = false
    @State private var liveEssays: [DiscoverCardItem] = []
    @State private var isLoadingFeed: Bool = false
    @State private var feedErrorMessage: String? = nil
    @State private var resolvedProfile: AuthorEntityProfile? = nil

    public init(authorName: String, sourceDomain: String? = nil, store: ReaderPodAppStore) {
        self.authorName = authorName
        self.sourceDomainHint = sourceDomain
        self.store = store
    }

    private var displayAuthorName: String {
        if let name = resolvedProfile?.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        return authorName
    }

    private var matchingStaticEssays: [DiscoverCardItem] {
        let candidates = ArticleEditorialMetadata.authorEssays(for: displayAuthorName)
        let targetNames = Set([authorName, displayAuthorName].map { $0.lowercased() })
        return candidates.filter { card in
            if card.authors.contains(where: { author in
                let lower = author.lowercased()
                return targetNames.contains(lower) || targetNames.contains(where: { lower.contains($0) || $0.contains(lower) })
            }) {
                return true
            }
            if !isMultiAuthorHost,
               !normalizedDomain.isEmpty,
               Self.cleanDomain(card.sourceDomain) == normalizedDomain {
                return true
            }
            return false
        }
    }

    private var localAuthorEssays: [DiscoverCardItem] {
        let targetNames = Set([authorName, displayAuthorName].map { $0.lowercased() })
        return store.items.compactMap { item in
            let authorMatches = item.authors.contains(where: { author in
                let lower = author.lowercased()
                return targetNames.contains(lower) || targetNames.contains(where: { lower.contains($0) || $0.contains(lower) })
            }) || targetNames.contains(item.authorsDisplay.lowercased())
            let domainMatches = !isMultiAuthorHost && !normalizedDomain.isEmpty && Self.cleanDomain(item.sourceDomain) == normalizedDomain
            guard authorMatches || domainMatches else { return nil }

            return DiscoverCardItem(
                id: "local-\(item.id)",
                articleID: item.articleID,
                canonicalURL: item.canonicalURL,
                sourceName: displayAuthorName,
                sourceDomain: item.sourceDomain,
                authors: item.authors.isEmpty ? [displayAuthorName] : item.authors,
                title: item.title,
                summary: item.summary,
                detectedLanguage: "en",
                translatedTitle: nil,
                translatedSummary: nil,
                readingTimeMinutes: max(1, item.estimatedMinutes),
                coverImageURL: nil,
                editorialTone: .slate,
                topics: item.tags,
                reasonKind: .favoriteAuthor,
                reasonLabel: "From \(displayAuthorName)",
                publishedAt: item.publishedAt ?? item.savedAt,
                blocks: item.blocks
            )
        }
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
        if let profileDomain = resolvedProfile?.domain, !profileDomain.isEmpty {
            return profileDomain
        }
        if let hint = sourceDomainHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hint.isEmpty,
           !AuthorDirectory.isSharedHostingDomain(hint) {
            return hint
        }
        if let localProfile = AuthorDirectory.profile(forAuthorName: authorName),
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
        if let raw = resolvedProfile?.avatarURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let url = URL(string: raw),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http" {
            return url
        }
        return AuthorAvatarCache.url(itemID: "", authorName: displayAuthorName)
    }

    private var notificationDefaultsKey: String {
        let authorSlug = displayAuthorName.lowercased().replacingOccurrences(of: " ", with: "-")
        let key: String
        if normalizedDomain.isEmpty {
            key = authorSlug
        } else if isMultiAuthorHost {
            key = "\(normalizedDomain)::\(authorSlug)"
        } else {
            key = normalizedDomain
        }
        return "readerpod.notifications.feed.\(key)"
    }

    private static let multiAuthorDomains: Set<String> = [
        "theatlantic.com",
        "nytimes.com",
        "medium.com",
        "substack.com"
    ]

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
        return lower.contains("/author/") || lower.contains("/column/")
    }

    private var resolvedFeedURL: String? {
        if let profileFeed = resolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !profileFeed.isEmpty {
            return profileFeed
        }
        if !normalizedDomain.isEmpty {
            return "https://\(normalizedDomain)/feed"
        }
        if let firstURLString = matchingStaticEssays.first?.canonicalURL,
           let url = URL(string: firstURLString),
           let host = url.host?.lowercased(), !host.isEmpty {
            return "https://\(host)/feed"
        }
        return nil
    }

    private var isMultiAuthorHost: Bool {
        if Self.multiAuthorDomains.contains(normalizedDomain) {
            return true
        }
        if let profileFeed = resolvedProfile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !profileFeed.isEmpty,
           Self.isMultiAuthorFeedURL(profileFeed) {
            return true
        }
        return false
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
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .navigationDestination(item: $pushedArticle) { article in
            ArticleReaderView(item: article, store: store)
        }
        .onAppear {
            notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)
        }
        .task(id: authorName) {
            await loadAuthorProfileAndFeed()
        }
        .alert("Notifications Disabled", isPresented: $isPresentingNotificationDeniedAlert) {
            #if canImport(UIKit)
            Button("Open Settings") {
                if let settingsURL = URL(string: UIApplication.openSettingsURLString) {
                    openURL(settingsURL)
                }
            }
            #endif
            Button("OK", role: .cancel) {}
        } message: {
            Text("Enable notifications for ReaderPod in Settings to get alerts when \(displayAuthorName) publishes.")
        }
        .alert("Mail Unavailable", isPresented: $isPresentingMailFallbackAlert) {
            Button("Copy Email") {
                #if canImport(UIKit)
                UIPasteboard.general.string = "support@getreaderpod.app"
                #endif
                showToast("Copied support@getreaderpod.app")
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Please email support@getreaderpod.app to report an issue with \(displayAuthorName).")
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        toggleFollow()
                    } label: {
                        Label(isFollowing ? "Unfollow" : "Follow", systemImage: isFollowing ? "person.badge.minus" : "person.badge.plus")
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
            Group {
                if let avatarURL = resolvedAvatarURL {
                    FixedAspectImage(
                        url: avatarURL,
                        aspectRatio: 1,
                        cornerRadius: 22
                    ) {
                        SourceFaviconView(
                            domain: primaryDomain,
                            fallbackTitle: displayAuthorName,
                            size: 82,
                            cornerRadius: 22
                        )
                    } failure: {
                        SourceFaviconView(
                            domain: primaryDomain,
                            fallbackTitle: displayAuthorName,
                            size: 82,
                            cornerRadius: 22
                        )
                    }
                    .frame(width: 82, height: 82)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 0.5)
                    )
                } else {
                    SourceFaviconView(
                        domain: primaryDomain,
                        fallbackTitle: displayAuthorName,
                        size: 82,
                        cornerRadius: 22
                    )
                }
            }

            VStack(spacing: 4) {
                Text(displayAuthorName)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                if !normalizedDomain.isEmpty {
                    Text(normalizedDomain)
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
                Text(isFollowing ? "Following" : "Follow")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(foreground)
                    .padding(.leading, 20)
                    .padding(.trailing, 14)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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

        if isFollowing {
            pillContent
                .readerPodGlassCapsule(prominent: false)
        } else {
            pillContent
                .background(Color.primary, in: Capsule())
        }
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
            VStack(spacing: 14) {
                Text(feedErrorMessage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                Button {
                    Task {
                        await loadAuthorProfileAndFeed(forceRefresh: true)
                    }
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
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else if combinedEssays.isEmpty {
            Text("No articles found yet for \(displayAuthorName).")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
        } else {
            LazyVStack(alignment: .leading, spacing: 20) {
                if isLoadingFeed {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Checking for latest articles…")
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
                                .readerPodGlassCapsule(prominent: false)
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
                        if !normalizedDomain.isEmpty && Self.cleanDomain(essay.sourceDomain) == normalizedDomain {
                            return resolvedAvatarURL
                        }
                        return nil
                    }()
                    Button {
                        pushedArticle = saveEssay(essay)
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
                                HStack(alignment: .top, spacing: 6) {
                                    Text(essay.title)
                                        .font(.headline.weight(.bold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)

                                    if isSaved {
                                        Spacer(minLength: 4)
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .accessibilityLabel("Saved in Queue")
                                    }
                                }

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
                    .contextMenu {
                        Button {
                            let alreadySaved = store.isDiscoverCardSaved(essay)
                            _ = saveEssay(essay)
                            showToast(alreadySaved ? "Already in your Queue" : "Saved to your Queue")
                        } label: {
                            Label(
                                isSaved ? "In Queue" : "Save to Queue",
                                systemImage: isSaved ? "checkmark.circle" : "bookmark"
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
        isLoadingFeed = true
        feedErrorMessage = nil
        defer { isLoadingFeed = false }

        var profile = AuthorDirectory.profile(forAuthorName: authorName)
            ?? (primaryDomain.isEmpty ? nil : AuthorDirectory.profile(forDomain: primaryDomain))
        resolvedProfile = profile

        let initialDomain = Self.cleanDomain(profile?.domain ?? primaryDomain)
        let needsRemoteResolve = forceRefresh
            || profile == nil
            || profile?.avatarURL == nil
            || (profile?.articles.isEmpty ?? true)

        if needsRemoteResolve && !initialDomain.isEmpty {
            let trimmedAuthor = authorName.trimmingCharacters(in: .whitespacesAndNewlines)
            let authorHint = (trimmedAuthor.contains(".") && !trimmedAuthor.contains(" ")) ? nil : trimmedAuthor
            if let remote = await AuthorDirectory.resolveRemote(
                domain: initialDomain,
                sampleTitle: authorHint,
                refresh: forceRefresh
            ) {
                profile = remote
                resolvedProfile = remote
            }
        }

        notificationsEnabled = UserDefaults.standard.bool(forKey: notificationDefaultsKey)

        let targetAuthor = profile?.displayName ?? authorName
        let fallbackDomain = Self.cleanDomain(profile?.domain ?? primaryDomain)

        // Immediately hydrate articles resolved by the Edge worker (HTML index / Google News RSS fallback)
        if let resolvedArticles = profile?.articles, !resolvedArticles.isEmpty {
            liveEssays = resolvedArticles.enumerated().map { idx, article in
                Self.makeDiscoverCard(
                    from: article,
                    index: idx,
                    fallbackAuthor: targetAuthor,
                    fallbackDomain: fallbackDomain
                )
            }
            feedErrorMessage = nil
        }

        var candidateStrings: [String] = []
        if let profileFeed = profile?.feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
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
                    let htmlCards = try await Self.fetchHTMLEssayIndex(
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
                let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: feedURL.absoluteString, maxEntries: 20)
                if !parsed.entries.isEmpty {
                    let mapped = parsed.entries.enumerated().map { idx, entry in
                        Self.makeDiscoverCard(
                            from: entry,
                            index: idx,
                            fallbackAuthor: targetAuthor,
                            fallbackDomain: fallbackDomain
                        )
                    }
                    liveEssays = mapped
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
        fallbackDomain: String
    ) -> DiscoverCardItem {
        let entryDomain: String = {
            if let url = URL(string: article.url), let host = url.host, !host.isEmpty {
                return cleanDomain(host)
            }
            return fallbackDomain
        }()

        let entrySource: String = {
            if let raw = article.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            return fallbackAuthor
        }()

        let parsedDate: Date = {
            guard let raw = article.publishedAt?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                return .distantPast
            }
            if let fractional = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw) {
                return fractional
            }
            if let standard = try? Date.ISO8601FormatStyle().parse(raw) {
                return standard
            }
            return .distantPast
        }()

        let stableID = article.url.isEmpty ? "resolved-\(fallbackDomain)-\(index)" : "resolved-\(article.url)"

        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: article.url,
            sourceName: entrySource,
            sourceDomain: entryDomain,
            authors: [fallbackAuthor],
            title: article.title,
            summary: article.summary ?? "",
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: 8,
            coverImageURL: nil,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From \(fallbackAuthor)",
            publishedAt: parsedDate,
            blocks: []
        )
    }

    private static func fetchHTMLEssayIndex(
        url: URL,
        fallbackAuthor: String,
        fallbackDomain: String
    ) async throws -> [DiscoverCardItem] {
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("ReaderPod/1.0 (+https://getreaderpod.app)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw RSSFeedFetcherError.parseFailed("Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            throw RSSFeedFetcherError.httpError(http.statusCode)
        }
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw RSSFeedFetcherError.parseFailed("Unable to decode HTML")
        }

        let pattern = #"<a\s+href="([a-zA-Z0-9_-]+\.html)"[^>]*>([^<]{4,120})</a>"#
        guard let regex = try? Regex(pattern).ignoresCase() else {
            return []
        }
        let matches = html.matches(of: regex)
        let skipFiles: Set<String> = ["index.html", "articles.html", "rss.html", "bio.html", "faq.html", "books.html", "lisp.html", "arc.html", "bel.html", "quotes.html", "info.html", "ind.html"]

        var results: [DiscoverCardItem] = []
        var seenHrefs = Set<String>()
        for match in matches {
            guard match.output.count >= 3,
                  let hrefSubstring = match.output[1].substring,
                  let titleSubstring = match.output[2].substring else {
                continue
            }
            let href = String(hrefSubstring)
            let lowerHref = href.lowercased()
            if skipFiles.contains(lowerHref) || seenHrefs.contains(lowerHref) { continue }
            let rawTitle = String(titleSubstring).trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawTitle.count >= 4,
                  let absoluteURL = URL(string: href, relativeTo: url)?.absoluteURL else {
                continue
            }
            seenHrefs.insert(lowerHref)
            let urlString = absoluteURL.absoluteString
            results.append(
                DiscoverCardItem(
                    id: "html-\(urlString)",
                    articleID: "html-\(urlString)",
                    canonicalURL: urlString,
                    sourceName: fallbackAuthor,
                    sourceDomain: fallbackDomain,
                    authors: [fallbackAuthor],
                    title: rawTitle,
                    summary: "",
                    detectedLanguage: "en",
                    translatedTitle: nil,
                    translatedSummary: nil,
                    readingTimeMinutes: 8,
                    coverImageURL: nil,
                    editorialTone: .slate,
                    topics: [],
                    reasonKind: .favoriteAuthor,
                    reasonLabel: "From \(fallbackAuthor)",
                    publishedAt: .distantPast,
                    blocks: []
                )
            )
            if results.count >= 20 { break }
        }
        return results
    }

    private static func makeDiscoverCard(
        from entry: RSSFeedEntry,
        index: Int,
        fallbackAuthor: String,
        fallbackDomain: String
    ) -> DiscoverCardItem {
        let entryDomain: String = {
            if let url = URL(string: entry.link), let host = url.host, !host.isEmpty {
                return cleanDomain(host)
            }
            return fallbackDomain
        }()

        let entryAuthor: String = {
            if let raw = entry.author?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            return fallbackAuthor
        }()

        let paragraphTexts = entry.paragraphs.isEmpty
            ? (entry.summary.isEmpty ? [] : [entry.summary])
            : entry.paragraphs

        let blocks = paragraphTexts.enumerated().map { offset, text in
            ContentBlock(
                locatorID: "rss-\(index)-p-\(offset)",
                position: offset,
                blockType: "paragraph",
                plainText: text
            )
        }

        let wordCount = paragraphTexts
            .joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .count
        let readingMinutes = max(1, min(60, Int(ceil(Double(max(wordCount, 220)) / 220.0))))

        let stableID = entry.link.isEmpty ? "rss-\(fallbackDomain)-\(index)" : "rss-\(entry.link)"

        return DiscoverCardItem(
            id: stableID,
            articleID: stableID,
            canonicalURL: entry.link,
            sourceName: entryAuthor,
            sourceDomain: entryDomain,
            authors: [entryAuthor],
            title: entry.title,
            summary: entry.summary,
            detectedLanguage: "en",
            translatedTitle: nil,
            translatedSummary: nil,
            readingTimeMinutes: readingMinutes,
            coverImageURL: nil,
            editorialTone: .slate,
            topics: [],
            reasonKind: .favoriteAuthor,
            reasonLabel: "From \(entryAuthor)",
            publishedAt: entry.publishedAt ?? .distantPast,
            blocks: blocks
        )
    }

    private func saveEssay(_ essay: DiscoverCardItem) -> LibraryItemViewModel {
        var saved = store.saveDiscoverCard(essay)
        if essay.publishedAt == .distantPast,
           let itemIdx = store.items.firstIndex(where: { $0.id == saved.id }),
           store.items[itemIdx].publishedAt == .distantPast {
            store.items[itemIdx].publishedAt = nil
            saved.publishedAt = nil
        }
        return saved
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
        withAnimation(.snappy) {
            if let existing = existingSubscription {
                let priorNotifications = notificationsEnabled
                let priorFeedURL = existing.feedURL
                let priorTitle = existing.title
                store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                notificationsEnabled = false
                UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                showToast("Unfollowed \(displayAuthorName)", undoAction: {
                    if store.subscribeFeed(urlString: priorFeedURL, title: priorTitle) {
                        notificationsEnabled = priorNotifications
                        UserDefaults.standard.set(priorNotifications, forKey: notificationDefaultsKey)
                    }
                })
            } else if let feedURL = resolvedFeedURL,
                      store.subscribeFeed(urlString: feedURL, title: displayAuthorName) {
                showToast("Following \(displayAuthorName)")
            } else {
                showToast(
                    "No feed URL available for \(displayAuthorName)",
                    systemImage: "exclamationmark.triangle.fill"
                )
            }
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
            showToast(
                "No feed URL available for \(displayAuthorName)",
                systemImage: "exclamationmark.triangle.fill"
            )
            return
        }

        Task { @MainActor in
            do {
                let granted = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                if granted {
                    var didAutoFollow = false
                    if !isFollowing, let feedURL = resolvedFeedURL {
                        didAutoFollow = store.subscribeFeed(urlString: feedURL, title: displayAuthorName)
                    }
                    if !isFollowing && !didAutoFollow {
                        notificationsEnabled = false
                        UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                        showToast(
                            "Couldn't follow \(displayAuthorName) to enable notifications",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        return
                    }
                    notificationsEnabled = true
                    UserDefaults.standard.set(true, forKey: notificationDefaultsKey)
                    showToast(didAutoFollow ? "Following & notifications turned on" : "Notifications turned on")
                } else {
                    notificationsEnabled = false
                    UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                    isPresentingNotificationDeniedAlert = true
                }
            } catch {
                notificationsEnabled = false
                UserDefaults.standard.set(false, forKey: notificationDefaultsKey)
                isPresentingNotificationDeniedAlert = true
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
        guard let mailURL = components.url else {
            isPresentingMailFallbackAlert = true
            return
        }
        openURL(mailURL) { accepted in
            if !accepted {
                isPresentingMailFallbackAlert = true
            }
        }
    }

    private func showToast(
        _ message: String,
        systemImage: String? = "checkmark.circle.fill",
        undoAction: (() -> Void)? = nil
    ) {
        withAnimation(.snappy) {
            toastMessage = message
            toastSystemImage = systemImage
            toastUndoAction = undoAction
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(undoAction != nil ? 3500 : 2500))
            if toastMessage == message {
                withAnimation(.snappy) {
                    toastMessage = nil
                    toastUndoAction = nil
                }
            }
        }
    }
}

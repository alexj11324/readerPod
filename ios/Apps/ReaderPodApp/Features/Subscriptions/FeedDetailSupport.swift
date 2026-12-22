import Foundation
import ReaderPodCore
import SwiftUI

struct SoftBlueFollowPill: View {
    let isFollowing: Bool
    var isLoading: Bool = false

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .tint(Color(uiColor: .systemBackground))
            } else {
                Text(isFollowing ? "Following" : "Follow")
                    .font(.subheadline.weight(.semibold))
            }
        }
        .foregroundStyle(isFollowing ? Color.primary : Color(uiColor: .systemBackground))
        .padding(.horizontal, 16)
        .frame(minWidth: 82)
        .frame(height: 36)
        .background(isFollowing ? Color(.tertiarySystemFill) : Color.primary, in: Capsule())
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

enum FeedURLMatcher {
    static func normalize(_ urlString: String) -> String {
        CanonicalURLNormalizer.normalizedKey(urlString)
    }

    /// Defensively collapses duplicate public library items sharing the same canonical URL key
    /// or `(domain, normalizedTitle)` key within the 7-day publication window so `FeedDetailView`
    /// never renders side-by-side duplicates while preserving Zone C/imported items and distinct
    /// recurring series posts published weeks apart.
    static func deduplicatedMatchingItems(_ items: [LibraryItemViewModel]) -> [LibraryItemViewModel] {
        guard items.count > 1 else { return items }

        func richness(_ item: LibraryItemViewModel) -> (Int, Int, Int, Int, Double, TimeInterval) {
            let isVerifiedFull = (item.bodyCompleteness == .full && !item.blocks.isEmpty) ? 1 : 0
            let totalChars = item.blocks.reduce(0) { $0 + $1.plainText.count }
            return (
                isVerifiedFull,
                item.blocks.count,
                totalChars,
                item.estimatedMinutes,
                item.progressRatio,
                (item.publishedAt ?? item.savedAt).timeIntervalSince1970
            )
        }

        var kept: [LibraryItemViewModel] = []
        kept.reserveCapacity(items.count)
        var urlIndex: [String: Int] = [:]
        var titleIndices: [String: [Int]] = [:]

        for candidate in items {
            if ReaderPodAppStore.isProtectedPrivateOrAuthorizedItem(candidate) {
                kept.append(candidate)
                continue
            }
            let urlKey = CanonicalURLNormalizer.normalizedKey(candidate.canonicalURL)
            let titleKey = ReaderPodAppStore.normalizedTitleDedupKey(
                title: candidate.title,
                domain: candidate.sourceDomain,
                sourceType: candidate.sourceType
            )
            let urlMatchIdx = !urlKey.isEmpty ? urlIndex[urlKey] : nil
            let titleMatchIdx: Int? = titleKey.flatMap { key in
                titleIndices[key]?.first(where: { idx in
                    let existing = kept[idx]
                    return ReaderPodAppStore.areDatesWithinTitleDedupWindow(
                        lhsPublishedAt: candidate.publishedAt,
                        lhsFallbackDate: candidate.savedAt,
                        rhsPublishedAt: existing.publishedAt,
                        rhsFallbackDate: existing.savedAt
                    )
                })
            }
            if let idx = urlMatchIdx ?? titleMatchIdx {
                if richness(candidate) > richness(kept[idx]) {
                    kept[idx] = candidate
                }
                if !urlKey.isEmpty { urlIndex[urlKey] = idx }
                if let titleKey, !(titleIndices[titleKey]?.contains(idx) ?? false) {
                    titleIndices[titleKey, default: []].append(idx)
                }
            } else {
                let newIdx = kept.count
                kept.append(candidate)
                if !urlKey.isEmpty { urlIndex[urlKey] = newIdx }
                if let titleKey { titleIndices[titleKey, default: []].append(newIdx) }
            }
        }
        return kept
    }

    static func deduplicatedPreviewEntries(
        _ previewEntries: [RSSFeedEntry],
        excluding matched: [LibraryItemViewModel],
        targetDomain: String
    ) -> [RSSFeedEntry] {
        var seenURLs = Set(matched.map { CanonicalURLNormalizer.normalizedKey($0.canonicalURL) }.filter { !$0.isEmpty })
        var seenDatesByTitleKey: [String: [Date]] = [:]
        for item in matched {
            if let key = ReaderPodAppStore.normalizedTitleDedupKey(
                title: item.title,
                domain: item.sourceDomain,
                sourceType: item.sourceType
            ) {
                seenDatesByTitleKey[key, default: []].append(item.publishedAt ?? item.savedAt)
            }
        }

        let sorted = previewEntries.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        var result: [RSSFeedEntry] = []
        result.reserveCapacity(sorted.count)
        for entry in sorted {
            let normLink = CanonicalURLNormalizer.normalizedKey(entry.link)
            if !normLink.isEmpty && seenURLs.contains(normLink) { continue }

            let entryDomain = URL(string: entry.link)?.host.map(FeedURLMatcher.normalizeDomain) ?? targetDomain
            let normTitleKey = ReaderPodAppStore.normalizedTitleDedupKey(
                title: entry.title,
                domain: entryDomain,
                sourceType: .web
            )
            // Never deduplicate short titles below `normalizedTitleDedupKey`'s threshold, and require
            // publication-date proximity (7-day window) before collapsing title-only matches with distinct URLs.
            if let normTitleKey,
               let entryDate = entry.publishedAt,
               let priorDates = seenDatesByTitleKey[normTitleKey],
               priorDates.contains(where: {
                   ReaderPodAppStore.areDatesWithinTitleDedupWindow(
                       lhsPublishedAt: entryDate,
                       rhsPublishedAt: $0
                   )
               }) {
                continue
            }

            if !normLink.isEmpty { seenURLs.insert(normLink) }
            if let normTitleKey, let entryDate = entry.publishedAt {
                seenDatesByTitleKey[normTitleKey, default: []].append(entryDate)
            }
            result.append(entry)
        }
        return result
    }

    static func normalizeDomain(_ domain: String) -> String {
        AuthorIdentityMatcher.normalizedDomain(from: domain)
    }

    static func isMultiAuthorFeedURL(_ feedURL: String) -> Bool {
        let lower = feedURL.lowercased()
        return lower.contains("/author/")
            || lower.contains("/authors/")
            || lower.contains("/profile/")
            || lower.contains("/column/")
    }

    static func isMultiAuthorSource(domain: String, feedURL: String, title: String = "") -> Bool {
        if isMultiAuthorFeedURL(feedURL) || AuthorIdentityMatcher.isSharedHostingDomain(domain) {
            return true
        }
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return !AuthorIdentityMatcher.authorMatchesSiteDomain(authorName: title, domain: domain)
        }
        return false
    }

    static func authorSlug(from feedURL: String) -> String? {
        guard let url = URL(string: feedURL) else { return nil }
        let components = url.pathComponents
            .map { $0.lowercased() }
            .filter { $0 != "/" && !$0.isEmpty }
        if let idx = components.firstIndex(of: "author"), idx + 1 < components.count {
            return components[idx + 1]
        }
        if let idx = components.firstIndex(of: "column"), idx + 1 < components.count {
            return components[idx + 1]
        }
        return nil
    }
}

// MARK: - FeedSubscriptionArticleMatcher App Bridges & Unified FeedDetail List Builder

extension FeedMatchArticleCandidate {
    init(item: LibraryItemViewModel) {
        self.init(
            canonicalURL: item.canonicalURL,
            sourceDomain: item.sourceDomain,
            title: item.title,
            authors: item.authors,
            authorsDisplay: item.authorsDisplay,
            authorID: item.authorID,
            sourceType: item.sourceType,
            publishedAt: item.publishedAt,
            savedAt: item.savedAt,
            isEmailNewsletter: ReaderPodAppStore.isEmailNewsletterItem(item),
            isLocalFileImport: item.savedVia == .fileImport
        )
    }
}

extension FeedSubscriptionMatchTarget {
    init(subscription: FeedSubscriptionItem) {
        self.init(
            sourceKind: subscription.sourceKind,
            feedURL: subscription.feedURL,
            siteDomain: subscription.siteDomain,
            title: subscription.title,
            authorID: subscription.authorID
        )
    }
}

extension LiveFeedMembershipIndex {
    init(previewEntries: [RSSFeedEntry], fallbackDomain: String) {
        self.init(
            entries: previewEntries.map {
                LiveFeedEntryDescriptor(link: $0.link, title: $0.title, publishedAt: $0.publishedAt)
            },
            fallbackDomain: fallbackDomain,
            sourceType: .web
        )
    }
}

enum FeedDetailArticleRow: Identifiable, Equatable {
    case libraryItem(LibraryItemViewModel, sortDate: Date)
    case previewEntry(id: String, index: Int, entry: RSSFeedEntry, sortDate: Date)

    var id: String {
        switch self {
        case .libraryItem(let item, _):
            return "library:\(item.id)"
        case .previewEntry(let id, _, _, _):
            return "preview:\(id)"
        }
    }

    var sortDate: Date {
        switch self {
        case .libraryItem(_, let sortDate), .previewEntry(_, _, _, let sortDate):
            return sortDate
        }
    }

    var title: String {
        switch self {
        case .libraryItem(let item, _):
            return item.title
        case .previewEntry(_, _, let entry, _):
            return entry.title
        }
    }

    var hydratedLibraryItem: LibraryItemViewModel? {
        switch self {
        case .libraryItem(let item, _):
            return item
        case .previewEntry:
            return nil
        }
    }

    var previewFeedEntry: RSSFeedEntry? {
        switch self {
        case .libraryItem:
            return nil
        case .previewEntry(_, _, let entry, _):
            return entry
        }
    }
}

struct FeedDetailArticleListResult: Equatable {
    let rows: [FeedDetailArticleRow]
    let matchedLibraryItems: [LibraryItemViewModel]
}

enum FeedDetailArticleListBuilder {
    /// Builds a single unified, chronologically sorted (`newest-first`) article list for `FeedDetailView`.
    ///
    /// - Offline / loading (`previewEntries.isEmpty`): immediately returns matched library items from
    ///   `FeedSubscriptionArticleMatcher` sorted newest-first so there is zero blank flash.
    /// - Loaded `rsshub://` routes: treats live `previewEntries` as authoritative for that route,
    ///   hydrating each entry with its matching `LibraryItemViewModel` if present in the library
    ///   without dumping unrelated domain items on top.
    /// - Loaded standard HTTP(S) feeds: merges hydrated live entries + remaining matched library items
    ///   into ONE deduplicated, newest-first list so brand-new live posts always appear at the top.
    static func build(
        target: FeedSubscriptionMatchTarget,
        libraryItems: [LibraryItemViewModel],
        previewEntries: [RSSFeedEntry]
    ) -> FeedDetailArticleListResult {
        let targetDomain = FeedSubscriptionArticleMatcher.resolvedTargetDomain(for: target)
        let liveIndex = LiveFeedMembershipIndex(
            previewEntries: previewEntries,
            fallbackDomain: targetDomain
        )

        let rawMatched = libraryItems.filter { item in
            FeedSubscriptionArticleMatcher.matches(
                article: FeedMatchArticleCandidate(item: item),
                target: target,
                liveEntries: liveIndex
            )
        }
        .sorted { ($0.publishedAt ?? $0.savedAt) > ($1.publishedAt ?? $1.savedAt) }

        let matched = FeedURLMatcher.deduplicatedMatchingItems(rawMatched)

        guard !previewEntries.isEmpty else {
            let offlineRows = matched.map { item in
                FeedDetailArticleRow.libraryItem(item, sortDate: item.publishedAt ?? item.savedAt)
            }
            return FeedDetailArticleListResult(rows: offlineRows, matchedLibraryItems: matched)
        }

        // Index matched library items for O(1) hydration by canonical URL key or 7-day-window title key.
        var libraryIndicesByURL: [String: [Int]] = [:]
        var libraryIndicesByTitle: [String: [Int]] = [:]
        for (idx, item) in matched.enumerated() {
            let urlKey = CanonicalURLNormalizer.normalizedKey(item.canonicalURL)
            if !urlKey.isEmpty {
                libraryIndicesByURL[urlKey, default: []].append(idx)
            }
            if !ReaderPodAppStore.isProtectedPrivateOrAuthorizedItem(item),
               let titleKey = FeedSubscriptionArticleMatcher.normalizedTitleKey(
                   title: item.title,
                   domain: item.sourceDomain.isEmpty ? item.canonicalURL : item.sourceDomain,
                   sourceType: item.sourceType
               ) {
                libraryIndicesByTitle[titleKey, default: []].append(idx)
            }
        }

        let indexedPreviews = previewEntries.enumerated().sorted { lhs, rhs in
            let ld = lhs.element.publishedAt ?? .distantPast
            let rd = rhs.element.publishedAt ?? .distantPast
            if ld != rd { return ld > rd }
            return lhs.offset < rhs.offset
        }

        var consumedLibraryIndices: Set<Int> = []
        var seenPreviewURLs: Set<String> = []
        var seenPreviewTitleDates: [String: [Date]] = [:]
        var seenRowIDs: Set<String> = []

        struct RankedRow {
            let row: FeedDetailArticleRow
            let isLiveEntry: Bool
            let originalOrder: Int
        }

        var rankedRows: [RankedRow] = []
        rankedRows.reserveCapacity(indexedPreviews.count + matched.count)

        for (origIdx, entry) in indexedPreviews {
            let normLink = CanonicalURLNormalizer.normalizedKey(entry.link)
            if !normLink.isEmpty && seenPreviewURLs.contains(normLink) {
                continue
            }

            let entryHostDomain = AuthorIdentityMatcher.normalizedDomain(from: entry.link)
            let entryDomain = entryHostDomain.isEmpty ? targetDomain : entryHostDomain
            let normTitleKey = FeedSubscriptionArticleMatcher.normalizedTitleKey(
                title: entry.title,
                domain: entryDomain,
                sourceType: .web
            )
            if let normTitleKey,
               let entryDate = entry.publishedAt,
               let priorDates = seenPreviewTitleDates[normTitleKey],
               priorDates.contains(where: {
                   FeedSubscriptionArticleMatcher.areDatesWithinTitleWindow(
                       lhsPublishedAt: entryDate,
                       rhsPublishedAt: $0
                   )
               }) {
                continue
            }

            if !normLink.isEmpty {
                seenPreviewURLs.insert(normLink)
            }
            if let normTitleKey, let entryDate = entry.publishedAt {
                seenPreviewTitleDates[normTitleKey, default: []].append(entryDate)
            }

            let matchedLibIdx: Int? = {
                if !normLink.isEmpty,
                   let idx = libraryIndicesByURL[normLink]?.first(where: { !consumedLibraryIndices.contains($0) }) {
                    return idx
                }
                if let normTitleKey,
                   let entryDate = entry.publishedAt,
                   let idx = libraryIndicesByTitle[normTitleKey]?.first(where: { candidateIdx in
                       guard !consumedLibraryIndices.contains(candidateIdx) else { return false }
                       let item = matched[candidateIdx]
                       return FeedSubscriptionArticleMatcher.areDatesWithinTitleWindow(
                           lhsPublishedAt: entryDate,
                           rhsPublishedAt: item.publishedAt,
                           rhsFallbackDate: item.savedAt
                       )
                   }) {
                    return idx
                }
                return nil
            }()

            if let libIdx = matchedLibIdx {
                consumedLibraryIndices.insert(libIdx)
                let item = matched[libIdx]
                let sortDate = entry.publishedAt ?? item.publishedAt ?? item.savedAt
                rankedRows.append(
                    RankedRow(
                        row: .libraryItem(item, sortDate: sortDate),
                        isLiveEntry: true,
                        originalOrder: rankedRows.count
                    )
                )
            } else {
                let baseID = entry.link.isEmpty ? "preview-\(targetDomain)-\(entry.title)-\(origIdx)" : entry.link
                let uniqueID = seenRowIDs.insert(baseID).inserted ? baseID : "\(baseID)#\(origIdx)"
                rankedRows.append(
                    RankedRow(
                        row: .previewEntry(
                            id: uniqueID,
                            index: origIdx,
                            entry: entry,
                            sortDate: entry.publishedAt ?? .distantPast
                        ),
                        isLiveEntry: true,
                        originalOrder: rankedRows.count
                    )
                )
            }
        }

        // For `rsshub://` routes, live previewEntries define authoritative route membership.
        // For standard HTTP(S) feeds, merge remaining matched library items chronologically.
        if !FeedURLValidator.isRssHubScheme(target.feedURL) {
            for (idx, item) in matched.enumerated() where !consumedLibraryIndices.contains(idx) {
                rankedRows.append(
                    RankedRow(
                        row: .libraryItem(item, sortDate: item.publishedAt ?? item.savedAt),
                        isLiveEntry: false,
                        originalOrder: rankedRows.count
                    )
                )
            }
        }

        rankedRows.sort { lhs, rhs in
            if lhs.row.sortDate != rhs.row.sortDate {
                return lhs.row.sortDate > rhs.row.sortDate
            }
            if lhs.isLiveEntry != rhs.isLiveEntry {
                return lhs.isLiveEntry
            }
            return lhs.originalOrder < rhs.originalOrder
        }

        return FeedDetailArticleListResult(
            rows: rankedRows.map(\.row),
            matchedLibraryItems: matched
        )
    }

    /// Resolves the best article thumbnail URL for a live preview row (`coverImageURL`, then first
    /// `cover` or `image` block `mediaRef`), rejecting non-HTTP(S) and wrapper app-icon URLs.
    static func resolvedPreviewThumbnailURL(for entry: RSSFeedEntry) -> URL? {
        if let rawCover = entry.coverImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           let url = validHTTPURL(from: rawCover),
           !LiveWebArticleExtractor.isWrapperAppIconURL(url) {
            return url
        }
        for block in entry.blocks where block.blockType == "cover" || block.blockType == "image" {
            if let rawRef = block.mediaRef?.trimmingCharacters(in: .whitespacesAndNewlines),
               let url = validHTTPURL(from: rawRef),
               !LiveWebArticleExtractor.isWrapperAppIconURL(url) {
                return url
            }
        }
        return nil
    }

    /// Derives the D9-compliant origin `Referer` URL for loading a preview entry's thumbnail image.
    static func previewImageRefererURL(for entry: RSSFeedEntry, fallbackFeedURL: String) -> URL? {
        if let articleReferer = ImageRefererPolicy.originReferer(forArticleURLString: entry.link) {
            return articleReferer
        }
        if let rssHubOrigin = FeedURLValidator.upstreamSiteURL(forRssHubRoute: fallbackFeedURL) {
            return ImageRefererPolicy.originReferer(forArticleURL: rssHubOrigin)
        }
        return ImageRefererPolicy.originReferer(forArticleURLString: fallbackFeedURL)
    }

    private static func validHTTPURL(from raw: String) -> URL? {
        guard !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }
}

/// Rich live feed preview row displaying article cover/inline artwork with D9 hotlink Referer
/// and 4-Class Image Separation fallback when cover artwork is unavailable.
struct FeedDetailPreviewEntryRow: View {
    let entry: RSSFeedEntry
    let targetDomain: String
    let effectiveTitle: String
    let effectiveFeedURL: String
    let sourceKind: FollowedSourceKind
    let authorID: String?
    let directoryIconURL: URL?
    let metadataLine: String
    let isSaved: Bool
    let onOpen: () -> Void
    let onToggleSave: () -> Void

    private var resolvedDomain: String {
        let entryHostDomain = AuthorIdentityMatcher.normalizedDomain(from: entry.link)
        return entryHostDomain.isEmpty ? targetDomain : entryHostDomain
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onOpen) {
                HStack(alignment: .top, spacing: 12) {
                    leadingArtwork
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title)
                            .font(DesignTokens.Typography.cardTitle)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if !entry.summary.isEmpty {
                            Text(entry.summary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        if !metadataLine.isEmpty {
                            Text(metadataLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 2)
                .frame(minHeight: 44, alignment: .top)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onToggleSave) {
                Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSaved ? .primary : .secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSaved ? "Remove \(entry.title) from Queue" : "Save \(entry.title) to Queue")
        }
    }

    @ViewBuilder
    private var leadingArtwork: some View {
        if let thumbURL = FeedDetailArticleListBuilder.resolvedPreviewThumbnailURL(for: entry) {
            // Respect 4-Class Image Separation: only `.feed` falls back to publisher favicon on image failure;
            // `.writer` and `.newsletter` stay neutral (matching `EntityLeadingArtworkView.articleArtwork`).
            let fallbackDomain = sourceKind == .feed ? resolvedDomain : ""
            let fallbackTitle = sourceKind == .feed ? effectiveTitle : ""
            SourceFaviconView(
                domain: fallbackDomain,
                fallbackTitle: fallbackTitle,
                artworkURL: thumbURL,
                artworkRefererURL: FeedDetailArticleListBuilder.previewImageRefererURL(
                    for: entry,
                    fallbackFeedURL: effectiveFeedURL
                ),
                size: 40,
                cornerRadius: 10,
                isCircular: false,
                preferSiteIconOnly: false
            )
            .padding(.top, 2)
        } else {
            switch sourceKind {
            case .writer:
                AuthorPortraitAvatarView(
                    authorName: effectiveTitle,
                    domain: resolvedDomain,
                    avatarURL: directoryIconURL,
                    authorID: authorID,
                    allowPersonalSiteIconFallback: true,
                    feedURL: effectiveFeedURL,
                    size: 40,
                    cornerRadius: 20,
                    isCircular: true
                )
                .padding(.top, 2)
            case .newsletter:
                NewsletterSenderBadgeView(
                    senderName: effectiveTitle,
                    domain: resolvedDomain,
                    iconURL: directoryIconURL,
                    size: 40,
                    cornerRadius: 10
                )
                .padding(.top, 2)
            case .feed:
                SourceFaviconView(
                    domain: resolvedDomain,
                    fallbackTitle: effectiveTitle,
                    artworkURL: directoryIconURL,
                    size: 40,
                    cornerRadius: 10,
                    isCircular: false,
                    preferSiteIconOnly: directoryIconURL == nil
                )
                .padding(.top, 2)
            }
        }
    }
}

struct FeedDetailErrorBanner: View {
    let message: String
    let isRetrying: Bool
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onRetry) {
                Text(isRetrying ? "Retrying…" : "Retry")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 36)
                    .background(Color(.tertiarySystemFill), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRetrying)
            .opacity(isRetrying ? 0.6 : 1.0)
        }
        .padding(12)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
    }
}

// MARK: - Dynamic Writer Group Drill-Down List

struct WriterCategoryListView: View {
    let group: DynamicWriterGroup
    let rsshubEnabled: Bool
    @Bindable var store: ReaderPodAppStore
    let usesSplitDetailSelection: Bool
    let onToast: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var feedErrorAlertMessage: String?
    @State private var localToastMessage: String?
    @State private var localToastUndoAction: (() -> Void)?
    @State private var localToastDismissTask: Task<Void, Never>?

    init(
        group: DynamicWriterGroup,
        rsshubEnabled: Bool,
        store: ReaderPodAppStore,
        usesSplitDetailSelection: Bool = false,
        onToast: @escaping (String) -> Void
    ) {
        self.group = group
        self.rsshubEnabled = rsshubEnabled
        self.store = store
        self.usesSplitDetailSelection = usesSplitDetailSelection
        self.onToast = onToast
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical) {
                LazyVStack(spacing: 16) {
                    ForEach(group.writers) { writer in
                        let existing = store.matchingSubscription(for: writer)
                        let effectiveFeedURL = writer.effectiveFeedURL(rsshubEnabled: rsshubEnabled)

                        HStack(spacing: 12) {
                            NavigationLink {
                                AuthorDetailView(
                                    authorName: writer.title,
                                    sourceDomain: writer.siteDomain,
                                    authorID: writer.canonicalAuthorID,
                                    feedURLHint: effectiveFeedURL,
                                    store: store
                                )
                            } label: {
                                HStack(spacing: 12) {
                                    AuthorPortraitAvatarView(
                                        authorName: writer.title,
                                        domain: writer.siteDomain,
                                        avatarURL: writer.resolvedIconURL,
                                        authorID: writer.canonicalAuthorID,
                                        allowPersonalSiteIconFallback: true,
                                        feedURL: effectiveFeedURL,
                                        size: 44,
                                        cornerRadius: 22,
                                        isCircular: true
                                    )
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(writer.title)
                                            .font(DesignTokens.Typography.body.weight(.semibold))
                                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(writer.cleanDisplayDomain(rsshubEnabled: rsshubEnabled))
                                            .font(DesignTokens.Typography.caption)
                                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                        if let provenance = writer.provenanceMetadataLine {
                                            Text(provenance)
                                                .font(DesignTokens.Typography.caption)
                                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer(minLength: 8)

                            Button {
                                if let existing {
                                    store.unsubscribeFeed(existing.id, clearUnreadInbox: false)
                                    showLocalToast(String(localized: "Unfollowed \(writer.title)")) { store.restoreSubscription(existing) }
                                } else if store.subscribeFeed(
                                    urlString: effectiveFeedURL,
                                    title: writer.title,
                                    sourceKind: .writer,
                                    authorID: writer.canonicalAuthorID,
                                    authorAvatarURL: writer.resolvedIconURL?.absoluteString ?? AuthorAvatarCache.url(
                                        authorID: writer.canonicalAuthorID,
                                        authorName: writer.title,
                                        domain: writer.siteDomain
                                    )?.absoluteString,
                                    siteDomainOverride: writer.siteDomain,
                                    fallbackFeedURL: writer.fallbackFeedURL
                                ) {
                                    showLocalToast(String(localized: "Following \(writer.title)"))
                                } else {
                                    feedErrorAlertMessage = String(localized: "Couldn't subscribe to \"\(writer.title)\". Please verify the feed URL and try again.")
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
                .padding(.bottom, 72)
            }
            .readerPodSoftScrollEdges()
            .background(ReaderPodPalette.surfaceBackground(for: colorScheme).ignoresSafeArea())

            if let localToastMessage {
                DiscoverDarkToastBar(
                    message: localToastMessage,
                    undoTitle: localToastUndoAction != nil ? String(localized: "Undo") : nil,
                    onUndo: localToastUndoAction.map { undo in
                        {
                            self.localToastDismissTask?.cancel()
                            undo()
                            withAnimation(.easeInOut(duration: 0.2)) {
                                self.localToastMessage = nil
                                self.localToastUndoAction = nil
                            }
                        }
                    },
                    onDismiss: {
                        self.localToastDismissTask?.cancel()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            self.localToastMessage = nil
                            self.localToastUndoAction = nil
                        }
                    }
                )
                .padding(.horizontal, 16)
                .padding(.bottom, store.audioPlayer.hasActiveSession ? 84 : 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .navigationTitle(group.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)
        .task(id: group.id) {
            _ = await AuthorDirectory.hydrateWritersBatch(group.writers.prefix(25).map(\.writerBatchLookupItem))
        }
        .alert(
            "Unable to Follow Feed",
            isPresented: Binding(get: { feedErrorAlertMessage != nil }, set: { if !$0 { feedErrorAlertMessage = nil } })
        ) {
            Button("OK", role: .cancel) { feedErrorAlertMessage = nil }
        } message: {
            Text(feedErrorAlertMessage ?? "")
        }
    }

    private func showLocalToast(_ message: String, undoAction: (() -> Void)? = nil) {
        localToastDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            localToastMessage = message
            localToastUndoAction = undoAction
        }
        let duration: Duration = undoAction != nil ? .seconds(3.5) : .seconds(2.4)
        localToastDismissTask = Task { @MainActor in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                localToastMessage = nil
                localToastUndoAction = nil
            }
        }
    }
}

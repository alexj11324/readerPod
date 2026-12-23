import Foundation
import GRDB
import Observation
import ReaderPodCore
import SwiftUI

// MARK: - App Navigation & Display Preferences

public enum PrimaryDestination: String, CaseIterable, Identifiable, Hashable, Sendable {
    case discover
    case inbox
    case queue
    case search

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .discover: return String(localized: "Discover")
        case .inbox: return String(localized: "Feeds")
        case .queue: return String(localized: "Queue")
        case .search: return String(localized: "Search")
        }
    }

    public var systemImage: String {
        switch self {
        case .discover: return "safari"
        case .inbox: return "dot.radiowaves.up.forward"
        case .queue: return "list.bullet"
        case .search: return "magnifyingglass"
        }
    }
}

public enum SidebarDestination: Hashable, Identifiable, Sendable {
    case primary(PrimaryDestination)
    case notebook
    case archive
    case subscriptions

    public var id: String {
        switch self {
        case .primary(let dest): return "primary_\(dest.rawValue)"
        case .notebook: return "notebook"
        case .archive: return "archive"
        case .subscriptions: return "subscriptions"
        }
    }

    public var title: String {
        switch self {
        case .primary(let dest): return dest.title
        case .notebook: return String(localized: "Notebook")
        case .archive: return String(localized: "Archive")
        case .subscriptions: return String(localized: "Following")
        }
    }

    public var systemImage: String {
        switch self {
        case .primary(let dest): return dest.systemImage
        case .notebook: return "book.pages"
        case .archive: return "archivebox"
        case .subscriptions: return "person.2"
        }
    }
}

public enum ListPreviewStyle: String, CaseIterable, Identifiable, Sendable {
    case compact
    case summary

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .compact: return String(localized: "Compact")
        case .summary: return String(localized: "Summary")
        }
    }
}

public enum LibrarySortOption: String, CaseIterable, Identifiable, Sendable {
    case manual
    case dateAdded = "date_added"
    case length
    case publishDate = "publish_date"
    case shuffle

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .manual: return String(localized: "Manual")
        case .dateAdded: return String(localized: "Date Added")
        case .length: return String(localized: "Reading Time")
        case .publishDate: return String(localized: "Publish Date")
        case .shuffle: return String(localized: "Shuffle")
        }
    }

    public var activeChipLabel: String? {
        switch self {
        case .manual: return nil
        case .dateAdded: return String(localized: "Newest Added")
        case .length: return String(localized: "Shortest")
        case .publishDate: return String(localized: "Newest Published")
        case .shuffle: return String(localized: "Shuffled")
        }
    }
}

public enum ReadStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case unread
    case inProgress = "in_progress"
    case read

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .all: return String(localized: "All")
        case .unread: return String(localized: "Unread")
        case .inProgress: return String(localized: "In Progress")
        case .read: return String(localized: "Read")
        }
    }
}

public enum XSaveMode: String, CaseIterable, Identifiable, Sendable {
    case post
    case linkedArticle = "linked_article"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .post: return String(localized: "Save X Post / Thread")
        case .linkedArticle: return String(localized: "Follow & Save Linked Article")
        }
    }
}

public enum TranscriptSourceKind: String, Codable, Sendable {
    case manualCaption = "manual_caption"
    case autoCaption = "auto_caption"
    case rssTranscript = "rss_transcript"
    case authorizedProvider = "authorized_provider"
    case stt

    public var badgeLabel: String {
        switch self {
        case .manualCaption: return String(localized: "Manual Captions")
        case .autoCaption: return String(localized: "Auto Captions")
        case .rssTranscript: return String(localized: "Creator Transcript")
        case .authorizedProvider: return String(localized: "Authorized Transcript")
        case .stt: return String(localized: "AI Transcript")
        }
    }
}

public struct TranscriptMetadata: Equatable, Sendable {
    public let audioLanguage: String
    public let transcriptLanguage: String
    public let sourceKind: TranscriptSourceKind
    public let isTranslatedTrack: Bool

    public init(
        audioLanguage: String,
        transcriptLanguage: String,
        sourceKind: TranscriptSourceKind,
        isTranslatedTrack: Bool
    ) {
        self.audioLanguage = audioLanguage
        self.transcriptLanguage = transcriptLanguage
        self.sourceKind = sourceKind
        self.isTranslatedTrack = isTranslatedTrack
    }
}

// MARK: - App Library Item Model

public struct LibraryItemViewModel: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let articleID: String
    public var sourceType: SourceType
    public var canonicalURL: String
    public var sourceDomain: String
    public var title: String
    public var authors: [String]
    public var summary: String
    public var state: LibraryState
    public var queueOrder: Double
    public var isPinned: Bool
    public var isFavorite: Bool
    public var tags: [String]
    public var note: String
    public var accessState: AccessState
    public var fallbackReason: String?
    public var importStatus: String
    public var estimatedMinutes: Int
    public var publishedAt: Date?
    public var savedAt: Date
    public var progressLocatorID: String?
    public var progressRatio: Double
    public var blocks: [ContentBlock]
    public var transcriptMetadata: TranscriptMetadata?
    public var transcriptSegments: [TranscriptSegment]
    public var authorID: String? = nil
    public var authorAvatarURL: String? = nil
    public var originalURL: String? = nil
    public var savedVia: SavedVia = .manual
    public var bodyCompleteness: BodyCompleteness = .unknown
    public var contentVersion: Int = 1
    public var discoveryCoverURL: URL? = nil

    static func hasReadableWebBody(_ blocks: [ContentBlock]) -> Bool {
        blocks.contains {
            let text = $0.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            return ["paragraph", "blockquote", "list_item", "code", "table"].contains($0.blockType)
                && !text.isEmpty && !text.hasPrefix("Queued for extraction") && !text.hasPrefix("Extraction failed")
        }
    }

    func canReuseWebBody(for dto: LibraryItemDTO) -> Bool {
        guard id == dto.id, articleID == dto.articleID, sourceType == .web, savedVia == dto.savedVia,
              accessState == dto.article.accessState, Self.hasReadableWebBody(blocks) else { return false }
        return bodyCompleteness == .full || (bodyCompleteness == .partial && accessState == .paywallPreview)
    }

    mutating func keepPreviousWebBody(_ previous: LibraryItemViewModel?) {
        guard let previous, previous.id == id, previous.articleID == articleID,
              previous.sourceType == .web, previous.savedVia == savedVia, previous.accessState == accessState else {
            blocks = []
            bodyCompleteness = .unknown
            return
        }
        blocks = previous.blocks
        bodyCompleteness = previous.bodyCompleteness
        contentVersion = previous.contentVersion
    }

    public var isTranscriptItem: Bool {
        sourceType == .youtube || sourceType == .podcast || !transcriptSegments.isEmpty
    }

    public var appleNewsURL: URL? {
        for raw in [originalURL, canonicalURL].compactMap({ $0 }) {
            guard let url = URL(string: raw),
                  let host = url.host?.lowercased(),
                  host == "apple.news" || host.hasSuffix(".apple.news") else { continue }
            return url
        }
        return nil
    }

    /// Resolves the true underlying publisher domain (e.g. `wsj.com` instead of `apple.news`)
    /// so mastheads, brand icons, and handoff CTAs never stamp an aggregator wrapper onto a real publication.
    public var effectivePublisherDomain: String {
        let normalizedSource = LiveWebArticleExtractor.cleanPublisherHost(for: sourceDomain)
        if !LiveWebArticleExtractor.isAggregatorWrapperHost(normalizedSource) {
            return normalizedSource
        }
        if let canonicalHost = URL(string: canonicalURL)?.host {
            let cleanCanonical = LiveWebArticleExtractor.cleanPublisherHost(for: canonicalHost)
            if !cleanCanonical.isEmpty && !LiveWebArticleExtractor.isAggregatorWrapperHost(cleanCanonical) {
                return cleanCanonical
            }
        }
        for author in authors {
            if let resolved = LiveWebArticleExtractor.canonicalPublisherDomain(forDisplayName: author) {
                return resolved
            }
        }
        return normalizedSource
    }

    /// Resolves the human-readable publication name (e.g. `"The Wall Street Journal"`),
    /// preferring the verified underlying publisher over aggregator wrapper hosts like `apple.news`.
    public var effectivePublisherDisplayName: String {
        let domain = effectivePublisherDomain
        if !LiveWebArticleExtractor.isAggregatorWrapperHost(domain) {
            return LiveWebArticleExtractor.publisherDisplayName(for: domain)
        }
        if let firstAuthor = authors.first?.trimmingCharacters(in: .whitespacesAndNewlines),
           !firstAuthor.isEmpty,
           firstAuthor.caseInsensitiveCompare("Apple News") != .orderedSame {
            return firstAuthor
        }
        return LiveWebArticleExtractor.publisherDisplayName(for: domain)
    }

    public var authorsDisplay: String {
        authors.isEmpty ? sourceDomain : authors.joined(separator: ", ")
    }

    /// Authentic user-facing author/publisher label across Queue, Inbox, Search, Collections,
    /// and Reader headers — never falls back to raw wrapper hosts like `"apple.news"` or
    /// `"Apple News"` when `authors` is empty or holds wrapper boilerplate.
    public var effectiveBylineDisplay: String {
        let cleanAuthors = authors
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter {
                !$0.isEmpty
                    && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0)
                    && !LiveWebArticleExtractor.isAggregatorWrapperHost($0)
            }
        if !cleanAuthors.isEmpty {
            return cleanAuthors.joined(separator: ", ")
        }
        return effectivePublisherDisplayName
    }

    var readingLengthSortKey: Int { estimatedMinutes > 0 ? estimatedMinutes : .max }

    /// True when reading-time metadata should be displayed in list rows and accessibility labels.
    /// Hidden on paywalled handoff items holding fewer than 3 authentic prose blocks so `"1 min"`
    /// never misrepresents a full magazine or newspaper piece.
    public var shouldDisplayReadingTime: Bool {
        guard estimatedMinutes > 0 else { return false }
        guard accessState == .paywallPreview else { return true }
        let proseBlocks = blocks.filter {
            $0.blockType != "image"
                && $0.blockType != "video"
                && $0.blockType != "cover"
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }
        return proseBlocks.count >= 3
    }

    public var toLocalRecord: LocalLibraryRecord {
        LocalLibraryRecord(
            id: id,
            articleID: articleID,
            sourceType: sourceType.rawValue,
            canonicalURL: canonicalURL,
            sourceDomain: sourceDomain,
            title: title,
            authorsText: authors.joined(separator: ", "),
            state: state.rawValue,
            queueOrder: queueOrder,
            isPinned: isPinned,
            isFavorite: isFavorite,
            tagsText: tags.joined(separator: " "),
            tagsJSON: LocalLibraryRecord.encodeTagsJSON(tags),
            note: note,
            accessState: accessState.rawValue,
            fallbackReason: fallbackReason,
            progressLocatorID: progressLocatorID,
            progressRatio: progressRatio,
            savedVia: savedVia.rawValue,
            importStatus: importStatus,
            wordCount: max(0, estimatedMinutes * 220),
            contentVersion: max(1, contentVersion),
            bodyCompleteness: bodyCompleteness.rawValue,
            publishedAt: publishedAt,
            savedAt: savedAt
        )
    }

    public static func == (lhs: LibraryItemViewModel, rhs: LibraryItemViewModel) -> Bool {
        lhs.id == rhs.id &&
            lhs.title == rhs.title &&
            lhs.summary == rhs.summary &&
            lhs.authors == rhs.authors &&
            lhs.state == rhs.state &&
            lhs.queueOrder == rhs.queueOrder &&
            lhs.isPinned == rhs.isPinned &&
            lhs.isFavorite == rhs.isFavorite &&
            lhs.tags == rhs.tags &&
            lhs.note == rhs.note &&
            lhs.accessState == rhs.accessState &&
            lhs.importStatus == rhs.importStatus &&
            lhs.estimatedMinutes == rhs.estimatedMinutes &&
            lhs.progressLocatorID == rhs.progressLocatorID &&
            lhs.progressRatio == rhs.progressRatio &&
            lhs.blocks.count == rhs.blocks.count &&
            lhs.transcriptSegments.count == rhs.transcriptSegments.count &&
            lhs.authorID == rhs.authorID &&
            lhs.authorAvatarURL == rhs.authorAvatarURL &&
            lhs.savedVia == rhs.savedVia &&
            lhs.bodyCompleteness == rhs.bodyCompleteness &&
            lhs.contentVersion == rhs.contentVersion
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public extension LibraryItemViewModel {
    init(
        from record: LocalLibraryRecord,
        blocks: [ContentBlock],
        transcriptSegments: [TranscriptSegment]
    ) {
        let resolvedSourceType = SourceType(rawValue: record.sourceType) ?? .web
        let resolvedDomain: String = {
            if !record.sourceDomain.isEmpty { return record.sourceDomain }
            return URL(string: record.canonicalURL)?.host?.lowercased() ?? ""
        }()
        let resolvedAuthors = record.authorsText
            .split(separator: ",")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let derivedSummary: String = {
            if let firstParagraph = blocks.first(where: { $0.blockType == "paragraph" && !$0.plainText.isEmpty }) {
                return firstParagraph.plainText
            }
            if let firstBlock = blocks.first(where: { !$0.plainText.isEmpty }) {
                return firstBlock.plainText
            }
            if let firstSegment = transcriptSegments.first(where: { !$0.text.isEmpty }) {
                return firstSegment.text
            }
            return record.note
        }()
        let resolvedTranscriptMetadata: TranscriptMetadata? = {
            if resolvedSourceType == .youtube || resolvedSourceType == .podcast || !transcriptSegments.isEmpty {
                return TranscriptMetadata(
                    audioLanguage: record.detectedLanguage,
                    transcriptLanguage: record.detectedLanguage,
                    sourceKind: resolvedSourceType == .youtube ? .manualCaption : .rssTranscript,
                    isTranslatedTrack: false
                )
            }
            return nil
        }()
        let resolvedAccessState = AccessState(rawValue: record.accessState) ?? .publicFull
        let persistedCompleteness = BodyCompleteness(rawValue: record.bodyCompleteness)
        let resolvedCompleteness: BodyCompleteness = {
            if let persistedCompleteness, persistedCompleteness != .unknown {
                return persistedCompleteness
            }
            return BodyCompletenessPolicy.inferLegacyCompleteness(
                accessState: resolvedAccessState,
                importStatus: record.importStatus,
                blocks: blocks,
                savedVia: record.savedVia
            )
        }()

        self.init(
            id: record.id,
            articleID: record.articleID,
            sourceType: resolvedSourceType,
            canonicalURL: record.canonicalURL,
            sourceDomain: resolvedDomain,
            title: record.title,
            authors: resolvedAuthors,
            summary: derivedSummary,
            state: record.libraryState,
            queueOrder: record.queueOrder,
            isPinned: record.isPinned,
            isFavorite: record.isFavorite,
            tags: record.tags,
            note: record.note,
            accessState: resolvedAccessState,
            fallbackReason: record.fallbackReason,
            importStatus: record.importStatus,
            estimatedMinutes: record.estimatedMinutes,
            publishedAt: record.publishedAt,
            savedAt: record.savedAt,
            progressLocatorID: record.progressLocatorID,
            progressRatio: record.progressRatio,
            blocks: blocks,
            transcriptMetadata: resolvedTranscriptMetadata,
            transcriptSegments: transcriptSegments,
            savedVia: SavedVia(rawValue: record.savedVia) ?? .manual,
            bodyCompleteness: resolvedCompleteness,
            contentVersion: max(1, record.contentVersion)
        )
    }
}

// MARK: - RSS Subscription Model

public enum FeedSubscriptionStatus: String, Codable, Sendable {
    case active
    case paused
    case error
}

public struct FeedSubscriptionItem: Identifiable, Equatable, Hashable, Sendable {
    /// Number of consecutive non-cancelled failures required before surfacing a persistent UI warning badge.
    public static let visibleIssueFailureThreshold: Int = 3

    public let id: String
    public var feedURL: String
    public var title: String
    public var siteDomain: String
    public var status: FeedSubscriptionStatus
    public var lastErrorCode: String?
    public var consecutiveFailures: Int
    public var unreadInboxCount: Int
    public var sourceKind: FollowedSourceKind
    public var authorID: String?
    public var feedID: String
    public var authorAvatarURL: String?
    public var feedSourceID: String?
    public var siteURL: String?
    public var routeKind: FeedRouteKind?
    public var pollCadenceTier: FeedPollCadenceTier?
    public var pollIntervalMinutes: Int?
    public var lastPolledAt: Date?
    public var nextPollAt: Date?

    /// Single source of truth for whether UI surfaces (`SubscriptionsView`, `FeedDetailView`, iPad sidebar)
    /// should display `⚠️ Issue · Couldn't refresh`. Transient single failures (`consecutiveFailures < 3`
    /// while `status != .error`) stay quiet so one-off timeouts or hiccups never flash a false error badge.
    public var hasVisibleRefreshIssue: Bool {
        status == .error || consecutiveFailures >= Self.visibleIssueFailureThreshold
    }

    public init(
        id: String = UUID().uuidString,
        feedURL: String,
        title: String,
        siteDomain: String,
        status: FeedSubscriptionStatus = .active,
        lastErrorCode: String? = nil,
        consecutiveFailures: Int = 0,
        unreadInboxCount: Int = 0,
        sourceKind: FollowedSourceKind? = nil,
        authorID: String? = nil,
        feedID: String? = nil,
        authorAvatarURL: String? = nil,
        feedSourceID: String? = nil,
        siteURL: String? = nil,
        routeKind: FeedRouteKind? = nil,
        pollCadenceTier: FeedPollCadenceTier? = nil,
        pollIntervalMinutes: Int? = nil,
        lastPolledAt: Date? = nil,
        nextPollAt: Date? = nil
    ) {
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.siteDomain = siteDomain
        self.status = status
        self.lastErrorCode = lastErrorCode
        self.consecutiveFailures = max(0, consecutiveFailures)
        self.unreadInboxCount = unreadInboxCount
        let cleanAuthorID = authorID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorID = (cleanAuthorID?.isEmpty == false) ? cleanAuthorID : nil
        let cleanFeedID = feedID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.feedID = cleanFeedID.flatMap { $0.isEmpty ? nil : $0 }
            ?? AuthorIdentityMatcher.canonicalFeedID(for: feedURL)
        self.sourceKind = sourceKind ?? AuthorIdentityMatcher.inferSourceKind(
            feedURL: feedURL,
            siteDomain: siteDomain,
            title: title,
            authorID: self.authorID
        )
        let cleanAvatar = authorAvatarURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.authorAvatarURL = (cleanAvatar?.isEmpty == false) ? cleanAvatar : nil
        let cleanFeedSourceID = feedSourceID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.feedSourceID = (cleanFeedSourceID?.isEmpty == false) ? cleanFeedSourceID : nil
        let cleanSiteURL = siteURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.siteURL = (cleanSiteURL?.isEmpty == false) ? cleanSiteURL : nil
        self.routeKind = routeKind
        self.pollCadenceTier = pollCadenceTier
        self.pollIntervalMinutes = pollIntervalMinutes
        self.lastPolledAt = lastPolledAt
        self.nextPollAt = nextPollAt
    }

    public init(record: FeedSubscriptionRecord) {
        self.init(
            id: record.id,
            feedURL: record.feedURL,
            title: record.title,
            siteDomain: record.siteDomain,
            status: FeedSubscriptionStatus(rawValue: record.status) ?? .active,
            lastErrorCode: record.lastErrorCode,
            consecutiveFailures: record.consecutiveFailures,
            unreadInboxCount: record.unreadInboxCount,
            sourceKind: FollowedSourceKind(rawValue: record.sourceKind),
            authorID: record.authorID,
            feedID: record.feedID,
            authorAvatarURL: record.authorAvatarURL,
            feedSourceID: record.feedSourceID,
            siteURL: record.siteURL,
            routeKind: record.routeKind.flatMap(FeedRouteKind.init(rawValue:)),
            pollCadenceTier: record.pollCadenceTier.flatMap(FeedPollCadenceTier.init(rawValue:)),
            pollIntervalMinutes: record.pollIntervalMinutes,
            lastPolledAt: record.lastPolledAt,
            nextPollAt: record.nextPollAt
        )
    }

    public func toRecord() -> FeedSubscriptionRecord {
        FeedSubscriptionRecord(
            id: id,
            feedURL: feedURL,
            title: title,
            siteDomain: siteDomain,
            status: status.rawValue,
            lastErrorCode: lastErrorCode,
            consecutiveFailures: consecutiveFailures,
            unreadInboxCount: unreadInboxCount,
            sourceKind: sourceKind.rawValue,
            authorID: authorID,
            feedID: feedID,
            authorAvatarURL: authorAvatarURL,
            feedSourceID: feedSourceID,
            siteURL: siteURL,
            routeKind: routeKind?.rawValue,
            pollCadenceTier: pollCadenceTier?.rawValue,
            pollIntervalMinutes: pollIntervalMinutes,
            lastPolledAt: lastPolledAt,
            nextPollAt: nextPollAt
        )
    }
}

// MARK: - Filter State & Undo Snapshot

public enum ContentCategoryFilter: String, CaseIterable, Identifiable, Sendable {
    case articles
    case pdfs
    case newsletters
    case podcasts
    case youtube

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .articles: return String(localized: "Articles")
        case .pdfs: return String(localized: "PDFs")
        case .newsletters: return String(localized: "Newsletters")
        case .podcasts: return String(localized: "Podcasts")
        case .youtube: return "YouTube"
        }
    }

    public func matches(_ item: LibraryItemViewModel) -> Bool {
        let lowerURL = item.canonicalURL.lowercased()
        let lowerDomain = item.sourceDomain.lowercased()
        let pathOnly = URL(string: lowerURL)?.path ?? lowerURL
        let isPDF = pathOnly.hasSuffix(".pdf")
        let isNewsletter = lowerURL.hasPrefix("gmail://")
            || lowerURL.hasPrefix("mailto:")
            || lowerDomain.contains("substack.com")
            || lowerDomain.contains("beehiiv.com")
            || lowerDomain.contains("buttondown.")
            || lowerDomain.contains("ghost.io")
            || item.tags.contains(where: { $0.localizedCaseInsensitiveContains("newsletter") })
        switch self {
        case .pdfs:
            return isPDF
        case .newsletters:
            return isNewsletter && item.sourceType != .podcast && item.sourceType != .youtube
        case .podcasts:
            return item.sourceType == .podcast
        case .youtube:
            return item.sourceType == .youtube
        case .articles:
            return !isPDF && !isNewsletter && item.sourceType != .podcast && item.sourceType != .youtube
        }
    }
}

public struct LibraryFilterCriteria: Equatable, Sendable {
    public var readStatus: ReadStatusFilter = .all
    public var contentCategory: ContentCategoryFilter? = nil
    public var maxMinutes: Int? = nil
    public var favoritesOnly: Bool = false
    public var oldieOnly: Bool = false
    public var noTagsOnly: Bool = false
    public var tag: String? = nil

    public var isActive: Bool {
        readStatus != .all || contentCategory != nil || maxMinutes != nil || favoritesOnly || oldieOnly || noTagsOnly || tag != nil
    }

    public mutating func reset() {
        readStatus = .all
        contentCategory = nil
        maxMinutes = nil
        favoritesOnly = false
        oldieOnly = false
        noTagsOnly = false
        tag = nil
    }
}

public struct LibraryUndoSnapshot: Sendable {
    public let id: UUID
    public let actionLabel: String
    public let previousItems: [LibraryItemViewModel]

    public init(
        id: UUID = UUID(),
        actionLabel: String,
        previousItems: [LibraryItemViewModel]
    ) {
        self.id = id
        self.actionLabel = actionLabel
        self.previousItems = previousItems
    }
}

/// Publication identity stays stable if the cached site name changes.
struct LibrarySource: Hashable {
    let domain: String

    init?(_ item: LibraryItemViewModel) {
        // A byline alone cannot establish the publisher behind an aggregator.
        var host = LiveWebArticleExtractor.cleanPublisherHost(for: item.sourceDomain)
        if host.isEmpty || LiveWebArticleExtractor.isAggregatorWrapperHost(host),
           let url = URL(string: item.canonicalURL),
           ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            host = LiveWebArticleExtractor.cleanPublisherHost(for: url.host ?? "")
        }
        let key = EditorialMastheadPolicy.canonicalBrandDomain(for: host, sourceType: item.sourceType)
        guard key.contains("."), !key.hasSuffix(".invalid"), !key.hasSuffix(".local"),
              !LiveWebArticleExtractor.isAggregatorWrapperHost(key),
              URLComponents(string: "https://" + key)?.host == key else { return nil }
        domain = key
    }

    var name: String {
        LiveWebArticleExtractor.publisherDisplayName(for: domain)
    }
}

extension LibraryItemViewModel {
    var librarySource: LibrarySource? { LibrarySource(self) }
}

extension LibrarySource {
    static func directory(for items: [LibraryItemViewModel]) -> [(source: LibrarySource, title: String)] {
        var recent: [LibrarySource: Date] = [:]
        for item in items {
            guard let source = item.librarySource else { continue }
            recent[source] = max(recent[source] ?? .distantPast, item.savedAt)
        }
        let sorted = recent.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key.domain < rhs.key.domain : lhs.value > rhs.value
        }
        let names = Dictionary(grouping: sorted, by: { $0.key.name.lowercased() })
        return sorted.map { source, _ in
            let name = source.name
            let duplicate = (names[name.lowercased()]?.count ?? 0) > 1
            return (source, duplicate && name != source.domain ? "\(name) · \(source.domain)" : name)
        }
    }
}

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
        case .discover: return "Discover"
        case .inbox: return "Inbox"
        case .queue: return "Queue"
        case .search: return "Search"
        }
    }

    public var systemImage: String {
        switch self {
        case .discover: return "safari"
        case .inbox: return "tray"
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
        case .notebook: return "Notebook"
        case .archive: return "Archive"
        case .subscriptions: return "Following"
        }
    }

    public var systemImage: String {
        switch self {
        case .primary(let dest): return dest.systemImage
        case .notebook: return "highlighter"
        case .archive: return "archivebox"
        case .subscriptions: return "dot.radiowaves.up.forward"
        }
    }
}

public enum ListPreviewStyle: String, CaseIterable, Identifiable, Sendable {
    case compact
    case summary

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .compact: return "Compact"
        case .summary: return "Summary"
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
        case .manual: return "Manual"
        case .dateAdded: return "Date Added"
        case .length: return "Reading Time"
        case .publishDate: return "Publish Date"
        case .shuffle: return "Shuffle"
        }
    }

    public var activeChipLabel: String? {
        switch self {
        case .manual: return nil
        case .dateAdded: return "Newest Added"
        case .length: return "Shortest"
        case .publishDate: return "Newest Published"
        case .shuffle: return "Shuffled"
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
        case .all: return "All"
        case .unread: return "Unread"
        case .inProgress: return "In Progress"
        case .read: return "Read"
        }
    }
}

public enum XSaveMode: String, CaseIterable, Identifiable, Sendable {
    case post
    case linkedArticle = "linked_article"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .post: return "Save X Post / Thread"
        case .linkedArticle: return "Follow & Save Linked Article"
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
        case .manualCaption: return "Manual Captions"
        case .autoCaption: return "Auto Captions"
        case .rssTranscript: return "Creator Transcript"
        case .authorizedProvider: return "Authorized Transcript"
        case .stt: return "AI Transcript"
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

    // A disk-restored row cannot attest current membership. Only the
    // authenticated server projection or a new extraction sets this in memory.
    var ownerPaywallConfirmedInSession = false

    var hasOwnerPaywallBadge: Bool {
        ownerPaywallConfirmedInSession && accessState == .paywallPreview && fallbackReason == "owner_paywall_policy"
    }

    var needsConfirmedOwnerPaywallRemoval: Bool {
        sourceType == .web && (fallbackReason == "owner_paywall_policy" || fallbackReason == "owner_paywall_removal_unverified")
    }

    var readerPresentationAccess: AccessState {
        accessState == .paywallPreview && !hasOwnerPaywallBadge ? .fetchFailed : accessState
    }

    var suppressesReaderBody: Bool {
        Self.shouldSuppressReaderBody(sourceType: sourceType, accessState: accessState, fallbackReason: fallbackReason)
    }

    nonisolated private static func shouldSuppressReaderBody(
        sourceType: SourceType,
        accessState: AccessState,
        fallbackReason: String?
    ) -> Bool {
        // Handoff rows do not attest that cached blocks were an authorized excerpt.
        if accessState == .paywallPreview { return true }
        return sourceType == .web && accessState == .fetchFailed &&
            (fallbackReason == "publisher_restricted" || fallbackReason == "article_identity_conflict" ||
             fallbackReason == "article_public_access_unverified" || fallbackReason == "owner_paywall_removal_unverified")
    }

    mutating func recordVerifiedPublisherRestriction() {
        accessState = .fetchFailed
        fallbackReason = "publisher_restricted"
        ownerPaywallConfirmedInSession = false
        importStatus = "failed"
    }

    mutating func clearOwnerBadgeAfterIncompleteRecheck() {
        guard needsConfirmedOwnerPaywallRemoval else { return }
        markOwnerPaywallRemovalPending()
    }

    mutating func markOwnerPaywallRemovalPending() {
        guard sourceType == .web else { return }
        accessState = .fetchFailed
        fallbackReason = "owner_paywall_removal_unverified"
        ownerPaywallConfirmedInSession = false
        importStatus = "failed"
    }

    func canRunReaderProseFeature(_ displayedBlocks: [ContentBlock]) -> Bool {
        let prose = displayedBlocks.filter {
            !["image", "cover", "video", "divider"].contains($0.blockType)
                && !LiveWebArticleExtractor.isInterstitialOrPaywallBoilerplate($0.plainText)
        }
        if sourceType == .web { return hasReadableAuthorizedWebBody(prose) }
        return accessState != .fetchFailed && accessState != .unsupportedFormat && !prose.isEmpty
    }

    mutating func preserveReadableWebEdition(from existing: Self, in remote: Self) {
        // Ambiguous legacy handoff cannot revoke the verified same saved edition.
        let isNeutral = remote.fallbackReason == "article_public_access_unverified"
        let hasCurrentAuthorizedAccess = remote.accessState == .authorizedFull && existing.accessState == .authorizedFull
        let hasPublicCopy = existing.accessState == .publicFull && (remote.accessState == .publicFull || isNeutral)
        guard hasPublicCopy || hasCurrentAuthorizedAccess else { return }
        guard !remote.hasOwnerPaywallBadge,
              existing.articleID == remote.articleID,
              existing.contentVersion == remote.contentVersion else { return }
        guard existing.sourceType == .web, existing.bodyCompleteness == .full,
              existing.hasReadableAuthorizedWebBody(existing.blocks) else { return }
        blocks = existing.blocks
        bodyCompleteness = existing.bodyCompleteness
        accessState = existing.accessState
        fallbackReason = existing.fallbackReason
        importStatus = existing.importStatus
    }

    var hasVerifiedSavedWebBody: Bool {
        sourceType == .web && importStatus == "ready" && bodyCompleteness == .full
            && !suppressesReaderBody && hasReadableAuthorizedWebBody(blocks)
    }

    nonisolated func hasReadableAuthorizedWebBody(_ inspectedBlocks: [ContentBlock]) -> Bool {
        guard accessState == .publicFull || accessState == .authorizedFull else { return false }
        let readable = inspectedBlocks.filter {
            !["image", "cover", "video", "divider", "heading"].contains($0.blockType)
                && !$0.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.plainText.hasPrefix("Queued for extraction")
                && !$0.plainText.hasPrefix("Extraction failed:")
        }
        return !readable.isEmpty && BodyCompletenessPolicy.resolveEffectiveCompleteness(
            stored: bodyCompleteness, accessState: accessState, importStatus: importStatus,
            blocks: readable, savedVia: savedVia.rawValue
        ) == .full
    }
    public var importStatus: String
    public var estimatedMinutes: Int
    public var publishedAt: Date?
    public var savedAt: Date
    public var progressLocatorID: String?
    public var progressRatio: Double
    public var blocks: [ContentBlock] { didSet { bodyContext = nil } }
    public var transcriptMetadata: TranscriptMetadata?
    public var transcriptSegments: [TranscriptSegment]
    public var authorID: String? = nil
    public var authorAvatarURL: String? = nil
    public var originalURL: String? = nil
    public var savedVia: SavedVia = .manual
    public var bodyCompleteness: BodyCompleteness = .unknown
    public var contentVersion: Int = 1 { didSet { if contentVersion != oldValue { bodyContext = nil } } }

    // The signed list identifies the owner even if a content read fails.
    // Only a successful body read may skip the next content request.
    struct BodyContext: Equatable, Sendable {
        let lease: LiveServicesManager.ProductReadLease
        let preferMarkdown: Bool
        var isCacheFallback = false
    }
    var bodyContext: BodyContext?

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

    /// True when reading-time metadata should be displayed in list rows and accessibility labels.
    /// Hidden on paywalled handoff items holding fewer than 3 authentic prose blocks so `"1 min"`
    /// never misrepresents a full magazine or newspaper piece.
    public var shouldDisplayReadingTime: Bool {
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
            wordCount: max(1, estimatedMinutes * 220),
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
            lhs.contentVersion == rhs.contentVersion &&
            lhs.bodyContext == rhs.bodyContext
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
        let resolvedAccessState = AccessState(rawValue: record.accessState) ?? .publicFull
        let derivedSummary: String = {
            if Self.shouldSuppressReaderBody(
                sourceType: resolvedSourceType, accessState: resolvedAccessState, fallbackReason: record.fallbackReason
            ) { return "" }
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
        authorAvatarURL: String? = nil
    ) {
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.siteDomain = siteDomain
        self.status = status
        self.lastErrorCode = lastErrorCode
        self.consecutiveFailures = consecutiveFailures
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
        case .articles: return "Articles"
        case .pdfs: return "PDFs"
        case .newsletters: return "Newsletters"
        case .podcasts: return "Podcasts"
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
    public let actionLabel: String
    public let previousItems: [LibraryItemViewModel]
}


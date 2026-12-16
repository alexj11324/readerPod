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
        case .search: return "Library"
        }
    }

    public var systemImage: String {
        switch self {
        case .discover: return "safari"
        case .inbox: return "tray"
        case .queue: return "list.bullet"
        case .search: return "books.vertical"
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

public typealias TranscriptSourceKind = ReaderPodCore.TranscriptSourceKind

extension ReaderPodCore.TranscriptSourceKind {
    public var badgeLabel: String {
        switch self {
        case .manualCaption: return "Manual Captions"
        case .autoCaption: return "Auto Captions"
        case .rssTranscript: return "Creator Transcript"
        case .authorizedProvider: return "Authorized Transcript"
        case .stt: return "AI Transcript"
        case .unknown: return "Transcript"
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
    public var readCompleted: Bool? = nil
    public var readRevision: Int? = nil
    public var readOwnerKey: String? = nil
    public var noteLineage: NoteLineage = NoteLineage()
    public var readingStatus: ReadStatus {
        ReadingProjection.status(completed: readCompleted, ratio: progressRatio, sourceType: sourceType)
    }
    public var isCompleted: Bool { readingStatus == .read }

    /// Visual progress and the accessibility value use the same clamped
    /// reading state. A seek is never displayed as "100% read".
    var visibleReadingRatio: Double {
        switch readingStatus {
        case .read: return 1
        case .unread: return 0
        case .inProgress: return min(0.99, max(0, progressRatio))
        }
    }

    var readingProgressLabel: String {
        switch readingStatus {
        case .read: return "Read"
        case .unread: return "Unread"
        case .inProgress: return "\(max(1, Int(visibleReadingRatio * 100)))% read"
        }
    }

    @MainActor func mediaStateLabel(_ player: AudioPlayerController?, confirmedLink: Bool = false) -> String? {
        if confirmedLink { return "Link only · " + readingProgressLabel }
        guard sourceType == .podcast || sourceType == .youtube else { return nil }
        let playback = player?.recordingPhase(for: self)?.label
        return [playback, readingProgressLabel].compactMap { $0 }.joined(separator: " · ")
    }

    /// A newer explicit command, including a reset, always wins. Pulling in
    /// an older generation must not undo a confirmed command. No identity
    /// or completion is ever transferred between accounts or saved records.
    mutating func preserveReadingState(from local: Self) {
        guard id == local.id, articleID == local.articleID, readOwnerKey == local.readOwnerKey else { return }
        let localGeneration = local.readRevision ?? -1
        let incomingGeneration = readRevision ?? -1
        guard incomingGeneration <= localGeneration else { return }
        if incomingGeneration < localGeneration {
            readCompleted = local.readCompleted
            readRevision = local.readRevision
            progressRatio = local.progressRatio
            progressLocatorID = local.progressLocatorID
            return
        }
        if local.isCompleted { readCompleted = true }
        // For an unversioned legacy pair retain the previous position rule.
        // A same-generation explicit seek from an authoritative peer may move back.
        if readRevision == nil && local.progressRatio > progressRatio {
            progressRatio = local.progressRatio
            progressLocatorID = local.progressLocatorID
        }
    }
    public var blocks: [ContentBlock]
    public var transcriptMetadata: TranscriptMetadata?
    public var transcriptSegments: [TranscriptSegment]
    public var authorID: String? = nil
    public var authorAvatarURL: String? = nil
    public var originalURL: String? = nil
    public var savedVia: SavedVia = .manual
    public var bodyCompleteness: BodyCompleteness = .unknown
    public var feedPreview: FeedLinkPreview? = nil
    public var contentVersion: Int = 1
    /// Ephemeral only: never reconstruct public publication evidence
    /// from a saved article's URL, note, import, clipboard, or feed.
    var discoverPreviewURL: String? = nil
    var requestedPublicationVersion: String? = nil

    /// Only an acknowledged binding can replace this local operation ID.
    var isPendingDiscoverSave: Bool {
        readOwnerKey != nil && readRevision == nil && id.hasPrefix("discover-pending-")
    }
    /// Protected Discover saves are not device downloads. Keep the item shell,
    /// owned notes and reading status, but do not materialize body from a
    /// previous response, even if its article/version looks unchanged.
    func withoutPublishedBody() -> Self {
        var shell = self
        shell.accessState = .metadataOnly
        shell.bodyCompleteness = .empty
        shell.blocks = []
        shell.summary = ""
        shell.transcriptSegments = []
        shell.transcriptMetadata = nil
        shell.audioEnclosureURL = nil
        shell.dropPublishedBodyAuthority()
        return shell
    }

    var queueCaptureMessage: String {
        isPendingDiscoverSave ? "In Queue on this device. Sync pending." : "Saved to Queue"
    }

    /// A published article and a pending manual import both use the existing
    /// manual saved-via value. Only the transient card has a publication path.
    /// This is a request candidate, not evidence that its text was granted.
    var publicationRequestURL: URL? {
        guard let source = discoverPreviewURL, source == canonicalURL,
              id.hasPrefix("preview-"), savedVia == .manual, readRevision == nil,
              !articleID.hasPrefix("saved.v1:"), !isTranscriptItem,
              let url = URL(string: source), url.absoluteString == source,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }

    struct PublishedReadingProof: Sendable, Hashable {
        let selection: String
        let article: String
        let canonicalURL: String
        let owner: String?
        let generation: UUID
        let version: Int
        let edition: PublishedReadingEdition?
    }
    // Never persisted, adopted by a new save or inferred from a local title.
    private(set) var publishedReadingProof: PublishedReadingProof? = nil

    mutating func confirmPublishedBody(source: URL, generation: UUID, edition: PublishedReadingEdition? = nil) {
        publishedReadingProof = nil
        guard edition?.matches(source.absoluteString) != false,
              requestedPublicationVersion == nil || requestedPublicationVersion == edition?.digest,
              source == publicationRequestURL, accessState == .publicFull, bodyCompleteness == .full,
              !blocks.isEmpty, contentVersion > 0 else { return }
        publishedReadingProof = PublishedReadingProof(
            selection: id, article: articleID, canonicalURL: source.absoluteString,
            owner: readOwnerKey, generation: generation, version: contentVersion, edition: edition
        )
    }

    func confirmsPublishedBody(in generation: UUID) -> Bool {
        guard let source = publicationRequestURL, accessState == .publicFull,
              requestedPublicationVersion == nil || requestedPublicationVersion == publishedReadingProof?.edition?.digest,
              bodyCompleteness == .full, !blocks.isEmpty else { return false }
        return publishedReadingProof == PublishedReadingProof(
            selection: id, article: articleID, canonicalURL: source.absoluteString,
            owner: readOwnerKey, generation: generation, version: contentVersion, edition: publishedReadingProof?.edition
        )
    }

    mutating func dropPublishedBodyAuthority() { publishedReadingProof = nil }
    /// Public episode identity is the publisher link. A separately supplied,
    /// revocable media enclosure is never a save, history or sharing identity.
    public var audioEnclosureURL: String? = nil

    var permitsOriginalAudio: Bool {
        accessState == .publicFull || accessState == .authorizedFull ||
            (accessState == .partialExtraction && readRevision == nil)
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

    /// True when reading-time metadata should be displayed in list rows and accessibility labels.
    /// Hidden on paywalled handoff items holding fewer than 3 authentic prose blocks so `"1 min"`
    /// never misrepresents a full magazine or newspaper piece.
    public var shouldDisplayReadingTime: Bool {
        // An estimated prose reading time is not an episode duration.
        guard sourceType != .podcast && sourceType != .youtube else { return false }
        switch accessState {
        case .metadataOnly, .fetchFailed, .unsupportedFormat:
            return false
        case .publicFull, .authorizedFull, .partialExtraction:
            // Article rows may have a confirmed word count before a local copy.
            // Never present a placeholder's synthetic one-minute default.
            return estimatedMinutes > 0 && importStatus == ImportStatus.ready.rawValue &&
                (bodyCompleteness.isVerifiedFull || (bodyCompleteness == .unknown && !blocks.isEmpty))
        case .paywallPreview:
            break
        }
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
            audioEnclosureURL: sourceType == .podcast && permitsOriginalAudio ? audioEnclosureURL : nil,
            transcriptSource: transcriptSegments.isEmpty ? nil : transcriptMetadata?.sourceKind.rawValue,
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
            readCompleted: readCompleted,
            readRevision: readRevision,
            readOwnerKey: readOwnerKey,
            noteLineage: noteLineage,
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
            lhs.feedPreview == rhs.feedPreview &&
            lhs.authors == rhs.authors &&
            lhs.state == rhs.state &&
            lhs.queueOrder == rhs.queueOrder &&
            lhs.isPinned == rhs.isPinned &&
            lhs.isFavorite == rhs.isFavorite &&
            lhs.tags == rhs.tags &&
            lhs.note == rhs.note &&
            lhs.noteLineage == rhs.noteLineage &&
            lhs.accessState == rhs.accessState &&
            lhs.importStatus == rhs.importStatus &&
            lhs.estimatedMinutes == rhs.estimatedMinutes &&
            lhs.progressLocatorID == rhs.progressLocatorID &&
            lhs.progressRatio == rhs.progressRatio &&
            lhs.readCompleted == rhs.readCompleted &&
            lhs.readRevision == rhs.readRevision &&
            lhs.readOwnerKey == rhs.readOwnerKey &&
            lhs.blocks.count == rhs.blocks.count &&
            lhs.transcriptSegments.count == rhs.transcriptSegments.count &&
            lhs.authorID == rhs.authorID &&
            lhs.authorAvatarURL == rhs.authorAvatarURL &&
            lhs.savedVia == rhs.savedVia &&
            lhs.bodyCompleteness == rhs.bodyCompleteness &&
            lhs.contentVersion == rhs.contentVersion &&
            lhs.discoverPreviewURL == rhs.discoverPreviewURL &&
            lhs.requestedPublicationVersion == rhs.requestedPublicationVersion &&
            lhs.publishedReadingProof == rhs.publishedReadingProof
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public extension LibraryItemViewModel {
    internal var publisherDateText: String? {
        guard let publishedAt, publishedAt != .distantPast else { return nil }
        return publishedAt.formatted(date: .abbreviated, time: .omitted)
    }

    internal static func publicationComesFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        let left = lhs.publishedAt ?? .distantPast
        let right = rhs.publishedAt ?? .distantPast
        if left != right { return left > right }
        if lhs.savedAt != rhs.savedAt { return lhs.savedAt > rhs.savedAt }
        return lhs.id < rhs.id
    }

    init(
        from record: LocalLibraryRecord,
        blocks: [ContentBlock],
        transcriptSegments: [TranscriptSegment]
    ) {
        let resolvedAccessState = AccessState(rawValue: record.accessState) ?? .unsupportedFormat
        let stripUnverifiedBody = !record.acceptsLibraryBody
        let blocks = stripUnverifiedBody ? [] : blocks
        let transcriptSegments = stripUnverifiedBody ? [] : transcriptSegments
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
            if !transcriptSegments.isEmpty, let source = record.transcriptSource.flatMap(TranscriptSourceKind.init(rawValue:)) {
                return TranscriptMetadata(
                    audioLanguage: record.detectedLanguage,
                    transcriptLanguage: record.detectedLanguage,
                    sourceKind: source,
                    isTranslatedTrack: false
                )
            }
            return nil
        }()
        let persistedCompleteness = BodyCompleteness(rawValue: record.bodyCompleteness)
        let resolvedCompleteness: BodyCompleteness = {
            if stripUnverifiedBody { return .empty }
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
            readCompleted: record.readCompleted,
            readRevision: record.readRevision,
            readOwnerKey: record.readOwnerKey,
            noteLineage: record.noteLineage,
            blocks: blocks,
            transcriptMetadata: resolvedTranscriptMetadata,
            transcriptSegments: transcriptSegments,
            savedVia: SavedVia(rawValue: record.savedVia) ?? .manual,
            bodyCompleteness: resolvedCompleteness,
            contentVersion: max(1, record.contentVersion),
            audioEnclosureURL: resolvedSourceType == .podcast && (resolvedAccessState == .publicFull ||
                resolvedAccessState == .authorizedFull || (resolvedAccessState == .partialExtraction && record.readRevision == nil))
                ? record.audioEnclosureURL : nil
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

/// Shared classification for rows, accessibility, Queue filters and Library
/// collections. A podcast never becomes an article when its audio is missing.
public enum ContentCategoryFilter: String, CaseIterable, Identifiable, Hashable, Sendable {
    case articles, podcasts, newsletters, pdfs, epub, youtube

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .articles: "Articles"
        case .pdfs: "PDFs"
        case .epub: "EPUB Books"
        case .newsletters: "Newsletters"
        case .podcasts: "Podcasts"
        case .youtube: "YouTube"
        }
    }

    public var itemLabel: String {
        switch self {
        case .articles: "Article"
        case .pdfs: "PDF"
        case .epub: "EPUB"
        case .newsletters: "Newsletter"
        case .podcasts: "Podcast"
        case .youtube: "YouTube"
        }
    }

    public var systemImage: String {
        switch self {
        case .articles: "doc.plaintext"
        case .pdfs: "doc.text"
        case .epub: "book.closed"
        case .newsletters: "envelope"
        case .youtube: "play.rectangle"
        case .podcasts: "headphones"
        }
    }

    public static func category(for item: LibraryItemViewModel) -> Self {
        switch item.sourceType {
        case .podcast: return .podcasts
        case .youtube: return .youtube
        case .newsletter: return .newsletters
        case .pdf: return .pdfs
        case .epub: return .epub
        case .web:
            // Older rows predate the dedicated PDF, book and mail types.
            // Tags and publisher domains alone cannot establish a format.
            if ReaderPodAppStore.isEmailNewsletterItem(item) { return .newsletters }
            switch URL(string: item.canonicalURL)?.pathExtension.lowercased() {
            case "pdf": return .pdfs
            case "epub": return .epub
            default: return .articles
            }
        case .wechat, .xArticle, .xPost: return .articles
        }
    }

    public func matches(_ item: LibraryItemViewModel) -> Bool { self == Self.category(for: item) }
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


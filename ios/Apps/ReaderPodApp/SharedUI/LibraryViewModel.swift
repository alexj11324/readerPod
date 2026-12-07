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
        case .queue: return "books.vertical"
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
        case .subscriptions: return "Subscriptions"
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
        case .manual: return "Manual (default)"
        case .dateAdded: return "Date added"
        case .length: return "Length"
        case .publishDate: return "Publish date"
        case .shuffle: return "Shuffle"
        }
    }

    public var activeChipLabel: String? {
        switch self {
        case .manual: return nil
        case .dateAdded: return "Date added: Newest first"
        case .length: return "Length: Shortest first"
        case .publishDate: return "Publish date: Newest first"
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
        case .read: return "Finished"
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
        case .stt: return "Speech-to-Text"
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

    public var isTranscriptItem: Bool {
        sourceType == .youtube || sourceType == .podcast || !transcriptSegments.isEmpty
    }

    public var authorsDisplay: String {
        authors.isEmpty ? sourceDomain : authors.joined(separator: ", ")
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
            importStatus: importStatus,
            wordCount: max(1, estimatedMinutes * 220),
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
            lhs.transcriptSegments.count == rhs.transcriptSegments.count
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
            accessState: AccessState(rawValue: record.accessState) ?? .publicFull,
            fallbackReason: record.fallbackReason,
            importStatus: record.importStatus,
            estimatedMinutes: record.estimatedMinutes,
            publishedAt: record.publishedAt,
            savedAt: record.savedAt,
            progressLocatorID: record.progressLocatorID,
            progressRatio: record.progressRatio,
            blocks: blocks,
            transcriptMetadata: resolvedTranscriptMetadata,
            transcriptSegments: transcriptSegments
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

    public init(
        id: String = UUID().uuidString,
        feedURL: String,
        title: String,
        siteDomain: String,
        status: FeedSubscriptionStatus = .active,
        lastErrorCode: String? = nil,
        consecutiveFailures: Int = 0,
        unreadInboxCount: Int = 0
    ) {
        self.id = id
        self.feedURL = feedURL
        self.title = title
        self.siteDomain = siteDomain
        self.status = status
        self.lastErrorCode = lastErrorCode
        self.consecutiveFailures = consecutiveFailures
        self.unreadInboxCount = unreadInboxCount
    }
}

// MARK: - Filter State & Undo Snapshot

public struct LibraryFilterCriteria: Equatable, Sendable {
    public var readStatus: ReadStatusFilter = .all
    public var sourceType: SourceType? = nil
    public var maxMinutes: Int? = nil
    public var favoritesOnly: Bool = false
    public var oldieOnly: Bool = false
    public var noTagsOnly: Bool = false
    public var tag: String? = nil

    public var isActive: Bool {
        readStatus != .all || sourceType != nil || maxMinutes != nil || favoritesOnly || oldieOnly || noTagsOnly || tag != nil
    }

    public mutating func reset() {
        readStatus = .all
        sourceType = nil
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

// MARK: - Main App Store

@MainActor
@Observable
public final class ReaderPodAppStore {
    public static let appGroupIdentifier = "group.app.readerpod.shared"
    private static let onboardingDefaultsKey = "readerpod.hasCompletedOnboarding"
    private static let seedVersionKey = "readerpod.seedVersion"
    private static let kindleEmailDefaultsKey = "readerpod.connections.kindleEmail"
    private static let startTabDefaultsKey = "readerpod.customize.startTab"
    private static let readerThemeDefaultsKey = "readerpod.appearance.readerTheme"
    private static let currentSeedVersion = 4

    public var isAuthenticated: Bool = true
    public var hasCompletedOnboarding: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: Self.onboardingDefaultsKey)
        }
    }
    public var isProEntitled: Bool = false
    public var trialDaysRemaining: Int = 7
    public var isGetStartedDismissed: Bool = false
    public var hasEnabledSaveFromPhone: Bool = false
    public var hasEnabledSaveFromComputer: Bool = false
    public var isAddingArticleToastVisible: Bool = false
    public var kindleDeliveryEmail: String = "kindle_delivery_uySGUnlw@readerpod.app"
    public var userKindleEmail: String = UserDefaults.standard.string(forKey: "readerpod.connections.kindleEmail") ?? "" {
        didSet {
            UserDefaults.standard.set(userKindleEmail, forKey: Self.kindleEmailDefaultsKey)
        }
    }
    public var shuffleSeed: UInt64 = 1

    public var selectedPrimaryTab: PrimaryDestination = .queue
    public var selectedSidebarDestination: SidebarDestination? = .primary(.queue)
    public var selectedArticleID: String? = nil

    public var previewStyle: ListPreviewStyle = .compact
    public var queueSort: LibrarySortOption = .manual
    public var queueFilter = LibraryFilterCriteria()
    public var inboxFilter = LibraryFilterCriteria()

    public var isPresentingSaveLinkSheet: Bool = false
    public var isPresentingProPaywall: Bool = false
    public var isPresentingSubscriptions: Bool = false
    public var isPresentingProfileSheet: Bool = false
    public var isPresentingOnboardingReplay: Bool = false
    public var searchQuery: String = ""

    public var items: [LibraryItemViewModel]
    public var subscriptions: [FeedSubscriptionItem]
    public var isRefreshingFeeds: Bool = false
    public var undoSnapshot: LibraryUndoSnapshot?
    public var bannerMessage: String?

    // MARK: - 002–007 Feature State
    public var discoverCatalog: [DiscoverSectionModel] = ReaderPodAppStore.sampleDiscoverSections
    public var personalizationEnabled: Bool = true
    public var dismissedDiscoverTargets: [NotInterestedTarget] = []
    public var lastDismissedTarget: NotInterestedTarget? = nil

    public var appearance = ReaderAppearanceSettings()
    public var languagePreferences = LanguageAudioPreferences()
    public var annotations: [ReaderAnnotation] = ReaderPodAppStore.sampleAnnotations
    public var audioPlayer = AudioPlayerController()
    public var coReaderThreads: [String: [CoReaderMessage]] = [:]
    public var isOfflineMode: Bool = false
    public var pendingJumpLocatorID: String? = nil

    public var newsletterForwardingAddress: String = "reader-a7f2@mail.readerpod.app"
    public var lastExportStatusMessage: String? = nil

    private let database: ReaderPodDatabase?
    private let libraryStore: LibraryStore?
    private let apiClient: ReaderPodAPIClient?
    private let syncEngine: OfflineImportSyncEngine?

    public init(
        database: ReaderPodDatabase? = nil,
        seedItems: [LibraryItemViewModel] = ReaderPodAppStore.sampleItems,
        subscriptions: [FeedSubscriptionItem] = ReaderPodAppStore.sampleSubscriptions,
        apiBaseURL: URL? = URL(string: "https://readerpod-edge-gateway.orvilo-preview.workers.dev/v1"),
        authTokenProvider: (any AuthTokenProvider)? = nil,
        overrideOnboardingCompleted: Bool? = nil
    ) {
        let resolvedDatabase = database ?? Self.openPersistentDatabase()
        self.database = resolvedDatabase
        self.libraryStore = resolvedDatabase.map { LibraryStore(database: $0) }
        if let apiBaseURL {
            let client = ReaderPodAPIClient(
                baseURL: apiBaseURL,
                tokenProvider: authTokenProvider ?? StaticAuthTokenProvider(token: nil),
                requireAuthToken: true
            )
            self.apiClient = client
            self.syncEngine = resolvedDatabase.map { OfflineImportSyncEngine(database: $0, apiClient: client) }
        } else {
            self.apiClient = nil
            self.syncEngine = nil
        }
        self.hasCompletedOnboarding = overrideOnboardingCompleted
            ?? UserDefaults.standard.bool(forKey: Self.onboardingDefaultsKey)
        self.subscriptions = subscriptions
        self.items = []
        if let savedStartTab = UserDefaults.standard.string(forKey: Self.startTabDefaultsKey),
           let destination = PrimaryDestination(rawValue: savedStartTab) {
            self.selectedPrimaryTab = destination
            self.selectedSidebarDestination = .primary(destination)
        }
        if let savedThemeRaw = UserDefaults.standard.string(forKey: Self.readerThemeDefaultsKey),
           let savedTheme = ReaderTheme(rawValue: savedThemeRaw) {
            self.appearance.theme = savedTheme
        }

        loadOrSeedFromDatabase(seedItems: seedItems)
    }

    /// Convenience factory for SwiftUI previews and isolated tests using an in-memory SQLite database.
    public static func previewStore() -> ReaderPodAppStore {
        ReaderPodAppStore(
            database: try? ReaderPodDatabase.inMemory(),
            overrideOnboardingCompleted: true
        )
    }

    public static func openPersistentDatabase() -> ReaderPodDatabase? {
        if let sharedDB = try? ReaderPodDatabase.appGroup(identifier: appGroupIdentifier) {
            return sharedDB
        }
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let fallbackURL = appSupport
                .appendingPathComponent("ReaderPod", isDirectory: true)
                .appendingPathComponent("readerpod.sqlite", isDirectory: false)
            if let fallbackDB = try? ReaderPodDatabase.atPath(fallbackURL.path) {
                return fallbackDB
            }
        }
        return try? ReaderPodDatabase.inMemory()
    }

    public func completeOnboarding() {
        isAuthenticated = true
        hasCompletedOnboarding = true
        isPresentingOnboardingReplay = false
        Task { [weak self] in
            await self?.refreshFromCloud()
        }
    }

    public func signOut() async {
        await LiveServicesManager.signOut()
        isAuthenticated = false
        isProEntitled = false
        hasCompletedOnboarding = false
    }

    private func makeViewModel(from dto: LibraryItemDTO, blocks: [ContentBlock], fallbackSummary: String? = nil) -> LibraryItemViewModel {
        let art = dto.article
        let estMin = max(1, art.wordCount > 0 ? art.wordCount / 225 : 5)
        let summaryText = blocks.first(where: { $0.blockType == "paragraph" })?.plainText
            ?? fallbackSummary
            ?? art.sourceDomain
        return LibraryItemViewModel(
            id: dto.id,
            articleID: dto.articleID,
            sourceType: art.sourceType,
            canonicalURL: art.canonicalURL,
            sourceDomain: art.sourceDomain,
            title: art.title,
            authors: art.authors,
            summary: summaryText,
            state: dto.state,
            queueOrder: dto.queueOrder,
            isPinned: dto.isPinned,
            isFavorite: dto.isFavorite,
            tags: dto.tags,
            note: dto.note,
            accessState: art.accessState,
            fallbackReason: art.fallbackReason,
            importStatus: dto.importStatus.rawValue,
            estimatedMinutes: estMin,
            publishedAt: art.publishedAt,
            savedAt: dto.savedAt,
            progressLocatorID: dto.progressLocatorID,
            progressRatio: dto.progressRatio,
            blocks: blocks,
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    }

    public func refreshFromCloud() async {
        guard let apiClient else { return }
        do {
            let page = try await apiClient.listLibraryItems(query: LibraryItemsQuery())
            guard !page.items.isEmpty else { return }
            var hydrated: [LibraryItemViewModel] = []
            for dto in page.items {
                var blocks: [ContentBlock] = []
                if let content = try? await apiClient.getArticleContent(itemID: dto.id) {
                    blocks = content.blocks
                }
                let vm = makeViewModel(from: dto, blocks: blocks)
                hydrated.append(vm)
                persist(vm, includeContent: !blocks.isEmpty)
            }
            if !hydrated.isEmpty {
                items = hydrated
            }
        } catch {
            // Stay gracefully on local cache when offline or unauthenticated
        }
    }

    public func replayOnboarding() {
        isPresentingProfileSheet = false
        isPresentingOnboardingReplay = true
    }

    public func flushPendingImports() async -> OfflineFlushReport {
        guard let syncEngine else { return OfflineFlushReport() }
        let report = await syncEngine.flushPendingImports()
        if !report.succeeded.isEmpty {
            reloadFromDatabase()
        }
        return report
    }

    // MARK: - Filtered Queries

    public var allTags: [String] {
        Array(Set(items.flatMap(\.tags))).sorted()
    }

    public func filteredItems(
        for state: LibraryState,
        filter: LibraryFilterCriteria,
        sort: LibrarySortOption = .manual
    ) -> [LibraryItemViewModel] {
        let matching = items.filter { item in
            guard item.state == state else { return false }
            if filter.favoritesOnly && !item.isFavorite { return false }
            if let source = filter.sourceType, item.sourceType != source { return false }
            if let maxMinutes = filter.maxMinutes, item.estimatedMinutes > maxMinutes { return false }
            if filter.oldieOnly {
                let referenceDate = item.publishedAt ?? item.savedAt
                let oneYearAgo = Date().addingTimeInterval(-86_400 * 365)
                if referenceDate > oneYearAgo { return false }
            }
            if filter.noTagsOnly && !item.tags.isEmpty { return false }
            if let tag = filter.tag, !item.tags.contains(tag) { return false }
            switch filter.readStatus {
            case .all:
                break
            case .unread:
                if item.progressRatio > 0.05 { return false }
            case .inProgress:
                if item.progressRatio <= 0.05 || item.progressRatio >= 0.95 { return false }
            case .read:
                if item.progressRatio < 0.95 { return false }
            }
            return true
        }

        if sort == .shuffle {
            let seed = shuffleSeed
            return matching.sorted { lhs, rhs in
                let lh = lhs.id.unicodeScalars.reduce(seed) { ($0 &* 1_099_511_628_211) ^ UInt64($1.value) }
                let rh = rhs.id.unicodeScalars.reduce(seed) { ($0 &* 1_099_511_628_211) ^ UInt64($1.value) }
                return lh < rh
            }
        }

        return matching.sorted { lhs, rhs in
            if lhs.isPinned != rhs.isPinned {
                return lhs.isPinned && !rhs.isPinned
            }
            switch sort {
            case .manual:
                return lhs.queueOrder < rhs.queueOrder
            case .dateAdded:
                return lhs.savedAt > rhs.savedAt
            case .length:
                return lhs.estimatedMinutes < rhs.estimatedMinutes
            case .publishDate:
                return (lhs.publishedAt ?? lhs.savedAt) > (rhs.publishedAt ?? rhs.savedAt)
            case .shuffle:
                return lhs.id < rhs.id
            }
        }
    }

    public func searchResults(for query: String) -> [LibraryItemViewModel] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let store = libraryStore, let records = try? store.searchOffline(query: trimmed), !records.isEmpty {
            let orderByID = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($0.element.id, $0.offset) })
            return items
                .filter { orderByID[$0.id] != nil }
                .sorted { (orderByID[$0.id] ?? .max) < (orderByID[$1.id] ?? .max) }
        }

        let needle = trimmed.lowercased()
        return items.filter { item in
            item.title.lowercased().contains(needle) ||
                item.authorsDisplay.lowercased().contains(needle) ||
                item.tags.contains(where: { $0.lowercased().contains(needle) }) ||
                item.note.lowercased().contains(needle) ||
                item.blocks.contains(where: { $0.plainText.lowercased().contains(needle) }) ||
                item.transcriptSegments.contains(where: { $0.text.lowercased().contains(needle) })
        }
    }

    public func item(for id: String?) -> LibraryItemViewModel? {
        guard let id else { return nil }
        return items.first(where: { $0.id == id })
    }

    // MARK: - Save & Import

    @discardableResult
    public func saveURL(
        _ rawURL: String,
        tags: [String] = [],
        note: String = "",
        xSaveMode: XSaveMode? = nil
    ) -> (item: LibraryItemViewModel, deduplicated: Bool)? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parsed.host?.lowercased(),
              !host.isEmpty else {
            bannerMessage = "Enter a valid http:// or https:// URL."
            return nil
        }

        let normalizedURL = canonicalizeURLString(parsed)
        if let existing = items.first(where: { $0.canonicalURL == normalizedURL }) {
            bannerMessage = "Already in your library — existing tags, notes, and progress preserved."
            return (existing, true)
        }

        let sourceType = detectSourceType(host: host, path: parsed.path, xSaveMode: xSaveMode)
        let nextOrder = (items.map(\.queueOrder).min() ?? 1000.0) - 100.0
        let cleanTags = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        let articleID = UUID().uuidString
        let placeholderText = "Queued for extraction from \(host). Offline copy will sync automatically."
        let locator = LocatorBuilder.blockLocator(position: 0, plainText: placeholderText)

        let newItem = LibraryItemViewModel(
            id: UUID().uuidString,
            articleID: articleID,
            sourceType: sourceType,
            canonicalURL: normalizedURL,
            sourceDomain: host,
            title: parsed.lastPathComponent.isEmpty || parsed.lastPathComponent == "/" ? host : parsed.lastPathComponent.replacingOccurrences(of: "-", with: " ").capitalized,
            authors: [],
            summary: placeholderText,
            state: .queue,
            queueOrder: nextOrder,
            isPinned: false,
            isFavorite: false,
            tags: cleanTags,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "queued",
            estimatedMinutes: 5,
            publishedAt: Date(),
            savedAt: Date(),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(
                    locatorID: locator,
                    position: 0,
                    blockType: "paragraph",
                    plainText: placeholderText
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        )

        items.insert(newItem, at: 0)
        persist(newItem, includeContent: true)
        isAddingArticleToastVisible = true
        if let apiClient {
            let localID = newItem.id
            let coreXSaveMode: ReaderPodCore.XSaveMode? = xSaveMode.flatMap {
                ReaderPodCore.XSaveMode(rawValue: $0.rawValue)
            }
            Task { [weak self] in
                guard let self else { return }
                defer { self.isAddingArticleToastVisible = false }
                do {
                    let response = try await apiClient.importContentUrl(
                        ImportContentRequest(
                            url: normalizedURL,
                            savedVia: .manual,
                            tags: cleanTags,
                            note: newItem.note,
                            xSaveMode: coreXSaveMode
                        ),
                        idempotencyKey: "ios-save-\(UUID().uuidString)"
                    )
                    let dto = response.libraryItem
                    let content = try? await apiClient.getArticleContent(itemID: dto.id)
                    let blocks = content?.blocks ?? newItem.blocks
                    let synced = self.makeViewModel(from: dto, blocks: blocks, fallbackSummary: newItem.summary)
                    if let idx = self.items.firstIndex(where: { $0.id == localID || $0.id == synced.id }) {
                        self.items[idx] = synced
                    } else {
                        self.items.insert(synced, at: 0)
                    }
                    self.persist(synced, includeContent: true)
                    self.bannerMessage = "Saved: \(synced.title)"
                } catch {
                    if let syncEngine = self.syncEngine {
                        _ = try? syncEngine.enqueueSave(
                            url: normalizedURL,
                            savedVia: .manual,
                            tags: cleanTags,
                            note: newItem.note,
                            xSaveMode: coreXSaveMode
                        )
                    }
                }
            }
        } else if let syncEngine {
            let coreXSaveMode: ReaderPodCore.XSaveMode? = xSaveMode.flatMap {
                ReaderPodCore.XSaveMode(rawValue: $0.rawValue)
            }
            _ = try? syncEngine.enqueueSave(
                url: normalizedURL,
                savedVia: .manual,
                tags: cleanTags,
                note: newItem.note,
                xSaveMode: coreXSaveMode
            )
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.isAddingArticleToastVisible = false
            }
        } else {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.isAddingArticleToastVisible = false
            }
        }
        bannerMessage = "Saved to your Queue."
        return (newItem, false)
    }

    // MARK: - Single-Item Triage & Reader Progress

    public func moveItem(_ id: String, to newState: LibraryState) {
        recordUndo(actionLabel: "Moved to \(newState.rawValue.capitalized)")
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = newState
        if newState == .queue {
            let topOrder = items.filter { $0.state == .queue }.map(\.queueOrder).min() ?? 1000.0
            items[index].queueOrder = topOrder - 100.0
        }
        _ = try? libraryStore?.triage(itemID: id, to: newState)
        persist(items[index])
    }

    public func togglePin(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned.toggle()
        _ = try? libraryStore?.setPinned(itemID: id, isPinned: items[index].isPinned)
    }

    public func toggleFavorite(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isFavorite.toggle()
        _ = try? libraryStore?.setFavorite(itemID: id, isFavorite: items[index].isFavorite)
    }

    public func deleteItem(_ id: String) {
        recordUndo(actionLabel: "Deleted item")
        items.removeAll { $0.id == id }
        try? libraryStore?.deleteItem(id: id)
    }

    public func reorderQueueItems(visibleIDs: [String], from source: IndexSet, to destination: Int) {
        var reordered = visibleIDs
        reordered.move(fromOffsets: source, toOffset: destination)
        for (offset, id) in reordered.enumerated() {
            if let idx = items.firstIndex(where: { $0.id == id }) {
                items[idx].queueOrder = Double((offset + 1) * 1000)
                persist(items[idx])
            }
        }
    }

    public func updateReadingProgress(itemID: String, locatorID: String, ratio: Double) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        let clamped = min(max(ratio, 0), 1)
        items[index].progressLocatorID = locatorID
        items[index].progressRatio = clamped
        _ = try? libraryStore?.updateProgress(itemID: itemID, locatorID: locatorID, ratio: clamped)
    }

    public func setTags(_ tags: [String], for itemID: String) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        var seen = Set<String>()
        let normalized = tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        items[index].tags = normalized
        persist(items[index])
    }

    public func updateNote(_ note: String, for itemID: String) {
        guard let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        items[index].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        persist(items[index])
    }

    // MARK: - Bulk Actions with Undo

    public func bulkArchive(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: "Archived \(ids.count) item(s)")
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .archive
        }
        _ = try? libraryStore?.performBulkAction(.archive, itemIDs: Array(ids))
    }

    public func bulkMoveToQueue(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: "Queued \(ids.count) item(s)")
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .queue
        }
        _ = try? libraryStore?.performBulkAction(.queue, itemIDs: Array(ids))
    }

    public func bulkAddTag(_ tag: String, to ids: Set<String>) {
        let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ids.isEmpty, !normalized.isEmpty else { return }
        recordUndo(actionLabel: "Tagged \(ids.count) item(s) with #\(normalized)")
        for idx in items.indices where ids.contains(items[idx].id) {
            if !items[idx].tags.contains(normalized) {
                items[idx].tags.append(normalized)
            }
        }
        _ = try? libraryStore?.performBulkAction(.addTags([normalized]), itemIDs: Array(ids))
    }

    public func bulkDelete(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: "Deleted \(ids.count) item(s)")
        items.removeAll { ids.contains($0.id) }
        _ = try? libraryStore?.performBulkAction(.delete, itemIDs: Array(ids))
    }

    public func performUndo() {
        guard let snapshot = undoSnapshot else { return }
        let currentIDs = Set(items.map(\.id))
        let restoredIDs = Set(snapshot.previousItems.map(\.id))
        let idsToDelete = currentIDs.subtracting(restoredIDs)
        for id in idsToDelete {
            try? libraryStore?.deleteItem(id: id)
        }
        items = snapshot.previousItems
        undoSnapshot = nil
        persistAllToLocalDatabase(includeContent: true)
    }

    public func dismissUndo() {
        undoSnapshot = nil
    }

    // MARK: - RSS Subscriptions & Live Feed Fetching

    public func subscribeFeed(urlString: String, title: String? = nil) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        let cleanHost = host.replacingOccurrences(of: "www.", with: "")
        let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = customTitle.flatMap { $0.isEmpty ? nil : $0 } ?? cleanHost

        let subscriptionID: String
        if let existing = subscriptions.first(where: { $0.feedURL.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            subscriptionID = existing.id
        } else {
            let newSub = FeedSubscriptionItem(
                feedURL: trimmed,
                title: resolvedTitle,
                siteDomain: cleanHost,
                status: .active
            )
            subscriptions.insert(newSub, at: 0)
            subscriptionID = newSub.id
        }

        // Asynchronously fetch the live RSS/Atom XML feed and ingest entries into Inbox + sync backend.
        let usedHostAsTitle = (customTitle == nil || customTitle?.isEmpty == true || customTitle?.caseInsensitiveCompare(host) == .orderedSame || customTitle?.caseInsensitiveCompare(cleanHost) == .orderedSame)
        Task { [weak self] in
            guard let self else { return }
            await self.fetchAndIngestFeed(
                subscriptionID: subscriptionID,
                feedURL: trimmed,
                fallbackDomain: cleanHost,
                fallbackTitle: resolvedTitle,
                allowTitleUpdate: usedHostAsTitle
            )
            if let apiClient = self.apiClient {
                _ = try? await apiClient.subscribeFeed(feedURL: trimmed)
            }
        }
        return true
    }

    /// Pull-to-refresh entry point that fetches live RSS/Atom entries from all active subscriptions
    /// and inserts deduplicated articles into Inbox (persisted to GRDB).
    @discardableResult
    public func refreshAllRSSFeeds() async -> Int {
        guard !isRefreshingFeeds else { return 0 }
        isRefreshingFeeds = true
        defer { isRefreshingFeeds = false }

        let activeSubs = subscriptions.filter { $0.status != .paused }
        guard !activeSubs.isEmpty else { return 0 }

        var fetchedResults: [(FeedSubscriptionItem, Result<ParsedRSSFeed, Error>)] = []
        await withTaskGroup(of: (FeedSubscriptionItem, Result<ParsedRSSFeed, Error>).self) { group in
            for sub in activeSubs {
                group.addTask {
                    do {
                        let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: sub.feedURL, maxEntries: 10)
                        return (sub, .success(parsed))
                    } catch {
                        return (sub, .failure(error))
                    }
                }
            }
            for await result in group {
                fetchedResults.append(result)
            }
        }

        var totalInserted = 0
        for (sub, result) in fetchedResults {
            switch result {
            case .success(let parsed):
                let inserted = ingestParsedFeed(
                    parsed,
                    subscriptionID: sub.id,
                    fallbackDomain: sub.siteDomain,
                    fallbackTitle: sub.title,
                    allowTitleUpdate: false
                )
                totalInserted += inserted
            case .failure(let error):
                if let idx = subscriptions.firstIndex(where: { $0.id == sub.id }) {
                    subscriptions[idx].consecutiveFailures += 1
                    subscriptions[idx].lastErrorCode = error.localizedDescription
                    if subscriptions[idx].consecutiveFailures >= 3 {
                        subscriptions[idx].status = .error
                    }
                }
            }
        }

        if totalInserted > 0 {
            bannerMessage = "Fetched \(totalInserted) new \(totalInserted == 1 ? "article" : "articles") from your feeds."
        }
        return totalInserted
    }

    private func fetchAndIngestFeed(
        subscriptionID: String,
        feedURL: String,
        fallbackDomain: String,
        fallbackTitle: String,
        allowTitleUpdate: Bool
    ) async {
        do {
            let parsed = try await RSSFeedFetcher.shared.fetchFeed(from: feedURL, maxEntries: 12)
            let inserted = ingestParsedFeed(
                parsed,
                subscriptionID: subscriptionID,
                fallbackDomain: fallbackDomain,
                fallbackTitle: fallbackTitle,
                allowTitleUpdate: allowTitleUpdate
            )
            if inserted > 0 {
                bannerMessage = "Added \(inserted) \(inserted == 1 ? "article" : "articles") to Inbox from \(parsed.feedTitle ?? fallbackTitle)."
            }
        } catch {
            if let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) {
                subscriptions[idx].consecutiveFailures += 1
                subscriptions[idx].lastErrorCode = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func ingestParsedFeed(
        _ parsed: ParsedRSSFeed,
        subscriptionID: String,
        fallbackDomain: String,
        fallbackTitle: String,
        allowTitleUpdate: Bool
    ) -> Int {
        var existingCanonicalURLs = Set(items.map { $0.canonicalURL.lowercased() })
        var insertedCount = 0
        let feedDisplayName = (parsed.feedTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackTitle
        var nextInboxOrder = (items.filter { $0.state == .inbox }.map(\.queueOrder).min() ?? 1000.0) - 100.0

        for entry in parsed.entries {
            guard let entryURL = URL(string: entry.link) else { continue }
            let canonical = canonicalizeURLString(entryURL)
            guard !existingCanonicalURLs.contains(canonical.lowercased()) else { continue }
            existingCanonicalURLs.insert(canonical.lowercased())

            let entryDomain = (entryURL.host?.lowercased().replacingOccurrences(of: "www.", with: "")) ?? fallbackDomain
            let authorName = entry.author ?? feedDisplayName
            let blocks = Self.makeBlocks(
                title: entry.title,
                paragraphs: entry.paragraphs.map { ("paragraph", $0) }
            )
            let wordCount = entry.paragraphs.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
            let estimatedMinutes = max(2, min(45, max(1, wordCount / 220)))
            let stableID = "rss-\(UUID().uuidString.prefix(12))"

            let newItem = LibraryItemViewModel(
                id: stableID,
                articleID: "art-\(stableID)",
                sourceType: .web,
                canonicalURL: canonical,
                sourceDomain: entryDomain,
                title: entry.title,
                authors: [authorName],
                summary: entry.summary,
                state: .inbox,
                queueOrder: nextInboxOrder,
                isPinned: false,
                isFavorite: false,
                tags: [],
                note: "",
                accessState: .publicFull,
                fallbackReason: nil,
                importStatus: "ready",
                estimatedMinutes: estimatedMinutes,
                publishedAt: entry.publishedAt ?? Date(),
                savedAt: Date(),
                progressLocatorID: nil,
                progressRatio: 0,
                blocks: blocks,
                transcriptMetadata: nil,
                transcriptSegments: []
            )
            nextInboxOrder -= 10.0
            items.insert(newItem, at: 0)
            persist(newItem, includeContent: true)
            insertedCount += 1
        }

        if let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) {
            if allowTitleUpdate, let realTitle = parsed.feedTitle, !realTitle.isEmpty {
                subscriptions[idx].title = realTitle
            }
            subscriptions[idx].status = .active
            subscriptions[idx].consecutiveFailures = 0
            subscriptions[idx].lastErrorCode = nil
            let domain = subscriptions[idx].siteDomain.lowercased()
            subscriptions[idx].unreadInboxCount = items.filter {
                $0.state == .inbox && $0.sourceDomain.lowercased().contains(domain)
            }.count
        }
        return insertedCount
    }

    public func unsubscribeFeed(_ id: String, clearUnreadInbox: Bool = false) {
        guard let sub = subscriptions.first(where: { $0.id == id }) else { return }
        subscriptions.removeAll { $0.id == id }
        if clearUnreadInbox {
            // Queue and Archive items (and any items with notes) are ALWAYS preserved per spec Q3.
            let removedIDs = items.filter { item in
                item.state == .inbox &&
                    item.sourceDomain == sub.siteDomain &&
                    item.note.isEmpty &&
                    item.progressRatio == 0
            }.map(\.id)
            items.removeAll { removedIDs.contains($0.id) }
            for removedID in removedIDs {
                try? libraryStore?.deleteItem(id: removedID)
            }
        }
    }

    // MARK: - Helpers

    private func loadOrSeedFromDatabase(seedItems: [LibraryItemViewModel]) {
        guard let store = libraryStore else {
            self.items = seedItems
            return
        }
        let persisted = (try? store.fetchItems(sort: .manual)) ?? []
        let legacyStubArticleIDs: Set<String> = [
            "art-yt-cs61a",
            "art-paywall-example",
            "art-rss-stratechery",
            "art-pg-great-work",
            "art-pg-need-to-read",
            "art-pg-writes-and-write-nots"
        ]
        let savedSeedVersion = UserDefaults.standard.integer(forKey: Self.seedVersionKey)
        let hasLegacyStubs = persisted.contains { legacyStubArticleIDs.contains($0.articleID) }

        if persisted.isEmpty || savedSeedVersion < Self.currentSeedVersion || hasLegacyStubs {
            // Preserve any real user-saved items while removing legacy stub fixtures
            let userSaved = persisted.filter { record in
                !legacyStubArticleIDs.contains(record.articleID) &&
                    !seedItems.contains(where: { $0.id == record.id || $0.canonicalURL == record.canonicalURL })
            }
            for record in persisted where legacyStubArticleIDs.contains(record.articleID) {
                try? store.deleteItem(id: record.id)
            }
            let hydratedUserSaved = userSaved.map { record in
                let blocks = (try? store.fetchContentBlocks(articleID: record.articleID)) ?? []
                let segments = (try? store.fetchTranscriptSegments(articleID: record.articleID)) ?? []
                return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: segments)
            }
            self.items = hydratedUserSaved + seedItems
            persistAllToLocalDatabase(includeContent: true)
            UserDefaults.standard.set(Self.currentSeedVersion, forKey: Self.seedVersionKey)
        } else {
            self.items = persisted.map { record in
                let blocks = (try? store.fetchContentBlocks(articleID: record.articleID)) ?? []
                let segments = (try? store.fetchTranscriptSegments(articleID: record.articleID)) ?? []
                return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: segments)
            }
        }
    }

    public func reloadFromDatabase() {
        guard let store = libraryStore,
              let persisted = try? store.fetchItems(sort: .manual) else { return }
        self.items = persisted.map { record in
            let blocks = (try? store.fetchContentBlocks(articleID: record.articleID)) ?? []
            let segments = (try? store.fetchTranscriptSegments(articleID: record.articleID)) ?? []
            return LibraryItemViewModel(from: record, blocks: blocks, transcriptSegments: segments)
        }
    }

    private func recordUndo(actionLabel: String) {
        undoSnapshot = LibraryUndoSnapshot(actionLabel: actionLabel, previousItems: items)
    }

    private func persist(_ item: LibraryItemViewModel, includeContent: Bool = false) {
        guard let store = libraryStore else { return }
        try? store.upsert(item.toLocalRecord)
        if includeContent {
            if !item.blocks.isEmpty {
                try? store.saveContentBlocks(articleID: item.articleID, blocks: item.blocks)
            }
            if !item.transcriptSegments.isEmpty {
                try? store.saveTranscriptSegments(articleID: item.articleID, segments: item.transcriptSegments)
            }
        }
    }

    private func persistAllToLocalDatabase(includeContent: Bool = false) {
        for item in items {
            persist(item, includeContent: includeContent)
        }
    }

    private func canonicalizeURLString(_ url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        let trackingKeys: Set<String> = ["utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content", "ref", "fbclid", "gclid"]
        if let queryItems = components.queryItems {
            let filtered = queryItems.filter { !trackingKeys.contains($0.name.lowercased()) }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }
        components.fragment = nil
        return components.string ?? url.absoluteString
    }

    private func detectSourceType(host: String, path: String, xSaveMode: XSaveMode?) -> SourceType {
        if host.contains("x.com") || host.contains("twitter.com") {
            if xSaveMode == .linkedArticle { return .web }
            return path.contains("/article/") ? .xArticle : .xPost
        }
        if host.contains("mp.weixin.qq.com") {
            return .wechat
        }
        if host.contains("youtube.com") || host.contains("youtu.be") {
            return .youtube
        }
        if host.contains("podcasts.apple.com") || host.contains("open.spotify.com") {
            return .podcast
        }
        return .web
    }
}

// MARK: - Real Extracted Reading Library

public extension ReaderPodAppStore {
    private static func makeDate(year: Int, month: Int, day: Int) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        return Calendar(identifier: .gregorian).date(from: components) ?? Date()
    }

    private static func makeBlocks(
        title: String,
        paragraphs: [(type: String, text: String)]
    ) -> [ContentBlock] {
        var result: [ContentBlock] = [
            ContentBlock(
                locatorID: LocatorBuilder.blockLocator(position: 0, plainText: title),
                position: 0,
                blockType: "heading",
                level: 1,
                plainText: title
            )
        ]
        for (idx, entry) in paragraphs.enumerated() {
            let pos = idx + 1
            result.append(
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: pos, plainText: entry.text),
                    position: pos,
                    blockType: entry.type,
                    plainText: entry.text
                )
            )
        }
        return result
    }

    static let sampleItems: [LibraryItemViewModel] = [
        LibraryItemViewModel(
            id: "item-queue-1",
            articleID: "art-matuschak-books",
            sourceType: .web,
            canonicalURL: "https://andymatuschak.org/books/",
            sourceDomain: "andymatuschak.org",
            title: "Why Books Don't Work",
            authors: ["Andy Matuschak"],
            summary: "People seem to retain remarkably little from non-fiction books they read. What if the lecture-like transmission model of reading itself is the bottleneck—and how can active mediums help ideas stick?",
            state: .queue,
            queueOrder: 1000,
            isPinned: false,
            isFavorite: true,
            tags: ["learning", "reading"],
            note: "Re-read section on spaced repetition and active reading environments.",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 18,
            publishedAt: makeDate(year: 2024, month: 4, day: 12),
            savedAt: Date().addingTimeInterval(-3_600 * 9),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Why Books Don't Work",
                paragraphs: [
                    ("paragraph", "I've read hundreds of non-fiction books, and if I'm honest, I can recall only a tiny fraction of what was inside them. When I ask thoughtful friends what they remember from a book they praised six months ago, they usually offer a vague two-sentence theme and a single memorable anecdote."),
                    ("paragraph", "It's tempting to blame ourselves for being lazy readers. We tell ourselves we should take better notes, highlight more carefully, or read more slowly. Yet when nearly everyone experiences the same failure mode, the problem usually lies in the medium rather than the audience."),
                    ("paragraph", "Books follow the transmission model of lectures: an author organizes complex mental structures into a linear stream of prose, and the reader passively absorbs that stream from page one to the end. Cognitive science has shown for decades that passive exposure creates an illusion of fluency—everything makes sense as you read it, so it feels like learning, even as the details evaporate within days."),
                    ("blockquote", "Reading a book is like listening to a very long, unusually eloquent lecture: it can inspire you and reshape your taste, but without active retrieval it rarely rewires how you think."),
                    ("paragraph", "True mastery requires grappling with ideas over time. When learners are asked to reconstruct an argument from memory, test edge cases, and revisit concepts on an expanding schedule, retention jumps dramatically. Spaced repetition systems demonstrate that memory is not a fixed trait—it can be made a deliberate choice."),
                    ("paragraph", "What might a modern reading environment look like if it honored how human memory actually works? Rather than treating highlights as dead clippings in a forgotten folder, a calm reader can weave reflection, margin questions, and periodic review directly into the flow of long-form essays."),
                    ("paragraph", "Books remain extraordinary vessels for sustained nuance, narrative immersion, and intellectual companionship. The goal isn't to replace deep reading with flashcards, but to build tools that help the ideas we care about most become durable parts of our everyday judgment.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-queue-2",
            articleID: "art-quanta-world-models",
            sourceType: .web,
            canonicalURL: "https://www.quantamagazine.org/how-ai-models-develop-internal-world-representations/",
            sourceDomain: "quantamagazine.org",
            title: "How AI Models Develop Internal World Representations",
            authors: ["Quanta Magazine"],
            summary: "Mechanistic interpretability researchers are finding that large neural networks trained only to predict the next token spontaneously assemble structured internal maps of space, time, and rules.",
            state: .queue,
            queueOrder: 2000,
            isPinned: false,
            isFavorite: false,
            tags: ["ai", "science"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 12,
            publishedAt: makeDate(year: 2025, month: 2, day: 18),
            savedAt: Date().addingTimeInterval(-86_400 * 2),
            progressLocatorID: nil,
            progressRatio: 1.0,
            blocks: makeBlocks(
                title: "How AI Models Develop Internal World Representations",
                paragraphs: [
                    ("paragraph", "For years, skeptics argued that large language models were nothing more than statistical parrots—memorizing surface correlations between words without constructing any coherent model of the underlying reality those words describe."),
                    ("paragraph", "A wave of experiments in mechanistic interpretability has complicated that picture. When researchers trained a transformer solely on sequences of legal Othello moves—never showing it a board or teaching it the rules—the network did not merely memorize move patterns. Linear probes inside its middle layers revealed a crisp, explicit representation of the entire eight-by-eight board state."),
                    ("paragraph", "Even more striking, when scientists intervened directly on those internal activations to flip a single square from black to white, the model immediately adjusted its subsequent move predictions as if the physical board had changed. The representation wasn't a coincidence; the network was actively computing with it."),
                    ("blockquote", "Compression and prediction under tight constraints naturally reward discovering the latent geometry of the world."),
                    ("paragraph", "Similar linear structures have since been uncovered for geographic coordinates, historical timelines, and even the truth value of simple factual statements. Rather than storing millions of isolated trivia facts, gradient descent discovers compact geometric axes that generalize across unseen combinations."),
                    ("paragraph", "Yet these internal maps remain partial and fragile. A model can encode a remarkably accurate map of European cities while still failing basic spatial reasoning when a prompt shifts slightly out of distribution. Mapping where genuine world models end and brittle heuristics begin is now one of the defining scientific quests in modern AI.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-queue-3",
            articleID: "art-aeon-deep-attention",
            sourceType: .web,
            canonicalURL: "https://aeon.co/essays/the-architecture-of-deep-attention",
            sourceDomain: "aeon.co",
            title: "The Architecture of Deep Attention",
            authors: ["Aeon"],
            summary: "Sustained attention is not a solitary act of willpower—it is an ecological relationship shaped by the quiet rooms, unhurried typography, and deliberate rhythms we build around our minds.",
            state: .queue,
            queueOrder: 3000,
            isPinned: false,
            isFavorite: false,
            tags: ["focus", "philosophy"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 11,
            publishedAt: makeDate(year: 2025, month: 1, day: 24),
            savedAt: Date().addingTimeInterval(-86_400 * 3),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "The Architecture of Deep Attention",
                paragraphs: [
                    ("paragraph", "We tend to speak about attention as if it were a private muscle: either you possess enough discipline to stay with a difficult text, or you succumb to distraction. That moralized framing misses how deeply human cognition leans on its surrounding environment."),
                    ("paragraph", "Historians of reading point out that silent, sustained contemplation was never purely internal. Monastic libraries, margins wide enough for glosses, and the physical cadence of turning pages all acted as external scaffolding that gently invited the mind to linger."),
                    ("paragraph", "Modern feeds invert that architecture. Infinite scroll removes natural stopping cues; red notification badges hijack our orienting reflex; algorithmic ranking rewards immediate emotional arousal over slow comprehension. Asking willpower alone to defeat an industrial-scale attention economy is an uneven fight."),
                    ("blockquote", "Attention is not merely what we force ourselves to look at; it is what a well-crafted environment makes effortless to care about."),
                    ("paragraph", "Reclaiming deep attention begins with designing calmer digital rooms. When a reading space strips away navigation clutter, separates discovery from your quiet reading queue, and lets typography breathe, focus stops feeling like a battle and starts feeling like relief."),
                    ("paragraph", "Over time, those small environmental choices compound. A twenty-minute evening session with a single essay, uninterrupted by feeds or alerts, restores a slower register of thought—one capable of holding nuance, ambiguity, and genuine curiosity.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-queue-4",
            articleID: "art-oliver-burkeman-river",
            sourceType: .web,
            canonicalURL: "https://www.oliverburkeman.com/river",
            sourceDomain: "oliverburkeman.com",
            title: "Treat your to-read pile like a river, not a bucket",
            authors: ["Oliver Burkeman"],
            summary: "A reading queue works best when you treat it as a stream flowing past you rather than an obligation you must empty before resting.",
            state: .queue,
            queueOrder: 4000,
            isPinned: false,
            isFavorite: false,
            tags: ["mental"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 4,
            publishedAt: makeDate(year: 2021, month: 8, day: 15),
            savedAt: Date().addingTimeInterval(-86_400 * 5),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Treat your to-read pile like a river, not a bucket",
                paragraphs: [
                    ("paragraph", "Most readers treat their list of saved articles and books like a bucket that demands to be emptied. Every new recommendation adds weight, until opening your reading app feels less like curiosity and more like overdue chores."),
                    ("paragraph", "The healthier mental model is to treat your reading queue like a river: a stream that flows past you, from which you pluck a few intriguing pieces here and there, without any guilt about the rest flowing onward to the sea."),
                    ("paragraph", "Once you accept that you will never read everything worth reading, your attention shifts from throughput to resonance. You read what genuinely pulls at your curiosity today, archive what no longer fits, and leave room for deeper reflection."),
                    ("blockquote", "You don't have to drink the entire river to enjoy a cold glass of water."),
                    ("paragraph", "Good reading software should reinforce that calm rhythm — making it effortless to save things when they catch your eye, and equally effortless to let them go when the moment has passed.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-inbox-1",
            articleID: "art-simon-willison-llms",
            sourceType: .web,
            canonicalURL: "https://simonwillison.net/2024/Dec/31/llms-in-2024/",
            sourceDomain: "simonwillison.net",
            title: "Things we learned about LLMs in 2024",
            authors: ["Simon Willison"],
            summary: "A year-end field report on model capabilities, falling inference prices, multimodal audio and vision, and practical software engineering with language models.",
            state: .inbox,
            queueOrder: 1000,
            isPinned: false,
            isFavorite: false,
            tags: ["ai", "engineering"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 14,
            publishedAt: Date().addingTimeInterval(-3_600 * 5),
            savedAt: Date().addingTimeInterval(-3_600 * 3),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Things we learned about LLMs in 2024",
                paragraphs: [
                    ("paragraph", "A lot has happened in the world of Large Language Models over the course of 2024. Models that once required massive cloud clusters can now run comfortably on a laptop, while frontier models gained multimodal vision, audio, and long-context reasoning."),
                    ("paragraph", "Perhaps the biggest practical shift for developers was the dramatic drop in token pricing combined with faster streaming latency. Tasks that were previously too expensive to run on every document—like structured extraction, translation, and summarization—became routine."),
                    ("paragraph", "At the same time, building reliable software around language models still demands clear evaluation harnesses, deterministic fallbacks, and honest UI design that never hides uncertainty from the reader."),
                    ("paragraph", "The most durable tools treat AI as an unobtrusive assistant embedded inside a fast, keyboard- and gesture-friendly workflow rather than a replacement for human judgment.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-inbox-2",
            articleID: "art-stratechery-aggregation",
            sourceType: .web,
            canonicalURL: "https://stratechery.com/2015/aggregation-theory/",
            sourceDomain: "stratechery.com",
            title: "Aggregation Theory",
            authors: ["Ben Thompson"],
            summary: "Why the internet inverted the value chain from controlling distribution to owning the direct relationship with readers and users.",
            state: .inbox,
            queueOrder: 2000,
            isPinned: false,
            isFavorite: false,
            tags: ["strategy"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 9,
            publishedAt: Date().addingTimeInterval(-86_400 * 1),
            savedAt: Date().addingTimeInterval(-3_600 * 6),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: makeBlocks(
                title: "Aggregation Theory",
                paragraphs: [
                    ("paragraph", "The value chain for any given consumer market is divided into three parts: suppliers, distributors, and consumers. The best way to make outsize profits in any of these markets is to either gain a horizontal monopoly in one of the three parts or to integrate two of the parts such that you have a competitive advantage in delivering a vertical solution."),
                    ("paragraph", "In the pre-Internet era, the former depended on controlling distribution. Newspapers owned printing presses and delivery trucks; television networks controlled broadcast spectrum. Scarcity of distribution created durable moats."),
                    ("paragraph", "The Internet changed that fundamental constraint by reducing the marginal cost of distribution to zero. When distribution is free, competitive advantage shifts to whoever delivers the best user experience and aggregates demand directly."),
                    ("paragraph", "For independent writers, newsletters, and niche publications, that shift created a direct path to dedicated readers who intentionally curate their own quiet inbox rather than scrolling an algorithmic feed.")
                ]
            ),
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    ]

    static let sampleSubscriptions: [FeedSubscriptionItem] = [
        FeedSubscriptionItem(
            id: "sub-1",
            feedURL: "https://simonwillison.net/atom/everything/",
            title: "Simon Willison's Weblog",
            siteDomain: "simonwillison.net",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 1
        ),
        FeedSubscriptionItem(
            id: "sub-2",
            feedURL: "https://stratechery.com/feed/",
            title: "Stratechery",
            siteDomain: "stratechery.com",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 1
        ),
        FeedSubscriptionItem(
            id: "sub-3",
            feedURL: "https://worksinprogress.co/feed.xml",
            title: "Works in Progress",
            siteDomain: "worksinprogress.co",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 0
        ),
        FeedSubscriptionItem(
            id: "sub-4",
            feedURL: "https://www.quantamagazine.org/feed/",
            title: "Quanta Magazine",
            siteDomain: "quantamagazine.org",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 0
        )
    ]
}

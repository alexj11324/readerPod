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

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .manual: return "Manual Order"
        case .dateAdded: return "Date Added"
        case .length: return "Reading Time"
        case .publishDate: return "Publish Date"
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
            lhs.state == rhs.state &&
            lhs.queueOrder == rhs.queueOrder &&
            lhs.isPinned == rhs.isPinned &&
            lhs.isFavorite == rhs.isFavorite &&
            lhs.tags == rhs.tags &&
            lhs.note == rhs.note &&
            lhs.accessState == rhs.accessState &&
            lhs.progressLocatorID == rhs.progressLocatorID &&
            lhs.progressRatio == rhs.progressRatio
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
    public var tag: String? = nil

    public var isActive: Bool {
        readStatus != .all || sourceType != nil || maxMinutes != nil || favoritesOnly || tag != nil
    }

    public mutating func reset() {
        readStatus = .all
        sourceType = nil
        maxMinutes = nil
        favoritesOnly = false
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

    public var isAuthenticated: Bool = true
    public var hasCompletedOnboarding: Bool {
        didSet {
            UserDefaults.standard.set(hasCompletedOnboarding, forKey: Self.onboardingDefaultsKey)
        }
    }
    public var isProEntitled: Bool = false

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
        if let apiClient {
            let localID = newItem.id
            let coreXSaveMode: ReaderPodCore.XSaveMode? = xSaveMode.flatMap {
                ReaderPodCore.XSaveMode(rawValue: $0.rawValue)
            }
            Task { [weak self] in
                guard let self else { return }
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
                    self.bannerMessage = "Saved & extracted: \(synced.title)"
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

    // MARK: - RSS Subscriptions

    public func subscribeFeed(urlString: String, title: String? = nil) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        guard !subscriptions.contains(where: { $0.feedURL.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return true
        }
        let resolvedTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? host
        subscriptions.insert(
            FeedSubscriptionItem(
                feedURL: trimmed,
                title: resolvedTitle,
                siteDomain: host,
                status: .active
            ),
            at: 0
        )
        return true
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
        if persisted.isEmpty {
            self.items = seedItems
            persistAllToLocalDatabase(includeContent: true)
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

// MARK: - Self-Contained Preview & Development Fixtures

public extension ReaderPodAppStore {
    static let sampleItems: [LibraryItemViewModel] = [
        LibraryItemViewModel(
            id: "item-queue-1",
            articleID: "art-pg-great-work",
            sourceType: .web,
            canonicalURL: "https://paulgraham.com/greatwork.html",
            sourceDomain: "paulgraham.com",
            title: "How to Do Great Work",
            authors: ["Paul Graham"],
            summary: "A field guide to choosing what to work on, building taste, and compounding curiosity over years.",
            state: .queue,
            queueOrder: 1000,
            isPinned: true,
            isFavorite: true,
            tags: ["essays", "craft"],
            note: "Re-read section on curiosity and independent projects.",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 18,
            publishedAt: Date().addingTimeInterval(-86_400 * 14),
            savedAt: Date().addingTimeInterval(-3_600 * 5),
            progressLocatorID: LocatorBuilder.blockLocator(position: 1, plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."),
            progressRatio: 0.35,
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "How to Do Great Work"),
                    position: 0,
                    blockType: "heading",
                    level: 1,
                    plainText: "How to Do Great Work"
                ),
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 1, plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."),
                    position: 1,
                    blockType: "paragraph",
                    plainText: "The four steps are simple: choose a field, learn enough to get to the frontier, notice gaps, and explore promising ones."
                ),
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 2, plainText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to."),
                    position: 2,
                    blockType: "blockquote",
                    plainText: "Curiosity is the best guide. Your curiosity never lies, and it knows more than you do about what's worth paying attention to."
                ),
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 3, plainText: "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful."),
                    position: 3,
                    blockType: "paragraph",
                    plainText: "Work doesn't just happen when you're trying to. There's a kind of undirected thinking you do when walking or taking a shower or lying in bed that can be very powerful."
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-queue-2",
            articleID: "art-yt-cs61a",
            sourceType: .youtube,
            canonicalURL: "https://www.youtube.com/watch?v=example-cs61a",
            sourceDomain: "youtube.com",
            title: "CS 61A Lecture 1: Functions & Higher-Order Abstraction",
            authors: ["John DeNero"],
            summary: "Timestamped lecture transcript resolved via manual captions before any speech-to-text fallback.",
            state: .queue,
            queueOrder: 2000,
            isPinned: false,
            isFavorite: false,
            tags: ["cs", "lectures"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 24,
            publishedAt: Date().addingTimeInterval(-86_400 * 30),
            savedAt: Date().addingTimeInterval(-3_600 * 12),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [],
            transcriptMetadata: TranscriptMetadata(
                audioLanguage: "en",
                transcriptLanguage: "en",
                sourceKind: .manualCaption,
                isTranslatedTrack: false
            ),
            transcriptSegments: ReaderPodAppStore.makeSampleTranscriptSegments()
        ),
        LibraryItemViewModel(
            id: "item-queue-3",
            articleID: "art-paywall-example",
            sourceType: .web,
            canonicalURL: "https://www.theatlantic.com/magazine/archive/example-paywall",
            sourceDomain: "theatlantic.com",
            title: "The Quiet Return of Long-Form Reading",
            authors: ["Editorial Staff"],
            summary: "Publisher paywall detected. Only the public preview is stored; open in Safari for full subscriber access.",
            state: .queue,
            queueOrder: 3000,
            isPinned: false,
            isFavorite: false,
            tags: ["media"],
            note: "",
            accessState: .paywallPreview,
            fallbackReason: "paywall_401_403",
            importStatus: "fallback",
            estimatedMinutes: 9,
            publishedAt: Date().addingTimeInterval(-86_400 * 2),
            savedAt: Date().addingTimeInterval(-1_800),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Only the public preview excerpt is available without publisher authorization."),
                    position: 0,
                    blockType: "paragraph",
                    plainText: "Only the public preview excerpt is available without publisher authorization."
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        ),
        LibraryItemViewModel(
            id: "item-inbox-1",
            articleID: "art-rss-stratechery",
            sourceType: .web,
            canonicalURL: "https://stratechery.com/example-rss-entry",
            sourceDomain: "stratechery.com",
            title: "Aggregation, Distribution, and Calm Reading Software",
            authors: ["Ben Thompson"],
            summary: "Arrived via RSS subscription. Swipe to triage into Queue or Archive.",
            state: .inbox,
            queueOrder: 1000,
            isPinned: false,
            isFavorite: false,
            tags: ["strategy"],
            note: "",
            accessState: .publicFull,
            fallbackReason: nil,
            importStatus: "ready",
            estimatedMinutes: 11,
            publishedAt: Date().addingTimeInterval(-3_600 * 3),
            savedAt: Date().addingTimeInterval(-3_600 * 2),
            progressLocatorID: nil,
            progressRatio: 0,
            blocks: [
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 0, plainText: "Aggregation, Distribution, and Calm Reading Software"),
                    position: 0,
                    blockType: "heading",
                    level: 1,
                    plainText: "Aggregation, Distribution, and Calm Reading Software"
                ),
                ContentBlock(
                    locatorID: LocatorBuilder.blockLocator(position: 1, plainText: "Readers increasingly prefer quiet vertical queues over algorithmic feeds."),
                    position: 1,
                    blockType: "paragraph",
                    plainText: "Readers increasingly prefer quiet vertical queues over algorithmic feeds."
                )
            ],
            transcriptMetadata: nil,
            transcriptSegments: []
        )
    ]

    static let sampleSubscriptions: [FeedSubscriptionItem] = [
        FeedSubscriptionItem(
            id: "sub-1",
            feedURL: "https://stratechery.com/feed/",
            title: "Stratechery",
            siteDomain: "stratechery.com",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 1
        ),
        FeedSubscriptionItem(
            id: "sub-2",
            feedURL: "https://paulgraham.com/rss.html",
            title: "Paul Graham Essays",
            siteDomain: "paulgraham.com",
            status: .active,
            lastErrorCode: nil,
            consecutiveFailures: 0,
            unreadInboxCount: 0
        ),
        FeedSubscriptionItem(
            id: "sub-3",
            feedURL: "https://example-broken-blog.invalid/feed.xml",
            title: "Independent Systems Notes",
            siteDomain: "example-broken-blog.invalid",
            status: .error,
            lastErrorCode: "HTTP 503 (backoff active)",
            consecutiveFailures: 4,
            unreadInboxCount: 0
        )
    ]

    private static func makeSampleTranscriptSegments() -> [TranscriptSegment] {
        let firstText = "Welcome to CS 61A. Today we explore how functions capture reusable patterns of computation."
        let secondText = "When you name an expression, you build an abstraction barrier that lets you reason at a higher level."
        let payload: [[String: Any]] = [
            [
                "locator_id": LocatorBuilder.transcriptLocator(position: 0, startMS: 0, text: firstText),
                "start_ms": 0,
                "end_ms": 6400,
                "speaker": "John DeNero",
                "text": firstText
            ],
            [
                "locator_id": LocatorBuilder.transcriptLocator(position: 1, startMS: 6400, text: secondText),
                "start_ms": 6400,
                "end_ms": 14200,
                "speaker": "John DeNero",
                "text": secondText
            ]
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data) else {
            return []
        }
        return segments
    }
}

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
    case archive
    case subscriptions

    public var id: String {
        switch self {
        case .primary(let dest): return "primary_\(dest.rawValue)"
        case .archive: return "archive"
        case .subscriptions: return "subscriptions"
        }
    }

    public var title: String {
        switch self {
        case .primary(let dest): return dest.title
        case .archive: return "Archive"
        case .subscriptions: return "Subscriptions"
        }
    }

    public var systemImage: String {
        switch self {
        case .primary(let dest): return dest.systemImage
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
            title: title,
            authorsText: authors.joined(separator: ", "),
            state: state.rawValue,
            queueOrder: queueOrder,
            isPinned: isPinned,
            isFavorite: isFavorite,
            tagsText: tags.joined(separator: ","),
            note: note,
            accessState: accessState.rawValue,
            progressLocatorID: progressLocatorID,
            progressRatio: progressRatio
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

    public var isAuthenticated: Bool = true
    public var hasCompletedOnboarding: Bool = true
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
    public var searchQuery: String = ""

    public var items: [LibraryItemViewModel]
    public var subscriptions: [FeedSubscriptionItem]
    public var undoSnapshot: LibraryUndoSnapshot?
    public var bannerMessage: String?

    private let database: ReaderPodDatabase?

    public init(
        database: ReaderPodDatabase? = try? ReaderPodDatabase.inMemory(),
        items: [LibraryItemViewModel] = ReaderPodAppStore.sampleItems,
        subscriptions: [FeedSubscriptionItem] = ReaderPodAppStore.sampleSubscriptions
    ) {
        self.database = database
        self.items = items
        self.subscriptions = subscriptions
        persistAllToLocalDatabase()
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

        if let db = database, let records = try? db.searchOffline(query: trimmed), !records.isEmpty {
            let ids = Set(records.map(\.id))
            return items.filter { ids.contains($0.id) }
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
        persist(newItem)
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
        persist(items[index])
    }

    public func togglePin(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isPinned.toggle()
        persist(items[index])
    }

    public func toggleFavorite(_ id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].isFavorite.toggle()
        persist(items[index])
    }

    public func deleteItem(_ id: String) {
        recordUndo(actionLabel: "Deleted item")
        items.removeAll { $0.id == id }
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
        items[index].progressLocatorID = locatorID
        items[index].progressRatio = min(max(ratio, 0), 1)
        persist(items[index])
    }

    // MARK: - Bulk Actions with Undo

    public func bulkArchive(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: "Archived \(ids.count) item(s)")
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .archive
            persist(items[idx])
        }
    }

    public func bulkMoveToQueue(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: "Queued \(ids.count) item(s)")
        for idx in items.indices where ids.contains(items[idx].id) {
            items[idx].state = .queue
            persist(items[idx])
        }
    }

    public func bulkAddTag(_ tag: String, to ids: Set<String>) {
        let normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !ids.isEmpty, !normalized.isEmpty else { return }
        recordUndo(actionLabel: "Tagged \(ids.count) item(s) with #\(normalized)")
        for idx in items.indices where ids.contains(items[idx].id) {
            if !items[idx].tags.contains(normalized) {
                items[idx].tags.append(normalized)
                persist(items[idx])
            }
        }
    }

    public func bulkDelete(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        recordUndo(actionLabel: "Deleted \(ids.count) item(s)")
        items.removeAll { ids.contains($0.id) }
    }

    public func performUndo() {
        guard let snapshot = undoSnapshot else { return }
        items = snapshot.previousItems
        undoSnapshot = nil
        persistAllToLocalDatabase()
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
            items.removeAll { item in
                item.state == .inbox &&
                    item.sourceDomain == sub.siteDomain &&
                    item.note.isEmpty &&
                    item.progressRatio == 0
            }
        }
    }

    // MARK: - Helpers

    private func recordUndo(actionLabel: String) {
        undoSnapshot = LibraryUndoSnapshot(actionLabel: actionLabel, previousItems: items)
    }

    private func persist(_ item: LibraryItemViewModel) {
        try? database?.upsert(item.toLocalRecord)
    }

    private func persistAllToLocalDatabase() {
        guard let db = database else { return }
        for item in items {
            try? db.upsert(item.toLocalRecord)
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
